import Foundation
import AppKit

/// The core: library, shuffle bag, listening tracking, playlist and playback.
@MainActor
final class Engine: ObservableObject {
    static let playlistName = "True Shuffle"
    static let playlistDescription = "Kept up to date by the True Shuffle app: your Liked Songs drawn at random, without repeats. Turn Spotify shuffle off and play it in order."
    static let window = 200
    /// Songs already heard kept at the top of the playlist before a cleanup (only done when nothing plays from it).
    static let historyKept = 20

    @Published private(set) var state: BagState = Store.load()
    @Published private(set) var connected: Bool
    @Published private(set) var nowPlaying: String?
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var loggingIn = false

    let auth = SpotifyAuth()
    lazy var api = SpotifyAPI(auth: auth)
    private var currentURI: String?
    private var contextURI: String?
    private var isPlaying = false
    private var tail: Task<Void, Never>?
    private var tickCount = 0

    init() { connected = auth.isConnected }

    // MARK: Serial execution (the timer and clicks never step on each other)

    private func serial(_ op: @escaping @MainActor () async throws -> Void) async {
        let prev = tail
        let t = Task { @MainActor in
            await prev?.value
            self.state = Store.load()
            do {
                try await op()
            } catch {
                self.report(error)
            }
            Store.save(self.state)
        }
        tail = t
        await t.value
    }

    private func report(_ error: Error) {
        if case AuthError.notConnected = error { connected = false }
        if !auth.isConnected { connected = false }
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        message = text
        Log.write("ERROR \(text)")
    }

    // MARK: Actions

    func login(open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) async {
        loggingIn = true
        defer { loggingIn = false }
        do {
            try await auth.login(open: open)
            connected = true
            message = nil
            Log.write("Connected to Spotify")
            await refreshAll(fullLibrary: false)
        } catch {
            report(error)
        }
    }

    func logout() {
        auth.logout()
        connected = false
        nowPlaying = nil
        message = nil
    }

    /// Refresh everything: library, recent plays, current playback, playlist.
    func refreshAll(fullLibrary: Bool) async {
        guard connected else { return }
        await serial {
            self.busy = true
            defer { self.busy = false }
            try await self.syncLibrary(forceFull: fullLibrary)
            try await self.syncRecent()
            _ = try await self.pollPlayback()
            try await self.syncPlaylist()
            self.state.lastSync = Date()
            self.message = nil
        }
    }

    /// Called every 30 s by the app.
    func tick() async {
        guard connected else { return }
        tickCount += 1
        let n = tickCount
        // Nothing playing: check every 2 min instead of every 30 s (fewer requests, fewer rate limits).
        if !isPlaying && n % 4 != 0 { return }
        await serial {
            var changed = try await self.pollPlayback()
            if n % 4 == 0 { changed = try await self.syncRecent() || changed }
            if n % 60 == 0 { changed = try await self.syncLibrary(forceFull: false) || changed }
            if changed { try await self.syncPlaylist() }
        }
    }

    func playNow() async {
        guard connected else { return }
        await serial {
            self.busy = true
            defer { self.busy = false }
            _ = try await self.pollPlayback()
            if self.state.library.isEmpty { try await self.syncLibrary(forceFull: false) }
            try await self.syncPlaylist(cleanHistory: true)
            guard let pid = self.state.playlistID else { return }
            let device = try await self.pickDevice()
            try? await self.api.setShuffle(false, deviceID: device)
            try await self.api.play(playlistURI: "spotify:playlist:\(pid)", startURI: self.state.order.first, deviceID: device)
            try await Task.sleep(nanoseconds: 800_000_000)
            try? await self.api.setShuffle(false, deviceID: device)
            try await Task.sleep(nanoseconds: 1_200_000_000)
            if try await self.pollPlayback() { try await self.syncPlaylist() }
            self.message = nil
            Log.write("Playback started on device \(device ?? "active")")
        }
    }

    func skip() async {
        guard connected else { return }
        await serial {
            if self.nowPlaying == nil {
                self.message = "Nothing is playing. Use “Play True Shuffle”."
                return
            }
            try await self.api.next()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            if try await self.pollPlayback() { try await self.syncPlaylist() }
            self.message = nil
        }
    }

    func resetDraw() async {
        guard connected else { return }
        await serial {
            self.busy = true
            defer { self.busy = false }
            self.state.startNewCycle()
            Log.write("New shuffle requested (round \(self.state.cycle))")
            try await self.syncPlaylist(cleanHistory: true)
        }
    }

    func openInSpotify() {
        if let pid = state.playlistID {
            let app = URL(string: "spotify:playlist:\(pid)")!
            if NSWorkspace.shared.urlForApplication(toOpen: app) != nil {
                NSWorkspace.shared.open(app)
            } else {
                NSWorkspace.shared.open(URL(string: "https://open.spotify.com/playlist/\(pid)")!)
            }
        } else {
            NSWorkspace.shared.open(URL(string: "https://open.spotify.com/collection/tracks")!)
        }
    }

    // MARK: Library

    private static func info(from item: SavedItem) -> TrackInfo? {
        guard let t = item.track, let uri = t.uri, t.id != nil, t.is_local != true,
              uri.hasPrefix("spotify:track:") else { return nil }
        return TrackInfo(uri: uri, name: t.name ?? "?", artists: t.artistLine, addedAt: item.added_at ?? "", isrc: t.external_ids?.isrc)
    }

    /// Reads Liked Songs. Fast (only the newest pages) except on first launch,
    /// once a day, or when a song was unliked.
    @discardableResult
    private func syncLibrary(forceFull: Bool) async throws -> Bool {
        let stale = state.lastFullSync.map { Date().timeIntervalSince($0) > 86_400 } ?? true
        if !forceFull && !stale && !state.library.isEmpty {
            var newItems: [SavedItem] = []
            var offset = 0
            var total = 0
            var hitKnown = false
            while !hitKnown {
                let page = try await api.savedTracksPage(offset: offset)
                total = page.total
                for it in page.items {
                    if let uri = it.track?.uri, state.library[uri] != nil { hitKnown = true; break }
                    newItems.append(it)
                }
                if page.next == nil || page.items.isEmpty { break }
                offset += 50
            }
            if total == state.spotifyTotal + newItems.count {
                if newItems.isEmpty { return false }
                var lib = state.library
                for it in newItems { if let i = Self.info(from: it) { lib[i.uri] = i } }
                let r = state.applyLibrary(lib, spotifyTotal: total)
                Log.write("Library: +\(r.added) new Liked Songs (Spotify total \(total))")
                return r.added > 0
            }
            Log.write("Library: total mismatch (\(total) vs \(state.spotifyTotal)+\(newItems.count)), full reload")
        }
        let started = Date()
        let (items, total) = try await api.allSavedTracks()
        var lib: [String: TrackInfo] = [:]
        for it in items { if let i = Self.info(from: it) { lib[i.uri] = i } }
        let r = state.applyLibrary(lib, spotifyTotal: total)
        state.lastFullSync = Date()
        Log.write("Full library: \(items.count) read / \(total) on Spotify, \(lib.count) playable, +\(r.added) -\(r.removed), \(Int(Date().timeIntervalSince(started))) s")
        return r.added > 0 || r.removed > 0
    }

    // MARK: Listening

    private static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Finds the matching liked song, even when Spotify plays another version of it (market relinking).
    private func libraryURI(for t: STrack?) -> String? {
        guard let t else { return nil }
        for u in [t.linked_from?.uri, t.uri].compactMap({ $0 }) where state.library[u] != nil { return u }
        if let isrc = t.external_ids?.isrc {
            let matches = state.library.values.filter { $0.isrc == isrc }.map(\.uri)
            // Several liked versions: prefer the one still in the bag.
            return matches.first(where: { state.order.contains($0) }) ?? matches.first
        }
        return nil
    }

    /// Songs heard elsewhere (phone, speakers…) leave the bag too.
    @discardableResult
    private func syncRecent() async throws -> Bool {
        let page = try await api.recentlyPlayed(after: state.recentCursorMs)
        var changed = false
        let sorted = page.items.sorted { (Self.parseDate($0.played_at) ?? .distantPast) < (Self.parseDate($1.played_at) ?? .distantPast) }
        for it in sorted {
            guard let d = Self.parseDate(it.played_at), d > state.cycleStartedAt, let uri = libraryURI(for: it.track) else { continue }
            if state.markPlayed(uri) { changed = true }
        }
        if let after = page.cursors?.after, let ms = Int64(after) {
            state.recentCursorMs = ms
        } else if let last = sorted.last.flatMap({ Self.parseDate($0.played_at) }) {
            state.recentCursorMs = Int64(last.timeIntervalSince1970 * 1000)
        }
        if changed { Log.write("Recent plays: \(sorted.count) read, \(state.remaining) left in bag") }
        return changed
    }

    /// Current playback: shown in the menu, and the song leaves the bag as soon as it plays.
    @discardableResult
    private func pollPlayback() async throws -> Bool {
        let pb = try await api.playback()
        guard let pb, let item = pb.item, item.type == nil || item.type == "track" else {
            nowPlaying = nil
            currentURI = nil
            contextURI = nil
            isPlaying = false
            return false
        }
        let label = [item.name ?? "", item.artistLine].filter { !$0.isEmpty }.joined(separator: " · ")
        nowPlaying = (pb.is_playing == true ? "" : "Paused: ") + label
        currentURI = item.uri
        contextURI = pb.context?.uri
        isPlaying = pb.is_playing == true
        // Played = playing, or paused after more than 5 s of listening.
        let started = pb.is_playing == true || (pb.progress_ms ?? 0) > 5_000
        if started, let uri = libraryURI(for: item), state.markPlayed(uri) {
            currentURI = uri
            Log.write("Played: \(label) (\(state.remaining) left)")
            return true
        }
        if let uri = libraryURI(for: item) { currentURI = uri }
        return false
    }

    // MARK: The True Shuffle playlist

    private func ensurePlaylist() async throws -> String {
        if let id = state.playlistID, let p = try await api.playlist(id) {
            if p.name != Self.playlistName {
                try await api.renamePlaylist(id, name: Self.playlistName, description: Self.playlistDescription)
                Log.write("Playlist renamed to \(Self.playlistName)")
            }
            return id
        }
        let me = try await api.me()
        if let found = try await api.myPlaylists().first(where: { $0.name == Self.playlistName && $0.owner?.id == me.id }) {
            state.playlistID = found.id
            return found.id
        }
        let p = try await api.createPlaylist(name: Self.playlistName, description: Self.playlistDescription)
        Log.write("Playlist created: \(p.id)")
        state.playlistID = p.id
        return p.id
    }

    /// Keeps the next songs of the bag at the end of the playlist, in bag order, by appending only.
    /// The playlist is never rewritten while it plays: rewriting it made Spotify drop out of the
    /// playlist and fall back to its own autoplay. Songs already heard stay at the top (behind the
    /// current song) and are cleaned up only when nothing is playing from the playlist.
    private func syncPlaylist(cleanHistory: Bool = false) async throws {
        guard !state.order.isEmpty else { return }
        let id = try await ensurePlaylist()
        let desired = Array(state.order.prefix(Self.window))
        let current = try await api.playlistURIs(id)
        let inBag = Set(state.order)
        let upcoming = current.filter { inBag.contains($0) }
        let history = current.filter { !inBag.contains($0) }

        // Upcoming songs already in the right order stay; the rest is removed and appended again.
        var k = 0
        while k < upcoming.count && k < desired.count && upcoming[k] == desired[k] { k += 1 }
        let toAdd = Array(desired.dropFirst(k))
        var toRemove = Set(upcoming.dropFirst(k))

        // New round: a song coming back may still sit in the history (removing by URI removes every copy).
        let historySet = Set(history)
        toRemove.formUnion(toAdd.filter { historySet.contains($0) })

        // History cleanup: never under the song being played from this playlist.
        let playingHere = isPlaying && contextURI == "spotify:playlist:\(id)"
        if cleanHistory || !playingHere {
            let keep = cleanHistory ? 0 : Self.historyKept
            if history.count > keep { toRemove.formUnion(history.dropLast(keep)) }
        }
        if let cur = currentURI, !toAdd.contains(cur) { toRemove.remove(cur) }

        if toRemove.isEmpty && toAdd.isEmpty { return }
        if !toRemove.isEmpty { try await api.removeFromPlaylist(id, uris: Array(toRemove)) }
        if !toAdd.isEmpty { try await api.addToPlaylist(id, uris: toAdd) }
        Log.write("Playlist: -\(toRemove.count) +\(toAdd.count) (\(history.count) already heard at the top)")
    }

    // MARK: Up Next

    func upcoming(_ n: Int) -> [TrackInfo] {
        state.order.prefix(n).compactMap { state.library[$0] }
    }

    func moveUpcoming(from: IndexSet, to: Int) async {
        guard connected else { return }
        await serial {
            self.state.move(from: from, to: to)
            Store.save(self.state)
            try await self.syncPlaylist()
        }
    }

    /// Plays this song right now (it moves to the front of the bag).
    func playTrackNow(_ uri: String) async {
        guard connected else { return }
        await serial {
            self.state.moveToFront(uri)
            Store.save(self.state)
        }
        await playNow()
    }

    /// Takes this song out of the current round without playing it.
    func skipTrack(_ uri: String) async {
        guard connected else { return }
        await serial {
            self.state.markPlayed(uri)
            Log.write("Skipped without playing: \(self.state.library[uri]?.name ?? uri)")
            try await self.syncPlaylist()
        }
    }

    // MARK: Device

    private func pickDevice() async throws -> String? {
        func choose(_ ds: [SDevice]) -> SDevice? {
            let usable = ds.filter { $0.is_restricted != true }
            return usable.first(where: \.is_active) ?? usable.first(where: { $0.type == "Computer" }) ?? usable.first
        }
        if let d = choose(try await api.devices()) { return d.id }
        // No device: open Spotify on this Mac and wait for it to show up.
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: app, configuration: cfg)
            for _ in 0..<12 {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                if let d = choose(try await api.devices()) { return d.id }
            }
        }
        throw APIError.noDevice
    }

    // MARK: Diagnostics (command line)

    func summary() -> [String: Any] {
        let s = Store.load()
        let orderSet = Set(s.order)
        return [
            "connected": auth.isConnected,
            "library_playable": s.library.count,
            "spotify_total": s.spotifyTotal,
            "remaining": s.order.count,
            "played_this_round": s.played.count,
            "round": s.cycle,
            "duplicates_in_bag": s.order.count - orderSet.count,
            "played_still_in_bag": orderSet.intersection(s.played).count,
            "bag_plus_played_equals_library": orderSet.union(s.played) == Set(s.library.keys),
            "playlist": s.playlistID ?? "",
            "next": s.order.prefix(5).compactMap { s.library[$0].map { "\($0.name) · \($0.artists)" } },
        ]
    }
}

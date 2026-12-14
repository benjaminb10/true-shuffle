import Foundation

enum APIError: LocalizedError {
    case http(Int, String)
    case rateLimited(Int)
    case noDevice
    case premiumRequired

    var errorDescription: String? {
        switch self {
        case .http(let c, let m): return "Spotify error \(c) \(m)"
        case .rateLimited(let s): return "Spotify is rate limiting, retrying in \(max(1, s / 60)) min."
        case .noDevice: return "No Spotify device is on. Open Spotify on your Mac, phone or speaker."
        case .premiumRequired: return "Remote playback requires Spotify Premium."
        }
    }
}

// MARK: Models (lenient fields: Spotify keeps evolving its responses)

struct SArtist: Decodable { let name: String }
struct SLinked: Decodable { let uri: String? }
struct SExternalIDs: Decodable { let isrc: String? }
struct STrack: Decodable {
    let id: String?
    let uri: String?
    let name: String?
    let artists: [SArtist]?
    let is_local: Bool?
    let linked_from: SLinked?
    let type: String?
    let external_ids: SExternalIDs?

    /// The "original" URI (before market relinking).
    var canonicalURI: String? { linked_from?.uri ?? uri }
    var artistLine: String { (artists ?? []).map(\.name).joined(separator: ", ") }
}
struct SavedItem: Decodable { let added_at: String?; let track: STrack? }
struct SavedPage: Decodable { let items: [SavedItem]; let total: Int; let next: String? }

struct PlayHistoryItem: Decodable { let track: STrack?; let played_at: String? }
struct Cursors: Decodable { let after: String?; let before: String? }
struct RecentPage: Decodable { let items: [PlayHistoryItem]; let cursors: Cursors? }

struct SContext: Decodable { let uri: String?; let type: String? }
struct SDevice: Decodable { let id: String?; let name: String; let type: String; let is_active: Bool; let is_restricted: Bool? }
struct DevicesResp: Decodable { let devices: [SDevice] }
struct Playback: Decodable {
    let is_playing: Bool?
    let item: STrack?
    let context: SContext?
    let shuffle_state: Bool?
    let device: SDevice?
    let progress_ms: Int?
}

struct PlaylistEntry: Decodable {
    let item: STrack?
    let track: STrack?
    var uri: String? { (item ?? track)?.uri }
}
struct PlaylistItemsPage: Decodable { let items: [PlaylistEntry]; let total: Int?; let next: String? }
struct SOwner: Decodable { let id: String? }
struct SPlaylist: Decodable { let id: String; let name: String?; let owner: SOwner?; let snapshot_id: String? }
struct PlaylistsPage: Decodable { let items: [SPlaylist?]; let next: String? }
struct SUser: Decodable { let id: String; let display_name: String?; let product: String? }

// MARK: Client

final class SpotifyAPI {
    let auth: SpotifyAuth
    private(set) var cooldownUntil: Date?
    init(auth: SpotifyAuth) { self.auth = auth }

    private static let base = "https://api.spotify.com/v1"

    /// Request with handling for expired tokens (401), rate limits (429 + Retry-After) and transient failures.
    @discardableResult
    func call(_ method: String, _ path: String, query: [String: String] = [:], json: Any? = nil) async throws -> (Data, Int) {
        if let until = cooldownUntil, until > Date() {
            throw APIError.rateLimited(Int(until.timeIntervalSinceNow))
        }
        var comps = URLComponents(string: path.hasPrefix("http") ? path : Self.base + path)!
        if !query.isEmpty {
            comps.queryItems = (comps.queryItems ?? []) + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var refreshed = false
        var attempt = 0
        while true {
            attempt += 1
            var req = URLRequest(url: comps.url!)
            req.httpMethod = method
            req.timeoutInterval = 30
            req.setValue("Bearer \(try await auth.accessToken())", forHTTPHeaderField: "Authorization")
            if let json {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: json)
            } else if method != "GET" {
                req.setValue("0", forHTTPHeaderField: "Content-Length")
            }
            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await URLSession.shared.data(for: req)
            } catch {
                if attempt < 3 { try await Task.sleep(nanoseconds: 1_000_000_000); continue }
                throw error
            }
            let http = resp as! HTTPURLResponse
            let code = http.statusCode
            switch code {
            case 200..<300:
                return (data, code)
            case 401 where !refreshed:
                refreshed = true
                _ = try await auth.accessToken(forceRefresh: true)
                continue
            case 429:
                let wait = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5
                Log.write("429 on \(path), waiting \(wait) s")
                if wait <= 30 && attempt < 5 {
                    try await Task.sleep(nanoseconds: UInt64(wait + 1) * 1_000_000_000)
                    continue
                }
                cooldownUntil = Date().addingTimeInterval(TimeInterval(wait))
                throw APIError.rateLimited(wait)
            case 500...599 where attempt < 3:
                try await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            default:
                let body = String(data: data, encoding: .utf8) ?? ""
                if code == 404, body.contains("NO_ACTIVE_DEVICE") { throw APIError.noDevice }
                if code == 403, body.contains("PREMIUM_REQUIRED") { throw APIError.premiumRequired }
                throw APIError.http(code, String(body.prefix(300)))
            }
        }
    }

    func get<T: Decodable>(_ type: T.Type, _ path: String, query: [String: String] = [:]) async throws -> T {
        let (data, _) = try await call("GET", path, query: query)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: Library

    func savedTracksPage(offset: Int) async throws -> SavedPage {
        try await get(SavedPage.self, "/me/tracks", query: ["limit": "50", "offset": "\(offset)"])
    }

    /// Reads all Liked Songs (pages of 50, 4 requests in parallel).
    func allSavedTracks(progress: ((Int, Int) -> Void)? = nil) async throws -> (items: [SavedItem], total: Int) {
        let first = try await savedTracksPage(offset: 0)
        let total = first.total
        var pages: [Int: [SavedItem]] = [0: first.items]
        let offsets = Array(stride(from: 50, to: total, by: 50))
        var idx = 0
        while idx < offsets.count {
            let chunk = Array(offsets[idx..<min(idx + 4, offsets.count)])
            try await withThrowingTaskGroup(of: (Int, [SavedItem]).self) { g in
                for off in chunk { g.addTask { (off, try await self.savedTracksPage(offset: off).items) } }
                for try await (off, items) in g { pages[off] = items }
            }
            idx += chunk.count
            progress?(min(idx * 50 + 50, total), total)
        }
        let items = pages.keys.sorted().flatMap { pages[$0]! }
        return (items, total)
    }

    // MARK: Playback

    func playback() async throws -> Playback? {
        let (data, code) = try await call("GET", "/me/player", query: ["additional_types": "track", "market": "from_token"])
        if code == 204 || data.isEmpty { return nil }
        return try JSONDecoder().decode(Playback.self, from: data)
    }

    func recentlyPlayed(after: Int64?) async throws -> RecentPage {
        var q = ["limit": "50", "market": "from_token"]
        if let after { q["after"] = "\(after)" }
        return try await get(RecentPage.self, "/me/player/recently-played", query: q)
    }

    func devices() async throws -> [SDevice] {
        try await get(DevicesResp.self, "/me/player/devices").devices
    }

    func play(playlistURI: String, startURI: String?, deviceID: String?) async throws {
        var q: [String: String] = [:]
        if let deviceID { q["device_id"] = deviceID }
        let offset: [String: Any] = startURI.map { ["uri": $0] } ?? ["position": 0]
        try await call("PUT", "/me/player/play", query: q, json: ["context_uri": playlistURI, "offset": offset, "position_ms": 0])
    }

    func setShuffle(_ on: Bool, deviceID: String?) async throws {
        var q = ["state": on ? "true" : "false"]
        if let deviceID { q["device_id"] = deviceID }
        try await call("PUT", "/me/player/shuffle", query: q)
    }

    func next() async throws {
        try await call("POST", "/me/player/next")
    }

    // MARK: Playlist

    func me() async throws -> SUser { try await get(SUser.self, "/me") }

    func playlist(_ id: String) async throws -> SPlaylist? {
        do {
            return try await get(SPlaylist.self, "/playlists/\(id)", query: ["fields": "id,name,owner(id),snapshot_id"])
        } catch APIError.http(let c, _) where c == 404 || c == 403 {
            return nil
        }
    }

    func myPlaylists() async throws -> [SPlaylist] {
        var out: [SPlaylist] = []
        var offset = 0
        while offset < 2000 {
            let page = try await get(PlaylistsPage.self, "/me/playlists", query: ["limit": "50", "offset": "\(offset)"])
            out += page.items.compactMap { $0 }
            if page.next == nil { break }
            offset += 50
        }
        return out
    }

    func createPlaylist(name: String, description: String) async throws -> SPlaylist {
        let (data, _) = try await call("POST", "/me/playlists", json: ["name": name, "public": false, "description": description])
        return try JSONDecoder().decode(SPlaylist.self, from: data)
    }

    func renamePlaylist(_ id: String, name: String, description: String) async throws {
        try await call("PUT", "/playlists/\(id)", json: ["name": name, "description": description])
    }

    func playlistURIs(_ id: String) async throws -> [String] {
        var out: [String] = []
        var offset = 0
        while true {
            let page = try await get(PlaylistItemsPage.self, "/playlists/\(id)/items",
                                     query: ["limit": "100", "offset": "\(offset)", "additional_types": "track"])
            out += page.items.compactMap(\.uri)
            if page.next == nil || page.items.isEmpty { break }
            offset += 100
        }
        return out
    }

    func replacePlaylist(_ id: String, uris: [String]) async throws {
        try await call("PUT", "/playlists/\(id)/items", json: ["uris": Array(uris.prefix(100))])
    }

    func addToPlaylist(_ id: String, uris: [String]) async throws {
        for chunk in stride(from: 0, to: uris.count, by: 100).map({ Array(uris[$0..<min($0 + 100, uris.count)]) }) {
            try await call("POST", "/playlists/\(id)/items", json: ["uris": chunk])
        }
    }

    func removeFromPlaylist(_ id: String, uris: [String]) async throws {
        for chunk in stride(from: 0, to: uris.count, by: 100).map({ Array(uris[$0..<min($0 + 100, uris.count)]) }) {
            try await call("DELETE", "/playlists/\(id)/items", json: ["items": chunk.map { ["uri": $0] }])
        }
    }
}

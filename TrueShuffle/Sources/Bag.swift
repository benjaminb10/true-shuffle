import Foundation
import Security

/// Cryptographically secure random generator (SecRandomCopyBytes).
struct CryptoRNG: RandomNumberGenerator {
    mutating func next() -> UInt64 {
        var v: UInt64 = 0
        let status = withUnsafeMutableBytes(of: &v) { SecRandomCopyBytes(kSecRandomDefault, 8, $0.baseAddress!) }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return v
    }

    /// Uniform integer in 0...upper (no modulo bias).
    mutating func uniform(_ upper: Int) -> Int {
        Int(UInt64.random(in: 0...UInt64(upper), using: &self))
    }
}

/// Fisher-Yates shuffle using the cryptographic generator.
func fisherYates<T>(_ a: [T]) -> [T] {
    var a = a
    var rng = CryptoRNG()
    var i = a.count - 1
    while i > 0 {
        let j = rng.uniform(i)
        a.swapAt(i, j)
        i -= 1
    }
    return a
}

struct TrackInfo: Codable, Equatable {
    var uri: String
    var name: String
    var artists: String
    var addedAt: String
    var isrc: String?
}

/// Full state, saved to disk: it survives app relaunches and Mac restarts.
struct BagState: Codable {
    /// Library: every playable liked song (key = URI).
    var library: [String: TrackInfo] = [:]
    /// Total reported by Spotify (local and unavailable songs included).
    var spotifyTotal: Int = 0
    /// Bag: remaining songs, in draw order (the first one plays next).
    var order: [String] = []
    /// Songs already drawn this round.
    var played: [String] = []
    /// Most recently played songs across rounds (kept out of the start of a new round).
    var history: [String] = []
    var cycle: Int = 0
    var cycleStartedAt: Date = .distantPast
    var recentCursorMs: Int64?
    var playlistID: String?
    var lastFullSync: Date?
    var lastSync: Date?

    var remaining: Int { order.count }

    /// Moves upcoming songs (indices in the bag), like drag and drop.
    mutating func move(from: IndexSet, to: Int) {
        var items = order
        let moving = from.sorted().map { items[$0] }
        for i in from.sorted(by: >) { items.remove(at: i) }
        let dest = to - from.filter { $0 < to }.count
        items.insert(contentsOf: moving, at: max(0, min(dest, items.count)))
        order = items
    }

    /// Moves a song to the front of the bag.
    mutating func moveToFront(_ uri: String) {
        guard let i = order.firstIndex(of: uri) else { return }
        order.remove(at: i)
        order.insert(uri, at: 0)
    }
    var total: Int { library.count }

    // MARK: Bag operations

    /// First full draw.
    mutating func startFirstCycle() {
        order = fisherYates(Array(library.keys))
        played = []
        cycle = 1
        cycleStartedAt = .distantPast
    }

    /// New round: full draw, the most recently played songs are pushed into the second half.
    mutating func startNewCycle() {
        let all = Array(library.keys)
        let avoidCount = min(history.count, all.count / 2, 300)
        let avoid = Set(history.suffix(avoidCount)).intersection(all)
        var rest = fisherYates(all.filter { !avoid.contains($0) })
        var rng = CryptoRNG()
        let half = rest.count / 2
        for uri in fisherYates(Array(avoid)) {
            let pos = half + rng.uniform(rest.count - half)
            rest.insert(uri, at: pos)
        }
        order = rest
        played = []
        cycle += 1
        cycleStartedAt = Date()
    }

    /// Marks a song as played. Returns true if it was still in the bag.
    @discardableResult
    mutating func markPlayed(_ uri: String) -> Bool {
        guard let i = order.firstIndex(of: uri) else { return false }
        order.remove(at: i)
        played.append(uri)
        history.append(uri)
        if history.count > 1000 { history.removeFirst(history.count - 1000) }
        if order.isEmpty && !library.isEmpty { startNewCycle() }
        return true
    }

    /// Applies a new version of the library: unliked songs leave the bag,
    /// newly liked songs are inserted at a random position in the remaining bag.
    mutating func applyLibrary(_ newLib: [String: TrackInfo], spotifyTotal: Int) -> (added: Int, removed: Int) {
        let oldKeys = Set(library.keys)
        let newKeys = Set(newLib.keys)
        let removed = oldKeys.subtracting(newKeys)
        library = newLib
        self.spotifyTotal = spotifyTotal
        if cycle == 0 {
            startFirstCycle()
            return (newKeys.count, 0)
        }
        if !removed.isEmpty {
            order.removeAll { removed.contains($0) }
            played.removeAll { removed.contains($0) }
        }
        let known = Set(order).union(played)
        var rng = CryptoRNG()
        var added = 0
        for uri in fisherYates(Array(newKeys.subtracting(known))) {
            order.insert(uri, at: rng.uniform(order.count))
            added += 1
        }
        if order.isEmpty && !library.isEmpty { startNewCycle() }
        return (added, removed.count)
    }
}

enum Store {
    static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("True Shuffle", isDirectory: true)
        // Migrate data from the app's earlier name.
        let legacy = base.appendingPathComponent("Vrai Hasard", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: d.path), fm.fileExists(atPath: legacy.appendingPathComponent("etat.json").path) {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            try? fm.moveItem(at: legacy.appendingPathComponent("etat.json"), to: d.appendingPathComponent("state.json"))
        }
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var file: URL { dir.appendingPathComponent("state.json") }

    static func load() -> BagState {
        guard let data = try? Data(contentsOf: file) else { return BagState() }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(BagState.self, from: data)) ?? BagState()
    }

    static func save(_ s: BagState) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(s) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

enum Log {
    static let url: URL = {
        let d = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs")
        return d.appendingPathComponent("TrueShuffle.log")
    }()

    static func write(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        if CommandLine.arguments.contains("--cli") { FileHandle.standardError.write(line.data(using: .utf8)!) }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: url)
        }
    }
}

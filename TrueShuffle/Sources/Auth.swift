import Foundation
import Network
import CryptoKit
import Security
import AppKit

/// Spotify tokens, stored in the macOS Keychain.
struct Tokens: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
}

enum Keychain {
    static let service = Bundle.main.bundleIdentifier ?? "TrueShuffle"
    static let account = "spotify-tokens"

    static func load() -> Tokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Tokens.self, from: data)
    }

    static func save(_ tokens: Tokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "True Shuffle (Spotify)"
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func delete() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}

enum AuthError: LocalizedError {
    case noClientID, notConnected, cancelled, server(String)
    var errorDescription: String? {
        switch self {
        case .noClientID: return "The app has no Spotify Client ID (see README)."
        case .notConnected: return "Not connected to Spotify."
        case .cancelled: return "Sign-in cancelled."
        case .server(let m): return "Spotify: \(m)"
        }
    }
}

/// OAuth 2 sign-in with PKCE (no secret in the app), redirected to a loopback address.
final class SpotifyAuth {
    static let port: UInt16 = 43821
    static let redirectURI = "http://127.0.0.1:43821/callback"
    static let scopes = [
        "user-library-read", "playlist-modify-private", "playlist-read-private",
        "user-read-recently-played", "user-read-playback-state", "user-modify-playback-state",
    ]

    static var clientID: String? {
        let v = Bundle.main.object(forInfoDictionaryKey: "SpotifyClientID") as? String
        guard let v, !v.isEmpty, !v.hasPrefix("$(") else { return nil }
        return v
    }

    private var tokens: Tokens? = Keychain.load()
    var isConnected: Bool { tokens != nil }

    // MARK: Sign-in

    /// Starts sign-in. `open` receives the URL to open (default browser, or printed on the command line).
    func login(open: (URL) -> Void) async throws {
        guard let clientID = Self.clientID else { throw AuthError.noClientID }
        let verifier = Self.randomString(64)
        let challenge = Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomString(24)

        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "state", value: state),
            .init(name: "scope", value: Self.scopes.joined(separator: " ")),
        ]
        let server = LoopbackServer(port: Self.port)
        let waiter = Task { try await server.waitForCallback() }
        try await Task.sleep(nanoseconds: 200_000_000)
        open(c.url!)
        let params = try await waiter.value
        if let err = params["error"] { throw AuthError.server(err) }
        guard params["state"] == state, let code = params["code"] else { throw AuthError.cancelled }

        let t = try await tokenRequest([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
        ], previousRefresh: nil)
        tokens = t
        Keychain.save(t)
    }

    func logout() {
        tokens = nil
        Keychain.delete()
    }

    /// A valid access token, refreshed when needed.
    func accessToken(forceRefresh: Bool = false) async throws -> String {
        if tokens == nil { tokens = Keychain.load() }
        guard let t = tokens else { throw AuthError.notConnected }
        if !forceRefresh, t.expiresAt.timeIntervalSinceNow > 60 { return t.accessToken }
        guard let clientID = Self.clientID else { throw AuthError.noClientID }
        let fresh = try await tokenRequest([
            "grant_type": "refresh_token",
            "refresh_token": t.refreshToken,
            "client_id": clientID,
        ], previousRefresh: t.refreshToken)
        tokens = fresh
        Keychain.save(fresh)
        return fresh.accessToken
    }

    private func tokenRequest(_ form: [String: String], previousRefresh: String?) async throws -> Tokens {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\(Self.formEncode($0.value))" }.joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        struct R: Decodable { let access_token: String; let refresh_token: String?; let expires_in: Int }
        guard code == 200, let r = try? JSONDecoder().decode(R.self, from: data) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if body.contains("invalid_grant") && previousRefresh != nil { logout() }
            throw AuthError.server("token refused (\(code)) \(body.prefix(200))")
        }
        guard let refresh = r.refresh_token ?? previousRefresh else { throw AuthError.server("no refresh token") }
        return Tokens(accessToken: r.access_token, refreshToken: refresh, expiresAt: Date().addingTimeInterval(TimeInterval(r.expires_in)))
    }

    // MARK: Helpers

    static func randomString(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var rng = CryptoRNG()
        return String((0..<n).map { _ in chars[Int(rng.next() % UInt64(chars.count))] })
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

/// Tiny HTTP server on 127.0.0.1 that waits for a single /callback.
final class LoopbackServer {
    let port: UInt16
    init(port: UInt16) { self.port = port }

    func waitForCallback(timeout: TimeInterval = 600) async throws -> [String: String] {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "trueshuffle.loopback")

        return try await withCheckedThrowingContinuation { cont in
            var done = false
            func finish(_ r: Result<[String: String], Error>) {
                queue.async {
                    guard !done else { return }
                    done = true
                    listener.cancel()
                    cont.resume(with: r)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                    let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let firstLine = text.components(separatedBy: "\r\n").first ?? ""
                    let parts = firstLine.split(separator: " ")
                    let path = parts.count > 1 ? String(parts[1]) : ""
                    guard path.hasPrefix("/callback") else {
                        let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    var out: [String: String] = [:]
                    URLComponents(string: "http://x" + path)?.queryItems?.forEach { out[$0.name] = $0.value ?? "" }
                    let ok = out["code"] != nil
                    let html = """
                    <!doctype html><html lang="en"><meta charset="utf-8"><title>True Shuffle</title>
                    <body style="font-family:-apple-system,sans-serif;background:#121212;color:#fff;display:flex;align-items:center;justify-content:center;height:100vh;margin:0">
                    <div style="text-align:center"><h1 style="font-size:28px">\(ok ? "True Shuffle is connected to Spotify" : "Sign-in refused")</h1>
                    <p style="color:#b3b3b3">You can close this tab and go back to the menu bar.</p></div></body></html>
                    """
                    let body = html.data(using: .utf8)!
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    conn.send(content: head.data(using: .utf8)! + body, completion: .contentProcessed { _ in
                        conn.cancel()
                        finish(.success(out))
                    })
                }
            }
            listener.stateUpdateHandler = { st in
                if case .failed(let e) = st { finish(.failure(e)) }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.failure(AuthError.cancelled)) }
        }
    }
}

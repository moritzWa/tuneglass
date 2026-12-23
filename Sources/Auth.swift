import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

struct StoredTokens: Codable {
    var access: String
    var refresh: String
    var expires: Date
}

enum Keychain {
    static let service = "com.moritz.tuneglass"
    static let account = "spotify-tokens"

    static func load() -> StoredTokens? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(StoredTokens.self, from: data)
    }

    static func save(_ tokens: StoredTokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func clear() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let expiresIn: Int
}

@MainActor
final class SpotifyAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// The fake-data fixture (TUNEGLASS_FIXTURE) never reads the Keychain, so test builds cannot trigger its access prompt.
    private(set) var tokens: StoredTokens? = ProcessInfo.processInfo.environment["TUNEGLASS_FIXTURE"] == nil ? Keychain.load() : nil
    private var session: ASWebAuthenticationSession?
    private var refreshTask: Task<StoredTokens, Error>?
    var anchor: () -> NSWindow = { NSApp.keyWindow ?? NSWindow() }

    var isSignedIn: Bool { tokens != nil }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor() }

    private static func randomString(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<n).map { _ in chars.randomElement()! })
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func signIn() async throws {
        let verifier = Self.randomString(96)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomString(16)
        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: Config.clientID),
            .init(name: "redirect_uri", value: Config.redirectURI), .init(name: "scope", value: Config.scopes),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "code_challenge", value: challenge),
            .init(name: "state", value: state),
        ]
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: c.url!, callbackURLScheme: Config.redirectScheme) { url, error in
                if let url { cont.resume(returning: url) } else { cont.resume(throwing: error ?? SpotifyError.authFailed("Sign in cancelled")) }
            }
            s.presentationContextProvider = self
            session = s
            if !s.start() { cont.resume(throwing: SpotifyError.authFailed("Could not open the Spotify sign in")) }
        }
        session = nil
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let err = items.first(where: { $0.name == "error" })?.value { throw SpotifyError.authFailed("Spotify: \(err)") }
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value
        else { throw SpotifyError.authFailed("Sign in failed") }
        let t = try await Self.token(form: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": Config.redirectURI,
            "client_id": Config.clientID, "code_verifier": verifier,
        ], previousRefresh: nil)
        store(t)
    }

    func signOut() {
        tokens = nil
        Keychain.clear()
    }

    private func store(_ t: StoredTokens) {
        tokens = t
        Keychain.save(t)
    }

    func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard let current = tokens else { throw SpotifyError.notSignedIn }
        if !forceRefresh && current.expires.timeIntervalSinceNow > 60 { return current.access }
        if let refreshTask { return try await refreshTask.value.access }
        let task = Task { () throws -> StoredTokens in
            try await Self.token(form: [
                "grant_type": "refresh_token", "refresh_token": current.refresh, "client_id": Config.clientID,
            ], previousRefresh: current.refresh)
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            let t = try await task.value
            store(t)
            return t.access
        } catch {
            if case SpotifyError.http(400, _) = error { signOut() }
            throw error
        }
    }

    private nonisolated static func token(form: [String: String], previousRefresh: String?) async throws -> StoredTokens {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        req.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw SpotifyError.http(code == 400 ? 400 : code, String(data: data, encoding: .utf8) ?? "")
        }
        let r = try spotifyDecoder.decode(TokenResponse.self, from: data)
        guard let refresh = r.refreshToken ?? previousRefresh else { throw SpotifyError.authFailed("No refresh token") }
        return StoredTokens(access: r.accessToken, refresh: refresh, expires: Date().addingTimeInterval(TimeInterval(r.expiresIn)))
    }
}

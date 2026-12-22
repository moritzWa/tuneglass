import AppKit
import Foundation
import Security

struct SCCredentials: Codable {
    var token: String
    var clientID: String?
    var userID: Int?
}

enum SCKeychain {
    static let service = "com.moritz.tuneglass"
    static let account = "soundcloud"

    static func load() -> SCCredentials? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(SCCredentials.self, from: data)
    }

    static func save(_ creds: SCCredentials) {
        guard let data = try? JSONEncoder().encode(creds) else { return }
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

enum SCError: Error, LocalizedError {
    case notConnected, expired, notPlayable, http(Int)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Connect SoundCloud from the Tuneglass menu"
        case .expired: return "SoundCloud login expired. Open soundcloud.com in Chrome, then reconnect from the menu"
        case .notPlayable: return "That track is not playable"
        case .http(let c): return "SoundCloud error \(c)"
        }
    }
}

/// Reads the signed-in session from a soundcloud.com tab in Chrome through Chrome's AppleScript
/// "execute javascript". Needs View > Developer > Allow JavaScript from Apple Events, and never launches Chrome.
enum ChromeImport {
    enum Result { case found(token: String, clientID: String?), unavailable, denied }

    static let js = "(function(){try{var c=document.cookie.split(';').map(function(s){return s.trim()}).find(function(s){return s.indexOf('oauth_token=')==0});if(!c)return '';var tok=decodeURIComponent(c.substring(12));var cid='';performance.getEntriesByType('resource').forEach(function(e){if(e.name.indexOf('api-v2.soundcloud.com')>=0&&e.name.indexOf('client_id=')>=0){cid=e.name.split('client_id=')[1].split('&')[0]}});return tok+'|'+cid}catch(e){return ''}})()"

    static func run() async -> Result {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty else { return .unavailable }
        let script = """
        tell application "Google Chrome"
         repeat with w in windows
          repeat with t in tabs of w
           if (URL of t) contains "soundcloud.com" then
            set r to execute t javascript "\(js)"
            if r is not missing value and r is not "" then return r
           end if
          end repeat
         end repeat
        end tell
        return ""
        """
        return await Task.detached { () -> Result in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            do { try p.run() } catch { return .unavailable }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: killer)
            p.waitUntilExit()
            killer.cancel()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let errors = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            if errors.contains("-1743") { return .denied }
            guard let parsed = SCWeb.parseImport(text) else { return .unavailable }
            return .found(token: parsed.token, clientID: parsed.clientID)
        }.value
    }
}

@MainActor
final class SoundCloudService {
    private(set) var creds: SCCredentials?
    private let persist: Bool
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    var isConnected: Bool { creds != nil }

    init() {
        let env = ProcessInfo.processInfo.environment
        if let t = env["TUNEGLASS_SC_TOKEN"], !t.isEmpty {
            creds = SCCredentials(token: t, clientID: env["TUNEGLASS_SC_CLIENT"], userID: nil)
            persist = false
        } else {
            creds = SCKeychain.load()
            persist = true
        }
    }

    private func save() {
        guard persist, let creds else { return }
        SCKeychain.save(creds)
    }

    /// Returns what happened so the caller can tell "no SoundCloud tab" from "macOS said no".
    func connectFromChrome() async -> ChromeImport.Result {
        let result = await ChromeImport.run()
        if case .found(let token, let cid) = result {
            creds = SCCredentials(token: token, clientID: cid ?? creds?.clientID, userID: creds?.userID)
            save()
        }
        return result
    }

    func disconnect() {
        creds = nil
        if persist { SCKeychain.clear() }
    }

    private func refresh() async -> Bool {
        if case .found(let token, let cid) = await ChromeImport.run() {
            let changed = token != creds?.token || (cid != nil && cid != creds?.clientID)
            creds = SCCredentials(token: token, clientID: cid ?? creds?.clientID, userID: creds?.userID)
            save()
            if changed { return true }
        }
        if let id = await SCWeb.discoverClientID(), id != creds?.clientID {
            creds?.clientID = id
            save()
            return true
        }
        return false
    }

    /// authed: false sends only the client id, which is enough for public data and for stream links.
    private func get(_ target: String, query: [String: String] = [:], retry: Bool = true, authed: Bool = true) async throws -> Data {
        guard var c = creds else { throw SCError.notConnected }
        if c.clientID == nil {
            c.clientID = await SCWeb.discoverClientID()
            creds = c
            save()
        }
        guard let cid = c.clientID else { throw SCError.http(0) }
        guard var comps = URLComponents(string: target.hasPrefix("http") ? target : "https://api-v2.soundcloud.com" + target) else { throw SCError.http(0) }
        var items = comps.queryItems ?? []
        for (k, v) in query.sorted(by: { $0.key < $1.key }) { items.append(URLQueryItem(name: k, value: v)) }
        if !items.contains(where: { $0.name == "client_id" }) { items.append(URLQueryItem(name: "client_id", value: cid)) }
        comps.queryItems = items
        guard let url = comps.url else { throw SCError.http(0) }
        var req = URLRequest(url: url)
        if authed { req.setValue("OAuth \(c.token)", forHTTPHeaderField: "Authorization") }
        req.setValue(SCWeb.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://soundcloud.com", forHTTPHeaderField: "Origin")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 {
            guard authed else { throw SCError.expired }
            // The login is a 24 hour token. Renew it from a SoundCloud tab in Chrome; failing that, public data still works without it.
            if retry, await refresh() { return try await get(target, query: query, retry: false) }
            return try await get(target, query: query, retry: false, authed: false)
        }
        guard (200..<300).contains(code) else { throw SCError.http(code) }
        return data
    }

    private func me() async throws -> SCMe {
        let me = try decoder.decode(SCMe.self, from: try await get("/me"))
        creds?.userID = me.id
        save()
        return me
    }

    /// Likes first, then the playlists on /you/sets (created, liked and albums).
    func collections() async throws -> [MusicCollection] {
        do { return try await libraryCollections() } catch SCError.expired {
            guard let uid = creds?.userID else { throw SCError.expired }
            return try await publicCollections(uid)
        }
    }

    /// Without a valid login: the user's own and liked playlists, which are public. Albums and the likes count are missing.
    private func publicCollections(_ uid: Int) async throws -> [MusicCollection] {
        var out = [MusicCollection(id: MusicCollection.scLikesID, name: "Likes", kind: .liked, imageURL: nil,
                                   count: nil, owner: nil, provider: "soundcloud")]
        var seen = Set<Int>()
        var next: String? = "/users/\(uid)/playlists_without_albums?limit=50"
        var pages = 0
        while let href = next, pages < 4 {
            let page = try decoder.decode(SCPage<SCPlaylist>.self, from: try await get(href))
            for p in page.collection.compactMap(\.value) where seen.insert(p.id).inserted { out.append(MusicCollection(p)) }
            next = page.nextHref
            pages += 1
        }
        next = "/users/\(uid)/playlist_likes?limit=50"
        pages = 0
        while let href = next, pages < 4 {
            let page = try decoder.decode(SCPage<SCLibraryItem>.self, from: try await get(href))
            for p in page.collection.compactMap({ $0.value?.playlist }) where seen.insert(p.id).inserted { out.append(MusicCollection(p)) }
            next = page.nextHref
            pages += 1
        }
        return out
    }

    private func libraryCollections() async throws -> [MusicCollection] {
        let me = try await me()
        var out = [MusicCollection(id: MusicCollection.scLikesID, name: "Likes", kind: .liked, imageURL: nil,
                                   count: me.likesCount, owner: nil, provider: "soundcloud")]
        var seen = Set<Int>()
        var next: String? = "/me/library/all?limit=50"
        var pages = 0
        while let href = next, pages < 6 {
            let page = try decoder.decode(SCPage<SCLibraryItem>.self, from: try await get(href))
            for item in page.collection.compactMap(\.value) {
                if let p = item.playlist, seen.insert(p.id).inserted { out.append(MusicCollection(p)) }
            }
            next = page.nextHref
            pages += 1
        }
        return out
    }

    func tracks(for c: MusicCollection) async throws -> [SCTrack] {
        if c.id == MusicCollection.scLikesID {
            let known = creds?.userID
            let uid: Int
            if let known { uid = known } else { uid = try await me().id }
            var out: [SCTrack] = []
            var next: String? = "/users/\(uid)/track_likes?limit=50"
            var pages = 0
            while let href = next, pages < 4 {
                let page = try decoder.decode(SCPage<SCLike>.self, from: try await get(href))
                out += page.collection.compactMap { $0.value?.track }
                next = page.nextHref
                pages += 1
            }
            return out
        }
        guard let id = c.id.split(separator: ":").last else { throw SCError.notPlayable }
        let playlist = try decoder.decode(SCPlaylist.self, from: try await get("/playlists/\(id)"))
        let listed = playlist.trackList
        let stubs = listed.filter(\.needsHydration).map(\.id)
        var full: [Int: SCTrack] = [:]
        var i = 0
        while i < stubs.count {
            let ids = stubs[i..<min(i + 40, stubs.count)].map(String.init).joined(separator: ",")
            let batch = try decoder.decode([Lossy<SCTrack>].self, from: try await get("/tracks", query: ["ids": ids]))
            for t in batch.compactMap(\.value) { full[t.id] = t }
            i += 40
        }
        return listed.map { full[$0.id] ?? $0 }
    }

    func streamURL(for track: SCTrack) async throws -> URL {
        guard let transcoding = track.transcoding else { throw SCError.notPlayable }
        var query: [String: String] = [:]
        if let a = track.trackAuthorization { query["track_authorization"] = a }
        struct Stream: Decodable { let url: String }
        // Geo-blocked and Go+ tracks answer 403 or 404 here; that means "skip this track", not "log in again".
        func fetch() async throws -> Data { try await get(transcoding.url, query: query, authed: false) }
        let data: Data
        do { data = try await fetch() } catch SCError.expired {
            guard let id = await SCWeb.discoverClientID(), id != creds?.clientID else { throw SCError.notPlayable }
            creds?.clientID = id
            save()
            do { data = try await fetch() } catch { throw SCError.notPlayable }
        } catch SCError.http { throw SCError.notPlayable }
        guard let s = try? JSONDecoder().decode(Stream.self, from: data), let url = URL(string: s.url) else { throw SCError.notPlayable }
        return url
    }
}

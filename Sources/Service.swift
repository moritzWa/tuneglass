import AppKit
import Foundation

protocol MusicService: AnyObject {
    func playbackState() async throws -> PlaybackState?
    func collections() async throws -> [MusicCollection]
    func recentContextURIs() async throws -> [String]
    func resolvePlaylist(uri: String) async throws -> MusicCollection?
    func playlistsInLibrary(_ ids: [String]) async throws -> Set<String>
    func play(_ c: MusicCollection) async throws
    func resume() async throws
    func pause() async throws
    func next() async throws
    func previous() async throws
    func seek(ms: Int) async throws
    func setShuffle(_ on: Bool) async throws
    func setVolume(_ percent: Int) async throws
    func isLiked(uri: String) async throws -> Bool
    func setLiked(uri: String, _ liked: Bool) async throws
}

final class SpotifyService: MusicService {
    private let auth: SpotifyAuth
    private var userID: String?
    private let base = "https://api.spotify.com/v1"

    init(auth: SpotifyAuth) { self.auth = auth }

    @discardableResult
    private func send(_ method: String, _ path: String, query: [String: String] = [:], json: [String: Any]? = nil) async throws -> (Int, Data) {
        var comps = URLComponents(string: base + path)!
        if !query.isEmpty { comps.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        for attempt in 0..<2 {
            var req = URLRequest(url: comps.url!)
            req.httpMethod = method
            req.timeoutInterval = 15
            req.setValue("Bearer \(try await auth.accessToken(forceRefresh: attempt == 1))", forHTTPHeaderField: "Authorization")
            if let json {
                req.httpBody = try JSONSerialization.data(withJSONObject: json)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as! HTTPURLResponse
            let code = http.statusCode
            if code == 401 && attempt == 0 { continue }
            if code == 429 { throw SpotifyError.rateLimited(Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5) }
            if code >= 400 { throw Self.error(code, data) }
            return (code, data)
        }
        throw SpotifyError.notSignedIn
    }

    private static func error(_ code: Int, _ data: Data) -> SpotifyError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let err = obj?["error"] as? [String: Any]
        let reason = err?["reason"] as? String ?? ""
        let message = err?["message"] as? String ?? ""
        if reason == "NO_ACTIVE_DEVICE" || (code == 404 && message.localizedCaseInsensitiveContains("device")) { return .noDevice }
        if reason == "PREMIUM_REQUIRED" { return .premiumRequired }
        if message.localizedCaseInsensitiveContains("restriction violated") { return .restricted }
        return .http(code, message)
    }

    private func get<T: Decodable>(_ path: String, query: [String: String] = [:], as: T.Type = T.self) async throws -> T {
        let (_, data) = try await send("GET", path, query: query)
        return try spotifyDecoder.decode(T.self, from: data)
    }

    func playbackState() async throws -> PlaybackState? {
        let (code, data) = try await send("GET", "/me/player", query: ["additional_types": "track,episode"])
        if code == 204 || data.isEmpty { return nil }
        return try spotifyDecoder.decode(PlaybackState.self, from: data)
    }

    private func me() async throws -> String {
        if let userID { return userID }
        let m: MeResponse = try await get("/me")
        userID = m.id
        return m.id
    }

    func collections() async throws -> [MusicCollection] {
        var out: [MusicCollection] = []
        var offset = 0
        while offset < 400 {
            let page: Page<PlaylistSummary> = try await get("/me/playlists", query: ["limit": "50", "offset": String(offset)])
            out += page.items.compactMap(\.value).map { MusicCollection($0) }
            if page.next == nil { break }
            offset += 50
        }
        let id = try await me()
        let saved: SavedTracksPage? = try? await get("/me/tracks", query: ["limit": "1"])
        let liked = MusicCollection(id: "spotify:user:\(id):collection", name: "Liked Songs", kind: .liked, imageURL: nil, count: saved?.total, owner: nil)
        return [liked] + out
    }

    func recentContextURIs() async throws -> [String] {
        let h: HistoryPage = try await get("/me/player/recently-played", query: ["limit": "50"])
        return Recents.contexts(from: h.items)
    }

    /// Spotify-made playlists (editorial, Made for You, Radio, Blends) are missing from /me/playlists
    /// but their metadata is readable by id and they can be played by URI.
    func resolvePlaylist(uri: String) async throws -> MusicCollection? {
        guard let id = uri.split(separator: ":").last else { return nil }
        let p: PlaylistSummary = try await get("/playlists/\(id)", query: ["fields": "id,name,uri,images,items(total),tracks(total),owner(display_name)"])
        return MusicCollection(p, showOwner: true)
    }

    /// Which of these playlist ids the user has saved (including Spotify-made ones the listing hides).
    func playlistsInLibrary(_ ids: [String]) async throws -> Set<String> {
        var out = Set<String>()
        var i = 0
        while i < ids.count {
            let part = Array(ids[i..<min(i + 40, ids.count)])
            let uris = part.map { "spotify:playlist:" + $0 }.joined(separator: ",")
            let flags: [Bool] = try await get("/me/library/contains", query: ["uris": uris])
            for (k, f) in flags.enumerated() where f && k < part.count { out.insert(part[k]) }
            i += 40
        }
        return out
    }

    private func devices() async throws -> [SpotifyDevice] {
        let r: DevicesResponse = try await get("/me/player/devices")
        return r.devices
    }

    private func launchSpotify() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }

    private func wakeDevice() async throws -> String {
        var list = try await devices()
        if list.isEmpty {
            launchSpotify()
            for _ in 0..<15 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                list = try await devices()
                if !list.isEmpty { break }
            }
        }
        let pick = list.first(where: { $0.isActive }) ?? list.first(where: { $0.type == "Computer" }) ?? list.first
        guard let id = pick?.id else { throw SpotifyError.noDevice }
        return id
    }

    private func playBody(_ body: [String: Any]) async throws {
        do {
            try await send("PUT", "/me/player/play", json: body)
        } catch SpotifyError.noDevice {
            let device = try await wakeDevice()
            try await send("PUT", "/me/player/play", query: ["device_id": device], json: body)
        }
    }

    func play(_ c: MusicCollection) async throws {
        do {
            try await playBody(["context_uri": c.id])
        } catch SpotifyError.http(let code, _) where c.kind == .liked && (code == 400 || code == 404) {
            let page: SavedTracksPage = try await get("/me/tracks", query: ["limit": "50"])
            let uris = page.items.compactMap { $0.value?.track?.uri }
            try await playBody(["uris": uris])
        }
    }

    func resume() async throws {
        do { try await send("PUT", "/me/player/play") } catch SpotifyError.noDevice {
            let device = try await wakeDevice()
            try await send("PUT", "/me/player/play", query: ["device_id": device])
        }
    }

    func pause() async throws { try await send("PUT", "/me/player/pause") }
    func next() async throws { try await send("POST", "/me/player/next") }
    func previous() async throws { try await send("POST", "/me/player/previous") }
    func seek(ms: Int) async throws { try await send("PUT", "/me/player/seek", query: ["position_ms": String(ms)]) }
    func setShuffle(_ on: Bool) async throws { try await send("PUT", "/me/player/shuffle", query: ["state": on ? "true" : "false"]) }

    func setVolume(_ percent: Int) async throws {
        try await send("PUT", "/me/player/volume", query: ["volume_percent": String(min(max(percent, 0), 100))])
    }

    func isLiked(uri: String) async throws -> Bool {
        let flags: [Bool] = try await get("/me/library/contains", query: ["uris": uri])
        return flags.first ?? false
    }

    func setLiked(uri: String, _ liked: Bool) async throws {
        try await send(liked ? "PUT" : "DELETE", "/me/library", query: ["uris": uri])
    }
}

/// Offline stand-in for layout checks: TUNEGLASS_FIXTURE=1.
final class FixtureService: MusicService {
    private let names = ["Deep Focus", "Discover Weekly", "Late Night Drive", "Gym", "Release Radar", "Coffee Table Jazz"]
    private let tracks: [(String, String, Int)] = [("Weightless", "Marconi Union", 480_000), ("Open Eye Signal", "Jon Hopkins", 470_000), ("Says", "Nils Frahm", 466_000)]
    private var context = "spotify:playlist:fx0"
    private var index = 0
    private var playing = true
    private var progress = 131_000
    private var shuffle = false
    private var volume = 60
    private var likedSet = Set<String>()

    func playbackState() async throws -> PlaybackState? {
        let t = tracks[index]
        let json = """
        {"is_playing":\(playing),"progress_ms":\(progress),"shuffle_state":\(shuffle),
         "context":{"type":"playlist","uri":"\(context)"},"device":{"id":"fx","name":"Fixture","type":"Computer","is_active":true,"volume_percent":\(volume)},
         "item":{"uri":"spotify:track:fx\(index)","name":"\(t.0)","duration_ms":\(t.2),"artists":[{"name":"\(t.1)"}],"album":{"name":"Fixture","images":[]}}}
        """
        return try spotifyDecoder.decode(PlaybackState.self, from: Data(json.utf8))
    }

    func collections() async throws -> [MusicCollection] {
        [MusicCollection(id: "spotify:user:fx:collection", name: "Liked Songs", kind: .liked, imageURL: nil, count: 1284, owner: nil)]
            + names.enumerated().map { MusicCollection(id: "spotify:playlist:fx\($0.offset)", name: $0.element, kind: .playlist, imageURL: nil, count: 30 + $0.offset * 17, owner: nil) }
    }

    func recentContextURIs() async throws -> [String] { [] }
    func resolvePlaylist(uri: String) async throws -> MusicCollection? {
        MusicCollection(id: uri, name: "Attention Booster", kind: .playlist, imageURL: nil, count: nil, owner: "Spotify")
    }
    func playlistsInLibrary(_ ids: [String]) async throws -> Set<String> { [] }
    func play(_ c: MusicCollection) async throws { context = c.id; index = 0; progress = 0; playing = true }
    func resume() async throws { playing = true }
    func pause() async throws { playing = false }
    func next() async throws { index = (index + 1) % tracks.count; progress = 0 }
    func previous() async throws { index = (index + tracks.count - 1) % tracks.count; progress = 0 }
    func seek(ms: Int) async throws { progress = ms }
    func setShuffle(_ on: Bool) async throws { shuffle = on }
    func setVolume(_ percent: Int) async throws { volume = percent }
    func isLiked(uri: String) async throws -> Bool { likedSet.contains(uri) }
    func setLiked(uri: String, _ liked: Bool) async throws { if liked { likedSet.insert(uri) } else { likedSet.remove(uri) } }
}

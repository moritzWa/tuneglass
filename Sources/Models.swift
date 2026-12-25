import Foundation

enum Config {
    static let clientID = "8028a16d61874a97ad198b8a9ea4bf00"
    static let redirectScheme = "tuneglass"
    static let redirectURI = "tuneglass://callback"
    static let scopes = [
        "user-read-playback-state", "user-modify-playback-state", "user-read-currently-playing",
        "user-read-recently-played", "playlist-read-private", "playlist-read-collaborative",
        "user-library-read", "user-library-modify",
    ].joined(separator: " ")
}

struct SpotifyImage: Codable, Hashable {
    let url: String
    let width: Int?
    let height: Int?
}

/// Smallest image that is at least `pixels` wide; otherwise the largest one.
func bestImage(_ images: [SpotifyImage]?, pixels: Int) -> URL? {
    guard let images, !images.isEmpty else { return nil }
    let sized = images.filter { $0.width != nil }.sorted { ($0.width ?? 0) < ($1.width ?? 0) }
    if let fit = sized.first(where: { ($0.width ?? 0) >= pixels }) { return URL(string: fit.url) }
    return URL(string: (sized.last ?? images[0]).url)
}

struct SpotifyArtist: Decodable { let name: String }
struct SpotifyAlbum: Decodable {
    let name: String?
    let images: [SpotifyImage]?
}
struct SpotifyShow: Decodable {
    let name: String?
    let publisher: String?
    let images: [SpotifyImage]?
}

struct SpotifyTrack: Decodable {
    let uri: String
    let name: String
    let durationMs: Int?
    let artists: [SpotifyArtist]?
    let album: SpotifyAlbum?
    let show: SpotifyShow?
    let images: [SpotifyImage]?

    var artistLine: String {
        if let artists, !artists.isEmpty { return artists.map(\.name).joined(separator: ", ") }
        return show?.publisher ?? show?.name ?? ""
    }
    func artURL(pixels: Int) -> URL? {
        bestImage(album?.images ?? images ?? show?.images, pixels: pixels)
    }
}

struct PlayContext: Decodable {
    let type: String
    let uri: String
}

struct SpotifyDevice: Decodable {
    let id: String?
    let name: String
    let type: String
    let isActive: Bool
    let volumePercent: Int?
}

struct PlaybackState: Decodable {
    let isPlaying: Bool
    let progressMs: Int?
    let item: SpotifyTrack?
    let context: PlayContext?
    let shuffleState: Bool?
    let device: SpotifyDevice?
}

struct DevicesResponse: Decodable { let devices: [SpotifyDevice] }

struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

struct Page<T: Decodable>: Decodable {
    let items: [Lossy<T>]
    let next: String?
    let total: Int?
}

struct CountBox: Decodable { let total: Int? }
struct OwnerBox: Decodable { let displayName: String? }

/// February 2026 renamed playlist `tracks` to `items`; both are accepted.
struct PlaylistSummary: Decodable {
    let id: String
    let name: String
    let uri: String
    let images: [SpotifyImage]?
    let items: CountBox?
    let tracks: CountBox?
    let owner: OwnerBox?
    var count: Int? { items?.total ?? tracks?.total }
}

struct HistoryItem: Decodable { let context: PlayContext? }
struct HistoryPage: Decodable { let items: [HistoryItem] }
struct MeResponse: Decodable { let id: String }
struct SavedTrack: Decodable { let track: SpotifyTrack? }
struct SavedTracksPage: Decodable {
    let items: [Lossy<SavedTrack>]
    let total: Int?
}

enum Source: String, Codable { case spotify, soundcloud }

struct MusicCollection: Identifiable, Codable, Hashable {
    enum Kind: String, Codable { case playlist, liked }
    let id: String
    var name: String
    var kind: Kind
    var imageURL: String?
    var count: Int?
    var owner: String?
    var provider: String?
    var source: Source { provider == "soundcloud" ? .soundcloud : .spotify }
}

extension MusicCollection {
    init(_ p: PlaylistSummary, showOwner: Bool = false) {
        self.init(id: p.uri, name: p.name, kind: .playlist,
                  imageURL: bestImage(p.images, pixels: 128)?.absoluteString, count: p.count,
                  owner: showOwner ? p.owner?.displayName : nil)
    }
}

struct NowPlaying: Equatable {
    var source: Source = .spotify
    /// SoundCloud playing in a Chrome tab, not in Tuneglass's own player: controlled by clicking the page's buttons.
    var browserTab = false
    var uri: String
    var title: String
    var artist: String
    var artURL: URL?
    var durationMs: Int
    var isPlaying: Bool
    var shuffle: Bool
    var contextURI: String?
    var deviceName: String?
    var baseProgressMs: Int
    var baseDate: Date
    /// 0...100 where the source reports it; nil when it cannot be read.
    var volume: Int?

    func progressMs(at date: Date) -> Int {
        guard isPlaying else { return min(baseProgressMs, durationMs) }
        let elapsed = Int(date.timeIntervalSince(baseDate) * 1000)
        return max(0, min(baseProgressMs + elapsed, durationMs))
    }

    init(source: Source, uri: String, title: String, artist: String, artURL: URL?, durationMs: Int, isPlaying: Bool,
         shuffle: Bool, contextURI: String?, deviceName: String?, baseProgressMs: Int, baseDate: Date, browserTab: Bool = false, volume: Int? = nil) {
        self.source = source
        self.browserTab = browserTab
        self.uri = uri
        self.title = title
        self.artist = artist
        self.artURL = artURL
        self.durationMs = durationMs
        self.isPlaying = isPlaying
        self.shuffle = shuffle
        self.contextURI = contextURI
        self.deviceName = deviceName
        self.baseProgressMs = baseProgressMs
        self.baseDate = baseDate
        self.volume = volume
    }

    init?(_ s: PlaybackState, now: Date = Date()) {
        guard let item = s.item else { return nil }
        uri = item.uri
        title = item.name
        artist = item.artistLine
        artURL = item.artURL(pixels: 192)
        durationMs = max(item.durationMs ?? 0, 1)
        isPlaying = s.isPlaying
        shuffle = s.shuffleState ?? false
        contextURI = s.context?.uri
        deviceName = s.device?.name
        baseProgressMs = s.progressMs ?? 0
        baseDate = now
        volume = s.device?.volumePercent
    }
}

enum Volume {
    static let step = 5

    static func stepped(_ current: Int, by delta: Int) -> Int { min(max(current + delta, 0), 100) }
}

/// Plays per collection, for ranking the recent list by how often it is used lately.
struct Usage: Codable, Equatable {
    var plays: [String: [Double]] = [:]
    static let halfLife: Double = 14 * 86400

    mutating func record(_ id: String, at now: Date = Date()) {
        var list = plays[id] ?? []
        list.append(now.timeIntervalSince1970)
        plays[id] = Array(list.suffix(30))
    }

    func score(_ id: String, now: Date = Date()) -> Double {
        let t = now.timeIntervalSince1970
        return (plays[id] ?? []).reduce(0) { $0 + pow(0.5, max(0, t - $1) / Usage.halfLife) }
    }
}

/// Which source the panel shows when Spotify and a SoundCloud browser tab can both be playing.
enum Following {
    enum Pick: Equatable { case spotify, tab }

    static func pick(spotify: NowPlaying?, tab: NowPlaying?, lastStarted: Source, shownTab: Bool) -> Pick {
        let sp = spotify?.isPlaying ?? false, tp = tab?.isPlaying ?? false
        if sp && tp { return lastStarted == .soundcloud ? .tab : .spotify }
        if tp { return .tab }
        if sp { return .spotify }
        if tab != nil && spotify == nil { return .tab }
        if tab != nil && shownTab { return .tab }
        return .spotify
    }
}

enum Recents {
    /// Alternate providers on the short home list so a richer Spotify history cannot hide SoundCloud.
    /// Keep each provider's ranking, start with the overall top item, and backfill if either runs out.
    static func mixedPreview(_ ranked: [MusicCollection], limit: Int) -> [MusicCollection] {
        guard limit > 0, let first = ranked.first else { return [] }
        let leading = ranked.filter { $0.source == first.source }
        let other = ranked.filter { $0.source != first.source }
        var result: [MusicCollection] = []
        var a = 0, b = 0
        while result.count < limit && (a < leading.count || b < other.count) {
            if a < leading.count { result.append(leading[a]); a += 1 }
            if result.count < limit, b < other.count { result.append(other[b]); b += 1 }
        }
        return result
    }

    /// Playable contexts in recently played order, duplicates kept (their count is a frequency signal).
    static func contexts(from history: [HistoryItem]) -> [String] {
        history.compactMap { $0.context?.uri }.filter(isPlayableContext)
    }

    static func unique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    static func counts(_ list: [String]) -> [String: Int] {
        list.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    /// The last played collection first, then the most used lately (Tuneglass plays plus Spotify history), across
    /// both services, then everything else in recency order.
    static func rank(all: [MusicCollection], mru: [String], seeded: [String], usage: Usage, seedCounts: [String: Int], now: Date = Date()) -> [MusicCollection] {
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        var out: [MusicCollection] = []
        func add(_ id: String) { if let c = byID[id], seen.insert(id).inserted { out.append(c) } }
        if let first = mru.first { add(first) }
        let position = Dictionary(mru.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let scored = all.map(\.id).compactMap { id -> (String, Double)? in
            let s = usage.score(id, now: now) + 0.25 * Double(seedCounts[id] ?? 0)
            return s > 0 ? (id, s) : nil
        }
        for (id, _) in scored.sorted(by: { a, b in
            a.1 != b.1 ? a.1 > b.1 : (position[a.0] ?? Int.max) < (position[b.0] ?? Int.max)
        }) { add(id) }
        for id in mru + seeded + all.map(\.id) { add(id) }
        return out
    }

    static func record(_ uri: String, in list: [String], limit: Int = 40) -> [String] {
        Array(([uri] + list.filter { $0 != uri }).prefix(limit))
    }

    /// Accepts spotify:playlist:ID or an open.spotify.com playlist link (with locale prefix and query).
    static func playlistURI(from text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            "^spotify:playlist:([A-Za-z0-9]{22})$",
            "^https?://open\\.spotify\\.com/(?:[A-Za-z\\-]+/)?playlist/([A-Za-z0-9]{22})(?:[/?#].*)?$",
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let match = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let r = Range(match.range(at: 1), in: t) else { continue }
            return "spotify:playlist:" + t[r]
        }
        return nil
    }

    static func isPlayableContext(_ uri: String) -> Bool {
        uri.hasPrefix("spotify:playlist:") || uri.hasSuffix(":collection")
    }

    /// Newest-first unique playlist / Liked Songs contexts from the recently played history.
    static func seeds(from history: [HistoryItem]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in history {
            guard let uri = item.context?.uri, isPlayableContext(uri), seen.insert(uri).inserted else { continue }
            out.append(uri)
        }
        return out
    }

    /// Locally used first, then Spotify's recently played, then the rest of the library.
    static func order(all: [MusicCollection], mru: [String], seeded: [String]) -> [MusicCollection] {
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        var out: [MusicCollection] = []
        for id in mru + seeded + all.map(\.id) {
            if let c = byID[id], seen.insert(id).inserted { out.append(c) }
        }
        return out
    }

    static func matching(_ list: [MusicCollection], query: String) -> [MusicCollection] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list }
        return list.filter { $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

enum SpotifyError: Error, LocalizedError {
    case notSignedIn
    case noDevice
    case premiumRequired
    case restricted
    case rateLimited(Int)
    case authFailed(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in to Spotify"
        case .noDevice: return "Open Spotify to play"
        case .premiumRequired: return "Spotify Premium is required"
        case .restricted: return "Spotify refused that command"
        case .rateLimited: return "Spotify is busy, try again"
        case .authFailed(let m): return m
        case .http(let code, let m): return m.isEmpty ? "Spotify error \(code)" : m
        }
    }
}

let spotifyDecoder: JSONDecoder = {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}()

/// Finds playlist ids in the Spotify desktop app's local cache. Spotify's Web API hides its own
/// playlists (Made for You, Radio, Blends, editorial) from apps, but the desktop app caches their ids.
/// Candidates are only trusted after the API confirms they are in the user's library.
enum PlaylistCacheScanner {
    static let needle = Array("spotify:playlist:".utf8)

    static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Spotify/PersistentCache")
    }

    private static func isBase62(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }

    static func ids(in data: Data) -> Set<String> {
        var out = Set<String>()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let n = raw.count
            var offset = 0
            while offset < n {
                let hit = needle.withUnsafeBytes { memmem(base + offset, n - offset, $0.baseAddress, needle.count) }
                guard let p = hit else { break }
                let start = base.distance(to: UnsafeRawPointer(p)) + needle.count
                offset = start
                guard start + 22 <= n else { break }
                let id = raw[start..<start + 22]
                guard id.allSatisfy(isBase62) else { continue }
                if start + 22 < n, isBase62(raw[start + 22]) { continue }
                out.insert(String(decoding: id, as: UTF8.self))
            }
        }
        return out
    }

    /// Scans files that changed since the last scan. `known` maps path to modification time.
    static func scan(root: URL, known: inout [String: Double]) -> Set<String> {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var found = Set<String>()
        for case let url as URL in walker {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                  let size = v.fileSize, size > 0, size < 400_000_000 else { continue }
            let mtime = v.contentModificationDate?.timeIntervalSince1970 ?? 0
            if known[url.path] == mtime { continue }
            if let data = try? Data(contentsOf: url, options: .alwaysMapped) { found.formUnion(ids(in: data)) }
            known[url.path] = mtime
        }
        return found
    }
}

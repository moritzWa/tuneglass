import Foundation

struct SCUser: Decodable, Hashable {
    let id: Int?
    let username: String?
    let avatarUrl: String?
}

struct SCFormat: Decodable, Hashable {
    let proto: String
    let mimeType: String
    enum CodingKeys: String, CodingKey { case proto = "protocol", mimeType }
}

struct SCTranscoding: Decodable, Hashable {
    let url: String
    let preset: String?
    let snipped: Bool?
    let format: SCFormat
}

struct SCMedia: Decodable, Hashable { let transcodings: [SCTranscoding]? }
struct SCPublisher: Decodable, Hashable { let artist: String? }

struct SCTrack: Decodable, Hashable {
    let id: Int
    let title: String?
    let duration: Int?
    let fullDuration: Int?
    let artworkUrl: String?
    let user: SCUser?
    let publisherMetadata: SCPublisher?
    let media: SCMedia?
    let trackAuthorization: String?
    let policy: String?
    let secretToken: String?

    /// Playlists list most tracks as bare ids; the details come from /tracks?ids=.
    var needsHydration: Bool { title == nil || media == nil }
    var artist: String { publisherMetadata?.artist ?? user?.username ?? "" }
    var durationMs: Int { max(fullDuration ?? duration ?? 0, 1) }

    /// Full-length stream AVPlayer can play: progressive MP3, else HLS MP3, else HLS AAC. Never previews or Opus.
    var transcoding: SCTranscoding? {
        let all = (media?.transcodings ?? []).filter { $0.snipped != true }
        func mime(_ t: SCTranscoding) -> String { t.format.mimeType.lowercased() }
        // Exact match: "audio/mpegurl" (the adaptive HLS master list) also starts with "audio/mpeg" but does not resolve.
        func isMP3(_ t: SCTranscoding) -> Bool { mime(t) == "audio/mpeg" || mime(t).hasPrefix("audio/mpeg;") }
        return all.first { $0.format.proto == "progressive" && isMP3($0) }
            ?? all.first { $0.format.proto == "hls" && isMP3($0) }
            ?? all.first { $0.format.proto == "hls" && mime($0).contains("mp4a") }
    }

    /// Only SoundCloud's official player handles its encrypted formats; never send these to AVPlayer.
    var needsWidget: Bool {
        transcoding == nil && (media?.transcodings ?? []).contains {
            $0.snipped != true && ["cbc-encrypted-hls", "ctr-encrypted-hls"].contains($0.format.proto)
        }
    }

    var isPlayable: Bool { policy != "BLOCK" && policy != "SNIP" && (transcoding != nil || needsWidget) }

    var widgetResourceURL: URL {
        var url = URLComponents(string: "https://api.soundcloud.com/tracks/\(id)")!
        if let secretToken { url.queryItems = [URLQueryItem(name: "secret_token", value: secretToken)] }
        return url.url!
    }

    func artURL(size: Int) -> URL? { scArtworkURL(artworkUrl ?? user?.avatarUrl, size: size) }
}

struct SCPlaylist: Decodable {
    let id: Int
    let title: String?
    let artworkUrl: String?
    let trackCount: Int?
    let isAlbum: Bool?
    let user: SCUser?
    let tracks: [Lossy<SCTrack>]?
    var trackList: [SCTrack] { tracks?.compactMap(\.value) ?? [] }
}

struct SCLibraryItem: Decodable { let type: String?; let playlist: SCPlaylist? }
struct SCLike: Decodable { let track: SCTrack? }
struct SCMe: Decodable { let id: Int; let likesCount: Int? }
struct SCPage<T: Decodable>: Decodable {
    let collection: [Lossy<T>]
    let nextHref: String?
}

/// SoundCloud artwork urls end in -large.jpg (100px); the CDN serves other sizes under the same name.
func scArtworkURL(_ raw: String?, size: Int) -> URL? {
    guard let raw, !raw.isEmpty else { return nil }
    let sized = raw.replacingOccurrences(of: "-large.", with: "-t\(size)x\(size).")
    return URL(string: sized)
}

extension MusicCollection {
    static let scLikesID = "soundcloud:likes"

    init(_ p: SCPlaylist) {
        let art = p.artworkUrl ?? p.trackList.first(where: { $0.artworkUrl != nil })?.artworkUrl ?? p.user?.avatarUrl
        self.init(id: "soundcloud:playlist:\(p.id)", name: p.title ?? "Untitled", kind: .playlist,
                  imageURL: scArtworkURL(art, size: 120)?.absoluteString,
                  count: p.trackCount ?? p.trackList.count, owner: nil, provider: "soundcloud")
    }
}

/// Play order for a SoundCloud collection. Shuffle keeps the current track first.
struct SCQueue {
    private(set) var tracks: [SCTrack]
    private(set) var order: [Int]
    private(set) var pos: Int
    private(set) var shuffle: Bool

    init(tracks: [SCTrack], shuffle: Bool = false, start: Int = 0) {
        self.tracks = tracks
        self.shuffle = shuffle
        order = Array(tracks.indices)
        pos = min(max(start, 0), max(tracks.count - 1, 0))
        if shuffle { applyShuffle() }
    }

    var current: SCTrack? { order.indices.contains(pos) ? tracks[order[pos]] : nil }
    var next: SCTrack? { pos + 1 < order.count ? tracks[order[pos + 1]] : nil }
    var hasNext: Bool { pos + 1 < order.count }

    mutating func advance() -> Bool {
        guard hasNext else { return false }
        pos += 1
        return true
    }

    mutating func back() -> Bool {
        guard pos > 0 else { return false }
        pos -= 1
        return true
    }

    mutating func setShuffle(_ on: Bool) {
        guard on != shuffle else { return }
        shuffle = on
        guard order.indices.contains(pos) else { return }
        if on { applyShuffle() } else {
            let cur = order[pos]
            order = Array(tracks.indices)
            pos = cur
        }
    }

    private mutating func applyShuffle() {
        guard order.indices.contains(pos) else { return }
        let cur = order[pos]
        var rest = Array(tracks.indices).filter { $0 != cur }
        rest.shuffle()
        order = [cur] + rest
        pos = 0
    }
}

enum SCWeb {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36"

    static func scriptURLs(in html: String) -> [URL] {
        guard let re = try? NSRegularExpression(pattern: "https://a-v2\\.sndcdn\\.com/assets/[A-Za-z0-9_.\\-]+\\.js") else { return [] }
        let ns = html as NSString
        return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).compactMap { URL(string: ns.substring(with: $0.range)) }
    }

    static func clientID(in js: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "client_id\\s*[:=]\\s*[\"']([A-Za-z0-9]{32})[\"']"),
              let m = re.firstMatch(in: js, range: NSRange(location: 0, length: (js as NSString).length)),
              let r = Range(m.range(at: 1), in: js) else { return nil }
        return String(js[r])
    }

    /// "token|clientid" as printed by the Chrome tab script; the client id may be empty.
    static func parseImport(_ s: String) -> (token: String, clientID: String?)? {
        let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, first.count >= 10,
              first.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else { return nil }
        let cid = parts.count > 1 ? String(parts[1]) : ""
        return (String(first), cid.count == 32 ? cid : nil)
    }

    static func fetchText(_ url: URL) async -> String? {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The web app's own client id, found in its script bundles (the newest bundles come last).
    static func discoverClientID() async -> String? {
        guard let html = await fetchText(URL(string: "https://soundcloud.com")!) else { return nil }
        for url in scriptURLs(in: html).reversed() {
            if let js = await fetchText(url), let id = clientID(in: js) { return id }
        }
        return nil
    }
}

/// What the SoundCloud web player in a Chrome tab reports through the browser's media session.
struct SCTabState: Decodable, Equatable {
    let t: String?
    let a: String?
    let i: String?
    let p: Bool?
    let n: Double?
    let d: Double?
    let u: String?
    /// Volume slider of the page, 0...1.
    var v: Double? = nil

    /// One JSON object per line, as printed by the tab script.
    static func parse(_ text: String) -> [SCTabState] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let s = try? JSONDecoder().decode(SCTabState.self, from: Data(line.utf8)), !(s.t ?? "").isEmpty else { return nil }
            return s
        }
    }

    /// The tab that is playing, else the first one that has a track loaded.
    static func choose(_ tabs: [SCTabState]) -> SCTabState? {
        tabs.first(where: { $0.p == true }) ?? tabs.first
    }
}

extension NowPlaying {
    init?(tab s: SCTabState, now: Date = Date()) {
        guard let title = s.t, !title.isEmpty else { return nil }
        let duration = Int(max(s.d ?? 0, 0) * 1000)
        self.init(source: .soundcloud, uri: "soundcloud:tab:\(title)", title: title, artist: s.a ?? "",
                  artURL: s.i.flatMap { URL(string: $0) }, durationMs: max(duration, 1), isPlaying: s.p ?? false, shuffle: false,
                  contextURI: nil, deviceName: "Chrome", baseProgressMs: Int(max(s.n ?? 0, 0) * 1000), baseDate: now, browserTab: true)
        volume = s.v.map { Int((min(max($0, 0), 1) * 100).rounded()) }
    }
}

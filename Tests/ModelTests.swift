import Foundation

func check(_ cond: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !cond() { print("FAIL line \(line): \(what)"); exit(1) }
}

extension SCTrack {
    init(id: Int) {
        self = try! spotifyDecoder.decode(SCTrack.self, from: Data("{\"id\":\(id)}".utf8))
    }
}

func collection(_ id: String, _ name: String) -> MusicCollection {
    MusicCollection(id: id, name: name, kind: .playlist, imageURL: nil, count: nil)
}

@main
struct ModelTests {
    static func main() throws {
        // playback state with a track, context and snake_case fields
        let json = """
        {"is_playing":true,"progress_ms":5000,"shuffle_state":true,
         "context":{"type":"playlist","uri":"spotify:playlist:abc"},
         "device":{"id":"d1","name":"MacBook","type":"Computer","is_active":true},
         "item":{"uri":"spotify:track:t1","name":"Weightless","duration_ms":480000,
                 "artists":[{"name":"Marconi Union"},{"name":"B"}],
                 "album":{"name":"Distance","images":[
                   {"url":"https://i/640","width":640,"height":640},
                   {"url":"https://i/300","width":300,"height":300},
                   {"url":"https://i/64","width":64,"height":64}]}}}
        """
        let state = try spotifyDecoder.decode(PlaybackState.self, from: Data(json.utf8))
        let now = Date()
        let np = NowPlaying(state, now: now)!
        check(np.title == "Weightless" && np.artist == "Marconi Union, B", "title and artists")
        check(np.artURL?.absoluteString == "https://i/300", "smallest image >= 192px")
        check(np.progressMs(at: now.addingTimeInterval(2)) == 7000, "progress interpolates while playing")
        check(np.progressMs(at: now.addingTimeInterval(9999)) == 480000, "progress clamps to duration")
        check(bestImage([SpotifyImage(url: "https://x/only", width: nil, height: nil)], pixels: 128)?.absoluteString == "https://x/only", "image without width")
        check(bestImage([], pixels: 128) == nil, "no images")

        // episode: no artists, show publisher and images
        let ep = """
        {"is_playing":false,"item":{"uri":"spotify:episode:e","name":"Ep","duration_ms":1000,"show":{"publisher":"Pub","images":[{"url":"https://s/1","width":300}]}}}
        """
        let eps = try spotifyDecoder.decode(PlaybackState.self, from: Data(ep.utf8))
        check(NowPlaying(eps)?.artist == "Pub" && NowPlaying(eps)?.artURL?.absoluteString == "https://s/1", "episode fallback")
        let empty = try spotifyDecoder.decode(PlaybackState.self, from: Data("{\"is_playing\":true}".utf8))
        check(NowPlaying(empty) == nil, "no item")

        // playlists: both the old tracks and the new items count field, one bad entry dropped
        let pl = """
        {"items":[
          {"id":"1","name":"A","uri":"spotify:playlist:1","images":[{"url":"https://p/1","width":null}],"items":{"total":12}},
          {"id":"2","name":"B","uri":"spotify:playlist:2","images":null,"tracks":{"total":7}},
          null,
          {"broken":true}],
         "next":null,"total":4}
        """
        let page = try spotifyDecoder.decode(Page<PlaylistSummary>.self, from: Data(pl.utf8))
        let cs = page.items.compactMap(\.value).map { MusicCollection($0) }
        check(cs.count == 2 && cs[0].count == 12 && cs[1].count == 7, "playlist counts and lossy items")
        check(cs[0].imageURL == "https://p/1" && cs[1].imageURL == nil, "playlist cover urls")

        // recents
        check(Recents.record("b", in: ["a", "b", "c"]) == ["b", "a", "c"], "record moves to front")
        let hist = """
        {"items":[{"context":{"type":"playlist","uri":"spotify:playlist:2"}},{"context":null},
                  {"context":{"type":"album","uri":"spotify:album:9"}},
                  {"context":{"type":"collection","uri":"spotify:user:u:collection"}},
                  {"context":{"type":"playlist","uri":"spotify:playlist:2"}},
                  {"context":{"type":"playlist","uri":"spotify:playlist:1"}}]}
        """
        let seeds = Recents.seeds(from: try spotifyDecoder.decode(HistoryPage.self, from: Data(hist.utf8)).items)
        check(seeds == ["spotify:playlist:2", "spotify:user:u:collection", "spotify:playlist:1"], "seeds unique, playlists and liked only")
        let all = [collection("spotify:playlist:1", "One"), collection("spotify:playlist:2", "Two"),
                   collection("spotify:playlist:3", "Three"), collection("spotify:user:u:collection", "Liked Songs")]
        let ordered = Recents.order(all: all, mru: ["spotify:playlist:3", "spotify:playlist:gone"], seeded: seeds).map(\.name)
        check(ordered == ["Three", "Two", "Liked Songs", "One"], "mru, then seeded, then rest; unknown ids dropped")
        check(Recents.matching(all, query: "  thr ").map(\.name) == ["Three"], "search is case and space tolerant")
        check(Recents.matching(all, query: "").count == 4, "empty query keeps all")

        // pasted links
        let want = "spotify:playlist:0GcZp4mVz0PCnZukfr3NIy"
        check(Recents.playlistURI(from: "https://open.spotify.com/playlist/0GcZp4mVz0PCnZukfr3NIy?si=abc123") == want, "https link with query")
        check(Recents.playlistURI(from: " https://open.spotify.com/intl-de/playlist/0GcZp4mVz0PCnZukfr3NIy ") == want, "locale prefix and spaces")
        check(Recents.playlistURI(from: "spotify:playlist:0GcZp4mVz0PCnZukfr3NIy") == want, "uri form")
        check(Recents.playlistURI(from: "https://open.spotify.com/album/0GcZp4mVz0PCnZukfr3NIy") == nil, "album is not a playlist")
        check(Recents.playlistURI(from: "attention booster") == nil, "plain text")

        // metadata of a Spotify-made playlist: no counts, owner shown
        let meta = """
        {"id":"0GcZp4mVz0PCnZukfr3NIy","name":"Attention Booster","uri":"spotify:playlist:0GcZp4mVz0PCnZukfr3NIy",
         "images":[{"url":"https://i/x","width":null,"height":null}],"owner":{"display_name":"Spotify"}}
        """
        let summary = try spotifyDecoder.decode(PlaylistSummary.self, from: Data(meta.utf8))
        let extra = MusicCollection(summary, showOwner: true)
        check(extra.name == "Attention Booster" && extra.owner == "Spotify" && extra.count == nil, "extra collection")
        let old = try JSONDecoder().decode(MusicCollection.self, from: Data("{\"id\":\"a\",\"name\":\"b\",\"kind\":\"playlist\"}".utf8))
        check(old.owner == nil, "cached collections without owner still decode")

        // desktop cache scanner
        let blob = Data("junk spotify:playlist:0GcZp4mVz0PCnZukfr3NIy\u{0}x spotify:playlist:short \u{1}spotify:playlist:37i9dQZF1DX3PFzdbtx1UsEXTRA spotify:playlist:37i9dQZF1DX1SBMQfWoBV6\n".utf8)
        check(PlaylistCacheScanner.ids(in: blob) == ["0GcZp4mVz0PCnZukfr3NIy", "37i9dQZF1DX1SBMQfWoBV6"], "scanner finds exact 22 char ids only")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tg-scan-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try blob.write(to: dir.appendingPathComponent("a.ldb"))
        var known: [String: Double] = [:]
        check(PlaylistCacheScanner.scan(root: dir, known: &known).count == 2 && known.count == 1, "first scan reads the file")
        check(PlaylistCacheScanner.scan(root: dir, known: &known).isEmpty, "unchanged file is skipped")
        try? FileManager.default.removeItem(at: dir)

        // SoundCloud: stream choice, stubs, artwork, queue, web helpers
        let trackJSON = """
        {"id":1,"title":"T","duration":30000,"full_duration":200000,"artwork_url":"https://i1.sndcdn.com/artworks-x-large.jpg",
         "user":{"id":9,"username":"uploader","avatar_url":"https://i1.sndcdn.com/avatars-y-large.jpg"},
         "publisher_metadata":{"artist":"Real Artist"},"track_authorization":"auth","policy":"MONETIZE",
         "media":{"transcodings":[
           {"url":"https://api/p-snip","preset":"mp3_0_0","snipped":true,"format":{"protocol":"progressive","mime_type":"audio/mpeg"}},
           {"url":"https://api/opus","preset":"opus_0_0","snipped":false,"format":{"protocol":"hls","mime_type":"audio/ogg; codecs=\\"opus\\""}},
           {"url":"https://api/hls-aac","preset":"aac_160k","snipped":false,"format":{"protocol":"hls","mime_type":"audio/mp4; codecs=\\"mp4a.40.2\\""}},
           {"url":"https://api/hls-mp3","preset":"mp3_0_0","snipped":false,"format":{"protocol":"hls","mime_type":"audio/mpeg"}},
           {"url":"https://api/prog","preset":"mp3_0_0","snipped":false,"format":{"protocol":"progressive","mime_type":"audio/mpeg"}}]}}
        """
        let scTrack = try spotifyDecoder.decode(SCTrack.self, from: Data(trackJSON.utf8))
        check(scTrack.transcoding?.url == "https://api/prog", "progressive mp3 wins over previews, opus and hls")
        check(scTrack.artist == "Real Artist" && scTrack.durationMs == 200_000, "artist and full duration")
        check(scTrack.artURL(size: 500)?.absoluteString == "https://i1.sndcdn.com/artworks-x-t500x500.jpg", "artwork resized")
        check(scTrack.isPlayable && !scTrack.needsHydration, "playable track")
        let previewOnly = try spotifyDecoder.decode(SCTrack.self, from: Data("""
        {"id":2,"title":"P","policy":"SNIP","media":{"transcodings":[{"url":"u","snipped":true,"format":{"protocol":"progressive","mime_type":"audio/mpeg"}}]}}
        """.utf8))
        check(!previewOnly.isPlayable, "preview-only track is skipped")
        let encryptedJSON = """
        {"id":1858816476,"title":"loading","policy":"MONETIZE","media":{"transcodings":[
          {"url":"encrypted","snipped":false,"format":{"protocol":"cbc-encrypted-hls","mime_type":"audio/mp4"}},
          {"url":"encrypted-ctr","snipped":false,"format":{"protocol":"ctr-encrypted-hls","mime_type":"audio/mp4"}}]}}
        """
        let encrypted = try spotifyDecoder.decode(SCTrack.self, from: Data(encryptedJSON.utf8))
        check(encrypted.isPlayable && encrypted.needsWidget && encrypted.transcoding == nil,
              "encrypted track uses the official widget, never the native resolver")
        for policy in ["BLOCK", "SNIP"] {
            let blocked = try spotifyDecoder.decode(SCTrack.self, from: Data(encryptedJSON.replacingOccurrences(of: "MONETIZE", with: policy).utf8))
            check(!blocked.isPlayable, "blocked and preview-only tracks stay excluded")
        }
        let snipped = try spotifyDecoder.decode(SCTrack.self, from: Data(encryptedJSON.replacingOccurrences(of: "\"snipped\":false", with: "\"snipped\":true").utf8))
        check(!snipped.isPlayable && !snipped.needsWidget, "encrypted previews stay excluded")
        check(!scTrack.needsWidget, "existing native streams keep their player")
        check(encrypted.widgetResourceURL.absoluteString == "https://api.soundcloud.com/tracks/1858816476", "official widget resource URL")
        let privateTrack = try spotifyDecoder.decode(SCTrack.self, from: Data("{\"id\":4,\"secret_token\":\"s-test+value\"}".utf8))
        check(URLComponents(url: privateTrack.widgetResourceURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "s-test+value",
              "private-track embed token is encoded, not discarded")
        let stub = try spotifyDecoder.decode(SCTrack.self, from: Data("{\"id\":3,\"kind\":\"track\"}".utf8))
        check(stub.needsHydration && !stub.isPlayable, "bare id stub")
        let abr = try spotifyDecoder.decode(SCTrack.self, from: Data("""
        {"id":5,"title":"A","media":{"transcodings":[
          {"url":"abr","preset":"abr_sq","snipped":false,"format":{"protocol":"hls","mime_type":"audio/mpegurl"}},
          {"url":"aac160","preset":"aac_160k","snipped":false,"format":{"protocol":"hls","mime_type":"audio/mp4; codecs=\\"mp4a.40.2\\""}},
          {"url":"aac96","preset":"aac_96k","snipped":false,"format":{"protocol":"hls","mime_type":"audio/mp4; codecs=\\"mp4a.40.2\\""}}]}}
        """.utf8))
        check(abr.transcoding?.url == "aac160", "the audio/mpegurl master list is not an MP3 and is never chosen")
        let hlsOnly = try spotifyDecoder.decode(SCTrack.self, from: Data("""
        {"id":4,"title":"H","media":{"transcodings":[{"url":"h","snipped":false,"format":{"protocol":"hls","mime_type":"audio/mp4; codecs=\\"mp4a.40.2\\""}}]}}
        """.utf8))
        check(hlsOnly.transcoding?.url == "h", "aac hls accepted when it is all there is")
        check(scArtworkURL(nil, size: 120) == nil && scArtworkURL("https://x/y-original.jpg", size: 120)?.absoluteString == "https://x/y-original.jpg", "artwork edge cases")

        let libJSON = """
        {"collection":[
          {"type":"playlist-like","playlist":{"id":11,"title":"Liked mix","track_count":5,"artwork_url":null,"user":{"avatar_url":"https://a/u-large.jpg"},"tracks":[{"id":1},{"nonsense":true}]}},
          {"type":"playlist","playlist":{"id":12,"title":"Mine","track_count":2,"artwork_url":"https://a/m-large.jpg"}},
          {"type":"system-playlist-like","system_playlist":{"id":"x"}},
          null],
         "next_href":"https://api-v2.soundcloud.com/me/library/all?offset=50&limit=50"}
        """
        let libPage = try spotifyDecoder.decode(SCPage<SCLibraryItem>.self, from: Data(libJSON.utf8))
        let scCollections = libPage.collection.compactMap(\.value).compactMap(\.playlist).map { MusicCollection($0) }
        check(scCollections.count == 2 && scCollections[0].id == "soundcloud:playlist:11" && scCollections[0].source == .soundcloud, "library playlists, system ones skipped")
        check(scCollections[0].imageURL == "https://a/u-t120x120.jpg" && scCollections[1].imageURL == "https://a/m-t120x120.jpg" && scCollections[1].count == 2, "playlist art falls back to the user avatar")
        check(libPage.nextHref?.contains("offset=50") == true, "next page link")
        check(MusicCollection(id: "a", name: "b", kind: .playlist, imageURL: nil, count: nil, owner: nil).source == .spotify, "spotify is the default source")

        func mk(_ n: Int) -> [SCTrack] { (0..<n).map { SCTrack(id: $0 + 100) } }
        var q = SCQueue(tracks: mk(4))
        check(q.current?.id == 100 && q.next?.id == 101, "queue starts at the first track")
        check(q.advance() && q.advance() && q.advance() && !q.advance() && q.current?.id == 103, "advance stops at the end")
        check(q.back() && q.current?.id == 102, "back")
        q.setShuffle(true)
        check(q.current?.id == 102 && Set(q.order) == Set([0, 1, 2, 3]) && q.pos == 0, "shuffle keeps the current track first")
        q.setShuffle(false)
        check(q.current?.id == 102 && q.order == [0, 1, 2, 3] && q.pos == 2, "unshuffle returns to the natural position")
        check(SCQueue(tracks: []).current == nil && !SCQueue(tracks: []).hasNext, "empty queue")

        let html = "<script crossorigin src=\"https://a-v2.sndcdn.com/assets/0-abc.js\"></script><script src=\"https://a-v2.sndcdn.com/assets/50-def_1.js\"></script>"
        check(SCWeb.scriptURLs(in: html).map(\.lastPathComponent) == ["0-abc.js", "50-def_1.js"], "script bundle urls")
        check(SCWeb.clientID(in: "x={client_id:\"abcdefghijklmnopqrstuvwxyz012345\",env:1}") == "abcdefghijklmnopqrstuvwxyz012345", "client id in js")
        check(SCWeb.clientID(in: "client_id:\"short\"") == nil, "client id must be 32 chars")
        check(SCWeb.parseImport("2-293211-1234567-abcdef|abcdefghijklmnopqrstuvwxyz012345\n")?.clientID == "abcdefghijklmnopqrstuvwxyz012345", "import with client id")
        check(SCWeb.parseImport("2-293211-1234567-abcdef|")?.clientID == nil && SCWeb.parseImport("2-293211-1234567-abcdef|")?.token == "2-293211-1234567-abcdef", "import without client id")
        check(SCWeb.parseImport("") == nil && SCWeb.parseImport("bad token|x") == nil, "garbage import rejected")

        // usage ranking across both services
        let day: Double = 86400
        var usage = Usage()
        for k in 0..<6 { usage.record("spotify:playlist:A", at: now.addingTimeInterval(-Double(k) * 2 * day)) }
        usage.record("soundcloud:playlist:1", at: now.addingTimeInterval(-1 * day))
        usage.record("soundcloud:playlist:1", at: now.addingTimeInterval(-2 * day))
        usage.record("spotify:playlist:B", at: now.addingTimeInterval(-60 * day))
        let mixed = [collection("spotify:playlist:A", "A"), collection("spotify:playlist:B", "B"), collection("spotify:playlist:C", "C"),
                     MusicCollection(id: "soundcloud:playlist:1", name: "SC1", kind: .playlist, imageURL: nil, count: nil, owner: nil, provider: "soundcloud"),
                     MusicCollection(id: "soundcloud:playlist:2", name: "SC2", kind: .playlist, imageURL: nil, count: nil, owner: nil, provider: "soundcloud")]
        let ranked = Recents.rank(all: mixed, mru: ["soundcloud:playlist:1", "spotify:playlist:A"], seeded: [], usage: usage, seedCounts: [:], now: now).map(\.name)
        check(ranked == ["SC1", "A", "B", "C", "SC2"], "last played first, then most used lately across services, then the rest: \(ranked)")
        let seededRank = Recents.rank(all: mixed, mru: [], seeded: ["spotify:playlist:C"], usage: Usage(), seedCounts: ["spotify:playlist:C": 4, "spotify:playlist:B": 1], now: now).map(\.name)
        check(Array(seededRank.prefix(3)) == ["C", "B", "A"], "spotify history counts rank collections you never played in Tuneglass: \(seededRank)")
        check(abs(usage.score("spotify:playlist:B", now: now) - pow(0.5, 60.0 / 14.0)) < 0.0001, "scores halve every 14 days")
        var many = Usage()
        for k in 0..<40 { many.record("x", at: now.addingTimeInterval(Double(k))) }
        check(many.plays["x"]?.count == 30, "usage history is capped")
        let ctxItems = try spotifyDecoder.decode(HistoryPage.self, from: Data("""
        {"items":[{"context":{"type":"playlist","uri":"spotify:playlist:2"}},{"context":{"type":"album","uri":"spotify:album:9"}},
                  {"context":{"type":"playlist","uri":"spotify:playlist:2"}},{"context":null},{"context":{"type":"playlist","uri":"spotify:playlist:1"}}]}
        """.utf8)).items
        check(Recents.contexts(from: ctxItems) == ["spotify:playlist:2", "spotify:playlist:2", "spotify:playlist:1"], "raw contexts keep duplicates")
        check(Recents.unique(Recents.contexts(from: ctxItems)) == ["spotify:playlist:2", "spotify:playlist:1"] && Recents.counts(Recents.contexts(from: ctxItems))["spotify:playlist:2"] == 2, "unique and counts")

        // A Spotify-heavy history must not occupy every home-list slot.
        let spotifyOnly = (0..<10).map { collection("spotify:playlist:\($0)", "SP\($0)") }
        let cloudOnly = (0..<5).map {
            MusicCollection(id: "soundcloud:playlist:\($0)", name: "SC\($0)", kind: .playlist,
                            imageURL: nil, count: nil, owner: nil, provider: "soundcloud")
        }
        check(Recents.mixedPreview(spotifyOnly + cloudOnly, limit: 6).map(\.name) ==
              ["SP0", "SC0", "SP1", "SC1", "SP2", "SC2"], "both providers visible despite Spotify-heavy ranking")
        check(Recents.mixedPreview(cloudOnly + spotifyOnly, limit: 6).map(\.name) ==
              ["SC0", "SP0", "SC1", "SP1", "SC2", "SP2"], "last-used provider stays first")
        check(Recents.mixedPreview(spotifyOnly + cloudOnly.prefix(1), limit: 6).map(\.name) ==
              ["SP0", "SC0", "SP1", "SP2", "SP3", "SP4"], "backfill when one service has fewer collections")
        check(Recents.mixedPreview(spotifyOnly, limit: 6).map(\.id) == Array(spotifyOnly.prefix(6)).map(\.id),
              "single provider keeps its ranking")
        check(Recents.mixedPreview([], limit: 6).isEmpty && Recents.mixedPreview(spotifyOnly, limit: 0).isEmpty,
              "empty library and zero limit")
        check(Recents.matching(spotifyOnly + cloudOnly, query: "SC4").map(\.name) == ["SC4"],
              "search still reaches SoundCloud beyond the home preview")

        // SoundCloud in a Chrome tab
        let tabText = """
        {"t":"Old","a":"A1","i":"https://i1.sndcdn.com/artworks-a-t500x500.jpg","p":false,"n":10,"d":200,"u":"https://soundcloud.com/a"}
        not json
        {"t":"Now","a":"A2","i":"https://i1.sndcdn.com/artworks-b-t500x500.jpg","p":true,"n":177,"d":225,"u":"https://soundcloud.com/b"}
        {"t":"","a":"","p":true}
        """
        let tabs = SCTabState.parse(tabText)
        check(tabs.count == 2 && SCTabState.choose(tabs)?.t == "Now", "playing tab wins, junk and empty titles are dropped")
        check(SCTabState.choose(tabs.filter { $0.p != true })?.t == "Old" && SCTabState.choose([]) == nil, "paused tab is still chosen when none plays")
        let tabNP = NowPlaying(tab: tabs[1], now: now)!
        check(tabNP.browserTab && tabNP.source == .soundcloud && tabNP.isPlaying && tabNP.durationMs == 225_000 && tabNP.progressMs(at: now) == 177_000 && tabNP.artist == "A2" && tabNP.artURL != nil, "tab becomes a NowPlaying")
        check(NowPlaying(tab: SCTabState(t: nil, a: nil, i: nil, p: nil, n: nil, d: nil, u: nil)) == nil, "no title, no NowPlaying")
        let spPlay = NowPlaying(try spotifyDecoder.decode(PlaybackState.self, from: Data("{\"is_playing\":true,\"item\":{\"uri\":\"spotify:track:1\",\"name\":\"s\",\"duration_ms\":1000}}".utf8)))
        let spPause = NowPlaying(try spotifyDecoder.decode(PlaybackState.self, from: Data("{\"is_playing\":false,\"item\":{\"uri\":\"spotify:track:1\",\"name\":\"s\",\"duration_ms\":1000}}".utf8)))
        var tabPaused = tabNP; tabPaused.isPlaying = false
        check(Following.pick(spotify: spPlay, tab: nil, lastStarted: .spotify, shownTab: false) == .spotify, "spotify alone")
        check(Following.pick(spotify: spPause, tab: tabNP, lastStarted: .spotify, shownTab: false) == .tab, "tab plays, spotify paused: follow the tab")
        check(Following.pick(spotify: spPlay, tab: tabPaused, lastStarted: .soundcloud, shownTab: true) == .spotify, "spotify plays, tab paused: follow spotify")
        check(Following.pick(spotify: spPlay, tab: tabNP, lastStarted: .soundcloud, shownTab: false) == .tab && Following.pick(spotify: spPlay, tab: tabNP, lastStarted: .spotify, shownTab: true) == .spotify, "both play: the one that started last")
        check(Following.pick(spotify: spPause, tab: tabPaused, lastStarted: .spotify, shownTab: true) == .tab && Following.pick(spotify: spPause, tab: tabPaused, lastStarted: .soundcloud, shownTab: false) == .spotify, "both paused: keep what was shown")
        check(Following.pick(spotify: nil, tab: tabPaused, lastStarted: .spotify, shownTab: false) == .tab && Following.pick(spotify: nil, tab: nil, lastStarted: .spotify, shownTab: true) == .spotify, "no spotify device: show a paused tab, nothing at all falls back to spotify")

        // volume: Spotify reports it on the device, a tab on its slider (0...1); steps clamp to 0...100
        let withVolume = try spotifyDecoder.decode(PlaybackState.self, from: Data("{\"is_playing\":true,\"device\":{\"id\":\"d\",\"name\":\"M\",\"type\":\"Computer\",\"is_active\":true,\"volume_percent\":35},\"item\":{\"uri\":\"spotify:track:1\",\"name\":\"s\",\"duration_ms\":1000}}".utf8))
        check(NowPlaying(withVolume)?.volume == 35 && NowPlaying(state)?.volume == nil, "spotify volume comes from the device, nil when not reported")
        let tabVolume = SCTabState.parse("{\"t\":\"T\",\"v\":0.53}")
        check(NowPlaying(tab: tabVolume[0])?.volume == 53 && NowPlaying(tab: tabs[1])?.volume == nil, "tab volume is its slider in percent")
        check(Volume.stepped(98, by: 5) == 100 && Volume.stepped(3, by: -5) == 0 && Volume.stepped(50, by: -5) == 45, "volume steps clamp to 0 and 100")

        print("model tests passed")
    }
}

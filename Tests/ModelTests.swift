import Foundation

func check(_ cond: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !cond() { print("FAIL line \(line): \(what)"); exit(1) }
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

        print("model tests passed")
    }
}

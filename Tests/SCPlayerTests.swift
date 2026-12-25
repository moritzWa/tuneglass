import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}

@MainActor final class WidgetStub: SCEmbeddedPlayback {
    var onEvent: ((SCWidgetEvent) -> Void)?
    var loaded: [Int] = []
    var plays = 0, pauses = 0, stops = 0
    var seeks: [Int] = []
    var volumes: [Int] = []
    func setVolume(_ percent: Int) { volumes.append(percent) }
    func load(_ track: SCTrack) { loaded.append(track.id) }
    func play() { plays += 1 }
    func pause() { pauses += 1 }
    func seek(ms: Int) { seeks.append(ms) }
    func stop() { stops += 1; onEvent = nil }
}

func fixtureTrack(_ id: Int, native: Bool = false) -> SCTrack {
    let proto = native ? "progressive" : "cbc-encrypted-hls"
    return try! spotifyDecoder.decode(SCTrack.self, from: Data("""
    {"id":\(id),"title":"Fixture \(id)","duration":100000,"policy":"ALLOW","media":{"transcodings":[
    {"url":"https://invalid.example/never-fetched","snipped":false,"format":{"protocol":"\(proto)","mime_type":"audio/mpeg"}}]}}
    """.utf8))
}

@main struct SCPlayerTests {
    @MainActor static func main() async {
        UserDefaults.standard.set(false, forKey: "scShuffle")
        let player = SCPlayer()
        var widgets: [WidgetStub] = []
        player.makeWidget = {
            let w = WidgetStub()
            widgets.append(w)
            return w
        }
        let collection = MusicCollection(id: "soundcloud:playlist:test", name: "Fixture", kind: .playlist,
                                         imageURL: nil, count: 3, owner: nil, provider: "soundcloud")
        player.start(collection, tracks: [fixtureTrack(1), fixtureTrack(2)])
        expect(widgets.count == 1 && player.current?.id == 1, "encrypted queue starts with widget")
        let first = widgets[0]
        let staleEvent = first.onEvent!
        player.pause()
        first.onEvent?(.ready)
        expect(!player.isPlaying && first.pauses == 1, "pause before ready preserves requested state")
        player.resume()
        expect(first.plays == 1, "resume routed to widget")
        first.onEvent?(.playing(true))
        first.onEvent?(.progress(4500))
        expect(player.positionMs == 4500 && player.nowPlaying()?.contextURI == collection.id, "widget reports position and context")
        player.previous()
        expect(first.seeks.last == 0, "previous restarts a track after three seconds")
        player.seek(ms: 200000)
        expect(first.seeks.last == 100000, "seek clamps to track duration")
        player.next()
        expect(first.stops == 1 && player.current?.id == 2 && widgets.count == 2, "next stops previous widget")
        staleEvent(.progress(99000))
        staleEvent(.finished)
        expect(player.current?.id == 2 && player.positionMs == 0, "stale callbacks cannot advance or change new track")
        widgets[1].onEvent?(.progress(1000))
        player.previous()
        expect(player.current?.id == 1 && widgets.count == 3, "previous returns to queue entry")
        player.setVolume(40)
        expect(widgets[2].volumes.last == 40 && player.nowPlaying()?.volume == 40, "volume reaches the widget and the panel state")
        player.next()
        expect(widgets.last!.volumes.first == 40, "a new widget starts at the chosen volume")
        player.previous()
        player.setVolume(100)
        player.setShuffle(true)
        expect(player.shuffle && player.current?.id == 1, "shuffle keeps current widget track")
        player.setShuffle(false)
        expect(!player.shuffle && player.current?.id == 1, "unshuffle keeps current track")
        let lastCallback = widgets.last!.onEvent!
        player.stop()
        expect(!player.isActive && player.nowPlaying() == nil && widgets.last!.stops == 1, "stop/disconnect releases widget")
        lastCallback(.playing(true))
        expect(!player.isPlaying && !player.isActive, "late play cannot resurrect stopped source")

        player.start(collection, tracks: [fixtureTrack(1), fixtureTrack(2)])
        let beforeFinish = widgets.count
        widgets.last!.onEvent?(.playing(false))
        widgets.last!.onEvent?(.finished)
        expect(player.current?.id == 2 && widgets.count == beforeFinish + 1 && player.isPlaying,
               "finish advances automatically even if SDK emitted pause first")
        widgets.last!.onEvent?(.finished)
        expect(!player.isPlaying, "end of collection pauses rather than loops")
        player.resume()
        expect(player.isPlaying && widgets.last!.plays == 1, "resume after collection end")

        var nativeCalls = 0
        player.resolver = { _ in nativeCalls += 1; throw SCError.notPlayable }
        player.start(collection, tracks: [fixtureTrack(1), fixtureTrack(7, native: true), fixtureTrack(2)])
        let beforeNative = widgets.count
        player.next()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && widgets.count == beforeNative {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(nativeCalls == 1 && player.current?.id == 2 && widgets.count == beforeNative + 1,
               "mixed queues use native resolver for ordinary tracks and recover to widget")
        player.stop()
        // A slow library fetch must not resurrect SoundCloud after selecting Spotify or another playlist.
        let model = PlayerModel(auth: SpotifyAuth(), service: FixtureService(), fixture: true)
        let spotify = MusicCollection(id: "spotify:playlist:test", name: "Spotify fixture", kind: .playlist,
                                      imageURL: nil, count: nil)
        model.collections = [spotify]
        model.extras = []
        model.scCollections = [collection]
        model.scPlayer.makeWidget = { WidgetStub() }
        model.loadSoundCloudTracks = { _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return [fixtureTrack(41)]
        }
        model.play(collection)
        try? await Task.sleep(nanoseconds: 20_000_000)
        model.play(spotify)
        try? await Task.sleep(nanoseconds: 200_000_000)
        expect(!model.scPlayer.isActive, "late SoundCloud response cannot override Spotify selection")
        let secondCollection = MusicCollection(id: "soundcloud:playlist:second", name: "Second", kind: .playlist,
                                               imageURL: nil, count: nil, owner: nil, provider: "soundcloud")
        model.loadSoundCloudTracks = { c in
            try await Task.sleep(nanoseconds: c.id == collection.id ? 150_000_000 : 20_000_000)
            return [fixtureTrack(c.id == collection.id ? 41 : 42)]
        }
        model.play(collection)
        try? await Task.sleep(nanoseconds: 10_000_000)
        model.play(secondCollection)
        try? await Task.sleep(nanoseconds: 250_000_000)
        expect(model.scPlayer.current?.id == 42, "last playlist selection wins despite out-of-order responses")
        model.scPlayer.stop()
        // Shift+Up/Down: the model steps the level of whatever is shown and the Spotify call is debounced
        let vm = PlayerModel(auth: SpotifyAuth(), service: FixtureService(), fixture: true)
        await vm.refreshPlayback()
        expect(vm.nowPlaying?.volume == 60, "fixture reports its volume")
        for _ in 0..<3 { vm.changeVolume(by: -Volume.step) }
        expect(vm.nowPlaying?.volume == 45 && vm.message == "Volume 45%", "held key steps locally and shows the level")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        expect(vm.nowPlaying?.volume == 45, "service received the final level")
        UserDefaults.standard.removeObject(forKey: "scShuffle")
        UserDefaults.standard.removeObject(forKey: "scVolume")
        print("PASS widget lifecycle, controls, stale events, shuffle, completion and mixed native/widget queue")
    }
}

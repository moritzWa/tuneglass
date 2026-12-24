import AppKit
import Foundation

/// Explicitly opt-in, muted test against an authorized track. Not part of offline test scripts.
@MainActor final class WidgetLiveTest: NSObject, NSApplicationDelegate {
    private let model = PlayerModel(auth: SpotifyAuth(), service: FixtureService(), fixture: true)
    private var player: SCPlayer { model.scPlayer }
    private let spotify = MusicCollection(id: "spotify:playlist:live-fixture", name: "Spotify fixture", kind: .playlist,
                                          imageURL: nil, count: nil)
    private var timer: Timer?
    private var elapsed = 0
    private var stage = 0
    private var mark = 0
    private var pausedAt = 0
    private var track: SCTrack!
    private var collection: MusicCollection!
    private var logFile: FileHandle!

    private func log(_ text: String) { logFile.write(Data((text + "\n").utf8)) }

    func applicationDidFinishLaunching(_ note: Notification) {
        let args = CommandLine.arguments
        guard ProcessInfo.processInfo.environment["TUNEGLASS_LIVE_WIDGET"] == "1",
              ProcessInfo.processInfo.environment["TUNEGLASS_TEST_MUTE"] == "1",
              args.count == 4, let id = Int(args[1]), id > 0, let duration = Int(args[2]), duration > 31000 else {
            FileHandle.standardError.write(Data("Requires explicit live+mute environment, TRACK_ID DURATION_MS LOG_PATH\n".utf8))
            NSApp.terminate(nil); return
        }
        FileManager.default.createFile(atPath: args[3], contents: nil)
        logFile = FileHandle(forWritingAtPath: args[3])!
        player.makeWidget = { [weak self] in
            let widget = SCWidget()
            widget.onDiagnostic = { [weak self] in self?.log($0) }
            return widget
        }
        track = try! spotifyDecoder.decode(SCTrack.self, from: Data("""
        {"id":\(id),"title":"Authorized playback test","duration":\(duration),"policy":"ALLOW","media":{"transcodings":[
          {"url":"https://invalid.example/not-used-by-widget","snipped":false,"format":{"protocol":"cbc-encrypted-hls","mime_type":"audio/mp4"}}]}}
        """.utf8))
        collection = MusicCollection(id: "soundcloud:playlist:live-test", name: "Live test", kind: .playlist,
                                     imageURL: nil, count: 1, owner: nil, provider: "soundcloud")
        player.onError = { [weak self] error in self?.finish(false, "player error: \(error)") }
        model.collections = [spotify]
        model.extras = []
        model.scCollections = [collection]
        model.loadSoundCloudTracks = { [track = self.track!] _ in [track] }
        model.play(collection)
        log("START official SCWidget through production PlayerModel and SCPlayer; Spotify is a fixture")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        elapsed += 1
        let ms = player.positionMs
        log("TICK \(elapsed) phase=\(stage) position=\(ms) playing=\(player.isPlaying)")
        switch stage {
        case 0 where ms >= 2000 && player.isPlaying:
            let screens = NSScreen.screens.map(\.frame)
            guard !NSApp.windows.contains(where: { window in
                window.isVisible && screens.contains(where: { $0.intersects(window.frame) })
            }) else { finish(false, "backend exposed a visible window"); return }
            log("PLAY_VERIFIED")
            model.togglePlay()
            pausedAt = ms; mark = elapsed; stage = 1
        case 1 where elapsed >= mark + 3:
            guard !player.isPlaying, abs(ms - pausedAt) < 500 else { finish(false, "pause not stable"); return }
            log("PAUSE_VERIFIED")
            model.togglePlay(); stage = 2
        case 2 where ms >= pausedAt + 1500 && player.isPlaying:
            log("RESUME_VERIFIED")
            model.seek(fraction: 30000.0 / Double(track.durationMs)); stage = 3
        case 3 where ms > 31500 && player.isPlaying:
            log("SEEK_VERIFIED")
            model.next()
            guard !player.isPlaying else { finish(false, "end-of-queue did not pause"); return }
            model.play(spotify)
            guard !player.isActive else { finish(false, "stop left queue active"); return }
            log("STOP_VERIFIED")
            mark = elapsed; stage = 4
        case 4 where elapsed >= mark + 2:
            guard model.nowPlaying?.source == .spotify else { finish(false, "Spotify fixture not selected"); return }
            log("SPOTIFY_SWITCH_VERIFIED")
            model.play(collection); stage = 5
        case 5 where ms >= 2000 && player.isPlaying:
            guard model.nowPlaying?.source == .soundcloud, model.nowPlaying?.contextURI == collection.id else {
                finish(false, "SoundCloud source not restored"); return
            }
            log("RESTART_VERIFIED")
            player.stop()
            finish(true, "model play/pause/resume/seek/end/Spotify-switch/SoundCloud-restart; no visible browser")
        default: break
        }
        if elapsed >= 110 { finish(false, "deadline exceeded") }
    }

    private func finish(_ passed: Bool, _ message: String) {
        timer?.invalidate()
        player.stop()
        log((passed ? "PASS " : "FAIL ") + message)
        NSApp.terminate(nil)
    }
}

@main struct WidgetLiveTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = WidgetLiveTest()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

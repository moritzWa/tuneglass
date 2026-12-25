import AVFoundation
import AppKit
import Foundation
import MediaPlayer

/// Plays a SoundCloud collection inside Tuneglass, so no browser tab is involved.
@MainActor
final class SCPlayer: NSObject {
    var resolver: (SCTrack) async throws -> URL = { _ in throw SCError.notPlayable }
    var makeWidget: () -> SCEmbeddedPlayback = { SCWidget() }
    var onChange: (() -> Void)?
    var onTick: (() -> Void)?
    var onError: ((String) -> Void)?

    private(set) var collection: MusicCollection?
    private var queue = SCQueue(tracks: [])
    private let player = AVPlayer()
    private var widget: SCEmbeddedPlayback?
    private var widgetPositionMs = 0
    private var desiredPlaying = false
    private var resolving = false
    private var generation = 0
    private var failures = 0
    private var urlCache: [Int: URL] = [:]
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var infoArtworkID = 0
    private var shufflePreference = UserDefaults.standard.bool(forKey: "scShuffle")
    private(set) var volume = UserDefaults.standard.object(forKey: "scVolume") as? Int ?? 100

    var current: SCTrack? { queue.current }
    var isActive: Bool { current != nil }
    var isPlaying: Bool { desiredPlaying }
    var shuffle: Bool { queue.shuffle }

    var positionMs: Int {
        if widget != nil { return widgetPositionMs }
        guard !resolving, player.currentItem != nil else { return 0 }
        let s = CMTimeGetSeconds(player.currentTime())
        return s.isFinite ? Int(max(0, s) * 1000) : 0
    }

    override init() {
        super.init()
        player.isMuted = ProcessInfo.processInfo.environment["TUNEGLASS_TEST_MUTE"] != nil
        player.volume = Float(volume) / 100
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 2, preferredTimescale: 1), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                self.updateInfo()
                self.onTick?()
            }
        }
        setupRemote()
    }

    // MARK: control

    func start(_ c: MusicCollection, tracks: [SCTrack]) {
        collection = c
        queue = SCQueue(tracks: tracks, shuffle: shufflePreference)
        urlCache = [:]
        failures = 0
        desiredPlaying = true
        load()
    }

    func stop() {
        generation += 1
        clearBackend()
        resolving = false
        queue = SCQueue(tracks: [])
        collection = nil
        desiredPlaying = false
        publish()
    }

    func pause() {
        desiredPlaying = false
        widget?.pause()
        player.pause()
        publish()
    }

    func resume() {
        guard isActive else { return }
        desiredPlaying = true
        if let widget { widget.play(); publish(); return }
        if player.currentItem == nil && !resolving { load() } else { player.play(); publish() }
    }

    func toggle() { if desiredPlaying { pause() } else { resume() } }

    func next() {
        guard isActive else { return }
        if queue.advance() { load() } else { finish() }
    }

    func previous() {
        guard isActive else { return }
        if positionMs > 3000 { seek(ms: 0) } else if queue.back() { load() } else { seek(ms: 0) }
    }

    func seek(ms: Int) {
        if let widget {
            widgetPositionMs = min(max(0, ms), current?.durationMs ?? 0)
            widget.seek(ms: widgetPositionMs)
            publish()
            return
        }
        guard player.currentItem != nil else { return }
        let target = CMTime(seconds: Double(ms) / 1000, preferredTimescale: 1000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
    }

    func setVolume(_ percent: Int) {
        volume = min(max(percent, 0), 100)
        UserDefaults.standard.set(volume, forKey: "scVolume")
        player.volume = Float(volume) / 100
        widget?.setVolume(volume)
    }

    func setShuffle(_ on: Bool) {
        shufflePreference = on
        UserDefaults.standard.set(on, forKey: "scShuffle")
        queue.setShuffle(on)
        publish()
    }

    // MARK: loading

    private func clearBackend() {
        widget?.stop()
        widget = nil
        widgetPositionMs = 0
        statusObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func load() {
        guard let track = queue.current else { return }
        generation += 1
        let gen = generation
        resolving = true
        clearBackend()
        if track.needsWidget { beginWidget(track, generation: gen); return }
        publish()
        Task { [weak self] in
            guard let self else { return }
            do {
                let url: URL
                if let cached = self.urlCache[track.id] { url = cached } else { url = try await self.resolver(track) }
                guard gen == self.generation else { return }
                self.urlCache[track.id] = url
                self.begin(url, for: track)
            } catch {
                guard gen == self.generation else { return }
                self.failed(track, error: error)
            }
        }
    }

    private func beginWidget(_ track: SCTrack, generation gen: Int) {
        let embedded = makeWidget()
        widget = embedded
        embedded.setVolume(volume)
        embedded.onEvent = { [weak self] event in
            guard let self, self.generation == gen else { return }
            switch event {
            case .ready: self.resolving = false; self.publish()
            case .playing(let playing):
                self.desiredPlaying = playing
                self.publish()
            case .progress(let ms):
                self.widgetPositionMs = min(max(ms, 0), track.durationMs)
                if ms > 0 { self.failures = 0 }
                self.onTick?()
            case .finished:
                self.desiredPlaying = true
                self.next()
            case .failed: self.failed(track, error: SCError.notPlayable)
            }
        }
        embedded.load(track)
        if !desiredPlaying { embedded.pause() }
        publish()
    }

    private func begin(_ url: URL, for track: SCTrack) {
        resolving = false
        let item = AVPlayerItem(url: url)
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, item === self.player.currentItem, let t = self.current else { return }
                self.failed(t, error: item.error ?? SCError.notPlayable)
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.next()
            }
        }
        player.replaceCurrentItem(with: item)
        if desiredPlaying { player.play() }
        failures = 0
        publish()
        prefetchNext()
    }

    private func failed(_ track: SCTrack, error: Error) {
        resolving = false
        failures += 1
        onError?(failures == 1 ? "Skipped \(track.title ?? "a track") (not playable)" : ((error as? LocalizedError)?.errorDescription ?? "Could not play"))
        if case SCError.expired = error { halt(); return }
        if failures < 6, queue.advance() { load() } else { halt() }
    }

    private func halt() {
        desiredPlaying = false
        widget?.pause()
        player.pause()
        publish()
    }

    private func finish() {
        desiredPlaying = false
        widget?.pause()
        widget?.seek(ms: 0)
        widgetPositionMs = 0
        player.pause()
        player.seek(to: .zero)
        publish()
    }

    private func prefetchNext() {
        guard let nxt = queue.next, urlCache[nxt.id] == nil, nxt.isPlayable, !nxt.needsWidget else { return }
        let gen = generation
        Task { [weak self] in
            guard let self, let url = try? await self.resolver(nxt) else { return }
            if self.generation == gen { self.urlCache[nxt.id] = url }
        }
    }

    // MARK: state out

    func nowPlaying(now: Date = Date()) -> NowPlaying? {
        guard let t = current else { return nil }
        return NowPlaying(source: .soundcloud, uri: "soundcloud:track:\(t.id)", title: t.title ?? "Untitled", artist: t.artist,
                          artURL: t.artURL(size: 500), durationMs: t.durationMs, isPlaying: desiredPlaying, shuffle: queue.shuffle,
                          contextURI: collection?.id, deviceName: "SoundCloud", baseProgressMs: positionMs, baseDate: now, volume: volume)
    }

    private func publish() {
        updateRemote()
        updateInfo()
        onChange?()
    }

    // MARK: system media controls

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.toggle() }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                let ms = Int(e.positionTime * 1000)
                Task { @MainActor in self?.seek(ms: ms) }
            }
            return .success
        }
        updateRemote()
    }

    /// Enabled only while a SoundCloud track is loaded, so Spotify keeps the media keys the rest of the time.
    private func updateRemote() {
        let c = MPRemoteCommandCenter.shared()
        let on = isActive
        for cmd in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.nextTrackCommand, c.previousTrackCommand, c.changePlaybackPositionCommand] {
            cmd.isEnabled = on
        }
    }

    private func updateInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let t = current else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title ?? "",
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyPlaybackDuration: Double(t.durationMs) / 1000,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(positionMs) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: desiredPlaying ? 1.0 : 0.0,
        ]
        if let existing = center.nowPlayingInfo?[MPMediaItemPropertyArtwork], infoArtworkID == t.id { info[MPMediaItemPropertyArtwork] = existing }
        center.nowPlayingInfo = info
        center.playbackState = desiredPlaying ? .playing : .paused
        if infoArtworkID != t.id {
            infoArtworkID = t.id
            let url = t.artURL(size: 500)
            Task { [weak self] in
                guard let image = await ImageStore.shared.image(for: url), let self, self.current?.id == t.id else { return }
                var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                updated[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
            }
        }
    }
}

import AppKit
import Foundation

@MainActor
final class PlayerModel: ObservableObject {
    enum Phase { case signedOut, signingIn, ready }

    @Published var phase: Phase
    @Published var nowPlaying: NowPlaying?
    @Published var collections: [MusicCollection] = []
    @Published var filter = "" {
        didSet {
            selection = 0
            if let uri = Recents.playlistURI(from: filter) { learn(uri, announce: true) }
        }
    }
    @Published var extras: [MusicCollection] = PlayerModel.loadExtras()
    @Published var selection = 0
    @Published var liked = false
    @Published var message: String?
    @Published var searchActive = false

    let auth: SpotifyAuth
    private let service: MusicService
    private var seeded: [String] = []
    private var mru: [String] = UserDefaults.standard.stringArray(forKey: "recentContexts") ?? [] {
        didSet { UserDefaults.standard.set(mru, forKey: "recentContexts") }
    }
    private var poll: Task<Void, Never>?
    private var quietUntil = Date.distantPast
    private var lastLibraryLoad = Date.distantPast
    private var likedCache: [String: Bool] = [:]
    private var messageTask: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var pendingVolume: Int?
    let sc = SoundCloudService()
    let scPlayer = SCPlayer()
    var loadSoundCloudTracks: (MusicCollection) async throws -> [SCTrack] = { _ in throw SCError.notConnected }
    private var playRequest = 0
    @Published var scCollections: [MusicCollection] = PlayerModel.loadSC()
    @Published var scConnected = false
    private var activeSource: Source = .spotify
    private var shownTab = false
    private var lastStarted: Source = .spotify
    private var lastSpotifyPlaying = false
    private var lastTabPlaying = false
    private var tabBusy = false
    private var spotifyContext: String?
    private var seedCounts: [String: Int] = [:]
    private var usage: Usage = PlayerModel.loadUsage() {
        didSet { if let data = try? JSONEncoder().encode(usage) { UserDefaults.standard.set(data, forKey: "usage") } }
    }
    private var lastSCLoad = Date.distantPast
    private var lastSCAutoConnect = Date.distantPast
    var onNeedsShow: (() -> Void)?
    var onSignInStarted: (() -> Void)?

    static let rowLimit = 6

    init(auth: SpotifyAuth, service: MusicService, fixture: Bool) {
        self.auth = auth
        self.service = service
        phase = (fixture || auth.isSignedIn) ? .ready : .signedOut
        collections = Self.cachedCollections()
        scConnected = sc.isConnected
        scPlayer.resolver = { [sc] track in try await sc.streamURL(for: track) }
        loadSoundCloudTracks = { [sc] collection in try await sc.tracks(for: collection) }
        scPlayer.onChange = { [weak self] in self?.scChanged() }
        scPlayer.onTick = { [weak self] in self?.scTick() }
        scPlayer.onError = { [weak self] text in self?.flash(text) }
    }

    private var importing = false
    private var scannedFiles: [String: Double] = UserDefaults.standard.dictionary(forKey: "scannedFiles") as? [String: Double] ?? [:] {
        didSet { UserDefaults.standard.set(scannedFiles, forKey: "scannedFiles") }
    }
    private var rejected: [String: Double] = UserDefaults.standard.dictionary(forKey: "rejectedPlaylists") as? [String: Double] ?? [:] {
        didSet { UserDefaults.standard.set(rejected, forKey: "rejectedPlaylists") }
    }
    private var resolving = Set<String>()
    private var unresolvable = Set<String>()

    /// Library playlists plus Spotify-made ones learned from playback, history or a pasted link.
    var everything: [MusicCollection] {
        let known = Set(collections.map(\.id))
        // Spotify also publishes an auto-generated playlist named Liked Songs; the real one is already listed.
        return collections + extras.filter { !known.contains($0.id) && $0.name != "Liked Songs" } + scCollections
    }

    var ordered: [MusicCollection] {
        Recents.rank(all: everything, mru: mru, seeded: seeded, usage: usage, seedCounts: seedCounts)
    }

    var visible: [MusicCollection] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        if let uri = Recents.playlistURI(from: q) { return ordered.filter { $0.id == uri } }
        if q.isEmpty { return Recents.mixedPreview(ordered, limit: ordered.count) }
        return Recents.matching(ordered, query: q)
    }

    var currentContextURI: String? { nowPlaying?.contextURI }

    var fromLine: String {
        guard let np = nowPlaying else { return "Nothing playing" }
        if np.browserTab { return np.isPlaying ? "Playing on SoundCloud" : "Paused on SoundCloud" }
        if let ctx = np.contextURI, let c = everything.first(where: { $0.id == ctx }) {
            return np.isPlaying ? "Playing from \(c.name)" : "Paused in \(c.name)"
        }
        if !np.isPlaying { return "Paused" }
        return np.deviceName.map { "Playing on \($0)" } ?? "Playing"
    }

    // MARK: lifecycle

    func panelDidShow() {
        searchActive = false
        filter = ""
        guard phase == .ready else { return }
        startPolling()
        Task { await refreshLibraryIfNeeded() }
        Task { await refreshSoundCloudIfNeeded() }
    }

    func panelDidHide() {
        poll?.cancel()
        poll = nil
    }

    private func startPolling() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshPlayback()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func refreshPlayback() async {
        guard Date() >= quietUntil else { return }
        var state: PlaybackState?
        do { state = try await service.playbackState() } catch { handle(error, quiet: true) }
        let tab = await readBrowserTab()
        guard Date() >= quietUntil else { return }
        reconcile(spotify: state.flatMap { NowPlaying($0) }, tab: tab)
    }

    /// The fake-data fixture never touches Chrome, unless a test asks for it with TUNEGLASS_TEST_TAB.
    private var tabsAllowed: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["TUNEGLASS_FIXTURE"] == nil || env["TUNEGLASS_TEST_TAB"] != nil
    }

    /// SoundCloud playing in a Chrome tab. Only looked at once SoundCloud is connected, and never in the fixture.
    private func readBrowserTab() async -> NowPlaying? {
        guard sc.isConnected, !tabBusy, tabsAllowed, !UserDefaults.standard.bool(forKey: "scDenied") else { return nil }
        tabBusy = true
        defer { tabBusy = false }
        guard let s = await ChromeTab.read() else { return nil }
        return NowPlaying(tab: s)
    }

    /// Shows whatever is playing: Spotify, a SoundCloud tab in Chrome, or Tuneglass's own SoundCloud player.
    private func reconcile(spotify sp: NowPlaying?, tab: NowPlaying?) {
        if activeSource == .soundcloud, scPlayer.isActive {
            // Our own SoundCloud player keeps the panel until something else starts playing.
            guard sp?.isPlaying == true || tab?.isPlaying == true else { return }
            scPlayer.stop()
        }
        activeSource = .spotify
        let spPlaying = sp?.isPlaying ?? false, tabPlaying = tab?.isPlaying ?? false
        if spPlaying && !lastSpotifyPlaying { lastStarted = .spotify }
        if tabPlaying && !lastTabPlaying { lastStarted = .soundcloud }
        lastSpotifyPlaying = spPlaying
        lastTabPlaying = tabPlaying
        if Following.pick(spotify: sp, tab: tab, lastStarted: lastStarted, shownTab: shownTab) == .tab, let tab {
            shownTab = true
            if nowPlaying?.uri != tab.uri { liked = false }
            nowPlaying = tab
        } else {
            shownTab = false
            showSpotify(sp)
        }
    }

    private func showSpotify(_ np: NowPlaying?) {
        guard let np else {
            nowPlaying = nil
            return
        }
        let trackChanged = nowPlaying?.uri != np.uri
        nowPlaying = np
        if let ctx = np.contextURI, Recents.isPlayableContext(ctx) {
            if mru.first != ctx { mru = Recents.record(ctx, in: mru) }
            if let previous = spotifyContext, previous != ctx { usage.record(ctx) }
            spotifyContext = ctx
            learn(ctx, announce: false)
        }
        if trackChanged { Task { await refreshLiked(np.uri) } }
    }

    private func tabCommand(_ command: ChromeTab.Command, optimistic: () -> Void = {}) {
        tabAction({ await ChromeTab.send(command) }, optimistic: optimistic)
    }

    private func tabAction(_ action: @escaping () async -> Void, optimistic: () -> Void = {}) {
        optimistic()
        quietUntil = Date().addingTimeInterval(1.5)
        Task {
            await action()
            try? await Task.sleep(nanoseconds: 900_000_000)
            quietUntil = .distantPast
            await refreshPlayback()
        }
    }

    /// Starting a playlist elsewhere must not leave a SoundCloud tab playing underneath it.
    private func pauseBrowserTab() {
        guard sc.isConnected, tabsAllowed else { return }
        Task { await ChromeTab.send(.pause) }
    }

    private func refreshLiked(_ uri: String) async {
        if let cached = likedCache[uri] { liked = cached; return }
        liked = false
        guard uri.hasPrefix("spotify:track:"), let v = try? await service.isLiked(uri: uri) else { return }
        likedCache[uri] = v
        if nowPlaying?.uri == uri { liked = v }
    }

    func refreshLibraryIfNeeded() async {
        guard Date().timeIntervalSince(lastLibraryLoad) > 600 else { return }
        do {
            let all = try await service.collections()
            collections = all
            lastLibraryLoad = Date()
            Self.saveCollections(all)
            if let raw = try? await service.recentContextURIs(), !raw.isEmpty {
                seeded = Recents.unique(raw)
                seedCounts = Recents.counts(raw)
            }
            for uri in seeded.prefix(8) { learn(uri, announce: false) }
        } catch { handle(error, quiet: true) }
        await importFromSpotifyApp()
    }

    // MARK: Spotify-made playlists

    /// Looks up a playlist the library listing does not contain and remembers it.
    func learn(_ uri: String, announce: Bool) {
        Task { await addExtra(uri, announce: announce) }
    }

    private func addExtra(_ uri: String, announce: Bool) async {
        guard uri.hasPrefix("spotify:playlist:"), !everything.contains(where: { $0.id == uri }),
              !resolving.contains(uri), !unresolvable.contains(uri) else { return }
        resolving.insert(uri)
        defer { resolving.remove(uri) }
        do {
            guard let c = try await service.resolvePlaylist(uri: uri) else { unresolvable.insert(uri); return }
            extras.append(c)
            Self.saveExtras(extras)
            if announce { flash("Added \(c.name)") }
        } catch {
            unresolvable.insert(uri)
            if announce { flash("Could not open that playlist") }
        }
    }

    /// Adds the Spotify-made playlists in the user's library by reading ids from the Spotify
    /// desktop app's cache and confirming each one with the API.
    func importFromSpotifyApp() async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        let known = scannedFiles
        let scanned = await Task.detached(priority: .utility) { () -> (Set<String>, [String: Double]) in
            var k = known
            let ids = PlaylistCacheScanner.scan(root: PlaylistCacheScanner.defaultRoot, known: &k)
            return (ids, k)
        }.value
        let have = Set(everything.map(\.id))
        let now = Date().timeIntervalSince1970
        let fresh = scanned.0.filter { id in
            !have.contains("spotify:playlist:" + id) && (rejected[id] ?? 0) < now - 7 * 86400
        }.sorted()
        do {
            if !fresh.isEmpty {
                let inLibrary = try await service.playlistsInLibrary(fresh)
                for id in fresh where !inLibrary.contains(id) { rejected[id] = now }
                for id in inLibrary.sorted() { await addExtra("spotify:playlist:" + id, announce: false) }
            }
            scannedFiles = scanned.1
        } catch { handle(error, quiet: true) }
    }

    // MARK: actions

    private func act(_ optimistic: () -> Void, _ call: @escaping () async throws -> Void) {
        optimistic()
        quietUntil = Date().addingTimeInterval(1.2)
        Task {
            do { try await call() } catch { handle(error, quiet: false) }
            try? await Task.sleep(nanoseconds: 700_000_000)
            quietUntil = .distantPast
            await refreshPlayback()
        }
    }

    func togglePlay() {
        guard let np = nowPlaying else {
            if let first = visible.first { play(first) }
            return
        }
        if np.browserTab {
            tabCommand(.toggle) { self.nowPlaying?.baseProgressMs = np.progressMs(at: Date()); self.nowPlaying?.baseDate = Date(); self.nowPlaying?.isPlaying.toggle() }
            return
        }
        if np.source == .soundcloud { scPlayer.toggle(); return }
        act({ self.nowPlaying?.baseProgressMs = np.progressMs(at: Date()); self.nowPlaying?.baseDate = Date(); self.nowPlaying?.isPlaying.toggle() }) {
            if np.isPlaying { try await self.service.pause() } else { try await self.service.resume() }
        }
    }

    func next() {
        if nowPlaying?.browserTab == true { tabCommand(.next); return }
        if nowPlaying?.source == .soundcloud { scPlayer.next(); return }
        act({}) { try await self.service.next() }
    }

    func previous() {
        guard let np = nowPlaying else { return }
        if np.browserTab { tabCommand(.prev); return }
        if np.source == .soundcloud { scPlayer.previous(); return }
        if np.progressMs(at: Date()) > 3000 { seek(fraction: 0) } else { act({}) { try await self.service.previous() } }
    }

    /// Volume of whatever the panel shows. Spotify and the Chrome tab get the final level after a short pause so
    /// a held key sends one request, not thirty.
    func changeVolume(by delta: Int) {
        guard let np = nowPlaying else { flash("Nothing playing"); return }
        guard let current = pendingVolume ?? np.volume else {
            flash("No volume control on \(np.deviceName ?? "this device")")
            return
        }
        let level = Volume.stepped(current, by: delta)
        nowPlaying?.volume = level
        flash("Volume \(level)%")
        if np.source == .soundcloud && !np.browserTab {
            scPlayer.setVolume(level)
            return
        }
        pendingVolume = level
        quietUntil = Date().addingTimeInterval(1.5)
        volumeTask?.cancel()
        volumeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            if np.browserTab {
                await ChromeTab.setVolume(level)
            } else {
                do { try await self.service.setVolume(level) } catch SpotifyError.restricted {
                    self.flash("\(np.deviceName ?? "This device") does not allow volume control")
                } catch { self.handle(error, quiet: false) }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            self.pendingVolume = nil
            self.quietUntil = .distantPast
            await self.refreshPlayback()
        }
    }

    func seek(fraction: Double) {
        guard let np = nowPlaying else { return }
        let ms = Int(Double(np.durationMs) * min(max(fraction, 0), 1))
        if np.browserTab {
            tabAction({ await ChromeTab.seek(fraction: fraction) }, optimistic: { self.nowPlaying?.baseProgressMs = ms; self.nowPlaying?.baseDate = Date() })
            return
        }
        if np.source == .soundcloud {
            nowPlaying?.baseProgressMs = ms
            nowPlaying?.baseDate = Date()
            scPlayer.seek(ms: ms)
            return
        }
        act({ self.nowPlaying?.baseProgressMs = ms; self.nowPlaying?.baseDate = Date() }) { try await self.service.seek(ms: ms) }
    }

    func toggleShuffle() {
        guard let np = nowPlaying, !np.browserTab else { return }
        let on = !np.shuffle
        if np.source == .soundcloud {
            nowPlaying?.shuffle = on
            scPlayer.setShuffle(on)
            return
        }
        act({ self.nowPlaying?.shuffle = on }) { try await self.service.setShuffle(on) }
    }

    func toggleLike() {
        guard let np = nowPlaying, np.source == .spotify, np.uri.hasPrefix("spotify:track:") else { return }
        let on = !liked
        liked = on
        likedCache[np.uri] = on
        Task {
            do { try await service.setLiked(uri: np.uri, on) } catch {
                liked = !on
                likedCache[np.uri] = !on
                handle(error, quiet: false)
            }
        }
    }

    func play(_ c: MusicCollection) {
        playRequest += 1
        mru = Recents.record(c.id, in: mru)
        usage.record(c.id)
        pauseBrowserTab()
        shownTab = false
        filter = ""
        searchActive = false
        flash("Switching to \(c.name)")
        if c.source == .soundcloud { playSoundCloud(c); return }
        if activeSource == .soundcloud || scPlayer.isActive {
            activeSource = .spotify
            scPlayer.stop()
            nowPlaying = nil
        }
        act({
            if var np = self.nowPlaying { np.contextURI = c.id; np.isPlaying = true; np.baseProgressMs = 0; np.baseDate = Date(); self.nowPlaying = np }
        }) { try await self.service.play(c) }
    }

    func playSelected() {
        if phase != .ready { signIn(); return }
        let v = visible
        if v.indices.contains(selection) { play(v[selection]) }
    }

    func moveSelection(_ delta: Int) {
        let n = visible.count
        guard n > 0 else { return }
        selection = min(max(selection + delta, 0), n - 1)
    }

    // MARK: SoundCloud

    private func scChanged() {
        guard activeSource == .soundcloud else { return }
        if scPlayer.isActive {
            let previous = nowPlaying?.uri
            nowPlaying = scPlayer.nowPlaying()
            if previous != nowPlaying?.uri { liked = false }
        } else {
            activeSource = .spotify
            nowPlaying = nil
        }
    }

    /// The progress bar extrapolates between updates; pull it back when buffering or a seek made it drift.
    private func scTick() {
        guard activeSource == .soundcloud, let np = nowPlaying, np.source == .soundcloud else { return }
        if abs(np.progressMs(at: Date()) - scPlayer.positionMs) > 1500 { nowPlaying = scPlayer.nowPlaying() }
    }

    private func playSoundCloud(_ c: MusicCollection) {
        guard sc.isConnected else { flash(SCError.notConnected.errorDescription ?? "Connect SoundCloud"); return }
        let request = playRequest
        quietUntil = Date().addingTimeInterval(4)
        Task {
            guard request == playRequest else { return }
            try? await service.pause()
            guard request == playRequest else { return }
            do {
                let playable = try await loadSoundCloudTracks(c).filter(\.isPlayable)
                guard request == playRequest else { return }
                guard !playable.isEmpty else { flash("Nothing playable in \(c.name)"); quietUntil = .distantPast; return }
                activeSource = .soundcloud
                scPlayer.start(c, tracks: playable)
                nowPlaying = scPlayer.nowPlaying()
                liked = false
            } catch {
                guard request == playRequest else { return }
                flash((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            quietUntil = .distantPast
        }
    }

    func refreshSoundCloudIfNeeded(force: Bool = false) async {
        if !sc.isConnected {
            // First run: pick the login up from a SoundCloud tab in Chrome, at most once a minute and never after a "no".
            guard ProcessInfo.processInfo.environment["TUNEGLASS_FIXTURE"] == nil,
                  !UserDefaults.standard.bool(forKey: "scDenied"),
                  Date().timeIntervalSince(lastSCAutoConnect) > 60 else { return }
            lastSCAutoConnect = Date()
            switch await sc.connectFromChrome() {
            case .found: scConnected = true; flash("SoundCloud connected")
            case .denied: UserDefaults.standard.set(true, forKey: "scDenied"); return
            case .unavailable: return
            }
        }
        guard force || Date().timeIntervalSince(lastSCLoad) > 600 else { return }
        do {
            let all = try await sc.collections()
            scCollections = all
            lastSCLoad = Date()
            Self.saveSC(all)
        } catch {
            if force { flash((error as? LocalizedError)?.errorDescription ?? error.localizedDescription) }
        }
    }

    func connectSoundCloud() {
        UserDefaults.standard.set(false, forKey: "scDenied")
        flash("Reading your SoundCloud login from Chrome…")
        Task {
            switch await sc.connectFromChrome() {
            case .found:
                scConnected = true
                flash("SoundCloud connected")
                await refreshSoundCloudIfNeeded(force: true)
            case .denied: flash("Allow Tuneglass to control Chrome in System Settings > Privacy > Automation")
            case .unavailable: flash("Open soundcloud.com in Chrome, signed in, then try again")
            }
            onNeedsShow?()
        }
    }

    func disconnectSoundCloud() {
        playRequest += 1
        if activeSource == .soundcloud { activeSource = .spotify; scPlayer.stop(); nowPlaying = nil }
        sc.disconnect()
        scConnected = false
        scCollections = []
        Self.saveSC([])
    }

    // MARK: sign in

    func signIn() {
        guard phase != .signingIn else { return }
        phase = .signingIn
        onSignInStarted?()
        Task {
            do {
                try await auth.signIn()
                phase = .ready
            } catch {
                phase = .signedOut
                if (error as NSError).code != 1 { flash((error as? LocalizedError)?.errorDescription ?? error.localizedDescription) }
            }
            onNeedsShow?()
        }
    }

    func signOut() {
        auth.signOut()
        panelDidHide()
        nowPlaying = nil
        phase = .signedOut
    }

    // MARK: errors and messages

    func flash(_ text: String) {
        message = text
        messageTask?.cancel()
        messageTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { message = nil }
        }
    }

    private func handle(_ error: Error, quiet: Bool) {
        if case SpotifyError.notSignedIn = error { signOut(); return }
        if case SpotifyError.http(400, _) = error, !auth.isSignedIn { signOut(); return }
        if case SpotifyError.restricted = error { Task { await refreshPlayback() }; return }
        if quiet {
            if case SpotifyError.noDevice = error { nowPlaying = nil }
            return
        }
        flash((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }

    // MARK: cache

    private static var cacheFile: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.moritz.tuneglass")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("collections.json")
    }

    private static func cachedCollections() -> [MusicCollection] {
        guard let data = try? Data(contentsOf: cacheFile) else { return [] }
        return (try? JSONDecoder().decode([MusicCollection].self, from: data)) ?? []
    }

    private static var extrasFile: URL { cacheFile.deletingLastPathComponent().appendingPathComponent("extras.json") }

    private static func loadExtras() -> [MusicCollection] {
        guard let data = try? Data(contentsOf: extrasFile) else { return [] }
        return (try? JSONDecoder().decode([MusicCollection].self, from: data)) ?? []
    }

    private static func saveExtras(_ list: [MusicCollection]) {
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: extrasFile) }
    }

    private static var scFile: URL { cacheFile.deletingLastPathComponent().appendingPathComponent("soundcloud.json") }

    private static func loadSC() -> [MusicCollection] {
        guard let data = try? Data(contentsOf: scFile) else { return [] }
        return (try? JSONDecoder().decode([MusicCollection].self, from: data)) ?? []
    }

    private static func saveSC(_ list: [MusicCollection]) {
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: scFile) }
    }

    private static func loadUsage() -> Usage {
        guard let data = UserDefaults.standard.data(forKey: "usage") else { return Usage() }
        return (try? JSONDecoder().decode(Usage.self, from: data)) ?? Usage()
    }

    private static func saveCollections(_ all: [MusicCollection]) {
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: cacheFile) }
    }
}

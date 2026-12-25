import AppKit
import Network
import WebKit

enum SCWidgetEvent: Equatable {
    case ready, playing(Bool), progress(Int), finished, failed
}

@MainActor
protocol SCEmbeddedPlayback: AnyObject {
    var onEvent: ((SCWidgetEvent) -> Void)? { get set }
    func load(_ track: SCTrack)
    func play()
    func pause()
    func seek(ms: Int)
    func setVolume(_ percent: Int)
    func stop()
}

/// Hosts only the wrapper HTML on loopback. A real secure context is required for the browser's
/// supported encrypted-media APIs. The official iframe handles all licensing and media itself.
@MainActor
private final class SCWidgetPage {
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var active = true
    private let path = "/" + UUID().uuidString + "/player"
    private let html: Data
    private let ready: (URL) -> Void
    private let failed: () -> Void

    init(html: String, ready: @escaping (URL) -> Void, failed: @escaping () -> Void) throws {
        self.html = Data(html.utf8)
        self.ready = ready
        self.failed = failed
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.active else { return }
                if case .ready = state, let port = self.listener?.port {
                    self.ready(URL(string: "http://127.0.0.1:\(port.rawValue)\(self.path)")!)
                } else if case .failed = state { self.failed() }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [connection] in
                guard let self, self.active else { connection.cancel(); return }
                self.connections[ObjectIdentifier(connection)] = connection
                connection.start(queue: .main)
                self.receive(connection, accumulated: Data())
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    self.close(connection)
                }
            }
        }
        listener.start(queue: .main)
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.active else { connection.cancel(); return }
                var request = accumulated
                if let data { request.append(data) }
                if request.count > 8192 { self.close(connection); return }
                guard let headerEnd = request.range(of: Data("\r\n\r\n".utf8)) else {
                    if done || error != nil { self.close(connection) }
                    else { self.receive(connection, accumulated: request) }
                    return
                }
                let header = String(decoding: request[..<headerEnd.lowerBound], as: UTF8.self)
                let valid = header.hasPrefix("GET \(self.path) HTTP/1.")
                let body = valid ? self.html : Data()
                let response = "HTTP/1.1 \(valid ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                var bytes = Data(response.utf8)
                bytes.append(body)
                connection.send(content: bytes, completion: .contentProcessed { [weak self] _ in
                    Task { @MainActor in self?.close(connection) }
                })
            }
        }
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    func stop() {
        active = false
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }
}

/// No browser tab, user-browser cookies, imported credentials, custom keys or DRM implementation.
@MainActor
final class SCWidget: NSObject, SCEmbeddedPlayback, WKNavigationDelegate {
    var onEvent: ((SCWidgetEvent) -> Void)?
    var onDiagnostic: ((String) -> Void)?
    private var webView: WKWebView?
    private var renderWindow: NSPanel?
    private var page: SCWidgetPage?
    private var ready = false
    private var wantedPlaying = true
    private var pendingSeek: Int?
    private var timeout: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private let muted: Bool
    private var volume = 100
    private var generation = 0

    init(muted: Bool = ProcessInfo.processInfo.environment["TUNEGLASS_TEST_MUTE"] != nil) {
        self.muted = muted
    }

    func load(_ track: SCTrack) {
        clear()
        generation += 1
        let gen = generation
        wantedPlaying = true
        ready = false
        pendingSeek = nil
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        config.userContentController.add(Handler(owner: self), name: "soundcloud")
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 166), configuration: config)
        webView?.navigationDelegate = self
        // WebKit needs an AppKit host to start media. Keep it outside every screen, never key or visible.
        let host = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 166),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.hidesOnDeactivate = false
        host.isExcludedFromWindowsMenu = true
        host.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        host.contentView = webView
        host.orderBack(nil)
        renderWindow = host
        beginActivity()
        var embed = URLComponents(string: "https://w.soundcloud.com/player/")!
        embed.queryItems = [
            URLQueryItem(name: "url", value: track.widgetResourceURL.absoluteString),
            URLQueryItem(name: "auto_play", value: "false"),
        ]
        let html = """
        <!doctype html><meta charset="utf-8">
        <iframe id="sc" width="100%" height="166" allow="autoplay; encrypted-media"
          src="\(embed.url!.absoluteString.replacingOccurrences(of: "&", with: "&amp;"))"></iframe>
        <script src="https://w.soundcloud.com/player/api.js"></script>
        <script>
        function send(type,value){window.webkit.messageHandlers.soundcloud.postMessage({type:type,value:value===undefined?null:value})}
        var w=SC.Widget(document.getElementById('sc'));
        ['READY','PLAY','PAUSE','FINISH','ERROR'].forEach(function(e){w.bind(SC.Widget.Events[e],function(){send(e)})});
        w.bind(SC.Widget.Events.PLAY_PROGRESS,function(e){send('POSITION',Number(e.currentPosition))});
        setInterval(function(){w.getPosition(function(n){send('POSITION',Number(n))})},1000);
        </script>
        """
        do {
            page = try SCWidgetPage(html: html, ready: { [weak self] url in
                guard let self, self.generation == gen else { return }
                self.onDiagnostic?("Loopback ready; loading wrapper")
                self.webView?.load(URLRequest(url: url))
            }, failed: { [weak self] in
                guard let self, self.generation == gen else { return }
                self.fail()
            })
            armTimeout()
        } catch { fail() }
    }

    func play() {
        wantedPlaying = true
        beginActivity()
        armTimeout()
        if ready { command("w.play()") }
    }

    func pause() {
        wantedPlaying = false
        endActivity()
        timeout?.cancel()
        if ready { command("w.pause()") }
    }

    func seek(ms: Int) {
        pendingSeek = max(0, ms)
        if ready { command("w.seekTo(\(max(0, ms)))") }
    }

    func setVolume(_ percent: Int) {
        volume = min(max(percent, 0), 100)
        if ready && !muted { command("w.setVolume(\(volume))") }
    }

    private func command(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "SoundCloud playback")
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func armTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled else { return }
            self?.fail()
        }
    }

    fileprivate func receive(_ body: Any) {
        guard let data = body as? [String: Any], let type = data["type"] as? String else { return }
        switch type {
        case "READY":
            onDiagnostic?("Official widget ready")
            ready = true
            command("w.setVolume(\(muted ? 0 : volume))")
            if let pendingSeek { command("w.seekTo(\(pendingSeek))") }
            onEvent?(.ready)
            command(wantedPlaying ? "w.play()" : "w.pause()")
            if !wantedPlaying { timeout?.cancel() }
        case "PLAY": onEvent?(.playing(true))
        case "PAUSE": onEvent?(.playing(false))
        case "POSITION":
            guard let number = data["value"] as? NSNumber, number.doubleValue.isFinite else { return }
            let ms = max(0, min(number.doubleValue, Double(Int32.max)))
            if ms > 0 { timeout?.cancel() }
            onEvent?(.progress(Int(ms)))
        case "FINISH": onEvent?(.finished)
        case "ERROR": fail()
        default: break
        }
    }

    private func fail() {
        timeout?.cancel()
        command("w.pause()")
        onEvent?(.failed)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onDiagnostic?("Wrapper navigation finished")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        onDiagnostic?("Wrapper navigation failed: \((error as NSError).code)")
        fail()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        fail()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

    private func clear() {
        timeout?.cancel()
        timeout = nil
        page?.stop()
        page = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "soundcloud")
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
        renderWindow?.orderOut(nil)
        renderWindow?.close()
        renderWindow = nil
        endActivity()
    }

    func stop() {
        generation += 1
        clear()
        ready = false
        onEvent = nil
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        weak var owner: SCWidget?
        init(owner: SCWidget) { self.owner = owner }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            owner?.receive(message.body)
        }
    }
}

import AppKit
import Foundation

/// Reads and controls SoundCloud playing in a Chrome tab: the tab's own media session for what is playing, and clicks on
/// the page's play, next and previous buttons for control. Only soundcloud.com tabs are touched, and Chrome is never launched.
enum ChromeTab {
    enum Command: String { case toggle, play, pause, next, prev }

    static var chromeRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty }

    private static let readJS = "(function(){try{var ms=navigator.mediaSession;var m=ms&&ms.metadata;if(!m)return '';var w=document.querySelector('.playbackTimeline__progressWrapper');var art=(m.artwork&&m.artwork.length)?m.artwork[0].src:'';return JSON.stringify({t:m.title||'',a:m.artist||'',i:art,p:ms.playbackState==='playing',n:w?Number(w.getAttribute('aria-valuenow')):0,d:w?Number(w.getAttribute('aria-valuemax')):0,u:location.href})}catch(e){return ''}})()"

    private static let stateJS = "(function(){var ms=navigator.mediaSession;if(!ms||!ms.metadata)return '';return ms.playbackState==='playing'?'playing':'paused'})()"

    private static func actionJS(_ c: Command) -> String {
        "(function(c){var b=document.querySelector('.playControls__play');var pl=b&&b.classList.contains('playing');var el=null;if(c=='toggle'||(c=='play'&&!pl)||(c=='pause'&&pl))el=b;else if(c=='next')el=document.querySelector('.playControls__next');else if(c=='prev')el=document.querySelector('.playControls__prev');if(el){el.click();return 'ok'}return 'noop'})('\(c.rawValue)')"
    }

    private static func quoted(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static var readScript: String {
        """
        tell application "Google Chrome"
         set out to ""
         repeat with w in windows
          repeat with t in (every tab of w whose URL contains "soundcloud.com")
           try
            set r to execute t javascript "\(quoted(readJS))"
            if r is not missing value and r is not "" then set out to out & r & linefeed
           end try
          end repeat
         end repeat
         return out
        end tell
        """
    }

    /// Acts on the playing SoundCloud tab, or else the first one with a track loaded (the one the panel shows).
    private static func sendScript(_ c: Command) -> String {
        """
        tell application "Google Chrome"
         set best to missing value
         set bestState to ""
         repeat with w in windows
          repeat with t in (every tab of w whose URL contains "soundcloud.com")
           try
            set s to execute t javascript "\(quoted(stateJS))"
            if s is not missing value and s is not "" then
             if best is missing value or (s is "playing" and bestState is not "playing") then
              set best to t
              set bestState to s
             end if
            end if
           end try
          end repeat
         end repeat
         if best is missing value then return "none"
         return execute best javascript "\(quoted(actionJS(c)))"
        end tell
        """
    }

    private static func run(_ script: String, timeout: TimeInterval = 20) async -> String? {
        await Task.detached { () -> String? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        }.value
    }

    static func read() async -> SCTabState? {
        guard chromeRunning, let text = await run(readScript) else { return nil }
        return SCTabState.choose(SCTabState.parse(text))
    }

    @discardableResult
    static func send(_ c: Command) async -> String? {
        guard chromeRunning else { return nil }
        return await run(sendScript(c))
    }
}

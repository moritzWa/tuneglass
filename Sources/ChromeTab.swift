import AppKit
import Foundation

/// Reads and controls SoundCloud playing in a Chrome tab: the tab's own media session for what is playing, and clicks on
/// the page's play, next and previous buttons for control. Only soundcloud.com tabs are touched, and Chrome is never launched.
enum ChromeTab {
    enum Command: String { case toggle, play, pause, next, prev }

    static var chromeRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty }

    private static let readJS = "(function(){try{var ms=navigator.mediaSession;var m=ms&&ms.metadata;if(!m)return '';var w=document.querySelector('.playbackTimeline__progressWrapper');var vw=document.querySelector('.volume__sliderWrapper');var art=(m.artwork&&m.artwork.length)?m.artwork[0].src:'';return JSON.stringify({t:m.title||'',a:m.artist||'',i:art,p:ms.playbackState==='playing',n:w?Number(w.getAttribute('aria-valuenow')):0,d:w?Number(w.getAttribute('aria-valuemax')):0,u:location.href,v:vw?Number(vw.getAttribute('aria-valuenow')):null})}catch(e){return ''}})()"

    private static let stateJS = "(function(){var ms=navigator.mediaSession;if(!ms||!ms.metadata)return '';return ms.playbackState==='playing'?'playing':'paused'})()"

    private static func actionJS(_ c: Command) -> String {
        "(function(c){var b=document.querySelector('.playControls__play');var pl=b&&b.classList.contains('playing');var el=null;if(c=='toggle'||(c=='play'&&!pl)||(c=='pause'&&pl))el=b;else if(c=='next')el=document.querySelector('.playControls__next');else if(c=='prev')el=document.querySelector('.playControls__prev');if(el){el.click();return 'ok'}return 'noop'})('\(c.rawValue)')"
    }

    /// The page's volume slider only reacts to a drag: hover it open, press on the track, move and release.
    private static func volumeJS(_ percent: Int) -> String {
        "(function(v){var vol=document.querySelector('.volume'),bg=document.querySelector('.volume__sliderBackground');if(!vol||!bg)return 'noop';var fire=function(el,names){names.forEach(function(n){el.dispatchEvent(new MouseEvent(n,{bubbles:true}))})};fire(vol,['mouseover','mouseenter','mousemove']);var b=bg.getBoundingClientRect(),x=b.x+b.width/2,y=b.y+b.height+4-v*b.height;var ev=function(t,el,buttons){el.dispatchEvent(new MouseEvent(t,{bubbles:true,cancelable:true,clientX:x,clientY:y,button:0,buttons:buttons,view:window}))};ev('mousedown',bg,1);ev('mousemove',document,1);ev('mouseup',document,0);fire(vol,['mouseout','mouseleave']);return 'ok'})(\(Double(percent) / 100))"
    }

    /// Same drag trick as the volume slider, on the timeline: press at the clicked spot, move, release.
    private static func seekJS(_ fraction: Double) -> String {
        "(function(f){var w=document.querySelector('.playbackTimeline__progressWrapper');if(!w)return 'noop';var r=w.getBoundingClientRect(),x=r.x+r.width*f,y=r.y+r.height/2;var ev=function(t,el,b){el.dispatchEvent(new MouseEvent(t,{bubbles:true,cancelable:true,clientX:x,clientY:y,button:0,buttons:b,view:window}))};['mouseover','mouseenter','mousemove'].forEach(function(n){ev(n,w,0)});ev('mousedown',w,1);ev('mousemove',document,1);ev('mouseup',document,0);return 'ok'})(\(min(max(fraction, 0), 1)))"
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
    private static func sendScript(_ c: Command) -> String { tabScript(actionJS(c)) }

    private static func tabScript(_ js: String) -> String {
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
         return execute best javascript "\(quoted(js))"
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

    @discardableResult
    static func seek(fraction: Double) async -> String? {
        guard chromeRunning else { return nil }
        let script = tabScript(seekJS(fraction))
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
            if let out = await run(script), out.contains("ok") { return out }
        }
        return nil
    }

    @discardableResult
    static func setVolume(_ percent: Int) async -> String? {
        guard chromeRunning else { return nil }
        let script = tabScript(volumeJS(min(max(percent, 0), 100)))
        // Chrome sometimes drops a script that arrives right after another one.
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
            if let out = await run(script), out.contains("ok") { return out }
        }
        return nil
    }
}

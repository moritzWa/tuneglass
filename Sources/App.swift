import AppKit
import Carbon.HIToolbox
import SwiftUI

final class TunePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    nonisolated(unsafe) private static var action: (() -> Void)?

    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        Self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { GlobalHotKey.action?() }
            return noErr
        }, 1, &spec, nil, &handler)
        guard status == noErr else { return nil }
        let id = EventHotKeyID(signature: OSType(0x54554E45), id: 1)
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var panel: TunePanel!
    private var model: PlayerModel!
    private var hotKey: GlobalHotKey?
    private var keys: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fixture = ProcessInfo.processInfo.environment["TUNEGLASS_FIXTURE"] == "1"
        let auth = SpotifyAuth()
        model = PlayerModel(auth: auth, service: fixture ? FixtureService() : SpotifyService(auth: auth), fixture: fixture)
        model.onNeedsShow = { [weak self] in self?.show() }
        model.onSignInStarted = { [weak self] in self?.panel.orderOut(nil) }
        makePanel()
        auth.anchor = { [weak self] in self?.panel ?? NSWindow() }
        makeMenu()
        // Cmd+Shift+S ("S for Spotify"): physical key ; on his ADNW layout, which types s. It shadows Save As and Slack's
        // saved items, which he does not use. Not Option (Mod3 is Right Option) and not Ctrl+Cmd (a left hand stretch).
        hotKey = GlobalHotKey(keyCode: kVK_ANSI_Semicolon, modifiers: cmdKey | shiftKey) { [weak self] in self?.toggle() }
        keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            guard let self else { return e }
            return self.handle(e)
        }
        if !CommandLine.arguments.contains("--background") { show() }
    }

    private func makePanel() {
        let size = RootView.size
        panel = TunePanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.title = "Tuneglass"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
        glass.style = .regular
        glass.cornerRadius = 26
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 26
        glass.layer?.masksToBounds = true
        let host = NSHostingView(rootView: RootView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        glass.contentView = host
        panel.contentView = glass
    }

    private func makeMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let show = appMenu.addItem(withTitle: "Show Tuneglass", action: #selector(showPanel), keyEquivalent: "")
        show.target = self
        let out = appMenu.addItem(withTitle: "Sign Out of Spotify", action: #selector(signOut), keyEquivalent: "")
        out.target = self
        appMenu.addItem(.separator())
        let connect = appMenu.addItem(withTitle: "Connect SoundCloud from Chrome", action: #selector(connectSoundCloud), keyEquivalent: "")
        connect.target = self
        let disconnect = appMenu.addItem(withTitle: "Disconnect SoundCloud", action: #selector(disconnectSoundCloud), keyEquivalent: "")
        disconnect.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Tuneglass", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        for (name, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: name, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        menu.addItem(editItem)
        NSApp.mainMenu = menu
    }

    @objc private func showPanel() { show() }
    @objc private func signOut() { model.signOut() }
    @objc private func connectSoundCloud() { model.connectSoundCloud() }
    @objc private func disconnectSoundCloud() { model.disconnectSoundCloud() }

    private func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide() } else { show() }
    }

    private func show() {
        if !panel.isVisible { position() }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        model.panelDidShow()
    }

    private func hide() {
        panel.orderOut(nil)
        model.panelDidHide()
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens[0]
        let f = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2 + f.height * 0.08))
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowDidResignKey(_ notification: Notification) {
        if model.phase != .signingIn { hide() }
    }

    /// Focusing a field selects its text; put the caret after what was typed or pasted.
    private func caretToEndSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            NSApp.sendAction(#selector(NSText.moveToEndOfDocument(_:)), to: nil, from: nil)
        }
    }

    private var swallowedKeys = Set<UInt16>()

    private func handle(_ e: NSEvent) -> NSEvent? {
        // A swallowed keyDown must have its keyUp swallowed too, or AppKit beeps for the unhandled keyUp.
        if e.type == .keyUp { return swallowedKeys.remove(e.keyCode) != nil ? nil : e }
        let result = handleKeyDown(e)
        if result == nil { swallowedKeys.insert(e.keyCode) }
        return result
    }

    private func handleKeyDown(_ e: NSEvent) -> NSEvent? {
        guard e.window === panel else { return e }
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        let plain = mods.isEmpty
        let ready = model.phase == .ready
        let searching = model.searchActive
        switch e.keyCode {
        case 53:
            if !model.filter.isEmpty { model.filter = "" } else if searching { model.searchActive = false } else { hide() }
        case 36, 76:
            guard plain else { return e }
            if !ready || searching { model.playSelected() }
        case 125 where ready:
            if searching { model.moveSelection(1) } else { model.selection = 0; model.searchActive = true; caretToEndSoon() }
        case 126 where ready && searching:
            if model.filter.isEmpty && model.selection == 0 { model.searchActive = false } else { model.moveSelection(-1) }
        case 123 where ready && !searching && plain:
            model.previous()
        case 124 where ready && !searching && plain:
            model.next()
        case 49 where ready && !searching && plain:
            model.togglePlay()
        case _ where ready && !searching && plain && (e.characters == "." || e.characters == ","):
            // His arrow chord (right Cmd layer) often carries Shift, so the volume keys are plain ADNW keys, not arrows.
            model.changeVolume(by: e.characters == "." ? Volume.step : -Volume.step)
        default:
            // Keys typed in the few milliseconds before the search field takes focus.
            if ready, searching, !(panel.firstResponder is NSTextView), mods.subtracting(.shift).isEmpty,
               let ch = e.characters, ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value,
               v >= 32, !(0xF700...0xF8FF).contains(v) {
                model.filter += ch
                return nil
            }
            guard ready, !searching else { return e }
            if mods == [.command], e.charactersIgnoringModifiers == "v", let text = NSPasteboard.general.string(forType: .string) {
                model.searchActive = true
                model.filter = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return nil
            }
            if mods.subtracting(.shift).isEmpty, let ch = e.characters, ch.unicodeScalars.count == 1,
               let v = ch.unicodeScalars.first?.value, v > 32, !(0xF700...0xF8FF).contains(v) {
                model.searchActive = true
                model.filter = ch
                return nil
            }
            return e
        }
        return nil
    }
}

@main
@MainActor
struct TuneglassMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

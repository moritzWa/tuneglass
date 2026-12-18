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
        // Physical key J (types t on ADNW): Ctrl+Cmd+T. Option combos are off limits because the Mod3 layer key is Right Option.
        hotKey = GlobalHotKey(keyCode: kVK_ANSI_J, modifiers: cmdKey | controlKey) { [weak self] in self?.toggle() }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.handle(e) ?? e }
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

    private func handle(_ e: NSEvent) -> NSEvent? {
        guard e.window === panel else { return e }
        let plain = e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        let empty = model.filter.isEmpty
        switch e.keyCode {
        case 53:
            if empty { hide() } else { model.filter = "" }
        case 36, 76:
            guard plain else { return e }
            model.playSelected()
        case 125 where model.phase == .ready:
            model.moveSelection(1)
        case 126 where model.phase == .ready:
            model.moveSelection(-1)
        case 123 where empty && plain && model.phase == .ready:
            model.previous()
        case 124 where empty && plain && model.phase == .ready:
            model.next()
        case 49 where empty && plain && model.phase == .ready:
            model.togglePlay()
        default:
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

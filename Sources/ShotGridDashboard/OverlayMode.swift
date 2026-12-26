import AppKit
import Carbon
import SwiftUI

/// Floating overlay mode (`--overlay` or `SGD_OVERLAY=1`): runs ShotGrid Dashboard
/// as a background accessory process with no Dock icon and presents `ContentView`
/// inside a non-activating floating `NSPanel` above fullscreen apps (including
/// Rust PCoIP) when summoned via ⌥⌘G or DistributedNotificationCenter.
///
/// Standalone launches (without `--overlay`) behave identically to before, and
/// still listen for `toggleOverlay` so Rust PCoIP's menu item can surface them.
@MainActor
enum OverlayMode {
    static let toggleNotification = Notification.Name("com.shotgriddashboard.toggleOverlay")
    static let showNotification = Notification.Name("com.shotgriddashboard.showOverlay")
    static let hideNotification = Notification.Name("com.shotgriddashboard.hideOverlay")
    static let quitNotification = Notification.Name("com.shotgriddashboard.quitOverlay")

    static let enabled: Bool = {
        CommandLine.arguments.contains("--overlay")
            || ProcessInfo.processInfo.environment["SGD_OVERLAY"] == "1"
    }()

    /// Surface the dashboard without breaking fullscreen Spaces when in overlay mode.
    static func bringToFront() {
        if enabled {
            OverlayController.shared.show()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }
}

/// A non-activating floating panel that can take keyboard focus above fullscreen
/// Spaces without switching Spaces or stealing the menu bar.
final class ShotGridOverlayPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onCommandKey: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onCommandKey, onCommandKey(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class OverlayController: NSObject, NSWindowDelegate {
    static let shared = OverlayController()

    private static let hotKeySignature = OSType(0x5347_4442) // "SGDB"
    private static let frameKey = "overlayPanelSize"

    private weak var store: DashboardStore?
    private var panel: ShotGridOverlayPanel?
    private var spaceHotKey: EventHotKeyRef?
    private var spaceClaimed = false
    private let spotlight = OverlaySpotlightShortcut()
    private var previousApp: NSRunningApplication?
    private var activeToken: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private var terminating = false
    private var observersInstalled = false

    func install(store: DashboardStore) {
        self.store = store
        installDistributedObservers()
        if OverlayMode.enabled {
            installHotKey()
            // Build eagerly off-screen so first summon is instant.
            _ = ensurePanel()
        }
    }

    private func installDistributedObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleToggle), name: OverlayMode.toggleNotification, object: nil)
        dnc.addObserver(self, selector: #selector(handleShow), name: OverlayMode.showNotification, object: nil)
        dnc.addObserver(self, selector: #selector(handleHide), name: OverlayMode.hideNotification, object: nil)
        if OverlayMode.enabled {
            dnc.addObserver(self, selector: #selector(handleQuit), name: OverlayMode.quitNotification, object: nil)
        }
    }

    private func installHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    OverlayController.shared.hotKeyPressed()
                }
            }
            return noErr
        }, 1, &eventType, nil, nil)
        // Recover Spotlight ⌘Space if an earlier overlay run crashed while holding it.
        spotlight.recoverAfterCrash()
        // Ensure SIGTERM / SIGINT also restore Spotlight ⌘Space before exiting.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                MainActor.assumeIsolated {
                    OverlayController.shared.releaseShortcuts()
                    NSApp.terminate(nil)
                }
            }
            src.resume()
            signalSources.append(src)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontmostChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontmostChanged(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil
        )
        frontmostChanged()
    }

    private func isPcoip(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        // Only claim ⌘Space for the active desktop session, not the Sign-in helper.
        if app.bundleIdentifier == "local.pcoip.rust-client.desktop" { return true }
        if app.executableURL?.lastPathComponent == "pcoip-rs" { return true }
        return false
    }

    private func isRemoteSession(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        return app == NSRunningApplication.current || isPcoip(app)
    }

    /// Claim ⌘Space ONLY while Rust PCoIP or the overlay is frontmost; release
    /// ⌘Space back to Spotlight whenever a non-PCoIP app takes focus. Also hide
    /// the overlay if Rust PCoIP was just activated (e.g. user clicked into it).
    @objc func frontmostChanged(_ note: Notification? = nil) {
        guard OverlayMode.enabled, !terminating else { return }
        if let activated = note?.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           isPcoip(activated),
           let panel, panel.isVisible {
            hideWithoutActivatingPrevious()
        }
        let front = NSWorkspace.shared.frontmostApplication
        let ours = isRemoteSession(front)
        if ours, !spaceClaimed {
            spaceClaimed = true
            spotlight.suspend()
            RegisterEventHotKey(
                UInt32(kVK_Space),
                UInt32(cmdKey),
                EventHotKeyID(signature: Self.hotKeySignature, id: 1),
                GetApplicationEventTarget(),
                0,
                &spaceHotKey
            )
        } else if !ours, spaceClaimed {
            spaceClaimed = false
            if let key = spaceHotKey {
                UnregisterEventHotKey(key)
                spaceHotKey = nil
            }
            spotlight.restore()
        }
    }

    /// Called by `AppDelegate.applicationDidResignActive` — hide only if focus
    /// moved to Rust PCoIP, leaving the overlay visible when switching to other apps.
    func hideOnResignActive() {
        guard OverlayMode.enabled, let panel, panel.isVisible else { return }
        let front = NSWorkspace.shared.frontmostApplication
        if isPcoip(front) {
            hideWithoutActivatingPrevious()
        } else if front == NSRunningApplication.current {
            DispatchQueue.main.async { [weak self] in
                guard let self, let panel = self.panel, panel.isVisible, !NSApp.isActive else { return }
                if self.isPcoip(NSWorkspace.shared.frontmostApplication) {
                    self.hideWithoutActivatingPrevious()
                }
            }
        }
    }

    private func hideWithoutActivatingPrevious() {
        guard let panel, panel.isVisible else { return }
        saveSize(panel.frame.size)
        panel.orderOut(nil)
        endLatencyActivity()
    }

    private func beginLatencyActivity() {
        guard activeToken == nil else { return }
        activeToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "ShotGrid overlay active"
        )
    }

    private func endLatencyActivity() {
        if let token = activeToken {
            ProcessInfo.processInfo.endActivity(token)
            activeToken = nil
        }
    }

    func hotKeyPressed() {
        guard isRemoteSession(NSWorkspace.shared.frontmostApplication) else {
            frontmostChanged()
            return
        }
        toggle()
    }

    func releaseShortcuts() {
        terminating = true
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let key = spaceHotKey {
            UnregisterEventHotKey(key)
            spaceHotKey = nil
        }
        spaceClaimed = false
        spotlight.restore()
    }

    @objc private func handleToggle() {
        if OverlayMode.enabled {
            toggle()
        } else if let win = NSApp.windows.first(where: { $0.canBecomeMain }) {
            if NSApp.isActive && win.isVisible {
                NSApp.hide(nil)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                win.makeKeyAndOrderFront(nil)
            }
        }
    }

    @objc private func handleShow() {
        OverlayMode.bringToFront()
    }

    @objc private func handleHide() {
        if OverlayMode.enabled {
            hide()
        }
    }

    @objc private func handleQuit() {
        guard OverlayMode.enabled else { return }
        releaseShortcuts()
        NSApp.terminate(nil)
    }

    func toggle() {
        if let panel, panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        guard let panel = ensurePanel() else { return }
        if !panel.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            if front != NSRunningApplication.current {
                previousApp = front
            }
            position(panel)
        }
        beginLatencyActivity()
        // As an `.accessory` app, activating does not switch away from a
        // fullscreen Space, and gives full foreground QoS + 120 Hz ProMotion
        // scrolling instead of macOS's throttled inactive-panel refresh rate.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.focusContent()
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        saveSize(panel.frame.size)
        panel.orderOut(nil)
        endLatencyActivity()
        if let prev = previousApp, prev != NSRunningApplication.current {
            prev.activate()
        }
        frontmostChanged()
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let saved = loadSize()
        let width = min(max(saved.width, 900), area.width - 48)
        let height = min(max(saved.height, 520), area.height - 48)
        let x = area.midX - width / 2
        let y = area.midY - height / 2
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
    }

    private func loadSize() -> NSSize {
        if let raw = UserDefaults.standard.string(forKey: Self.frameKey) {
            let parts = raw.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 {
                return NSSize(width: parts[0], height: parts[1])
            }
        }
        return NSSize(width: 1180, height: 760)
    }

    private func saveSize(_ size: NSSize) {
        UserDefaults.standard.set("\(Int(size.width))x\(Int(size.height))", forKey: Self.frameKey)
    }

    private func ensurePanel() -> ShotGridOverlayPanel? {
        if let panel { return panel }
        guard let store else { return nil }
        let size = loadSize()
        let panel = ShotGridOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "ShotGrid"
        panel.level = .floating
        // Float above fullscreen Spaces (including Rust PCoIP) on every Space.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 900, height: 520)
        panel.delegate = self

        let rootView = ContentView()
            .environment(store)
            .defaultAppStorage(Demo.defaults)
            .frame(minWidth: 900, minHeight: 520)
        let hosting = NSHostingController(rootView: rootView)
        panel.contentViewController = hosting

        panel.onEscape = { [weak self] in
            MainActor.assumeIsolated { self?.handleEscape() }
        }
        panel.onCommandKey = { [weak self] event in
            MainActor.assumeIsolated { self?.handleCommandKey(event) ?? false }
        }

        self.panel = panel
        return panel
    }

    private func handleEscape() {
        guard let store else { hide(); return }
        if store.attachmentPreview != nil {
            store.attachmentPreview = nil
            return
        }
        if store.switcherOpen {
            store.switcherOpen = false
            return
        }
        if store.mediaTarget != nil {
            store.mediaTarget = nil
            return
        }
        if store.quickLook {
            store.quickLook = false
            return
        }
        if store.isTyping {
            panel?.focusContent()
            return
        }
        hide()
    }

    private func handleCommandKey(_ event: NSEvent) -> Bool {
        guard let store else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command {
            switch chars {
            case "w":
                hide()
                return true
            case "k", "f":
                store.switcherOpen = true
                return true
            case "y":
                if store.mediaTarget == nil,
                   store.quickLook || (store.currentScope != .inbox && store.currentItem != nil) {
                    store.quickLook.toggle()
                    return true
                }
            case "0":
                ListID.show(ListID.inbox)
                return true
            case "1":
                ListID.show("ready")
                return true
            case "2":
                ListID.show("revisions")
                return true
            case "3":
                ListID.show("approvals")
                return true
            case "4":
                ListID.show(DashboardStore.pendingID)
                return true
            case "5":
                ListID.show(ListID.done)
                return true
            case "r":
                Task { await store.refresh(store.currentScope) }
                return true
            case ".":
                #if !NO_HOUDINI
                if store.somethingRunning {
                    Metrics.shared.click("key_stop")
                    store.stopActiveRun()
                    return true
                }
                #endif
            default:
                if event.keyCode == 125 { // ⌘↓
                    store.openSelectedMedia()
                    return true
                }
                if (event.keyCode == 36 || event.keyCode == 76), !store.isTyping { // ⌘⏎
                    Metrics.shared.event("key", ["key": "cmd-return"])
                    store.primaryRequest = Date()
                    return true
                }
            }
        } else if mods == [.command, .shift] {
            switch chars {
            case "o":
                store.openSelectedInShotGrid()
                return true
            case "r":
                Task { await store.refresh(.full) }
                return true
            default:
                break
            }
        } else if mods == [.command, .option], chars == "i" {
            store.showDetails.toggle()
            return true
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if let panel {
            saveSize(panel.frame.size)
        }
        endLatencyActivity()
        if let prev = previousApp, prev != NSRunningApplication.current {
            prev.activate()
        }
        frontmostChanged()
    }

    func windowDidResize(_ notification: Notification) {
        if let panel, panel.isVisible {
            saveSize(panel.frame.size)
        }
    }
}

/// Temporarily disables Spotlight's ⌘Space (symbolic hot key 64) only while
/// Rust PCoIP or the overlay panel is frontmost, with crash recovery.
final class OverlaySpotlightShortcut {
    typealias IsEnabled = @convention(c) (Int32) -> Bool
    typealias SetEnabled = @convention(c) (Int32, Bool) -> Int32
    typealias GetValue = @convention(c) (
        Int32, UnsafeMutablePointer<UInt16>,
        UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt32>
    ) -> Int32

    private let isEnabled: IsEnabled?
    private let setEnabled: SetEnabled?
    private let getValue: GetValue?
    private static let marker = "sgOverlaySuspendedSpotlight"
    private static let spotlightHotKey: Int32 = 64 // ⌘Space

    init() {
        let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        isEnabled = dlsym(sky, "CGSIsSymbolicHotKeyEnabled").map { unsafeBitCast($0, to: IsEnabled.self) }
        setEnabled = dlsym(sky, "CGSSetSymbolicHotKeyEnabled").map { unsafeBitCast($0, to: SetEnabled.self) }
        getValue = dlsym(sky, "CGSGetSymbolicHotKeyValue").map { unsafeBitCast($0, to: GetValue.self) }
    }

    private func claimsSpotlight() -> Bool {
        guard let isEnabled, let getValue, isEnabled(Self.spotlightHotKey) else { return false }
        var character: UInt16 = 0, key: UInt16 = 0, modifiers: UInt32 = 0
        return getValue(Self.spotlightHotKey, &character, &key, &modifiers) == 0
            && key == 49 && modifiers == 0x10_0000
    }

    func suspend() {
        guard let setEnabled, claimsSpotlight() else { return }
        UserDefaults.standard.set(true, forKey: Self.marker)
        _ = setEnabled(Self.spotlightHotKey, false)
    }

    func restore() {
        guard UserDefaults.standard.bool(forKey: Self.marker), let setEnabled else { return }
        _ = setEnabled(Self.spotlightHotKey, true)
        UserDefaults.standard.removeObject(forKey: Self.marker)
    }

    func recoverAfterCrash() {
        restore()
    }
}

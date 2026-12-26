import AppKit
import ImageIO
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the store exists, so the Dock menu can list unread notes.
    weak var store: DashboardStore? {
        didSet { notificationRouter.store = store }
    }
    let notificationRouter = NotificationRouter()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !OverlayMode.enabled
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if OverlayMode.enabled {
            MainActor.assumeIsolated { OverlayController.shared.show() }
            return false
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard OverlayMode.enabled else { return }
        MainActor.assumeIsolated {
            for url in urls {
                self.store?.open(link: url)
            }
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        if OverlayMode.enabled {
            MainActor.assumeIsolated { OverlayController.shared.hideOnResignActive() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if OverlayMode.enabled {
            MainActor.assumeIsolated { OverlayController.shared.releaseShortcuts() }
        }
    }

    /// Test mode runs out of sight: no Dock icon, never takes focus, and its
    /// window is moved off-screen as soon as it exists (stills still capture it).
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Diagnostics: who had the keyboard when Space or ←/→ was pressed (the log
        // shows why a shortcut didn't fire). Events pass through unchanged.
        // Space for Quick Look is handled here, before SwiftUI, so it works whatever
        // SwiftUI thinks has focus (it stopped working after closing the full viewer).
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Real arrow keys carry the .function and .numericPad flags; only actual
            // modifiers (⌘ ⌥ ⌃ ⇧) mean "not ours".
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // ⌘V in a revision round's instructions box with an image on the clipboard:
            // the screenshot goes to the round (the text box would drop it). Text pastes as usual.
            if mods == .command, event.keyCode == 9 {
                let pasted = MainActor.assumeIsolated { () -> Bool in
                    guard let store = self?.store, let item = store.revisionComposerFocus else { return false }
                    return store.pasteRevisionImage(item)
                }
                if pasted { return nil }
            }
            // ⇧←/⇧→ switch playblast categories in the viewer; otherwise no modifiers.
            let shiftArrow = mods == .shift && [123, 124].contains(event.keyCode)
            // A note image open in the app: ←/→ step through the note's images, Esc closes.
            if mods.isEmpty, [53, 123, 124].contains(event.keyCode) {
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let store = self?.store, store.attachmentPreview != nil else { return false }
                    if event.keyCode == 53 { store.attachmentPreview = nil } else { store.stepAttachment(event.keyCode == 123 ? -1 : 1) }
                    return true
                }
                if handled { return nil }
            }
            guard [15, 48, 49, 123, 124, 125, 126].contains(event.keyCode), mods.isEmpty || shiftArrow else { return event }
            if event.keyCode == 15 {  // R in the viewer: reply at the current frame
                return MainActor.assumeIsolated { () -> NSEvent? in
                    guard let store = self?.store, store.mediaTarget != nil, !store.isTyping else { return event }
                    store.viewerKey = .init(key: "reply")
                    return nil
                }
            }
            if event.keyCode == 48 {  // Tab: only Compare's side switch
                return MainActor.assumeIsolated { () -> NSEvent? in
                    guard let store = self?.store, store.mediaTarget != nil, store.viewerComparing, !store.isTyping else { return event }
                    store.viewerKey = .init(key: "tab")
                    return nil
                }
            }
            return MainActor.assumeIsolated { () -> NSEvent? in
                guard let store = self?.store else { return event }
                let responder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)).prefix(40) } ?? "none"
                let name = (shiftArrow ? "shift-" : "") + ([49: "space", 123: "left", 124: "right", 125: "down", 126: "up"][event.keyCode] ?? "?")
                store.log("key \(name): typing=\(store.isTyping) quickLook=\(store.quickLook) viewer=\(store.mediaTarget != nil) responder=\(responder)")
                // The full viewer: Space plays, ←/→ step frames, ↑/↓ change version.
                if store.mediaTarget != nil, !store.isTyping {
                    if event.keyCode == 49 && event.isARepeat { return nil }
                    store.viewerKey = .init(key: name)
                    return nil
                }
                guard !shiftArrow, event.keyCode == 49, !event.isARepeat, !store.isTyping, store.mediaTarget == nil,
                      store.quickLook || (store.currentScope != .inbox && store.currentItem != nil) else { return event }
                store.quickLook.toggle()
                return nil  // handled
            }
        }
        // Track whether a text field or editor has the keyboard (see DashboardStore.isTyping).
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow, window.isKeyWindow, let store = self?.store else { return }
                let typing = (window.firstResponder as? NSTextView)?.isEditable == true  // not selectable labels
                if store.isTyping != typing {
                    store.isTyping = typing
                    store.log("keyboard: \(typing ? "text field" : "list")")
                }
            }
        }
        if Demo.enabled {
            // The window's size, place and restore state live in your real settings
            // whatever the app's own settings are; a demo or test run leaves them be.
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { (note.object as? NSWindow)?.stopSavingState() }
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { (note.object as? NSWindow)?.stopSavingState() }
            }
        } else if Demo.test == nil, !OverlayMode.enabled {
            // Restore the saved frame immediately before the first paint (no 300 ms jump).
            let restore: (Notification) -> Void = { note in
                MainActor.assumeIsolated {
                    guard let window = note.object as? NSWindow, window.canBecomeMain else { return }
                    window.rememberFrame()
                }
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main, using: restore)
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main, using: restore)
        }
        guard Demo.test != nil else { return }
        NSApp.setActivationPolicy(.accessory)
        // A test runs hidden and off-screen: if it ever hangs it would catch the next
        // launch of the app (Daniel: "the app isn't opening", 2026-10-15). Never outlive 2 minutes.
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { exit(3) }
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow, window.frame.minX > -5000 else { return }
                window.setFrame(NSRect(x: -20000, y: -20000, width: 1600, height: 900), display: false)
            }
        }
    }

    /// Right-click (or long-press) the Dock icon: newest unread notes.
    @MainActor
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let store else { return nil }
        let menu = NSMenu()
        let unread = (store.data?.notes ?? []).filter(store.isUnread)
        let header = NSMenuItem(title: unread.isEmpty ? "Inbox: all read" : "Inbox: \(unread.count) unread",
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        // Starred reviewers first; each line says what the note wants.
        let ordered = unread.filter { store.starredPeople.contains($0.author ?? "") }
            + unread.filter { !store.starredPeople.contains($0.author ?? "") }
        for note in ordered.prefix(8) {
            let shot = note.entity?.name ?? note.links.first ?? ""
            let text = note.content.replacingOccurrences(of: "\n", with: " ")
            let star = store.starredPeople.contains(note.author ?? "") ? "★ " : ""
            let want = note.isNote ? " — \(store.reading(note.id, note.content).summary)" : ""
            let item = NSMenuItem(title: "\(star)\(shot) · \(note.author ?? "")\(want)", action: #selector(openNote(_:)), keyEquivalent: "")
            item.toolTip = text
            item.representedObject = note.id
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Inbox", action: #selector(openNote(_:)), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        return menu
    }

    @MainActor @objc private func openNote(_ sender: NSMenuItem) {
        OverlayMode.bringToFront()
        store?.requestInbox(note: sender.representedObject as? Int)
    }
}

@main
enum Entrypoint {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let first = args.first, ["--shot-notes", "--statuses", "--find", "--qc-version", "--section", "--inbox", "--timeline"].contains(first) {
            runHeadless(args)
        } else if OverlayMode.enabled {
            MainActor.assumeIsolated { runOverlay() }
        } else {
            ShotGridDashboardApp.main()
        }
    }

    @MainActor
    private static func runOverlay() {
        setpriority(PRIO_PROCESS, 0, 0)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Standard Edit menu so ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z work in overlay text fields.
        let mainMenu = NSMenu()
        let editHolder = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editHolder.submenu = editMenu
        mainMenu.addItem(editHolder)
        app.mainMenu = mainMenu
        let delegate = AppDelegate()
        let store = DashboardStore()
        delegate.store = store
        app.delegate = delegate
        if Demo.defaults.string(forKey: "houdiniConnection") == "local" {
            Demo.defaults.set("studio", forKey: "houdiniConnection")
        }
        Metrics.shared.start(root: store.root, context: {
            ["list": Demo.defaults.string(forKey: ListID.key) ?? "?",
             "tab": Demo.defaults.string(forKey: DetailsTab.key) ?? "notes"]
        })
        if Demo.test == nil {
            StallMonitor.shared.start(context: {
                MainActor.assumeIsolated {
                    let list = Demo.defaults.string(forKey: ListID.key) ?? "?"
                    let tab = Demo.defaults.string(forKey: DetailsTab.key) ?? "notes"
                    let busy = store.shotRuns.values.contains(where: \.isActive) ? " · run going" : ""
                    return "list \(list) · tab \(tab)\(busy)"
                }
            }, log: { line in MainActor.assumeIsolated { store.log(line) } })
        }
        if Demo.test == nil, !Demo.enabled {
            UNUserNotificationCenter.current().delegate = delegate.notificationRouter
            if InboxNotifier.enabled { InboxNotifier.requestPermission() }
        }
        OverlayController.shared.install(store: store)
        Task { await store.start() }
        withExtendedLifetime((delegate, store)) {
            app.run()
        }
    }

    private static func runHeadless(_ args: [String]) -> Never {
        let sem = DispatchSemaphore(value: 0)
        var exitCode: Int32 = 0
        Task {
            let client = ShotGridClient(root: DashboardStore.defaultRoot)
            do {
                let data: Data
                switch args[0] {
                case "--shot-notes":
                    guard args.count >= 2, let id = Int(args[1]) else {
                        throw ShotGridClient.ClientError.invalidArgument("Usage: --shot-notes <id> [Shot|Asset]")
                    }
                    let entityType = args.count >= 3 ? args[2] : "Shot"
                    data = try await client.shotNotesJSON(id: id, entityType: entityType)
                case "--statuses":
                    let choices = try await client.allStatusChoices()
                    let raw = choices.mapValues { list in list.map { ["code": $0.code, "name": $0.name] } }
                    data = try JSONSerialization.data(withJSONObject: raw)
                case "--find":
                    guard args.count >= 2 else {
                        throw ShotGridClient.ClientError.invalidArgument("Usage: --find <text>")
                    }
                    let results = try await client.findEntities(args[1])
                    let raw = results.map { r -> [String: Any] in
                        [
                            "type": r.type, "id": r.id, "code": r.code,
                            "episode": r.episode ?? NSNull(), "assetType": r.assetType ?? NSNull(),
                            "fxArtists": r.fxArtists, "fxStatus": r.fxStatus ?? NSNull(),
                            "fxStatusName": r.fxStatusName ?? NSNull(), "mine": r.mine,
                        ]
                    }
                    data = try JSONSerialization.data(withJSONObject: ["results": raw])
                case "--qc-version":
                    guard args.count >= 2, let shotId = Int(args[1]) else {
                        throw ShotGridClient.ClientError.invalidArgument("Usage: --qc-version <shotId> [since]")
                    }
                    let since = args.count >= 3 ? args[2] : nil
                    let v = try await client.qcVersion(shotId: shotId, since: since)
                    let payload: [String: Any]
                    if let v {
                        let ver: [String: Any] = [
                            "code": v.code, "status": v.status ?? NSNull(),
                            "statusName": v.statusName ?? NSNull(), "created": v.created ?? NSNull(),
                        ]
                        payload = ["version": ver]
                    } else {
                        payload = ["version": NSNull()]
                    }
                    data = try JSONSerialization.data(withJSONObject: payload)
                case "--section":
                    guard args.count >= 2 else {
                        throw ShotGridClient.ClientError.invalidArgument("Usage: --section <id>")
                    }
                    let patch = try await client.dashboardPatch(sectionIDs: [args[1]], includeInbox: false)
                    data = try JSONEncoder().encode(patch.sections)
                case "--inbox":
                    let patch = try await client.dashboardPatch(sectionIDs: [], includeInbox: true)
                    data = try JSONEncoder().encode(patch.notes ?? [])
                case "--timeline":
                    guard args.count >= 3, let id = Int(args[2]) else {
                        throw ShotGridClient.ClientError.invalidArgument("Usage: --timeline <Shot|Asset> <id>")
                    }
                    let tl = try await client.timeline(entityType: args[1], entityId: id)
                    data = try JSONEncoder().encode(tl)
                default:
                    throw ShotGridClient.ClientError.invalidArgument("Unknown CLI flag: \(args[0])")
                }
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } catch {
                let err = (try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription]))
                    ?? Data("{\"error\":\"unknown\"}\n".utf8)
                FileHandle.standardOutput.write(err)
                FileHandle.standardOutput.write(Data("\n".utf8))
                exitCode = 1
            }
            sem.signal()
        }
        sem.wait()
        Foundation.exit(exitCode)
    }
}

struct ShotGridDashboardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = DashboardStore()

    init() {
        // Launched from `swift run` there is no bundle; still behave as a regular app.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        // One window: a link that launched the app opened a second one under WindowGroup
        // (both then played the linked playblast, 2026-10-15). Everything else here
        // already assumes the single main window.
        Window("ShotGrid", id: "main") {
            ContentView()
                .environment(store)
                .defaultAppStorage(Demo.defaults)  // demo/test runs: their own settings
                .frame(minWidth: 900, minHeight: 520)
                .onOpenURL { store.open(link: $0) }
                // Links (sgdash://, from Teams through TeamsChromeRouter) go to this
                // window; without this SwiftUI opens a new window per link.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .task {
                    appDelegate.store = store
                    OverlayController.shared.install(store: store)
                    // Usage metrics (logs/metrics.jsonl), every mode, each line says which.
                    Metrics.shared.start(root: store.root, context: {
                        ["list": Demo.defaults.string(forKey: ListID.key) ?? "?",
                         "tab": Demo.defaults.string(forKey: DetailsTab.key) ?? "notes"]
                    })
                    // Real hitches, logged as "stall:" with what was on screen.
                    if Demo.test == nil {
                        let store = store
                        StallMonitor.shared.start(context: {
                            MainActor.assumeIsolated {
                                let list = Demo.defaults.string(forKey: ListID.key) ?? "?"
                                let tab = Demo.defaults.string(forKey: DetailsTab.key) ?? "notes"
                                let busy = store.shotRuns.values.contains(where: \.isActive) ? " · run going" : ""
                                return "list \(list) · tab \(tab)\(busy)"
                            }
                        }, log: { line in MainActor.assumeIsolated { store.log(line) } })
                    }
                    // The workstation is the only Houdini now: an old "This Computer" choice goes.
                    if Demo.defaults.string(forKey: "houdiniConnection") == "local" {
                        Demo.defaults.set("studio", forKey: "houdiniConnection")
                    }
                    if Demo.test == nil, !Demo.enabled {
                        UNUserNotificationCenter.current().delegate = appDelegate.notificationRouter
                        if InboxNotifier.enabled { InboxNotifier.requestPermission() }
                    }
                    // The toolbar's search field grabs the keyboard at launch; give it
                    // to the list instead so Space and the arrow keys work straight away.
                    if Demo.test == nil, !Demo.enabled {
                        NSApp.windows.first { $0.canBecomeMain }?.rememberFrame()
                    }
                    Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        let window = NSApp.windows.first { $0.canBecomeMain }
                        window?.focusContent()
                    }
                    await store.start()
                }
        }
        // Every shortcut lives in a menu, so it can be found there (Apple's rule).
        .commands {
            CommandGroup(after: .newItem) {
                Button("Quick Look") {
                    guard store.mediaTarget == nil,
                          store.quickLook || (store.currentScope != .inbox && store.currentItem != nil) else { return }
                    store.quickLook.toggle()
                }
                    .keyboardShortcut("y")
                Button("View Media") { store.openSelectedMedia() }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                Button("Open in ShotGrid") { store.openSelectedInShotGrid() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(after: .toolbar) {
                Button("Go to Shot…") { store.switcherOpen = true }.keyboardShortcut("k")
                Button("Find a Shot…") { store.switcherOpen = true }.keyboardShortcut("f")
                Button("Do Next Step") {
                    Metrics.shared.event("key", ["key": "cmd-return"])
                    store.primaryRequest = Date()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(store.isTyping)
                Button("Stop the Run") {
                    Metrics.shared.click("key_stop")
                    store.stopActiveRun()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!store.somethingRunning)
                .houdiniOnly()
                Button("Recurring Notes…") { store.patternsOpen = true }
                Divider()
                Button("Inbox") { ListID.show(ListID.inbox) }.keyboardShortcut("0")
                Button("Ready") { ListID.show("ready") }.keyboardShortcut("1")
                Button("Revisions") { ListID.show("revisions") }.keyboardShortcut("2")
                Button("Approvals") { ListID.show("approvals") }.keyboardShortcut("3")
                Button("Pending") { ListID.show(DashboardStore.pendingID) }.keyboardShortcut("4")
                Button("Done") { ListID.show(ListID.done) }.keyboardShortcut("5")
                Divider()
                Button(store.showDetails ? "Hide Details" : "Show Details") { store.showDetails.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                // Also in the toolbar's View Options; here so every action has a menu home.
                Button("Expand All Groups") {
                    if case .section(let id) = store.currentScope { store.expandAllGroups(in: id) }
                }
                .disabled(store.currentScope == .inbox)
                Button("Collapse All Groups") {
                    if case .section(let id) = store.currentScope { store.collapseAllGroups(in: id) }
                }
                .disabled(store.currentScope == .inbox)
                Divider()
                Button("Refresh This View") {
                    Task {
                        if Demo.defaults.string(forKey: ListID.key) == ListID.review {
                            await store.refreshReview()
                        } else {
                            await store.refresh(store.currentScope)
                        }
                    }
                }
                    .keyboardShortcut("r")
                Button("Full Refresh") { Task { await store.refresh(.full) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Divider()
            }
            CommandMenu("Debug") {
                Button("Open Debug Log") { NSWorkspace.shared.open(store.logURL) }
                Button("Reveal Cache Folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([store.cacheURL.deletingLastPathComponent()])
                }
            }
        }
        // Preferences go in Settings (⌘,), not in menus.
        Settings {
            SettingsView().environment(store).defaultAppStorage(Demo.defaults)
        }
    }

    /// Switches lists (the window reads the same setting).
}

/// The selected category: an accent-tinted Liquid Glass thumb that slides from
/// pill to pill (one view, moved with matchedGeometryEffect, so it animates like
/// a system segmented control). Glass needs macOS 26; before that it's a solid
/// accent capsule. Hover shows a faint capsule.
struct PillHighlight: ViewModifier {
    let selected: Bool
    let hovered: Bool
    let space: Namespace.ID
    var neutral = false

    func body(content: Content) -> some View {
        content.background {
            if selected {
                thumb.matchedGeometryEffect(id: "selectedPill", in: space)
            } else if hovered {
                Capsule().fill(Color.primary.opacity(0.08))
            }
        }
    }

    @ViewBuilder private var thumb: some View {
        if neutral {
            Capsule().fill(PanelStyle.card)
                .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
        } else {
            // Solid blue, as in the mockup: a tinted glass thumb went grey whenever the
            // window was behind another.
            Capsule().fill(Color.accentColor)
        }
    }
}

struct SettingsView: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("checkInbox", store: Demo.defaults) private var checksInbox = true
    @AppStorage("dimQuietNotes") private var dimQuiet = true
    @AppStorage("readNotesWithModel") private var readWithModel = true
    @AppStorage("notifyInbox", store: Demo.defaults) private var notifyInbox = true
    @AppStorage("debugCacheOnly", store: Demo.defaults) private var cacheOnly = false

    var body: some View {
        Form {
            Section("Inbox") {
                Toggle("Check the inbox every 15 minutes", isOn: $checksInbox)
                Text("Only notes are fetched, so the lists never move on their own. Paused while you're away (30 minutes without keyboard or mouse); checked again when you're back.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Notes") {
                Toggle("Dim notes and lines with nothing to do", isOn: $dimQuiet)
                Toggle("Read notes with Apple Intelligence", isOn: $readWithModel)
                    .onChange(of: readWithModel) { store.readNotes() }
                Text(NoteModel.unavailableReason.map { "\($0); using the built-in rules for now." }
                     ?? "On this Mac only. Notes are read once and kept; the rules fill in until then.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Notifications") {
                Toggle("Notify me when the inbox check finds something new", isOn: $notifyInbox)
                    .onChange(of: notifyInbox) { if notifyInbox { InboxNotifier.requestPermission() } }
            }
            Section("Advanced") {
                Toggle("Start from saved data only (skip the launch refresh)", isOn: $cacheOnly)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
    }
}

enum Destination: Hashable {
    case section(String)
    case inbox
}

struct ContentView: View {
    @Environment(DashboardStore.self) var store
    /// The list on screen (a page section id).
    @AppStorage(ListID.key) var currentList = "ready"
    /// Lists whose table has been built: each keeps its own, so going back is a show,
    /// not a rebuild (2026-10-16: a switch spent ~150 ms re-making the rows).
    @State var builtLists: Set<String> = []
    /// Details panel width; dragged with the divider and remembered across launches.
    @AppStorage("detailsPanelWidth") var detailsWidth: Double = 300

    /// "inbox" shows the inbox in place of a list.
    var showingInbox: Bool { currentList == ListID.inbox }
    /// "review" shows the unified Review hub (ReviewView.swift) in place of a list.
    var showingReview: Bool { currentList == ListID.review }
    /// "done" shows your finished work (PastWork.swift) in place of a list.
    var showingDone: Bool { currentList == ListID.done }
    /// The inbox, Review, or Done covers the lists.
    var listsCovered: Bool { ListID.coversLists(currentList) }

    /// The list last shown; it stays built (slid away) while the inbox is up.
    @AppStorage("lastList") var lastList = "ready"

    /// "Show Name · Artist".
    var windowSubtitle: String {
        let first: String? = store.data.flatMap { $0.user.split(separator: " ").first.map(String.init) }
        return [store.projectName, first].compactMap { $0 }.joined(separator: " · ")
    }

    var currentSection: PageSection? {
        // The list you picked straight away (lastList only catches up after the render,
        // which briefly re-activated the previous list on every switch).
        let id = listsCovered ? lastList : currentList
        return store.displaySections.first { $0.id == id } ?? store.displaySections.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if let section = currentSection {
                // The inbox and the list both stay built and the inactive one is slid
                // out of view: rebuilding either on each switch took ~200 ms.
                ZStack {
                HStack(spacing: 0) {
                    ZStack {
                        ForEach(store.displaySections.filter { builtLists.contains($0.id) || $0.id == section.id }, id: \.id) { list in
                            let current = list.id == section.id
                            SectionPane(section: list, isCurrent: current,
                                        isActive: current && !listsCovered && store.mediaTarget == nil)
                                .equatable()
                        }
                    }
                    .onChange(of: section.id, initial: true) { _, id in builtLists.insert(id) }
                    .task(id: store.dataStamp) {
                        // Pre-warm the remaining list panes while idle so first visits
                        // don't pay a 170–320 ms cold-build stall on tab switch.
                        let ids = store.displaySections.map(\.id)
                        guard !ids.isEmpty else { return }
                        try? await Task.sleep(for: .milliseconds(600))
                        for id in ids where !builtLists.contains(id) {
                            guard !Task.isCancelled else { return }
                            builtLists.insert(id)
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                    }
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    .demoTarget("area:list")
                    DetailsPaneHost(section: section, detailsWidth: $detailsWidth)
                }
                .allowsHitTesting(!listsCovered)
                PastWorkView(isActive: showingDone)
                    .equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .offset(x: showingDone ? 0 : 6000)
                    .allowsHitTesting(showingDone)
                ReviewView(isActive: showingReview)
                    .equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .offset(x: showingReview ? 0 : 6000)
                    .allowsHitTesting(showingReview)
                // Equatable: a row pick in a list redrew the hidden inbox (its filters and
                // copy folding over every note) because a Binding never compares equal.
                InboxView(selection: $inboxSelection, isActive: showingInbox)
                    .equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .offset(x: showingInbox ? 0 : 6000)
                    .allowsHitTesting(showingInbox)
                }
                .clipped()
                .overlay {
                    MainOverlaysHost(section: section, showingInbox: showingInbox, showingDone: showingDone || showingReview)
                }
                .task { await store.loadStatusChoices() }
            } else {
                Group {
                    if let error = store.error {
                        ContentUnavailableView("Couldn't load ShotGrid", systemImage: "exclamationmark.triangle",
                                               description: Text(error))
                    } else {
                        ProgressView("Loading ShotGrid…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // The mockup's status bar, the window's whole width.
            Divider()
            statusLine
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .capsuleButtons()  // every button a capsule, as in the mockup
        .navigationTitle(showingInbox ? "Inbox" : showingReview ? "Review" : showingDone ? "Done" : (currentSection?.title ?? "ShotGrid"))
        // Short ("Show Name · Artist"): the toolbar's room goes to the
        // search field; each list says what's in it in its own header line.
        .navigationSubtitle(windowSubtitle)
        // Customizable, like Apple's toolbars (right-click > Customize Toolbar).
        .toolbar(id: "main") {
            ToolbarItem(id: "categories", placement: .principal) {
                CategoryBar(currentList: $currentList, currentSectionID: currentSection?.id,
                            listsCovered: listsCovered, openInbox: openInbox)
            }
            // What's running and where (UI audit, 2026-10-16); always shown, not customizable.
            ToolbarItem(id: "activity") { ActivityPill() }
                .customizationBehavior(.disabled)
            // The same items for every list, so switching doesn't rebuild the toolbar.
            // Columns, groups, the Details panel and Full Refresh share one menu, so the
            // search field keeps its room (it folded to an icon at Daniel's window width,
            // 10-16). Not customizable: a saved toolbar still shows it.
            ToolbarItem(id: "viewOptions") {
                ViewOptionsMenu(section: currentSection, listsCovered: listsCovered)
            }
            .customizationBehavior(.disabled)
            ToolbarItem(id: "refresh") { RefreshToolbarButton() }
                .customizationBehavior(.disabled)
            // The mockup's search: "Go to shot ⌘K", which finds any shot in your lists or
            // the project (the list filter it replaces had no use in the logs).
            ToolbarItem(id: "goto") { GoToShotButton() }
                .customizationBehavior(.disabled)
        }
        .onChange(of: currentList, initial: true) { old, id in
            store.switchStarted = Date()
            Metrics.shared.screen(id)
            Metrics.shared.mark("ui:switch", reset: true)
            store.applyDeferredChanges()
            store.readThisVisit = []
            // A Done pick is a lookup: it stays with the Done tab.
            if id == ListID.done || old == ListID.done { store.closeLookup() }
            if id == ListID.done {
                Metrics.shared.event("done_open_tab", ["finished": store.pastWork.count])
            } else if id == ListID.review {
                store.quickLook = false
                store.logSwitch(to: "review")
            } else if id == ListID.inbox {
                store.quickLook = false
                if store.currentScope != .inbox { store.currentScope = .inbox }
                store.logSwitch(to: "inbox")
            } else {
                if store.currentScope != .section(id) { store.currentScope = .section(id) }
                if lastList != id { lastList = id }
            }
        }
        .sheet(isPresented: Bindable(store).patternsOpen) { RecurringNotesView().environment(store) }
        .sheet(item: Bindable(store).inventoryQuestion) { InventoryQuestionSheet(question: $0).environment(store) }
        .onChange(of: store.unreadCount, initial: true) { _, count in
            NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
        }
        .onChange(of: store.inboxRequest) { _, request in
            guard let request else { return }
            openInbox(note: request.note)
            store.inboxRequest = nil
        }
        .task { await store.checkBridge() }
        .task { await profileRun() }
        .task { await demoTour() }
        .task { await demoTrailer() }
        .task { await testStills() }
        .overlay(alignment: .bottom) {
            if let caption = store.demoCaption { DemoCaption(text: caption) }
        }
        .animation(.easeInOut(duration: 0.35), value: store.demoCaption)
    }

    // MARK: Category bar

    /// Lists you act on come first; the pending lists are awareness only
    /// (waiting on review / tech) and sit to the side, muted.
    static let actionable = ["ready", "revisions", "approvals"]
    static let awareness = [DashboardStore.pendingID]

    static func shortTitle(_ section: PageSection) -> String {
        section.id == "ready" ? "Ready" : section.title
    }

    // MARK: Floating inbox

    @State var inboxSelection: NoteItem.ID?

    func openInbox(note: NoteItem.ID?) {
        if let note { inboxSelection = note }
        currentList = ListID.inbox
    }

    // MARK: Status line

    /// Low-key debug info: who, how fresh, whether it's refreshing, and the result of the last change.
    var statusLine: some View { StatusLine() }
}

/// Isolated toolbar category bar: owns its own hover/spring highlight state so
/// hovering a pill or animating the sliding capsule never re-renders `ContentView`.
private struct CategoryBar: View {
    @Environment(DashboardStore.self) private var store
    @Binding var currentList: String
    let currentSectionID: String?
    let listsCovered: Bool
    let openInbox: (NoteItem.ID?) -> Void

    @Namespace private var pillSpace
    @Namespace private var archiveSpace
    @State private var highlighted: String?
    @State private var hoveredPill: String?
    @State private var showInboxPreview = false
    @State private var hoveringInbox = false
    @State private var hoverOpenPending = false

    private static let pillSpring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    private static let inboxHoverPreview = false

    private var showingInbox: Bool { currentList == ListID.inbox }
    private var showingReview: Bool { currentList == ListID.review }
    private var showingDone: Bool { currentList == ListID.done }

    private var orderedSections: [PageSection] {
        let all = store.displaySections
        return (ContentView.actionable + ContentView.awareness).compactMap { id in all.first { $0.id == id } }
            + all.filter { !(ContentView.actionable + ContentView.awareness).contains($0.id) }
    }

    private static func shortTitle(_ section: PageSection) -> String {
        section.id == "ready" ? "Ready" : section.title
    }

    var body: some View {
        let sections = orderedSections
        let activeSections = sections.filter { !ContentView.awareness.contains($0.id) }
        let awarenessSections = sections.filter { ContentView.awareness.contains($0.id) }
        HStack(spacing: 8) {
            inboxPill
                .padding(3)
                .glass(in: Capsule())

            HStack(spacing: 2) {
                pills(activeSections)
                if Build.hasHoudini { reviewPill }
            }
            .padding(3)
            .glass(in: Capsule())

            HStack(spacing: 2) {
                ForEach(awarenessSections) { section in
                    pendingPill(section)
                }
                donePill
            }
            .padding(3)
            .glass(in: Capsule())
        }
        .fixedSize()
        .onChange(of: currentList, initial: true) { _, id in
            if highlighted == nil { highlighted = id } else { withAnimation(Self.pillSpring) { highlighted = id } }
        }
        .onChange(of: store.inboxRequest) { _, request in
            if request != nil { showInboxPreview = false }
        }
    }

    private func pills(_ sections: [PageSection]) -> some View {
        HStack(spacing: 2) {
            ForEach(sections) { section in
                let selected = !listsCovered && section.id == currentSectionID
                Button {
                    currentList = section.id
                } label: {
                    HStack(spacing: 6) {
                        Text(ContentView.shortTitle(section))
                        Text("\(section.items.count)")
                            .font(Typo.small)
                            .foregroundStyle(selected ? Color.white.opacity(0.8) : .secondary)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .modifier(PillHighlight(selected: highlighted == section.id,
                                            hovered: hoveredPill == section.id, space: pillSpace))
                    .foregroundStyle(selected ? Color.white : .primary)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hoveredPill = $0 ? section.id : (hoveredPill == section.id ? nil : hoveredPill) }
                .demoTarget("pill:\(section.id)")
                .help(section.title)
                .contextMenu {
                    Button("Expand All Groups") { store.expandAllGroups(in: section.id) }
                    Button("Collapse All Groups") { store.collapseAllGroups(in: section.id) }
                }
            }
        }
    }

    private func pendingPill(_ section: PageSection) -> some View {
        let selected = !listsCovered && section.id == currentSectionID
        return Button {
            currentList = section.id
        } label: {
            HStack(spacing: 5) {
                Image(systemName: selected ? "clock.fill" : "clock")
                    .font(.system(size: 12.5, weight: .medium))
                if section.items.count > 0 {
                    Text("\(section.items.count)")
                        .font(Typo.small)
                        .foregroundStyle(selected ? Color.white.opacity(0.85) : .secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .modifier(PillHighlight(selected: highlighted == section.id,
                                    hovered: hoveredPill == section.id, space: archiveSpace))
            .foregroundStyle(selected ? Color.white : .primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hoveredPill = $0 ? section.id : (hoveredPill == section.id ? nil : hoveredPill) }
        .demoTarget("pill:\(section.id)")
        .opacity(selected ? 1 : 0.72)
        .help("Pending (⌘4): in review and pending tech")
        .contextMenu {
            Button("Expand All Groups") { store.expandAllGroups(in: section.id) }
            Button("Collapse All Groups") { store.collapseAllGroups(in: section.id) }
        }
    }

    private var reviewPill: some View {
        let count = store.reviewBadgeCount
        return Button {
            currentList = ListID.review
        } label: {
            HStack(spacing: 6) {
                Text("Review")
                if count > 0 {
                    Text("\(count)")
                        .font(Typo.small.weight(.semibold))
                        .foregroundStyle(showingReview ? Color.white.opacity(0.85) : Color.accentColor)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .modifier(PillHighlight(selected: highlighted == ListID.review,
                                    hovered: hoveredPill == ListID.review, space: pillSpace))
            .foregroundStyle(showingReview ? Color.white : .primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hoveredPill = $0 ? ListID.review : (hoveredPill == ListID.review ? nil : hoveredPill) }
        .help("Review Hub: unsubmitted playblasts and FX QC renders")
        .demoTarget("pill:review")
    }

    private var inboxPill: some View {
        Button {
            hoverOpenPending = false
            showInboxPreview = false
            currentList = ListID.inbox
        } label: {
            HStack(spacing: 5) {
                Image(systemName: showingInbox ? "tray.fill" : "tray")
                    .font(.system(size: 12.5, weight: .medium))
                if store.unreadCount > 0 {
                    Text("\(store.unreadCount)")
                        .font(Typo.small.weight(.semibold))
                        .foregroundStyle(showingInbox ? Color.white.opacity(0.85) : Color.accentColor)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if showingInbox {
                    Capsule().fill(Color.accentColor)
                } else if hoveredPill == "inbox" {
                    Capsule().fill(Color.primary.opacity(0.08))
                }
            }
            .foregroundStyle(showingInbox ? Color.white : .primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Inbox (⌘0)")
        .demoTarget("pill:inbox")
        .onHover { hovering in
            hoveringInbox = hovering
            hoveredPill = hovering ? "inbox" : (hoveredPill == "inbox" ? nil : hoveredPill)
            guard Self.inboxHoverPreview, hovering, !showInboxPreview, !showingInbox else { return }
            hoverOpenPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                if hoveringInbox && hoverOpenPending && !showInboxPreview { showInboxPreview = true }
                hoverOpenPending = false
            }
        }
        .popover(isPresented: $showInboxPreview, arrowEdge: .bottom) {
            InboxPreview { id in
                showInboxPreview = false
                openInbox(id)
            }
            .environment(store)
        }
    }

    private var donePill: some View {
        Button {
            currentList = ListID.done
        } label: {
            Image(systemName: showingDone ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .modifier(PillHighlight(selected: highlighted == "done",
                                        hovered: hoveredPill == "done", space: archiveSpace))
                .foregroundStyle(showingDone ? Color.white : .primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(showingDone ? 1 : 0.6)
        .help("Done: your finished shots and assets (⌘5)")
        .demoTarget("pill:done")
        .onHover { hovering in
            hoveredPill = hovering ? "done" : (hoveredPill == "done" ? nil : hoveredPill)
        }
    }
}

/// "Ready and Waiting  10 to start · 1 in review · 9 waiting on upstream": the list's
/// header line in the approved mockup (15 pt semibold, the summary in grey).
struct ListHeader: View {
    let title: String
    let summary: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(summary).font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One list pane (header + optional approvals bar + table), isolated with Equatable
/// so switching lists or selecting a row in another list never redraws hidden tables.
private struct SectionPane: View, Equatable {
    @Environment(DashboardStore.self) private var store
    let section: PageSection
    let isCurrent: Bool
    let isActive: Bool

    static func == (lhs: SectionPane, rhs: SectionPane) -> Bool {
        lhs.section == rhs.section && lhs.isCurrent == rhs.isCurrent && lhs.isActive == rhs.isActive
    }

    var body: some View {
        VStack(spacing: 0) {
            ListHeader(title: section.title, summary: store.listSummary(section))
            Divider()
            if section.id == "approvals" {
                Group {
                    QCReviewBar(section: section)
                    Divider()
                }
                .houdiniOnly()
            }
            SectionTable(section: section, isActive: isActive)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .opacity(isCurrent ? 1 : 0)
        .allowsHitTesting(isCurrent)
        .accessibilityHidden(!isCurrent)
    }
}

/// Hosts the Details panel so reading `store.selectedRows` / `store.selectedItem`
/// only invalidates the Details pane, never `ContentView` or the list ZStack.
private struct DetailsPaneHost: View {
    @Environment(DashboardStore.self) private var store
    let section: PageSection
    @Binding var detailsWidth: Double

    var body: some View {
        Group {
            if store.showDetails {
                PanelDivider(width: $detailsWidth)
                VStack(spacing: 0) {
                    Group {
                        if let pending = store.lookupPending {
                            LookupLoading(found: pending)
                        } else {
                            NotesPanel(item: store.lookup ?? store.selectedItem(in: section))
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .demoTarget("area:details")
                }
                .frame(width: detailsWidth)
                .background(PanelStyle.panel)
                .clipped()
            }
        }
        .onChange(of: store.selectedRows[section.id] ?? []) { _, rows in
            if !rows.isEmpty { store.closeLookup() }
        }
    }
}

/// Hosts Quick Look, MediaViewer, AttachmentViewer, QuickSwitcher, and Houdini alerts
/// so opening/closing any overlay never invalidates `ContentView` or the list tables.
private struct MainOverlaysHost: View {
    @Environment(DashboardStore.self) private var store
    let section: PageSection
    let showingInbox: Bool
    let showingDone: Bool

    var body: some View {
        ZStack {
            ZStack {
                if store.quickLook, store.mediaTarget == nil, !showingInbox,
                   let item = store.lookup ?? (showingDone ? nil : store.selectedItem(in: section)) {
                    QuickLookPanel(item: item)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.easeOut(duration: 0.18), value: store.quickLook)

            if let target = store.mediaTarget {
                MediaViewer(target: target) { store.mediaTarget = nil }
                    .id(target.id)
            }

            ZStack {
                if let preview = store.attachmentPreview {
                    AttachmentViewer(preview: preview)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: store.attachmentPreview?.current.id)

            ZStack(alignment: .top) {
                if store.switcherOpen {
                    ZStack(alignment: .top) {
                        // Click anywhere else to close, like Spotlight.
                        Color.black.opacity(0.001).onTapGesture { store.switcherOpen = false }
                        QuickSwitcher().padding(.top, 60)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(.easeOut(duration: 0.15), value: store.switcherOpen)
        }
        .alert("Houdini is on another shot",
               isPresented: Binding(get: { store.houdiniMismatch != nil },
                                    set: { if !$0 { store.houdiniMismatch = nil } }),
               presenting: store.houdiniMismatch) { mismatch in
            Button("Open Scene and Continue") {
                Task { await store.continueAfterSettingShot(mismatch) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { mismatch in
            Text("Houdini is on \(mismatch.houdiniShot). Open \(mismatch.item.shortTitle)'s latest scene first, then check its caches?")
        }
        .alert("Houdini has unsaved changes",
               isPresented: Binding(get: { store.unsavedPrompt != nil },
                                    set: { if !$0 { store.unsavedPrompt = nil } }),
               presenting: store.unsavedPrompt) { prompt in
            ForEach([("Save and Open", "save"), ("Back Up and Open", "backup"), ("Discard and Open", "discard")],
                    id: \.1) { title, mode in
                Button(title, role: mode == "discard" ? .destructive : nil) {
                    Task { await store.openScene(prompt.item, connection: prompt.connection, unsaved: mode, then: prompt.then) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text("\(prompt.file) has unsaved changes. Opening \(prompt.item.shortTitle)'s latest scene closes it.")
        }
    }
}

private struct ViewOptionsMenu: View {
    @Environment(DashboardStore.self) private var store
    let section: PageSection?
    let listsCovered: Bool

    var body: some View {
        GlassIconMenu(systemImage: "slider.horizontal.3", weight: .medium) {
            if let section, !listsCovered {
                Menu("Columns") { ColumnMenuItems(section: section) }
                Divider()
                Button("Expand All Groups") {
                    Metrics.shared.click("view_options", ["item": "expand_all"])
                    store.expandAllGroups(in: section.id)
                }
                Button("Collapse All Groups") {
                    Metrics.shared.click("view_options", ["item": "collapse_all"])
                    store.collapseAllGroups(in: section.id)
                }
                if store.groupRows(for: section.id).contains(where: { $0.depth > 0 }) {
                    Button("Collapse Subgroups") {
                        Metrics.shared.click("view_options", ["item": "collapse_subgroups"])
                        store.collapseSubgroups(in: section.id)
                    }
                }
                Divider()
                Button(store.showDetails ? "Hide Details" : "Show Details") {
                    Metrics.shared.click("view_options", ["item": "details", "show": !store.showDetails])
                    store.showDetails.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
            }
            Button("Full Refresh") {
                Metrics.shared.click("view_options", ["item": "full_refresh"])
                Task { await store.refresh(.full) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.isLoading)
        }
        .help("Columns, groups, the Details panel and Full Refresh")
        .demoTarget("toolbar:viewOptions")
    }
}

private struct RefreshToolbarButton: View {
    @Environment(DashboardStore.self) private var store

    var body: some View {
        // A round glass button, as the mockup's ↻.
        Button {
            Task {
                if Demo.defaults.string(forKey: ListID.key) == ListID.review {
                    await store.refreshReview()
                } else {
                    await store.refresh(store.currentScope)
                }
            }
        } label: {
            Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .medium))
                .frame(width: 30, height: 30).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glass(in: Circle(), interactive: true)
        .disabled(store.isLoading)
        .help("Refresh this view (⌘R). Full Refresh is in View Options (⇧⌘R).")
        .demoTarget("toolbar:refresh")
    }
}

private struct GoToShotButton: View {
    @Environment(DashboardStore.self) private var store

    var body: some View {
        Button { store.switcherOpen = true } label: {
            // No Spacer: SwiftUI turned a toolbar item holding one into a flexible space.
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                Text("Go to shot").frame(width: 118, alignment: .leading)
                Text("⌘K").font(.system(size: 11))
            }
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glass(in: Capsule(), interactive: true)
        .help("Go to any shot in your lists or the project (⌘K)")
    }
}

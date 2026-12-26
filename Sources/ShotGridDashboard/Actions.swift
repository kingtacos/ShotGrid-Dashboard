import AppKit
import SwiftUI

/// The only places the app changes anything outside itself: a task or version
/// status, a reply on a note, and the current shot in Houdini. Each happens
/// from an explicit click; nothing is written
/// on selection, navigation or refresh, and demo mode never writes.

struct StatusChoice: Decodable, Hashable {
    let code: String
    let name: String
}

/// "Set sq010_0140 FX to Final" before it's confirmed.
struct StatusChange: Identifiable {
    let entityType: String
    let entityId: Int
    let code: String
    let name: String
    /// What's being changed, for the confirmation: "sq010_0140 · FX".
    let label: String
    var id: String { "\(key)/\(code)" }
    var key: String { "\(entityType)/\(entityId)" }
}

struct Notice: Equatable {
    let text: String
    var isError = false
    /// Still running ("Setting Houdini…"): no tick yet.
    var isProgress = false
    let at = Date()
}

extension DashboardStore {
    /// Task statuses an artist sets day to day; the rest sit under "Other".
    static let commonStatuses = ["rdy", "ip", "prew", "ptech", "fin", "hld"]

    /// On a list switch: catch up with status changes made since the last one.
    func applyDeferredChanges() {
        guard listsNeedRefresh else { return }
        listsNeedRefresh = false
        Task {
            while isLoading { try? await Task.sleep(for: .milliseconds(100)) }
            let snapshot = statusOverrides
            await refresh(.lists)
            if error == nil {
                for (key, value) in snapshot where statusOverrides[key] == value {
                    statusOverrides.removeValue(forKey: key)
                }
            } else {
                listsNeedRefresh = true
            }
        }
    }

    /// Each list's statuses, as its ShotGrid page filter has them (sgdata.py PAGE_SECTIONS).
    static let listStatuses: [String: Set<String>] = [
        "ready": ["rdy", "wtg", "ip"],
        "revisions": ["revs", "cl-ret", "techkb", "dr-ret"],
        "pendingTech": ["ptech", "hld"],
        "pendingReview": ["prew"],
        "approvals": ["sapr", "adapr", "dpr", "epapr", "capr", "tecapr", "fin"],
    ]

    /// A row whose status was changed here to one its list doesn't take: shown
    /// faded until the next refresh drops it (lists don't reshuffle under you).
    func isLeaving(_ item: Item, from sectionID: String) -> Bool {
        guard let override = statusOverrides["\(item.entityKind)/\(item.id)"] else { return false }
        // Pending holds both Pending Review (versions) and Pending Tech (tasks).
        let list = sectionID == Self.pendingID ? (item.entityKind == "Version" ? "pendingReview" : "pendingTech") : sectionID
        guard let allowed = Self.listStatuses[list] else { return false }
        return !allowed.contains(override.code)
    }

    /// The status to show for an entity: a change made here, else what was loaded.
    func shownStatus(_ entityType: String, _ id: Int, code: String?, name: String?) -> (code: String?, name: String?) {
        if let override = statusOverrides["\(entityType)/\(id)"] { return (override.code, override.name) }
        return (code, name)
    }

    /// Fetches one note's replies (inbox detail: saved data may predate them,
    /// and a reply just sent should show at once).
    func loadThread(_ noteId: Int) async {
        guard !Demo.enabled else { return }
        do {
            threads[noteId] = try await sg.noteReplies(noteId: noteId)
        } catch {
            log("replies \(noteId): \(error.localizedDescription)")
        }
    }

    func loadStatusChoices() async {
        guard statusChoices.isEmpty, !Demo.enabled else { return }
        do {
            statusChoices = try await sg.allStatusChoices()
        } catch {
            log("statuses: \(error.localizedDescription)")
        }
    }

    /// Sets a status straight away. The pill shows the new status at once; the
    /// lists aren't refreshed (rows don't jump) until the next list switch.
    func setStatus(_ change: StatusChange) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: nothing was changed"); return }
        let key = "status:\(change.entityType)/\(change.entityId)"
        guard !sending.contains(key) else { return }
        sending.insert(key)
        defer { sending.remove(key) }
        notice = Notice(text: "Setting \(change.label) to \(change.name)…", isProgress: true)
        Metrics.shared.click("set_status", ["status": change.code, "entity": change.entityType])
        log("write: set \(change.entityType) \(change.entityId) status to \(change.code)")
        do {
            _ = try await sg.setStatus(entityType: change.entityType, entityId: change.entityId, code: change.code)
            notice = Notice(text: "\(change.label) is now \(change.name)")
            statusOverrides[change.key] = StatusChoice(code: change.code, name: change.name)
            listsNeedRefresh = true
        } catch {
            notice = Notice(text: "Status not changed: \(error.localizedDescription)", isError: true)
        }
    }

    /// Posts a reply as the logged-in user. Returns whether it was sent.
    func sendReply(to noteId: Int, text: String) async -> Bool {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: nothing was sent"); return false }
        let key = "reply:\(noteId)"
        guard !sending.contains(key) else { return false }
        sending.insert(key)
        defer { sending.remove(key) }
        log("write: reply on note \(noteId) (\(text.count) characters)")
        Metrics.shared.click("reply", ["chars": text.count])
        do {
            _ = try await sg.postReply(noteId: noteId, text: text)
            notice = Notice(text: "Reply sent")
            return true
        } catch {
            notice = Notice(text: "Reply not sent: \(error.localizedDescription)", isError: true)
            return false
        }
    }

    /// Switches the chosen Houdini to this shot through the bridge (same checks
    /// as the ShotGrid → Houdini Chrome button). True when it switched.
    @discardableResult
    func setHoudiniShot(_ item: Item, connection: String) async -> Bool {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't changed"); return false }
        guard let arguments = Self.setLevelArguments(item) else { return false }
        guard !houdiniBusy else { return false }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let name = item.shortTitle
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Setting \(place) to \(name)…", isProgress: true)
        log("houdini: set \(connection) to \(item.linkType ?? "") \(item.linkName ?? "") (\(item.linkId ?? 0))")
        do {
            _ = try await runHoudini(connection, arguments)
            notice = Notice(text: "\(place) is now on \(name)")
            return true
        } catch {
            notice = Notice(text: "\(place) not changed: \(error.localizedDescription)", isError: true)
            return false
        }
    }

    /// houdini.py's arguments to set Houdini to the row's shot or asset, by ShotGrid id
    /// (an asset's pipeline folder comes from Session Tools' shotgrid_level).
    static func setLevelArguments(_ item: Item) -> [String]? {
        switch item.linkType {
        case "Shot": return item.linkId.map { [String($0)] }
        case "Asset": return item.linkId.map { ["setasset", String($0)] }
        default: return nil
        }
    }

    static func houdiniPlace(_ connection: String) -> String {
        connection == "studio" ? "Studio Houdini" : "Houdini on this Mac"
    }

    /// Runs houdini.py with the bridge's Python; returns its "result".
    /// An unknown outcome isn't retried: check Houdini before trying again.
    func runHoudini(_ connection: String, _ arguments: [String]) async throws -> Any? {
        let started = Date()
        var ok = false
        let op = arguments.first == "call" && arguments.count > 1 ? arguments[1] : (arguments.first ?? "")
        defer { Metrics.shared.event("houdini", ["op": op, "where": connection, "ms": Metrics.ms(since: started), "ok": ok]) }
        let root = root
        let python = root.deletingLastPathComponent().appendingPathComponent("Houdini-Session-Tools/.venv/bin/python")
        let out = try await Task.detached { () throws -> Data in
            let process = Process()
            process.executableURL = python
            process.arguments = ["-I", root.appendingPathComponent("houdini.py").path, connection] + arguments
            process.currentDirectoryURL = root
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }.value
        // Every call says something about the bridge: a reply means it's up; a failure re-checks.
        let isStatus = arguments.first == "status"
        guard let object = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else {
            if !isStatus { Task { await checkBridge(connection) } }
            log("houdini: \(op) on \(connection) got no answer")
            throw HoudiniFailure(message: "no answer. Check Houdini before retrying.")
        }
        if object["ok"] as? Bool == true {
            if !isStatus {
                bridge[connection] = .connected()
                stopBridgeReconnectPoll(connection)
            }
            ok = true
            return object["result"]
        }
        if !isStatus { Task { await checkBridge(connection) } }
        // Every failure in the log, not only the status bar (asset opens failed for a
        // morning with nothing written down, 2026-10-30).
        let message = object["error"] as? String ?? "unknown error"
        log("houdini: \(op) on \(connection) failed: \(message.prefix(400))")
        throw HoudiniFailure(message: message)
    }

    /// Calls a bridge operation by name (houdini.py BRIDGE_OPS) with its parameters.
    /// New operations use this instead of a houdini.py command each.
    func callHoudini(_ connection: String, _ op: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: params), as: UTF8.self)
        return try await runHoudini(connection, ["call", op, json]) as? [String: Any] ?? [:]
    }
}

struct HoudiniFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// "Set Status" submenu for a row: common statuses first, the rest under Other.
struct StatusMenu: View {
    @Environment(DashboardStore.self) private var store
    let title: String
    let entityType: String
    let entityId: Int
    let current: String?
    let label: String

    var body: some View {
        Menu(title) {
            let choices = store.statusChoices[entityType] ?? []
            if choices.isEmpty {
                Text(Demo.enabled ? "Not available in demo mode" : "Loading statuses…")
            }
            let common = DashboardStore.commonStatuses.compactMap { code in choices.first { $0.code == code } }
            ForEach(common, id: \.code) { button($0) }
            let others = choices.filter { !DashboardStore.commonStatuses.contains($0.code) }
            if !others.isEmpty {
                Divider()
                Menu("Other") { ForEach(others, id: \.code) { button($0) } }
            }
        }
    }

    private func button(_ choice: StatusChoice) -> some View {
        Button {
            let change = StatusChange(entityType: entityType, entityId: entityId,
                                      code: choice.code, name: choice.name, label: label)
            Task { await store.setStatus(change) }
        } label: {
            if choice.code == store.shownStatus(entityType, entityId, code: current, name: nil).code {
                Label(choice.name, systemImage: "checkmark")
            } else {
                Text(choice.name)
            }
        }
        .disabled(choice.code == store.shownStatus(entityType, entityId, code: current, name: nil).code)
    }
}

/// Reply field under a note. Only the Send button posts; Return adds a line.
struct ReplyBox: View {
    @Environment(DashboardStore.self) private var store
    let noteId: Int
    var onSent: () -> Void = {}
    /// Text to start a reply with (the viewer passes the current frame, "f1027: ").
    var prefix: (() -> String)? = nil
    /// Opens the box from outside (the viewer's R key); bumped to reopen.
    var openRequest: Int = 0
    @State private var open = false
    @State private var text = ""

    var body: some View {
        let busy = store.sending.contains("reply:\(noteId)")
        if open {
            VStack(alignment: .trailing, spacing: 6) {
                TextEditor(text: $text)
                    .font(.callout)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {  // placeholder, as Apple's text views show
                            Text("Write a reply").font(.callout).foregroundStyle(.tertiary)
                                .padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
                    .frame(minHeight: 60, maxHeight: 140)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                HStack {
                    Text("Posts to ShotGrid as you").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                    if let list = store.checklists[noteId], list.done.contains(true) {
                        Button("Draft from Checklist") { text = Self.draft(from: list) }
                            .help("Fill in what's ticked and what's still open. Nothing is sent until you press Send Reply.")
                    }
                    Button("Cancel") { open = false }
                        .keyboardShortcut(.cancelAction)  // Esc, as in any Apple sheet or field
                        .disabled(busy)
                    Button {
                        Task {
                            if await store.sendReply(to: noteId, text: text) {
                                text = ""
                                open = false
                                onSent()
                            }
                        }
                    } label: {
                        if busy { ProgressView().controlSize(.small) } else { Text("Send Reply") }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } else {
            Button {
                start()
            } label: {
                Label(prefix == nil ? "Reply" : "Reply at this frame", systemImage: "arrowshape.turn.up.left")
            }
            .onChange(of: openRequest) { _, _ in start() }
            .buttonStyle(.borderless)
            .font(.caption)
        }
    }

    private func start() {
        if text.isEmpty, let prefix { text = prefix() }
        open = true
    }

    /// "Addressed:\n- tighten the flicker\n\nStill open:\n- …". No version named:
    /// a tick can come before or after the version that fixes it.
    static func draft(from list: NoteChecklist) -> String {
        let indices = list.items.indices
        let done = indices.filter { list.done[$0] }
        let open = indices.filter { !list.done[$0] }
        var text = "Addressed:\n" + done.map { "- \(list.items[$0])" }.joined(separator: "\n")
        if !open.isEmpty {
            text += "\n\nStill open:\n" + open.map { "- \(list.items[$0])" }.joined(separator: "\n")
        }
        return text
    }
}

/// A status pill (or chip) that opens the status menu when clicked: a real
/// macOS menu (keyboard, type-to-select, checkmark on the current status), like
/// a pop-up button in Apple's apps, under the pill. Picking sets it at once.
struct StatusPicker<Label: View>: View {
    @Environment(DashboardStore.self) private var store
    let entityType: String
    let entityId: Int
    let current: String?
    /// What's being changed, for the result: "sq010_0140 · FX".
    let label: String
    @ViewBuilder let content: () -> Label

    var body: some View {
        Button { popUp() } label: { content() }
            .buttonStyle(.plain)
            .help("Change status")
    }

    private func popUp() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let view = window.contentView else { return }
        let shown = store.shownStatus(entityType, entityId, code: current, name: nil).code
        let choices = store.statusChoices[entityType] ?? []
        let actions = MenuActions()
        let menu = NSMenu(title: "Status")
        if choices.isEmpty {
            let loading = NSMenuItem(title: Demo.enabled ? "Not available in demo mode" : "Loading statuses…",
                                     action: nil, keyEquivalent: "")
            loading.isEnabled = false
            menu.addItem(loading)
            Task { await store.loadStatusChoices() }
        }
        func item(_ choice: StatusChoice) -> NSMenuItem {
            let entry = NSMenuItem(title: choice.name, action: #selector(MenuActions.fire(_:)), keyEquivalent: "")
            entry.target = actions
            entry.image = Self.dot(StatusPill.color(for: choice.code))
            entry.state = choice.code == shown ? .on : .off
            entry.tag = actions.add { [store, entityType, entityId, label] in
                guard choice.code != shown else { return }
                let change = StatusChange(entityType: entityType, entityId: entityId,
                                          code: choice.code, name: choice.name, label: label)
                Task { await store.setStatus(change) }
            }
            return entry
        }
        let common = DashboardStore.commonStatuses.compactMap { code in choices.first { $0.code == code } }
        common.forEach { menu.addItem(item($0)) }
        let others = choices.filter { !DashboardStore.commonStatuses.contains($0.code) }
        if !others.isEmpty {
            menu.addItem(.separator())
            let more = NSMenuItem(title: "Other", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Other")
            others.forEach { sub.addItem(item($0)) }
            more.submenu = sub
            menu.addItem(more)
        }
        // Pop up right under the cursor inside the key window's content view
        // (avoids hosting an AppKit AnchorView per table row).
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let local = view.convert(windowPoint, from: nil)
        let offset: CGFloat = view.isFlipped ? 12 : -12
        menu.popUp(positioning: nil, at: NSPoint(x: local.x, y: local.y + offset), in: view)
        withExtendedLifetime(actions) {}
    }

    /// A small coloured circle; not a template, so menus keep its colour.
    static func dot(_ color: Color) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            NSColor(color).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// Closures behind NSMenu items (menus need a target object).
final class MenuActions: NSObject {
    private var handlers: [() -> Void] = []
    func add(_ handler: @escaping () -> Void) -> Int { handlers.append(handler); return handlers.count - 1 }
    @objc func fire(_ item: NSMenuItem) { handlers[item.tag]() }
}

/// Holds the AppKit view behind a SwiftUI view, to anchor menus to it.
final class ViewRef { weak var view: NSView? }

struct AnchorView: NSViewRepresentable {
    let ref: ViewRef
    func makeNSView(context: Context) -> NSView { let v = NSView(); ref.view = v; return v }
    func updateNSView(_ view: NSView, context: Context) { ref.view = view }
}

extension StatusPicker where Label == ShownStatusPill {
    init(entityType: String, entityId: Int, current: String?, currentName: String?, label: String) {
        self.init(entityType: entityType, entityId: entityId, current: current, label: label) {
            ShownStatusPill(entityType: entityType, entityId: entityId, code: current, name: currentName)
        }
    }
}

/// A status pill that shows a change made in this app before the lists refresh.
struct ShownStatusPill: View {
    @Environment(DashboardStore.self) private var store
    let entityType: String
    let entityId: Int
    let code: String?
    let name: String?

    var body: some View {
        let shown = store.shownStatus(entityType, entityId, code: code, name: name)
        StatusPill(code: shown.code, name: shown.name)
            .animation(.easeOut(duration: 0.2), value: shown.code)
    }
}

// MARK: - Liquid Glass

extension View {
    /// Liquid Glass on macOS 26 and later (the system's own material for
    /// controls floating over content); a material on older systems.
    @ViewBuilder
    func glass<S: Shape>(in shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            let base = tint.map { Glass.regular.tint($0) } ?? Glass.regular
            self.glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            self.background(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.regularMaterial), in: shape)
        }
    }

    /// Groups glass shapes so they blend and morph into each other (macOS 26+).
    @ViewBuilder
    func glassGroup(spacing: CGFloat = 8) -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
    }
}

/// A segmented control with a Liquid Glass thumb that slides between segments,
/// matching the category bar (the system segmented control doesn't use the
/// sliding glass thumb outside the toolbar).
struct GlassSegmented<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var expand = false
    /// Tabs and filters: the selected one is the card's white, not the accent (the mockup).
    var neutral = false
    @Namespace private var space
    @State private var shown: Value?
    @State private var hovered: Value?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let selected = (shown ?? selection) == option.value
                Button {
                    selection = option.value
                } label: {
                    // Sized by the bold label, so picking one doesn't widen it and shift what's
                    // beside it (Daniel, 2026-10-29: All/Shots/Assets shifted the Done filters).
                    Text(option.label)
                        .font((neutral ? Typo.segment : .callout).weight(.semibold))
                        .lineLimit(1)
                        .hidden()
                        .overlay {
                            Text(option.label)
                                .font((neutral ? Typo.segment : .callout).weight(selected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, neutral ? 4 : 3)
                        .frame(maxWidth: expand ? .infinity : nil)
                        .modifier(PillHighlight(selected: selected, hovered: hovered == option.value, space: space, neutral: neutral))
                        .foregroundStyle(selected && !neutral ? Color.white : .primary)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? option.value : (hovered == option.value ? nil : hovered) }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .glass(in: Capsule())
        .fixedSize(horizontal: !expand, vertical: true)
        .onChange(of: selection, initial: true) { old, new in
            if shown == nil { shown = new } else { withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { shown = new } }
        }
    }
}

extension View {
    /// The app's buttons, as the approved mockup draws them: every one a capsule; glass
    /// for the usual ones, a solid blue capsule for the step's own button.
    @ViewBuilder
    func glassButton(prominent: Bool = false) -> some View {
        if prominent {
            self.buttonStyle(AccentCapsuleButtonStyle())
        } else if #available(macOS 26.0, *) {
            self.buttonStyle(.glass).buttonBorderShape(.capsule)
        } else {
            self.buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }

    /// Every plain button in a view takes the glass capsule (the window sets it once).
    @ViewBuilder
    func capsuleButtons() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass).buttonBorderShape(.capsule)
        } else {
            self.buttonBorderShape(.capsule)
        }
    }
}

/// The mockup's blue button: a solid accent capsule that stays blue when the window is
/// behind another (AppKit's prominent buttons turn grey there), faded when it can't be pressed.
struct AccentCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { CapsuleLabel(configuration: configuration) }

    private struct CapsuleLabel: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size
        @State private var hovering = false

        var body: some View {
            let large = size == .large
            configuration.label
                .font(.system(size: large ? 13 : 12, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, large ? 14 : 11)
                .padding(.vertical, large ? 7 : 3.5)
                .background(Capsule().fill(Color.accentColor).brightness(hovering && enabled ? 0.05 : 0))
                .shadow(color: .black.opacity(enabled ? 0.18 : 0), radius: 1, y: 1)
                .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
                .contentShape(Capsule())
                .onHover { hovering = $0 }
        }
    }
}

extension NSWindow {
    /// Hands the keyboard to the window's SwiftUI content (not the search field,
    /// and not the bare window: with the window itself first responder, plain-key
    /// shortcuts like Space and the arrows never reach SwiftUI).
    func focusContent() {
        if let content = contentView, firstResponder !== content { makeFirstResponder(content) }
    }
}

// MARK: Glass menus

/// A menu drawn as a 30 pt round glass button with an icon: the card's and the inbox's
/// ⋯, the toolbar's view options. (A Menu doesn't take the glass button style.)
struct GlassIconMenu<Items: View>: View {
    let systemImage: String
    var weight: Font.Weight = .semibold
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            Image(systemName: systemImage).font(.system(size: 13, weight: weight))
                .frame(width: 30, height: 30).contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .glass(in: Circle(), interactive: true)
        .fixedSize()
    }
}

/// A menu drawn as a glass capsule: its title and a small chevron. The inbox's Unread,
/// the Done filters, a lookup's Set Shot. 28 pt by default; 30 beside a .large button.
struct GlassPillMenu<Title: View, Items: View>: View {
    var height: CGFloat = 28
    @ViewBuilder let title: () -> Title
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            HStack(spacing: 5) {
                title()
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).frame(height: height).contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .glass(in: Capsule(), interactive: true)
        .fixedSize()
    }
}

/// "Set Houdini Shot"/"Set Houdini Asset": sets the studio workstation's Houdini to this
/// shot (Daniel, 2026-11-06: the workstation is the only Houdini; no This Computer).
/// Off while Houdini is busy or offline. Houdini only: nothing in the lite build.
struct SetHoudiniButton: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    let set: () -> Void

    var body: some View {
        Button("Set Houdini \(item.linkType == "Asset" ? "Asset" : "Shot")", action: set)
            .disabled(store.houdiniBlocked(DashboardStore.houdiniConnection) != nil)
            .houdiniOnly()
    }
}

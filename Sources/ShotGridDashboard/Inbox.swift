import AppKit
import ImageIO
import SwiftUI
import UserNotifications

enum InboxFilter: String, CaseIterable, Identifiable {
    /// Addressed to you or on your task, not just the department's; first and the default
    /// (UI audit, 2026-10-16: 17 of 135 inbox notes were on your shots).
    case forYou = "For You"
    case all = "All"
    /// Notes asking you something, with no reply from you yet.
    case questions = "Questions"
    var id: String { rawValue }
}

/// The inbox's second filter, across all three tabs (Daniel, 2026-10-29: For You > All >
/// Questions, with read/unread as its own filter).
enum InboxReadFilter: String, CaseIterable, Identifiable {
    case unread = "Unread"
    case read = "Read"
    case any = "Read & Unread"
    var id: String { rawValue }
}

/// Unread, Read or Read & Unread in a glass capsule, beside the tabs.
struct InboxReadMenu: View {
    @Environment(DashboardStore.self) private var store

    var body: some View {
        GlassPillMenu {
            Text(store.inboxRead.rawValue).font(Typo.segment)
        } items: {
            ForEach(InboxReadFilter.allCases) { filter in
                Button {
                    Metrics.shared.click("inbox_read_filter", ["to": filter.rawValue])
                    store.inboxRead = filter
                } label: {
                    if store.inboxRead == filter { Label(filter.rawValue, systemImage: "checkmark") } else { Text(filter.rawValue) }
                }
            }
        }
        .help("Show unread notes, read ones, or both")
    }
}

/// Popover from the inbox button: newest notes, unread first. Picking one (or
/// "Open Inbox") opens the full inbox view.
struct InboxPreview: View {
    @Environment(DashboardStore.self) private var store
    let open: (NoteItem.ID?) -> Void

    private var notes: [NoteItem] {
        let mine = store.myShotCodes
        return (store.data?.notes ?? []).filter { store.inboxShows($0, mine: mine) }
    }

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Inbox").font(.headline)
                Spacer()
                Text(store.unreadCount > 0 ? "\(store.unreadCount) unread" : "All read")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 12)
            HStack {
                GlassSegmented(options: InboxFilter.allCases.map { ($0, store.inboxFilterLabel($0)) }, selection: $store.inboxFilter, neutral: true)
                InboxReadMenu()
                Button("Mark All as Read") {
                    store.markViewed((store.data?.notes ?? []).map(\.id))
                }
                .disabled(store.unreadCount == 0)
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if notes.isEmpty {
                        Text(store.inboxEmptyText)
                            .foregroundStyle(.secondary)
                            .padding(24)
                    }
                    ForEach(notes) { note in
                        Button { open(note.id) } label: {
                            NoteRow(note: note, unread: store.isUnread(note))
                                .padding(.horizontal, 10)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 460)
            Button("Open Inbox") { open(nil) }
                .frame(maxWidth: .infinity)
                .padding(10)
        }
        .frame(width: 380)
    }
}

struct InboxView: View, Equatable {
    nonisolated static func == (a: InboxView, b: InboxView) -> Bool {
        MainActor.assumeIsolated { a.isActive == b.isActive && a.selection == b.selection }
    }

    @Environment(DashboardStore.self) private var store
    @Environment(\.controlActiveState) private var activeState
    @Binding var selection: NoteItem.ID?
    var isActive = true
    /// Keeps a note visible in the Unread list while it is selected.
    @State private var pinned: NoteItem.ID?

    private var filtered: [NoteItem] {
        let mine = store.myShotCodes
        return (store.data?.notes ?? []).filter(store.matchesSearch).filter { store.inboxShows($0, mine: mine) || $0.id == pinned }
    }

    /// The filtered notes with copies of one note folded into one row, and the copies.
    private var collapsed: (shown: [NoteItem], folds: [Int: DashboardStore.Fold]) {
        DashboardStore.folding(filtered, mine: store.myShotCodes)
    }

    private var notes: [NoteItem] { collapsed.shown }

    /// Same right-pane width as the lists' Details panel, so the two match.
    @AppStorage("detailsPanelWidth") private var detailWidth: Double = 300

    var body: some View {
        @Bindable var store = store
        let (shown, folds) = collapsed
        // Plain SwiftUI split (not HSplitView): the AppKit split view ignored the
        // toolbar inset and slid under it, cutting off the top of the inbox.
        HStack(spacing: 0) {
            // Drawn lazily like the lists: a native List built a hosted view per row.
            VStack(spacing: 0) {
            HStack {
                GlassSegmented(options: InboxFilter.allCases.map { ($0, store.inboxFilterLabel($0)) }, selection: $store.inboxFilter, neutral: true)
                .fixedSize()
                InboxReadMenu()
                Spacer()
                Button("Mark All as Read") {
                    store.markViewed((store.data?.notes ?? []).map(\.id))
                }
                .disabled(store.unreadCount == 0)
            }
            .padding(8)
            .background(.bar)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { note in
                        NoteRow(note: note, unread: store.isUnread(note), fold: folds[note.id])
                            .padding(.horizontal, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .modifier(InboxRowTint(selected: selection == note.id))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                NSApp.keyWindow?.focusContent()  // list has the keyboard, not search
                                selection = note.id
                            }
                            .demoTarget("inbox:\(note.id)")
                            .contextMenu {
                                if store.isUnread(note) {
                                    Button("Mark as Read") { store.markViewed([note.id]) }
                                } else {
                                    Button("Mark as Unread") { store.markUnread(note.id) }
                                }
                            }
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                if shown.isEmpty && store.data != nil {
                    ContentUnavailableView(store.inboxEmptyText,
                                           systemImage: "tray")
                }
            }
            .frame(minWidth: 300, maxWidth: .infinity)
            PanelDivider(width: $detailWidth)
            // Same as the lists' Details panel: background, clipping, status line at the bottom.
            VStack(spacing: 0) {
                Group {
                    if let note = store.data?.notes.first(where: { $0.id == selection }) {
                        NoteDetail(note: note)
                    } else {
                        ContentUnavailableView("Select a note", systemImage: "text.bubble")
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(width: detailWidth)
            .frame(maxHeight: .infinity)
            .background(PanelStyle.panel)
            .clipped()
        }
        .background { if isActive { inboxKeys.id("\(shown.map(\.id).hashValue)|\(selection ?? 0)") } }
        .onChange(of: isActive) { _, active in if active { select(selection) } }
        .onAppear { select(selection) }
        .onChange(of: selection) { _, id in select(id) }
    }

    /// ↑/↓ move through the inbox; ⇧⌘U toggles read, as in Mail.
    private var inboxKeys: some View {
        Group {
            Button("") { step(-1) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { step(1) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") {
                guard let id = selection, let note = notes.first(where: { $0.id == id }) else { return }
                if store.isUnread(note) { store.markViewed([id]) } else { store.markUnread(id) }
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
        }
        .disabled(store.isTyping)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func step(_ delta: Int) {
        let list = notes
        guard !list.isEmpty else { return }
        let index = list.firstIndex { $0.id == selection }
        let next = index.map { min(max($0 + delta, 0), list.count - 1) } ?? 0
        selection = list[next].id
    }

    private func select(_ id: NoteItem.ID?) {
        pinned = id
        guard let id else { return }
        // Reading a folded row (a note sent to many shots, Automation's updates) reads them all.
        store.markViewed((collapsed.folds[id]?.items ?? []).map(\.id) + [id])
        Metrics.shared.event("inbox_open", ["filter": store.inboxFilter.rawValue, "copies": collapsed.folds[id]?.items.count ?? 1])
    }
}

/// "Pending Review → Director Approved" as two status pills.
struct StatusChangeView: View {
    let from: String?
    let to: String?
    /// "Old Name → New Name", as sent with the item.
    let names: String

    var body: some View {
        let parts = names.components(separatedBy: " → ")
        HStack(spacing: 6) {
            StatusPill(code: from, name: parts.first)
            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
            StatusPill(code: to, name: parts.count > 1 ? parts[1] : nil)
        }
    }
}

struct NoteRow: View {
    @Environment(DashboardStore.self) private var store
    let note: NoteItem
    let unread: Bool
    /// Every copy when this one note was sent to many shots (this row stands for them all).
    var fold: DashboardStore.Fold? = nil
    private var copies: [NoteItem]? { fold?.kind == .sameNote ? fold?.items : nil }
    private var updates: DashboardStore.Fold? { fold?.kind == .updates ? fold : nil }
    @AppStorage("dimQuietNotes") private var dimQuiet = true

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(unread ? Color.accentColor : .clear)
                .frame(width: 7, height: 7)
                .padding(.top, 6)
            Thumbnail(url: note.thumb.map { store.root.appendingPathComponent($0) }, width: 88, radius: 6,
                      filmstrip: note.filmstrip.map { store.root.appendingPathComponent($0) })
                .grayscale(readLooksRead ? 1 : 0)
            VStack(alignment: .leading, spacing: 3) {
                NoteRowHeader(note: note, copies: copies)
                if !note.isNote {
                    NoteRowActivityBody(note: note, updates: updates)
                } else {
                    NoteRowMessageBody(note: note, unread: unread, copies: copies, dimQuiet: dimQuiet)
                }
            }
        }
        .padding(.vertical, 5)
        // Read notes fade, thumbnail grey, wherever they sit among unread ones (Read &
        // Unread, or just read in Unread until the next refresh). The Read view is all read.
        .opacity(readLooksRead ? 0.45 : 1)
    }

    private var readLooksRead: Bool { !unread && store.inboxRead != .read }
}

private struct NoteRowHeader: View {
    let note: NoteItem
    let copies: [NoteItem]?

    var body: some View {
        HStack {
            if let copies {
                Text("Same note on \(copies.count) shots").font(.system(size: 13, weight: .semibold)).lineLimit(1)
            } else {
                ShotName.full(note.entity?.name ?? note.links.first ?? "No link", prefix: Typo.namePrefix)
                    .font(.system(size: 13))
                    .lineLimit(1)
            }
            ForYouBadge(audience: note.audience)
            Spacer()
            if let date = note.activityDate {
                Text(SectionTable.relativeText(date))
                    .font(Typo.small).foregroundStyle(.tertiary)
            }
        }
    }
}

private struct NoteRowActivityBody: View {
    let note: NoteItem
    let updates: DashboardStore.Fold?

    var body: some View {
        HStack(spacing: 6) {
            Avatar(name: note.author, size: 18)
            Group {
                // "Alex R. changed the status", as the mockup's line.
                if let author = note.author, note.subject.hasPrefix(author) {
                    if let updates {
                        Text(SectionTable.shortName(author)) + Text(" · \(updates.items.count) updates")
                    } else {
                        Text(SectionTable.shortName(author))
                            + Text(note.subject.dropFirst(author.count).replacingOccurrences(of: " of this Version", with: ""))
                    }
                } else {
                    Text(note.subject)
                }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
        }
        if let updates {
            Text(updates.summary).font(Typo.note).foregroundStyle(.secondary).lineLimit(1)
        } else if note.kind == "status" {
            // "Pending Review → Director Approved", the new status in semibold.
            let parts = note.content.components(separatedBy: " → ")
            (Text(parts.first ?? "") + Text(" → ") + Text(parts.count > 1 ? parts[1] : "").fontWeight(.semibold))
                .font(Typo.note).foregroundStyle(.secondary).lineLimit(1)
        } else {
            Text(note.content).font(Typo.note).lineLimit(1)
        }
    }
}

private struct NoteRowMessageBody: View {
    @Environment(DashboardStore.self) private var store
    let note: NoteItem
    let unread: Bool
    let copies: [NoteItem]?
    let dimQuiet: Bool

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: -5) {
                ForEach(Array(note.participantNames.prefix(3).enumerated()), id: \.offset) { _, person in
                    Avatar(name: person.full, size: 18)
                        .padding(1.5)
                        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                }
            }
            .padding(.leading, -1.5)
            note.participantNames.enumerated().reduce(Text("")) { line, entry in
                line + (entry.offset > 0 ? Text(", ").foregroundStyle(.secondary) : Text(""))
                    + Text(entry.element.first).foregroundStyle(Person.color(entry.element.full))
            }
            .font(.system(size: 12)).lineLimit(1)
            Spacer()
            if note.messageCount > 1 {
                Text("\(note.messageCount)").font(.caption.weight(.semibold)).monospacedDigit()
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .help("\(note.messageCount) messages in this thread")
            }
        }
        let reading = store.reading(note.id, note.content)
        Text(note.content).font(Typo.note).lineLimit(2)
            .fontWeight(unread && note.lastReply == nil ? .medium : .regular)
            .foregroundStyle(dimQuiet && !reading.needsAction ? .secondary : .primary)
        if let copies {
            let mine = store.myShotCodes
            let yours = copies.compactMap(\.entity?.name).filter(mine.contains).map(DashboardStore.shortCode)
            Text(yours.isEmpty ? "None of them yours" : "Yours: " + yours.joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        if reading.questionCount > 0 || !reading.needsAction || store.starredPeople.contains(note.author ?? "") {
            HStack(spacing: 4) {
                if store.starredPeople.contains(note.author ?? "") {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                }
                NoteBadges(reading: reading, content: note.content)
            }
        }
        if let reply = note.lastReply {
            // Newest reply by someone else: what brought this note back up.
            Label {
                Text("\(reply.author ?? "Someone"): ").fontWeight(.semibold).foregroundStyle(Person.color(reply.author))
                    + Text(reply.content)
            } icon: {
                Image(systemName: "arrowshape.turn.up.left.fill")
            }
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(unread ? .primary : .secondary)
        }
    }
}

struct NoteDetail: View {
    @Environment(DashboardStore.self) private var store
    let note: NoteItem
    @AppStorage("dimQuietNotes") private var dimQuiet = true
    @AppStorage("detailsPanelWidth") private var detailWidth: Double = 300

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // The shot and the version, as the mockup's header (no big thumbnail:
                    // Play opens the version).
                    VStack(alignment: .leading, spacing: 4) {
                        if let entity = note.entity {
                            ShotName.full(entity.name ?? "\(entity.type) \(entity.id)", prefix: .system(size: 14))
                                .font(.system(size: 16)).textSelection(.enabled)
                                .lineLimit(2)
                        }
                        if let version = note.version?.name {
                            Text(version).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                                .lineLimit(2).textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 4)
                    // The note itself, in a card (the approved mockup); the reply box under it.
                    VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        Avatar(name: note.author, size: 18)
                        Text(note.author.map(SectionTable.shortName) ?? "Unknown").font(.system(size: 12, weight: .semibold))
                        ForYouBadge(audience: note.audience)
                        Spacer()
                        if let date = note.createdDate {
                            Text(SectionTable.relativeText(date)).font(Typo.small).foregroundStyle(.tertiary)
                                .help(date.formatted(date: .complete, time: .shortened))
                        }
                    }
                    if note.kind == "status" {
                        let parts = note.content.components(separatedBy: " → ")
                        (Text(parts.first ?? "") + Text(" → ") + Text(parts.count > 1 ? parts[1] : "").fontWeight(.semibold))
                            .font(.system(size: 13))
                        if let target = note.target?.name {
                            Text("on \(target)").font(.caption).foregroundStyle(.secondary)
                        }
                    } else if note.isNote {
                        let reading = store.reading(note.id, note.content)
                        NoteBadges(reading: reading, content: note.content)
                        NoteText(content: note.content, reading: reading, dim: dimQuiet,
                                 openFrame: note.entity == nil ? nil : { store.openFrame($0, in: note) },
                                 fontSize: NSFont.systemFontSize, lineSpacing: 0)
                        NoteAttachments(refs: note.attachments ?? [], height: 90, asks: reading.asks,
                                        openFrame: note.entity == nil ? nil : { store.openFrame($0, in: note) })
                    } else {
                        Text(note.content).textSelection(.enabled)
                    }
                    if !note.isNote {
                        EmptyView()
                    } else if let thread = store.threads[note.id] ?? note.thread, !thread.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(thread.enumerated()), id: \.offset) { _, reply in
                                HStack(alignment: .top, spacing: 8) {
                                    Rectangle().fill(.quaternary).frame(width: 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Avatar(name: reply.author, size: 14)
                                            Text(reply.author ?? "Unknown").font(.caption.weight(.semibold))
                                                .foregroundStyle(Person.color(reply.author))
                                            if let date = reply.createdDate {
                                                Text(SectionTable.relativeText(date))
                                                    .font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }
                                        SelectableText(text: .plain(reply.content, size: 12))  // selectable in part (AppKit)
                                    }
                                }
                            }
                        }
                    } else if note.replies > 0 {
                        Text("\(note.replies) repl\(note.replies == 1 ? "y" : "ies") in ShotGrid")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    actions
                    }
                    .panelCard()
                    if note.isNote {
                        ReplyBox(noteId: note.id) { Task { await store.loadThread(note.id) } }
                            .id(note.id)  // a half-written reply doesn't carry over to another note
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 14)
                .padding(.bottom, 16)
            }
            .task(id: note.id) {
                // Saved data can be older than the thread; fetch it when it's missing.
                if note.isNote, note.replies > 0, note.thread == nil, store.threads[note.id] == nil {
                    await store.loadThread(note.id)
                }
            }
        }
    }
}

extension NoteDetail {
    /// The note's actions at the end of its card (the mockup): Go to … in …, Play, ⋯.
    @ViewBuilder var actions: some View {
        HStack(spacing: 8) {
            if let entity = note.entity {
                let list = store.listHolding(entity)
                // ⌘K's way to a shot (openFound): its row when it's in your lists, else a
                // lookup with its notes, history and playblasts (Daniel: go to the shot).
                let found = FoundEntity(entity)
                Button {
                    Metrics.shared.click("inbox_go", ["in_lists": list != nil])
                    if let found { store.openFound(found) } else { store.openMedia(entity, focus: note.version?.id) }
                } label: {
                    Text("Go to \(DashboardStore.shotNumber(entity.name))" + (list.map { " in \($0)" } ?? ""))
                }
                .glassButton(prominent: true)
                .help(list != nil ? "Shows the shot in its list, with its notes in the Details panel"
                      : found != nil ? "Not in your lists: opens it in the Details panel, with its notes, history and playblasts"
                      : "Plays it in the viewer")
            }
            if let version = note.version, let entity = note.entity {
                Button {
                    store.openMedia(entity, focus: version.id)
                } label: {
                    Label("Play", systemImage: "play.fill").font(.system(size: 12.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .help("Play \(version.name ?? "the version") in the viewer")
            }
            Spacer(minLength: 0)
            GlassIconMenu(systemImage: "ellipsis") {
                if note.isNote { Button("Note") { store.openInShotGrid("Note", note.id) } }
                if let version = note.version { Button("Version") { store.openInShotGrid("Version", version.id) } }
                if let target = note.target, target.type == "Task" {
                    Button("Task") { store.openInShotGrid("Task", target.id) }
                }
                if let entity = note.entity { Button(entity.type) { store.openInShotGrid(entity.type, entity.id) } }
            }
            .help("Open in ShotGrid (Chrome): the note, version, task or shot")
        }
        .padding(.top, 2)
    }
}

/// "For you" on a note addressed to you or on your task; "cc" when you're copied.
/// Department notes (on the shot) carry nothing.
extension DashboardStore {
    /// "For You 4", "All 29": the unread count, as the mockup's filter.
    func inboxFilterLabel(_ filter: InboxFilter) -> String {
        let all = data?.notes ?? []
        switch filter {
        case .forYou: let mine = myShotCodes; return "For You \(all.filter { isForYouItem($0, mine: mine) && isUnread($0) }.count)"
        case .all: return "All \(all.filter(isUnread).count)"
        case .questions: return filter.rawValue
        }
    }

    /// The tab, then read/unread. Unread keeps notes read since the last refresh.
    func inboxShows(_ note: NoteItem, mine: Set<String>) -> Bool {
        let inTab = switch inboxFilter {
        case .forYou: isForYouItem(note, mine: mine)
        case .all: true
        case .questions: isUnansweredQuestion(note)
        }
        guard inTab else { return false }
        return switch inboxRead {
        case .unread: isUnreadOrJustRead(note)
        case .read: !isUnread(note)
        case .any: true
        }
    }

    var inboxEmptyText: String {
        let what = switch inboxFilter {
        case .forYou: "for you"
        case .all: "notes"
        case .questions: "questions waiting on you"
        }
        return switch inboxRead {
        case .unread: inboxFilter == .forYou ? "Nothing unread for you" : "No unread \(what)"
        case .read: inboxFilter == .forYou ? "Nothing read for you" : "No read \(what)"
        case .any: inboxFilter == .forYou ? "Nothing for you" : "No \(what)"
        }
    }

    /// Unread, or read since the last refresh (kept in the list, greyed, so it doesn't jump away).
    func isUnreadOrJustRead(_ note: NoteItem) -> Bool { isUnread(note) || readThisVisit.contains(note.id) }

    /// Shot and asset codes in your lists.
    var myShotCodes: Set<String> { cachedShotCodes }

    /// For You: addressed to you or on your task, and people's status changes on your
    /// shots. Automation's echoes of your own submits stay in Unread and All.
    func isForYouItem(_ note: NoteItem, mine: Set<String>) -> Bool {
        if note.isForYou { return true }
        return note.kind == "status" && note.author != "Automation" && mine.contains(note.entity?.name ?? "")
    }

    /// Rows that stand for several inbox items; reading the row reads them all.
    struct Fold {
        enum Kind { case sameNote, updates }
        let kind: Kind
        let items: [NoteItem]

        /// "Pending Review ×2 · Waiting to Start → In Progress": an updates fold's changes.
        var summary: String {
            var order: [String] = []
            var counts: [String: Int] = [:]
            for item in items.reversed() {  // oldest first
                let parts = item.content.components(separatedBy: " → ")
                let change = parts.first == "None" && parts.count > 1 ? parts[1] : item.content
                if counts[change] == nil { order.append(change) }
                counts[change, default: 0] += 1
            }
            return order.map { counts[$0]! > 1 ? "\($0) ×\(counts[$0]!)" : $0 }.joined(separator: " · ")
        }
    }

    /// Folds the inbox's repeats into one row each:
    /// - one note sent to many shots (Ruby's "Director approved, please publish and qc the
    ///   shot" was 92 of the inbox's 135 notes on 10-16): the copy on one of your shots
    ///   leads, else the newest. Three copies or more.
    /// - Automation's status changes on one shot (Daniel, 2026-10-30: it spams the inbox,
    ///   a version to Pending Review twice and the task to In Progress per submit): the
    ///   newest leads. Two or more.
    static func folding(_ notes: [NoteItem], mine: Set<String>) -> (shown: [NoteItem], folds: [Int: Fold]) {
        var copies: [String: [NoteItem]] = [:]
        var updates: [String: [NoteItem]] = [:]
        for note in notes {
            if note.isNote {
                copies[copyKey(note), default: []].append(note)
            } else if note.kind == "status", note.author == "Automation", let entity = note.entity {
                updates["\(entity.type)/\(entity.id)", default: []].append(note)
            }
        }
        var folds: [Int: Fold] = [:]
        var hidden = Set<Int>()
        func fold(_ group: [NoteItem], _ kind: Fold.Kind, lead: NoteItem) {
            folds[lead.id] = Fold(kind: kind, items: group)
            hidden.formUnion(group.map(\.id).filter { $0 != lead.id })
        }
        for group in copies.values where group.count >= 3 {
            fold(group, .sameNote, lead: group.first { mine.contains($0.entity?.name ?? "") } ?? group[0])
        }
        for group in updates.values where group.count >= 2 {
            fold(group, .updates, lead: group.max { ($0.activityDate ?? .distantPast) < ($1.activityDate ?? .distantPast) } ?? group[0])
        }
        return (notes.filter { !hidden.contains($0.id) }, folds)
    }

    private static func copyKey(_ note: NoteItem) -> String {
        (note.author ?? "") + "|" + note.content.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .-\n"))
    }

    /// The list a shot is in, by its short name ("Approvals"), or nil.
    func listHolding(_ ref: LinkRef) -> String? {
        guard let section = displaySections.first(where: { $0.items.contains { $0.linkType == ref.type && $0.linkId == ref.id } })
        else { return nil }
        return ["ready": "Ready", "revisions": "Revisions", "approvals": "Approvals"][section.id] ?? "Pending"
    }

    /// "s01_sq010_sh0120" → "0540"; an asset keeps its name.
    static func shotNumber(_ code: String?) -> String {
        guard let code else { return "the shot" }
        let parts = code.split(separator: "_")
        return parts.count >= 4 && parts.last?.first?.isNumber == true ? String(parts.last!) : code
    }

    /// "s01_sq010_sh0120" → "sq010_0120", as the rows show it.
    static func shortCode(_ code: String) -> String {
        let parts = code.split(separator: "_", omittingEmptySubsequences: false)
        return parts.count > 2 ? parts.dropFirst(2).joined(separator: "_") : code
    }
}

struct ForYouBadge: View {
    let audience: String?

    var body: some View {
        switch audience {
        case "you", "task":
            Text("For you").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Color.accentColor, in: Capsule())
                .fixedSize()
                .help(audience == "you" ? "Addressed to you" : "On your task")
        case "cc":
            Text("cc").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(.quaternary, in: Capsule())
                .fixedSize()
                .help("You're copied on it")
        default:
            EmptyView()
        }
    }
}

/// An inbox row's blue selection and grey hover, inset with round corners (the mockup).
struct InboxRowTint: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                if selected || hovering {
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? RowTint.selected : RowTint.hover)
                        .padding(.horizontal, 6)
                }
            }
            .onHover { hovering = $0 }
    }
}

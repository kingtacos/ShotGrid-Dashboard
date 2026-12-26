import AppKit
import ImageIO
import SwiftUI
import UserNotifications

/// Side panel listing a task's notes, newest first, with replies.
struct NotesPanel: View {
    @Environment(DashboardStore.self) private var store
    let item: Item?
    /// "mine" (FX / for me), "other" (other departments) or "all".
    @AppStorage("notesFilter") private var filter = "mine"
    /// What's under the next step, kept between launches.
    @AppStorage(DetailsTab.key) private var tab = DetailsTab.notes
    @AppStorage("houdiniConnection") private var houdiniConnection = "studio"
    @AppStorage(ListID.key) private var currentList = "ready"

    private func loadSavedTabs() -> [String: String] {
        guard let raw = Demo.defaults.string(forKey: "detailsTabs"),
              let decoded = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)) else { return [:] }
        return decoded
    }

    private func saveTab(_ to: DetailsTab, for list: String) {
        var saved = loadSavedTabs()
        guard saved[list] != to.rawValue else { return }
        saved[list] = to.rawValue
        if let data = try? JSONEncoder().encode(saved) {
            Demo.defaults.set(String(decoding: data, as: UTF8.self), forKey: "detailsTabs")
        }
    }

    var body: some View {
        if let item {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        // Overlay scroller: a legacy one (mouse attached) took ~15 pt only when
                        // the tab overflowed, so Notes → History shifted the panel (Daniel).
                        Color.clear.frame(height: 0).id("detailsTop").background(OverlayScroller())
                        if let lookup = item.lookup { LookupBanner(lookup: lookup) }
                        ItemDetailsHeader(item: item)
                        NextStepCard(item: item, tab: $tab, houdiniConnection: houdiniConnection)
                        DetailsTabSection(item: item, tab: $tab, filter: $filter)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 14)
                    .padding(.bottom, 16)
                }
                // A new shot starts at its name: the panel kept the last shot's scroll, so
                // you landed under the toolbar with no name or status (seen live, 10-16).
                .onChange(of: item.id) { _, _ in proxy.scrollTo("detailsTop", anchor: .top) }
            }
            .onChange(of: tab) { _, to in
                Metrics.shared.event("details_tab", ["to": to.rawValue])
                saveTab(to, for: currentList)
            }
            .onChange(of: currentList, initial: true) { _, list in
                // A Revisions shot opens on Run (its round) until you pick another tab there.
                if let saved = (loadSavedTabs()[list]).flatMap(DetailsTab.init) ?? (list == "revisions" ? .run : nil), saved != tab { tab = saved }
            }
            .onChange(of: filter) { _, to in Metrics.shared.event("notes_filter", ["to": to]) }
        } else {
            ContentUnavailableView("Select a row", systemImage: "sidebar.right",
                                   description: Text("Its details show here."))
        }
    }
}

private struct ItemDetailsHeader: View {
    @Environment(DashboardStore.self) private var store
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The shot's code with its number in semibold; a version shows what it is under it.
            ShotName.full(item.entityKind == "Version" ? (item.linkName ?? item.title ?? "") : (item.title ?? ""),
                          prefix: .system(size: 14))
                .font(.system(size: 16)).textSelection(.enabled)
            if item.entityKind == "Version", let title = item.title, let link = item.linkName, title.hasPrefix(link) {
                Text(SectionTable.versionKind(title.dropFirst(link.count).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
                    .replacingOccurrences(of: "_", with: " "), task: item.taskName))
                    .font(Typo.small).foregroundStyle(.tertiary)
            }
            HStack(spacing: 6) {
                if item.lookup != nil {
                    // Read-only: another artist's task isn't yours to flip.
                    StatusPill(code: item.status, name: item.statusName)
                } else {
                    StatusPicker(entityType: item.entityKind, entityId: item.id, current: item.status,
                                 currentName: item.statusName,
                                 label: "\(item.shortTitle) · \(item.taskName ?? item.entityKind)")
                }
                if let subtitle = item.subtitle, item.entityKind == "Task" {
                    Text(([subtitle] + (item.fxTags ?? [])).joined(separator: " · "))
                        .font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 4)
                // Hidden when the next step's own button opens the viewer (on the noted version).
                if item.linkId != nil, NextAction.for(item, step: store.shownStep(for: item)) != .notesAndVersion {
                    Button {
                        store.openMedia(for: item)
                    } label: {
                        Label(item.linkType == "Asset" ? "Designs" : "Playblasts & QC", systemImage: "play.rectangle")
                    }
                    .controlSize(.small)
                    .glassButton()
                    .help("Flip through versions, read their notes, compare side by side (Space)")
                    .demoTarget("viewMedia")
                }
            }
            if let shading = item.shading {
                Label("FXShading: \(shading.statusName ?? shading.status ?? "") · tracking only, flip by hand",
                      systemImage: shading.isDone ? "checkmark.circle" : "hand.tap")
                    .font(Typo.small).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 4)  // the name sits 16 in, the cards 12
    }
}

private struct NextStepCard: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    @Binding var tab: DetailsTab
    let houdiniConnection: String

    var body: some View {
        // What to do next, then the notes that say what: the work first.
        // Same rows in the same places on every shot, each one line, so the
        // card is one height and the tabs below never jump (Daniel, 2026-10-14).
        // Shots always get the card: Set Shot lives here, beside the step's button.
        let step = store.shownStep(for: item)
        if step != nil || item.linkType == "Shot" {
            VStack(alignment: .leading, spacing: 9) {
                NextStepCell(step: step, reserveDetail: true, detailOverride: store.roundLine(item)).font(Typo.cardStep)
                HStack(spacing: 8) {
                    // Open asks are your checklist; not on a shot you looked up.
                    if item.lookup == nil { OpenAsksBanner(item: item, placeholder: true) }
                    Spacer(minLength: 0)
                    if let department = store.blockedOn(item) { BlockedChip(department: department) }
                }
                .frame(height: 18)
                // A lookup has no step buttons and no Houdini: setting a shot, opening
                // a scene, caching or publishing would work in someone else's shot.
                ProgressLine(lines: step?.checklist ?? [], isShot: item.linkType == "Shot",
                             item: item.linkId == nil || store.lookup?.id == item.id ? nil : item,
                             afterApproval: store.revisionWork(item, step))
                if item.lookup == nil {
                    // One button named for the step, and ⋯ (Set Shot, Open Latest Scene,
                    // Run Shot, QC) for the rest (UI audit, 2026-10-16).
                    NextStepActions(item: item, step: step, tab: $tab)
                    // A run waiting on you asks here, on the card, whatever tab is open,
                    // in place of the live line (Run tab redesign, 2026-10-27).
                    if let question = store.questionForYou(item) {
                        RunQuestionView(item: item, question: question, connection: houdiniConnection)
                            .id(question.id)
                    }
                } else if ["Shot", "Asset"].contains(item.linkType ?? "") {
                    // A lookup: Houdini only, set and open (Daniel, 2026-10-21).
                    LookupHoudiniActions(item: item)
                }
            }
            .panelCard()
            // Asked for from the card's button, so it's fine for this one to add height.
            if NextAction.for(item, step: step) == .checkCaches, let check = store.cacheChecks[item.id] {
                CacheCheckView(check: check)
            }
        }
    }
}

private struct DetailsTabSection: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    @Binding var tab: DetailsTab
    @Binding var filter: String

    var body: some View {
        // Under the next step: one area at a time, so the panel stays short.
        // Run: a shot's steps, or an asset's Claude rounds.
        let runTab = Build.hasHoudini && item.lookup == nil
            && (item.linkType == "Shot" || store.revisionWork(item, store.shownStep(for: item)))
        let shown: DetailsTab = (tab == .run && !runTab) || (tab == .history && item.linkId == nil) ? .notes : tab
        let noteCount = (item.notes ?? []).filter { filter == "all" || $0.isForMe == (filter == "mine") }.count
        GlassSegmented(options: [(DetailsTab.notes, "Notes \(noteCount)")]
                       + (item.linkId != nil ? [(DetailsTab.history, "History")] : [])
                       + (runTab ? [(DetailsTab.run, "Run")] : []),
                       selection: Binding(get: { shown }, set: { tab = $0 }), expand: true, neutral: true)
            .frame(maxWidth: .infinity)
            .demoTarget("history")
        switch shown {
        case .run where item.linkType == "Asset":
            RevisionPanel(item: item)  // assets have no Run Shot or scene caches
        case .run:
            // A Revisions shot: the round leads, Run Shot's steps fold under it
            // naming where they are. Otherwise Run Shot as before.
            if store.displaySections.first(where: { $0.id == "revisions" })?.items.contains(where: { $0.id == item.id }) == true
                || store.revisionRounds[item.id] != nil {
                RevisionPanel(item: item)
                Divider()
                ShotStepsFold(item: item)
            } else {
                ReadyRunSection(item: item)
            }
            ManualCachingFold(item: item)
        case .history: TimelineSection(item: item)
        case .notes:
            if let notes = item.notes { NotesListSection(notes: notes, item: item, filter: $filter) }
        }
    }
}

/// Clean 2-mode switch on Ready shots: Auto (deterministic RunShot steps) vs Claude (directed from scratch).
private struct ReadyRunSection: View {
    let item: Item
    @State private var mode = "auto"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GlassSegmented(options: [("auto", "Auto"), ("claude", "Claude")],
                           selection: $mode, expand: true, neutral: true)
                .controlSize(.small)
            if mode == "claude" {
                RevisionPanel(item: item)
            } else {
                RunShotPanel(item: item)
            }
        }
    }
}

private struct NotesListSection: View {
    @Environment(DashboardStore.self) private var store
    let notes: [TaskNote]
    let item: Item
    @Binding var filter: String

    var body: some View {
        let pinned = store.pinnedNote(for: item)
        let mine = notes.filter(\.isForMe)
        let other = notes.filter { !$0.isForMe }
        // FX/Me stays strictly newest-first (chronological); Other and All hoist starred reviewers first.
        let filtered = (filter == "mine" ? mine : filter == "other" ? other : notes)
            .filter { $0.id != pinned?.id }
        let shown: [TaskNote] = filter == "mine" ? filtered : filtered
            .enumerated().sorted { a, b in
                let (sa, sb) = (store.starredPeople.contains(a.element.author ?? ""), store.starredPeople.contains(b.element.author ?? ""))
                return sa != sb ? sa : a.offset < b.offset
            }
            .map(\.element)
        // Short labels so the control fits a narrow panel instead of forcing it wider.
        // Compact and centred under the full-width tabs: it filters inside the Notes tab.
        GlassSegmented(options: [("mine", "FX/Me \(mine.count)"), ("other", "Other \(other.count)"), ("all", "All")],
                       selection: $filter, neutral: true)
            .controlSize(.small)
            .demoTarget("notesFilter")
            .frame(maxWidth: .infinity)
            .help("FX/Me: on your task, addressed to you, or on an FX task. Other: other departments' notes on the shot.")
        AsksPerVersionLine(counts: store.asksPerVersion(mine))
        if let pinned {
            Label("Pinned", systemImage: "pin.fill").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            NoteCard(note: pinned, pinned: true, togglePin: { store.togglePin(pinned, on: item) },
                     onReplySent: { Task { await store.refresh(store.currentScope) } }, item: item, siblings: notes)
        }
        if shown.isEmpty && pinned == nil {
            if filter == "mine" && !other.isEmpty {
                // Nothing for you, but other departments said something: one click away.
                HStack(spacing: 6) {
                    Text("No FX notes.").foregroundStyle(.secondary)
                    Button("Show \(other.count) from other departments") { filter = "other" }.buttonStyle(.link)
                }
                .font(.callout)
            } else {
                Text(filter == "other" ? "No notes from other departments." : "No notes yet.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        ForEach(shown) { note in
            NoteCard(note: note, pinned: false, togglePin: { store.togglePin(note, on: item) },
                     onReplySent: { Task { await store.refresh(store.currentScope) } }, item: item, siblings: notes)
        }
    }
}

/// The card's last row: Playblast · Caches n/m · QC, each with its worst state.
/// Clicking a part opens just that part's checks; the chevron unfolds the full
/// checklist in the card, as before, and stays open or shut across shots.
struct ProgressLine: View {
    let lines: [CheckLine]
    let isShot: Bool
    /// The row's item, so its checks can be marked done (right-click).
    var item: Item? = nil
    /// A Revisions shot: caches and QC come after the director approves (the mockup's pills).
    var afterApproval = false
    @AppStorage("progressExpanded") private var showAll = false
    @Environment(DashboardStore.self) private var store

    var body: some View {
        if !isShot {
            Label("Assets have no caches or QC", systemImage: "minus.circle")
                .font(.callout).foregroundStyle(.tertiary).frame(height: 18)
        } else {
            VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                // The worded pills when they fit the panel, else the parts' names
                // ("Playblast", "Caches 1/2", "QC"), still coloured by state.
                ViewThatFits(in: .horizontal) {
                    pills(playblastTitle, afterApproval ? "Caches after approval" : cacheTitle,
                          afterApproval ? "QC after approval" : qcTitle)
                    pills("Playblast", cacheTitle.hasPrefix("No") || afterApproval ? "Caches" : cacheTitle, "QC")
                }
                Spacer(minLength: 0)
                Button { withAnimation(.snappy) { showAll.toggle() }; Metrics.shared.event("progress_all", ["open": showAll]) } label: {
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showAll ? 180 : 0))
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showAll ? "Hide all checks" : "Show all checks")
            }
            .font(Typo.progressPill)
            .frame(height: 22)
            if showAll { ChecklistView(lines: lines, item: item, inline: true) }
            }
        }
    }

    private func pills(_ playblast: String, _ caches: String, _ qc: String) -> some View {
        HStack(spacing: 5) {
            ProgressPart(title: playblast, part: "playblast", lines: lines, item: item)
            // Not due yet on a Revisions shot: plain grey, not the red of a missing cache.
            ProgressPart(title: caches, part: "caches", lines: lines, item: item, neutral: afterApproval)
            ProgressPart(title: qc, part: "qc", lines: lines, item: item, neutral: afterApproval)
        }
    }

    // Each pill says where its part stands, in words (the approved mockup):
    // "No playblast yet", "Caches 1/2", "QC in review".
    private var playblastTitle: String {
        guard let line = lines.first(where: { ChecklistView.part(of: $0) == "playblast" }) else { return "No playblast yet" }
        let label = line.label.lowercased()
        if line.state == "missing" {
            let local = item?.playblastKey.flatMap { store.workPlayblasts[$0] }
            return local == nil ? "No playblast yet" : local?.seen == nil ? "Playblast to review" : "Playblast seen"
        }
        if line.state == "ok" { return "Playblast approved" }
        if label.contains("waiting on the director") { return "Playblast with director" }
        if label.contains("waiting for review") { return "Playblast in review" }
        if label.hasPrefix("no playblast") { return "No playblast" }
        return "Playblast"
    }

    private var cacheTitle: String {
        let tagged = lines.filter { ChecklistView.part(of: $0) == "caches" && $0.state != "extra" && $0.state != "info" }  // info: a stand-in you marked
        let done = tagged.filter { $0.state == "ok" || $0.state == "stale" }.count
        return tagged.isEmpty ? "No caches" : "Caches \(done)/\(tagged.count)"
    }

    private var qcTitle: String {
        guard let line = lines.first(where: { ChecklistView.part(of: $0) == "qc" }) else { return "No QC yet" }
        let label = line.label.lowercased()
        if line.state == "ok" { return "QC approved" }
        if label.hasPrefix("earlier qc") { return "Earlier QC only" }
        if label.contains("kicked back") { return "QC kicked back" }
        if label.contains("waiting for review") { return "QC in review" }
        return line.state == "missing" ? "QC to do" : "QC"
    }
}

/// One part of the progress line, in its worst state: to do, then needs a look,
/// then waiting, then done; nothing listed (no QC sent) is a grey dashed circle.
/// Click it for that part's checks.
private struct ProgressPart: View {
    let title: String
    let part: String
    let lines: [CheckLine]
    var item: Item? = nil
    var neutral = false
    @State private var showing = false

    var body: some View {
        let all = lines.filter { ChecklistView.part(of: $0) == part }
        // a cache you marked as standing in for a tagged one doesn't set the pill
        let counted = part == "caches" ? all.filter { $0.state != "info" } : all
        let mine = counted.isEmpty ? all : counted
        let rank = ["missing", "extra", "stale", "info", "ok"]
        let worst = mine.map(\.state).min { (rank.firstIndex(of: $0) ?? 3) < (rank.firstIndex(of: $1) ?? 3) }
        let tint = worst.map(ChecklistView.color) ?? Color.secondary
        Button { showing.toggle(); if showing { Metrics.shared.click("progress_part", ["part": part]) } } label: {
            // A pill per part, coloured by its worst check and worded by its state
            // (the approved mockup); nothing listed is a plain grey pill.
            Text(title).lineLimit(1)
            .foregroundStyle(worst == nil || neutral ? Color.secondary : tint)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background((neutral ? Color.secondary : tint).opacity(0.13), in: Capsule())
            .contentShape(Capsule())
            .fixedSize()  // a pill reads in full; the row has room for three at the narrowest panel
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showing, arrowEdge: .bottom) { ChecklistView(lines: lines, item: item, only: part) }
    }
}

/// What's done and what's left on a shot, in every list: playblast, caches, QC.
/// Worded for people outside FX.
struct ChecklistView: View {
    let lines: [CheckLine]
    /// The row's item: right-click a check to mark it done (CheckOverrides.swift).
    var item: Item? = nil
    /// One part only ("playblast", "caches" or "qc"), for a progress part's popover.
    var only: String? = nil
    /// In the card (the chevron), full width on its own grey box; otherwise a popover.
    var inline = false

    static func part(of line: CheckLine) -> String {
        line.kind == "qc" || line.kind == "playblast" ? line.kind ?? "caches" : "caches"
    }

    private func lines(_ part: String) -> [CheckLine] { lines.filter { Self.part(of: $0) == part } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let playblast = lines("playblast"), caches = lines("caches"), qc = lines("qc")
            if (only == nil && !playblast.isEmpty) || only == "playblast" {
                section("Playblast", explainer: "No playblast submitted yet.", lines: playblast)
            }
            if only == nil || only == "caches" {
                let tagged = caches.filter { $0.state != "extra" && $0.state != "info" }
                let published = tagged.filter { $0.state == "ok" || $0.state == "stale" }.count
                section(tagged.isEmpty ? "Caches" : "Caches · \(published) of \(tagged.count) published",
                        explainer: "Each FX element tagged on the task needs its simulation cache published "
                            + "so lighting and comp can use it.",
                        lines: caches)
            }
            if only == nil || only == "qc" {
                // Director (or later) approved: the playblast line is "ok", or the row is that version.
                let approved = playblast.contains { $0.state == "ok" }
                    || ["dpr", "epapr", "capr", "apr", "fin"].contains(item?.entityKind == "Version" ? item?.status ?? "" : "")
                let tagged = caches.filter { $0.state != "extra" && $0.state != "info" }
                let cachesOut = tagged.allSatisfy { $0.state == "ok" || $0.state == "stale" }
                section("QC render",
                        explainer: !qc.isEmpty ? "The final render sent to QC. Final means the shot is done."
                            : !approved ? "No QC render sent yet. It goes out once the director approves and caches are published."
                            : cachesOut ? "No QC render sent yet. The director has approved and the caches are out: it can go now."
                            : "No QC render sent yet. The director has approved: it goes out once the caches are published.",
                        lines: qc)
            }
        }
        .padding(inline ? 10 : 12)
        .frame(width: inline ? nil : 340, alignment: .leading)
        .frame(maxWidth: inline ? .infinity : nil, alignment: .leading)
        .background(inline ? AnyShapeStyle(.quaternary.opacity(0.35)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func section(_ title: String, explainer: String, lines: [CheckLine]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold))
            // Section explainers only show when there's nothing listed under them.
            if lines.isEmpty {
                Text(explainer).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // The icon is the checkbox (Daniel, 2026-11-05: checking off lived only in
                    // the right-click menu): ✗ or ⚠ marks it done, your ✓ undoes it.
                    if let item, item.lookup == nil {
                        CheckIcon(item: item, line: line)
                    } else {
                        Image(systemName: Self.symbol(line.state)).foregroundStyle(Self.color(line.state))
                            .frame(width: 14)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(line.label).fontWeight(.medium)
                        if let detail = line.detail {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let item, item.lookup == nil, let name = line.likelyPublishedAs(in: self.lines) {
                            CacheSuggestion(item: item, line: line, name: name)
                        }
                    }
                }
                .help(legend(line.state))
                .contextMenu { if let item { CheckOverrideMenu(item: item, line: line, lines: self.lines) } }
            }
        }
    }

    private func legend(_ state: String) -> String {
        switch state {
        case "ok": "Done"
        case "missing": "Still to do"
        case "extra": "Published under a name that isn't tagged on the task"
        case "stale": "Published before the latest approval; it may be out of date"
        default: "In progress elsewhere"
        }
    }

    static func symbol(_ state: String) -> String {
        switch state {
        case "ok": "checkmark.circle.fill"
        case "missing": "xmark.circle"
        case "extra": "questionmark.circle"
        case "stale": "clock.badge.exclamationmark"
        default: "info.circle"
        }
    }

    static func color(_ state: String) -> Color {
        switch state {
        case "ok": .green
        case "missing": .red
        case "extra", "stale": .orange
        default: .secondary
        }
    }
}

struct NoteCard: View {
    @Environment(DashboardStore.self) private var store
    let note: TaskNote
    let pinned: Bool
    let togglePin: () -> Void
    var onReplySent: () -> Void = {}
    /// The task the note is on (frame links, its versions) and its other notes (repeats).
    var item: Item? = nil
    var siblings: [TaskNote] = []
    /// Short threads start open; long ones start folded.
    @State private var showReplies: Bool
    @State private var loadedRepeats: [String: Date] = [:]
    /// Notes with nothing to do (praise, approvals, "pending anim") fade back (Settings).
    @AppStorage("dimQuietNotes") private var dimQuiet = true

    init(note: TaskNote, pinned: Bool, togglePin: @escaping () -> Void, onReplySent: @escaping () -> Void = {},
         item: Item? = nil, siblings: [TaskNote] = []) {
        self.note = note
        self.pinned = pinned
        self.togglePin = togglePin
        self.onReplySent = onReplySent
        self.item = item
        self.siblings = siblings
        _showReplies = State(initialValue: note.replies.count <= 2)
    }

    var body: some View {
        let reading = store.reading(note.id, note.content)
        let repeats = store.cachedRepeats(in: note, among: siblings) ?? loadedRepeats
        VStack(alignment: .leading, spacing: 6) {
            NoteCardHeader(note: note, pinned: pinned, togglePin: togglePin)
            if let version = note.version {
                Text(version).font(Typo.small).foregroundStyle(.tertiary).lineLimit(1)
            }
            NoteBadges(reading: reading, content: note.content)
            NoteCardContent(note: note, reading: reading, repeats: repeats, dimQuiet: dimQuiet, item: item)
            if !note.replies.isEmpty {
                NoteRepliesDisclosure(replies: note.replies, showReplies: $showReplies)
            }
            if item?.lookup == nil { ReplyBox(noteId: note.id, onSent: onReplySent) }
        }
        .opacity(dimQuiet && !reading.needsAction && store.checklists[note.id] == nil ? 0.55 : 1)
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        .overlay {
            if pinned { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.6)) }
        }
        .task(id: "\(note.id)/\(siblings.count)") {
            guard !siblings.isEmpty else { return }
            if let hit = store.cachedRepeats(in: note, among: siblings) {
                loadedRepeats = hit
            } else {
                loadedRepeats = await store.loadRepeats(in: note, among: siblings)
            }
        }
        .contextMenu {
            LazyMenu { AnyView(NoteCardContextMenu(note: note, pinned: pinned, togglePin: togglePin)) }
        }
    }
}

private struct NoteCardHeader: View {
    @Environment(DashboardStore.self) private var store
    let note: TaskNote
    let pinned: Bool
    let togglePin: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Avatar(name: note.author, size: 18)
            Text(note.author ?? "Unknown").font(.system(size: 12, weight: .semibold)).foregroundStyle(Person.color(note.author))
            if store.starredPeople.contains(note.author ?? "") {
                Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    .help("Starred: their notes come first")
            }
            if let department = note.department {
                Text(department)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background((note.isForMe ? Color.accentColor : Color.gray).opacity(0.18), in: Capsule())
                    .foregroundStyle(note.isForMe ? Color.accentColor : .secondary)
            }
            Spacer()
            if let date = note.createdDate {
                Text(SectionTable.relativeText(date))
                    .font(Typo.small).foregroundStyle(.tertiary)
                    .help(date.formatted(date: .abbreviated, time: .shortened))
            }
            Button {
                if store.checklists[note.id] == nil { store.makeChecklist(for: note) } else { store.removeChecklist(for: note) }
            } label: {
                Image(systemName: store.checklists[note.id] == nil ? "checklist" : "checklist.checked")
                    .foregroundStyle(store.checklists[note.id] == nil ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain)
            .help(store.checklists[note.id] == nil ? "Split into a checklist to tick off (kept in this app)" : "Back to the note text")
            Button(action: togglePin) {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(pinned ? "Unpin from this task" : "Pin to this task")
            .demoTarget("pin:\(note.id)")
        }
    }
}

private struct NoteCardContent: View {
    @Environment(DashboardStore.self) private var store
    let note: TaskNote
    let reading: NoteReading
    let repeats: [String: Date]
    let dimQuiet: Bool
    let item: Item?

    var body: some View {
        if let list = store.checklists[note.id] {
            let versions = item.map(store.taskVersions) ?? []
            if !list.allDone, let since = versions.first(where: { $0.date > (note.createdDate ?? .distantFuture) }) {
                Label("\(since.code.split(separator: "_").last ?? "") is out since this note: tick what it covers",
                      systemImage: "arrow.up.circle")
                    .font(.caption).foregroundStyle(.blue)
            }
            NoteChecklistView(note: note, list: list,
                              newestVersion: versions.first.map { String($0.code.split(separator: "_").last ?? "") },
                              repeats: repeats, attachments: note.attachments ?? [],
                              firstFrame: item?.filmstripFirstFrame,
                              openFrame: item.map { item in { store.openFrame($0, version: note.version, on: item) } })
        } else {
            NoteText(content: note.content, reading: reading, dim: dimQuiet,
                     openFrame: item.map { item in { store.openFrame($0, version: note.version, on: item) } })
            ForEach(reading.asks.filter { repeats[$0] != nil }, id: \.self) { ask in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    RepeatLabel(date: repeats[ask]!)
                    Text(ask).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            NoteAttachments(refs: note.attachments ?? [], firstFrame: item?.filmstripFirstFrame, asks: reading.asks,
                            openFrame: item.map { item in { store.openFrame($0, version: note.version, on: item) } })
        }
    }
}

private struct NoteRepliesDisclosure: View {
    let replies: [NoteReply]
    @Binding var showReplies: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $showReplies) {
            ForEach(Array(replies.enumerated()), id: \.offset) { _, reply in
                HStack(alignment: .top, spacing: 8) {
                    Rectangle().fill(.quaternary).frame(width: 2)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Avatar(name: reply.author, size: 14)
                            Text(reply.author ?? "Unknown").font(.caption.weight(.semibold))
                                .foregroundStyle(Person.color(reply.author))
                        }
                        SelectableText(text: .plain(reply.content, size: 12))  // selectable in part (AppKit)
                    }
                }
            }
        } label: {
            Text("\(replies.count) repl\(replies.count == 1 ? "y" : "ies")")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct NoteCardContextMenu: View {
    @Environment(DashboardStore.self) private var store
    let note: TaskNote
    let pinned: Bool
    let togglePin: () -> Void

    var body: some View {
        Button(pinned ? "Unpin from Task" : "Pin to Task", action: togglePin)
        if let author = note.author {
            Button(store.starredPeople.contains(author) ? "Unstar \(author)" : "Star \(author)") { store.toggleStar(author) }
        }
        if store.checklists[note.id] == nil {
            Button("Make Checklist") { store.makeChecklist(for: note) }
        } else {
            Button("Remove Checklist") { store.removeChecklist(for: note) }
        }
        Button("Copy Note") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(note.content, forType: .string)
        }
    }
}

/// Keeps the enclosing scroll view's scroller in overlay style, so it never takes layout
/// width (with a mouse, macOS uses legacy scrollers that appear only on overflow and
/// push the content sideways). Still shown on scroll and hover, and draggable.
struct OverlayScroller: NSViewRepresentable {
    final class Probe: NSView {
        private var observer: NSObjectProtocol?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            if observer == nil {
                observer = NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                }
            }
        }
        func apply() {
            guard let scroll = enclosingScrollView, scroll.scrollerStyle != .overlay else { return }
            scroll.scrollerStyle = .overlay
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }
}

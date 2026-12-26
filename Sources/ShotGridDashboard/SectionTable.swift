import AppKit
import ImageIO
import SwiftUI
import UserNotifications

/// One page widget as a table with collapsible groups, like the ShotGrid page.
struct SectionTable: View {
    @Environment(DashboardStore.self) private var store
    let section: PageSection
    /// Only the visible list owns the toolbar and keyboard shortcuts.
    let isActive: Bool
    /// Selected rows live in the store per list, so they survive switching lists.
    private var selection: Set<FlatRow.ID> {
        get { store.selectedRows[section.id] ?? [] }
        nonmutating set { store.selectedRows[section.id] = newValue }
    }

    private var selectionBinding: Binding<Set<FlatRow.ID>> {
        Binding(get: { selection }, set: { selection = $0 })
    }

    /// Folded groups live in the store so the sidebar menu can change them too.
    private var collapsed: Set<String> {
        get { store.collapsedGroups[section.id] ?? [] }
        nonmutating set { store.collapsedGroups[section.id] = newValue }
    }

    private var shortcutsKey: String {
        "\(section.id)|\(section.items.map(\.id).hashValue)|\(collapsed.hashValue)|\(store.searchText)|\(store.pinnedRows.hashValue)"
    }

    private var hasNotes: Bool { section.items.contains { $0.notes != nil } }
    private var hasChecklist: Bool { section.items.contains { !($0.nextStep?.checklist ?? []).isEmpty } }
    /// Every list has the Details panel (full names, next step, checks, notes).
    private var hasPanel: Bool { true }

    /// Visible columns, order and widths for this list; saved across launches.
    /// Drag headers to reorder or resize, right-click a header to show or hide columns.
    private var gridLayout: Binding<GridLayout> {
        Binding(get: { store.gridLayout(for: section.id) },
                set: { store.setGridLayout($0, for: section.id) })
    }

    /// Row to scroll to after keyboard navigation.
    @State private var scrollTarget: String?

    private var columnChoices: [(id: String, title: String)] { Self.columnChoices(for: section) }

    static func columnChoices(for section: PageSection) -> [(id: String, title: String)] {
        let hasNotes = section.items.contains { $0.notes != nil }
        return section.kind == "task"
            ? [("nextStep", "Next Step"), ("fxAssets", "FX Assets"),
               ("due", "Due"), ("cut", "Cut"),
               ("season", "Season"), ("episode", "Episode"), ("noteOrTags", hasNotes ? "Latest note" : "Tags")]
            : [("nextStep", "Next Step"),
               ("taskStatus", "Task Status"), ("created", "Created"),
               ("season", "Season"), ("episode", "Episode")]
    }


    static func groupsByStatus(_ section: PageSection) -> Bool {
        section.grouping.hasPrefix("status") || section.grouping == "pendingSource"
    }

    /// Columns that tell nothing in this list: empty on every row, or the same
    /// value on every row (e.g. Bid "0.5 d", Season "s01"). Hidden automatically.
    static func uniformColumns(in section: PageSection) -> Set<String> {
        let values: [String: (Item) -> String?] = [
            "due": { [$0.due, $0.wipDue, $0.bidDays.map { "\($0)" }].compactMap { $0 }.joined(separator: "|") },
            "cut": { $0.cutDuration.map(String.init) }, "season": { $0.season },
            "episode": { $0.shortEpisode }, "taskStatus": { $0.taskStatusName },
            "fxAssets": { ($0.fxTags ?? []).joined(separator: ", ") },
            "noteOrTags": { $0.tags.isEmpty ? nil : $0.tags.joined() },
        ]
        let items = section.items
        var out = Set<String>()
        // Lists grouped by episode already say it in the group header.
        if section.grouping.contains("episode") || section.grouping == "pendingSource" { out.insert("episode") }
        let hasNotes = items.contains { $0.notes != nil }
        for (id, value) in values where !(id == "noteOrTags" && hasNotes) {  // a Note column always stays
            // Blanks don't count (assets have no season or cut): "s01" on every
            // shot and blank on the asset is still the same on every row.
            let filled = items.compactMap { value($0) }.filter { !$0.isEmpty }
            if filled.isEmpty || (filled.count > 1 && Set(filled).count == 1) { out.insert(id) }
        }
        return out
    }

    var body: some View {
        let _ = store.pinnedRows  // pins change the rows (Grouping reads them)
        let rows = store.groupedRows(store.searched(section), collapsed: collapsed)
        let uniform = Self.uniformColumns(in: section)
        GridTable(
            rows: rows,
            columns: gridColumns.filter { !uniform.contains($0.id) },
            layout: gridLayout,
            selection: selectionBinding,
            // Built when the menu opens: every visible row built its whole menu on each
            // redraw (a sample of row picks spent ~7% of the main thread there).
            rowMenu: { ids in AnyView(LazyMenu { AnyView(rowMenu(ids, rows)) }) },
            headerMenu: { AnyView(columnMenuItems) },
            open: { ids in activate(ids, rows) },
            scrollTarget: scrollTarget,
            isLeaving: { row in row.item.map { store.isLeaving($0, from: section.id) } ?? false },
            rowContext: "\(section.id)|\(section.kind)|\(section.grouping)|\(hasNotes)"
        )
        // Rebuilt whenever what they act on changes (list, rows, folds, search):
        // otherwise SwiftUI's shortcut buttons kept stale actions, e.g. Return
        // opened the previous list's row after switching lists.
        .background { if isActive { collapseShortcuts.id(shortcutsKey) } }
        .overlay { if section.items.isEmpty { EmptyListView(section: section) } }
        .onChange(of: store.revealRow) { _, row in
            guard let row, row.hasPrefix(section.id + "/") else { return }
            scrollTarget = row
            store.revealRow = nil
        }
        .onChange(of: isActive, initial: true) { _, active in
            if active { store.logSwitch(to: section.id) }  // each list keeps its table: timed when shown
        }
        .onChange(of: section.id, initial: true) { _, id in
            // Never leave the Details panel empty: start on the first row.
            if selection.isEmpty, let first = rows.first(where: { $0.item != nil }) { selection = [first.id] }
        }
        .onChange(of: selection) { _, _ in
            Metrics.shared.mark("ui:select", reset: true)
            // Look up the selected row's media in the background, so Space and
            // double-click have it ready (cached 10 minutes, one row at a time).
            if isActive, let item = store.selectedItem(in: section) { store.prefetchMedia(for: item) }
        }

    }

    private var columnMenuItems: some View { ColumnMenuItems(section: section) }

    private func column(_ id: String, _ title: String, _ width: CGFloat, min: CGFloat,
                        hideable: Bool = true, flexible: Bool = false,
                        @ViewBuilder _ cell: @escaping (FlatRow) -> some View) -> GridColumn {
        GridColumn(id: id, title: title, defaultWidth: width, minWidth: min, hideable: hideable,
                   flexible: flexible, cell: { row, _ in AnyView(cell(row)) })
    }

    private func column(_ id: String, _ title: String, _ width: CGFloat, min: CGFloat,
                        hideable: Bool = true, flexible: Bool = false,
                        @ViewBuilder _ cell: @escaping (FlatRow, Bool) -> some View) -> GridColumn {
        GridColumn(id: id, title: title, defaultWidth: width, minWidth: min, hideable: hideable,
                   flexible: flexible, cell: { row, single in AnyView(cell(row, single)) })
    }

    private var gridColumns: [GridColumn] {
        let common: [GridColumn] = [
            column("season", "Season", 52, min: 36) { row in Text(row.item?.season ?? "") },
            column("episode", "Episode", 60, min: 40) { row in
                Text(row.item?.shortEpisode ?? "")
            },
        ]
        if section.kind == "task" {
            return [
                // Wide enough for a whole name and "Pending Review · playblast v002" beside
                // the 20 pt inset and 88 pt thumbnail (saved narrower widths are raised to it).
                column("link", "Shot", 330, min: 320, hideable: false) { linkCell($0) },
                column("nextStep", "Next step", 220, min: 140, flexible: true) { row, single in
                    RowStepCell(item: row.item, selected: single)
                },
                // The FX elements tagged on the task: what the shot needs simulated and cached.
                column("fxAssets", "FX assets", 160, min: 80) { row in
                    // One per line, a dash when there are none (the mockup).
                    let tags = row.item?.fxTags ?? []
                    VStack(alignment: .leading, spacing: 1) {
                        if tags.isEmpty { Text("—").foregroundStyle(.tertiary) }
                        ForEach(tags.prefix(3), id: \.self) { Text($0).lineLimit(1) }
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .help(tags.joined(separator: "\n"))
                },
                // Due, WIP due and bid in one cell: due on top, the rest underneath.
                column("due", "Due", 110, min: 96) { ScheduleCell(item: $0.item) },
                column("cut", "Cut", 40, min: 30) { row in
                    Text(row.item?.cutDuration.map(String.init) ?? "").monospacedDigit()
                },
            ] + common + [
                column("noteOrTags", hasNotes ? "Latest note" : "Tags", hasNotes ? 260 : 140, min: 90, flexible: true) { noteCell($0) },
            ]
        }
        return [
            // Room for the name and "Director Approved · playblast v002" beside the thumbnail.
            column("version", "Version", 340, min: 320, hideable: false) { linkCell($0) },
            column("nextStep", "Next step", 240, min: 140, flexible: true) { row, single in
                RowStepCell(item: row.item, selected: single)
            },
            column("taskStatus", "Task status", 100, min: 70) { row in
                Text(row.item?.taskStatusName ?? "").foregroundStyle(.secondary)
            },
            column("created", "Created", 90, min: 70) { row in
                if let date = row.item?.createdDate {
                    Text(Self.relative.localizedString(for: date, relativeTo: Date()))
                        .help(date.formatted(date: .complete, time: .shortened))
                }
            },
        ] + common
    }

    @ViewBuilder
    private func noteCell(_ row: FlatRow) -> some View {
        if hasNotes {
            let pinned = row.item.flatMap(store.pinnedNote(for:))
            if let note = pinned ?? row.item?.latestNote {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if pinned != nil {
                            Image(systemName: "pin.fill").foregroundStyle(.orange).font(.caption)
                        }
                        Text(note.content).font(Typo.note).foregroundStyle(.secondary).lineLimit(2)
                    }
                    HStack(spacing: 4) {
                        if pinned != nil {
                            Text("Pinned ·").foregroundStyle(.secondary)
                        }
                        // "Maya P. · 28 days ago" in grey, as in the mockup.
                        Text([note.author.map(Self.shortName), note.createdDate.map { Self.relative.localizedString(for: $0, relativeTo: Date()) }]
                                .compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        if let item = row.item, let department = store.blockedOn(item) {
                            BlockedChip(department: department)
                        }
                    }
                    .font(Typo.small)
                }
                .padding(.top, 1)
            }
        } else {
            Text(row.item?.tags.joined(separator: ", ") ?? "").foregroundStyle(.secondary).lineLimit(1)
        }
    }

    static func relativeText(_ date: Date) -> String {
        relative.localizedString(for: date, relativeTo: Date())
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    @ViewBuilder
    private func linkCell(_ row: FlatRow) -> some View {
        HStack(spacing: row.item == nil ? 6 : 10) {
            // Only group headers indent; item rows start at the cell edge.
            if row.groupLabel != nil {
                Color.clear.frame(width: CGFloat(row.depth) * 16, height: 1)
            }
            if let label = row.groupLabel, row.depth > 0 {
                // An episode inside a date group: a small label (click folds it), no chevron.
                Button { toggle(row.id) } label: {
                    Text(label.uppercased()).font(Typo.episode).tracking(0.75)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(collapsed.contains(row.id) ? "Show \(label) (\(row.count))" : "Fold \(label)")
                if collapsed.contains(row.id) { Text("\(row.count) folded").font(.caption2).foregroundStyle(.tertiary) }
            } else if let label = row.groupLabel {
                Button {
                    if NSEvent.modifierFlags.contains(.option) {
                        toggleLevel(of: row)
                    } else {
                        toggle(row.id)
                    }
                } label: {
                    // Turns, like a disclosure triangle in Finder.
                    Image(systemName: "arrowtriangle.down.fill")  // the mockup's ▾
                        .font(.system(size: 7))
                        .rotationEffect(.degrees(collapsed.contains(row.id) ? -90 : 0))
                        .frame(width: 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .demoTarget("chevron:\(label)")
                if let meaning = ApprovalMeaning.forStatus(row.groupCode) {
                    Image(systemName: meaning.symbol)
                        .foregroundStyle(meaning.isFinal ? Color.green : .orange)
                    Text(label).foregroundStyle(.secondary)
                    Text("\(row.count)").font(Typo.groupCount).foregroundStyle(.tertiary)
                    Text("· \(meaning.headline)")
                        .foregroundStyle(meaning.isFinal ? Color.green : .secondary)
                        .lineLimit(1)
                } else {
                    Text(label)
                        .foregroundStyle(row.depth == 0 && GroupStyle.color(for: row) != .accentColor
                                         ? GroupStyle.color(for: row) : .secondary)
                    Text("\(row.count)").font(Typo.groupCount).foregroundStyle(.tertiary)
                }
            } else if let item = row.item {
                thumbCell(row)
                VStack(alignment: .leading, spacing: 3) {
                    let headline = item.versionHeadline
                    // The shot's whole name, its season and episode in grey and the number
                    // in semibold (the approved mockup); the task in grey unless it's FX.
                    // "Shot"/"Asset" is left out: assets already have their own group.
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        ShotName.full(item.linkType == "Shot" ? (item.linkName ?? item.shortTitle) : (headline?.shot ?? item.shortTitle),
                                      prefix: Typo.namePrefix)
                            .font(Typo.name)
                            // A shot keeps its number, an asset its start ("repulsor_hulk…").
                            .truncationMode(item.linkType == "Shot" ? .head : .tail)
                            .layoutPriority(1)  // the name keeps its room; the task gives way
                        if headline == nil, let task = item.taskName, task.lowercased() != "fx" {
                            Text(task).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .help(item.title ?? "")
                    // Status on its own line so it never gets cut off, in every list (the
                    // mockup shows it in Approvals too, beside "playblast v002").
                    HStack(spacing: 6) {
                        Group {
                            StatusPicker(entityType: item.entityKind, entityId: item.id, current: item.status,
                                         currentName: item.statusName, label: "\(item.shortTitle) · \(item.taskName ?? item.entityKind)")
                            if let shading = item.shading {
                                StatusPicker(entityType: "Task", entityId: shading.id, current: shading.status,
                                             label: "\(item.shortTitle) · FXShading") { ShadingChip(shading: shading) }
                            }
                        }
                        .fixedSize()  // a status reads in full ("Ready to…" looked broken)
                        // A version says what it is: "playblast v002" (its code repeats "fx_fx").
                        if let rest = headline?.rest {
                            Text(Self.versionKind(rest, task: item.taskName)).font(Typo.small).foregroundStyle(.tertiary)
                                .truncationMode(.middle)
                        }
                    }
                    .font(Typo.pill)
                    .lineLimit(1)
                }
            }
        }
    }

    /// "Maya Patel" → "Maya P.", as the mockup's bylines.
    static func shortName(_ name: String) -> String {
        let parts = name.split(separator: " ")
        guard parts.count > 1, let initial = parts.last?.first else { return name }
        return "\(parts[0]) \(initial)."
    }

    /// "fx fx playblast v002" → "playblast v002": the code's department words go.
    static func versionKind(_ rest: String, task: String?) -> String {
        let drop: Set<String> = ["fx", (task ?? "fx").lowercased()]
        var words = rest.split(separator: " ").map(String.init)
        while let first = words.first, drop.contains(first.lowercased()), words.count > 1 { words.removeFirst() }
        return words.joined(separator: " ")
    }

    @ViewBuilder
    private func thumbCell(_ row: FlatRow) -> some View {
        if let item = row.item {
            // No extra .help here: a second tooltip region on top swallowed the
            // hover events the filmstrip scrub needs.
            Thumbnail(url: item.thumb.map { store.root.appendingPathComponent($0) }, width: 88, radius: 6,
                      filmstrip: item.filmstrip.map { store.root.appendingPathComponent($0) },
                      note: item.entityKind == "Task" && (item.thumbSource == "shot" || item.thumbSource == "asset")
                        ? "No FX thumbnail yet; showing the \(item.thumbSource ?? "shot") thumbnail" : nil)
        }
    }

    /// Double-click / Return: items open the media viewer, groups fold.
    private func activate(_ ids: Set<FlatRow.ID>, _ rows: [FlatRow]) {
        for row in rows where ids.contains(row.id) {
            if let item = row.item {
                store.quickLook = false
                store.openMedia(for: item)
                return
            } else {
                toggle(row.id)
            }
        }
    }

    private func open(_ ids: Set<FlatRow.ID>, _ rows: [FlatRow]) {
        for row in rows where ids.contains(row.id) {
            if let item = row.item {
                store.openInShotGrid(item.entityKind, item.id)
            } else {
                toggle(row.id)  // double-clicking a group toggles it
            }
        }
    }

    // MARK: Right-click menu

    @ViewBuilder
    private func rowMenu(_ ids: Set<FlatRow.ID>, _ rows: [FlatRow]) -> some View {
        let picked = rows.filter { ids.contains($0.id) }
        let groups = picked.filter { $0.groupLabel != nil }
        let items = picked.compactMap(\.item)
        if groups.count == 1, let group = groups.first, items.isEmpty {
            let isCollapsed = collapsed.contains(group.id)
            Button(isCollapsed ? "Expand \"\(group.groupLabel ?? "")\"" : "Collapse \"\(group.groupLabel ?? "")\"") {
                toggle(group.id)
            }
            Button("Collapse Others") { collapseOthers(than: group) }
            Divider()
            Button("Collapse All at This Level") { setLevel(of: group, collapsed: true) }
            Button("Expand All at This Level") { setLevel(of: group, collapsed: false) }
            if allGroups.contains(where: { $0.depth > group.depth && $0.id.hasPrefix(group.id + "/") }) {
                Button("Expand Everything Inside") { expandInside(group) }
            }
            Divider()
            Button("Copy Names in Group") { copyNames(itemsInside(group)) }
        } else if !groups.isEmpty && items.isEmpty {
            Button("Collapse Selected Groups") { collapsed.formUnion(groups.map(\.id)) }
            Button("Expand Selected Groups") { collapsed.subtract(groups.map(\.id)) }
        }
        if !items.isEmpty {
            if items.count == 1, let item = items.first, let action = NextAction.for(item, step: store.shownStep(for: item)),
               action != .statusMenu {
                // The row's next step, same as the button in the Details panel.
                let connection = DashboardStore.houdiniConnection
                Button {
                    Task { await store.perform(action, on: item, connection: connection) }
                } label: {
                    Label(action.title, systemImage: action.symbol)
                }
                .disabled(action.needsHoudini && store.houdiniOffline(connection) != nil)
                Divider()
            }
            if items.count == 1, let item = items.first {
                Button(store.pinnedRows.contains(Grouping.pinKey(item)) ? "Unpin from Top" : "Pin to Top") {
                    store.togglePinned(item)
                }
                Button("View Media") { store.openMedia(for: item) }
                Button("Quick Look") {
                    selection = Set(ids)
                    store.quickLook = true
                }
                Divider()
            }
            let queueableShots = items.filter { $0.linkType == "Shot" && $0.linkId != nil && $0.lookup == nil }
            if Build.hasHoudini, !queueableShots.isEmpty {
                let n = queueableShots.count
                Button(n == 1 ? "Queue Playblast" : "Queue \(n) Playblasts") {
                    store.enqueueRunJobs(queueableShots, phase: .playblast)
                }
                Button(n == 1 ? "Queue Cache & QC" : "Queue \(n) for Cache & QC") {
                    store.enqueueRunJobs(queueableShots, phase: .finish)
                }
                Divider()
            }
            Button(items.count == 1 ? "Open in ShotGrid" : "Open \(items.count) in ShotGrid") { open(ids, rows) }
            Divider()
            let linkKind = items.first?.linkType ?? "Shot"
            Button(items.count == 1 ? "Copy \(linkKind) Name" : "Copy \(linkKind) Names") {
                copyText(items.compactMap { $0.linkName ?? $0.title })
            }
            Button(items.count == 1 ? "Copy Dashboard Link" : "Copy Dashboard Links") {
                copyText(items.compactMap { DashboardStore.link(for: $0)?.absoluteString })
            }
            .help("sgdash:// links open the shot in this app's viewer, from Slack or your own notes")
            Button(items.count == 1 ? "Copy \(linkKind) URL" : "Copy \(linkKind) URLs") {
                copyText(items.compactMap { item in
                    item.linkType.flatMap { type in item.linkId.flatMap { store.webURL(type, $0)?.absoluteString } }
                })
            }
            Button(items.count == 1 ? "Copy \(items[0].entityKind) URL" : "Copy \(items[0].entityKind) URLs") {
                copyText(items.compactMap { store.webURL($0.entityKind, $0.id)?.absoluteString })
            }
            if section.kind == "version" {
                Button(items.count == 1 ? "Copy Version Name" : "Copy Version Names") { copyNames(items) }
            }
            Divider()
            if items.count == 1, let shading = items.first?.shading {
                Button("Open FXShading Task in ShotGrid") { store.openInShotGrid("Task", shading.id) }
            }
            if items.count == 1, let item = items.first {
                let name = item.shortTitle
                if item.entityKind == "Task" {
                    StatusMenu(title: "Set Status", entityType: "Task", entityId: item.id, current: item.status,
                               label: "\(name) · \(item.taskName ?? "Task")")
                } else if let taskId = item.taskId {
                    StatusMenu(title: "Set Task Status", entityType: "Task", entityId: taskId, current: item.taskStatus,
                               label: "\(name) task")
                }
                if item.entityKind == "Version" {
                    StatusMenu(title: "Set Version Status", entityType: "Version", entityId: item.id,
                               current: item.status, label: item.title ?? "Version")
                }
                if let shading = item.shading {
                    StatusMenu(title: "Set FXShading Status", entityType: "Task", entityId: shading.id,
                               current: shading.status, label: "\(name) · FXShading")
                }
                if item.linkType == "Shot" {
                    SetHoudiniButton(item: item) { Task { await store.setHoudiniShot(item, connection: DashboardStore.houdiniConnection) } }
                }
                if item.linkType == "Asset" {
                    SetHoudiniButton(item: item) { Task { await store.setHoudiniShot(item, connection: DashboardStore.houdiniConnection) } }
                    Button("Open Latest Scene") { Task { await store.openScene(item, connection: DashboardStore.houdiniConnection) } }
                        .disabled(store.houdiniBlocked(DashboardStore.houdiniConnection) != nil)
                        .houdiniOnly()
                }
                Divider()
            }
            if items.count == 1, let row = picked.first(where: { $0.item != nil }), let parent = parentID(of: row.id) {
                Button("Collapse Parent Group") { collapsed.insert(parent); selection = [parent] }
            }
        }
        Divider()
        Button("Expand All") { expandAll() }
        Button("Collapse All") { collapseAll() }
    }

    private func parentID(of id: String) -> String? {
        let parent = id.split(separator: "/").dropLast().joined(separator: "/")
        return allGroups.contains(where: { $0.id == parent }) ? parent : nil
    }

    private func itemsInside(_ group: FlatRow) -> [Item] {
        store.groupedRows(section, collapsed: [])
            .filter { $0.id.hasPrefix(group.id + "/") }
            .compactMap(\.item)
    }

    private func copyNames(_ items: [Item]) {
        copyText(items.compactMap(\.title))
    }

    private func copyText(_ lines: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    /// Keeps this group open and folds its siblings.
    private func collapseOthers(than group: FlatRow) {
        let siblings = allGroups.filter { $0.depth == group.depth && parentID(of: $0.id) == parentID(of: group.id) }
        collapsed.formUnion(siblings.map(\.id))
        collapsed.remove(group.id)
    }

    private func setLevel(of group: FlatRow, collapsed fold: Bool) {
        let level = allGroups.filter { $0.depth == group.depth }.map(\.id)
        if fold { collapsed.formUnion(level) } else { collapsed.subtract(level) }
    }

    private func expandInside(_ group: FlatRow) {
        collapsed.remove(group.id)
        collapsed = collapsed.filter { !$0.hasPrefix(group.id + "/") }
    }

    // MARK: Collapsing

    /// Every group header, ignoring what is collapsed now.
    private var allGroups: [FlatRow] {
        store.groupedRows(section, collapsed: []).filter { $0.groupLabel != nil }
    }

    private var hasSubgroups: Bool { allGroups.contains { $0.depth > 0 } }

    private func toggle(_ id: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if collapsed.remove(id) == nil { collapsed.insert(id) }
        }
    }

    private func expandAll() { collapsed = [] }

    private func collapseAll() { collapsed = Set(allGroups.map(\.id)) }

    /// Keeps top-level groups open but folds everything inside them.
    private func collapseSubgroups() {
        collapsed = Set(allGroups.filter { $0.depth > 0 }.map(\.id))
    }

    /// ⌥-click: collapse or expand every group at this row's depth.
    private func toggleLevel(of row: FlatRow) {
        let level = allGroups.filter { $0.depth == row.depth }.map(\.id)
        withAnimation(.easeInOut(duration: 0.2)) {
            if collapsed.contains(row.id) {
                collapsed.subtract(level)
            } else {
                collapsed.formUnion(level)
            }
        }
    }

    /// ← collapses selected groups (or an item's parent group, selecting it);
    /// → expands selected groups.
    private func collapseSelection(_ expand: Bool) {
        var newSelection = selection
        for id in selection {
            if allGroups.contains(where: { $0.id == id }) {
                if expand { collapsed.remove(id) } else { collapsed.insert(id) }
            } else if !expand, let parent = parentID(of: id) {
                collapsed.insert(parent)
                newSelection.remove(id)
                newSelection.insert(parent)
            }
        }
        selection = newSelection
    }

    /// ↑/↓ move the selection through visible rows.
    private func moveSelection(_ step: Int) {
        let rows = store.groupedRows(store.searched(section), collapsed: collapsed)
        guard !rows.isEmpty else { return }
        let current = rows.lastIndex { selection.contains($0.id) }
        let next = current.map { min(max($0 + step, 0), rows.count - 1) } ?? (step > 0 ? 0 : rows.count - 1)
        selection = [rows[next].id]
        scrollTarget = rows[next].id
    }

    /// Hidden buttons that carry the keyboard shortcuts.
    private var collapseShortcuts: some View {
        Group {
            // Space (Quick Look) is handled by the app's key monitor (AppDelegate).
            Button("") { store.quickLook = false }.keyboardShortcut(.escape, modifiers: [])
            Button("") { moveSelection(-1) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { moveSelection(1) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") { activate(selection, store.groupedRows(section, collapsed: collapsed)) }
                .keyboardShortcut(.return, modifiers: [])
            // ←/→ step frames while Quick Look is up; otherwise they fold groups.
            Button("") {
                if store.quickLook { store.quickLookStep = .init(delta: -1) } else { collapseSelection(false) }
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") {
                if store.quickLook { store.quickLookStep = .init(delta: 1) } else { collapseSelection(true) }
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { collapseAll() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("") { expandAll() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            // Home/End and ⌥↑/⌥↓ jump to the first or last row, as in Apple's tables.
            Button("") { moveSelection(-100_000) }.keyboardShortcut(.home, modifiers: [])
            Button("") { moveSelection(100_000) }.keyboardShortcut(.end, modifiers: [])
            Button("") { moveSelection(-100_000) }.keyboardShortcut(.upArrow, modifiers: .option)
            Button("") { moveSelection(100_000) }.keyboardShortcut(.downArrow, modifiers: .option)
        }
        .disabled(store.isTyping)
        .accessibilityHidden(true)
        .opacity(0)
        .allowsHitTesting(false)
    }
}

/// A cached ShotGrid thumbnail.
/// Decoded, downsized thumbnails kept in memory, so switching lists doesn't
/// re-read and decode every JPEG from disk.
enum ThumbnailCache {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 300
        cache.totalCostLimit = 64 * 1024 * 1024  // 64 MB
        return cache
    }()

    static func cached(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    static func load(for url: URL) async -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        return await Task.detached(priority: .userInitiated) { image(for: url) }.value
    }

    static func image(for url: URL) -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 384,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return image
    }
}

/// "sq010_0140" with the sequence in grey and the number in semibold:
/// you call shots by their number, and two sequences can share the same shot number.
enum ShotName {
    /// The whole code, the season and episode in grey, the number in semibold.
    /// "s01_sq020_sh0200": season and episode smaller in the lightest grey, the
    /// sequence grey, the number semibold (the approved mockup).
    static func full(_ code: String, prefix: Font? = nil) -> Text {
        let parts = code.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts.last?.first?.isNumber == true else { return Text(code).fontWeight(.semibold) }
        let head = parts.dropLast(2).joined(separator: "_") + "_"
        let headText = prefix.map { Text(head).font($0) } ?? Text(head)
        return headText.foregroundStyle(.tertiary) + Text(parts[parts.count - 2] + "_").foregroundStyle(.secondary)
            + Text(parts[parts.count - 1]).fontWeight(.semibold)
    }

    static func text(_ name: String) -> Text {
        guard let cut = name.lastIndex(of: "_") else { return Text(name) }
        let number = name[name.index(after: cut)...]
        guard number.first?.isNumber == true else { return Text(name) }
        return Text(name[...cut]).foregroundStyle(.secondary) + Text(number).fontWeight(.semibold)
    }
}

/// A menu whose items are built only when SwiftUI asks for its body (when it opens).
struct LazyMenu: View {
    let build: () -> AnyView
    var body: some View { build() }
}

struct Thumbnail: View {
    let url: URL?
    var width: CGFloat = 64
    var radius: CGFloat = 3
    /// Local filmstrip file: hovering scrubs through it, like ShotGrid's web UI.
    var filmstrip: URL? = nil
    /// Extra tooltip text (e.g. where the thumbnail came from).
    var note: String? = nil
    @State private var scrub: CGFloat?
    @State private var loaded: NSImage?
    @Environment(DashboardStore.self) private var store
    /// Strips already reported in the debug log this session.
    @MainActor private static var logged = Set<String>()

    var body: some View {
        Group {
            if let scrub, let filmstrip, let frame = StripCache.frame(at: filmstrip, progress: scrub) {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if let url, let image = ThumbnailCache.cached(for: url) ?? loaded {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
        .task(id: url) {
            guard let url else { loaded = nil; return }
            if let hit = ThumbnailCache.cached(for: url) { loaded = hit; return }
            loaded = nil
            loaded = await ThumbnailCache.load(for: url)
        }
        .frame(width: width, height: width * 9 / 16)
        .background(Color.black.opacity(0.15))
        .overlay(alignment: .bottomLeading) {
            if let scrub, filmstrip != nil {
                Rectangle().fill(Color.accentColor).frame(width: width * scrub, height: 2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .onContinuousHover { phase in
            guard filmstrip != nil else { return }
            switch phase {
            case .active(let point):
                scrub = min(max(point.x / width, 0), 1)
                if let filmstrip, Self.logged.insert(filmstrip.lastPathComponent).inserted {
                    StripCache.prefetch(filmstrip)
                    store.log("scrub: \(filmstrip.lastPathComponent)")
                    Metrics.shared.event("scrub")
                }
            case .ended: scrub = nil
            }
        }
        .help([note, filmstrip != nil ? "Hover and move across to scrub" : nil].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// Decoded filmstrips from disk, kept in memory; frames are cut on demand.
enum StripCache {
    private static let cache: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.countLimit = 20
        cache.totalCostLimit = 96 * 1024 * 1024  // 96 MB
        return cache
    }()

    static func tileCount(at url: URL) -> Int {
        guard let strip = image(at: url) else { return 0 }
        return max(strip.width / FilmstripStore.tileWidth, 1)
    }

    static func image(at url: URL) -> CGImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }

    nonisolated(unsafe) private static var decoding = Set<URL>()  // main thread only

    /// Starts decoding a strip in the background (the first hover froze the list while
    /// a strip many thousands of pixels wide decoded on the main thread).
    static func prefetch(_ url: URL) {
        guard cache.object(forKey: url as NSURL) == nil, decoding.insert(url).inserted else { return }
        Task.detached(priority: .userInitiated) {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            }
            await MainActor.run { _ = decoding.remove(url) }
        }
    }

    /// A frame of a decoded strip; nil (and a background decode) when it isn't decoded yet.
    static func frame(at url: URL, progress: CGFloat) -> CGImage? {
        guard let strip = cache.object(forKey: url as NSURL) else { prefetch(url); return nil }
        let tile = FilmstripStore.tileWidth
        let tiles = max(strip.width / tile, 1)
        let index = min(max(Int(progress * CGFloat(tiles)), 0), tiles - 1)
        return strip.cropping(to: CGRect(x: index * tile, y: 0, width: tile, height: strip.height))
    }
}

/// Next-step label colored by tone, with its detail underneath.
struct NextStepCell: View {
    let step: NextStep?
    /// The Details card keeps the detail line (greyed) when there's none, so its rows don't move.
    var reserveDetail = false
    /// In a list row: "Overdue: start now" reads "Start now" (its group says Overdue).
    var inRow = false
    /// A Revisions shot's round ("Round 2 ready to review · v007") in place of the detail.
    var detailOverride: String? = nil
    /// A run or round going on the shot: its live line in place of the detail.
    var live: ActivityPill.Activity? = nil

    private func shown(_ text: String) -> String {
        guard inRow, text.hasPrefix("Overdue: ") else { return text }
        let rest = text.dropFirst("Overdue: ".count)
        return rest.prefix(1).uppercased() + rest.dropFirst()
    }

    var body: some View {
        if step == nil && reserveDetail {
            VStack(alignment: .leading, spacing: 1) {
                Label("No next step", systemImage: "circle.dashed").foregroundStyle(.tertiary).lineLimit(1)
                Text("No details").font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
        } else if let step {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Label(shown(step.text), systemImage: symbol(step.tone))
                        .foregroundStyle(color(step.tone))
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if flagged > 0 {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                            .help("\(flagged) cache check\(flagged == 1 ? "" : "s") to look at")
                    }
                }
                if let live {
                    LiveLine(activity: live)
                } else if let detail = detailOverride ?? step.detail {
                    Text(detail).font(Typo.detail).foregroundStyle(.tertiary).lineLimit(1)
                } else if reserveDetail {
                    Text(" ").font(Typo.detail).accessibilityHidden(true)
                }
            }
            .help(([step.text, step.detail] + (step.checklist ?? []).map { "\($0.label): \($0.detail ?? $0.state)" })
                .compactMap { $0 }.joined(separator: "\n"))
        }
    }

    /// Checks that aren't clean: tagged-but-unpublished is in the step itself,
    /// so this counts publishes that don't match tags or predate the approval.
    private var flagged: Int {
        (step?.checklist ?? []).filter { $0.state == "extra" || $0.state == "stale" }.count
    }

    private func symbol(_ tone: String) -> String {
        switch tone {
        case "action": "arrow.right.circle.fill"
        case "warning": "exclamationmark.circle.fill"
        case "done": "checkmark.circle.fill"
        case "blocked": "pause.circle.fill"
        case "manual": "checkmark.circle.fill"
        case "optional": "arrow.right.circle"
        default: "ellipsis.circle.fill"
        }
    }

    private func color(_ tone: String) -> Color {
        switch tone {
        case "action": .accentColor
        case "optional": .accentColor.opacity(0.75)
        case "warning": .red
        case "done": .green
        default: .secondary
        }
    }
}

/// An empty list (Revisions often is): what that means, and the next list with work.
struct EmptyListView: View {
    @Environment(DashboardStore.self) private var store
    let section: PageSection

    var body: some View {
        let qc = store.displaySections.first { $0.id == "approvals" }?.items
            .filter { ["send_qc", "publish_caches"].contains(store.shownStep(for: $0)?.code ?? "") }.count ?? 0
        let ready = store.displaySections.first { $0.id == "ready" }?.items.filter { $0.nextStep?.code == "start" }.count ?? 0
        ContentUnavailableView {
            Label("No \(section.title.lowercased()) right now", systemImage: "checkmark.circle")
        } description: {
            Text(section.id == "revisions" ? "Everything you had notes on is with review." : "Nothing here needs you.")
        } actions: {
            if section.id != "approvals", qc > 0 {
                Button("\(qc) shot\(qc == 1 ? "" : "s") in Approvals need\(qc == 1 ? "s" : "") a QC render") {
                    ListID.show("approvals")
                }
            } else if section.id != "ready", ready > 0 {
                Button("\(ready) shot\(ready == 1 ? "" : "s") ready to start") { ListID.show("ready") }
            }
        }
    }
}

/// Header colors: overdue date buckets red, today/tomorrow orange, approval
/// groups by meaning, other top-level groups blue, nested groups a light gray.
enum GroupStyle {
    static let pastBuckets: Set<String> = ["Overdue", "Earlier", "Last Few Months", "Last Few Weeks", "Last Week",
                                           "Earlier This Week", "Yesterday"]

    static func color(for row: FlatRow) -> Color {
        if let meaning = ApprovalMeaning.forStatus(row.groupCode) { return meaning.isFinal ? .green : .orange }
        let label = row.groupLabel ?? ""
        if row.groupCode == "pinned" { return .orange }  // your pins
        if pastBuckets.contains(label) { return .red }
        if label == "Today" || label == "Tomorrow" { return .orange }
        if label.hasPrefix("No ") || row.depth > 0 { return .gray }
        return .accentColor
    }

    /// A band only on top-level groups that need attention (overdue, today, your pins,
    /// approvals); the rest, and every nested group, are plain labels (UI audit,
    /// 2026-10-16: 13 header lines for 8 rows in Ready).
    static func tint(for row: FlatRow) -> Color { .clear }
}

/// Compact marker for the asset's tracking-only FXShading task; the full
/// status is in the tooltip and the Details panel.
struct ShadingChip: View {
    @Environment(DashboardStore.self) private var store
    let loaded: ShadingTask

    init(shading: ShadingTask) { loaded = shading }

    /// Shows a status changed in this app before the lists refresh.
    private var shading: ShadingTask {
        let shown = store.shownStatus("Task", loaded.id, code: loaded.status, name: loaded.statusName)
        return ShadingTask(id: loaded.id, status: shown.code, statusName: shown.name)
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: shading.isDone ? "checkmark.circle.fill" : "hand.tap")
            Text("Shd")
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .overlay(Capsule().stroke(.secondary.opacity(0.5), lineWidth: 0.5))
        .foregroundStyle(shading.isDone ? Color.green : .secondary)
        .help("FXShading: \(shading.statusName ?? shading.status ?? "") (tracking only; flip it by hand when the FX asset is done)")
    }
}

/// Show/hide toggles for a list's columns (header right-click and toolbar menu).
struct ColumnMenuItems: View {
    @Environment(DashboardStore.self) private var store
    let section: PageSection

    var body: some View {
        let uniform = SectionTable.uniformColumns(in: section)
        ForEach(SectionTable.columnChoices(for: section), id: \.id) { choice in
            if uniform.contains(choice.id) {
                Text(choice.id == "episode" && (section.grouping.contains("episode") || section.grouping == "pendingSource")
                     ? "\(choice.title) (shown as groups)" : "\(choice.title) (same on every row)")
            } else {
            Toggle(choice.title, isOn: Binding(
                get: { !store.gridLayout(for: section.id).hidden.contains(choice.id) },
                set: { show in
                    var layout = store.gridLayout(for: section.id)
                    if show { layout.hidden.remove(choice.id) } else { layout.hidden.insert(choice.id) }
                    store.setGridLayout(layout, for: section.id)
                }))
            }
        }
        Divider()
        Button("Reset Columns") { store.setGridLayout(GridLayout(), for: section.id) }
        Divider()
        Text("Drag a header onto another to reorder; drag its edge to resize")
    }
}

struct StatusPill: View {
    let code: String?
    let name: String?

    /// Pending Review: plain yellow text is unreadable on a light background, so
    /// use a deep amber in light mode and yellow only in dark mode.
    static let amber = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .systemYellow
            : NSColor(red: 0.60, green: 0.38, blue: 0.0, alpha: 1)
    })

    var body: some View {
        Text(name ?? code ?? "")
            .font(Typo.pill)
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color { Self.color(for: code) }

    static func color(for code: String?) -> Color {
        switch code {
        case "ip": .orange
        case "rdy": .blue
        case "wtg": .gray
        case "revs", "cl-ret", "techkb", "dr-ret": .red
        case "ptech", "hld": .purple
        case "prew": Self.amber
        case "dpr": .green
        case "adapr": .orange
        case "sapr", "epapr", "capr", "tecapr", "fin": .mint
        default: .secondary
        }
    }
}

/// Due date, with WIP due and bid underneath.
struct ScheduleCell: View {
    let item: Item?

    var body: some View {
        // Three lines: due, WIP due, bid.
        VStack(alignment: .leading, spacing: 1) {
            DateCell(date: item?.dueDate, warnIfPast: true).font(Typo.due)
            if let wip = item?.wipDueDate {
                Text("WIP \(wip.formatted(.dateTime.month(.abbreviated).day()))")
                    .font(Typo.small).foregroundStyle(.tertiary)
            }
            if let bid = item?.bidDays {
                Text("\(bid.formatted(.number.precision(.fractionLength(0...2)))) d bid")
                    .font(Typo.small).foregroundStyle(.tertiary).monospacedDigit()
            }
        }
        .lineLimit(1)
        .help([item?.dueDate.map { "Due \($0.formatted(date: .abbreviated, time: .omitted))" },
               item?.wipDueDate.map { "WIP due \($0.formatted(date: .abbreviated, time: .omitted))" },
               item?.bidDays.map { "Bid \($0.formatted()) days" }].compactMap { $0 }.joined(separator: "\n"))
    }
}

struct DateCell: View {
    let date: Date?
    let warnIfPast: Bool

    var body: some View {
        if let date {
            let past = warnIfPast && date < Calendar.current.startOfDay(for: Date())
            Text(date, format: .dateTime.month(.abbreviated).day())
                .foregroundStyle(past ? .red : .primary)
                .monospacedDigit()
        } else {
            Text("")
        }
    }
}

import SwiftUI

/// One unified Review hub: every unsubmitted Playblast (Shots & Assets, whether from
/// Run Queue, single-shot Run, Claude round, or manual Houdini) and every recent FX QC
/// Render (Ready to Submit, Rendering on Farm, Failed) in one place, with one-click
/// slimRV playlists, Check Submits → auto-queue Cache & QC, and the shared Details panel.
struct ReviewPlayblastRow: Identifiable {
    let item: Item
    let sectionId: String
    let playblast: WorkPlayblast
    let queueJob: RunJob?
    var id: Int { item.playblastKey ?? item.id }
}

struct ReviewQCRow: Identifiable {
    enum Bucket: Int { case readyToSubmit = 0, rendering = 1, failed = 2 }
    let item: Item
    let sectionId: String
    let render: QCRender
    let version: QCVersion?
    let bucket: Bucket
    var id: Int { item.linkId ?? item.id }
}

extension DashboardStore {
    /// Every unsubmitted workstation playblast across all sections (Shots & Assets),
    /// deduplicated by playblastKey, ordered by cut order then newest first.
    var reviewPlayblasts: [ReviewPlayblastRow] {
        var seenKeys = Set<Int>()
        var rows: [ReviewPlayblastRow] = []
        let queueByShot = Dictionary(runQueue.map { ($0.shotId, $0) }, uniquingKeysWith: { a, _ in a })
        for section in displaySections {
            for item in section.items where item.entityKind == "Task" && item.lookup == nil {
                guard let key = item.playblastKey,
                      let pb = workPlayblasts[key],
                      !isSubmitted(pb, for: item),
                      !isDismissed(pb),
                      seenKeys.insert(key).inserted else { continue }
                let job = item.linkType == "Shot" ? item.linkId.flatMap { queueByShot[$0] } : nil
                rows.append(ReviewPlayblastRow(item: item, sectionId: section.id, playblast: pb, queueJob: job))
            }
        }
        return rows.sorted { a, b in
            let ca = a.item.cutOrder ?? .max
            let cb = b.item.cutOrder ?? .max
            if ca != cb { return ca < cb }
            let da = a.playblast.madeAt ?? .distantPast
            let db = b.playblast.madeAt ?? .distantPast
            if da != db { return da > db }
            return (a.item.linkName ?? a.item.title ?? "") < (b.item.linkName ?? b.item.title ?? "")
        }
    }

    /// Every actionable FX QC render from the latest farm check: Ready to Submit,
    /// Rendering on Farm, or Failed / Unpublished. Deduplicated by Shot ID.
    var reviewQCRenders: [ReviewQCRow] {
        var seenShots = Set<Int>()
        var rows: [ReviewQCRow] = []
        let qcKickbacks: Set<String> = ["revs", "techkb", "dr-ret", "cl-ret", "cbb"]
        for section in displaySections {
            for item in section.items where item.linkType == "Shot" && item.lookup == nil {
                guard let shotId = item.linkId,
                      let render = qcRenders[item.id],
                      seenShots.insert(shotId).inserted else { continue }
                // Ignore farm jobs that predate ShotGrid's already-recorded QC version.
                if let qcAt = item.nextStep?.qcAt.flatMap(DateParsing.timestamp),
                   render.spooled.map({ $0 <= qcAt }) ?? true {
                    continue
                }
                let version = qcVersions[item.id]
                let phase = render.phase ?? render.status
                let bucket: ReviewQCRow.Bucket?
                if qcAwaitingSubmit(item) != nil {
                    bucket = .readyToSubmit
                } else if ["scene", "queued", "rendering", "publishing", "paused"].contains(phase) {
                    bucket = .rendering
                } else if phase == "error" || (phase == "done" && render.publish == "none") {
                    bucket = .failed
                } else if let st = version?.status, qcKickbacks.contains(st) {
                    bucket = .failed
                } else {
                    bucket = nil
                }
                if let bucket {
                    rows.append(ReviewQCRow(item: item, sectionId: section.id, render: render, version: version, bucket: bucket))
                }
            }
        }
        return rows.sorted { a, b in
            if a.bucket.rawValue != b.bucket.rawValue { return a.bucket.rawValue < b.bucket.rawValue }
            let ca = a.item.cutOrder ?? .max
            let cb = b.item.cutOrder ?? .max
            if ca != cb { return ca < cb }
            return (a.item.linkName ?? a.item.title ?? "") < (b.item.linkName ?? b.item.title ?? "")
        }
    }

    /// Live badge count for the top-bar Review pill: unsubmitted playblasts + QC renders ready/failed.
    var reviewBadgeCount: Int {
        reviewPlayblasts.count + reviewQCRenders.filter { $0.bucket == .readyToSubmit || $0.bucket == .failed }.count
    }

    /// Refreshes both playblasts (and auto-promotes submitted RunQueue shots) and QC renders on the farm.
    func refreshReview(connection: String = DashboardStore.houdiniConnection) async {
        guard !Demo.enabled else {
            await loadPlayblasts()
            notice = Notice(text: "Demo mode: review refreshed")
            return
        }
        if let offline = houdiniOffline(connection) {
            notice = Notice(text: offline, isError: true)
            return
        }
        notice = Notice(text: "Refreshing playblasts and QC renders…", isProgress: true)
        await loadPlayblasts()
        if !queuedPlayblastsReady.isEmpty {
            await checkSubmittedPlayblasts(connection: connection, silentIfNone: true, reload: false)
        }
        _ = await checkQCRenders(connection)
        let pbCount = reviewPlayblasts.count
        let qcReady = reviewQCRenders.filter { $0.bucket == .readyToSubmit }.count
        if notice?.isError != true {
            notice = Notice(text: "Review updated · \(pbCount) playblast\(pbCount == 1 ? "" : "s"), \(qcReady) QC ready")
        }
    }

    /// Opens the given (or all unsubmitted) playblasts in one slimRV playlist (Shots & Assets).
    func openAllReviewPlayblasts(rows customRows: [ReviewPlayblastRow]? = nil,
                                 connection: String = DashboardStore.houdiniConnection) async {
        let rows = customRows ?? reviewPlayblasts
        guard !rows.isEmpty else {
            notice = Notice(text: "No unsubmitted playblasts to open")
            return
        }
        guard !Demo.enabled else {
            let now = Date()
            for r in rows {
                if let key = r.item.playblastKey {
                    workPlayblasts[key]?.seen = max(now, workPlayblasts[key]?.madeAt ?? .distantPast)
                }
            }
            notice = Notice(text: "Demo mode: \(rows.count) playblasts marked seen")
            return
        }
        if let offline = houdiniOffline(connection) {
            notice = Notice(text: offline, isError: true)
            return
        }
        guard !houdiniBusy else { return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let entries: [[String: Any]] = rows.compactMap { row in
            guard let id = row.item.linkId else { return nil }
            return ["shotgrid_id": id,
                    "folder": row.playblast.folder,
                    "entity_type": row.item.linkType == "Asset" ? "Asset" : "Shot"]
        }
        guard !entries.isEmpty else { return }
        let title = "Playblast Review (\(entries.count))"
        notice = Notice(text: "Opening \(entries.count) playblast\(entries.count == 1 ? "" : "s") in slimRV…", isProgress: true)
        Metrics.shared.click("review_hub_open_playblasts", ["count": entries.count])
        do {
            let result = try await callHoudini(connection, "open_playblasts", ["entries": entries, "name": title])
            let now = Date()
            let openedFolders = Set(result["folders"] as? [String] ?? [])
            for row in rows {
                if openedFolders.isEmpty || openedFolders.contains(row.playblast.folder),
                   let key = row.item.playblastKey {
                    workPlayblasts[key]?.seen = max(now, workPlayblasts[key]?.madeAt ?? .distantPast)
                }
            }
            if !queuedPlayblastsReady.isEmpty {
                startSubmitPolling(connection: connection)
            }
            let skipped = (result["skipped"] as? [[String: Any]] ?? []).count
            let openedCount = openedFolders.isEmpty ? entries.count : openedFolders.count
            notice = Notice(text: "Opened \(openedCount) playblast\(openedCount == 1 ? "" : "s") in slimRV"
                            + (skipped > 0 ? " (\(skipped) skipped)" : "")
                            + " — submit approved ones from slimRV")
        } catch {
            notice = Notice(text: "slimRV didn't open: \(error.localizedDescription)", isError: true)
        }
    }

    /// Opens the given (or all) Ready-to-Submit QC renders in one RV playlist (checks ShotGrid first).
    func openAllReviewQCRenders(rows customRows: [ReviewQCRow]? = nil,
                                connection: String = DashboardStore.houdiniConnection) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: workstation wasn't touched"); return }
        guard !houdiniBusy else { return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let shotgrid = await checkQCRenders(connection)
        let allowedIDs = customRows.map { Set($0.compactMap(\.item.linkId)) }
        let ready = reviewQCRenders.filter { row in
            row.bucket == .readyToSubmit && (allowedIDs == nil || row.item.linkId.map { allowedIDs!.contains($0) } == true)
        }
        guard !ready.isEmpty else {
            notice = Notice(text: "No QC renders waiting to be submitted")
            return
        }
        let ids = ready.compactMap(\.item.linkId)
        Metrics.shared.click("review_hub_open_qc", ["count": ids.count])
        do {
            let result = try await callHoudini(connection, "qc_queue_open",
                                               ["shotgrid_ids": ids, "shotgrid": shotgrid, "review": true, "window": false])
            let opened = (result["shots"] as? [String: Any] ?? [:]).values.filter { $0 as? String == "opened" }.count
            switch result["review"] as? String {
            case "opened", "partial":
                notice = Notice(text: "\(opened) QC render\(opened == 1 ? "" : "s") opening in RV: Studio → Submit Dailies (Playlist)…")
            default:
                notice = Notice(text: "RV didn't open the QC renders: \(result["error"] as? String ?? "unknown")", isError: true)
            }
        } catch {
            notice = Notice(text: "QC playlist not opened: \(error.localizedDescription)", isError: true)
        }
    }
}

struct ReviewView: View, Equatable {
    static func == (a: Self, b: Self) -> Bool { a.isActive == b.isActive }

    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    @AppStorage("detailsPanelWidth") private var detailWidth: Double = 300
    let isActive: Bool

    @State private var selectedItemId: Int?
    @State private var hoveredPlayblastId: Int?
    @State private var hoveredQCId: Int?
    @State private var refreshing = false
    /// Active ShotGrid status code filter (e.g. "dpr", "ip", "revs"), or nil for All.
    @State private var statusFilter: String? = nil

    private struct StatusOption: Identifiable {
        let code: String
        let name: String
        let count: Int
        var id: String { code }
    }

    private var allPlayblasts: [ReviewPlayblastRow] { store.reviewPlayblasts }
    private var allQCRows: [ReviewQCRow] { store.reviewQCRenders }

    private var statusOptions: [StatusOption] {
        var counts: [String: (name: String, count: Int)] = [:]
        var seen = Set<String>()
        for row in allPlayblasts {
            let code = row.item.status ?? ""
            guard !code.isEmpty, seen.insert("pb:\(row.id)").inserted else { continue }
            let name = row.item.statusName ?? code
            counts[code] = (name, (counts[code]?.count ?? 0) + 1)
        }
        for row in allQCRows {
            let code = row.item.status ?? ""
            guard !code.isEmpty, seen.insert("qc:\(row.id)").inserted else { continue }
            let name = row.item.statusName ?? code
            counts[code] = (name, (counts[code]?.count ?? 0) + 1)
        }
        if let active = statusFilter, counts[active] == nil {
            counts[active] = (active, 0)
        }
        return counts.map { StatusOption(code: $0.key, name: $0.value.name, count: $0.value.count) }
            .sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    private var playblasts: [ReviewPlayblastRow] {
        guard let code = statusFilter else { return allPlayblasts }
        return allPlayblasts.filter { $0.item.status == code }
    }

    private var qcRows: [ReviewQCRow] {
        guard let code = statusFilter else { return allQCRows }
        return allQCRows.filter { $0.item.status == code }
    }

    private var qcReady: [ReviewQCRow] { qcRows.filter { $0.bucket == .readyToSubmit } }
    private var qcRendering: [ReviewQCRow] { qcRows.filter { $0.bucket == .rendering } }
    private var qcFailed: [ReviewQCRow] { qcRows.filter { $0.bucket == .failed } }

    private var showPlayblastsSection: Bool {
        statusFilter == nil || !playblasts.isEmpty
    }

    private var showQCSection: Bool {
        statusFilter == nil || !qcRows.isEmpty
    }

    private var selectedItem: Item? {
        if let id = selectedItemId {
            if let match = playblasts.first(where: { $0.item.id == id })?.item { return match }
            if let match = qcRows.first(where: { $0.item.id == id })?.item { return match }
            if let match = store.displaySections.lazy.flatMap(\.items).first(where: { $0.id == id }) { return match }
        }
        return playblasts.first?.item ?? qcReady.first?.item ?? qcRows.first?.item
    }

    private var headerSummary: String {
        var parts: [String] = []
        if !allPlayblasts.isEmpty {
            parts.append("\(allPlayblasts.count) playblast\(allPlayblasts.count == 1 ? "" : "s")")
        }
        let readyCount = allQCRows.filter { $0.bucket == .readyToSubmit }.count
        let renderingCount = allQCRows.filter { $0.bucket == .rendering }.count
        let failedCount = allQCRows.filter { $0.bucket == .failed }.count
        if readyCount > 0 { parts.append("\(readyCount) QC ready") }
        if renderingCount > 0 { parts.append("\(renderingCount) rendering") }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        if parts.isEmpty {
            return store.qcRendersChecked == nil ? "No unsubmitted playblasts · Farm not checked yet" : "All caught up"
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                if filterBarVisible {
                    filterBar
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if showPlayblastsSection { playblastsSection }
                        if showQCSection { qcSection }
                    }
                    .padding(20)
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))

            if store.showDetails {
                PanelDivider(width: $detailWidth)
                Group {
                    if let item = selectedItem {
                        NotesPanel(item: item)
                    } else {
                        ContentUnavailableView("Select a shot", systemImage: "film.stack",
                                               description: Text("Notes, timeline, caches and Run tools appear here."))
                    }
                }
                .frame(width: detailWidth)
                .frame(maxHeight: .infinity)
                .background(PanelStyle.panel)
                .clipped()
            }
        }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            if store.workPlayblasts.isEmpty {
                Task { await store.loadPlayblasts() }
            }
            if store.qcRendersChecked == nil && !refreshing && store.houdiniBlocked(connection) == nil {
                refreshing = true
                Task {
                    _ = await store.checkQCRenders(connection)
                    refreshing = false
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ListHeader(title: "Review", summary: headerSummary)
            Spacer()
            if let checked = store.qcRendersChecked {
                Text("Updated \(checked.formatted(date: .omitted, time: .shortened))")
                    .font(Typo.small)
                    .foregroundStyle(.tertiary)
            }
            Button {
                guard !refreshing else { return }
                refreshing = true
                Task {
                    await store.refreshReview(connection: connection)
                    refreshing = false
                }
            } label: {
                if refreshing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking…")
                    }
                } else {
                    Label("Refresh All", systemImage: "arrow.clockwise")
                }
            }
            .glassButton()
            .controlSize(.small)
            .disabled(refreshing || store.houdiniBlocked(connection) != nil)
            .help("Refresh workstation playblasts, promote submitted Run Queue shots, and check FX QC renders on Tractor & ShotGrid")
        }
        .padding(.trailing, 16)
    }

    private var filterBarVisible: Bool {
        statusOptions.count > 1 || statusFilter != nil
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.snappy(duration: 0.18)) { statusFilter = nil }
                } label: {
                    FilterChip(text: "All \(allPlayblasts.count + allQCRows.count)",
                               color: .secondary,
                               on: statusFilter == nil)
                }
                .buttonStyle(.plain)

                ForEach(statusOptions) { option in
                    let on = statusFilter == option.code
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { statusFilter = on ? nil : option.code }
                    } label: {
                        FilterChip(text: "\(option.name) \(option.count)",
                                   color: StatusPill.color(for: option.code),
                                   on: on)
                    }
                    .buttonStyle(.plain)
                    .help(on ? "Show all shot statuses" : "Filter to \(option.name)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
    }

    // MARK: - Section 1: Playblasts

    private var playblastsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("Playblasts")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !playblasts.isEmpty {
                    Text("\(playblasts.count)")
                        .font(Typo.small.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Spacer()
                if !playblasts.isEmpty {
                    Button {
                        Task {
                            store.notice = Notice(text: "Checking Tractor & ShotGrid for submitted playblasts…", isProgress: true)
                            await store.loadPlayblasts()
                            if !store.queuedPlayblastsReady.isEmpty {
                                await store.checkSubmittedPlayblasts(connection: connection, silentIfNone: false, reload: false)
                            } else {
                                let count = store.reviewPlayblasts.count
                                store.notice = Notice(text: count == 0 ? "All playblasts submitted" : "\(count) playblast\(count == 1 ? "" : "s") still unsubmitted")
                            }
                        }
                    } label: {
                        Text("Check Submits")
                            .font(Typo.detail.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.houdiniBlocked(connection) != nil)
                    .help("Re-check Tractor & ShotGrid for submitted playblasts (auto-queues Cache & QC for Run Queue shots)")
                    .padding(.trailing, 4)

                    Button {
                        Task { await store.openAllReviewPlayblasts(rows: playblasts, connection: connection) }
                    } label: {
                        Label("Review \(playblasts.count) in slimRV", systemImage: "play.rectangle.on.rectangle.fill")
                    }
                    .glassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(store.houdiniBlocked(connection) != nil)
                    .help("Open all unsubmitted playblasts in one slimRV playlist")
                }
            }
            .padding(.horizontal, 2)

            if playblasts.isEmpty {
                emptyCard(icon: "checkmark.circle", text: "No unsubmitted playblasts on the workstation")
            } else {
                groupedList {
                    ForEach(Array(playblasts.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Divider().padding(.leading, 88)
                        }
                        playblastRow(row)
                    }
                }
            }
        }
    }

    private func playblastRow(_ row: ReviewPlayblastRow) -> some View {
        let isSelected = selectedItem?.id == row.item.id
        let isHovered = hoveredPlayblastId == row.id
        let pb = row.playblast
        let range = pb.first.flatMap { f in pb.last.map { "f\(f)–\($0)" } }
        let meta = [pb.version.isEmpty ? nil : pb.version,
                    pb.frames > 0 ? "\(pb.frames)f" : nil,
                    range,
                    pb.madeAt.map { $0.formatted(.relative(presentation: .named)) }]
            .compactMap { $0 }.joined(separator: " · ")

        return HStack(spacing: 12) {
            Thumbnail(url: row.item.thumb.map { store.root.appendingPathComponent($0) },
                      width: 64, radius: 5,
                      filmstrip: row.item.filmstrip.map { store.root.appendingPathComponent($0) })

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.item.shortTitle)
                        .font(.callout.weight(.semibold))
                    if row.item.status != nil {
                        StatusPill(code: row.item.status, name: row.item.statusName)
                    } else {
                        sectionBadge(row.sectionId)
                    }
                    if row.item.linkType == "Asset" {
                        tagBadge("Asset", color: .teal)
                    }
                    if let job = row.queueJob {
                        tagBadge(job.phase == .claude ? "Claude Queue" : "Run Queue", color: job.phase == .claude ? .purple : .blue)
                    } else if store.revisionRounds[row.item.id] != nil {
                        tagBadge("Claude", color: .purple)
                    }
                    seenDot(pb.isSeen)
                }
                Text(meta)
                    .font(Typo.detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if pb.isSeen {
                    Button {
                        Task { await store.submitPlayblast(row.item, connection: connection) }
                    } label: {
                        Label("Submit…", systemImage: "paperplane")
                    }
                    .glassButton()
                    .controlSize(.small)
                    .disabled(store.houdiniBlocked(connection) != nil)
                    .help("Open Submit Daily in Houdini for \(pb.version)")
                } else {
                    Button {
                        Task { await store.openPlayblast(row.item, connection: connection) }
                    } label: {
                        Label("Open", systemImage: "play.fill")
                    }
                    .glassButton()
                    .controlSize(.small)
                    .disabled(store.houdiniBlocked(connection) != nil)
                    .help("Open \(pb.version) in slimRV")
                }

                Menu {
                    if pb.isSeen {
                        Button("Open in slimRV", systemImage: "play.fill") {
                            Task { await store.openPlayblast(row.item, connection: connection) }
                        }
                    } else {
                        Button("Submit Daily…", systemImage: "paperplane") {
                            Task { await store.submitPlayblast(row.item, connection: connection) }
                        }
                    }
                    Button("Direct with Claude", systemImage: "sparkles") {
                        selectedItemId = row.item.id
                        store.showDetails = true
                        DetailsTab.show(.run)
                    }
                    Button("Go to \(row.sectionId == "ready" ? "Ready" : row.sectionId.capitalized)", systemImage: "arrow.up.right.square") {
                        jumpToItem(row.item, sectionId: row.sectionId)
                    }
                    Divider()
                    Button("Dismiss", systemImage: "xmark", role: .destructive) {
                        store.dismissPlayblast(pb, item: row.item)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24)
                .opacity(isHovered || isSelected ? 1 : 0.45)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(rowBackground(selected: isSelected, hovered: isHovered))
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Color.accentColor).frame(width: 2.5)
            }
        }
        .contentShape(Rectangle())
        .onHover { hoveredPlayblastId = $0 ? row.id : (hoveredPlayblastId == row.id ? nil : hoveredPlayblastId) }
        .onTapGesture { selectedItemId = row.item.id }
    }

    // MARK: - Section 2: QC Renders & Farm

    private var qcSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("QC Renders & Farm")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !qcRows.isEmpty {
                    Text("\(qcRows.count)")
                        .font(Typo.small.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Spacer()
                Button {
                    guard !refreshing else { return }
                    refreshing = true
                    Task {
                        _ = await store.checkQCRenders(connection)
                        let ready = store.reviewQCRenders.filter { $0.bucket == .readyToSubmit }.count
                        let active = store.reviewQCRenders.filter { $0.bucket == .rendering }.count
                        if store.notice?.isError != true {
                            store.notice = Notice(text: "Farm checked · \(ready) QC ready" + (active > 0 ? ", \(active) rendering" : ""))
                        }
                        refreshing = false
                    }
                } label: {
                    if refreshing {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Checking…")
                                .font(Typo.detail.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Label(store.qcRendersChecked == nil ? "Check Farm" : "Refresh Farm", systemImage: "arrow.clockwise")
                            .font(Typo.detail.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .disabled(refreshing || store.houdiniBlocked(connection) != nil)
                .help("Check Tractor & ShotGrid for FX QC renders")
                .padding(.trailing, qcReady.isEmpty ? 0 : 4)

                if !qcReady.isEmpty {
                    Button {
                        Task { await store.openAllReviewQCRenders(rows: qcReady, connection: connection) }
                    } label: {
                        Label("Review \(qcReady.count) QC in RV", systemImage: "play.rectangle.fill")
                    }
                    .glassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(store.houdiniBlocked(connection) != nil)
                    .help("Open all ready QC renders in one RV playlist (Studio → Submit Dailies)")
                }
            }
            .padding(.horizontal, 2)

            if store.qcRendersChecked == nil && qcRows.isEmpty {
                emptyCard(icon: "server.rack", text: "Farm QC status hasn't been checked yet — click Check Farm above")
            } else if qcRows.isEmpty {
                emptyCard(icon: "checkmark.circle", text: "No active, failed, or unsubmitted FX QC renders on the farm")
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    if !qcReady.isEmpty {
                        qcGroup("Ready to Submit", rows: qcReady, color: .green)
                    }
                    if !qcRendering.isEmpty {
                        qcGroup("Rendering on Farm", rows: qcRendering, color: .purple)
                    }
                    if !qcFailed.isEmpty {
                        qcGroup("Needs Attention", rows: qcFailed, color: .red)
                    }
                }
            }
        }
    }

    private func qcGroup(_ title: String, rows: [ReviewQCRow], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(title).font(Typo.detail.weight(.semibold)).foregroundStyle(.secondary)
                Text("\(rows.count)").font(Typo.small.monospacedDigit()).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 2)

            groupedList {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        Divider().padding(.leading, 88)
                    }
                    qcRow(row)
                }
            }
        }
    }

    private func qcRow(_ row: ReviewQCRow) -> some View {
        let isSelected = selectedItem?.id == row.item.id
        let isHovered = hoveredQCId == row.id
        let r = row.render

        return HStack(spacing: 12) {
            Thumbnail(url: row.item.thumb.map { store.root.appendingPathComponent($0) },
                      width: 64, radius: 5,
                      filmstrip: row.item.filmstrip.map { store.root.appendingPathComponent($0) })

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.item.shortTitle).font(.callout.weight(.semibold))
                    if row.item.status != nil {
                        StatusPill(code: row.item.status, name: row.item.statusName)
                    } else {
                        sectionBadge(row.sectionId)
                    }
                    if let ver = r.publishedVersion {
                        tagBadge("qcrender \(ver)", color: .green)
                    }
                    Text("Job \(r.jid)")
                        .font(Typo.small.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                switch row.bucket {
                case .readyToSubmit:
                    Text("Rendered & published on the farm — ready to review in RV")
                        .font(Typo.detail).foregroundStyle(.secondary).lineLimit(1)
                case .rendering:
                    HStack(spacing: 8) {
                        let phaseLabel = (r.phase ?? r.status).capitalized
                        let frames = r.framesTotal > 0 ? "\(r.framesDone)/\(r.framesTotal) frames" : phaseLabel
                        let eta = r.etaSeconds.map { " · ~\(SceneCachesPanel.duration($0)) left" } ?? ""
                        Text("\(frames)\(eta)")
                            .font(Typo.detail.monospacedDigit())
                            .foregroundStyle(.purple)
                        if let pct = r.percent {
                            let clamped = min(max(pct, 0), 100)
                            ProgressView(value: clamped, total: 100)
                                .frame(width: 90)
                                .tint(.purple)
                            Text("\(Int(clamped))%")
                                .font(Typo.small.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                case .failed:
                    let errCount = max(r.errors, r.errored.count)
                    let reason: String = if let ver = row.version {
                        "Kicked back: \(ver.code) (\(ver.statusName ?? ver.status ?? ""))"
                    } else if r.publish == "none" {
                        "Rendered without Publish enabled in QC window"
                    } else if errCount > 0 {
                        "\(errCount) failed task\(errCount == 1 ? "" : "s")" + (r.errored.first.map { " · \($0.title)" } ?? "")
                    } else {
                        "QC render failed"
                    }
                    Text(reason)
                        .font(Typo.detail).foregroundStyle(.red).lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                switch row.bucket {
                case .readyToSubmit:
                    Button {
                        Task { await store.openQCQueue(row.item, connection: connection) }
                    } label: {
                        Label("Open in RV", systemImage: "play.rectangle")
                    }
                    .glassButton()
                    .controlSize(.small)
                    .disabled(store.houdiniBlocked(connection) != nil)
                case .failed:
                    Button {
                        Task { await store.perform(.openQC, on: row.item, connection: connection) }
                    } label: {
                        Label("QC Window", systemImage: "film.stack")
                    }
                    .glassButton()
                    .controlSize(.small)
                    .disabled(store.houdiniBlocked(connection) != nil)
                case .rendering:
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(rowBackground(selected: isSelected, hovered: isHovered))
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Color.accentColor).frame(width: 2.5)
            }
        }
        .contentShape(Rectangle())
        .onHover { hoveredQCId = $0 ? row.id : (hoveredQCId == row.id ? nil : hoveredQCId) }
        .onTapGesture { selectedItemId = row.item.id }
    }

    // MARK: - Small UI helpers

    private func groupedList<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(PanelStyle.card)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private func rowBackground(selected: Bool, hovered: Bool) -> Color {
        if selected { return Color.accentColor.opacity(0.09) }
        if hovered { return Color.primary.opacity(0.035) }
        return .clear
    }

    private func emptyCard(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PanelStyle.card.opacity(0.6)))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func sectionBadge(_ id: String) -> some View {
        let label = id == "ready" ? "Ready" : id.capitalized
        return tagBadge(label, color: .secondary)
    }

    private func tagBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(Typo.small.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.10)))
    }

    private func seenDot(_ seen: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(seen ? Color.green : Color.accentColor).frame(width: 5.5, height: 5.5)
            Text(seen ? "Seen" : "Unseen")
                .font(Typo.small)
                .foregroundStyle(seen ? Color.green : .secondary)
        }
    }

    private func jumpToItem(_ item: Item, sectionId: String) {
        if !store.reveal(item, in: sectionId) {
            ListID.show(sectionId)
        }
    }
}

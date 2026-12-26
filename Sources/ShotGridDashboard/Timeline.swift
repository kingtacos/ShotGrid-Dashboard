import SwiftUI

/// Everything that happened on a shot or asset, newest first (sgdata --timeline).
struct TimelineEvent: Codable, Identifiable, Hashable {
    let kind: String  // version, note, reply, status, publish
    let when: String?
    let who: String?
    let title: String
    let detail: String?
    var statusFrom: String?
    var statusTo: String?
    var versionId: Int?
    var noteId: Int?
    /// For status changes: "Task" or "Version".
    var on: String?

    /// What the timeline filter calls it: status changes split by task (step) and version.
    var filterKind: String {
        switch kind {
        case "status": on == "Version" ? "versionStatus" : "stepStatus"
        case "reply": "note"
        default: kind
        }
    }

    var id: String { "\(kind)|\(when ?? "")|\(title)|\(detail ?? "")" }
    var date: Date? { when.flatMap(DateParsing.timestamp) }
}

struct ShotTimeline: Codable {
    let events: [TimelineEvent]
    var tasks: [ShotTask]?
}

/// One of the shot's tasks (sgdata --timeline "tasks"), for Step Status.
struct ShotTask: Codable, Identifiable, Hashable {
    let id: Int
    let name: String?
    let step: String?
    let status: String?
    let statusName: String?
    let assignees: [String]
    let due: String?

    var dueDate: Date? { due.flatMap(DateParsing.day) }
}

extension DashboardStore {
    /// The history saved on disk, for the folded section's summary. No ShotGrid call.
    func savedTimeline(_ type: String, _ id: Int) {
        let key = "\(type)/\(id)"
        guard timelines[key] == nil, !Demo.enabled else { return }
        let saved = root.appendingPathComponent("cache/timelines/\(type)_\(id).json")
        Task {
            let decoded: ShotTimeline? = await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: saved) else { return nil }
                return try? JSONDecoder().decode(ShotTimeline.self, from: data)
            }.value
            if let decoded, timelines[key] == nil {
                timelines[key] = (.distantPast, decoded.events, decoded.tasks ?? [])
            }
        }
    }

    /// Fetched when the timeline is opened (one call per shot, reused for 10 minutes).
    /// Warm start: the last fetch is kept on disk (cache/timelines) and shows at
    /// once while the fresh one loads behind it.
    func loadTimeline(_ type: String, _ id: Int, force: Bool = false) async {
        let key = "\(type)/\(id)"
        if !force, let hit = timelines[key], Date().timeIntervalSince(hit.fetched) < 600 { return }
        let saved = root.appendingPathComponent("cache/timelines/\(type)_\(id).json")
        if timelines[key] == nil, !Demo.enabled {
            let decoded: ShotTimeline? = await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: saved) else { return nil }
                return try? JSONDecoder().decode(ShotTimeline.self, from: data)
            }.value
            if let decoded, timelines[key] == nil {
                timelines[key] = (.distantPast, decoded.events, decoded.tasks ?? [])  // stale: fetched again below
            }
        }
        if Demo.enabled {  // made-up history from the demo data
            let item = displaySections.flatMap(\.items).first { $0.linkType == type && $0.linkId == id }
                ?? lookup.flatMap { $0.linkType == type && $0.linkId == id ? $0 : nil }
            var events = (item?.notes ?? []).map {
                TimelineEvent(kind: "note", when: $0.created, who: $0.author, title: $0.content, detail: $0.department)
            }
            events.append(TimelineEvent(kind: "status", when: item?.created ?? "2026-10-08T10:00:00+00:00", who: "Riley Park",
                                        title: "Pending Review → Revisions", detail: "fx", statusFrom: "prew", statusTo: "revs", on: "Task"))
            events.append(TimelineEvent(kind: "publish", when: "2026-10-07T10:00:00+00:00", who: "Demo Artist",
                                        title: "Published cache dust_burst_a v002", detail: nil))
            let tasks = [
                ShotTask(id: 1, name: "animation", step: "Animation", status: "fin", statusName: "Final", assignees: ["Morgan Diaz"], due: nil),
                ShotTask(id: item?.id ?? 2, name: "fx", step: "FX", status: item?.status, statusName: item?.statusName, assignees: ["Demo Artist"], due: "2026-10-16"),
                ShotTask(id: 3, name: "layout", step: "Layout", status: "fin", statusName: "Final", assignees: ["Jordan Lee"], due: nil),
                ShotTask(id: 4, name: "lighting", step: "Light", status: "wtg", statusName: "Waiting to Start", assignees: [], due: nil),
                ShotTask(id: 5, name: "comp", step: "Comp", status: "wtg", statusName: "Waiting to Start", assignees: [], due: nil),
                ShotTask(id: 6, name: "animshotqc", step: "Animation", status: "ip", statusName: "In Progress", assignees: ["Morgan Diaz"], due: nil),
                ShotTask(id: 7, name: "lightingfml", step: "Light", status: "sapr", statusName: "Supervisor Approved", assignees: ["Sam Okafor"], due: nil),
                ShotTask(id: 8, name: "shotqc", step: "Shot Finaling", status: "na", statusName: "N/A", assignees: [], due: nil),
                ShotTask(id: 9, name: "shdqc", step: "Shading", status: "na", statusName: "N/A", assignees: [], due: nil),
            ]
            timelines[key] = (Date(), events.sorted { ($0.when ?? "") > ($1.when ?? "") }, tasks)
            return
        }
        do {
            let decoded = try await sg.timeline(entityType: type, entityId: id)
            timelines[key] = (Date(), decoded.events, decoded.tasks ?? [])
            if timelines.count > 80,
               let oldest = timelines.min(by: { $0.value.fetched < $1.value.fetched })?.key {
                timelines.removeValue(forKey: oldest)
            }
            Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let encoded = try? JSONEncoder().encode(decoded) {
                    try? encoded.write(to: saved, options: .atomic)
                }
            }
        } catch {
            log("timeline \(key): \(error.localizedDescription)")
        }
    }
}

/// Details panel, History tab: the shot's history. A sliding selector
/// switches between the timeline, every step's status and the playblasts' statuses.
struct TimelineSection: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    /// "timeline", "steps" or "versions", kept between launches.
    @AppStorage("historyTab") private var tab = "timeline"
    /// Kinds of update hidden from the timeline, kept between launches.
    @AppStorage("timelineHidden") private var hiddenKinds = ""
    /// The viewer's version list for this shot (Version Status); also what the viewer opens with.
    @State private var media: MediaData?
    @State private var mediaKey = ""
    /// Timeline entries shown; "Show more" adds 20.
    @State private var shownCount = 8

    /// Filter pills: label, symbol, and the kind each one covers (TimelineEvent.filterKind).
    private static let filters: [(label: String, symbol: String, kind: String)] = [
        ("Versions", "film", "version"),
        ("Notes", "text.bubble", "note"),
        ("Step Status", "arrow.triangle.2.circlepath", "stepStatus"),
        ("Version Status", "film.stack", "versionStatus"),
        ("Caches", "shippingbox", "publish"),
    ]

    private var hidden: Set<String> { Set(hiddenKinds.split(separator: ",").map(String.init)) }

    var body: some View {
        if let type = item.linkType, let id = item.linkId {
            let key = "\(type)/\(id)"
            VStack(alignment: .leading, spacing: 0) {
                // Compact and centred under the full-width tabs; the filter sits at the right edge.
                GlassSegmented(options: [("timeline", "Timeline"), ("steps", "Steps"), ("versions", "Versions")],
                               selection: $tab, neutral: true)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        if tab == "timeline", let all = store.timelines[key]?.events { filterMenu(all) }
                    }
                switch tab {
                case "steps": stepsView(key)
                case "versions": versionsView(key)
                default: timelineView(key)
                }
            }
            .onChange(of: key) { shownCount = 8 }
            .task(id: key) { await store.loadTimeline(type, id) }
            .task(id: tab == "versions" ? key : "") {
                guard tab == "versions", let target = store.mediaTarget(for: item) else { return }
                if mediaKey != key { media = nil }
                let loaded = try? await store.loadMedia(target)
                guard !Task.isCancelled else { return }
                media = loaded
                mediaKey = key
            }
        }
    }

    /// The panel every view sits in. It scrolls with the Details panel, not on its own.
    private func box<Content: View>(spacing: CGFloat = 10, @ViewBuilder _ content: () -> Content) -> some View {
        LazyVStack(alignment: .leading, spacing: spacing) { content() }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.top, 6)
    }

    @ViewBuilder
    private func timelineView(_ key: String) -> some View {
        if let all = store.timelines[key]?.events {
            let events = all.filter { !hidden.contains($0.filterKind) }
            box {
                if events.isEmpty {
                    Text(all.isEmpty ? "Nothing in the last 120 days" : "Nothing of the kinds shown")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(events.prefix(shownCount)) { event in TimelineRow(event: event) }
                if events.count > shownCount {
                    Button("Show \(min(20, events.count - shownCount)) more") { shownCount += 20 }
                        .buttonStyle(.link).font(.caption)
                }
            }
        } else {
            box { HistorySkeleton(tab: "timeline") }
        }
    }

    /// Pipeline order of steps, so the list reads top to bottom like the shot moves.
    private static let stepOrder = ["Editorial", "Layout", "Animation", "FX", "DMP", "Shading", "Light", "Comp", "Shot Finaling"]

    /// Readable names for the studio's task codes.
    private static let taskNames = [
        "fx": "FX", "fxshading": "FX Shading", "dmp": "DMP", "animshotqc": "Anim QC", "shotqc": "Shot QC",
        "shdqc": "Shading QC", "compqc": "Comp QC", "lightingfml": "Lighting Final", "compfml": "Comp Final",
        "subclip": "Subclip", "lay": "Layout",
    ]

    static func taskTitle(_ name: String?) -> String {
        guard let name else { return "Task" }
        return taskNames[name.lowercased()] ?? name.prefix(1).uppercased() + name.dropFirst()
    }

    /// The shot's tasks grouped under their step in pipeline order. Each line: status
    /// dot, task, who; then due and the status pill on the right. Tasks marked N/A or
    /// omitted fold into one line at the bottom. Your task is highlighted.
    @ViewBuilder
    private func stepsView(_ key: String) -> some View {
        if let tasks = store.timelines[key]?.tasks {
            let skipped: Set<String> = ["na", "omt"]
            let active = tasks.filter { !skipped.contains($0.status ?? "") }
            let unneeded = tasks.filter { skipped.contains($0.status ?? "") }
            let steps = active.map { $0.step ?? "Other" }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .sorted { (Self.stepOrder.firstIndex(of: $0) ?? 99) < (Self.stepOrder.firstIndex(of: $1) ?? 99) }
            box(spacing: 3) {
                if tasks.isEmpty { Text("No tasks on this shot").font(.caption).foregroundStyle(.secondary) }
                // Steps in pipeline order, a hairline between them (task names already say the step).
                ForEach(Array(steps.enumerated()), id: \.element) { index, step in
                    VStack(alignment: .leading, spacing: 1) {
                        if index > 0 { Divider().padding(.horizontal, 6).padding(.bottom, 3) }
                        ForEach(active.filter { ($0.step ?? "Other") == step }) { task in stepRow(task) }
                    }
                }
                if !unneeded.isEmpty {
                    Text("Not needed: " + unneeded.map { Self.taskTitle($0.name) }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.tertiary).padding(.leading, 6)
                }
            }
        } else {
            box(spacing: 3) { HistorySkeleton(tab: "steps") }
        }
    }

    private func stepRow(_ task: ShotTask) -> some View {
        let mine = task.id == item.id
        let shown = store.shownStatus("Task", task.id, code: task.status, name: task.statusName)
        return HStack(spacing: 7) {
            Circle().fill(StatusPill.color(for: shown.code)).frame(width: 7, height: 7)
            Text(Self.taskTitle(task.name))
                .font(.callout.weight(mine ? .semibold : .medium))
                .lineLimit(1)
                .layoutPriority(1)
            if let who = task.assignees.first {
                HStack(spacing: 4) {
                    Avatar(name: who, size: 14)
                    Text(who.split(separator: " ").first.map(String.init) ?? who)
                        .font(.caption).foregroundStyle(Person.color(who)).lineLimit(1)
                }
                .help(task.assignees.joined(separator: ", "))
            }
            Spacer(minLength: 4)
            if let due = task.dueDate {
                Text(due.formatted(.dateTime.month(.abbreviated).day()))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            // Click to change it, same menu as the list's status pills.
            StatusPicker(entityType: "Task", entityId: task.id, current: task.status, currentName: task.statusName,
                         label: "\(item.linkName ?? item.shortTitle) · \(Self.taskTitle(task.name))")
                .lineLimit(1)
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(mine ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    /// The shot's playblasts as one card per category: the newest version large
    /// (thumbnail, status, who and when), earlier ones as small chips coloured by
    /// status. Click any of them to open it in the viewer (already loaded, so at once).
    @ViewBuilder
    private func versionsView(_ key: String) -> some View {
        if let media, mediaKey == key {
            box {
                if media.versions.isEmpty { Text("No versions yet").font(.caption).foregroundStyle(.secondary) }
                ForEach(media.tracks, id: \.self) { track in
                    let versions = media.versions.filter { $0.track == track }
                    if let latest = versions.first {
                        trackCard(track, latest: latest, earlier: Array(versions.dropFirst().prefix(12)))
                    }
                }
            }
        } else {
            box { HistorySkeleton(tab: "versions") }
        }
    }

    private func trackCard(_ track: String, latest: MediaVersion, earlier: [MediaVersion]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Category on the left, earlier versions as status chips on the right.
            HStack(spacing: 5) {
                Text(track.uppercased()).font(.caption2.weight(.semibold)).tracking(0.5).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                ForEach(earlier.prefix(4)) { version in chip(version) }
                if earlier.count > 4 {
                    Text(verbatim: "+\(earlier.count - 4)").font(.caption2).foregroundStyle(.secondary)
                        .help(earlier.dropFirst(4).map { "\($0.versionLabel) \($0.statusName ?? "")" }.joined(separator: "\n"))
                }
            }
            // The pill changes the status; anywhere else on the row opens the viewer.
            HStack(spacing: 10) {
                    Group {
                        if let thumb = latest.thumb, let image = ThumbnailCache.image(for: store.root.appendingPathComponent(thumb)) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            Rectangle().fill(.quaternary).overlay(Image(systemName: "film").foregroundStyle(.tertiary))
                        }
                    }
                    .frame(width: 64, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: latest.versionLabel).font(.headline).monospacedDigit()
                            StatusPicker(entityType: "Version", entityId: latest.id, current: latest.status,
                                         currentName: latest.statusName, label: latest.code)
                        }
                        HStack(spacing: 4) {
                            Avatar(name: latest.author, size: 14)
                            Person.byline(latest.author, [subtitle(latest, track: track)])
                                .font(.caption).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
            }
            .opacity(latest.status == "vwd" ? 0.55 : 1)
            .contentShape(Rectangle())
            .onTapGesture { open(latest) }
            .help("Open \(latest.code) in the viewer")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// An earlier version: a dot in its status colour and its number.
    private func chip(_ version: MediaVersion) -> some View {
        Button { open(version) } label: {
            HStack(spacing: 4) {
                Circle().fill(StatusPill.color(for: store.shownStatus("Version", version.id, code: version.status, name: nil).code)).frame(width: 6, height: 6)
                Text(verbatim: version.versionLabel).font(.caption2).monospacedDigit()
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .opacity(version.status == "vwd" ? 0.55 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help([version.code, version.statusName, version.author,
               version.createdDate.map(SectionTable.relativeText)].compactMap { $0 }.joined(separator: " · "))
    }

    /// "2 weeks ago", with the task first when it isn't just the category (a QC's "animshotqc").
    private func subtitle(_ version: MediaVersion, track: String) -> String? {
        let age = version.createdDate.map(SectionTable.relativeText)
        guard let task = version.task, task.lowercased() != track.lowercased() else { return age }
        return [task, age].compactMap { $0 }.joined(separator: " · ")
    }

    private func open(_ version: MediaVersion) {
        guard let type = item.linkType, let id = item.linkId else { return }
        store.openMedia(LinkRef(type: type, id: id, name: item.linkName, thumb: nil), focus: version.id)
    }

    /// Which kinds of update the timeline shows, with how many there are.
    private func filterMenu(_ events: [TimelineEvent]) -> some View {
        Menu {
            ForEach(Self.filters, id: \.kind) { filter in
                let count = events.filter { $0.filterKind == filter.kind }.count
                Toggle("\(filter.label) (\(count))", isOn: Binding(
                    get: { !hidden.contains(filter.kind) },
                    set: { show in
                        var next = hidden
                        if show { next.remove(filter.kind) } else { next.insert(filter.kind) }
                        hiddenKinds = next.sorted().joined(separator: ",")
                    }))
            }
        } label: {
            // Outline always; tinted while some kinds are hidden.
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(hidden.isEmpty ? Color.secondary : Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(hidden.isEmpty ? "Choose which updates to show" : "Some kinds of update are hidden")
    }
}

/// Grey stand-ins in the shape of what's loading (timeline rows, task lines,
/// version cards), gently pulsing, so the panel has its layout at once and
/// doesn't jump when the history arrives.
struct HistorySkeleton: View {
    let tab: String
    @State private var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: tab == "steps" ? 7 : 10) {
            switch tab {
            case "steps":
                ForEach(0..<8, id: \.self) { i in
                    HStack(spacing: 7) {
                        Circle().frame(width: 7, height: 7)
                        bar(width: [70, 90, 60, 80][i % 4], height: 11)
                        bar(width: 44, height: 9)
                        Spacer(minLength: 4)
                        Capsule().frame(width: 74, height: 16)
                    }
                    .padding(.horizontal, 6)
                }
            case "versions":
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack { bar(width: 60, height: 8); Spacer(); Capsule().frame(width: 36, height: 12) }
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 5).frame(width: 64, height: 36)
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) { bar(width: 34, height: 12); Capsule().frame(width: 74, height: 14) }
                                bar(width: 120, height: 9)
                            }
                        }
                    }
                    .padding(8)
                    .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            default:
                ForEach(0..<6, id: \.self) { i in
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 3).frame(width: 14, height: 14)
                        Circle().frame(width: 16, height: 16)
                        VStack(alignment: .leading, spacing: 5) {
                            bar(width: [220, 170, 240, 150, 200, 180][i], height: 11)
                            if i % 3 == 0 { bar(width: 130, height: 11) }
                            bar(width: 90, height: 8)
                        }
                    }
                }
            }
        }
        .foregroundStyle(.quaternary)
        .opacity(dim ? 0.5 : 1)
        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: dim)
        .onAppear { dim = true }
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Loading history")
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2).frame(width: width, height: height)
    }

    /// The timeline's filter pills, as stand-ins.
    static var filters: some View {
        HStack(spacing: 6) {
            ForEach([84, 70, 96, 112, 72], id: \.self) { width in
                Capsule().frame(width: CGFloat(width), height: 24)
            }
        }
        .foregroundStyle(.quaternary)
        .padding(.top, 6)
    }
}

/// Lays views out left to right, wrapping onto new lines when the width runs out.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [(items: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] = []
        var current: [Int] = [], x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if !current.isEmpty && x + size.width > width {
                rows.append((current, y, x - spacing, height))
                y += height + spacing
                current = []; x = 0; height = 0
            }
            current.append(index)
            x += size.width + spacing
            height = max(height, size.height)
        }
        if !current.isEmpty { rows.append((current, y, x - spacing, height)) }
        return rows
    }
}

/// One update, compact: what happened, then who and when underneath. Status changes
/// are plain text with a dot in the new status's colour, not two pills.
struct TimelineRow: View {
    let event: TimelineEvent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).font(.caption).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if event.kind == "status" {
                        Circle().fill(StatusPill.color(for: event.statusTo)).frame(width: 6, height: 6)
                    }
                    Text(event.title).font(.callout)
                        .lineLimit(event.kind == "note" || event.kind == "reply" ? 2 : 1)
                        .truncationMode(event.kind == "version" ? .middle : .tail)  // version codes keep their "v040" end
                    Spacer(minLength: 4)
                    if let date = event.date {
                        Text(SectionTable.relativeText(date)).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Text([event.detail, event.who].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var symbol: String {
        switch event.kind {
        case "version": "film"
        case "note": "text.bubble"
        case "reply": "arrowshape.turn.up.left"
        case "status": "arrow.triangle.2.circlepath"
        case "publish": "shippingbox"
        default: "circle"
        }
    }

}

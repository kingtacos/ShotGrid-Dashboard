import AVFoundation
import AppKit
import Foundation
import Observation
import SwiftUI

/// What a refresh asks ShotGrid for. Normal refreshes are directed at the
/// current view; a full refresh fetches every list and the inbox.
enum RefreshScope: Hashable {
    case full
    case section(String)
    case inbox
    /// Every list but not the inbox: after a status change, which can move a row.
    case lists

    var key: String {
        switch self {
        case .full: "full"
        case .section(let id): "section:\(id)"
        case .inbox: "inbox"
        case .lists: "lists"
        }
    }
}

/// Loads data by running the Python layer (sgdata.py) and decoding its JSON.
@MainActor
@Observable
final class DashboardStore {
    var data: DashboardData? { didSet { dataStamp &+= 1 } }
    /// Bumped whenever the data changes: the lists and their grouping are worked out
    /// once per change, not on every redraw (Time Profiler, 2026-10-16: a list switch
    /// stalled 200-300 ms rebuilding them many times a frame).
    @ObservationIgnored private(set) var dataStamp = 0
    @ObservationIgnored private var displayCache: (stamp: Int, sections: [PageSection])?
    @ObservationIgnored private var groupCache: [String: [FlatRow]] = [:]
    var error: String?
    var isLoading = false
    /// Last successful fetch per scope key ("section:<id>", "inbox").
    var updated: [String: Date] = [:]
    /// The view on screen; ⌘R refreshes just this.
    var currentScope: RefreshScope = .section("ready")

    /// Lists as ShotGrid returned them, before FXShading is nested.
    private var rawSections: [PageSection] = []

    nonisolated static var defaultRoot: URL {
        if let path = ProcessInfo.processInfo.environment["SGD_ROOT"] {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Codex/ShotGrid-Dashboard")
    }

    let root: URL = DashboardStore.defaultRoot

    init() {
        let info = Bundle.main.infoDictionary
        loadViewed()
        loadChecklists()
        loadCheckOverrides()
        loadDismissedPlayblasts()
        loadRevisionRounds()
        loadReadings()
        loadRunQueue()
        Avatars.shared.store = self
        Grouping.pinnedKeys = pinnedRows
        FilmstripStore.cacheRoot = root
        log("launch build \(info?["CFBundleShortVersionString"] ?? "dev") pid \(ProcessInfo.processInfo.processIdentifier) cacheOnly=\(cacheOnly)")
        if !Self.profiling && !Demo.enabled {  // media is always live, even with Cache Only
            // Warm the native ShotGrid REST token + status names + project display name at launch.
            Task { [weak self, sg] in
                let name = await sg.projectName()
                await MainActor.run { self?.projectName = name }
                _ = try? await sg.allStatusChoices()
            }
        }
    }

    /// Native Swift ShotGrid REST API client (handles all ShotGrid calls; zero Python helpers).
    @ObservationIgnored lazy var sg = ShotGridClient(root: root)

    /// Launch (warm start): show the last saved data straight away, then do one
    /// full refresh behind it. With the debug "cache only" setting the refresh
    /// is skipped.
    /// SGD_PROFILE=1: launch from saved data only and let the window drive a
    /// scripted switch/resize run for timing (no ShotGrid calls).
    static let profiling = ProcessInfo.processInfo.environment["SGD_PROFILE"] == "1"

    /// Demo mode data (SGD_DEMO=1); nothing touches ShotGrid or the real cache.
    @ObservationIgnored private var demo: Demo.File?
    /// Caption and viewer commands for the scripted demo tour.
    var demoCaption: String?
    /// Project name for subtitles ("Demo Show" in demo mode).
    /// Project display name (from `local_config.json`'s `project_name`, or Demo Show in demo mode).
    var projectName = "ShotGrid"
    var demoViewerCommand: String?
    /// Tests: a zoom for the viewer's stage (a pinch can't be sent from a test).
    var testViewerZoom: ZoomPan?
    /// Keys for the full viewer, sent by the app's key monitor (SwiftUI shortcuts
    /// there stopped reaching it): "up", "down", "left", "right", "space".
    struct ViewerKey: Equatable { let key: String; let at = Date() }
    var viewerKey: ViewerKey?
    /// The viewer is in Compare (Tab then switches sides instead of moving focus).
    var viewerComparing = false

    /// Checks the inbox every 15 minutes (setting, on by default): only the
    /// notes are fetched, so the lists never move under you.
    var checksInbox: Bool {
        get { Demo.defaults.object(forKey: "checkInbox") as? Bool ?? true }
        set { Demo.defaults.set(newValue, forKey: "checkInbox") }
    }

    /// Away: no keyboard or mouse for this long (a locked screen or a sleeping display
    /// too). The checks then pause: they ran all night, about 1,400 of a day's ~2,500
    /// ShotGrid calls (Daniel, 2026-10-15).
    static let awayAfter: TimeInterval = 30 * 60
    @ObservationIgnored private var skippedInboxCheck = false

    private var isAway: Bool {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                eventType: CGEventType(rawValue: ~0)!) > Self.awayAfter
    }

    private func startInboxChecks() {
        guard !Self.profiling else { return }
        Task {
            while true {
                try? await Task.sleep(for: .seconds(15 * 60))
                guard checksInbox, !isLoading else { continue }
                if isAway {
                    if !skippedInboxCheck { log("inbox check: paused, away") }
                    skippedInboxCheck = true
                    continue
                }
                await checkInbox()
            }
        }
        // Back from away: one check straight away when the screen wakes or unlocks,
        // else the next 15-minute tick runs it.
        let back = { [weak self] in
            guard let self, self.skippedInboxCheck, self.checksInbox, !self.isLoading else { return }
            await self.checkInbox()
        }
        Task {
            for await _ in DistributedNotificationCenter.default().notifications(named: .init("com.apple.screenIsUnlocked")) {
                await back()
            }
        }
        Task {
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.screensDidWakeNotification) {
                await back()
            }
        }
    }

    private func checkInbox() async {
        skippedInboxCheck = false
        log("inbox check")
        // Unread before and after: what's newly unread gets a notification.
        let before = Set((data?.notes ?? []).filter(isUnread).map(\.id))
        let known = Set((data?.notes ?? []).map { "\($0.id)@\($0.activity ?? "")" })
        await refresh(.inbox)
        let fresh = (data?.notes ?? []).filter {
            isUnread($0) && (!before.contains($0.id) || !known.contains("\($0.id)@\($0.activity ?? "")"))
        }
        if !fresh.isEmpty { log("inbox check: \(fresh.count) new") }
        InboxNotifier.announce(fresh)
    }

    func start() async {
        // Once per launch: a second window (a link opened one, 2026-10-15) ran the
        // whole start again, with a full refresh of 74-85 ShotGrid calls.
        guard !started else { return }
        started = true
        if Demo.enabled {
            do {
                let file = try Demo.load(root: root)
                demo = file
                projectName = file.project
                apply(file.patch, scope: .full)
                log("demo: loaded made-up data")
                Task { await loadPlayblasts() }
            } catch {
                self.error = "Demo data: \(error.localizedDescription)"
            }
            return
        }
        startInboxChecks()
        let warm = loadCache()
        if warm && (cacheOnly || Self.profiling) { return }
        // Launched by a link (Teams): open it first. The full refresh's ~85 calls made
        // a 4 s lookup take 20 s (2026-10-15). The link arrives with the launch.
        try? await Task.sleep(for: .milliseconds(300))
        await linkTask?.value
        await refresh(.full)
    }

    func refresh(_ scope: RefreshScope) async {
        if let demo {  // demo: no ShotGrid calls
            apply(demo.patch, scope: .full)
            await loadPlayblasts()
            return
        }
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let started = Date()
        log("refresh \(scope.key): start")
        do {
            let patch: DashboardPatch
            switch scope {
            case .full:
                patch = try await sg.dashboardPatch(sectionIDs: nil, includeInbox: true)
            case .section(let id):
                let ids = id == Self.pendingID ? Self.pendingParts : [id]
                patch = try await sg.dashboardPatch(sectionIDs: ids, includeInbox: false)
            case .lists:
                let ids = rawSections.isEmpty ? nil : rawSections.map(\.id)
                patch = try await sg.dashboardPatch(sectionIDs: ids, includeInbox: false)
            case .inbox:
                let tasks = rawSections.filter { $0.kind == "task" }.flatMap(\.items).map {
                    ShotGridClient.TaskRef(id: $0.id, entityType: $0.linkType, entityId: $0.linkId, entityName: $0.linkName)
                }
                patch = try await sg.dashboardPatch(sectionIDs: [], includeInbox: true, inboxTasks: tasks)
            }
            apply(patch, scope: scope)
            error = nil
            isFromCache = false
            saveCache()
            Metrics.shared.mark("ui:data", reset: true)
            Metrics.shared.event("refresh", ["scope": scope.key, "ms": Metrics.ms(since: started), "calls": patch.apiCalls ?? -1])
            log("refresh \(scope.key): ok in \(Self.seconds(since: started)), api calls \(patch.apiCalls ?? -1), "
                + "\(patch.sections.map { "\($0.id)=\($0.items.count)" }.joined(separator: " "))"
                + (patch.notes.map { " notes=\($0.count)" } ?? ""))
            // Review Playblast & pipeline cache publishes: read from workstation without holding up the lists.
            if patch.sections.contains(where: { ["ready", "revisions", "approvals"].contains($0.id) }) {
                Task { await loadPlayblasts() }
            }
        } catch {
            self.error = error.localizedDescription
            log("refresh \(scope.key): failed in \(Self.seconds(since: started)): \(Self.detail(error))")
        }
    }

    func lastUpdated(for scope: RefreshScope) -> Date? {
        if case .section(Self.pendingID) = scope {  // the merged list: its older half
            return Self.pendingParts.compactMap { updated[RefreshScope.section($0).key] }.min()
        }
        return updated[scope.key]
    }

    // MARK: - Lists as shown

    /// In Review (pendingReview) and Pending Tech are shown as one "Pending" list:
    /// both are awareness only, waiting on someone else.
    static let pendingID = "pending"
    static let pendingParts = ["pendingReview", "pendingTech"]

    var displaySections: [PageSection] {
        guard let raw = data?.sections else { return [] }  // reading data keeps views observing it
        if let cached = displayCache, cached.stamp == dataStamp { return cached.sections }
        let built = buildDisplaySections(raw)
        displayCache = (dataStamp, built)
        return built
    }

    @ObservationIgnored private var sectionIndexCache: (stamp: Int, playblastRowIDs: Set<Int>, revisionsItemIDs: Set<Int>, shotCodes: Set<String>)?

    private var sectionIndexes: (playblastRowIDs: Set<Int>, revisionsItemIDs: Set<Int>, shotCodes: Set<String>) {
        let sections = displaySections
        if let cached = sectionIndexCache, cached.stamp == dataStamp {
            return (cached.playblastRowIDs, cached.revisionsItemIDs, cached.shotCodes)
        }
        var pb = Set<Int>()
        var rev = Set<Int>()
        var codes = Set<String>()
        for section in sections {
            let isReadyOrRev = section.id == "ready" || section.id == "revisions"
            let isRev = section.id == "revisions"
            for item in section.items {
                if let name = item.linkName { codes.insert(name) }
                if isRev { rev.insert(item.id) }
                if isReadyOrRev, item.linkType == "Shot", item.linkId != nil,
                   item.entityKind == "Task", item.lookup == nil {
                    pb.insert(item.id)
                }
            }
        }
        sectionIndexCache = (dataStamp, pb, rev, codes)
        return (pb, rev, codes)
    }

    var playblastRowIDs: Set<Int> { sectionIndexes.playblastRowIDs }
    var revisionsItemIDs: Set<Int> { sectionIndexes.revisionsItemIDs }
    var cachedShotCodes: Set<String> { sectionIndexes.shotCodes }

    /// A list's rows, grouped and folded, worked out once per data, search, pins, folds
    /// and day (the right-click menus asked for them once per row).
    func groupedRows(_ section: PageSection, collapsed: Set<String>) -> [FlatRow] {
        let today = Date()
        let key = [String(dataStamp), section.id, section.grouping, String(section.items.count),
                   section.items.first.map { String($0.id) } ?? "", section.items.last.map { String($0.id) } ?? "",
                   searchText, approvalsFilter ?? "", pinnedRows.sorted().joined(separator: ","), collapsed.sorted().joined(separator: ","),
                   today.formatted(.iso8601.year().month().day())].joined(separator: "|")
        if let cached = groupCache[key] { return cached }
        if groupCache.count > 200 { groupCache.removeAll() }
        let rows = Grouping.rows(for: section, collapsed: collapsed, today: today)
        groupCache[key] = rows
        return rows
    }

    private func buildDisplaySections(_ raw: [PageSection]) -> [PageSection] {
        let sections = Self.movingOn(raw)
        let parts = sections.filter { Self.pendingParts.contains($0.id) }
        var shown = sections.filter { !Self.pendingParts.contains($0.id) }
        if !parts.isEmpty {
            shown.append(PageSection(id: Self.pendingID, title: "Pending", kind: "task",
                                     grouping: "pendingSource", items: parts.flatMap(\.items)))
        }
        return shown
    }

    /// The newest version decides the list once it's newer than the task's latest
    /// note to you (Daniel, 2026-10-13): a task whose playblast is in Pending Review
    /// or Approvals leaves Ready, Revisions and Pending Tech, though its status there
    /// hasn't been flipped. A note after that version (a retake) keeps it where it is.
    static func movingOn(_ sections: [PageSection]) -> [PageSection] {
        var newest: [Int: Date] = [:]  // task id -> its newest version in a version list
        for section in sections where section.kind == "version" {
            for item in section.items {
                guard let task = item.taskId, let created = item.createdDate else { continue }
                newest[task] = max(newest[task] ?? .distantPast, created)
            }
        }
        guard !newest.isEmpty else { return sections }
        return sections.map { section in
            guard section.kind == "task" else { return section }
            let items = section.items.filter { item in
                guard let version = newest[item.id] else { return true }
                return (item.latestNote?.createdDate ?? .distantPast) > version
            }
            return items.count == section.items.count ? section
                : PageSection(id: section.id, title: section.title, kind: section.kind,
                              grouping: section.grouping, items: items)
        }
    }

    /// Decodes every thumbnail in the background so the first visit to a list is quick too.
    private func warmThumbnails() {
        guard let data else { return }
        let paths = data.sections.flatMap(\.items).compactMap(\.thumb) + data.notes.compactMap(\.thumb)
        let root = root
        Task.detached(priority: .utility) {
            for path in Set(paths) { _ = ThumbnailCache.image(for: root.appendingPathComponent(path)) }
        }
    }

    private func arguments(for scope: RefreshScope) -> ([String], Data?) {
        switch scope {
        case .full:
            return ([], nil)
        case .section(let id):
            let ids = id == Self.pendingID ? Self.pendingParts : [id]
            return (ids.flatMap { ["--section", $0] }, nil)
        case .lists:
            return (rawSections.map(\.id).flatMap { ["--section", $0] }, nil)
        case .inbox:
            // Hand over the tasks we already have so the inbox query needs no task lists.
            let tasks = rawSections.filter { $0.kind == "task" }.flatMap(\.items).map {
                ["id": $0.id, "linkType": $0.linkType as Any, "linkId": $0.linkId as Any]
            }
            let input = try? JSONSerialization.data(withJSONObject: ["tasks": tasks])
            return (["--inbox"], input)
        }
    }

    private func apply(_ patch: DashboardPatch, scope: RefreshScope) {
        let now = Date()
        if scope == .full {
            rawSections = patch.sections
        } else {
            for section in patch.sections {
                if let index = rawSections.firstIndex(where: { $0.id == section.id }) {
                    rawSections[index] = section
                } else {
                    rawSections.append(section)
                }
            }
        }
        for section in patch.sections { updated[RefreshScope.section(section.id).key] = now }
        if patch.notes != nil {
            updated[RefreshScope.inbox.key] = now
            readThisVisit = []
        }
        data = DashboardData(
            site: patch.site,
            user: patch.user,
            sections: ShadingMerge.apply(rawSections),
            notes: patch.notes ?? data?.notes ?? []
        )
        seedViewedReplies()
        warmThumbnails()
        readNotes()
    }

    // MARK: - Viewed notes

    /// Notes opened in this app. ShotGrid's own inbox read state isn't in the API,
    /// so this is local and doesn't sync with the web inbox.
    private(set) var viewedNotes: Set<Int> = []
    /// Shared by the inbox popover and the full inbox view.
    var inboxFilter: InboxFilter = .forYou {
        didSet {
            if inboxFilter != oldValue { readThisVisit = []; Metrics.shared.event("inbox_filter", ["to": inboxFilter.rawValue]) }
        }
    }
    /// Unread, Read or both, across the tabs; kept between launches.
    /// (A launch argument may name the case, "-inboxRead any", for the test stills.)
    var inboxRead: InboxReadFilter = {
        let saved = UserDefaults.standard.string(forKey: "inboxRead")
        return InboxReadFilter.allCases.first { $0.rawValue == saved || "\($0)" == saved } ?? .unread
    }() {
        didSet {
            UserDefaults.standard.set(inboxRead.rawValue, forKey: "inboxRead")
            if inboxRead != oldValue { readThisVisit = [] }
        }
    }
    /// Read since the last inbox refresh, filter change or list switch: they stay in
    /// the Unread list, greyed, instead of vanishing as you read (Daniel, 2026-10-14).
    var readThisVisit: Set<Int> = []
    private var viewedURL: URL { root.appendingPathComponent("cache/viewed.json") }

    func loadViewed() {
        guard let raw = try? Data(contentsOf: viewedURL),
              let ids = try? JSONDecoder().decode([Int].self, from: raw) else { return }
        viewedNotes = Set(ids)
        if let raw = try? Data(contentsOf: viewedRepliesURL),
           let keys = try? JSONDecoder().decode([String].self, from: raw) {
            viewedReplies = Set(keys)
        }
    }

    /// Replies seen, as "note id@reply time": a newer reply makes a viewed note unread again.
    private(set) var viewedReplies: Set<String> = []
    private var viewedRepliesURL: URL { root.appendingPathComponent("cache/viewed_replies.json") }

    func isUnread(_ note: NoteItem) -> Bool {
        if !viewedNotes.contains(note.id) { return true }
        guard let key = Self.replyKey(note) else { return false }
        return !viewedReplies.contains(key)
    }

    private static func replyKey(_ note: NoteItem) -> String? {
        note.lastReply?.created.map { "\(note.id)@\($0)" }
    }

    var unreadCount: Int { data?.notes.filter(isUnread).count ?? 0 }

    func markViewed(_ ids: some Sequence<Int>) {
        let ids = Set(ids)
        readThisVisit.formUnion(ids)
        let notesBefore = viewedNotes.count, repliesBefore = viewedReplies.count
        viewedNotes.formUnion(ids)
        viewedReplies.formUnion((data?.notes ?? []).filter { ids.contains($0.id) }.compactMap(Self.replyKey))
        guard viewedNotes.count != notesBefore || viewedReplies.count != repliesBefore else { return }
        saveViewed()
    }

    func markUnread(_ id: Int) {
        viewedNotes.remove(id)
        viewedReplies = viewedReplies.filter { !$0.hasPrefix("\(id)@") }
        saveViewed()
    }

    private func saveViewed() {
        guard !Demo.enabled else { return }  // demo/test data never touches your read state
        let notes = viewedNotes.sorted()
        let replies = viewedReplies.sorted()
        let notesURL = viewedURL
        let repliesURL = viewedRepliesURL
        Self.ioQueue.async {
            try? FileManager.default.createDirectory(
                at: notesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(notes).write(to: notesURL, options: .atomic)
            try? JSONEncoder().encode(replies).write(to: repliesURL, options: .atomic)
        }
    }

    /// The first time status changes and new versions arrive, count those
    /// already there as seen; only later ones show as unread.
    private func seedViewedActivity() {
        guard !Demo.enabled else { return }
        let marker = root.appendingPathComponent("cache/viewed_activity_seeded")
        let activity = (data?.notes ?? []).filter { !$0.isNote }.map(\.id)
        guard !activity.isEmpty, !FileManager.default.fileExists(atPath: marker.path) else { return }
        viewedNotes.formUnion(activity)
        saveViewed()
        try? Data().write(to: marker)
    }

    /// The first time replies arrive, count the ones on notes already viewed as
    /// seen, so switching this on doesn't flag every old thread as unread.
    private func seedViewedReplies() {
        seedViewedActivity()
        guard !Demo.enabled else { return }
        guard !FileManager.default.fileExists(atPath: viewedRepliesURL.path) else { return }
        let keys = (data?.notes ?? []).filter { viewedNotes.contains($0.id) }.compactMap(Self.replyKey)
        guard !keys.isEmpty else { return }
        viewedReplies.formUnion(keys)
        saveViewed()
    }

    // MARK: - Media viewer

    /// The shot/asset whose versions the viewer is showing.
    var mediaTarget: MediaTarget?

    func mediaTarget(for item: Item) -> MediaTarget? {
        guard let type = item.linkType, let id = item.linkId else { return nil }
        return MediaTarget(entityType: type, entityId: id, title: item.linkName ?? item.title ?? "")
    }

    func openMedia(for item: Item) {
        guard let target = mediaTarget(for: item) else { return }
        let (type, id) = (target.entityType, target.entityId)
        mediaTarget = target
        Metrics.shared.event("viewer_open", ["shot": Metrics.shot(item)])
        log("media: open \(type) \(id)")
    }

    /// ⌘↩ (Shot › Do Next Step): the Details card runs its button.
    var primaryRequest: Date?

    /// Space-bar preview of the selected row.
    var quickLook = false {
        didSet { if quickLook && !oldValue { Metrics.shared.event("quicklook") } }
    }
    /// ←/→ frame-step requests for the Quick Look preview.
    struct FrameStep: Equatable { let delta: Int; let at = Date() }
    var quickLookStep: FrameStep?
    /// Last frame step Quick Look carried out (test mode checks the arrow keys with it).
    @ObservationIgnored var lastFrameStep: Date?

    /// Media per entity, reused for 10 minutes: the signed links last ~15, and
    /// flicking through rows with Quick Look shouldn't refetch every time.
    @ObservationIgnored private var mediaCache: [String: (fetched: Date, data: MediaData)] = [:]

    @ObservationIgnored private var prefetchTask: Task<Void, Never>?

    /// Debounced: only a row you stay on for a moment is fetched.
    func prefetchMedia(for item: Item) {
        prefetchTask?.cancel()
        guard mediaTarget(for: item) != nil, !Demo.enabled else { return }
        prefetchTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let data = try? await loadPreview(for: item) else { return }
            // Also open the stream Quick Look would play (headers only, a few KB),
            // so pressing Space starts from a warm connection.
            if let version = Self.previewPick(for: item, in: data) { _ = FilmstripStore.shared.strip(for: version) }
            if let version = Self.previewPick(for: item, in: data), version.kind == "movie", let url = version.url,
               VideoCache.file(for: url) == nil {
                let asset = AVURLAsset(url: url)
                warmAssets[version.id] = (Date(), asset)
                if warmAssets.count > 24,
                   let oldest = warmAssets.min(by: { $0.value.fetched < $1.value.fetched })?.key {
                    warmAssets.removeValue(forKey: oldest)
                }
                _ = try? await asset.load(.isPlayable)
            }
        }
    }

    /// Streams opened ahead of time by prefetch, by Version id (expired with signed URLs).
    @ObservationIgnored private var warmAssets: [Int: (fetched: Date, asset: AVURLAsset)] = [:]

    func warmAsset(for versionId: Int) -> AVURLAsset? {
        guard let entry = warmAssets[versionId] else { return nil }
        if Date().timeIntervalSince(entry.fetched) >= 600 {
            warmAssets.removeValue(forKey: versionId)
            return nil
        }
        return entry.asset
    }

    /// What Quick Look plays for a row: a Version row itself; otherwise the
    /// newest playblast on the shot from any step (DMP is never in the list),
    /// else the newest version (e.g. an asset's latest design).
    static func previewPick(for item: Item, in data: MediaData) -> MediaVersion? {
        let playblast = { (v: MediaVersion) in v.kind == "movie" && v.code.lowercased().contains("playblast") }
        // A "Viewed" playblast only when there's no other (same pick as the row's thumbnail).
        return data.versions.first { $0.id == item.id && item.entityKind == "Version" }
            ?? data.versions.first { playblast($0) && $0.status != "vwd" }
            ?? data.versions.first(where: playblast)
            ?? data.versions.first
    }

    /// Media already fetched for a row (no waiting), if any.
    func cachedMedia(for item: Item) -> MediaData? {
        guard let target = mediaTarget(for: item) else { return nil }
        let fresh = { (hit: (fetched: Date, data: MediaData)?) in
            hit.flatMap { Date().timeIntervalSince($0.fetched) < 600 ? $0.data : nil }
        }
        if let full = fresh(mediaCache[target.id]), Self.previewPick(for: item, in: full) != nil { return full }
        return fresh(previewCache[previewKey(item, target)])
    }

    /// On demand only, never saved to disk: media links are signed and expire.
    func loadMedia(_ target: MediaTarget, reuse: Bool = true) async throws -> MediaData {
        if let demo { return target.entityType == "Asset" ? demo.assetMedia : demo.shotMedia }
        if reuse, let hit = mediaCache[target.id], Date().timeIntervalSince(hit.fetched) < 600 {
            return hit.data
        }
        // A prefetch already running for this shot: wait for it instead of asking twice.
        if reuse, let running = mediaInFlight[target.id] { return try await running.value }
        let sg = sg
        let task = Task { () throws -> MediaData in
            let started = Date()
            let data = try await sg.fullMedia(entityType: target.entityType, entityId: target.entityId)
            log("media \(target.id): \(data.versions.count) versions in \(Self.seconds(since: started))")
            return data
        }
        mediaInFlight[target.id] = task
        defer { mediaInFlight[target.id] = nil }
        let data = try await task.value
        let now = Date()
        mediaCache[target.id] = (now, data)
        if mediaCache.count > 60 {
            mediaCache = mediaCache.filter { now.timeIntervalSince($0.value.fetched) < 600 }
        }
        return data
    }

    // MARK: - Changes to ShotGrid (Actions.swift)

    /// Status choices per entity type, fetched once when a status menu first opens.
    var statusChoices: [String: [StatusChoice]] = [:]
    /// Statuses changed in this app, shown on their pills until the lists are
    /// next refreshed ("Task/123" -> new status). The rows stay where they are
    /// meanwhile; the refresh waits for the next switch of list.
    var statusOverrides: [String: StatusChoice] = [:]
    @ObservationIgnored var listsNeedRefresh = false
    /// Short result of the last change (shown briefly at the bottom of the window).
    var notice: Notice?
    /// `sgdash://shot/<name>`: opens that shot (or asset) in the viewer, with its
    /// row selected. The name can be partial ("0630").
    static func link(for item: Item) -> URL? {
        guard let name = item.linkName?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: "sgdash://\(item.linkType == "Asset" ? "asset" : "shot")/\(name)")
    }

    func open(link url: URL) {
        Metrics.shared.event("link", ["kind": url.host ?? "", "type": url.pathComponents.dropFirst().first ?? ""])
        if url.scheme == "sgdash", url.host == "sg" { openShotGridLink(url); return }
        guard url.scheme == "sgdash", let name = url.pathComponents.dropFirst().first?.lowercased(), !name.isEmpty else { return }
        log("link: \(url.absoluteString)")
        let matches = displaySections.flatMap { section in section.items.map { (section, $0) } }
            .filter { ($0.1.linkName ?? "").lowercased().hasSuffix(name) || ($0.1.linkName ?? "").lowercased() == name }
        guard let (section, item) = matches.first(where: { $0.1.taskName?.lowercased() == "fx" }) ?? matches.first else {
            notice = Notice(text: "No shot matching “\(name)” in your lists", isError: true)
            return
        }
        OverlayMode.bringToFront()
        reveal(item, in: section.id)
        openMedia(for: item)
    }

    /// `sgdash://sg/<Type>/<id>`: a ShotGrid Shot, Asset, Version or Note link (from
    /// Teams, through TeamsChromeRouter). Opens the shot in your lists, or as a
    /// lookup when it isn't yours; a Version also opens the viewer on it. One
    /// read-only query to find the shot (`sgdata.py --resolve`).
    func openShotGridLink(_ url: URL) {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2, let id = Int(parts[1]) else { return }
        let type = parts[0]
        log("link: ShotGrid \(type) \(id)")
        OverlayMode.bringToFront()
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: ShotGrid links don't open"); return }
        notice = Notice(text: "Opening the ShotGrid link…", isProgress: true)
        linkTask = Task {
            do {
                guard let found = try await sg.resolveLink(entityType: type, entityId: id) else {
                    notice = Notice(text: "That ShotGrid \(type.lowercased()) isn't in \(projectName)", isError: true)
                    return
                }
                let version = found.version
                if let version { mediaFocus = version }  // the viewer starts on it
                notice = nil
                openFound(FoundEntity(type: found.type, id: found.id, code: found.code.isEmpty ? "\(found.type) \(found.id)" : found.code,
                                      episode: nil, fxArtists: [], fxStatus: nil, fxStatusName: nil, mine: false),
                          viewer: version != nil)
                // A lookup loads in the background: wait for it, so a launch's refresh comes after.
                for _ in 0..<300 where lookupPending != nil { try? await Task.sleep(for: .milliseconds(100)) }
            } catch {
                notice = Notice(text: "ShotGrid link not opened: \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// Row the list should scroll to (quick switcher, inbox "Open Note").
    var revealRow: String?
    /// The ⌘K quick switcher is open.
    var switcherOpen = false {
        didSet { if !switcherOpen { NSApp.keyWindow?.focusContent() } }  // keys back to the list
    }
    /// Test mode: text to start the switcher with.
    @ObservationIgnored var switcherSeed: String?
    /// Typed into the Done tab's search when it opens (test stills).
    var doneSearchSeed: String?

    /// A text field or editor has the keyboard (search, reply). The list's
    /// single-key shortcuts (Space, arrows, Return) step aside so typing works,
    /// as they do in Finder or Mail.
    var isTyping = false

    /// Toolbar search (⌘F): filters the list on screen and the inbox.
    var searchText = ""

    func matchesSearch(_ item: Item) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let fields = [item.linkName, item.title, item.taskName, item.statusName, item.episode,
                      item.nextStep?.text, item.nextStep?.detail] + item.tags.map(Optional.some)
            + (item.notes ?? []).map { Optional($0.content) }
        return fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
            || notesMention(query, in: (item.notes ?? []).map(\.content))
    }

    func matchesSearch(_ note: NoteItem) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let fields = [note.entity?.name, note.version?.name, note.author, note.subject, note.content,
                      note.lastReply?.content] + note.links.map(Optional.some)
        return fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
            || notesMention(query, in: [note.content])
    }

    /// Approvals narrowed by a count chip above it: "qc" (need a QC render), "review"
    /// (QC with review) or "director" (waiting on the director). Nil shows them all.
    var approvalsFilter: String?

    static let approvalsChips: [(id: String, codes: Set<String>)] = [
        ("qc", ["send_qc", "publish_caches", "qc_kickback", "qc_render_failed", "qc_farm"]),
        ("review", ["qc_waiting", "qc_other"]),
        ("director", ["wait_director", "send_qc_optional"]),
    ]

    /// Under the window title (the mockup's list header): what the list holds, in words.
    func listSummary(_ section: PageSection) -> String {
        let kinds = section.items.map { shownStep(for: $0)?.code ?? "" }
        func count(_ codes: Set<String>) -> Int { kinds.filter(codes.contains).count }
        func say(_ parts: [(Int, String)]) -> String {
            let shown = parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
            return shown.isEmpty ? "\(projectName) · nothing here" : shown.joined(separator: " · ")
        }
        switch section.id {
        case "ready":
            return say([(count(["start", "review_playblast", "flip_by_hand", "flip_final"]), "to start"),
                        (count(["in_review", "qc_waiting"]), "in review"), (count(["wait_upstream"]), "waiting on upstream")])
        case "revisions":
            return say([(section.items.count, section.items.count == 1 ? "shot with notes" : "shots with notes")])
        case "approvals":
            return say([(count(["send_qc", "publish_caches", "qc_kickback", "qc_render_failed", "qc_farm"]), "need a QC render"),
                        (count(["qc_waiting", "qc_other"]), "QC with review"),
                        (count(["wait_director", "send_qc_optional"]), "waiting on director")])
        default:
            return say([(section.items.count, "with review or tech")])
        }
    }

    /// A list narrowed to the search (and Approvals to its chip).
    func searched(_ section: PageSection) -> PageSection {
        var items = section.items
        if section.id == "approvals", let chip = approvalsFilter,
           let codes = Self.approvalsChips.first(where: { $0.id == chip })?.codes {
            items = items.filter { codes.contains(shownStep(for: $0)?.code ?? "") }
        }
        if !searchText.trimmingCharacters(in: .whitespaces).isEmpty { items = items.filter(matchesSearch) }
        guard items.count != section.items.count else { return section }
        return PageSection(id: section.id, title: section.title, kind: section.kind,
                           grouping: section.grouping, items: items)
    }

    /// Reply threads fetched for single notes (inbox), newer than the saved data.
    var threads: [Int: [NoteReply]] = [:]
    /// Writes in flight, so their buttons can't be pressed twice.
    var sending: Set<String> = []

    @ObservationIgnored private var mediaInFlight: [String: Task<MediaData, Error>] = [:]

    /// Just the version Quick Look plays (one small query, no notes). Answered
    /// from the full list when the viewer already fetched it.
    func loadPreview(for item: Item) async throws -> MediaData? {
        guard let target = mediaTarget(for: item) else { return nil }
        if demo != nil { return try await loadMedia(target) }
        if let hit = cachedMedia(for: item) { return hit }
        let key = previewKey(item, target)
        if let running = previewInFlight[key] { return try await running.value }
        let sg = sg
        let versionId = item.entityKind == "Version" ? item.id : nil
        let task = Task { () throws -> MediaData in
            let started = Date()
            let data = try await sg.previewMedia(entityType: target.entityType, entityId: target.entityId, versionId: versionId)
            log("preview \(target.id): \(data.versions.first?.code ?? "none") in \(Self.seconds(since: started))")
            return data
        }
        previewInFlight[key] = task
        defer { previewInFlight[key] = nil }
        let data = try await task.value
        previewCache[key] = (Date(), data)
        return data
    }

    private func previewKey(_ item: Item, _ target: MediaTarget) -> String {
        item.entityKind == "Version" ? "\(target.id)/v\(item.id)" : target.id
    }

    @ObservationIgnored private var previewCache: [String: (fetched: Date, data: MediaData)] = [:]
    @ObservationIgnored private var previewInFlight: [String: Task<MediaData, Error>] = [:]

    // MARK: - Inbox requests

    struct InboxRequest: Equatable {
        let note: Int?
        let at = Date()
    }

    /// Note selected in the inbox window.
    var inboxSelection: NoteItem.ID?

    /// Set from outside the window (the Dock menu) to open the inbox.
    var inboxRequest: InboxRequest?

    func requestInbox(note: Int?) {
        inboxRequest = InboxRequest(note: note)
    }

    // MARK: - Selection and Details panel

    /// Selected rows per list, kept while the app runs.
    var selectedRows: [String: Set<String>] = [:]

    var showDetails: Bool = Demo.defaults.object(forKey: "showDetails") as? Bool ?? true {
        didSet { Demo.defaults.set(showDetails, forKey: "showDetails") }
    }

    /// The single selected item in a list (row ids end with the item id).
    /// Version to show first when the viewer opens (inbox "Open Version").
    var mediaFocus: Int?
    /// Or by code (a note's version name), when only that is known.
    var mediaFocusCode: String?
    /// And a frame to start on (a note's "f1040" link).
    var mediaFocusFrame: Int?
    /// Next-step cache checks, by row.
    var cacheChecks: [Int: CacheCheck] = [:]
    /// Houdini bridge reachability per connection ("studio", "local"), for the toolbar light.
    var bridge: [String: BridgeStatus] = [:]
    var checkingBridge: Set<String> = []
    @ObservationIgnored var bridgePollTasks: [String: Task<Void, Never>] = [:]
    /// Cache and Publish (SceneCaches.swift): the scene read per row, its cache job,
    /// what was published, and a publish waiting on the inventory answer.
    var sceneAssets: [Int: SceneAssets] = [:]
    /// Run Shot (ShotRun.swift): the plan or run per row, and runs being followed.
    /// Run Shot's checklist per row (facts, read on a click or after a run), and the
    /// run going or last run per row, and a busy answer waiting for "Stop It".
    var shotChecklists: [Int: ShotRun] = [:]
    var shotRuns: [Int: ShotRun] = [:]
    var runQueue: [RunJob] = []
    @ObservationIgnored var runQueueAdvancing = false
    @ObservationIgnored var runQueueSubmitPollTask: Task<Void, Never>?
    var shotRunBusy: [Int: ShotRun.Busy] = [:]
    /// Revisions worked by Claude, per row (Revisions.swift), and their running processes.
    var revisionRounds: [Int: [RevisionRound]] = [:]
    /// Screenshots pasted into a round's instructions box, before it starts.
    var revisionDraftImages: [Int: [String]] = [:]
    /// The request typed for a shot's next round (the card's Try the Round Again sends it).
    var revisionDraftText: [Int: String] = [:]
    /// Which row's instructions box has the keyboard (⌘V with an image goes there).
    @ObservationIgnored var revisionComposerFocus: Int?
    @ObservationIgnored var revisionProcesses: [Int: Process] = [:]
    /// Playblasts on the workstation by shot id (Review Playblast), read after a refresh.
    var workPlayblasts: [Int: WorkPlayblast] = [:]
    /// Playblast folders dismissed by you (folder -> madeAt timestamp; re-rendering automatically un-dismisses).
    var dismissedPlayblasts: [String: Date] = [:]
    /// the pipeline's cache publishes by shot id (immediate), read after a refresh.
    var pipelinePublishes: [Int: [PipelinePublish]] = [:]
    @ObservationIgnored var runsFollowed: Set<String> = []
    var cacheJobs: [Int: CacheJob] = [:]
    var publishResults: [Int: [String]] = [:]
    var inventoryQuestion: InventoryQuestion?
    /// The shot's QC Version in ShotGrid since that farm job, from the same click.
    var qcVersions: [Int: QCVersion] = [:]
    /// Check QC (Daniel: "a way to manually check if a QC has been submitted"): the
    /// shot's newest QC Version in ShotGrid since the row's version, asked on a click.
    var qcChecks: [Int: QCCheck] = [:]
    /// The row Check QC is asking about, for its spinner.
    var qcChecking: Int?
    /// The newest farm QC render per row, from the last "Check QC Render".
    var qcRenders: [Int: QCRender] = [:]
    /// When your QC renders were last checked (farm and ShotGrid), for the Approvals bar.
    var qcRendersChecked: Date?
    /// Shots whose run a button is starting (a double click mustn't start two).
    var runStarting: Set<Int> = []
    /// Houdini is on another shot than the row a Houdini button was pressed on.
    var houdiniMismatch: HoudiniMismatch?
    /// Houdini has unsaved changes and a scene is about to be opened.
    var unsavedPrompt: UnsavedPrompt?

    func openMedia(_ ref: LinkRef, focus version: Int? = nil) {
        guard ref.type == "Shot" || ref.type == "Asset" else { return }
        mediaFocus = version
        mediaTarget = MediaTarget(entityType: ref.type, entityId: ref.id, title: ref.name ?? "")
        log("media: open \(ref.type) \(ref.id) at version \(version.map(String.init) ?? "-")")
    }

    /// Switches to the list, unfolds the groups the row sits in, selects it and
    /// scrolls to it, with the Details panel showing.
    @discardableResult
    func reveal(_ item: Item, in sectionID: String) -> Bool {
        guard let section = displaySections.first(where: { $0.id == sectionID }),
              let row = Grouping.rows(for: section, collapsed: []).first(where: { $0.item?.id == item.id })
        else { return false }
        collapsedGroups[section.id] = (collapsedGroups[section.id] ?? []).filter { !row.id.hasPrefix($0 + "/") }
        selectedRows[section.id] = [row.id]
        showDetails = true
        searchText = ""  // a search could hide it
        ListID.show(section.id)
        revealRow = row.id
        return true
    }

    /// A shot or asset opened from ⌘K that isn't in your lists (Lookup.swift): the
    /// Details panel, Space and the menus act on it until a row is selected.
    var lookup: Item?
    /// The lookup being fetched, for the panel's loading state.
    var lookupPending: FoundEntity?
    /// ⌘K's "Your finished work": your Final shots and assets, newest first (Lookup.swift).
    var pastWork: [FoundEntity] = []
    @ObservationIgnored var pastWorkFetched: Date?
    @ObservationIgnored var pastWorkFetching = false

    /// The single selected row of the list on screen (menu commands), or the lookup.
    var currentItem: Item? {
        if let lookup { return lookup }
        let list = Demo.defaults.string(forKey: ListID.key) ?? "ready"
        guard let section = displaySections.first(where: { $0.id == list }) else { return nil }
        return selectedItem(in: section)
    }

    func openSelectedMedia() { if let item = currentItem { openMedia(for: item) } }

    func openSelectedInShotGrid() {
        guard let item = currentItem else { return }
        openInShotGrid(item.entityKind, item.id)
    }

    func selectedItem(in section: PageSection) -> Item? {
        guard let rows = selectedRows[section.id], rows.count == 1, let rowID = rows.first,
              let last = rowID.split(separator: "/").last, let id = Int(last) else { return nil }
        return section.items.first { $0.id == id }
    }

    // MARK: - Pinned notes

    /// Personal pins: rows kept at the top of their list ("Kind/id"). Local only.
    var pinnedRows: Set<String> = Set(Demo.defaults.stringArray(forKey: "pinnedRows") ?? []) {
        didSet {
            Grouping.pinnedKeys = pinnedRows
            Demo.defaults.set(pinnedRows.sorted(), forKey: "pinnedRows")
        }
    }

    func togglePinned(_ item: Item) {
        let key = Grouping.pinKey(item)
        if pinnedRows.contains(key) { pinnedRows.remove(key) } else { pinnedRows.insert(key) }
    }

    /// Shot timelines, by "Type/id" (Timeline.swift).
    var timelines: [String: (fetched: Date, events: [TimelineEvent], tasks: [ShotTask])] = [:]

    /// Done/to-do checks you've overridden, by "Shot/<id>|<part>|<label>" (CheckOverrides.swift).
    var checkOverrides: [String: CheckOverride] = [:]
    /// Note checklists, per note id (NoteChecklists.swift).
    var checklists: [Int: NoteChecklist] = [:]

    /// start() has run (see there).
    @ObservationIgnored private var started = false
    /// A ShotGrid link being opened; a launch's full refresh waits for it.
    @ObservationIgnored var linkTask: Task<Void, Never>?

    /// Each note read into asks, per note id (NoteInsights.swift).
    var noteReadings: [Int: NoteReading] = [:]
    @ObservationIgnored var readingTask: Task<Void, Never>?
    @ObservationIgnored var keywordCache: [String: Set<String>] = [:]
    @ObservationIgnored var repeatCache: [String: [String: Date]] = [:]
    /// People whose notes come first (Settings-free: star them on a note). Local only.
    var starredPeople: Set<String> = Set(Demo.defaults.stringArray(forKey: "starredPeople") ?? []) {
        didSet { Demo.defaults.set(Array(starredPeople).sorted(), forKey: "starredPeople") }
    }
    /// The Recurring Notes sheet.
    var patternsOpen = false
    /// The note image open in the in-app viewer (NoteFeatures.swift).
    var attachmentPreview: AttachmentPreview?
    /// Downloaded note images, by attachment id (path relative to the project).
    var attachmentFiles: [Int: String] = [:]
    @ObservationIgnored var attachmentsRequested: Set<Int> = []
    /// Sentence vectors for note search, by ask text.
    @ObservationIgnored var searchVectors: [String: [Double]] = [:]

    /// A note pinned to a task, per task id. Local to this app; nothing is
    /// written to ShotGrid.
    var pinnedNotes: [Int: Int] = {
        let saved = Demo.defaults.dictionary(forKey: "pinnedNotes") as? [String: Int] ?? [:]
        return Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int(k).map { ($0, v) } })
    }() {
        didSet {
            Demo.defaults.set(
                Dictionary(uniqueKeysWithValues: pinnedNotes.map { (String($0.key), $0.value) }),
                forKey: "pinnedNotes")
        }
    }

    func pinnedNote(for item: Item) -> TaskNote? {
        guard let id = pinnedNotes[item.id] else { return nil }
        return item.notes?.first { $0.id == id }
    }

    func togglePin(_ note: TaskNote, on item: Item) {
        pinnedNotes[item.id] = pinnedNotes[item.id] == note.id ? nil : note.id
        log("pin: task \(item.id) note \(pinnedNotes[item.id].map(String.init) ?? "none")")
    }

    // MARK: - Column layouts

    /// Per-list column order, visibility and widths.
    private var gridLayouts: [String: GridLayout] = {
        guard let raw = Demo.defaults.data(forKey: "gridLayouts"),
              let saved = try? JSONDecoder().decode([String: GridLayout].self, from: raw)
        else { return [:] }
        return saved
    }()

    func gridLayout(for sectionID: String) -> GridLayout {
        gridLayouts[sectionID] ?? GridLayout()
    }

    func setGridLayout(_ layout: GridLayout, for sectionID: String) {
        gridLayouts[sectionID] = layout
        if let raw = try? JSONEncoder().encode(gridLayouts) {
            Demo.defaults.set(raw, forKey: "gridLayouts")
        }
    }

    // MARK: - Collapsed groups

    /// Collapsed group ids per page section; remembered across launches.
    private static let collapsedKey = "collapsedGroups"

    var collapsedGroups: [String: Set<String>] = {
        var saved = (Demo.defaults.dictionary(forKey: collapsedKey) as? [String: [String]] ?? [:]).mapValues(Set.init)
        // Waiting on Upstream starts folded (UI audit, 2026-10-16); after that it's yours.
        if !Demo.defaults.bool(forKey: "waitingFoldSeeded") {
            saved["ready", default: []].insert(Grouping.waitingGroupID)
            Demo.defaults.set(saved.mapValues { $0.sorted() }, forKey: collapsedKey)
            Demo.defaults.set(true, forKey: "waitingFoldSeeded")
        }
        return saved
    }() {
        didSet {
            Demo.defaults.set(collapsedGroups.mapValues { $0.sorted() }, forKey: Self.collapsedKey)
        }
    }

    /// Group ids in a section, ignoring what is collapsed.
    func groupRows(for sectionID: String) -> [FlatRow] {
        guard let section = displaySections.first(where: { $0.id == sectionID }) else { return [] }
        return groupedRows(section, collapsed: []).filter { $0.groupLabel != nil }
    }

    func expandAllGroups(in sectionID: String) { collapsedGroups[sectionID] = [] }

    func collapseAllGroups(in sectionID: String) {
        collapsedGroups[sectionID] = Set(groupRows(for: sectionID).map(\.id))
    }

    func collapseSubgroups(in sectionID: String) {
        collapsedGroups[sectionID] = Set(groupRows(for: sectionID).filter { $0.depth > 0 }.map(\.id))
    }

    // MARK: - Switch timing

    /// When the sidebar selection changed; used to log how long a list takes to show.
    @ObservationIgnored var switchStarted: Date?

    func logSwitch(to sectionID: String) {
        guard let started = switchStarted else { return }
        switchStarted = nil
        // Runs after this layout/render pass, so it roughly covers drawing the table.
        DispatchQueue.main.async { [weak self] in
            self?.log("switch \(sectionID): \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            Metrics.shared.event("switch", ["list": sectionID, "ms": Metrics.ms(since: started)])
        }
    }

    // MARK: - Debug log

    private static let ioQueue = DispatchQueue(label: "shotgrid.dashboard.io", qos: .utility)
    private static let logQueue = DispatchQueue(label: "shotgrid.dashboard.log", qos: .utility)

    /// Plain-text debug log (gitignored); holds counts and errors, never credentials.
    var logURL: URL { root.appendingPathComponent("logs/dashboard.log") }

    func log(_ message: String) {
        let line = "\(Date().ISO8601Format()) \(message)\n"
        let url = logURL
        Self.logQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = Data(line.utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                try? handle.write(contentsOf: bytes)
                try? handle.close()
            } else {
                try? bytes.write(to: url)
            }
        }
    }

    static func seconds(since date: Date) -> String {
        String(format: "%.2fs", Date().timeIntervalSince(date))
    }

    private static func summary(_ data: DashboardData) -> String {
        let sections = data.sections.map { "\($0.id)=\($0.items.count)" }.joined(separator: " ")
        return "\(sections) notes=\(data.notes.count)"
    }

    /// Full error text, including the key path for JSON decoding failures.
    private static func detail(_ error: Error) -> String {
        if let decoding = error as? DecodingError {
            return "DecodingError \(decoding)"
        }
        return String(describing: error)
    }

    // MARK: - Debug cache

    /// Debug setting (off by default): launch from the saved data only, with no
    /// refresh. Normally the saved data is just the warm start.
    var cacheOnly: Bool {
        get { Demo.defaults.bool(forKey: "debugCacheOnly") }
        set { Demo.defaults.set(newValue, forKey: "debugCacheOnly") }
    }

    var cacheURL: URL { root.appendingPathComponent("cache/dashboard.json") }
    var isFromCache = false

    private struct CacheFile: Codable {
        let site: String
        let user: String
        let sections: [PageSection]
        let notes: [NoteItem]
        let updated: [String: Date]
    }

    private func saveCache() {
        guard let data, !Demo.enabled else { return }
        let file = CacheFile(site: data.site, user: data.user, sections: rawSections, notes: data.notes, updated: updated)
        let url = cacheURL
        Self.ioQueue.async {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(file).write(to: url, options: .atomic)
        }
    }

    /// Loads the cached data; returns false if there isn't a usable one.
    @discardableResult
    func loadCache() -> Bool {
        guard let raw = try? Data(contentsOf: cacheURL),
              let file = try? JSONDecoder().decode(CacheFile.self, from: raw)
        else {
            log("cache: none usable at \(cacheURL.path)")
            return false
        }
        rawSections = file.sections
        updated = file.updated
        data = DashboardData(site: file.site, user: file.user,
                             sections: ShadingMerge.apply(file.sections), notes: file.notes)
        isFromCache = true
        warmThumbnails()
        readNotes()
        log("cache: loaded \(Self.summary(data!))")
        return true
    }

    func webURL(_ entityType: String, _ id: Int) -> URL? {
        guard let site = data?.site else { return nil }
        return URL(string: "\(site)/detail/\(entityType)/\(id)")
    }

    /// Opens an entity page in Chrome, falling back to the default browser.
    func openInShotGrid(_ entityType: String, _ id: Int) {
        guard let url = webURL(entityType, id) else { return }
        log("open: \(entityType) \(id)")
        let workspace = NSWorkspace.shared
        guard let chrome = workspace.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            workspace.open(url)
            return
        }
        workspace.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }
}

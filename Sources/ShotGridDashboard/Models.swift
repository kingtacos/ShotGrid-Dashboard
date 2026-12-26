import Foundation
import os

struct DashboardData {
    let site: String
    let user: String
    let sections: [PageSection]
    let notes: [NoteItem]
}

/// One response from sgdata.py: every list (full refresh), one list, or just
/// the inbox (`notes`). The store merges it into what it already has.
struct DashboardPatch: Decodable {
    let site: String
    let user: String
    let sections: [PageSection]
    let notes: [NoteItem]?
    let apiCalls: Int?
}

/// One list widget from page 14110, with how the page groups it.
struct PageSection: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let kind: String  // "task" or "version"
    let grouping: String  // "dueCluster+episode", "dueDate" or "episode"
    let items: [Item]
}

/// A Task or Version row, flattened by sgdata.py.
struct Item: Codable, Identifiable, Hashable {
    let id: Int
    let entityKind: String
    /// Type of the linked entity ("Shot", "Asset", ...).
    let linkType: String?
    /// Task name ("FX", "FXShading", ...); nil for Versions.
    let taskName: String?
    let linkId: Int?
    /// Full shot/asset name.
    let linkName: String?
    /// The asset's tracking-only FXShading task, nested under its FX task by the app.
    var shading: ShadingTask?
    let title: String?
    let subtitle: String?
    let status: String?
    let statusName: String?
    let bidDays: Double?
    let due: String?
    let wipDue: String?
    let created: String?
    let episode: String?
    /// The page groups by the shot's episode only; asset rows group as "Assets".
    let shotEpisode: String?
    let tags: [String]
    /// Task rows: the FX elements (assets) tagged on the task itself, not the shot's tags.
    var fxTags: [String]?
    let cutDuration: Int?
    let cutOrder: Int?
    let taskStatusName: String?
    /// Version rows: the Task the version was submitted for, and its status code.
    var taskId: Int?
    var taskStatus: String?
    /// Cached thumbnail path relative to the project root, and where it came from
    /// ("fx" task, "shot", "asset" or "version").
    let thumb: String?
    let thumbSource: String?
    /// Cached ShotGrid filmstrip (relative path) for hover-scrubbing the thumbnail.
    let filmstrip: String?
    /// Length of the clip the filmstrip comes from, so it plays at real speed.
    let filmstripSeconds: Double?
    /// First frame number of that clip (e.g. 1001), for the frame counter.
    let filmstripFirstFrame: Int?
    /// Newest notes on the task (Revisions and Pending Tech only).
    let notes: [TaskNote]?
    /// What to do next, from nextsteps.py.
    var nextStep: NextStep?
    /// When the task's newest playblast Version went up in ShotGrid (ISO), for
    /// telling a playblast made since from one already submitted.
    var playblastAt: String? = nil
    /// Set on a shot or asset opened from ⌘K that isn't in your lists (`sgdata.py --lookup`).
    var lookup: LookupInfo? = nil

    /// Newest note for FX or addressed to the user.
    var latestNote: TaskNote? { notes?.first { $0.isForMe } }

    /// Shot-linked names drop the episode/sequence prefix:
    /// s01_sq010_sh0140 -> sq010_0140 (the full name stays in tooltips,
    /// the Details panel and Copy Name).
    var shortTitle: String {
        guard let title else { return "—" }
        guard linkType == "Shot" else { return title }
        let parts = title.split(separator: "_", omittingEmptySubsequences: false)
        return parts.count > 2 ? parts.dropFirst(2).joined(separator: "_") : title
    }

    /// Version rows: "sh0120" and "fx playblast v003" instead of the full code
    /// with the shot name repeated under it.
    var versionHeadline: (shot: String, rest: String)? {
        guard entityKind == "Version", let title, let link = linkName else { return nil }
        let parts = link.split(separator: "_", omittingEmptySubsequences: false)
        let shot = linkType == "Shot" && parts.count > 2 ? parts.dropFirst(2).joined(separator: "_") : link
        var rest = title.hasPrefix(link) ? String(title.dropFirst(link.count)) : title
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return (shot, rest.replacingOccurrences(of: "_", with: " "))
    }

    /// Episode names are "<season>_<episode>": s01_s106 -> season s01, episode s106.
    var season: String? {
        guard let episode, let cut = episode.firstIndex(of: "_") else { return nil }
        return String(episode[..<cut])
    }

    var shortEpisode: String? {
        guard let episode, let cut = episode.firstIndex(of: "_") else { return episode }
        return String(episode[episode.index(after: cut)...])
    }

    var dueDate: Date? { due.flatMap(DateParsing.day) }
    var wipDueDate: Date? { wipDue.flatMap(DateParsing.day) }
    var createdDate: Date? { created.flatMap(DateParsing.timestamp) }
}

struct NoteItem: Codable, Identifiable, Hashable {
    let id: Int
    let subject: String
    let content: String
    let author: String?
    let created: String?
    let links: [String]
    let replies: Int
    let playlist: String?
    let status: String?
    /// The shot or asset the note is attached to, and its Version if any.
    let entity: LinkRef?
    let version: LinkRef?
    /// Cached filmstrip of the note's Version, for hover-scrubbing.
    let filmstrip: String?
    /// The replies under the note, oldest first.
    var thread: [NoteReply]?
    var attachments: [AttachmentRef]?
    /// Newest reply by someone else, and the time of the note's latest activity
    /// (that reply or the note itself); the inbox is sorted by it.
    var lastReply: NoteReply?
    var activity: String?

    var activityDate: Date? { activity.flatMap(DateParsing.timestamp) ?? createdDate }

    /// Like the web inbox, not everything is a note: "status" (someone changed a
    /// followed task's or version's status) and "version" (a new version on a
    /// followed task). Notes leave it empty.
    var kind: String?
    var statusFrom: String?
    var statusTo: String?
    /// The task or version a status change was on.
    var target: LinkRef?

    var isNote: Bool { kind == nil || kind == "note" }

    /// Who it's for: "you" (addressed to you), "cc", "task" (on one of your tasks), or
    /// nil (on the shot, for the department).
    var audience: String?
    /// For you specifically, not just the department.
    var isForYou: Bool { audience == "you" || audience == "task" }

    /// "Justin, Janin, Ella": who's in the thread, by first name, like the web inbox.
    var participants: String {
        let names = ([author] + (thread ?? []).map(\.author)).compactMap { $0 }
        var seen = Set<String>()
        let first = names.map { String($0.split(separator: " ").first ?? Substring($0)) }.filter { seen.insert($0).inserted }
        return first.isEmpty ? "Unknown" : first.joined(separator: ", ")
    }

    /// The same people as `participants`, with full names (for their colours).
    var participantNames: [(first: String, full: String)] {
        var seen = Set<String>()
        return ([author] + (thread ?? []).map(\.author)).compactMap { $0 }.compactMap { full in
            let first = String(full.split(separator: " ").first ?? Substring(full))
            return seen.insert(first).inserted ? (first, full) : nil
        }
    }

    /// Messages in the thread: the note and its replies.
    var messageCount: Int { 1 + max(replies, thread?.count ?? 0) }

    /// Version thumbnail when there is one, else the shot/asset's.
    var thumb: String? { version?.thumb ?? entity?.thumb }

    var createdDate: Date? { created.flatMap(DateParsing.timestamp) }
}

/// FXShading tasks are tracking-only: nest each under its asset's FX task,
/// wherever that is on the page, instead of giving it its own row. Done in the
/// app so a single-list refresh still finds FX tasks in the other lists.
enum ShadingMerge {
    static func apply(_ sections: [PageSection]) -> [PageSection] {
        func isTask(_ item: Item, _ name: String) -> Bool { item.taskName?.lowercased() == name }
        var shadingByAsset: [String: Item] = [:]
        var fxAssets = Set<String>()
        for item in sections.filter({ $0.kind == "task" }).flatMap(\.items) {
            let key = "\(item.linkType ?? "")/\(item.linkId ?? 0)"
            if isTask(item, "fxshading") { shadingByAsset[key] = item }
            if isTask(item, "fx") { fxAssets.insert(key) }
        }
        return sections.map { section in
            guard section.kind == "task" else { return section }
            var items: [Item] = []
            for var item in section.items {
                let key = "\(item.linkType ?? "")/\(item.linkId ?? 0)"
                if isTask(item, "fxshading") {
                    guard !fxAssets.contains(key) else { continue }  // shown under its FX task
                    if item.nextStep?.tone != "manual" {  // nextsteps.py normally sets this
                        item.nextStep = NextStep(text: "Flip status by hand", tone: "manual",
                                                 detail: "Tracking only", checklist: nil, code: "flip_by_hand")
                    }
                } else if isTask(item, "fx"), let shading = shadingByAsset[key] {
                    item.shading = ShadingTask(id: shading.id, status: shading.status, statusName: shading.statusName)
                }
                items.append(item)
            }
            return PageSection(id: section.id, title: section.title, kind: section.kind,
                               grouping: section.grouping, items: items)
        }
    }
}

struct ShadingTask: Codable, Hashable {
    let id: Int
    let status: String?
    let statusName: String?

    var isDone: Bool { status == "fin" || status == "na" }
}

struct NextStep: Codable, Hashable {
    let text: String
    /// "action", "waiting", "warning", "done" or "blocked".
    let tone: String
    let detail: String?
    /// What's done and left on the shot behind the step: playblast, caches, QC (every list).
    let checklist: [CheckLine]?
    /// When the shot's newest QC Version was created (Approvals shots with one).
    var qcAt: String? = nil
    /// What the step is (nextsteps.py STEP_CODES, plus the app's own: notes_addressed,
    /// qc_farm, qc_render_failed). Buttons and rewrites go by this, never the wording.
    var code: String? = nil

    /// The step's code; data saved before codes existed is read from its wording.
    var kind: String { code ?? Self.legacyCode(text) }

    var isKickback: Bool { kind.hasPrefix("kickback_") || kind == "address_notes" }

    /// The code an older nextsteps.py meant by its wording (cache/dashboard.json from
    /// before 2026-10-15). New data always carries `code`.
    static func legacyCode(_ text: String) -> String {
        let lower = text.lowercased()
        let prefixes: [(String, String)] = [
            ("flip task status to final", "flip_final"), ("fx is final", "flip_shading"),
            ("flip status by hand", "flip_by_hand"), ("address director retake", "kickback_dr_ret"),
            ("address client retake", "kickback_cl_ret"), ("address notes", "address_notes"),
            ("fix tech kickback", "kickback_techkb"), ("could be better", "kickback_cbb"),
            ("optional: send qc render", "send_qc_optional"), ("send qc render", "send_qc"),
            ("qc kicked back", "qc_kickback"), ("qc render failed", "qc_render_failed"),
            ("publish caches", "publish_caches"), ("playblast in review", "in_review"),
            ("qc submitted", "qc_waiting"), ("qc finaled", "qc_done"), ("qc is final", "flip_final"), ("waiting on director", "wait_director"),
            ("resubmitted", "resubmitted"), ("waiting on tech check", "tech_check"), ("on hold", "on_hold"),
            ("waiting on review", "wait_review"), ("waiting on upstream", "wait_upstream"),
            ("notes addressed", "notes_addressed"), ("start work", "start"), ("overdue: start now", "start"),
            ("submit playblast", "submit_playblast"), ("overdue: submit playblast", "submit_playblast"),
        ]
        return prefixes.first { lower.hasPrefix($0.0) }?.1 ?? "status"
    }
}

struct CheckLine: Codable, Hashable {
    let label: String
    /// "ok", "missing", "extra" (published but not tagged), "stale" or "info".
    let state: String
    let detail: String?
    /// "cache" or "qc".
    let kind: String?
    /// A cache's publish time (ISO), to flag it once a note or round comes in after.
    var at: String? = nil
}

struct TaskNote: Codable, Identifiable, Hashable {
    let id: Int
    let author: String?
    let created: String?
    let content: String
    let version: String?
    /// "task" when linked to the task, "shot" when it is a fallback from the shot/asset.
    let scope: String
    /// On this task, addressed to the user, or on an FX task.
    let forMe: Bool?
    /// "FX", another department's task name, or "General".
    let department: String?
    let replies: [NoteReply]
    /// Annotated frames and screengrabs (downloaded when the note is shown).
    var attachments: [AttachmentRef]? = nil

    var isForMe: Bool { forMe ?? true }

    var createdDate: Date? { created.flatMap(DateParsing.timestamp) }
}

/// An image on a note. Review annotations are named "annot_version_<id>.<n>.png",
/// n counting from the clip's first frame, handles included (n 21 at 996 is 1017).
struct AttachmentRef: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    /// A drawover's own version's first frame (sgdata _annotation_starts): its frame
    /// index counts from there, not from the shot's playblast.
    var firstFrame: Int? = nil

    var frameIndex: Int? {
        guard name.hasPrefix("annot_"), let match = name.range(of: #"\.(\d+)\.(png|jpe?g)$"#, options: .regularExpression)
        else { return nil }
        return Int(name[match].split(separator: ".").first ?? "")
    }
}

struct NoteReply: Codable, Hashable {
    let author: String?
    let created: String?
    let content: String

    var createdDate: Date? { created.flatMap(DateParsing.timestamp) }
}

/// What an approval status means for the artist.
struct ApprovalMeaning {
    let symbol: String
    let headline: String
    let nextStep: String
    let isFinal: Bool

    static func forStatus(_ code: String?) -> ApprovalMeaning? {
        switch code {
        case "dpr":
            ApprovalMeaning(symbol: "checkmark.seal.fill", headline: "Shot complete",
                            nextStep: "Publish caches and send to QC", isFinal: true)
        case "adapr":
            ApprovalMeaning(symbol: "hourglass", headline: "Waiting on director",
                            nextStep: "Optional: publish caches early", isFinal: false)
        default: nil
        }
    }
}

struct LinkRef: Codable, Hashable {
    let type: String
    let id: Int
    let name: String?
    let thumb: String?
}

enum DateParsing {
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let isoFormatter = ISO8601DateFormatter()

    static func day(_ text: String) -> Date? { dayFormatter.date(from: text) }
    /// Parsed once per string: lists and the inbox sort by these dates on every redraw
    /// (Time Profiler, 2026-10-16), and the same few hundred strings come back each time.
    static func timestamp(_ text: String) -> Date? {
        if let known = parsed.withLock({ $0[text] }) { return known ?? nil }
        let date = isoFormatter.date(from: text)
        parsed.withLock { cache in
            if cache.count > 20_000 { cache.removeAll() }
            cache[text] = .some(date)
        }
        return date
    }
    private static let parsed = OSAllocatedUnfairLock<[String: Date?]>(initialState: [:])
}

// MARK: - Grouping (mirrors the page's Group settings)

/// A row in a grouped list: either a group header or an item.
struct FlatRow: Identifiable, Hashable {
    let id: String
    let depth: Int
    let groupLabel: String?
    /// Status code when the group is a status (e.g. "dpr"), for header styling.
    var groupCode: String? = nil
    let count: Int
    let item: Item?
}

struct GroupKey {
    let label: String
    let rank: Double
    var code: String? = nil
}

enum Grouping {
    /// Flattens a section into header and item rows, skipping collapsed groups.
    static func rows(for section: PageSection, collapsed: Set<String>, today: Date = Date()) -> [FlatRow] {
        let levels: [(Item) -> GroupKey]
        switch section.grouping {
        case "dueCluster+episode": levels = [{ dueCluster($0.dueDate, today: today) }, episode]
        case "dueDate": levels = [exactDue]
        case "dueCluster": levels = [{ dueCluster($0.dueDate, today: today) }]
        case "episode": levels = [episode]
        case "status+episode": levels = [approvalStatus, episode]
        case "pendingSource": levels = [pendingSource, episode]
        default: levels = []
        }
        var out: [FlatRow] = []
        // Your pins come first, in their own group, ahead of the page's grouping.
        let pinned = section.items.filter { pinnedKeys.contains(pinKey($0)) }
        if !pinned.isEmpty {
            let id = "\(section.id)/Pinned"
            out.append(FlatRow(id: id, depth: 0, groupLabel: "Pinned", groupCode: "pinned", count: pinned.count, item: nil))
            if !collapsed.contains(id) {
                out += pinned.map { FlatRow(id: "\(id)/\($0.id)", depth: 1, groupLabel: nil, count: 0, item: $0) }
            }
        }
        let rest = section.items.filter { !pinnedKeys.contains(pinKey($0)) }
        // Ready: tasks still In Progress whose playblast or QC is with review sit in
        // their own group at the bottom (Pending Review lists the version too).
        let review = section.id == "ready" ? rest.filter(isInReview) : []
        // Nothing to do until animation is done: one folded line at the very bottom.
        let waiting = section.id == "ready" ? rest.filter { $0.nextStep?.kind == "wait_upstream" } : []
        let reviewIDs = Set(review.map(\.id))
        let waitingIDs = Set(waiting.map(\.id))
        build(rest.filter { !reviewIDs.contains($0.id) && !waitingIDs.contains($0.id) }, levels: levels[...], path: section.id, depth: 0,
              collapsed: collapsed, into: &out)
        if !review.isEmpty {
            let id = "\(section.id)/In Review"
            out.append(FlatRow(id: id, depth: 0, groupLabel: "In Review", count: review.count, item: nil))
            if !collapsed.contains(id) {
                build(review, levels: [episode], path: id, depth: 1, collapsed: collapsed, into: &out)
            }
        }
        if !waiting.isEmpty {
            let id = waitingGroupID
            out.append(FlatRow(id: id, depth: 0, groupLabel: "Waiting on Upstream", count: waiting.count, item: nil))
            if !collapsed.contains(id) {
                build(waiting, levels: [episode], path: id, depth: 1, collapsed: collapsed, into: &out)
            }
        }
        return out
    }

    /// Folded by default (seeded once in the store's folded groups, then yours to open).
    static let waitingGroupID = "ready/Waiting on Upstream"

    /// Next step says the work is with review (nextsteps.py for_ready).
    static func isInReview(_ item: Item) -> Bool {
        guard let kind = item.nextStep?.kind else { return false }
        return kind == "in_review" || kind == "qc_waiting"
    }

    /// Personal pins ("Kind/id"), kept by the store; local to this app.
    nonisolated(unsafe) static var pinnedKeys: Set<String> = []  // written on the main thread only
    static func pinKey(_ item: Item) -> String { "\(item.entityKind)/\(item.id)" }

    private static func build(_ items: [Item], levels: ArraySlice<(Item) -> GroupKey>, path: String,
                              depth: Int, collapsed: Set<String>, into out: inout [FlatRow]) {
        guard let keyFor = levels.first else {
            out += items.map { FlatRow(id: "\(path)/\($0.id)", depth: depth, groupLabel: nil, count: 0, item: $0) }
            return
        }
        // Episode labels only where a group has more than two rows (the mockup): one or
        // two shots read fine without a label line each. Same row ids as with labels.
        if depth > 0, levels.count == 1, items.count <= 2 {
            let keyed = items.enumerated().map { (keyFor($0.element), $0.offset, $0.element) }
                .sorted { ($0.0.rank, $0.0.label, $0.1) < ($1.0.rank, $1.0.label, $1.1) }
            out += keyed.map { FlatRow(id: "\(path)/\($0.0.label)/\($0.2.id)", depth: depth + 1, groupLabel: nil, count: 0, item: $0.2) }
            return
        }
        var groups: [String: (key: GroupKey, items: [Item])] = [:]
        for item in items {
            let key = keyFor(item)
            groups[key.label, default: (key, [])].items.append(item)
        }
        let ordered = groups.values.sorted { ($0.key.rank, $0.key.label) < ($1.key.rank, $1.key.label) }
        for group in ordered {
            let id = "\(path)/\(group.key.label)"
            out.append(FlatRow(id: id, depth: depth, groupLabel: group.key.label, groupCode: group.key.code,
                               count: group.items.count, item: nil))
            if !collapsed.contains(id) {
                build(group.items, levels: levels.dropFirst(), path: id, depth: depth + 1,
                      collapsed: collapsed, into: &out)
            }
        }
    }

    private static func episode(_ item: Item) -> GroupKey {
        guard let episode = item.shotEpisode else {
            return item.linkType == "Asset"
                ? GroupKey(label: "Assets", rank: 1)
                : GroupKey(label: "No Episode", rank: 2)
        }
        // Header shows the episode without its season prefix (s01_sq010 -> sq010).
        let short = episode.firstIndex(of: "_").map { String(episode[episode.index(after: $0)...]) } ?? episode
        return GroupKey(label: short, rank: 0)
    }

    /// The merged Pending list: Versions waiting on review, tasks waiting on tech.
    private static func pendingSource(_ item: Item) -> GroupKey {
        item.entityKind == "Version"
            ? GroupKey(label: "In Review", rank: 0)
            : GroupKey(label: "Pending Tech", rank: 1)
    }

    /// Splits approvals by who approved, director first.
    static let approvalOrder = ["dpr", "adapr", "sapr", "epapr", "capr", "tecapr", "fin"]

    private static func approvalStatus(_ item: Item) -> GroupKey {
        let rank = approvalOrder.firstIndex(of: item.status ?? "").map(Double.init) ?? 99
        return GroupKey(label: item.statusName ?? item.status ?? "No Status", rank: rank, code: item.status)
    }

    private static func exactDue(_ item: Item) -> GroupKey {
        guard let date = item.dueDate else { return GroupKey(label: "No Due Date", rank: .infinity) }
        return GroupKey(label: date.formatted(.dateTime.month(.abbreviated).day().year()),
                        rank: date.timeIntervalSinceReferenceDate)
    }

    /// Relative date buckets like ShotGrid's "clustered date" grouping.
    static func dueCluster(_ date: Date?, today: Date) -> GroupKey {
        guard let date else { return GroupKey(label: "No Due Date", rank: 99) }
        let cal = Calendar.current
        let start = cal.startOfDay(for: today)
        let days = cal.dateComponents([.day], from: start, to: cal.startOfDay(for: date)).day ?? 0
        let week = { (d: Date) in cal.dateInterval(of: .weekOfYear, for: d)?.start ?? d }
        let weeks = cal.dateComponents([.weekOfYear], from: week(start), to: week(date)).weekOfYear ?? 0
        // Everything past due is one group (the approved mockup: Ready showed three red
        // bands, Last Few Weeks · Last Week · Earlier This Week, for two shots).
        if days < 0 { return GroupKey(label: "Overdue", rank: -1) }
        let bucket: (String, Double)
        switch (days, weeks) {
        case (0, _): bucket = ("Today", 0)
        case (-1, _): bucket = ("Yesterday", -1)
        case (1, _): bucket = ("Tomorrow", 1)
        case (..<0, 0): bucket = ("Earlier This Week", -2)
        case (1..., 0): bucket = ("Later This Week", 2)
        case (_, -1): bucket = ("Last Week", -3)
        case (_, 1): bucket = ("Next Week", 3)
        case (_, -4 ... -2): bucket = ("Last Few Weeks", -4)
        case (..<0, -26 ... -5): bucket = ("Last Few Months", -5)
        case (1..., 2...26): bucket = ("Next Few Months", 5)
        case (..<0, _): bucket = ("Earlier", -6)
        default: bucket = ("Later", 6)
        }
        return GroupKey(label: bucket.0, rank: bucket.1)
    }
}

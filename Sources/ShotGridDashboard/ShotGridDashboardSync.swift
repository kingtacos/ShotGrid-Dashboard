import Foundation

// MARK: - Wave 3 Native Dashboard, Inbox & Lookup (port of sgdata.py)

extension ShotGridClient {
    struct PageSectionDef: @unchecked Sendable {
        let id: String
        let title: String
        let kind: String  // "task" or "version"
        let withNotes: Bool
        let grouping: String
        let sort: String
        let filters: [Any]
    }

    struct TaskRef: Sendable {
        let id: Int
        let entityType: String?
        let entityId: Int?
        let entityName: String?

        var noteKey: String { "\(id)|\(entityType ?? "")/\(entityId ?? 0)" }
    }

    struct PreviewInfo: Sendable {
        let filmstrip: String?
        let thumb: String?
        let frames: Int?
        let fps: Double
        let firstFrame: Int?
    }

    private static let notOmitted: [Any] = ["entity.Shot.sg_status_list", "is_not", "omt"]
    private static let eventIdOffset = 1_000_000_000
    private static let inboxSize = 200
    private static let inboxDays = 30
    private static let movesToApprovals = ["rdy", "wtg", "ip", "revs", "cl-ret", "techkb", "dr-ret", "ptech"]
    private static let revisionStatuses = ["revs", "cl-ret", "techkb", "dr-ret"]
    private static let approvalsPageStatuses = ["ias", "sapr", "adapr", "dpr", "epapr", "capr", "tecapr"]
    private static let fxNamesSet: Set<String> = ["fx", "fxshading"]

    private static let taskFields = [
        "content", "entity", "step", "sg_status_list", "est_in_mins", "due_date",
        "sg_wip_due_date", "tags",
        "entity.Shot.sg_episode", "entity.Shot.tags", "entity.Shot.sg_cut_duration",
        "entity.Shot.sg_cut_order", "entity.Asset.sg_episode_debut",
        "image", "entity.Shot.image", "entity.Asset.image", "upstream_tasks",
        "entity.Shot.filmstrip_image",
    ]
    private static let versionFields = [
        "code", "entity", "sg_status_list", "sg_task", "sg_task.Task.sg_status_list",
        "created_at", "entity.Shot.sg_cut_order", "entity.Shot.sg_episode",
        "entity.Asset.sg_episode_debut", "image", "filmstrip_image",
        "frame_count", "sg_uploaded_movie_frame_rate", "sg_first_frame",
    ]
    private static let noteFields = [
        "subject", "content", "created_by", "created_at", "note_links", "project",
        "replies", "tasks", "playlist", "sg_status_list", "attachments", "addressings_to", "addressings_cc",
    ]

    static let pageSections: [PageSectionDef] = [
        PageSectionDef(
            id: "ready", title: "Ready and Waiting", kind: "task", withNotes: true,
            grouping: "dueCluster+episode", sort: "due_date",
            filters: [
                ["sg_status_list", "in", ["rdy", "wtg", "ip"]],
                notOmitted,
                ["entity.Asset.sg_status_list", "is_not", "omt"],
            ]
        ),
        PageSectionDef(
            id: "pendingReview", title: "Pending Review", kind: "version", withNotes: false,
            grouping: "episode", sort: "entity.Shot.sg_cut_order",
            filters: [
                ["code", "contains", "playblast"],
                ["sg_status_list", "is", "prew"],
                notOmitted,
            ]
        ),
        PageSectionDef(
            id: "revisions", title: "Revisions", kind: "task", withNotes: true,
            grouping: "dueCluster", sort: "entity.Shot.sg_cut_order",
            filters: [
                ["sg_status_list", "in", ["revs", "cl-ret", "techkb", "dr-ret"]],
                notOmitted,
            ]
        ),
        PageSectionDef(
            id: "pendingTech", title: "Pending Tech", kind: "task", withNotes: true,
            grouping: "dueDate", sort: "entity.Shot.sg_cut_order",
            filters: [
                ["sg_status_list", "in", ["ptech", "hld"]],
                notOmitted,
            ]
        ),
        PageSectionDef(
            id: "approvals", title: "Approvals", kind: "version", withNotes: false,
            grouping: "status+episode", sort: "entity.Shot.sg_cut_order",
            filters: [
                ["code", "contains", "playblast"],
                ["sg_status_list", "in", ["sapr", "adapr", "dpr", "epapr", "capr", "tecapr", "fin"]],
                notOmitted,
                ["sg_task.Task.sg_status_list", "in", approvalsPageStatuses],
            ]
        ),
    ]

    // MARK: - Helpers

    private static func isoDaysAgo(_ days: Int) -> String {
        Date().addingTimeInterval(-Double(days) * 86_400).ISO8601Format()
    }

    private static func taskThumb(_ t: SGEntity) -> (url: String?, source: String?) {
        let entType = (t.link("entity")?["type"] as? String)?.lowercased() ?? "shot"
        if let u = t.string("image"), !u.isEmpty { return (u, "fx") }
        if let u = t.string("entity.Shot.image"), !u.isEmpty { return (u, entType) }
        if let u = t.string("entity.Asset.image"), !u.isEmpty { return (u, entType) }
        return (nil, nil)
    }

    private static func firstLink(_ links: [[String: Any]], types: Set<String>) -> [String: Any]? {
        links.first { types.contains($0["type"] as? String ?? "") }
    }

    private static func linkDisplayName(_ link: [String: Any]?) -> String? {
        (link?["name"] as? String) ?? (link?["code"] as? String)
    }

    private func annotationStarts(for notes: [SGEntity]) async throws -> [Int: Int] {
        var ids = Set<Int>()
        for n in notes {
            for a in n.links("attachments") {
                let name = a["name"] as? String ?? ""
                let ns = name as NSString
                if let m = Self.annotVersionRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
                   let vid = Int(ns.substring(with: m.range(at: 1))) {
                    ids.insert(vid)
                }
            }
        }
        guard !ids.isEmpty else { return [:] }
        let rows = try await find("Version", filters: [["id", "in", Array(ids)]], fields: ["sg_first_frame"])
        var out: [Int: Int] = [:]
        for v in rows {
            if let f = v.int("sg_first_frame") { out[v.id] = f }
        }
        return out
    }

    private static func attachmentRefs(for note: SGEntity, starts: [Int: Int]) -> [AttachmentRef] {
        var out: [AttachmentRef] = []
        for a in note.links("attachments") {
            guard let aid = (a["id"] as? NSNumber)?.intValue,
                  let name = a["name"] as? String else { continue }
            let lower = name.lowercased()
            guard lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") else { continue }
            let ns = name as NSString
            var first: Int?
            if let m = annotVersionRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
               let vid = Int(ns.substring(with: m.range(at: 1))) {
                first = starts[vid]
            }
            out.append(AttachmentRef(id: aid, name: name, firstFrame: first))
        }
        return out
    }

    private func repliesByNote(noteIds: [Int]) async throws -> [Int: [NoteReply]] {
        guard !noteIds.isEmpty else { return [:] }
        let refs = noteIds.map { ["type": "Note", "id": $0] as [String: Any] }
        let rows = try await find("Reply", filters: [["entity", "in", refs]],
                                  fields: ["entity", "content", "user", "created_at"], sort: "created_at")
        var out: [Int: [NoteReply]] = [:]
        for r in rows {
            guard let nid = (r.link("entity")?["id"] as? NSNumber)?.intValue else { continue }
            out[nid, default: []].append(NoteReply(
                author: r.linkName("user"),
                created: r.string("created_at"),
                content: r.string("content") ?? ""
            ))
        }
        return out
    }

    private func previewVersions(for shotIds: [Int]) async throws -> [Int: PreviewInfo] {
        let unique = Array(Set(shotIds))
        guard !unique.isEmpty else { return [:] }
        let refs = unique.map { ["type": "Shot", "id": $0] as [String: Any] }
        let rows = try await find("Version",
                                  filters: [["entity", "in", refs], ["code", "contains", Self.playblastCode],
                                            ["filmstrip_image", "is_not", NSNull()],
                                            ["sg_task.Task.step.Step.code", "is_not", "DMP"]],
                                  fields: ["entity", "sg_status_list", "filmstrip_image", "image",
                                           "frame_count", "sg_uploaded_movie_frame_rate", "sg_first_frame"],
                                  sort: "-created_at")
        var byShot: [Int: PreviewInfo] = [:]
        for pass in 0..<2 {
            for v in rows {
                let isViewed = v.string("sg_status_list") == "vwd"
                if (pass == 0 && isViewed) || (pass == 1 && !isViewed) { continue }
                guard let sid = (v.link("entity")?["id"] as? NSNumber)?.intValue, byShot[sid] == nil else { continue }
                guard let strip = v.string("filmstrip_image"), !strip.isEmpty else { continue }
                let img = v.string("image")
                let fps = (v.attributes["sg_uploaded_movie_frame_rate"] as? NSNumber)?.doubleValue ?? 24
                byShot[sid] = PreviewInfo(
                    filmstrip: strip,
                    thumb: img,
                    frames: v.int("frame_count"),
                    fps: fps > 0 ? fps : 24,
                    firstFrame: v.int("sg_first_frame")
                )
            }
        }
        return byShot
    }

    private func taskNotes(tasks: [TaskRef], userId: Int, perGroup: Int = 8, limit: Int = 400) async throws -> [Int: [TaskNote]] {
        guard !tasks.isEmpty else { return [:] }
        let fields = ["content", "created_by", "created_at", "note_links", "tasks",
                      "addressings_to", "addressings_cc", "attachments"]
        let taskRefs = tasks.filter { $0.id > 0 }.map { ["type": "Task", "id": $0.id] as [String: Any] }
        var seenEntities = Set<String>()
        var entityRefs: [[String: Any]] = []
        for t in tasks {
            if let et = t.entityType, let eid = t.entityId, seenEntities.insert("\(et)/\(eid)").inserted {
                entityRefs.append(["type": et, "id": eid])
            }
        }
        let entityRefsSnapshot = entityRefs
        async let byTaskRows: [SGEntity] = taskRefs.isEmpty ? [] : find("Note", filters: [["tasks", "in", taskRefs]], fields: fields, sort: "-created_at")
        async let byEntRows: [SGEntity] = entityRefsSnapshot.isEmpty ? [] : find("Note", filters: [["note_links", "in", entityRefsSnapshot]], fields: fields, sort: "-created_at", limit: limit)
        let (r1, r2) = try await (byTaskRows, byEntRows)
        var byId: [Int: SGEntity] = [:]
        for n in r1 { byId[n.id] = n }
        for n in r2 { if byId[n.id] == nil { byId[n.id] = n } }
        let ordered = byId.values.sorted {
            (Self.dateOf($0) ?? .distantPast) > (Self.dateOf($1) ?? .distantPast)
        }

        func classify(_ n: SGEntity, for task: TaskRef) -> (forMe: Bool, department: String) {
            let tRefs = n.links("tasks")
            let addressed = (n.links("addressings_to") + n.links("addressings_cc")).contains {
                ($0["type"] as? String) == "HumanUser" && ($0["id"] as? NSNumber)?.intValue == userId
            }
            let onThis = tRefs.contains { ($0["id"] as? NSNumber)?.intValue == task.id }
            let fx = tRefs.contains { Self.fxNamesSet.contains(($0["name"] as? String ?? "").lowercased()) }
            if onThis || addressed || fx { return (true, "FX") }
            let other = tRefs.compactMap { $0["name"] as? String }.first
            return (false, other ?? "General")
        }

        var picked: [Int: [(SGEntity, Bool, String, String)]] = [:]
        var allPickedNotes: [Int: SGEntity] = [:]
        for t in tasks {
            var counts = [true: 0, false: 0]
            var rows: [(SGEntity, Bool, String, String)] = []
            for n in ordered {
                let onTask = n.links("tasks").contains { ($0["id"] as? NSNumber)?.intValue == t.id }
                let onEntity = n.links("note_links").contains {
                    ($0["type"] as? String) == t.entityType && ($0["id"] as? NSNumber)?.intValue == t.entityId
                }
                guard onTask || onEntity else { continue }
                let (forMe, dept) = classify(n, for: t)
                if (counts[forMe] ?? 0) < perGroup {
                    counts[forMe, default: 0] += 1
                    rows.append((n, forMe, dept, onTask ? "task" : "shot"))
                    allPickedNotes[n.id] = n
                }
            }
            picked[t.id] = rows
        }

        let noteIds = Array(allPickedNotes.keys)
        let pickedNoteEntities = Array(allPickedNotes.values)
        async let repliesTask = repliesByNote(noteIds: noteIds)
        async let startsTask = annotationStarts(for: pickedNoteEntities)
        let (repliesMap, startsMap) = try await (repliesTask, startsTask)

        var out: [Int: [TaskNote]] = [:]
        for (tid, rows) in picked {
            out[tid] = rows.map { n, forMe, dept, scope in
                let ver = Self.firstLink(n.links("note_links"), types: ["Version"])
                return TaskNote(
                    id: n.id,
                    author: n.linkName("created_by"),
                    created: n.string("created_at"),
                    content: n.string("content") ?? "",
                    version: Self.linkDisplayName(ver),
                    scope: scope,
                    forMe: forMe,
                    department: dept,
                    replies: repliesMap[n.id] ?? [],
                    attachments: Self.attachmentRefs(for: n, starts: startsMap)
                )
            }
        }
        return out
    }

    private static func versionTaskRef(_ v: SGEntity) -> TaskRef {
        let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue ?? -v.id
        let ent = v.link("entity")
        return TaskRef(id: tid, entityType: ent?["type"] as? String,
                       entityId: (ent?["id"] as? NSNumber)?.intValue,
                       entityName: linkDisplayName(ent))
    }

    private static func taskRef(_ t: SGEntity) -> TaskRef {
        let ent = t.link("entity")
        return TaskRef(id: t.id, entityType: ent?["type"] as? String,
                       entityId: (ent?["id"] as? NSNumber)?.intValue,
                       entityName: linkDisplayName(ent))
    }

    private static func noteAfter(_ version: SGEntity, notes: [TaskNote]) -> Bool {
        guard let vDate = dateOf(version),
              let latestMine = notes.first(where: \.isForMe)?.createdDate else { return false }
        return latestMine > vDate
    }

    // MARK: - Section Queries & Moves

    private func sectionItems(userId: Int, section: PageSectionDef) async throws -> [SGEntity] {
        let userRef: [String: Any] = ["type": "HumanUser", "id": userId]
        let entityType = section.kind == "task" ? "Task" : "Version"
        let ownerField = section.kind == "task" ? "task_assignees" : "user"
        let fields = section.kind == "task" ? Self.taskFields : Self.versionFields
        let filters: [Any] = [["project", "is", try projectRef()], [ownerField, "is", userRef]] + section.filters
        return try await find(entityType, filters: filters, fields: fields, sort: section.sort)
    }

    private func approvalsRows(userId: Int, section: PageSectionDef) async throws -> (page: [SGEntity], candidates: [SGEntity]) {
        let baseFilters = section.filters.filter { f in
            guard let arr = f as? [Any], let first = arr.first as? String else { return true }
            return first != "sg_task.Task.sg_status_list"
        }
        let combined = Self.approvalsPageStatuses + Self.movesToApprovals
        let expanded = PageSectionDef(
            id: section.id, title: section.title, kind: section.kind, withNotes: section.withNotes,
            grouping: section.grouping, sort: section.sort,
            filters: baseFilters + [["sg_task.Task.sg_status_list", "in", combined]]
        )
        let rows = try await sectionItems(userId: userId, section: expanded)
        let pageSet = Set(Self.approvalsPageStatuses)
        let page = rows.filter { pageSet.contains($0.string("sg_task.Task.sg_status_list") ?? "") }
        let candidates = rows.filter { !pageSet.contains($0.string("sg_task.Task.sg_status_list") ?? "") }
        return (page, candidates)
    }

    private func parkedAfterApproval(userId: Int, moved: [SGEntity]) async throws -> Set<Int> {
        guard !moved.isEmpty else { return [] }
        let tasks = moved.compactMap { $0.link("sg_task") }
        let versions = moved.map { ["type": "Version", "id": $0.id] as [String: Any] }
        guard let earliest = moved.compactMap({ v -> (Date, String)? in
            guard let iso = v.string("created_at"), let d = DateParsing.timestamp(iso) else { return nil }
            return (d, iso)
        }).min(by: { $0.0 < $1.0 })?.1 else { return [] }
        let filters: [String: Any] = [
            "logical_operator": "and",
            "conditions": [
                ["event_type", "in", ["Shotgun_Version_Change", "Shotgun_Task_Change"]],
                ["attribute_name", "is", "sg_status_list"],
                ["project", "is", try projectRef()],
                ["created_at", "greater_than", earliest],
                ["logical_operator": "or", "conditions": [["entity", "in", tasks], ["entity", "in", versions]]],
            ],
        ]
        let events = try await find("EventLogEntry", filters: filters,
                                    fields: ["entity", "user", "created_at"], sort: "-created_at", limit: 300)
        var approved: [Int: Date] = [:]
        var mine: [Int: Date] = [:]
        for e in events {
            guard let ent = e.link("entity"), let et = ent["type"] as? String,
                  let eid = (ent["id"] as? NSNumber)?.intValue,
                  let when = Self.dateOf(e) else { continue }
            if et == "Version" {
                if approved[eid] == nil { approved[eid] = when }
            } else if et == "Task", (e.link("user")?["id"] as? NSNumber)?.intValue == userId {
                if mine[eid] == nil { mine[eid] = when }
            }
        }
        var out = Set<Int>()
        for v in moved {
            guard let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue,
                  let myDate = mine[tid],
                  let appDate = approved[v.id] ?? Self.dateOf(v),
                  myDate > appDate else { continue }
            out.insert(v.id)
        }
        return out
    }

    private func buildSections(userId: Int, wanted: [PageSectionDef], includeInbox: Bool = false, inboxTasks: [TaskRef]? = nil) async throws -> ([PageSection], [NoteItem]?) {
        if wanted.isEmpty {
            let notes: [NoteItem]? = includeInbox ? try await inboxFeed(userId: userId, tasks: inboxTasks ?? []) : nil
            return ([], notes)
        }
        let wantedIDs = Set(wanted.map(\.id))
        let needOwnRevisions = wantedIDs.contains("pendingReview") && !wantedIDs.contains("revisions")

        // Step 1: fetch all section rows in parallel
        var rowsBySection: [String: [SGEntity]] = [:]
        var approvalCandidates: [SGEntity] = []
        var extraRevisions: [SGEntity] = []

        try await withThrowingTaskGroup(of: (String, [SGEntity], [SGEntity]).self) { group in
            for sec in wanted {
                group.addTask {
                    if sec.id == "approvals" {
                        let (page, cand) = try await self.approvalsRows(userId: userId, section: sec)
                        return (sec.id, page, cand)
                    } else {
                        let rows = try await self.sectionItems(userId: userId, section: sec)
                        return (sec.id, rows, [])
                    }
                }
            }
            if needOwnRevisions {
                group.addTask {
                    let userRef: [String: Any] = ["type": "HumanUser", "id": userId]
                    let rows = try await self.find("Task",
                                                   filters: [["project", "is", try self.projectRef()],
                                                             ["task_assignees", "is", userRef],
                                                             ["sg_status_list", "in", Self.revisionStatuses],
                                                             Self.notOmitted],
                                                   fields: ["id", "entity"])
                    return ("__revisions__", rows, [])
                }
            }
            for try await (id, rows, cand) in group {
                if id == "__revisions__" {
                    extraRevisions = rows
                } else {
                    rowsBySection[id] = rows
                    if id == "approvals" { approvalCandidates = cand }
                }
            }
        }

        let revisionsForPending = wantedIDs.contains("pendingReview")
            ? (needOwnRevisions ? extraRevisions : (rowsBySection["revisions"] ?? []))
            : []

        // Step 2: shared parallel fetch across all sections (and inbox in parallel!)
        let taskRows = wanted.filter { $0.kind == "task" }.flatMap { rowsBySection[$0.id] ?? [] }
        let inboxTaskRefs = inboxTasks ?? taskRows.map { Self.taskRef($0) }
        async let inboxTask: [NoteItem]? = includeInbox ? try await inboxFeed(userId: userId, tasks: inboxTaskRefs) : nil
        let versionRows = (rowsBySection["pendingReview"] ?? []) + (rowsBySection["approvals"] ?? []) + approvalCandidates
        var taskIDs = Set<Int>()
        for t in taskRows + revisionsForPending { taskIDs.insert(t.id) }
        for v in versionRows {
            if let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue { taskIDs.insert(tid) }
        }
        let taskIDList = Array(taskIDs)

        var shotIDs = Set<Int>()
        for t in taskRows + revisionsForPending {
            if (t.link("entity")?["type"] as? String) == "Shot", let sid = (t.link("entity")?["id"] as? NSNumber)?.intValue {
                shotIDs.insert(sid)
            }
        }
        for v in versionRows {
            if (v.link("entity")?["type"] as? String) == "Shot", let sid = (v.link("entity")?["id"] as? NSNumber)?.intValue {
                shotIDs.insert(sid)
            }
        }
        let shotRefs = shotIDs.map { ["type": "Shot", "id": $0] as [String: Any] }
        let shotKeys = Set(shotIDs.map { "Shot/\($0)" })

        var noteTaskRefs: [TaskRef] = []
        var seenNoteKeys = Set<String>()
        for sec in wanted where sec.withNotes {
            for t in rowsBySection[sec.id] ?? [] {
                let ref = Self.taskRef(t)
                if seenNoteKeys.insert(ref.noteKey).inserted { noteTaskRefs.append(ref) }
            }
        }
        for v in versionRows {
            let ref = Self.versionTaskRef(v)
            if seenNoteKeys.insert(ref.noteKey).inserted { noteTaskRefs.append(ref) }
        }
        for t in revisionsForPending {
            let ref = Self.taskRef(t)
            if seenNoteKeys.insert(ref.noteKey).inserted { noteTaskRefs.append(ref) }
        }

        var knownTags: [Int: [String]] = [:]
        for t in taskRows { knownTags[t.id] = Self.taskTags(t) }
        let missingTagIds = taskIDList.filter { knownTags[$0] == nil }

        let previewShotIds = Array(Set(taskRows.compactMap { t -> Int? in
            guard (t.link("entity")?["type"] as? String) == "Shot" else { return nil }
            return (t.link("entity")?["id"] as? NSNumber)?.intValue
        }))
        let readyRows = rowsBySection["ready"] ?? []
        var assetIds = Set<Int>()
        for v in (rowsBySection["approvals"] ?? []) + approvalCandidates {
            if (v.link("entity")?["type"] as? String) == "Asset", let aid = (v.link("entity")?["id"] as? NSNumber)?.intValue {
                assetIds.insert(aid)
            }
        }
        let assetRefs = assetIds.map { ["type": "Asset", "id": $0] as [String: Any] }

        let noteTaskRefsSnapshot = noteTaskRefs
        async let taskNamesTask = statusNames(for: "Task")
        async let versionNamesTask = statusNames(for: "Version")
        async let allVersionsTask = taskVersions(taskIds: taskIDList)
        async let sharedNotesTask = taskNotes(tasks: noteTaskRefsSnapshot, userId: userId, limit: 400 * max(wanted.count, 1))
        async let qcsTask = latestQCRenders(entities: shotRefs)
        async let cachesTask = publishedCaches(for: shotRefs)
        async let extraTagsTask = tagsByTask(taskIds: missingTagIds)
        async let previewsTask = previewVersions(for: previewShotIds)
        async let fxStatusTask = shadingFXStatus(tasks: readyRows)
        async let shadingTask = assetShading(assets: assetRefs)

        let (taskNames, versionNames, allVersions, sharedNotesByTask, qcs, caches, extraTags, previews, fxStatus, shading) =
            try await (taskNamesTask, versionNamesTask, allVersionsTask, sharedNotesTask, qcsTask, cachesTask, extraTagsTask, previewsTask, fxStatusTask, shadingTask)
        let upstream = readyRows.isEmpty ? [:] : (try await upstreamStates(tasks: readyRows, statusNames: taskNames))

        for (k, v) in extraTags { knownTags[k] = v }
        var notesByKey: [String: [TaskNote]] = [:]
        for ref in noteTaskRefs { notesByKey[ref.noteKey] = sharedNotesByTask[ref.id] ?? [] }

        let known = KnownProgress(
            versionTaskIDs: Set(taskIDList),
            versions: allVersions,
            playblasts: Self.latestPlayblasts(taskIds: taskIDList, from: allVersions),
            qcShotKeys: shotKeys,
            qcs: qcs,
            cacheShotKeys: shotKeys,
            caches: caches,
            tagTaskIDs: Set(knownTags.keys),
            tags: knownTags
        )

        // Step 3: moved approvals & moved pending
        let candTaskIds = approvalCandidates.compactMap { ($0.link("sg_task")?["id"] as? NSNumber)?.intValue }
        let latestCand = Self.latestTaskVersions(taskIds: candTaskIds, from: allVersions)
        var approved = approvalCandidates.filter { v in
            guard let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue else { return false }
            return latestCand[tid]?.id == v.id
        }
        approved = approved.filter { v in
            let ref = Self.versionTaskRef(v)
            return !Self.noteAfter(v, notes: notesByKey[ref.noteKey] ?? [])
        }
        let parked = try await parkedAfterApproval(userId: userId, moved: approved)
        approved = approved.filter { !parked.contains($0.id) }

        let goneTaskIds = Set(approved.compactMap { ($0.link("sg_task")?["id"] as? NSNumber)?.intValue })
        if !goneTaskIds.isEmpty {
            for sec in wanted where sec.kind == "task" {
                rowsBySection[sec.id] = (rowsBySection[sec.id] ?? []).filter { !goneTaskIds.contains($0.id) }
            }
        }

        let movedPendingRows: [SGEntity]
        if !revisionsForPending.isEmpty {
            let latestRev = Self.latestTaskVersions(taskIds: revisionsForPending.map(\.id), from: allVersions)
            let pendingIds = latestRev.values.compactMap { v -> Int? in
                guard v.string("sg_status_list") == "prew",
                      !(v.string("code") ?? "").lowercased().contains(Self.playblastCode) else { return nil }
                return v.id
            }
            movedPendingRows = pendingIds.isEmpty ? [] : (try await find("Version", filters: [["id", "in", pendingIds]], fields: Self.versionFields))
        } else {
            movedPendingRows = []
        }

        // Step 4: build each section
        var built: [PageSection] = []
        for sec in wanted {
            let moved: [SGEntity] = sec.id == "approvals" ? approved : (sec.id == "pendingReview" ? movedPendingRows : [])
            var rows = (rowsBySection[sec.id] ?? []) + moved
            if sec.id == "approvals" {
                var newest: [Int: SGEntity] = [:]
                for v in rows {
                    let k = (v.link("sg_task")?["id"] as? NSNumber)?.intValue ?? -v.id
                    if let cur = newest[k] {
                        if (Self.dateOf(v) ?? .distantPast) > (Self.dateOf(cur) ?? .distantPast) { newest[k] = v }
                    } else {
                        newest[k] = v
                    }
                }
                let keepIds = Set(newest.values.map(\.id))
                rows = rows.filter { keepIds.contains($0.id) }
            }

            // Collect notes for this section's rows (fetching any missing keys on demand like sgdata._notes_for)
            var rowNotes: [Int: [TaskNote]] = [:]
            if (sec.kind == "task" && sec.withNotes) || sec.kind == "version" {
                let refs = rows.map { sec.kind == "task" ? Self.taskRef($0) : Self.versionTaskRef($0) }
                var missingRefs: [TaskRef] = []
                var seenMissing = Set<String>()
                for ref in refs where notesByKey[ref.noteKey] == nil && seenMissing.insert(ref.noteKey).inserted {
                    missingRefs.append(ref)
                }
                if !missingRefs.isEmpty {
                    let extra = try await taskNotes(tasks: missingRefs, userId: userId, limit: 400)
                    for ref in missingRefs { notesByKey[ref.noteKey] = extra[ref.id] ?? [] }
                }
                for (row, ref) in zip(rows, refs) {
                    rowNotes[row.id] = notesByKey[ref.noteKey] ?? []
                }
                if sec.kind == "version", !moved.isEmpty {
                    let movedIds = Set(moved.map(\.id))
                    rows = rows.filter { v in !(movedIds.contains(v.id) && Self.noteAfter(v, notes: rowNotes[v.id] ?? [])) }
                }
            }

            // Next steps
            let steps: [Int: NextStep]
            switch sec.id {
            case "ready":
                let latest = Self.latestTaskVersions(taskIds: rows.map(\.id), from: allVersions)
                steps = Self.stepsForReady(tasks: rows, statusNames: taskNames, versions: latest, upstream: upstream, fxStatus: fxStatus)
            case "revisions":
                let latest = Self.latestTaskVersions(taskIds: rows.map(\.id), from: allVersions)
                steps = Self.stepsForRevisions(tasks: rows, notesByTask: rowNotes, versions: latest)
            case "pendingTech":
                steps = Self.stepsForPendingTech(tasks: rows)
            case "pendingReview":
                steps = Self.stepsForPendingReview(versions: rows)
            case "approvals":
                steps = stepsForApprovals(versions: rows, known: known, shading: shading)
            default:
                steps = [:]
            }

            if sec.id == "revisions" {
                rows = rows.filter { steps[$0.id]?.code != "resubmitted" }
            }

            // Progress checklists for non-approvals
            var checklists: [Int: [CheckLine]] = [:]
            if sec.id != "approvals" {
                var targets: [Int: (shotId: Int, taskId: Int)] = [:]
                for r in rows {
                    let ent = r.link("entity")
                    guard (ent?["type"] as? String) == "Shot", let sid = (ent?["id"] as? NSNumber)?.intValue else { continue }
                    let tid = sec.kind == "task" ? r.id : (r.link("sg_task")?["id"] as? NSNumber)?.intValue
                    if let tid { targets[r.id] = (sid, tid) }
                }
                checklists = try await progress(targets: targets, known: known)
            }

            // Gather thumb & strip URLs
            var thumbURLs: [Int: String] = [:]
            var thumbSources: [Int: String] = [:]
            var stripURLs: [Int: String] = [:]
            var stripMeta: [Int: (seconds: Double?, first: Int?)] = [:]

            for r in rows {
                let ent = r.link("entity")
                let entType = ent?["type"] as? String
                let entId = (ent?["id"] as? NSNumber)?.intValue
                if sec.kind == "task" {
                    let (tu, ts) = Self.taskThumb(r)
                    if let tu { thumbURLs[r.id] = tu }
                    if let ts { thumbSources[r.id] = ts }
                    if entType == "Shot", let sid = entId {
                        if let pb = previews[sid] {
                            if let pbt = pb.thumb { thumbURLs[r.id] = pbt; thumbSources[r.id] = "playblast" }
                            if let f = pb.frames, f > 0 { stripMeta[r.id] = (Double(f) / pb.fps, pb.firstFrame) }
                            if let s = pb.filmstrip ?? r.string("entity.Shot.filmstrip_image") { stripURLs[r.id] = s }
                        } else if let s = r.string("entity.Shot.filmstrip_image") {
                            stripURLs[r.id] = s
                        }
                    }
                } else {
                    if let img = r.string("image") { thumbURLs[r.id] = img; thumbSources[r.id] = "version" }
                    if entType != "Asset", let s = r.string("filmstrip_image") { stripURLs[r.id] = s }
                    if let f = r.int("frame_count"), f > 0 {
                        let fps = (r.attributes["sg_uploaded_movie_frame_rate"] as? NSNumber)?.doubleValue ?? 24
                        stripMeta[r.id] = (Double(f) / (fps > 0 ? fps : 24), r.int("sg_first_frame"))
                    }
                }
            }

            let thumbList = Array(thumbURLs.values)
            let stripList = Array(stripURLs.values)
            async let fetchedThumbs = fetchImages(thumbList, subdir: "cache/thumbs")
            async let fetchedStrips = fetchImages(stripList, subdir: "cache/filmstrips")
            let (thumbs, strips) = await (fetchedThumbs, fetchedStrips)

            let items: [Item] = rows.map { r in
                let ent = r.link("entity")
                let entType = ent?["type"] as? String
                let entId = (ent?["id"] as? NSNumber)?.intValue
                let entName = Self.linkDisplayName(ent)
                let taskId = sec.kind == "task" ? r.id : (r.link("sg_task")?["id"] as? NSNumber)?.intValue
                let pbAt = taskId.flatMap { known.playblasts[$0]?.string("created_at") }
                var nextStep = steps[r.id]
                if var ns = nextStep, (ns.checklist ?? []).isEmpty, let cl = checklists[r.id], !cl.isEmpty {
                    ns = NextStep(text: ns.text, tone: ns.tone, detail: ns.detail, checklist: cl, qcAt: ns.qcAt, code: ns.code)
                    nextStep = ns
                }
                let ep = r.linkName("entity.Shot.sg_episode") ?? r.linkName("entity.Asset.sg_episode_debut")
                let shotEp = r.linkName("entity.Shot.sg_episode")
                if sec.kind == "task" {
                    let st = r.string("sg_status_list")
                    let content = r.string("content")
                    let estMins = (r.attributes["est_in_mins"] as? NSNumber)?.doubleValue
                    let fxTags = Self.taskTags(r)
                    let shotTags = r.links("entity.Shot.tags").compactMap { $0["name"] as? String }
                    let subtitle = [entType, content].compactMap { $0 }.joined(separator: " · ")
                    return Item(
                        id: r.id, entityKind: "Task", linkType: entType, taskName: content,
                        linkId: entId, linkName: entName, shading: nil, title: entName, subtitle: subtitle,
                        status: st, statusName: st.map { taskNames[$0] ?? $0 },
                        bidDays: estMins.map { $0 > 0 ? $0 / 480.0 : nil } ?? nil,
                        due: r.string("due_date"), wipDue: r.string("sg_wip_due_date"), created: nil,
                        episode: ep, shotEpisode: shotEp, tags: fxTags + shotTags, fxTags: fxTags,
                        cutDuration: r.int("entity.Shot.sg_cut_duration"),
                        cutOrder: r.int("entity.Shot.sg_cut_order"),
                        taskStatusName: nil, taskId: nil, taskStatus: nil,
                        thumb: thumbURLs[r.id].flatMap { thumbs[$0] }, thumbSource: thumbSources[r.id],
                        filmstrip: stripURLs[r.id].flatMap { strips[$0] },
                        filmstripSeconds: stripMeta[r.id]?.seconds,
                        filmstripFirstFrame: stripMeta[r.id]?.first,
                        notes: rowNotes[r.id] ?? [], nextStep: nextStep, playblastAt: pbAt, lookup: nil
                    )
                } else {
                    let st = r.string("sg_status_list")
                    let ts = r.string("sg_task.Task.sg_status_list")
                    return Item(
                        id: r.id, entityKind: "Version", linkType: entType, taskName: nil,
                        linkId: entId, linkName: entName, shading: nil, title: r.string("code"), subtitle: entName ?? "",
                        status: st, statusName: st.map { versionNames[$0] ?? $0 },
                        bidDays: nil, due: nil, wipDue: nil, created: r.string("created_at"),
                        episode: ep, shotEpisode: shotEp, tags: [], fxTags: nil,
                        cutDuration: nil, cutOrder: r.int("entity.Shot.sg_cut_order"),
                        taskStatusName: ts.map { taskNames[$0] ?? $0 }, taskId: taskId, taskStatus: ts,
                        thumb: thumbURLs[r.id].flatMap { thumbs[$0] }, thumbSource: thumbSources[r.id],
                        filmstrip: stripURLs[r.id].flatMap { strips[$0] },
                        filmstripSeconds: stripMeta[r.id]?.seconds,
                        filmstripFirstFrame: stripMeta[r.id]?.first,
                        notes: rowNotes[r.id] ?? [], nextStep: nextStep, playblastAt: pbAt, lookup: nil
                    )
                }
            }

            built.append(PageSection(id: sec.id, title: sec.title, kind: sec.kind, grouping: sec.grouping, items: items))
        }

        // moved_kickbacks: move kicked-back Ready items to Revisions when both are built together
        if let readyIdx = built.firstIndex(where: { $0.id == "ready" }),
           let revIdx = built.firstIndex(where: { $0.id == "revisions" }) {
            let kicked: (Item) -> Bool = { item in
                let code = item.nextStep?.code ?? ""
                return code == "qc_kickback" || code.hasPrefix("kickback_")
            }
            let moving = built[readyIdx].items.filter(kicked)
            if !moving.isEmpty {
                let r = built[readyIdx]
                let v = built[revIdx]
                built[readyIdx] = PageSection(id: r.id, title: r.title, kind: r.kind, grouping: r.grouping,
                                              items: r.items.filter { !kicked($0) })
                built[revIdx] = PageSection(id: v.id, title: v.title, kind: v.kind, grouping: v.grouping,
                                            items: v.items + moving)
            }
        }
        let notes = try await inboxTask
        return (built, notes)
    }

    // MARK: - Inbox Feed

    private func groupsOf(userId: Int) async throws -> Set<Int> {
        if let hit = userGroupsCache[userId] { return hit }
        let rows = try await find("Group", filters: [["users", "is", ["type": "HumanUser", "id": userId]]], fields: ["code"])
        let ids = Set(rows.map(\.id))
        userGroupsCache[userId] = ids
        return ids
    }

    private func inboxNotes(userId: Int, tasks: [TaskRef], limit: Int = 100) async throws -> [SGEntity] {
        let userRef: [String: Any] = ["type": "HumanUser", "id": userId]
        var orConds: [Any] = [
            ["addressings_to", "is", userRef],
            ["addressings_cc", "is", userRef],
        ]
        let taskRefs = tasks.filter { $0.id > 0 }.map { ["type": "Task", "id": $0.id] as [String: Any] }
        if !taskRefs.isEmpty { orConds.append(["tasks", "in", taskRefs]) }
        var seen = Set<String>()
        var linkRefs: [[String: Any]] = []
        for t in tasks {
            if let et = t.entityType, let eid = t.entityId, seen.insert("\(et)/\(eid)").inserted {
                linkRefs.append(["type": et, "id": eid])
            }
        }
        if !linkRefs.isEmpty { orConds.append(["note_links", "in", linkRefs]) }
        let filters: [String: Any] = ["logical_operator": "or", "conditions": orConds]
        return try await find("Note", filters: filters, fields: Self.noteFields, sort: "-created_at", limit: limit)
    }

    func inboxFeed(userId: Int, tasks: [TaskRef], days: Int = inboxDays) async throws -> [NoteItem] {
        let userRef: [String: Any] = ["type": "HumanUser", "id": userId]
        let sinceISO = Self.isoDaysAgo(days)
        let since90ISO = Self.isoDaysAgo(90)

        async let followedTask = following(userId: userId)
        async let notesTask = inboxNotes(userId: userId, tasks: tasks)
        async let myGroupsTask = groupsOf(userId: userId)
        let (followed, initialNotes, myGroups) = try await (followedTask, notesTask, myGroupsTask)

        let fNotes = followed.filter { $0.type == "Note" }.map(\.id)
        let fTasks = followed.filter { $0.type == "Task" }.map { ["type": "Task", "id": $0.id] as [String: Any] }
        var notesById = Dictionary(uniqueKeysWithValues: initialNotes.map { ($0.id, $0) })
        let moreNoteIds = fNotes.filter { notesById[$0] == nil }
        let replyTargetIds = Array(Set(fNotes).union(notesById.keys))

        async let moreNotesTask: [SGEntity] = moreNoteIds.isEmpty ? [] : find(
            "Note", filters: [["id", "in", moreNoteIds], ["created_at", "greater_than", sinceISO]], fields: Self.noteFields)
        async let repliesTask: [SGEntity] = replyTargetIds.isEmpty ? [] : find(
            "Reply",
            filters: [["entity", "in", replyTargetIds.map { ["type": "Note", "id": $0] as [String: Any] }],
                      ["created_at", "greater_than", sinceISO],
                      ["user", "is_not", userRef]],
            fields: ["entity", "user", "created_at", "content"], sort: "-created_at")
        async let versionsTask: [SGEntity] = fTasks.isEmpty ? [] : find(
            "Version",
            filters: [["sg_task", "in", fTasks], ["created_at", "greater_than", since90ISO]],
            fields: ["code", "entity", "user", "created_at", "sg_task", "filmstrip_image"])

        let (moreNotes, replyRows, followedVersions) = try await (moreNotesTask, repliesTask, versionsTask)
        for n in moreNotes { notesById[n.id] = n }

        var newestReply: [Int: SGEntity] = [:]
        for r in replyRows {
            if let nid = (r.link("entity")?["id"] as? NSNumber)?.intValue, newestReply[nid] == nil {
                newestReply[nid] = r
            }
        }
        let missingNoteIds = newestReply.keys.filter { notesById[$0] == nil }
        if !missingNoteIds.isEmpty {
            let extra = try await find("Note", filters: [["id", "in", Array(missingNoteIds)]], fields: Self.noteFields)
            for n in extra { notesById[n.id] = n }
        }

        // Activity rows (status changes + new versions on followed tasks)
        let versionById = Dictionary(uniqueKeysWithValues: followedVersions.map { ($0.id, $0) })
        var eventRows: [SGEntity] = []
        if !fTasks.isEmpty {
            var entityOr: [Any] = [["entity", "in", fTasks]]
            if !followedVersions.isEmpty {
                entityOr.append(["entity", "in", followedVersions.map { ["type": "Version", "id": $0.id] as [String: Any] }])
            }
            let evFilters: [String: Any] = [
                "logical_operator": "and",
                "conditions": [
                    ["event_type", "in", ["Shotgun_Version_Change", "Shotgun_Task_Change"]],
                    ["attribute_name", "is", "sg_status_list"],
                    ["project", "is", try projectRef()],
                    ["created_at", "greater_than", sinceISO],
                    ["user", "is_not", userRef],
                    ["logical_operator": "or", "conditions": entityOr],
                ],
            ]
            eventRows = try await find("EventLogEntry", filters: evFilters,
                                       fields: ["entity", "user", "created_at", "meta"], sort: "-created_at", limit: 300)
        }

        var activityTaskIds = Set<Int>()
        for e in eventRows {
            if (e.link("entity")?["type"] as? String) == "Task", let tid = (e.link("entity")?["id"] as? NSNumber)?.intValue {
                activityTaskIds.insert(tid)
            }
        }
        for v in followedVersions {
            if let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue { activityTaskIds.insert(tid) }
        }

        let allNotes = Array(notesById.values)
        let noteVersionIds = Array(Set(allNotes.flatMap { $0.links("note_links").compactMap {
            ($0["type"] as? String) == "Version" ? ($0["id"] as? NSNumber)?.intValue : nil
        } }))

        let activityTaskIdList = Array(activityTaskIds)
        async let taskInfoRows: [SGEntity] = activityTaskIdList.isEmpty ? [] : find(
            "Task", filters: [["id", "in", activityTaskIdList]], fields: ["content", "entity"])
        async let noteVersionRows: [SGEntity] = noteVersionIds.isEmpty ? [] : find(
            "Version", filters: [["id", "in", noteVersionIds]], fields: ["sg_task", "user"])
        async let taskStatusTask = statusNames(for: "Task")
        async let versionStatusTask = statusNames(for: "Version")
        let (taskInfos, noteVersions, taskStatusNames, versionStatusNames) =
            try await (taskInfoRows, noteVersionRows, taskStatusTask, versionStatusTask)

        let taskInfoById = Dictionary(uniqueKeysWithValues: taskInfos.map { ($0.id, $0) })
        let myTaskIds = Set(tasks.map(\.id))
        let myEntityKeys = Set(tasks.compactMap { t in t.entityType.flatMap { et in t.entityId.map { "\(et)/\($0)" } } })
        let myVersionIds = Set(noteVersions.compactMap { v -> Int? in
            let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue
            let uid = (v.link("user")?["id"] as? NSNumber)?.intValue
            return (tid.map { myTaskIds.contains($0) } == true || uid == userId) ? v.id : nil
        })

        enum FeedEntry {
            case note(SGEntity, activity: String, lastReply: SGEntity?, audience: String?)
            case activity(id: Int, kind: String, when: String, who: String, subject: String, content: String,
                          entity: [String: Any]?, version: [String: Any]?, statusFrom: String?, statusTo: String?, target: LinkRef?)

            var sortKey: String {
                switch self {
                case .note(_, let act, _, _): return act
                case .activity(_, _, let when, _, _, _, _, _, _, _, _): return when
                }
            }
        }

        var entries: [FeedEntry] = []
        for n in allNotes {
            let to = n.links("addressings_to")
            let cc = n.links("addressings_cc")
            let isToMe = to.contains { ($0["type"] as? String) == "HumanUser" && ($0["id"] as? NSNumber)?.intValue == userId }
            let isToMyGroupOnMyEntity = to.contains { ($0["type"] as? String) == "Group" && ($0["id"] as? NSNumber).map { myGroups.contains($0.intValue) } == true }
                && n.links("note_links").contains {
                    guard let et = $0["type"] as? String, let eid = ($0["id"] as? NSNumber)?.intValue else { return false }
                    return myEntityKeys.contains("\(et)/\(eid)")
                }
            let isCC = cc.contains { ($0["type"] as? String) == "HumanUser" && ($0["id"] as? NSNumber)?.intValue == userId }
            let onMyTask = n.links("tasks").contains { ($0["id"] as? NSNumber).map { myTaskIds.contains($0.intValue) } == true }
                || n.links("note_links").contains { ($0["type"] as? String) == "Version" && ($0["id"] as? NSNumber).map { myVersionIds.contains($0.intValue) } == true }
            let aud: String? = (isToMe || isToMyGroupOnMyEntity) ? "you" : (isCC ? "cc" : (onMyTask ? "task" : nil))
            let lr = newestReply[n.id]
            let nCreated = n.string("created_at") ?? ""
            let rCreated = lr?.string("created_at") ?? ""
            let nDate = DateParsing.timestamp(nCreated) ?? .distantPast
            let rDate = DateParsing.timestamp(rCreated) ?? .distantPast
            let act = rDate > nDate ? rCreated : nCreated
            entries.append(.note(n, activity: act, lastReply: lr, audience: aud))
        }

        let cutoffDate = Date().addingTimeInterval(-Double(days) * 86_400)
        for e in eventRows {
            guard let ref = e.link("entity"), let et = ref["type"] as? String,
                  let eid = (ref["id"] as? NSNumber)?.intValue,
                  let when = e.string("created_at") else { continue }
            let meta = e.dict("meta") ?? [:]
            let old = meta["old_value"] as? String
            let new = meta["new_value"] as? String
            let who = e.linkName("user") ?? "Automation"
            let names = et == "Task" ? taskStatusNames : versionStatusNames
            let oldLabel = old.map { names[$0] ?? $0 } ?? "None"
            let newLabel = new.map { names[$0] ?? $0 } ?? "None"
            let entityLink: [String: Any]?
            let versionLink: [String: Any]?
            let targetName: String?
            if et == "Version" {
                let v = versionById[eid]
                entityLink = v?.link("entity")
                let vName = v?.string("code") ?? Self.linkDisplayName(ref)
                versionLink = ["type": "Version", "id": eid, "name": vName ?? ""]
                targetName = vName
            } else {
                entityLink = taskInfoById[eid]?.link("entity")
                versionLink = nil
                targetName = taskInfoById[eid]?.string("content")
            }
            entries.append(.activity(
                id: Self.eventIdOffset + e.id, kind: "status", when: when, who: who,
                subject: "\(who) changed the status of this \(et)",
                content: "\(oldLabel) → \(newLabel)",
                entity: entityLink, version: versionLink, statusFrom: old, statusTo: new,
                target: LinkRef(type: et, id: eid, name: targetName, thumb: nil)
            ))
        }
        for v in followedVersions {
            guard (v.link("user")?["id"] as? NSNumber)?.intValue != userId,
                  let when = v.string("created_at"), let d = DateParsing.timestamp(when), d >= cutoffDate else { continue }
            let who = v.linkName("user") ?? "Automation"
            let ent = v.link("entity")
            let et = ent?["type"] as? String ?? "Shot"
            let code = v.string("code") ?? ""
            entries.append(.activity(
                id: 2 * Self.eventIdOffset + v.id, kind: "version", when: when, who: who,
                subject: "\(who) created a Version on this \(et)", content: code,
                entity: ent, version: ["type": "Version", "id": v.id, "name": code],
                statusFrom: nil, statusTo: nil, target: nil
            ))
        }

        let top = Array(entries.sorted {
            (DateParsing.timestamp($0.sortKey) ?? .distantPast) > (DateParsing.timestamp($1.sortKey) ?? .distantPast)
        }.prefix(Self.inboxSize))

        // Gather all linked Shot/Asset/Version ids for thumbnails + strips + note threads
        var refsByType: [String: Set<Int>] = [:]
        var shownNoteEntities: [SGEntity] = []
        var noteIdsWithReplies: [Int] = []
        var shotVersionIds = Set<Int>()
        var activityVersionIds = Set<Int>()
        for entry in top {
            switch entry {
            case .note(let n, _, _, _):
                shownNoteEntities.append(n)
                if !n.links("replies").isEmpty { noteIdsWithReplies.append(n.id) }
                let ent = Self.firstLink(n.links("note_links"), types: ["Shot", "Asset"])
                let ver = Self.firstLink(n.links("note_links"), types: ["Version"])
                if let ent, let t = ent["type"] as? String, let id = (ent["id"] as? NSNumber)?.intValue {
                    refsByType[t, default: []].insert(id)
                }
                if let ver, let id = (ver["id"] as? NSNumber)?.intValue {
                    refsByType["Version", default: []].insert(id)
                    if (ent?["type"] as? String) != "Asset" { shotVersionIds.insert(id) }
                }
            case .activity(_, _, _, _, _, _, let ent, let ver, _, _, _):
                if let ent, let t = ent["type"] as? String, let id = (ent["id"] as? NSNumber)?.intValue {
                    refsByType[t, default: []].insert(id)
                }
                if let ver, let id = (ver["id"] as? NSNumber)?.intValue {
                    refsByType["Version", default: []].insert(id)
                    activityVersionIds.insert(id)
                }
            }
        }

        let refsSnapshot = refsByType
        let replyNoteIdsSnapshot = noteIdsWithReplies
        let shownNotesSnapshot = shownNoteEntities
        async let threadsTask = repliesByNote(noteIds: replyNoteIdsSnapshot)
        async let startsTask = annotationStarts(for: shownNotesSnapshot)
        async let imagesByKeyTask: ([String: String], [Int: String]) = {
            var imgMap: [String: String] = [:]
            var stripMap: [Int: String] = [:]
            try await withThrowingTaskGroup(of: (String, [SGEntity]).self) { group in
                for (t, ids) in refsSnapshot where !ids.isEmpty {
                    let fields = t == "Version" ? ["image", "filmstrip_image"] : ["image"]
                    group.addTask { (t, try await self.find(t, filters: [["id", "in", Array(ids)]], fields: fields)) }
                }
                for try await (t, rows) in group {
                    for r in rows {
                        if let img = r.string("image") { imgMap["\(t)/\(r.id)"] = img }
                        if t == "Version", let fs = r.string("filmstrip_image") { stripMap[r.id] = fs }
                    }
                }
            }
            return (imgMap, stripMap)
        }()

        let (threads, starts, (imgMap, stripMap)) = try await (threadsTask, startsTask, imagesByKeyTask)
        var allStripURLs: [String] = []
        for vid in shotVersionIds { if let s = stripMap[vid] { allStripURLs.append(s) } }
        for vid in activityVersionIds {
            if let s = versionById[vid]?.string("filmstrip_image") ?? stripMap[vid] {
                allStripURLs.append(s)
            }
        }
        let stripURLsSnapshot = allStripURLs

        async let thumbsTask = fetchImages(Array(imgMap.values), subdir: "cache/thumbs")
        async let stripsTask = fetchImages(stripURLsSnapshot, subdir: "cache/filmstrips")
        let (thumbs, strips) = await (thumbsTask, stripsTask)

        func makeLinkRef(_ raw: [String: Any]?) -> LinkRef? {
            guard let raw, let t = raw["type"] as? String, let id = (raw["id"] as? NSNumber)?.intValue else { return nil }
            let thumb = imgMap["\(t)/\(id)"].flatMap { thumbs[$0] }
            return LinkRef(type: t, id: id, name: Self.linkDisplayName(raw), thumb: thumb)
        }

        return top.map { entry in
            switch entry {
            case .note(let n, let act, let lr, let aud):
                let ent = Self.firstLink(n.links("note_links"), types: ["Shot", "Asset"])
                let ver = Self.firstLink(n.links("note_links"), types: ["Version"])
                let vid = (ver?["id"] as? NSNumber)?.intValue
                let strip = (vid.flatMap { shotVersionIds.contains($0) ? stripMap[$0] : nil }).flatMap { strips[$0] }
                let lastRep = lr.map { NoteReply(author: $0.linkName("user"), created: $0.string("created_at"), content: $0.string("content") ?? "") }
                return NoteItem(
                    id: n.id, subject: n.string("subject") ?? "", content: n.string("content") ?? "",
                    author: n.linkName("created_by"), created: n.string("created_at"),
                    links: n.links("note_links").compactMap { Self.linkDisplayName($0) },
                    replies: n.links("replies").count, playlist: n.linkName("playlist"),
                    status: n.string("sg_status_list"), entity: makeLinkRef(ent), version: makeLinkRef(ver),
                    filmstrip: strip, thread: threads[n.id] ?? [], attachments: Self.attachmentRefs(for: n, starts: starts),
                    lastReply: lastRep, activity: act.isEmpty ? nil : act,
                    kind: nil, statusFrom: nil, statusTo: nil, target: nil, audience: aud
                )
            case .activity(let id, let kind, let when, let who, let subject, let content, let ent, let ver, let sf, let st, let target):
                let vid = (ver?["id"] as? NSNumber)?.intValue
                let strip = (vid.flatMap { versionById[$0]?.string("filmstrip_image") ?? stripMap[$0] }).flatMap { strips[$0] }
                let links = [ent, ver].compactMap { Self.linkDisplayName($0) }
                return NoteItem(
                    id: id, subject: subject, content: content, author: who, created: when,
                    links: links, replies: 0, playlist: nil, status: nil,
                    entity: makeLinkRef(ent), version: makeLinkRef(ver), filmstrip: strip,
                    thread: [], attachments: nil, lastReply: nil, activity: when,
                    kind: kind, statusFrom: sf, statusTo: st, target: target, audience: nil
                )
            }
        }
    }

    // MARK: - Lookup (`--lookup`)

    func lookup(entityType: String, entityId: Int) async throws -> Item {
        guard entityType == "Shot" || entityType == "Asset" else {
            throw ClientError.invalidArgument("Can't look up a \(entityType)")
        }
        let user = try await currentUser()
        let ref: [String: Any] = ["type": entityType, "id": entityId]
        let entityFields = entityType == "Shot"
            ? ["code", "sg_status_list", "image", "filmstrip_image", "sg_episode", "sg_cut_order", "sg_cut_duration", "tags"]
            : ["code", "sg_status_list", "image", "sg_episode_debut", "tags"]

        async let entityTask = findOne(entityType, filters: [["id", "is", entityId]], fields: entityFields)
        async let tasksTask = find("Task", filters: [["entity", "is", ref]], fields: Self.taskFields + ["task_assignees", "step.Step.code"])
        async let taskNamesTask = statusNames(for: "Task")
        let (entityOpt, tasks, taskNames) = try await (entityTask, tasksTask, taskNamesTask)
        guard let entity = entityOpt, let code = entity.string("code") else {
            throw ClientError.invalidArgument("No \(entityType) \(entityId)")
        }

        let fx = tasks.first { ($0.string("content") ?? "").lowercased() == "fx" }
            ?? tasks.first { ($0.string("step.Step.code") ?? "") == "FX" && ($0.string("content") ?? "").lowercased() != "fxshading" }
        let assignees = fx?.links("task_assignees") ?? []
        let artists = assignees.compactMap { $0["name"] as? String }
        let mine = assignees.contains { ($0["id"] as? NSNumber)?.intValue == user.id }
        let taskId = fx?.id

        let noteRef = TaskRef(id: taskId ?? -entityId, entityType: entityType, entityId: entityId, entityName: code)
        async let notesTask = taskNotes(tasks: [noteRef], userId: user.id, perGroup: 25)
        async let checklistTask: [CheckLine] = {
            guard entityType == "Shot", let tid = taskId else { return [] }
            let tagsKnown: [Int: [String]] = fx.map { [tid: Self.taskTags($0)] } ?? [:]
            let known = KnownProgress(versionTaskIDs: [], versions: [], playblasts: [:], qcShotKeys: [], qcs: [:],
                                      cacheShotKeys: [], caches: [:], tagTaskIDs: Set(tagsKnown.keys), tags: tagsKnown)
            return (try await self.progress(targets: [0: (entityId, tid)], known: known))[0] ?? []
        }()
        async let pbTask: PreviewInfo? = entityType == "Shot" ? (try await previewVersions(for: [entityId]))[entityId] : nil
        let (notesMap, checklist, pb) = try await (notesTask, checklistTask, pbTask)

        var thumbURL = fx.map { Self.taskThumb($0).url } ?? entity.string("image")
        var thumbSource = fx.map { Self.taskThumb($0).source } ?? (entity.string("image") != nil ? entityType.lowercased() : nil)
        var stripURL = entityType == "Shot" ? entity.string("filmstrip_image") : nil
        var stripSeconds: Double?
        var stripFirst: Int?
        if let pb {
            if let s = pb.filmstrip { stripURL = s }
            if let t = pb.thumb { thumbURL = t; thumbSource = "playblast" }
            if let f = pb.frames, f > 0 { stripSeconds = Double(f) / pb.fps; stripFirst = pb.firstFrame }
        }

        let finalThumbURL = thumbURL
        let finalStripURL = stripURL
        async let thumbs = fetchImages([finalThumbURL], subdir: "cache/thumbs")
        async let strips = fetchImages([finalStripURL], subdir: "cache/filmstrips")
        let (thumbMap, stripMap) = await (thumbs, strips)

        let who = artists.isEmpty ? "nobody" : artists.joined(separator: ", ")
        let fxDetail: String = if let fx, let st = fx.string("sg_status_list") {
            "FX: \(who) · \(taskNames[st] ?? st)"
        } else {
            "No FX task on this \(entityType.lowercased())"
        }
        let nextStep = NextStep(
            text: mine ? "Your FX task, not in your lists" : "Not assigned to you",
            tone: "info", detail: fxDetail, checklist: checklist, code: nil
        )
        let lookupInfo = LookupInfo(mine: mine, fxArtists: artists)

        if let fx {
            let st = fx.string("sg_status_list")
            let estMins = (fx.attributes["est_in_mins"] as? NSNumber)?.doubleValue
            let fxTags = Self.taskTags(fx)
            let shotTags = fx.links("entity.Shot.tags").compactMap { $0["name"] as? String }
            let ep = fx.linkName("entity.Shot.sg_episode") ?? fx.linkName("entity.Asset.sg_episode_debut")
            return Item(
                id: fx.id, entityKind: "Task", linkType: entityType, taskName: fx.string("content"),
                linkId: entityId, linkName: code, shading: nil, title: code,
                subtitle: [entityType, fx.string("content")].compactMap { $0 }.joined(separator: " · "),
                status: st, statusName: st.map { taskNames[$0] ?? $0 },
                bidDays: estMins.map { $0 > 0 ? $0 / 480.0 : nil } ?? nil,
                due: fx.string("due_date"), wipDue: fx.string("sg_wip_due_date"), created: nil,
                episode: ep, shotEpisode: fx.linkName("entity.Shot.sg_episode"),
                tags: fxTags + shotTags, fxTags: fxTags,
                cutDuration: fx.int("entity.Shot.sg_cut_duration"), cutOrder: fx.int("entity.Shot.sg_cut_order"),
                taskStatusName: nil, taskId: nil, taskStatus: nil,
                thumb: thumbURL.flatMap { thumbMap[$0] }, thumbSource: thumbSource,
                filmstrip: stripURL.flatMap { stripMap[$0] },
                filmstripSeconds: stripSeconds, filmstripFirstFrame: stripFirst,
                notes: notesMap[fx.id] ?? [], nextStep: nextStep, playblastAt: nil, lookup: lookupInfo
            )
        } else {
            let names = try await statusNames(for: entityType)
            let st = entity.string("sg_status_list")
            let ep = entity.linkName("sg_episode") ?? entity.linkName("sg_episode_debut")
            return Item(
                id: entityId, entityKind: entityType, linkType: entityType, taskName: nil,
                linkId: entityId, linkName: code, shading: nil, title: code, subtitle: entityType,
                status: st, statusName: st.map { names[$0] ?? $0 },
                bidDays: nil, due: nil, wipDue: nil, created: nil,
                episode: ep, shotEpisode: entity.linkName("sg_episode"),
                tags: entity.links("tags").compactMap { $0["name"] as? String }, fxTags: nil,
                cutDuration: entity.int("sg_cut_duration"), cutOrder: entity.int("sg_cut_order"),
                taskStatusName: nil, taskId: nil, taskStatus: nil,
                thumb: thumbURL.flatMap { thumbMap[$0] }, thumbSource: thumbSource,
                filmstrip: stripURL.flatMap { stripMap[$0] },
                filmstripSeconds: stripSeconds, filmstripFirstFrame: stripFirst,
                notes: notesMap[-entityId] ?? [], nextStep: nextStep, playblastAt: nil, lookup: lookupInfo
            )
        }
    }

    // MARK: - Top-level Dashboard Patch (full / section / inbox refresh)

    func dashboardPatch(sectionIDs: [String]?, includeInbox: Bool, inboxTasks: [TaskRef]? = nil) async throws -> DashboardPatch {
        let callsBefore = apiCalls
        let site = try siteURL()
        let user = try await currentUser()
        let wanted: [PageSectionDef]
        if let sectionIDs {
            let set = Set(sectionIDs)
            wanted = Self.pageSections.filter { set.contains($0.id) }
        } else {
            wanted = Self.pageSections
        }
        let (sections, notes) = try await buildSections(userId: user.id, wanted: wanted, includeInbox: includeInbox, inboxTasks: inboxTasks)
        return DashboardPatch(
            site: site,
            user: user.string("name") ?? "",
            sections: sections,
            notes: notes,
            apiCalls: apiCalls - callsBefore
        )
    }
}

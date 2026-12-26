import CryptoKit
import Foundation

struct ResolvedLink: Sendable {
    let type: String
    let id: Int
    let code: String
    let version: Int?
    let versionCode: String?
    let note: Int?
}

// MARK: - Wave 2 Native ShotGrid Endpoints
// Covers: --preview, --media, --timeline, --people, --replies, --resolve, --qc-versions, --past-work

extension ShotGridClient {
    private static let mediaVersionFields = [
        "code", "sg_status_list", "created_at", "user", "image",
        "sg_task.Task.content", "sg_task.Task.step.Step.code",
        "sg_uploaded_movie", "sg_uploaded_movie_mp4", "sg_uploaded_movie_frame_rate",
        "frame_count", "sg_first_frame", "filmstrip_image",
    ]
    private static let shotTrackOrder = ["Animation", "Anim QC", "FX", "FX QC", "QC Renders", "Comp", "Layout", "Other"]
    private static let assetTrackOrder = ["Design"]

    // MARK: - Shared Image/Filmstrip Disk Cache

    nonisolated static func thumbFile(for urlString: String, folder: URL) -> URL {
        let path = URLComponents(string: urlString)?.percentEncodedPath ?? urlString
        let digest = Insecure.SHA1.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("\(digest.prefix(20)).jpg")
    }

    /// Downloads missing HTTP image URLs into `cache/<subdir>` concurrently (capped at 8 workers),
    /// reusing the exact SHA-1 filename scheme as `sgdata.py`.
    func fetchImages(_ urls: [String?], subdir: String = "cache/thumbs") async -> [String: String] {
        let folder = root.appendingPathComponent(subdir)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unique = Array(Set(urls.compactMap { u -> String? in
            guard let u, u.hasPrefix("http") else { return nil }
            return u
        }))
        guard !unique.isEmpty else { return [:] }
        var out: [String: String] = [:]
        var toFetch: [(String, URL, String)] = []
        for urlStr in unique {
            let target = Self.thumbFile(for: urlStr, folder: folder)
            let rel = "\(subdir)/\(target.lastPathComponent)"
            if FileManager.default.fileExists(atPath: target.path) {
                out[urlStr] = rel
            } else {
                toFetch.append((urlStr, target, rel))
            }
        }
        guard !toFetch.isEmpty else { return out }
        let sess = session
        let maxConcurrent = 8
        await withTaskGroup(of: (String, String?).self) { group in
            var idx = 0
            func enqueueNext() {
                guard idx < toFetch.count else { return }
                let (urlStr, target, rel) = toFetch[idx]
                idx += 1
                group.addTask {
                    guard let url = URL(string: urlStr) else { return (urlStr, nil) }
                    let tmp = folder.appendingPathComponent("\(target.deletingPathExtension().lastPathComponent).\(UUID().uuidString).part")
                    do {
                        let (data, resp) = try await sess.data(from: url)
                        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return (urlStr, nil) }
                        try data.write(to: tmp, options: .atomic)
                        guard Darwin.rename(tmp.path, target.path) == 0 else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                        }
                        return (urlStr, rel)
                    } catch {
                        try? FileManager.default.removeItem(at: tmp)
                        return (urlStr, nil)
                    }
                }
            }
            for _ in 0..<min(maxConcurrent, toFetch.count) { enqueueNext() }
            for await (u, rel) in group {
                if let rel { out[u] = rel }
                enqueueNext()
            }
        }
        return out
    }

    // MARK: - Media & Preview (`--preview`, `--media`)

    private static func mediaTrack(for v: SGEntity, entityType: String) -> String? {
        let code = (v.string("code") ?? "").lowercased()
        let rawStep = v.string("sg_task.Task.step.Step.code") ?? ""
        let step = rawStep.lowercased()
        if entityType == "Asset" {
            return step == "design" ? "Design" : (rawStep.isEmpty ? "Other" : rawStep)
        }
        if code.contains("qcrender") {
            if step == "fx" { return "FX QC" }
            if step == "animation" { return "Anim QC" }
            return "QC Renders"
        }
        switch step {
        case "animation": return "Animation"
        case "fx": return "FX"
        case "layout": return "Layout"
        case "comp": return "Comp"
        default: break
        }
        if code.contains("playblast") && step != "dmp" { return "Other" }
        return nil
    }

    private static func makeMediaVersion(_ v: SGEntity, track: String, names: [String: String],
                                         thumbs: [String: String], notes: [MediaNote]) -> MediaVersion {
        let upload = v.dict("sg_uploaded_movie") ?? [:]
        let isImage = (upload["content_type"] as? String ?? "").hasPrefix("image/")
        let mp4 = v.dict("sg_uploaded_movie_mp4") ?? [:]
        let mediaURL = isImage ? (upload["url"] as? String) : (mp4["url"] as? String)
        let status = v.string("sg_status_list")
        let fps = (v.attributes["sg_uploaded_movie_frame_rate"] as? NSNumber)?.doubleValue ?? 24
        return MediaVersion(
            id: v.id,
            code: v.string("code") ?? "",
            track: track,
            task: v.string("sg_task.Task.content"),
            status: status,
            statusName: status.map { names[$0] ?? $0 },
            created: v.string("created_at"),
            author: v.linkName("user"),
            thumb: v.string("image").flatMap { thumbs[$0] },
            kind: isImage ? "image" : "movie",
            mediaURL: mediaURL,
            filmstrip: isImage ? nil : v.string("filmstrip_image"),
            fps: fps > 0 ? fps : 24,
            frames: v.int("frame_count"),
            firstFrame: v.int("sg_first_frame"),
            notes: notes
        )
    }

    /// `--preview <Shot|Asset> <id> [--version <id>]`
    func previewMedia(entityType: String, entityId: Int, versionId: Int? = nil) async throws -> MediaData {
        let entity: [String: Any] = ["type": entityType, "id": entityId]
        async let namesTask = statusNames(for: "Version")
        var rows: [SGEntity]
        if let versionId {
            rows = try await find("Version", filters: [["id", "is", versionId]], fields: Self.mediaVersionFields, limit: 1)
        } else {
            let pb = try await find("Version",
                                    filters: [["entity", "is", entity],
                                              ["code", "contains", "playblast"],
                                              ["sg_task.Task.step.Step.code", "is_not", "DMP"]],
                                    fields: Self.mediaVersionFields, sort: "-created_at", limit: 8)
            let movies = pb.filter { v in
                Self.mediaTrack(for: v, entityType: entityType) != nil
                    && !((v.dict("sg_uploaded_movie")?["content_type"] as? String) ?? "").hasPrefix("image/")
            }
            let nonViewed = movies.filter { $0.string("sg_status_list") != "vwd" }
            if let pick = nonViewed.first ?? movies.first {
                rows = [pick]
            } else {
                let any = try await find("Version", filters: [["entity", "is", entity]],
                                         fields: Self.mediaVersionFields, sort: "-created_at", limit: 10)
                rows = Array(any.filter { Self.mediaTrack(for: $0, entityType: entityType) != nil }.prefix(1))
            }
        }
        let names = try await namesTask
        let picked = rows.map { ($0, Self.mediaTrack(for: $0, entityType: entityType) ?? "Other") }
        let thumbs = await fetchImages(picked.map { $0.0.string("image") })
        let versions = picked.map { Self.makeMediaVersion($0.0, track: $0.1, names: names, thumbs: thumbs, notes: []) }
        let tracks = Array(Set(picked.map(\.1))).sorted()
        return MediaData(entityType: entityType, entityId: entityId, tracks: tracks, versions: versions)
    }

    /// `--media <Shot|Asset> <id>`
    func fullMedia(entityType: String, entityId: Int) async throws -> MediaData {
        let entity: [String: Any] = ["type": entityType, "id": entityId]
        async let namesTask = statusNames(for: "Version")
        let rawVersions = try await find("Version", filters: [["entity", "is", entity]],
                                         fields: Self.mediaVersionFields, sort: "-created_at")
        let picked: [(SGEntity, String)] = rawVersions.compactMap { v in
            guard let t = Self.mediaTrack(for: v, entityType: entityType) else { return nil }
            return (v, t)
        }

        var notesByVersion: [Int: [MediaNote]] = [:]
        if !picked.isEmpty {
            let refs = picked.map { ["type": "Version", "id": $0.0.id] as [String: Any] }
            let rawNotes = try await find("Note", filters: [["note_links", "in", refs]],
                                          fields: ["content", "created_by", "created_at", "note_links", "replies"],
                                          sort: "-created_at")
            for n in rawNotes {
                let mn = MediaNote(
                    id: n.id,
                    author: n.linkName("created_by"),
                    created: n.string("created_at"),
                    content: n.string("content") ?? "",
                    replies: n.links("replies").count
                )
                for link in n.links("note_links") where (link["type"] as? String) == "Version" {
                    if let vid = (link["id"] as? NSNumber)?.intValue {
                        notesByVersion[vid, default: []].append(mn)
                    }
                }
            }
        }

        let (names, thumbs) = try await (namesTask, fetchImages(picked.map { $0.0.string("image") }))
        let versions = picked.map { Self.makeMediaVersion($0.0, track: $0.1, names: names, thumbs: thumbs, notes: notesByVersion[$0.0.id] ?? []) }
        let order = entityType == "Shot" ? Self.shotTrackOrder : Self.assetTrackOrder
        let tracks = Array(Set(picked.map(\.1))).sorted { a, b in
            let ia = order.firstIndex(of: a) ?? 99
            let ib = order.firstIndex(of: b) ?? 99
            return ia != ib ? ia < ib : a < b
        }
        return MediaData(entityType: entityType, entityId: entityId, tracks: tracks, versions: versions)
    }

    // MARK: - Timeline (`--timeline`)

    func timeline(entityType: String, entityId: Int, days: Int = 120) async throws -> ShotTimeline {
        let entity: [String: Any] = ["type": entityType, "id": entityId]
        let sinceISO = Date().addingTimeInterval(-Double(days) * 86_400).ISO8601Format()
        let sinceFilter: [Any] = ["created_at", "greater_than", sinceISO]

        async let versionsTask = find("Version", filters: [["entity", "is", entity], sinceFilter],
                                      fields: ["code", "user", "created_at", "sg_status_list", "sg_task.Task.step.Step.code"],
                                      sort: "-created_at")
        async let notesTask = find("Note", filters: [["note_links", "in", [entity]], sinceFilter],
                                   fields: ["subject", "content", "created_by", "created_at", "note_links"],
                                   sort: "-created_at")
        async let tasksTask = find("Task", filters: [["entity", "is", entity]],
                                   fields: ["content", "sg_status_list", "step.Step.code", "task_assignees", "due_date"],
                                   sort: "id")
        async let publishesTask: [SGEntity] = entityType == "Shot"
            ? find("PublishEvent", filters: [["sg_link", "is", entity], sinceFilter],
                   fields: ["description", "created_at", "created_by"], sort: "-created_at")
            : []
        async let taskNamesTask = statusNames(for: "Task")
        async let versionNamesTask = statusNames(for: "Version")

        let (versionRows, noteRows, taskRows, publishRows, taskStatusNames, versionStatusNames) =
            try await (versionsTask, notesTask, tasksTask, publishesTask, taskNamesTask, versionNamesTask)

        let taskNameMap = Dictionary(uniqueKeysWithValues: taskRows.map { ($0.id, $0.string("content") ?? "") })
        let versionCodeMap = Dictionary(uniqueKeysWithValues: versionRows.map { ($0.id, $0.string("code") ?? "") })
        let refs: [[String: Any]] = taskRows.map { ["type": "Task", "id": $0.id] }
            + versionRows.map { ["type": "Version", "id": $0.id] }

        async let eventsTask: [SGEntity] = refs.isEmpty ? [] : find(
            "EventLogEntry",
            filters: [
                ["event_type", "in", ["Shotgun_Version_Change", "Shotgun_Task_Change"]],
                ["attribute_name", "is", "sg_status_list"],
                ["entity", "in", refs],
                sinceFilter,
            ],
            fields: ["entity", "user", "created_at", "meta"],
            sort: "-created_at",
            limit: 200
        )
        let noteRefs = noteRows.map { ["type": "Note", "id": $0.id] as [String: Any] }
        async let repliesTask: [SGEntity] = noteRefs.isEmpty ? [] : find(
            "Reply",
            filters: [["entity", "in", noteRefs], sinceFilter],
            fields: ["entity", "user", "created_at", "content"],
            sort: "-created_at"
        )

        let (eventRows, replyRows) = try await (eventsTask, repliesTask)

        var out: [TimelineEvent] = []
        for v in versionRows {
            let step = (v.string("sg_task.Task.step.Step.code") ?? "").uppercased()
            out.append(TimelineEvent(kind: "version", when: v.string("created_at"), who: v.linkName("user"),
                                     title: v.string("code") ?? "", detail: step.isEmpty ? nil : step, versionId: v.id))
        }
        for n in noteRows {
            let text = n.string("content") ?? n.string("subject") ?? ""
            out.append(TimelineEvent(kind: "note", when: n.string("created_at"), who: n.linkName("created_by"),
                                     title: String(text.prefix(300)), detail: n.string("subject"), noteId: n.id))
        }
        for r in replyRows {
            let nid = (r.link("entity")?["id"] as? NSNumber)?.intValue
            out.append(TimelineEvent(kind: "reply", when: r.string("created_at"), who: r.linkName("user"),
                                     title: String((r.string("content") ?? "").prefix(300)), detail: nil, noteId: nid))
        }
        for e in eventRows {
            let ref = e.link("entity") ?? [:]
            let refType = ref["type"] as? String
            let refId = (ref["id"] as? NSNumber)?.intValue
            let meta = e.dict("meta") ?? [:]
            let old = meta["old_value"] as? String
            let new = meta["new_value"] as? String
            if refType == "Version" && old == nil { continue }
            let kindNames = refType == "Task" ? taskStatusNames : versionStatusNames
            let target = refType == "Task" ? refId.flatMap { taskNameMap[$0] } : refId.flatMap { versionCodeMap[$0] }
            let oldLabel = old.map { kindNames[$0] ?? $0 } ?? "None"
            let newLabel = new.map { kindNames[$0] ?? $0 } ?? "None"
            out.append(TimelineEvent(kind: "status", when: e.string("created_at"),
                                     who: e.linkName("user") ?? "Automation",
                                     title: "\(oldLabel) → \(newLabel)", detail: target,
                                     statusFrom: old, statusTo: new, on: refType))
        }
        var seenPub = Set<String>()
        for p in publishRows {
            let desc = p.string("description") ?? ""
            let ns = desc as NSString
            guard let m = Self.publishEventRegex.firstMatch(in: desc, range: NSRange(location: 0, length: ns.length)) else { continue }
            let name = ns.substring(with: m.range(at: 1))
            guard name.lowercased() != "hda" else { continue }
            let ver = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let label = String(format: "%@ v%03d", name, ver)
            guard seenPub.insert(label).inserted else { continue }
            out.append(TimelineEvent(kind: "publish", when: p.string("created_at"),
                                     who: p.linkName("created_by"), title: "Published cache \(label)", detail: nil))
        }
        out.sort {
            ($0.when.flatMap(DateParsing.timestamp) ?? .distantPast)
                > ($1.when.flatMap(DateParsing.timestamp) ?? .distantPast)
        }

        let steps = taskRows.map { t -> ShotTask in
            let st = t.string("sg_status_list")
            return ShotTask(
                id: t.id,
                name: t.string("content") ?? "",
                step: t.string("step.Step.code"),
                status: st,
                statusName: st.map { taskStatusNames[$0] ?? $0 },
                assignees: t.links("task_assignees").compactMap { $0["name"] as? String },
                due: t.string("due_date")
            )
        }
        return ShotTimeline(events: Array(out.prefix(300)), tasks: steps)
    }

    // MARK: - People, Replies, Resolve, QC Versions, Past Work

    /// `--people`
    func people(names: [String]) async throws -> [String: String?] {
        let unique = Array(Set(names.filter { !$0.isEmpty })).sorted().prefix(500)
        guard !unique.isEmpty else { return [:] }
        let rows = try await find("HumanUser", filters: [["name", "in", Array(unique)]], fields: ["name", "image"])
        let paths = await fetchImages(rows.map { $0.string("image") }, subdir: "cache/avatars")
        var out: [String: String?] = Dictionary(uniqueKeysWithValues: unique.map { ($0, nil) })
        for u in rows {
            if let name = u.string("name") {
                out[name] = u.string("image").flatMap { paths[$0] }
            }
        }
        return out
    }

    /// `--replies <noteId>`
    func noteReplies(noteId: Int) async throws -> [NoteReply] {
        let rows = try await find("Reply", filters: [["entity", "is", ["type": "Note", "id": noteId]]],
                                  fields: ["content", "user", "created_at"], sort: "created_at")
        return rows.map { NoteReply(author: $0.linkName("user"), created: $0.string("created_at"), content: $0.string("content") ?? "") }
    }

    /// `--resolve <Type> <id>`
    func resolveLink(entityType: String, entityId: Int) async throws -> ResolvedLink? {
        var resolvedType: String?
        var resolvedId: Int?
        var resolvedCode: String?
        var version: Int?
        var versionCode: String?
        var note: Int?

        switch entityType {
        case "Shot", "Asset":
            if let row = try await findOne(entityType, filters: [["id", "is", entityId], ["project", "is", try projectRef()]], fields: ["code"]) {
                resolvedType = entityType
                resolvedId = row.id
                resolvedCode = row.string("code")
            }
        case "Version":
            if let row = try await findOne("Version", filters: [["id", "is", entityId], ["project", "is", try projectRef()]], fields: ["entity", "code"]),
               let ent = row.link("entity") {
                resolvedType = ent["type"] as? String
                resolvedId = (ent["id"] as? NSNumber)?.intValue
                resolvedCode = (ent["name"] as? String) ?? (ent["code"] as? String)
                version = entityId
                versionCode = row.string("code")
            }
        case "Note":
            if let row = try await findOne("Note", filters: [["id", "is", entityId], ["project", "is", try projectRef()]], fields: ["note_links"]),
               let ent = row.links("note_links").first(where: { ["Shot", "Asset"].contains($0["type"] as? String ?? "") }) {
                resolvedType = ent["type"] as? String
                resolvedId = (ent["id"] as? NSNumber)?.intValue
                resolvedCode = (ent["name"] as? String) ?? (ent["code"] as? String)
                note = entityId
            }
        default:
            throw ClientError.invalidArgument("Links to a \(entityType) don't open in the dashboard")
        }
        guard let t = resolvedType, t == "Shot" || t == "Asset", let id = resolvedId else { return nil }
        return ResolvedLink(type: t, id: id, code: resolvedCode ?? "", version: version, versionCode: versionCode, note: note)
    }

    /// `--qc-versions` (batch QC check for Open QC Queue)
    func qcVersions(sinceByShot: [Int: Date]) async throws -> [Int: QCVersion] {
        guard let earliest = sinceByShot.values.min() else { return [:] }
        let refs = sinceByShot.keys.map { ["type": "Shot", "id": $0] as [String: Any] }
        let earliestISO = earliest.addingTimeInterval(-60).ISO8601Format()
        async let namesTask = statusNames(for: "Version")
        let rows = try await find("Version",
                                  filters: [["entity", "in", refs], ["code", "contains", "_fx_fx_qcrender_"], ["created_at", "greater_than", earliestISO]],
                                  fields: ["code", "sg_status_list", "created_at", "entity"],
                                  sort: "-created_at")
        let names = try await namesTask
        var out: [Int: QCVersion] = [:]
        for v in rows {
            guard let sid = (v.link("entity")?["id"] as? NSNumber)?.intValue,
                  out[sid] == nil,
                  let createdStr = v.string("created_at"),
                  let createdDate = DateParsing.timestamp(createdStr),
                  let cutoff = sinceByShot[sid], createdDate >= cutoff.addingTimeInterval(-60),
                  let code = v.string("code") else { continue }
            let st = v.string("sg_status_list")
            out[sid] = QCVersion(code: code, status: st, statusName: st.map { names[$0] ?? $0 }, created: createdStr)
        }
        return out
    }

    /// `--past-work`
    func pastWork() async throws -> [FoundEntity] {
        let user = try await currentUser()
        async let namesTask = statusNames(for: "Task")
        let tasks = try await find("Task",
                                   filters: [["task_assignees", "is", ["type": "HumanUser", "id": user.id]],
                                             ["project", "is", try projectRef()],
                                             ["step.Step.code", "is", "FX"],
                                             ["sg_status_list", "is", "fin"]],
                                   fields: ["entity", "sg_status_list", "updated_at", "image",
                                            "entity.Shot.image", "entity.Asset.image",
                                            "entity.Shot.sg_episode", "entity.Asset.sg_episode_debut",
                                            "entity.Asset.sg_asset_type", "tags", "entity.Shot.filmstrip_image"],
                                   sort: "-updated_at")
        let names = try await namesTask
        let valid = tasks.filter { ["Shot", "Asset"].contains($0.link("entity")?["type"] as? String ?? "") }
        let thumbURLs = valid.map { t in t.string("image") ?? t.string("entity.Shot.image") ?? t.string("entity.Asset.image") }
        let stripURLs = valid.map { $0.string("entity.Shot.filmstrip_image") }
        async let thumbsTask = fetchImages(thumbURLs, subdir: "cache/thumbs")
        async let stripsTask = fetchImages(stripURLs, subdir: "cache/filmstrips")
        let (thumbs, strips) = await (thumbsTask, stripsTask)

        var seen = Set<String>()
        var out: [FoundEntity] = []
        let userName = user.string("name") ?? ""
        for t in valid {
            guard let ent = t.link("entity"),
                  let et = ent["type"] as? String,
                  let eid = (ent["id"] as? NSNumber)?.intValue,
                  let code = ent["name"] as? String else { continue }
            let key = "\(et)/\(eid)"
            guard seen.insert(key).inserted else { continue }
            let thumbURL = t.string("image") ?? t.string("entity.Shot.image") ?? t.string("entity.Asset.image")
            let st = t.string("sg_status_list")
            let episode = t.linkName("entity.Shot.sg_episode") ?? t.linkName("entity.Asset.sg_episode_debut")
            out.append(FoundEntity(
                type: et, id: eid, code: code,
                episode: episode,
                assetType: t.string("entity.Asset.sg_asset_type"),
                fxArtists: [userName],
                fxStatus: st,
                fxStatusName: st.map { names[$0] ?? $0 },
                mine: true,
                thumb: thumbURL.flatMap { thumbs[$0] },
                finished: t.string("updated_at"),
                filmstrip: t.string("entity.Shot.filmstrip_image").flatMap { strips[$0] },
                tags: t.links("tags").compactMap { $0["name"] as? String }
            ))
        }
        return out
    }
}

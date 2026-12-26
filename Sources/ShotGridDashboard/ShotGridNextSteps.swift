import Foundation

// MARK: - Wave 3 Native Next-Step Rules (port of nextsteps.py)

extension ShotGridClient {
    static let qcCode = "_fx_fx_qcrender_"
    static let playblastCode = "playblast"
    static let kickbackStatuses: Set<String> = ["revs", "techkb", "dr-ret", "cl-ret", "cbb"]
    static let kickbackText: [String: String] = [
        "revs": "Address notes and resubmit",
        "techkb": "Fix tech kickback and resubmit",
        "dr-ret": "Address director retake and resubmit",
        "cl-ret": "Address client retake and resubmit",
        "cbb": "Could be better: improve and resubmit",
    ]
    static let approvedStatuses: Set<String> = ["apr", "sapr", "adapr", "dpr", "epapr", "capr", "tecapr", "fin"]
    static let directorOrLater: Set<String> = ["dpr", "epapr", "capr", "apr", "fin"]
    static let upstreamSteps = ["Layout", "Animation"]
    static let upstreamDone: Set<String> = ["fin", "na", "ias", "apr", "sapr", "adapr", "dpr", "epapr", "capr", "tecapr"]

    static let publishEventRegex = try! NSRegularExpression(
        pattern: #"^\w+ publish: fx_(\S+?)(?:_\d{2})?_v(\d+),"#)
    private static let shortVersionRegex = try! NSRegularExpression(pattern: #"_(v\d+)$"#)

    struct PublishedCacheInfo: Sendable {
        let version: Int
        let createdAt: Date
        let createdISO: String
        var isFX: Bool
    }

    struct KnownProgress: Sendable {
        let versionTaskIDs: Set<Int>
        let versions: [SGEntity]
        let playblasts: [Int: SGEntity]
        let qcShotKeys: Set<String>
        let qcs: [String: SGEntity]
        let cacheShotKeys: Set<String>
        let caches: [String: [String: PublishedCacheInfo]]
        let tagTaskIDs: Set<Int>
        let tags: [Int: [String]]
    }

    static func kickbackCode(_ status: String) -> String {
        kickbackStatuses.contains(status) ? "kickback_\(status.replacingOccurrences(of: "-", with: "_"))" : "address_notes"
    }

    static func agoText(_ date: Date?) -> String? {
        guard let date else { return nil }
        let days = max(0, Int(Date().timeIntervalSince(date) / 86_400))
        return days == 0 ? "today" : (days == 1 ? "1 day ago" : "\(days) days ago")
    }

    static func shortVersionLabel(_ code: String?) -> String {
        guard let code else { return "the previous playblast" }
        let ns = code as NSString
        if let m = shortVersionRegex.firstMatch(in: code, range: NSRange(location: 0, length: ns.length)) {
            return "playblast \(ns.substring(with: m.range(at: 1)))"
        }
        return "the previous playblast"
    }

    static func dateOf(_ entity: SGEntity, _ field: String = "created_at") -> Date? {
        entity.string(field).flatMap(DateParsing.timestamp)
    }

    static func taskTags(_ task: SGEntity) -> [String] {
        task.links("tags").compactMap { $0["name"] as? String }
    }

    // MARK: - Queries

    func taskVersions(taskIds: [Int]) async throws -> [SGEntity] {
        guard !taskIds.isEmpty else { return [] }
        let refs = taskIds.map { ["type": "Task", "id": $0] as [String: Any] }
        return try await find("Version", filters: [["sg_task", "in", refs]],
                              fields: ["code", "sg_status_list", "created_at", "sg_task"],
                              sort: "-created_at")
    }

    static func latestTaskVersions(taskIds: [Int], from rows: [SGEntity]) -> [Int: SGEntity] {
        let wanted = Set(taskIds)
        var fallback: [Int: SGEntity] = [:]
        var tracked: [Int: SGEntity] = [:]
        for v in rows {
            guard let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue, wanted.contains(tid) else { continue }
            if fallback[tid] == nil { fallback[tid] = v }
            if v.string("sg_status_list") != "vwd", tracked[tid] == nil { tracked[tid] = v }
        }
        return fallback.merging(tracked) { _, new in new }
    }

    static func latestPlayblasts(taskIds: [Int], from rows: [SGEntity]) -> [Int: SGEntity] {
        let wanted = Set(taskIds)
        var out: [Int: SGEntity] = [:]
        for v in rows {
            guard let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue, wanted.contains(tid),
                  out[tid] == nil,
                  v.string("sg_status_list") != "vwd",
                  (v.string("code") ?? "").lowercased().contains(playblastCode) else { continue }
            out[tid] = v
        }
        return out
    }

    func latestQCRenders(entities: [[String: Any]]) async throws -> [String: SGEntity] {
        guard !entities.isEmpty else { return [:] }
        let rows = try await find("Version",
                                  filters: [["entity", "in", entities], ["code", "contains", Self.qcCode], ["sg_status_list", "is_not", "vwd"]],
                                  fields: ["code", "sg_status_list", "created_at", "entity"],
                                  sort: "-created_at")
        var out: [String: SGEntity] = [:]
        for v in rows {
            guard let ent = v.link("entity"), let et = ent["type"] as? String, let eid = (ent["id"] as? NSNumber)?.intValue else { continue }
            let k = "\(et)/\(eid)"
            if out[k] == nil { out[k] = v }
        }
        return out
    }

    private struct PublishCacheDisk: Codable {
        struct Entry: Codable {
            let id: Int
            let description: String
            let createdAt: String
        }
        let upTo: [String: Int]
        let events: [String: [Entry]]
    }

    private func publishCacheFileURL() -> URL {
        root.appendingPathComponent("cache/publish_events.json")
    }

    private func loadPublishCacheFromDisk() {
        guard !publishCacheLoaded else { return }
        publishCacheLoaded = true
        guard let data = try? Data(contentsOf: publishCacheFileURL()),
              let disk = try? JSONDecoder().decode(PublishCacheDisk.self, from: data) else { return }
        publishedUpTo = disk.upTo
        for (shotKey, entries) in disk.events {
            publishCache[shotKey] = entries.map { e in
                SGEntity(type: "PublishEvent", id: e.id,
                         attributes: ["description": e.description, "created_at": e.createdAt],
                         relationships: [:])
            }
        }
    }

    private func savePublishCacheToDisk() {
        let dir = root.appendingPathComponent("cache")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var events: [String: [PublishCacheDisk.Entry]] = [:]
        for (shotKey, rows) in publishCache {
            events[shotKey] = rows.compactMap { r in
                guard let desc = r.string("description"), let created = r.string("created_at") else { return nil }
                return PublishCacheDisk.Entry(id: r.id, description: desc, createdAt: created)
            }
        }
        let payload = PublishCacheDisk(upTo: publishedUpTo, events: events)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let target = publishCacheFileURL()
        let tmp = dir.appendingPathComponent("publish_events.\(UUID().uuidString).part")
        do {
            try data.write(to: tmp, options: .atomic)
            if Darwin.rename(tmp.path, target.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    private func publishEvents(for shots: [[String: Any]]) async throws -> [String: [SGEntity]] {
        loadPublishCacheFromDisk()
        var byKey: [String: [String: Any]] = [:]
        for s in shots {
            if let t = s["type"] as? String, let id = (s["id"] as? NSNumber)?.intValue {
                byKey["\(t)/\(id)"] = s
            }
        }
        let knownKeys = byKey.keys.filter { publishedUpTo[$0] != nil }
        let newKeys = byKey.keys.filter { publishedUpTo[$0] == nil }

        var queries: [([String], [Any], Bool)] = []
        if !newKeys.isEmpty {
            queries.append((newKeys, [["sg_link", "in", newKeys.compactMap { byKey[$0] }]], true))
        }
        if !knownKeys.isEmpty, let minId = knownKeys.compactMap({ publishedUpTo[$0] }).min() {
            queries.append((knownKeys, [["sg_link", "in", knownKeys.compactMap { byKey[$0] }], ["id", "greater_than", minId]], false))
        }

        var dirty = false
        for (covered, filters, isNew) in queries {
            let knownBefore = Dictionary(uniqueKeysWithValues: covered.compactMap { k in publishedUpTo[k].map { (k, $0) } })
            let rows = try await find("PublishEvent", filters: filters,
                                      fields: ["description", "sg_link", "created_at"],
                                      sort: "-created_at,id")
            if rows.isEmpty && isNew { continue }
            let maxRowId = rows.map(\.id).max() ?? 0
            let maxKnown = knownBefore.values.max() ?? 0
            let upTo = max(maxRowId, maxKnown)
            for k in covered {
                let prev = publishedUpTo[k]
                let next = max(upTo, prev ?? 0)
                if prev != next { dirty = true }
                publishedUpTo[k] = next
                if publishCache[k] == nil { publishCache[k] = []; dirty = true }
            }
            for e in rows {
                guard let link = e.link("sg_link"), let lt = link["type"] as? String, let lid = (link["id"] as? NSNumber)?.intValue else { continue }
                let k = "\(lt)/\(lid)"
                let desc = e.string("description") ?? ""
                let ns = desc as NSString
                guard byKey[k] != nil,
                      Self.publishEventRegex.firstMatch(in: desc, range: NSRange(location: 0, length: ns.length)) != nil,
                      !(publishCache[k] ?? []).contains(where: { $0.id == e.id }) else { continue }
                publishCache[k, default: []].append(e)
                dirty = true
            }
            for k in covered {
                publishCache[k]?.sort { a, b in
                    let da = Self.dateOf(a) ?? .distantPast
                    let db = Self.dateOf(b) ?? .distantPast
                    return da != db ? da > db : a.id > b.id
                }
            }
        }
        if dirty { savePublishCacheToDisk() }
        return Dictionary(uniqueKeysWithValues: byKey.keys.map { ($0, publishCache[$0] ?? []) })
    }

    private func assetTypes(for codes: [String]) async throws -> [String: Set<String>] {
        let missing = Array(Set(codes)).filter { assetTypesCache[$0] == nil }
        if !missing.isEmpty {
            var found: [String: Set<String>] = Dictionary(uniqueKeysWithValues: missing.map { ($0, []) })
            let rows = try await find("Asset", filters: [["code", "in", missing]], fields: ["code", "sg_asset_type"])
            for a in rows {
                if let code = a.string("code"), let kind = a.string("sg_asset_type"), !kind.isEmpty {
                    found[code, default: []].insert(kind)
                }
            }
            for (k, v) in found { assetTypesCache[k] = v }
        }
        return Dictionary(uniqueKeysWithValues: codes.map { ($0, assetTypesCache[$0] ?? []) })
    }

    func publishedCaches(for shots: [[String: Any]]) async throws -> [String: [String: PublishedCacheInfo]] {
        guard !shots.isEmpty else { return [:] }
        let eventsByShot = try await publishEvents(for: shots)
        var out: [String: [String: PublishedCacheInfo]] = [:]
        var allNames = Set<String>()
        for (shotKey, rows) in eventsByShot {
            for e in rows {
                let desc = e.string("description") ?? ""
                let ns = desc as NSString
                guard let m = Self.publishEventRegex.firstMatch(in: desc, range: NSRange(location: 0, length: ns.length)) else { continue }
                let name = ns.substring(with: m.range(at: 1))
                guard name != "hda",
                      let ver = Int(ns.substring(with: m.range(at: 2))),
                      let createdISO = e.string("created_at"),
                      let createdAt = DateParsing.timestamp(createdISO) else { continue }
                if out[shotKey]?[name] == nil {
                    out[shotKey, default: [:]][name] = PublishedCacheInfo(version: ver, createdAt: createdAt, createdISO: createdISO, isFX: true)
                    allNames.insert(name)
                }
            }
        }
        let types = allNames.isEmpty ? [:] : (try await assetTypes(for: Array(allNames)))
        let nonFX = Set(types.compactMap { name, kinds in (!kinds.isEmpty && !kinds.contains("FX")) ? name : nil })
        for (shotKey, caches) in out {
            for (name, var pub) in caches where nonFX.contains(name) {
                pub.isFX = false
                out[shotKey]?[name] = pub
            }
        }
        return out
    }

    func tagsByTask(taskIds: [Int]) async throws -> [Int: [String]] {
        guard !taskIds.isEmpty else { return [:] }
        let rows = try await find("Task", filters: [["id", "in", taskIds]], fields: ["tags"])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, Self.taskTags($0)) })
    }

    func upstreamStates(tasks: [SGEntity], statusNames: [String: String]) async throws -> [Int: [String]] {
        let waiting = tasks.filter { $0.string("sg_status_list") == "wtg" }
        guard !waiting.isEmpty else { return [:] }
        let depIds = Array(Set(waiting.flatMap { $0.links("upstream_tasks").compactMap { ($0["id"] as? NSNumber)?.intValue } }))
        let entities = waiting.compactMap { t -> [String: Any]? in
            guard t.links("upstream_tasks").isEmpty, let ent = t.link("entity") else { return nil }
            return ent
        }
        let fields = ["content", "sg_status_list", "entity", "step.Step.code"]
        async let depsTask: [SGEntity] = depIds.isEmpty ? [] : find("Task", filters: [["id", "in", depIds]], fields: fields)
        async let byEntTask: [SGEntity] = entities.isEmpty ? [] : find(
            "Task", filters: [["entity", "in", entities], ["step.Step.code", "in", Self.upstreamSteps]], fields: fields)
        let (depRows, entRows) = try await (depsTask, byEntTask)
        let deps = Dictionary(uniqueKeysWithValues: depRows.map { ($0.id, $0) })
        var byEntity: [String: [SGEntity]] = [:]
        for u in entRows {
            if let ent = u.link("entity"), let et = ent["type"] as? String, let eid = (ent["id"] as? NSNumber)?.intValue {
                byEntity["\(et)/\(eid)", default: []].append(u)
            }
        }
        var out: [Int: [String]] = [:]
        for t in waiting {
            let upstreamLinks = t.links("upstream_tasks")
            let candidates: [SGEntity]
            if !upstreamLinks.isEmpty {
                candidates = upstreamLinks.compactMap { ($0["id"] as? NSNumber)?.intValue }.compactMap { deps[$0] }
            } else if let ent = t.link("entity"), let et = ent["type"] as? String, let eid = (ent["id"] as? NSNumber)?.intValue {
                candidates = byEntity["\(et)/\(eid)"] ?? []
            } else {
                candidates = []
            }
            out[t.id] = candidates.compactMap { u -> String? in
                guard let st = u.string("sg_status_list"), !Self.upstreamDone.contains(st) else { return nil }
                return "\(u.string("content") ?? "") (\(statusNames[st] ?? st))"
            }
        }
        return out
    }

    func shadingFXStatus(tasks: [SGEntity]) async throws -> [Int: String] {
        let shading = tasks.filter { ($0.string("content") ?? "").lowercased() == "fxshading" && $0.link("entity") != nil }
        guard !shading.isEmpty else { return [:] }
        let entities = shading.compactMap { $0.link("entity") }
        let rows = try await find("Task", filters: [["entity", "in", entities], ["content", "is", "FX"]], fields: ["entity", "sg_status_list"])
        var fxByEnt: [Int: String] = [:]
        for r in rows {
            if let eid = (r.link("entity")?["id"] as? NSNumber)?.intValue, let st = r.string("sg_status_list") {
                fxByEnt[eid] = st
            }
        }
        var out: [Int: String] = [:]
        for t in shading {
            if let eid = (t.link("entity")?["id"] as? NSNumber)?.intValue, let st = fxByEnt[eid] {
                out[t.id] = st
            }
        }
        return out
    }

    func assetShading(assets: [[String: Any]]) async throws -> [Int: String] {
        guard !assets.isEmpty else { return [:] }
        let rows = try await find("Task", filters: [["entity", "in", assets], ["content", "is", "FXShading"]], fields: ["entity", "sg_status_list"])
        var out: [Int: String] = [:]
        for r in rows {
            if let eid = (r.link("entity")?["id"] as? NSNumber)?.intValue, let st = r.string("sg_status_list") {
                out[eid] = st
            }
        }
        return out
    }

    // MARK: - Checklist & Next-Step Builders

    static func previousPlayblast(in rows: [SGEntity], before version: SGEntity) -> SGEntity? {
        guard let taskId = (version.link("sg_task")?["id"] as? NSNumber)?.intValue,
              let vDate = dateOf(version) else { return nil }
        return rows.first { v in
            guard let tid = (v.link("sg_task")?["id"] as? NSNumber)?.intValue, tid == taskId,
                  v.id != version.id,
                  (v.string("code") ?? "").lowercased().contains(playblastCode),
                  let d = dateOf(v) else { return false }
            return d < vDate
        }
    }

    static func cacheChecklist(tags: [String], published: [String: PublishedCacheInfo], previous: SGEntity?) -> [CheckLine] {
        var lines: [CheckLine] = []
        let prevDate = previous.flatMap { dateOf($0) }
        for tag in tags {
            if let pub = published[tag] {
                if let prevDate, pub.createdAt < prevDate {
                    let detail = String(format: "Published v%03d %@, before %@. May need republishing",
                                        pub.version, agoText(pub.createdAt) ?? "", shortVersionLabel(previous?.string("code")))
                    lines.append(CheckLine(label: tag, state: "stale", detail: detail, kind: "cache", at: pub.createdISO))
                } else {
                    let detail = String(format: "Published v%03d %@", pub.version, agoText(pub.createdAt) ?? "")
                    lines.append(CheckLine(label: tag, state: "ok", detail: detail, kind: "cache", at: pub.createdISO))
                }
            } else {
                lines.append(CheckLine(label: tag, state: "missing", detail: "Not published yet", kind: "cache", at: nil))
            }
        }
        let extras = published
            .filter { !tags.contains($0.key) && $0.value.isFX }
            .sorted { a, b in
                a.value.createdAt != b.value.createdAt ? a.value.createdAt > b.value.createdAt : a.key < b.key
            }
        for (name, pub) in extras {
            let detail = String(format: "Published v%03d %@, but not tagged on the task. Check the tags or the publish name",
                                pub.version, agoText(pub.createdAt) ?? "")
            lines.append(CheckLine(label: name, state: "extra", detail: detail, kind: "cache", at: nil))
        }
        return lines
    }

    static func playblastCheck(_ v: SGEntity?) -> CheckLine {
        guard let v else {
            return CheckLine(label: "No playblast submitted yet", state: "missing", detail: nil, kind: "playblast", at: nil)
        }
        let st = v.string("sg_status_list") ?? ""
        let (label, state): (String, String) = switch st {
        case "prew": ("Submitted, waiting for review", "info")
        case "ptech": ("Submitted, waiting for tech check", "info")
        case "adapr": ("AD approved: waiting on the director", "info")
        case "sapr": ("Sup approved: waiting on the director", "info")
        case "tecapr": ("Tech approved: waiting on the director", "info")
        case "dpr": ("Director approved", "ok")
        case "epapr": ("EP approved", "ok")
        case "capr": ("Client approved", "ok")
        case "apr": ("Approved", "ok")
        case "fin": ("Final", "ok")
        default: kickbackStatuses.contains(st) ? ("Kicked back: needs a fix", "missing") : ("Work in progress", "info")
        }
        let detail = "\(v.string("code") ?? "") · \(agoText(dateOf(v)) ?? "")"
        return CheckLine(label: label, state: state, detail: detail, kind: "playblast", at: nil)
    }

    static func qcStatusText(_ status: String) -> String {
        switch status {
        case "ip": "In progress"
        case "rdy": "Ready to start"
        case "wtg": "Waiting to start"
        case "hld": "On hold"
        case "apr": "Approved"
        case "na": "N/A"
        case "omt": "Omitted"
        case "vwd": "Viewed"
        default: status
        }
    }

    static func qcCheck(_ qc: SGEntity) -> CheckLine {
        let st = qc.string("sg_status_list") ?? ""
        let (label, state): (String, String) = switch st {
        case "fin": ("Final: QC passed", "ok")
        case "prew": ("Submitted, waiting for review", "info")
        case "ptech": ("Submitted, waiting for tech check", "info")
        default: kickbackStatuses.contains(st) ? ("Kicked back: needs a fix", "missing") : ("QC is \(qcStatusText(st))", "info")
        }
        let detail = "\(qc.string("code") ?? "") · \(agoText(dateOf(qc)) ?? "")"
        return CheckLine(label: label, state: state, detail: detail, kind: "qc", at: nil)
    }

    func progress(targets: [Int: (shotId: Int, taskId: Int)], known: KnownProgress?) async throws -> [Int: [CheckLine]] {
        guard !targets.isEmpty else { return [:] }
        let shotIDs = Array(Set(targets.values.map(\.shotId)))
        let shotRefs = shotIDs.map { ["type": "Shot", "id": $0] as [String: Any] }
        let shotKeys = Set(shotIDs.map { "Shot/\($0)" })
        let taskIDs = Array(Set(targets.values.map(\.taskId)))
        let taskIDSet = Set(taskIDs)

        let versions: [SGEntity] = if let known, taskIDSet.isSubset(of: known.versionTaskIDs) {
            known.versions
        } else {
            try await taskVersions(taskIds: taskIDs)
        }
        let playblasts: [Int: SGEntity] = if let known, taskIDSet.isSubset(of: known.versionTaskIDs) {
            known.playblasts
        } else {
            Self.latestPlayblasts(taskIds: taskIDs, from: versions)
        }
        let qcs: [String: SGEntity] = if let known, shotKeys.isSubset(of: known.qcShotKeys) {
            known.qcs
        } else {
            try await latestQCRenders(entities: shotRefs)
        }
        let caches: [String: [String: PublishedCacheInfo]] = if let known, shotKeys.isSubset(of: known.cacheShotKeys) {
            known.caches
        } else {
            try await publishedCaches(for: shotRefs)
        }
        let tags: [Int: [String]] = if let known, taskIDSet.isSubset(of: known.tagTaskIDs) {
            known.tags
        } else {
            try await tagsByTask(taskIds: taskIDs)
        }

        var out: [Int: [CheckLine]] = [:]
        for (key, pair) in targets {
            let pb = playblasts[pair.taskId]
            let prev = (pb != nil && Self.approvedStatuses.contains(pb!.string("sg_status_list") ?? ""))
                ? Self.previousPlayblast(in: versions, before: pb!) : nil
            let shotKey = "Shot/\(pair.shotId)"
            let qc = qcs[shotKey]
            var lines: [CheckLine] = [
                (pb != nil || qc == nil)
                    ? Self.playblastCheck(pb)
                    : CheckLine(label: "No playblast", state: "info", detail: "Went straight to the QC render", kind: "playblast", at: nil)
            ]
            lines += Self.cacheChecklist(tags: tags[pair.taskId] ?? [], published: caches[shotKey] ?? [:], previous: prev)
            if let qc, let pb, let qcD = Self.dateOf(qc), let pbD = Self.dateOf(pb), qcD < pbD {
                lines.append(CheckLine(label: "Earlier QC, before this version", state: "info",
                                       detail: "\(qc.string("code") ?? "") · \(Self.agoText(qcD) ?? "")", kind: "qc", at: nil))
            } else if let qc {
                lines.append(Self.qcCheck(qc))
            }
            out[key] = lines
        }
        return out
    }

    static func stepsForReady(tasks: [SGEntity], statusNames: [String: String], versions: [Int: SGEntity],
                              upstream: [Int: [String]], fxStatus: [Int: String]) -> [Int: NextStep] {
        let today = Calendar.current.startOfDay(for: Date())
        var out: [Int: NextStep] = [:]
        for t in tasks {
            let status = t.string("sg_status_list") ?? ""
            if (t.string("content") ?? "").lowercased() == "fxshading" {
                let fx = fxStatus[t.id]
                if fx == "fin" {
                    out[t.id] = NextStep(text: "FX is Final: flip FXShading to Final", tone: "manual",
                                         detail: "Tracking only", checklist: [], code: "flip_shading")
                } else {
                    let fxDetail = fx.map { "Tracking only · FX is \(statusNames[$0] ?? $0)" } ?? "Tracking only"
                    out[t.id] = NextStep(text: "Flip status by hand", tone: "manual",
                                         detail: fxDetail, checklist: [], code: "flip_by_hand")
                }
                continue
            }
            let due = t.string("due_date").flatMap(DateParsing.day)
            let overdue = due.map { $0 < today } ?? false
            let v = versions[t.id]
            let code = (v?.string("code") ?? "").lowercased()
            let qc = (v != nil && code.contains(qcCode)) ? v : nil
            let vStatus = v?.string("sg_status_list") ?? ""
            if let qc, qc.string("sg_status_list") == "fin" {
                out[t.id] = NextStep(text: "QC is Final: flip task status to Final", tone: "action",
                                     detail: "\(qc.string("code") ?? "") · task still \(statusNames[status] ?? status)",
                                     checklist: [], code: "flip_final")
            } else if let qc, ["prew", "ptech"].contains(qc.string("sg_status_list") ?? "") {
                out[t.id] = NextStep(text: "QC submitted: awaiting final", tone: "waiting",
                                     detail: "\(qc.string("code") ?? "") \(agoText(dateOf(qc)) ?? "")",
                                     checklist: [], code: "qc_waiting")
            } else if let qc, kickbackStatuses.contains(qc.string("sg_status_list") ?? "") {
                out[t.id] = NextStep(text: "QC kicked back: fix and resubmit QC", tone: "warning",
                                     detail: qc.string("code"), checklist: [], code: "qc_kickback")
            } else if let v, code.contains(playblastCode), ["prew", "ptech"].contains(vStatus) {
                out[t.id] = NextStep(text: vStatus == "prew" ? "Playblast in review" : "Playblast in tech check",
                                     tone: "waiting",
                                     detail: "\(v.string("code") ?? "") submitted \(agoText(dateOf(v)) ?? "")",
                                     checklist: [], code: "in_review")
            } else if let v, kickbackStatuses.contains(vStatus) {
                out[t.id] = NextStep(text: kickbackText[vStatus] ?? "Address notes and resubmit", tone: "warning",
                                     detail: v.string("code"), checklist: [], code: kickbackCode(vStatus))
            } else if status == "wtg" {
                let blocking = upstream[t.id] ?? []
                out[t.id] = NextStep(text: "Waiting on upstream", tone: "blocked",
                                     detail: blocking.isEmpty ? nil : blocking.joined(separator: ", "),
                                     checklist: [], code: "wait_upstream")
            } else if status == "rdy" {
                out[t.id] = NextStep(text: overdue ? "Overdue: start now" : "Start work",
                                     tone: overdue ? "warning" : "action", detail: nil, checklist: [], code: "start")
            } else if status == "ip" {
                out[t.id] = NextStep(text: overdue ? "Overdue: submit playblast" : "Submit playblast for review",
                                     tone: overdue ? "warning" : "action",
                                     detail: v.flatMap { $0.string("code").map { "Latest: \($0)" } },
                                     checklist: [], code: "submit_playblast")
            } else {
                out[t.id] = NextStep(text: statusNames[status] ?? status, tone: "waiting", detail: nil, checklist: [], code: "status")
            }
        }
        return out
    }

    static func stepsForRevisions(tasks: [SGEntity], notesByTask: [Int: [TaskNote]], versions: [Int: SGEntity]) -> [Int: NextStep] {
        var out: [Int: NextStep] = [:]
        for t in tasks {
            let status = t.string("sg_status_list") ?? ""
            let v = versions[t.id]
            let notes = (notesByTask[t.id] ?? []).filter(\.isForMe)
            let latestNoteDate = notes.first?.createdDate
            let resubmitted: Bool = {
                guard let v, v.string("sg_status_list") == "prew", let vd = dateOf(v) else { return false }
                guard let nd = latestNoteDate else { return true }
                return vd > nd
            }()
            if resubmitted, let v {
                out[t.id] = NextStep(text: "Resubmitted: awaiting review", tone: "waiting",
                                     detail: "\(v.string("code") ?? "") \(agoText(dateOf(v)) ?? "")",
                                     checklist: [], code: "resubmitted")
            } else {
                let detail = notes.isEmpty ? nil : "\(notes.count) note\(notes.count == 1 ? "" : "s")"
                out[t.id] = NextStep(text: kickbackText[status] ?? "Address notes and resubmit", tone: "warning",
                                     detail: detail, checklist: [], code: kickbackCode(status))
            }
        }
        return out
    }

    static func stepsForPendingTech(tasks: [SGEntity]) -> [Int: NextStep] {
        Dictionary(uniqueKeysWithValues: tasks.map { t in
            let step = t.string("sg_status_list") == "hld"
                ? NextStep(text: "On hold", tone: "blocked", detail: nil, checklist: [], code: "on_hold")
                : NextStep(text: "Waiting on tech check", tone: "waiting", detail: nil, checklist: [], code: "tech_check")
            return (t.id, step)
        })
    }

    static func stepsForPendingReview(versions: [SGEntity]) -> [Int: NextStep] {
        Dictionary(uniqueKeysWithValues: versions.map { v in
            (v.id, NextStep(text: "Waiting on review", tone: "waiting",
                            detail: "Submitted \(agoText(dateOf(v)) ?? "")", checklist: [], code: "wait_review"))
        })
    }

    func stepsForApprovals(versions: [SGEntity], known: KnownProgress, shading: [Int: String]) -> [Int: NextStep] {
        var out: [Int: NextStep] = [:]
        for v in versions {
            let ent = v.link("entity") ?? [:]
            let entType = ent["type"] as? String
            let entId = (ent["id"] as? NSNumber)?.intValue
            let director = Self.directorOrLater.contains(v.string("sg_status_list") ?? "")
            if entType != "Shot" {
                let shStatus = entId.flatMap { shading[$0] }
                let shadingOpen = shStatus != nil && shStatus != "fin" && shStatus != "na"
                let detail = "Manual step; assets have no QC" + (shadingOpen ? " · also flip FXShading" : "")
                out[v.id] = director
                    ? NextStep(text: "Flip task status to Final", tone: "action", detail: detail, checklist: [], code: "flip_final")
                    : NextStep(text: "Waiting on director", tone: "waiting", detail: nil, checklist: [], code: "wait_director")
                continue
            }
            guard let shotId = entId else { continue }
            let shotKey = "Shot/\(shotId)"
            let taskId = (v.link("sg_task")?["id"] as? NSNumber)?.intValue
            let taskTags = taskId.flatMap { known.tags[$0] } ?? []
            var lines = Self.cacheChecklist(tags: taskTags,
                                            published: known.caches[shotKey] ?? [:],
                                            previous: Self.previousPlayblast(in: known.versions, before: v))
            let missing = lines.filter { $0.state == "missing" }.map(\.label)
            let doneCount = lines.filter { $0.state == "ok" || $0.state == "stale" }.count
            let cacheSummary = !taskTags.isEmpty
                ? "Caches \(doneCount)/\(taskTags.count)"
                : "No FX tags on the task; \(lines.count) cache(s) published"

            var qc = known.qcs[shotKey]
            if let q = qc, let qd = Self.dateOf(q), let vd = Self.dateOf(v), qd < vd {
                lines.insert(CheckLine(label: "Earlier QC, before this version", state: "info",
                                       detail: "\(q.string("code") ?? "") · \(Self.agoText(qd) ?? "")", kind: "qc", at: nil), at: 0)
                qc = nil
            }
            if let qc { lines.insert(Self.qcCheck(qc), at: 0) }
            lines.insert(Self.playblastCheck(v), at: 0)

            let qcStatus = qc?.string("sg_status_list")
            var step: NextStep
            if qcStatus == "fin", let qc {
                step = NextStep(text: "QC finaled: shot done", tone: "done", detail: qc.string("code"), checklist: lines, code: "qc_done")
            } else if let qcStatus, Self.kickbackStatuses.contains(qcStatus), let qc {
                step = NextStep(text: "QC kicked back: fix and resubmit QC", tone: "warning", detail: qc.string("code"), checklist: lines, code: "qc_kickback")
            } else if let qcStatus, ["prew", "ptech"].contains(qcStatus), let qc {
                step = NextStep(text: "QC submitted: awaiting final", tone: "waiting",
                                detail: "\(qc.string("code") ?? "") \(Self.agoText(Self.dateOf(qc)) ?? "")", checklist: lines, code: "qc_waiting")
            } else if let qc, let qcStatus {
                step = NextStep(text: "QC is \(Self.qcStatusText(qcStatus))", tone: "waiting",
                                detail: "\(qc.string("code") ?? "") \(Self.agoText(Self.dateOf(qc)) ?? "") · \(cacheSummary)",
                                checklist: lines, code: "qc_other")
            } else if !director, !taskTags.isEmpty, missing.isEmpty {
                step = NextStep(text: "Optional: send QC render", tone: "optional",
                                detail: "Waiting on director · \(cacheSummary) published", checklist: lines, code: "send_qc_optional")
            } else if !director {
                step = NextStep(text: "Waiting on director", tone: "waiting",
                                detail: "Optional: publish caches early · \(cacheSummary)", checklist: lines, code: "wait_director")
            } else if !missing.isEmpty {
                step = NextStep(text: "Publish caches", tone: "action",
                                detail: "\(cacheSummary) · missing \(missing.joined(separator: ", "))", checklist: lines, code: "publish_caches")
            } else {
                step = NextStep(text: "Send QC render", tone: "action", detail: "\(cacheSummary) published", checklist: lines, code: "send_qc")
            }
            if let qc { step.qcAt = qc.string("created_at") }
            out[v.id] = step
        }
        return out
    }

    /// `--shot-facts <shotId> [taskId]` — used by `ShotRun.swift` checklist.
    func shotFactsJSON(shotId: Int, taskId: Int?) async throws -> [String: Any] {
        let shot: [String: Any] = ["type": "Shot", "id": shotId]
        let pbFilters: [Any] = if let taskId {
            [["sg_task", "is", ["type": "Task", "id": taskId]], ["code", "contains", Self.playblastCode], ["sg_status_list", "is_not", "vwd"]]
        } else {
            [["entity", "is", shot], ["code", "contains", "_fx_"], ["code", "contains", Self.playblastCode], ["sg_status_list", "is_not", "vwd"]]
        }
        async let namesTask = statusNames(for: "Version")
        async let pbTask = findOne("Version", filters: pbFilters, fields: ["code", "sg_status_list", "created_at"], sort: "-created_at")
        async let cachesTask = publishedCaches(for: [shot])
        async let qcTask = latestQCRenders(entities: [shot])
        let (names, pb, cachesMap, qcMap) = try await (namesTask, pbTask, cachesTask, qcTask)

        func verDict(_ v: SGEntity?) -> Any {
            guard let v else { return NSNull() }
            let st = v.string("sg_status_list") ?? ""
            return [
                "code": v.string("code") ?? "",
                "status": st,
                "statusName": names[st] ?? st,
                "created": v.string("created_at") ?? "",
            ] as [String: Any]
        }
        let caches = (cachesMap["Shot/\(shotId)"] ?? [:]).mapValues { c -> [String: Any] in
            ["version": c.version, "created": c.createdISO]
        }
        return [
            "playblast": verDict(pb),
            "qc": verDict(qcMap["Shot/\(shotId)"]),
            "caches": caches,
        ]
    }
}

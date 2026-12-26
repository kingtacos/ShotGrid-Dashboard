import Foundation

/// Direct ShotGrid (Flow Production Tracking) REST API client in native Swift.
///
/// Authenticates with `local_config.json` (`site`, `login`, `password`) using OAuth
/// password grant + automatic refresh token renewal. Runs over `URLSession` with
/// HTTP/2 connection reuse — no Python subprocess needed.
actor ShotGridClient {
    struct Config: Decodable {
        let site: String
        let login: String
        let password: String
        let project_id: Int
        let project_name: String?
    }

    struct SGEntity: @unchecked Sendable {
        let type: String
        let id: Int
        let attributes: [String: Any]
        let relationships: [String: Any]

        func string(_ key: String) -> String? { attributes[key] as? String }
        func int(_ key: String) -> Int? { (attributes[key] as? NSNumber)?.intValue }
        func dict(_ key: String) -> [String: Any]? { attributes[key] as? [String: Any] }

        /// Single linked entity (`relationships.<key>.data`, or `attributes.<key>` for dotted paths like `entity.Shot.sg_episode`).
        func link(_ key: String) -> [String: Any]? {
            if let rel = (relationships[key] as? [String: Any])?["data"] as? [String: Any] { return rel }
            return attributes[key] as? [String: Any]
        }

        /// Multi-entity link (`relationships.<key>.data`, or `attributes.<key>` for dotted paths like `entity.Shot.tags`).
        func links(_ key: String) -> [[String: Any]] {
            if let rel = (relationships[key] as? [String: Any])?["data"] as? [[String: Any]] { return rel }
            return attributes[key] as? [[String: Any]] ?? []
        }

        func linkName(_ key: String) -> String? {
            let d = link(key)
            return (d?["name"] as? String) ?? (d?["code"] as? String)
        }
    }

    enum ClientError: LocalizedError {
        case missingConfig(String)
        case httpError(Int, String)
        case invalidResponse(String)
        case invalidArgument(String)

        var errorDescription: String? {
            switch self {
            case .missingConfig(let path): return "Missing or invalid ShotGrid config at \(path)"
            case .httpError(let code, let body): return "ShotGrid HTTP \(code): \(body.prefix(240))"
            case .invalidResponse(let msg): return "ShotGrid response error: \(msg)"
            case .invalidArgument(let msg): return msg
            }
        }
    }

    private static let imageNotesCount = 10
    static let annotVersionRegex = try! NSRegularExpression(pattern: #"^annot_version_(\d+)\.\d+\."#)
    private static let annotFrameRegex = try! NSRegularExpression(pattern: #"\.(\d+)\.(?:png|jpe?g)$"#, options: [.caseInsensitive])

    let root: URL
    let session: URLSession
    private var config: Config?
    private var accessToken: String?
    private var refreshToken: String?
    private var tokenExpiresAt: Date = .distantPast
    private var tokenTask: Task<String, Error>?

    private var cachedUser: SGEntity?
    private var statusRecords: [String: String]?
    private var statusRecordsTask: Task<[String: String], Error>?
    private var statusSchema: [String: (valid: [String], hidden: Set<String>, display: [String: String])] = [:]
    var apiCalls = 0
    var publishCache: [String: [SGEntity]] = [:]
    var publishedUpTo: [String: Int] = [:]
    var publishCacheLoaded = false
    var assetTypesCache: [String: Set<String>] = [:]
    var userGroupsCache: [Int: Set<Int>] = [:]

    func siteURL() throws -> String {
        try loadConfig().site
    }

    func projectId() throws -> Int {
        try loadConfig().project_id
    }

    func projectRef() throws -> [String: Any] {
        ["type": "Project", "id": try projectId()]
    }

    func projectName() -> String {
        (try? loadConfig().project_name).flatMap { $0.isEmpty ? nil : $0 } ?? "ShotGrid"
    }

    func following(userId: Int, projectId: Int? = nil) async throws -> [(type: String, id: Int)] {
        let pid = try projectId ?? self.projectId()
        let pageSize = 500
        var out: [(type: String, id: Int)] = []
        var nextPath: String? = "/api/v1/entity/human_users/\(userId)/following?project_id=\(pid)&page[size]=\(pageSize)"
        while let currentPath = nextPath {
            let json = try await requestJSON(method: "GET", path: currentPath)
            let rows = json["data"] as? [[String: Any]] ?? []
            for row in rows {
                if let t = row["type"] as? String, let id = (row["id"] as? NSNumber)?.intValue {
                    out.append((t, id))
                }
            }
            if rows.count >= pageSize,
               let next = (json["links"] as? [String: Any])?["next"] as? String, !next.isEmpty {
                nextPath = next
            } else {
                nextPath = nil
            }
        }
        return out
    }

    init(root: URL) {
        self.root = root
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Auth

    private func loadConfig() throws -> Config {
        if let config { return config }
        let url = root.appendingPathComponent("local_config.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Config.self, from: data) else {
            throw ClientError.missingConfig(url.path)
        }
        config = decoded
        return decoded
    }

    private func token(forceRefresh: Bool = false, failedBearer: String? = nil) async throws -> (site: String, bearer: String) {
        let cfg = try loadConfig()
        let site = cfg.site.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let accessToken, Date() < tokenExpiresAt.addingTimeInterval(-30) {
            if !forceRefresh || (failedBearer != nil && accessToken != failedBearer) {
                return (site, accessToken)
            }
        }
        if let existing = tokenTask {
            return (site, try await existing.value)
        }
        let refresh = forceRefresh ? nil : refreshToken
        let task = Task<String, Error> {
            if let refresh {
                if let renewed = try? await self.requestToken(site: site, params: [
                    "grant_type": "refresh_token",
                    "refresh_token": refresh,
                ]) {
                    return renewed
                }
            }
            return try await self.requestToken(site: site, params: [
                "grant_type": "password",
                "username": cfg.login,
                "password": cfg.password,
            ])
        }
        tokenTask = task
        defer { tokenTask = nil }
        return (site, try await task.value)
    }

    private func requestToken(site: String, params: [String: String]) async throws -> String {
        guard let url = URL(string: "\(site)/api/v1/auth/access_token") else {
            throw ClientError.invalidArgument("Invalid ShotGrid site URL: \(site)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&=%"))
        let encoded = params.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&")
        req.httpBody = Data(encoded.utf8)
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["access_token"] as? String else {
            throw ClientError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 600
        self.accessToken = token
        self.refreshToken = json["refresh_token"] as? String ?? self.refreshToken
        self.tokenExpiresAt = Date().addingTimeInterval(expiresIn)
        return token
    }

    // MARK: - Low-level REST

    private static func plural(_ entityType: String) -> String {
        switch entityType {
        case "HumanUser": return "human_users"
        case "Status": return "statuses"
        case "Reply": return "replies"
        case "Note": return "notes"
        case "Task": return "tasks"
        case "Shot": return "shots"
        case "Asset": return "assets"
        case "Version": return "versions"
        case "Attachment": return "attachments"
        case "PublishedFile": return "published_files"
        case "PublishEvent": return "publish_events"
        case "EventLogEntry": return "event_log_entries"
        case "Group": return "groups"
        case "Playlist": return "playlists"
        default: return entityType.lowercased() + "s"
        }
    }

    private func requestJSON(method: String, path: String, body: Any? = nil, contentType: String = "application/json",
                             retryAuth: Bool = true) async throws -> [String: Any] {
        apiCalls += 1
        let (site, bearer) = try await token()
        let full = path.hasPrefix("http") ? path : "\(site)\(path)"
        guard let url = URL(string: full) else { throw ClientError.invalidArgument("Bad URL: \(full)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401, retryAuth {
            _ = try await token(forceRefresh: true, failedBearer: bearer)
            return try await requestJSON(method: method, path: path, body: body, contentType: contentType, retryAuth: false)
        }
        guard (200..<300).contains(code) else {
            throw ClientError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClientError.invalidResponse("Expected JSON object")
        }
        return json
    }

    private static func parseEntity(_ raw: [String: Any]) -> SGEntity? {
        guard let id = (raw["id"] as? NSNumber)?.intValue,
              let type = raw["type"] as? String else { return nil }
        return SGEntity(
            type: type,
            id: id,
            attributes: raw["attributes"] as? [String: Any] ?? [:],
            relationships: raw["relationships"] as? [String: Any] ?? [:]
        )
    }

    func find(_ entityType: String, filters: Any, fields: [String], sort: String? = nil, limit: Int? = nil) async throws -> [SGEntity] {
        let pageSize = min(limit ?? 500, 500)
        var query = ["page[size]=\(pageSize)"]
        if let sort { query.append("sort=\(sort)") }
        let path = "/api/v1/entity/\(Self.plural(entityType))/_search?\(query.joined(separator: "&"))"
        let isHash = filters is [String: Any]
        let contentType = isHash ? "application/vnd+shotgun.api3_hash+json" : "application/vnd+shotgun.api3_array+json"
        let body: [String: Any] = ["filters": filters, "fields": fields]

        var results: [SGEntity] = []
        var nextPath: String? = path
        while let currentPath = nextPath {
            let json = try await requestJSON(method: "POST", path: currentPath, body: body, contentType: contentType)
            let rows = (json["data"] as? [[String: Any]] ?? []).compactMap(Self.parseEntity)
            results.append(contentsOf: rows)
            if let limit, results.count >= limit {
                return Array(results.prefix(limit))
            }
            if rows.count >= pageSize,
               let next = (json["links"] as? [String: Any])?["next"] as? String, !next.isEmpty {
                nextPath = next
            } else {
                nextPath = nil
            }
        }
        return results
    }

    func findOne(_ entityType: String, filters: Any, fields: [String], sort: String? = nil) async throws -> SGEntity? {
        try await find(entityType, filters: filters, fields: fields, sort: sort, limit: 1).first
    }

    func update(_ entityType: String, id: Int, fields: [String: Any]) async throws -> SGEntity {
        let json = try await requestJSON(method: "PUT", path: "/api/v1/entity/\(Self.plural(entityType))/\(id)", body: fields)
        guard let raw = json["data"] as? [String: Any], let entity = Self.parseEntity(raw) else {
            throw ClientError.invalidResponse("Missing entity in update response")
        }
        return entity
    }

    func create(_ entityType: String, fields: [String: Any]) async throws -> SGEntity {
        let json = try await requestJSON(method: "POST", path: "/api/v1/entity/\(Self.plural(entityType))", body: fields)
        guard let raw = json["data"] as? [String: Any], let entity = Self.parseEntity(raw) else {
            throw ClientError.invalidResponse("Missing entity in create response")
        }
        return entity
    }

    // MARK: - Shared Lookups (cached per session)

    func currentUser() async throws -> SGEntity {
        if let cachedUser { return cachedUser }
        let cfg = try loadConfig()
        guard let user = try await findOne("HumanUser", filters: [["login", "is", cfg.login]], fields: ["name", "login"]) else {
            throw ClientError.invalidResponse("User '\(cfg.login)' not found in ShotGrid")
        }
        cachedUser = user
        return user
    }

    private func loadStatusInfo(for entityType: String) async throws -> (valid: [String], hidden: Set<String>, display: [String: String]) {
        if statusRecords == nil {
            if let existing = statusRecordsTask {
                statusRecords = try await existing.value
            } else {
                let task = Task<[String: String], Error> {
                    let rows = try await self.find("Status", filters: [] as [Any], fields: ["code", "name"])
                    var map: [String: String] = [:]
                    for r in rows {
                        if let code = r.string("code"), let name = r.string("name") { map[code] = name }
                    }
                    return map
                }
                statusRecordsTask = task
                defer { statusRecordsTask = nil }
                statusRecords = try await task.value
            }
        }
        if let hit = statusSchema[entityType] { return hit }
        let json = try await requestJSON(method: "GET", path: "/api/v1/schema/\(Self.plural(entityType))/fields/sg_status_list")
        let props = (json["data"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        let valid = (props["valid_values"] as? [String: Any])?["value"] as? [String] ?? []
        let hidden = Set((props["hidden_values"] as? [String: Any])?["value"] as? [String] ?? [])
        let display = (props["display_values"] as? [String: Any])?["value"] as? [String: String] ?? [:]
        let info = (valid, hidden, display)
        statusSchema[entityType] = info
        return info
    }

    func statusNames(for entityType: String) async throws -> [String: String] {
        let info = try await loadStatusInfo(for: entityType)
        var merged = statusRecords ?? [:]
        for (k, v) in info.display { merged[k] = v }
        return merged
    }

    func statusChoices(for entityType: String) async throws -> [StatusChoice] {
        let info = try await loadStatusInfo(for: entityType)
        let names = try await statusNames(for: entityType)
        return info.valid.filter { !info.hidden.contains($0) }.map {
            StatusChoice(code: $0, name: names[$0] ?? $0)
        }
    }

    // MARK: - Wave 1 Endpoints

    /// `--statuses`
    func allStatusChoices() async throws -> [String: [StatusChoice]] {
        async let task = statusChoices(for: "Task")
        async let version = statusChoices(for: "Version")
        return try await ["Task": task, "Version": version]
    }

    /// `--set-status <Task|Version> <id> <code>`
    func setStatus(entityType: String, entityId: Int, code: String) async throws -> (status: String, statusName: String) {
        guard entityType == "Task" || entityType == "Version" else {
            throw ClientError.invalidArgument("Can't set the status of a \(entityType)")
        }
        let choices = try await statusChoices(for: entityType)
        guard choices.contains(where: { $0.code == code }) else {
            throw ClientError.invalidArgument("\(code) isn't a \(entityType) status")
        }
        let row = try await update(entityType, id: entityId, fields: ["sg_status_list": code])
        let names = try await statusNames(for: entityType)
        let actual = row.string("sg_status_list") ?? code
        return (actual, names[actual] ?? actual)
    }

    /// `--reply <note id> <text>`
    func postReply(noteId: Int, text: String) async throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ClientError.invalidArgument("The reply is empty") }
        let row = try await create("Reply", fields: [
            "entity": ["type": "Note", "id": noteId],
            "content": trimmed,
        ])
        return row.id
    }

    /// `--qc-version <shotId> [since]`
    func qcVersion(shotId: Int, since: String? = nil) async throws -> QCVersion? {
        var filters: [Any] = [
            ["entity", "is", ["type": "Shot", "id": shotId]],
            ["code", "contains", "_fx_fx_qcrender_"],
        ]
        if let since, !since.isEmpty {
            filters.append(["created_at", "greater_than", since])
        }
        guard let v = try await findOne("Version", filters: filters,
                                        fields: ["code", "sg_status_list", "created_at"],
                                        sort: "-created_at"),
              let code = v.string("code") else { return nil }
        let names = try await statusNames(for: "Version")
        let status = v.string("sg_status_list")
        return QCVersion(code: code, status: status, statusName: status.map { names[$0] ?? $0 }, created: v.string("created_at"))
    }

    /// `--find <text>`
    func findEntities(_ text: String, limit: Int = 8) async throws -> [FoundEntity] {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 else { return [] }
        let contains: [Any] = words.map { ["code", "contains", $0] }
        let baseFilters: [Any] = [
            ["project", "is", try projectRef()],
            ["sg_status_list", "is_not", "omt"],
        ] + contains

        async let userTask = currentUser()
        async let shotsTask = find("Shot", filters: baseFilters,
                                   fields: ["code", "sg_status_list", "sg_episode"], sort: "code", limit: limit)
        async let assetsTask = find("Asset", filters: baseFilters,
                                    fields: ["code", "sg_status_list", "sg_episode_debut", "sg_asset_type"], sort: "code", limit: limit)
        async let namesTask = statusNames(for: "Task")

        let (user, shots, assets, names) = try await (userTask, shotsTask, assetsTask, namesTask)
        let entities = shots + assets
        guard !entities.isEmpty else { return [] }

        let refs = entities.map { ["type": $0.type, "id": $0.id] as [String: Any] }
        let tasks = try await find("Task",
                                   filters: [["entity", "in", refs], ["step.Step.code", "is", "FX"]],
                                   fields: ["entity", "content", "sg_status_list", "task_assignees", "step.Step.code"])

        var byEntity: [String: [SGEntity]] = [:]
        for t in tasks {
            if let ent = t.link("entity"), let et = ent["type"] as? String, let eid = (ent["id"] as? NSNumber)?.intValue {
                byEntity["\(et)/\(eid)", default: []].append(t)
            }
        }

        return entities.compactMap { e -> FoundEntity? in
            guard let code = e.string("code") else { return nil }
            let fx = Self.pickFXTask(byEntity["\(e.type)/\(e.id)"] ?? [])
            let assignees = fx?.links("task_assignees") ?? []
            let artists = assignees.compactMap { $0["name"] as? String }
            let fxStatus = fx?.string("sg_status_list")
            let mine = assignees.contains { ($0["id"] as? NSNumber)?.intValue == user.id }
            return FoundEntity(
                type: e.type,
                id: e.id,
                code: code,
                episode: e.linkName("sg_episode") ?? e.linkName("sg_episode_debut"),
                assetType: e.string("sg_asset_type"),
                fxArtists: artists,
                fxStatus: fxStatus,
                fxStatusName: fxStatus.map { names[$0] ?? $0 },
                mine: mine,
                thumb: nil,
                finished: nil,
                filmstrip: nil,
                tags: nil
            )
        }
    }

    private static func pickFXTask(_ tasks: [SGEntity]) -> SGEntity? {
        tasks.first { ($0.string("content") ?? "").lowercased() == "fx" }
            ?? tasks.first { ($0.string("step.Step.code") ?? "") == "FX" && ($0.string("content") ?? "").lowercased() != "fxshading" }
    }

    /// `--attachments <id...>` — downloads missing image attachments into `cache/attachments/`.
    func attachments(ids: [Int]) async throws -> [String: String] {
        let dir = root.appendingPathComponent("cache/attachments")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let existing = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var byID: [Int: URL] = [:]
        for file in existing where file.pathExtension != "part" {
            let stem = file.deletingPathExtension().lastPathComponent
            if let id = Int(stem) { byID[id] = file }
        }

        var out: [String: String] = [:]
        var missing: [Int] = []
        for id in ids {
            if let found = byID[id] {
                out[String(id)] = "cache/attachments/\(found.lastPathComponent)"
            } else {
                missing.append(id)
            }
        }
        guard !missing.isEmpty else { return out }

        let rows = try await find("Attachment", filters: [["id", "in", missing]], fields: ["this_file"])
        for row in rows {
            guard let info = row.dict("this_file"),
                  let contentType = info["content_type"] as? String, contentType.hasPrefix("image/"),
                  let urlStr = info["url"] as? String, let url = URL(string: urlStr) else { continue }
            let name = info["name"] as? String ?? ""
            let ext = URL(fileURLWithPath: name).pathExtension
            let suffix = ext.isEmpty ? "png" : ext
            let filename = "\(row.id).\(suffix)"
            let target = dir.appendingPathComponent(filename)
            let tmp = dir.appendingPathComponent("\(row.id).\(UUID().uuidString).part")
            do {
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                try data.write(to: tmp, options: .atomic)
                guard Darwin.rename(tmp.path, target.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                out[String(row.id)] = "cache/attachments/\(filename)"
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                throw error
            }
        }
        return out
    }

    /// `--shot-notes <id> [Shot|Asset]` — exact JSON contract used by `Houdini-Session-Tools/shot_notes.py`.
    func shotNotesJSON(id shotId: Int, entityType: String = "Shot") async throws -> Data {
        guard entityType == "Shot" || entityType == "Asset" else {
            throw ClientError.invalidArgument("Notes are read for a Shot or an Asset, not \(entityType)")
        }
        guard let shot = try await findOne(entityType, filters: [["id", "is", shotId]], fields: ["code"]),
              let shotCode = shot.string("code") else {
            throw ClientError.invalidArgument("No \(entityType.lowercased()) \(shotId)")
        }
        let ref: [String: Any] = ["type": entityType, "id": shotId]
        let noteFilters: [String: Any] = [
            "logical_operator": "or",
            "conditions": [
                ["note_links", "is", ref],
                ["tasks.Task.entity", "is", ref],
            ],
        ]
        let notes = try await find("Note", filters: noteFilters,
                                   fields: ["subject", "content", "created_by", "created_at", "note_links", "tasks", "attachments"],
                                   sort: "-created_at")

        // Fetch replies for all notes in one query.
        var repliesByNote: [Int: [[String: Any]]] = [:]
        if !notes.isEmpty {
            let noteRefs = notes.map { ["type": "Note", "id": $0.id] as [String: Any] }
            let replies = try await find("Reply", filters: [["entity", "in", noteRefs]],
                                         fields: ["entity", "content", "user", "created_at"],
                                         sort: "created_at")
            for r in replies {
                guard let ent = r.link("entity"), let nid = (ent["id"] as? NSNumber)?.intValue else { continue }
                var entry: [String: Any] = [
                    "content": r.string("content") ?? "",
                ]
                if let author = r.linkName("user") { entry["author"] = author } else { entry["author"] = NSNull() }
                if let created = r.string("created_at") { entry["created"] = created } else { entry["created"] = NSNull() }
                repliesByNote[nid, default: []].append(entry)
            }
        }

        // Look up sg_first_frame for any annot_version_<id> drawovers.
        var versionIDs = Set<Int>()
        for n in notes {
            for a in n.links("attachments") {
                let name = a["name"] as? String ?? ""
                let ns = name as NSString
                if let m = Self.annotVersionRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
                   let vid = Int(ns.substring(with: m.range(at: 1))) {
                    versionIDs.insert(vid)
                }
            }
        }
        var starts: [Int: Int] = [:]
        if !versionIDs.isEmpty {
            let versions = try await find("Version", filters: [["id", "in", Array(versionIDs)]], fields: ["sg_first_frame"])
            for v in versions {
                if let first = v.int("sg_first_frame") { starts[v.id] = first }
            }
        }

        // Build attachment refs and download the newest 10 notes' images.
        var refsByNote: [Int: [[String: Any]]] = [:]
        var wantedIDs: [Int] = []
        for (idx, n) in notes.enumerated() {
            var refs: [[String: Any]] = []
            for a in n.links("attachments") {
                guard let aid = (a["id"] as? NSNumber)?.intValue,
                      let name = a["name"] as? String else { continue }
                let lower = name.lowercased()
                guard lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") else { continue }
                var refObj: [String: Any] = ["id": aid, "name": name]
                let ns = name as NSString
                if let m = Self.annotVersionRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
                   let vid = Int(ns.substring(with: m.range(at: 1))),
                   let first = starts[vid] {
                    refObj["firstFrame"] = first
                }
                refs.append(refObj)
                if idx < Self.imageNotesCount { wantedIDs.append(aid) }
            }
            refsByNote[n.id] = refs
        }

        let files = wantedIDs.isEmpty ? [:] : (try await attachments(ids: wantedIDs))

        let formattedNotes: [[String: Any]] = notes.map { n in
            let versionLink = n.links("note_links").first { ($0["type"] as? String) == "Version" }
            let versionName = (versionLink?["name"] as? String) ?? (versionLink?["code"] as? String)
            let taskNames = n.links("tasks").compactMap { $0["name"] as? String }
            let noteAttachments: [[String: Any]] = (refsByNote[n.id] ?? []).map { ref in
                var out = ref
                if let aid = ref["id"] as? Int, let rel = files[String(aid)] {
                    out["path"] = root.appendingPathComponent(rel).path
                }
                if let name = ref["name"] as? String, name.hasPrefix("annot_"),
                   let first = ref["firstFrame"] as? Int {
                    let ns = name as NSString
                    if let m = Self.annotFrameRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
                       let offset = Int(ns.substring(with: m.range(at: 1))) {
                        out["frame"] = first + offset
                    }
                }
                return out
            }
            return [
                "id": n.id,
                "subject": n.string("subject") ?? "",
                "content": n.string("content") ?? "",
                "author": n.linkName("created_by") ?? NSNull(),
                "created": n.string("created_at") ?? NSNull(),
                "version": versionName ?? NSNull(),
                "tasks": taskNames,
                "attachments": noteAttachments,
                "replies": repliesByNote[n.id] ?? [],
            ]
        }

        let payload: [String: Any] = [
            "shot": ["id": shotId, "code": shotCode, "type": entityType],
            "notes": formattedNotes,
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }
}

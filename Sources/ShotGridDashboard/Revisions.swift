import SwiftUI
import UniformTypeIdentifiers

/// Revisions worked by Claude (Daniel, 2026-10-15): "complete the task till it's happy
/// then make a playblast for me to review, then another round if needed". A round
/// writes a brief (the shot, its notes and asks, annotated frames, the rigs' NOTES,
/// earlier rounds and Daniel's feedback) and runs Claude Code headless in the Rigs
/// repo (its AGENTS.md "Unattended revision runs" rules) with only the agreed
/// Houdini tools: no publishing, no submitting, no statuses, no Python, no shell.
/// The run Save++'s once (notes "r1", "r2"…), works the notes, playblasts (it opens
/// in slimRV) and writes result.json. Agreed with the Rigs and shots hub.
struct RevisionRound: Equatable, Codable {
    var round: Int
    var folder: String
    /// "running", "done", "partial", "failed" or "stopped".
    var state: String
    var started: Date
    var finished: Date?
    /// What the run is doing now (its last tool or line), while it runs.
    var activity: String?
    var summary: String?
    var leftForDaniel: [String] = []
    var sceneOut: String?
    var playblast: String?
    /// Daniel's words after reviewing, for the next round.
    var feedback: String?
    /// Something the run did that it shouldn't have (checked from its transcript).
    var warning: String?
    /// Every step it took, in order (Daniel: "a scrollable list of the actions it's done").
    var actions: [String]? = nil
    /// Daniel's own instructions for this round, on top of the notes ("tweak x param").
    var instructions: String? = nil
    /// Screenshots you pasted for this round, copied into its brief folder.
    var images: [String]? = nil
    /// An asset round edited inside a rig: the fix only exists once Daniel publishes the
    /// HDA (result.json "hda_publish_needed", Rigs hub rules for asset rounds).
    var hdaPublishNeeded: Bool? = nil
    /// "api" (billed to Daniel's API credits) or "plan" (his Claude plan login).
    var billing: String? = nil
    /// What the run cost, from claude's result line (on the plan it's notional).
    var costUSD: Double? = nil
    /// What it changed, from result.json's "changes" (Daniel: the summary paragraph
    /// was hard to parse).
    var changes: [RevisionChange]? = nil
    /// While it runs: how many tokens into its current thinking (0 when it isn't thinking).
    var thinking: Int? = nil
}

/// One change, in short: "arriveFrame 1011 → 1006" on comet_trail_a_02, and why.
struct RevisionChange: Equatable, Codable {
    var what: String
    var node: String
    var why: String?

    /// result.json's "changes" (Houdini-Rigs/REVISION_RUNS.md), in the order applied.
    static func list(in result: [String: Any]) -> [RevisionChange] {
        (result["changes"] as? [[String: Any]] ?? []).map { row in
            let node = ((row["node"] as? String) ?? "") as NSString
            func value(_ v: Any?) -> String {
                if let d = v as? [String: Any] {
                    if let keys = d["keyframes"] as? [Any], !keys.isEmpty { return "\(keys.count) keys" }
                    if let e = d["expression"] as? String { return e }
                    return value(d["value"])
                }
                if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                    let x = n.doubleValue
                    return x == x.rounded() && abs(x) < 1e9 ? String(Int(x)) : String(format: "%g", x)
                }
                if let b = v as? Bool { return b ? "on" : "off" }
                if let t = v as? String { return t.isEmpty ? "\"\"" : (t as NSString).lastPathComponent }
                return "—"
            }
            let what: String
            switch row["op"] as? String {
            case "set_parm": what = "\(row["parm"] as? String ?? "?")  \(value(row["before"])) → \(value(row["after"]))"
            case "create_node": what = "Added " + node.lastPathComponent + ((row["type"] as? String).map { " (\($0))" } ?? "")
            case "delete_node": what = "Removed " + node.lastPathComponent
            case "set_input": what = "Input \(row["index"] as? Int ?? 0)  \(value(row["before"])) → \(value(row["after"]))"
            case "set_flag": what = "\(row["flag"] as? String ?? "flag")  \(value(row["before"])) → \(value(row["after"]))"
            case let op: what = (op ?? "change").replacingOccurrences(of: "_", with: " ")
            }
            // "note 360750: …" — the note's number means nothing at a glance.
            let why = (row["why"] as? String)?
                .replacingOccurrences(of: #"^note \d+:\s*"#, with: "", options: .regularExpression)
            let on = ["create_node", "delete_node"].contains(row["op"] as? String ?? "") ? "" : node.lastPathComponent
            return RevisionChange(what: what, node: on, why: why?.isEmpty == true ? nil : why)
        }
    }
}

extension DashboardStore {
    static let rigsRepo = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/Codex/Houdini-Rigs")
    static let sessionTools = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/Codex/Houdini-Session-Tools")
    static let roundMinutes = 50
    /// Spending cap per round on Daniel's Claude account (claude --max-budget-usd).
    static let roundBudgetUSD = 30

    // MARK: Screenshots for a round

    private var draftImagesFolder: URL { briefsFolder.appendingPathComponent("drafts") }

    /// ⌘V in a round's instructions box (or its Paste Image button): an image on the
    /// clipboard, or image files copied in Finder, become screenshots for the round.
    @discardableResult
    func pasteRevisionImage(_ itemId: Int, from pasteboard: NSPasteboard = .general) -> Bool {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]) as? [URL] ?? []
        if !files.isEmpty {
            return files.reduce(false) { added, file in addRevisionImage(itemId, file: file) || added }
        }
        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
        return addRevisionImage(itemId, data: png, ext: "png")
    }

    /// An image file dropped on (or pasted into) the instructions box.
    @discardableResult
    func addRevisionImage(_ itemId: Int, file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file) else { return false }
        return addRevisionImage(itemId, data: data, ext: file.pathExtension.isEmpty ? "png" : file.pathExtension.lowercased())
    }

    private func addRevisionImage(_ itemId: Int, data: Data, ext: String) -> Bool {
        let folder = draftImagesFolder.appendingPathComponent(String(itemId))
        let file = folder.appendingPathComponent("\(UUID().uuidString.prefix(8)).\(ext)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch { return false }
        revisionDraftImages[itemId, default: []].append(file.path)
        return true
    }

    func removeRevisionImage(_ itemId: Int, _ path: String) {
        revisionDraftImages[itemId]?.removeAll { $0 == path }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The Houdini tools a round may use, and those it never may (Rigs hub, agreed).
    static let revisionAllowed = [
        "inspect_asset_definition", "inspect_focus", "inspect_geometry", "inspect_network", "inspect_nodes",
        "inspect_snippets", "get_context", "get_shot_context", "rig_state", "snapshot_network", "view_network",
        "check_vex", "check_controls", "edit", "save_scene",
        "request_status", "capture_houdini", "shot_checklist", "shot_status", "list_scenes",
        "scene_assets", "search_snippets",  // read-only; r2 lost turns asking for them (Rigs hub)
        // Asset-level changes in a localized copy (Rigs 2d0f586, Daniel approved 2026-10-27):
        // Studio Localize Node Definition through Session Tools, and the definition save
        // that only writes that recorded copy (bd10df7). Neither publishes.
        "localize_hda", "save_local_hda",
        // Loading additional rig instances (e.g. multiple proxies) or a requested studio rig
        // into the open scene with proper pipeline element/cacher setup.
        "load_studio_asset",
    ].map { "mcp__houdini_session__\($0)" } + ["Read", "Glob", "Grep", "ToolSearch"]
    static let revisionDenied = [
        "execute_python", "publish_asset_package", "publish_rig_from_mac", "publish_scene_caches", "publish_studio_rig",
        "prepare_asset_publish", "prepare_rig_publish_on_mac", "cache_cachers", "cache_status", "qc_queue_open",
        "update_studio_tools", "load_asset_package", "copy_asset_package", "export_asset_package",
        "download_asset_package", "author_subnet_asset", "shot_answer", "shot_cancel",
        // Setup is the dashboard's (Rigs hub 465ba88): the run never opens, Save++'s,
        // or switches the shot.
        "open_scene", "save_scene_version", "set_shotgrid_shot",
        "probe",  // can cook other frames, the same risk as 1370 r1's capture
        "shot_run",  // the playblast is the dashboard's, after the run ends (Daniel, 2026-10-16)
    ].map { "mcp__houdini_session__\($0)" } + ["Bash", "NotebookEdit", "WebFetch", "WebSearch"]
    // Not "Edit": Claude's permissions treat writing a file as an edit, so denying Edit
    // also blocked the brief folder's result.json (1370, round 1). Edits and writes are
    // allowed only inside the brief folder; anything else is refused in a headless run.

    /// The Rigs repo's AGENTS.md, handed to the run as part of its instructions.
    static var revisionRules: String {
        let agents = (try? String(contentsOf: rigsRepo.appendingPathComponent("AGENTS.md"), encoding: .utf8)) ?? ""
        return "These are the Houdini-Rigs repo's AGENTS.md rules; the \"Unattended revision runs\" section governs this run.\n\n" + agents
    }

    /// The Rigs repo's AGENTS.md carries the rules an unattended round follows.
    static var revisionRulesReady: Bool {
        let agents = rigsRepo.appendingPathComponent("AGENTS.md")
        return (try? String(contentsOf: agents, encoding: .utf8))?.contains("Unattended revision runs") ?? false
    }

    static var assetRevisionRulesReady: Bool {
        let runs = rigsRepo.appendingPathComponent("REVISION_RUNS.md")
        return (try? String(contentsOf: runs, encoding: .utf8))?.contains("hda_publish_needed") ?? false
    }

    private var briefsFolder: URL { root.appendingPathComponent(Demo.enabled ? "build/test/briefs" : "cache/briefs") }

    /// Rounds for a row, newest last (kept on disk beside the briefs).
    func loadRevisionRounds() {
        let index = briefsFolder.appendingPathComponent("rounds.json")
        guard let data = try? Data(contentsOf: index),
              let saved = try? JSONDecoder().decode([String: [RevisionRound]].self, from: data) else { return }
        revisionRounds = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int(k).map { ($0, v) } })
        // No round runs across a relaunch: its process is gone. Any "running" left (not
        // only the newest: an old bug left one behind on 1370) is stopped, and a stopped
        // round that saved nothing, duplicating another of the same number, is dropped.
        for (key, rounds) in revisionRounds {
            var fixed = rounds.map { round -> RevisionRound in
                guard round.state == "running" else { return round }
                var round = round
                round.state = "stopped"
                round.activity = "The dashboard closed while it ran"
                return round
            }
            // Rounds from before "changes" were shown: read them from result.json.
            for i in fixed.indices where fixed[i].changes == nil && fixed[i].state != "running" {
                let file = URL(fileURLWithPath: fixed[i].folder).appendingPathComponent("result.json")
                if let data = try? Data(contentsOf: file),
                   let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    fixed[i].changes = RevisionChange.list(in: result)
                }
            }
            let saved = fixed.filter { $0.sceneOut != nil }
            fixed.removeAll { r in
                r.sceneOut == nil && r.state != "done"
                    && saved.contains { $0.round == r.round && $0.folder != r.folder }
            }
            revisionRounds[key] = fixed
        }
    }

    private func saveRevisionRounds() {
        guard !Demo.enabled else { return }
        try? FileManager.default.createDirectory(at: briefsFolder, withIntermediateDirectories: true)
        let plain = Dictionary(uniqueKeysWithValues: revisionRounds.map { (String($0.key), $0.value) })
        try? JSONEncoder().encode(plain).write(to: briefsFolder.appendingPathComponent("rounds.json"), options: .atomic)
    }

    /// Starts a round on a Revisions shot: brief, then the headless run.
    func startRevisionRound(_ item: Item, feedback: String?) async {
        // Shots, and assets (2026-10-21: the asset's latest fx scene, no Run Shot).
        guard item.linkType == "Shot" || item.linkType == "Asset", let shotId = item.linkId else { return }
        // One round at a time anywhere: they all drive the same studio Houdini (the
        // dashboard owns this lock; the run can only write in its own brief folder).
        if let busy = revisionRounds.first(where: { $0.value.last?.state == "running" }) ?? (revisionProcesses.isEmpty ? nil : revisionRounds.first) {
            let other = displaySections.flatMap(\.items).first { $0.id == busy.key }?.shortTitle ?? "another shot"
            notice = Notice(text: "A revisions round is already running on \(other); one at a time", isError: true)
            return
        }
        // No unattended round without the Rigs repo's rules for one (guard rails, hands-off list).
        guard Demo.enabled || Self.revisionRulesReady else {
            notice = Notice(text: "Waiting on the Rigs hub's \"Unattended revision runs\" rules in Houdini-Rigs/AGENTS.md", isError: true)
            return
        }
        // Assets have their own rules (HDA publish flag, no interface changes, hands-off
        // placeholders): no asset round until REVISION_RUNS.md describes them.
        guard Demo.enabled || item.linkType == "Shot" || Self.assetRevisionRulesReady else {
            notice = Notice(text: "Waiting on the Rigs hub's asset rules for revision rounds (Houdini-Rigs/REVISION_RUNS.md)", isError: true)
            return
        }
        // Nothing to work, nothing to start (e.g. a task kicked back with no written note yet):
        // Revisions with no note on it, so the round ran on an empty brief and did nothing).
        let typed = !(feedback ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let pasted = !(revisionDraftImages[item.id] ?? []).isEmpty
        if !typed, !pasted, !(item.notes ?? []).contains(where: \.isForMe) {
            notice = Notice(text: "\(item.shortTitle) has no notes for you to work: type what to change (or paste a screenshot), then start the round",
                            isError: true)
            return
        }
        // A round that stopped before its Save++ changed nothing: the retry takes its number.
        if let last = revisionRounds[item.id]?.last, last.sceneOut == nil, ["failed", "stopped"].contains(last.state) {
            revisionRounds[item.id]?.removeLast()
        }
        let round = (revisionRounds[item.id]?.count ?? 0) + 1
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let folder = briefsFolder.appendingPathComponent("\(item.linkName ?? "shot")-r\(round)-\(stamp)")
        // Registered at once, before anything slow: this is the lock. Two clicks a second
        // apart started two runs on 1370 while the first was still reading the checklist.
        if let previous = revisionRounds[item.id]?.indices.last, let feedback, !feedback.isEmpty {
            revisionRounds[item.id]?[previous].feedback = feedback
        }
        var starting = RevisionRound(round: round, folder: folder.path, state: "running", started: Date(),
                                     activity: "Writing the brief")
        if let feedback, !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { starting.instructions = feedback }
        revisionRounds[item.id, default: []].append(starting)
        clearDoneMarks(item)
        // The brief names the work scene: read the shot's checklist first if it hasn't
        // been (round 1 on 1370 stopped with no scene to start from).
        if !Demo.enabled, item.linkType == "Shot", (shotChecklists[item.id]?.scene ?? "").isEmpty {
            await readChecklist(item, connection: Self.houdiniConnection)
        }
        // The annotated frames: download any not on disk yet, then wait a moment for them.
        let notes = (item.notes ?? []).filter(\.isForMe)
        loadAttachments(notes.flatMap { $0.attachments ?? [] })
        for _ in 0..<20 where notes.flatMap({ $0.attachments ?? [] }).contains(where: { attachmentFiles[$0.id] == nil }) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        // The scene is set up by our own tools first (Daniel: "things that can be done
        // programmatically before handing off to Claude"): set shot, open or build, the
        // tagged rigs, Save++ "rN". Claude starts only if that finished.
        var setup: [String: Any]? = nil
        if !Demo.enabled {
            setRevisionActivity(item.id, folder: folder.path, item.linkType == "Asset"
                                ? "Setting up the scene: the latest fx scene, Save++ r\(round)"
                                : "Setting up the scene: shot, scene, Save++ r\(round)")
            switch await setUpRevisionScene(item, shotId: shotId, round: round) {
            case .success(let scene):
                setup = ["done": true, "scene": scene, "version": Self.sceneVersion(scene) as Any]
            case .failure(let problem):
                if let i = roundIndex(item.id, folder: folder.path),
                   revisionRounds[item.id]?[i].state == "running" {
                    revisionRounds[item.id]?[i].state = "failed"
                    revisionRounds[item.id]?[i].finished = Date()
                    revisionRounds[item.id]?[i].activity = nil
                    revisionRounds[item.id]?[i].summary = "Setup didn't finish, so Claude wasn't started: \(problem.message)"
                }
                saveRevisionRounds()
                return
            }
        }
        // User may have stopped the round during checklist/setup.
        guard let liveIdx = roundIndex(item.id, folder: folder.path),
              revisionRounds[item.id]?[liveIdx].state == "running" else { return }
        var brief = revisionBrief(item, shotId: shotId, round: round, notes: notes, folder: folder)
        if let setup {
            brief["setup"] = setup
            if item.linkType == "Asset" { brief["scene"] = setup["scene"] }  // no shot checklist for assets
        }
        // Your screenshots for this round go into its folder, beside the brief.
        let drafts = revisionDraftImages[item.id] ?? []
        if !drafts.isEmpty {
            let images = folder.appendingPathComponent("daniel_images")
            try? FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            let copied = drafts.compactMap { path -> String? in
                let target = images.appendingPathComponent((path as NSString).lastPathComponent)
                return (try? FileManager.default.moveItem(atPath: path, toPath: target.path)) != nil ? target.path : nil
            }
            revisionDraftImages[item.id] = nil
            brief["daniel_images"] = copied
            if let i = roundIndex(item.id, folder: folder.path) { revisionRounds[item.id]?[i].images = copied }
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: brief, options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent("brief.json"))
        } catch {
            notice = Notice(text: "Brief not written: \(error.localizedDescription)", isError: true)
            revisionRounds[item.id]?.removeAll { $0.folder == folder.path }
            return
        }
        setRevisionActivity(item.id, folder: folder.path, "Starting")
        saveRevisionRounds()
        log("revisions: round \(round) for \(item.linkName ?? "") in \(folder.lastPathComponent)")
        Metrics.shared.click("round_start", ["shot": Metrics.shot(item), "round": round, "chars": feedback?.count ?? 0,
                                             "frames": Metrics.frameMentions(feedback ?? ""), "screenshots": drafts.count,
                                             "after_review_s": Metrics.shared.seconds(since: "review:\(item.id)") ?? -1,
                                             "after_round_s": Metrics.shared.seconds(since: "roundend:\(item.id)") ?? -1])
        if Demo.enabled { Task { await demoRound(item) }; return }
        launchRevisionRun(item, folder: folder, round: round)
    }

    struct SetupProblem: Error { let message: String }

    /// Set shot, open (or build), add and wire the tagged rigs, Save++ with notes "rN",
    /// as one Run Shot run you can watch (and answer, if it asks). The scene it ends on,
    /// as shot_status reports it, is what the run must find open.
    private func setUpRevisionScene(_ item: Item, shotId: Int, round: Int) async -> Result<String, SetupProblem> {
        let connection = Self.houdiniConnection
        if let offline = houdiniOffline(connection) { return .failure(.init(message: offline)) }
        if item.linkType == "Asset" {
            // No Run Shot for assets: the latest fx scene, opened and Save++'d "rN".
            do {
                let result = try await runHoudini(connection, ["assetround", String(shotId), "r\(round)"]) as? [String: Any]
                log("revisions: asset setup opened, first cook at \(result?["first_cook_at"] as? String ?? "?")")
                guard let hip = result?["hip"] as? String, !hip.isEmpty else {
                    return .failure(.init(message: "Houdini didn't report its open scene after setup"))
                }
                if result?["unsaved_changes"] as? Bool == true {
                    return .failure(.init(message: "\((hip as NSString).lastPathComponent) has unsaved changes after setup"))
                }
                return .success(hip)
            } catch {
                return .failure(.init(message: error.localizedDescription))
            }
        }
        var args = runArgs(item, shotId)
        // No rig set-up: a shot in revisions already has its rigs wired (Daniel, 2026-10-27).
        args["plan_steps"] = ["set_shot", "open", "add_assets", "save"]
        args["save_notes"] = "r\(round)"
        do {
            let started = try await callHoudini(connection, "shot_run", args)
            if started["started"] as? Bool == false {
                let busy = started["busy"] as? [String: Any] ?? [:]
                let shot = busy["shot"] as? String ?? "another shot"
                let step = busy["step"] as? String ?? "run"
                return .failure(.init(message: "Houdini is busy with \(shot)'s \(step)"))
            }
            guard let run = started["run"] as? String else { return .failure(.init(message: "no setup run was started")) }
            if var list = shotChecklists[item.id] { list.run = run; list.state = "running"; shotRuns[item.id] = list }
            await followRun(item, run: run, connection: connection)
            guard let ended = shotRuns[item.id], ended.run == run else { return .failure(.init(message: "the setup run was lost")) }
            guard ended.state == "done" else {
                let failed = ended.steps.first { $0.state == "failed" }
                return .failure(.init(message: failed.map { "\($0.title): \($0.detail ?? "failed")" }
                                      ?? "the setup run ended \(ended.state)"))
            }
            // The scene exactly as the run's get_context will report it ("hip"), so its
            // check compares like with like (Rigs hub); saved, or the run would stop.
            var context = try await callHoudini(connection, "get_context")
            guard let hip = (context["hip"] ?? context["scene"]) as? String, !hip.isEmpty else {
                return .failure(.init(message: "Houdini didn't report its open scene after setup"))
            }
            if context["unsaved_changes"] as? Bool == true {
                _ = try? await callHoudini(connection, "save_scene")
                context = try await callHoudini(connection, "get_context")
            }
            if context["unsaved_changes"] as? Bool == true {
                return .failure(.init(message: "\((hip as NSString).lastPathComponent) has unsaved changes after setup"))
            }
            if let reported = ended.scene, reported != hip {
                log("revisions: setup reported \(reported), Houdini has \(hip)")
            }
            return .success(hip)
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    /// "…_v005.hip" → 5.
    nonisolated static func sceneVersion(_ path: String) -> Int? {
        (path.range(of: #"_v(\d+)\.hip"#, options: .regularExpression)).flatMap { Int(path[$0].dropFirst(2).dropLast(4)) }
    }

    private func revisionBrief(_ item: Item, shotId: Int, round: Int, notes: [TaskNote], folder: URL) -> [String: Any] {
        let tags = runAssets(item)
        // Which notes are on the newest reviewed version (Daniel: older ones were probably
        // done by the version after them; 1160's v001 note left Claude guessing). The
        // newest note's version is the one in review; a note with no version counts by date.
        let newest = notes.max { ($0.createdDate ?? .distantPast) < ($1.createdDate ?? .distantPast) }
        func version(_ note: TaskNote) -> String? { note.version.flatMap { $0.isEmpty ? nil : $0 } }
        let reviewed = newest.flatMap(version)
        let reviewedFrom = notes.filter { version($0) != nil && version($0) == reviewed }.compactMap(\.createdDate).min()
        func isCurrent(_ note: TaskNote) -> Bool {
            if let version = version(note), reviewed != nil { return version == reviewed }
            return (note.createdDate ?? .distantPast) >= (reviewedFrom ?? .distantPast)
        }
        let noteRows: [[String: Any]] = notes.map { note in
            let asks = noteReadings[note.id]?.myAsks ?? checklists[note.id]?.items ?? []
            let frames: [[String: Any]] = (note.attachments ?? []).compactMap { ref in
                guard let file = attachmentFiles[ref.id] else { return nil }
                var row: [String: Any] = ["image": root.appendingPathComponent(file).path, "name": ref.name]
                if let frame = ref.frameIndex { row["frame"] = frame }
                return row
            }
            return ["id": note.id, "author": note.author ?? "", "created": note.created ?? "", "version": note.version ?? "",
                    "text": note.content, "asks": asks, "annotated_frames": frames,
                    "replies": note.replies.map { ["author": $0.author ?? "", "text": $0.content] },
                    "status": isCurrent(note) ? "current" : "earlier",
                    "status_detail": isCurrent(note)
                        ? "On the version in review\(reviewed.map { " (\($0))" } ?? ""): work it."
                        : "Written on \(version(note) ?? "an earlier version"); \(reviewed ?? "a later version") came after it, so it was probably done then. Context only: don't redo it. If the scene clearly still needs it, say so in left_for_daniel rather than changing it."]
        }
        let earlier: [[String: Any]] = (revisionRounds[item.id] ?? []).filter { $0.folder != folder.path }.map { r in
            ["round": r.round, "summary": r.summary ?? "", "scene_out": r.sceneOut ?? "", "playblast": r.playblast ?? "",
             "left_for_daniel": r.leftForDaniel, "daniel_feedback": r.feedback ?? "", "state": r.state]
        }
        return [
            "round": round,
            "save_notes": "r\(round)",
            // Daniel's own words for this round, on top of the notes: follow them first.
            "daniel_instructions": revisionRounds[item.id]?.first(where: { $0.folder == folder.path })?.instructions ?? "",
            (item.linkType == "Asset" ? "asset" : "shot"): ["code": item.linkName ?? "", "shotgrid_id": shotId, "task": item.taskName ?? "FX",
                     "task_id": item.taskId ?? item.id, "fx_tags": tags],
            "scene": shotChecklists[item.id]?.scene ?? "",
            "notes": noteRows,
            "earlier_rounds": earlier,
            "result_path": folder.appendingPathComponent("result.json").path,
            "rules": "Follow AGENTS.md \"Unattended revision runs\". Never ask anyone anything; leave what's outside the rules for Daniel.",
        ]
    }

    /// claude -p in the Rigs repo, with the Houdini tools server and only the agreed tools.
    /// The Keychain item holding Daniel's Anthropic API key, for rounds billed to API
    /// credits. He adds it himself; the dashboard never reads it (claude's apiKeyHelper does).
    static let apiKeyService = "shotgrid-dashboard-anthropic-api"

    /// An API key is in the Keychain (the lookup prints only its attributes, not the key).
    nonisolated static func apiKeyStored() -> Bool {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        check.arguments = ["find-generic-password", "-s", apiKeyService]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        guard (try? check.run()) != nil else { return false }
        check.waitUntilExit()
        return check.terminationStatus == 0
    }

    private func launchRevisionRun(_ item: Item, folder: URL, round: Int) {
        let mcp = ["mcpServers": ["houdini_session": [
            "command": Self.sessionTools.appendingPathComponent(".venv/bin/python").path,
            "args": [Self.sessionTools.appendingPathComponent("scripts/run_server.py").path]]]]
        let mcpFile = folder.appendingPathComponent("mcp.json")
        try? JSONSerialization.data(withJSONObject: mcp, options: .prettyPrinted).write(to: mcpFile)
        // A guard that blocks, before it happens, any Houdini call a round must never make
        // (scripts/revision_guard.py): not studio, shot_run beyond the playblast, Save++
        // notes other than "rN". The transcript check after the round stays as a backstop.
        let guardScript = root.appendingPathComponent("scripts/revision_guard.py").path
        var settings: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "mcp__houdini_session__.*",
                                                  "hooks": [["type": "command", "command": "/usr/bin/python3 \(guardScript)"]]]]]]
        // Billed to API credits (Daniel's toggle): claude gets the key from the Keychain
        // itself, in its own config folder (logged in, it ignores an API key and uses the plan).
        let useAPI = Demo.defaults.bool(forKey: "roundsUseAPICredits") && Self.apiKeyStored()
        let apiConfig = root.appendingPathComponent("cache/claude-api")
        if useAPI {
            settings["apiKeyHelper"] = "/usr/bin/security find-generic-password -s \(Self.apiKeyService) -w"
            try? FileManager.default.createDirectory(at: apiConfig, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        if let i = roundIndex(item.id, folder: folder.path) { revisionRounds[item.id]?[i].billing = useAPI ? "api" : "plan" }
        let settingsFile = folder.appendingPathComponent("settings.json")
        try? JSONSerialization.data(withJSONObject: settings, options: .prettyPrinted).write(to: settingsFile)
        // claude -p loads CLAUDE.md, not AGENTS.md: the rules are read first, by name.
        let prompt = """
        First read AGENTS.md (the "Unattended revision runs" section) and REVISION_RUNS.md in this folder; \
        they are your rules and the result.json shape. Revision round \(round). Work the brief at \(folder.appendingPathComponent("brief.json").path) \
        following AGENTS.md "Unattended revision runs". The dashboard has already set the scene up and \
        saved it as "r\(round)" (brief.setup.scene): check with get_context that it's open, then work the \
        notes marked status "current" (an "earlier" note is context, probably done already: \
        don't redo it) and daniel_instructions (with any screenshots in brief.daniel_images: look at them) until \
        you're satisfied, save in place as you go, write result.json \
        at the brief's result_path, and stop. Don't playblast: the dashboard does it after you end. \
        Use connection='studio' for every Houdini call. Never ask anyone anything.
        """
        let claude = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/claude")
        let process = Process()
        process.executableURL = claude
        var environment = ProcessInfo.processInfo.environment
        environment["REVISION_SAVE_NOTES"] = "r\(round)"
        environment["ANTHROPIC_API_KEY"] = nil  // only the Keychain key, and only when billed to API
        if useAPI { environment["CLAUDE_CONFIG_DIR"] = apiConfig.path }
        process.environment = environment
        process.currentDirectoryURL = Self.rigsRepo
        process.arguments = ["-p", prompt, "--output-format", "stream-json", "--verbose",
                             // Claude's thinking as summaries in the stream (Daniel: "the current
                             // claude step should show its thinking"). Headless, only the flag does
                             // it: the showThinkingSummaries setting is for interactive sessions,
                             // and without either the thinking blocks come back empty.
                             "--thinking-display", "summarized",
                             "--mcp-config", mcpFile.path, "--strict-mcp-config",
                             "--settings", settingsFile.path,
                             // Only the run's own settings: no user plugins or their hooks
                             // (a plugin's SessionEnd hook failed in 1370's runs).
                             "--setting-sources", "project,local",
                             // The rules are in the run's instructions for certain, not only
                             // asked for in the prompt (claude -p doesn't load AGENTS.md).
                             "--append-system-prompt", Self.revisionRules,
                             "--add-dir", folder.path,
                             "--allowedTools", (Self.revisionAllowed + ["Write(/\(folder.path)/**)", "Edit(/\(folder.path)/**)"])
                                .joined(separator: ","),
                             "--disallowedTools", Self.revisionDenied.joined(separator: ","),
                             "--max-budget-usd", String(Self.roundBudgetUSD),
                             // Pinned, so the plan and API credits run the same (an API round's
                             // own config folder has no settings): Opus 5.5 at medium (Daniel).
                             "--model", "claude-opus-5-5", "--effort", "medium"]
        let transcript = folder.appendingPathComponent("transcript.jsonl")
        FileManager.default.createFile(atPath: transcript.path, contents: nil)
        let pipe = Pipe()
        process.standardOutput = pipe
        let errors = folder.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        process.standardError = (try? FileHandle(forWritingTo: errors)) ?? FileHandle.nullDevice
        let writer = try? FileHandle(forWritingTo: transcript)
        let id = item.id
        let pending = LineBuffer()  // stream-json lines can split across reads
        let ioQueue = DispatchQueue(label: "shotgrid.revisions.transcript")
        var writerClosed = false
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            ioQueue.async {
                if !writerClosed { try? writer?.write(contentsOf: data) }
            }
            let lines = pending.complete(data)
            let steps = Self.actions(inLines: lines)
            let thinking = Self.thinkingTokens(inLines: lines)
            guard !steps.isEmpty || thinking != nil else { return }
            Task { @MainActor in
                if !steps.isEmpty { self?.addRevisionActions(id, folder: folder.path, steps) }
                if let thinking { self?.setRevisionThinking(id, folder: folder.path, thinking) }
            }
        }
        process.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let status = proc.terminationStatus
            ioQueue.async { [weak self] in
                if !writerClosed {
                    if let tail = try? pipe.fileHandleForReading.readToEnd(), !tail.isEmpty {
                        try? writer?.write(contentsOf: tail)
                    }
                    try? writer?.close()
                    writerClosed = true
                }
                Task { @MainActor in await self?.finishRevisionRound(item, folder: folder, exitStatus: status) }
            }
        }
        do {
            try process.run()
            revisionProcesses[id] = process
            // About 50 minutes a round at most (the run also keeps its own time).
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.roundMinutes * 60))
                if process.isRunning {
                    await MainActor.run { self?.log("revisions: round \(round) hit \(Self.roundMinutes) min, stopping") }
                    process.terminate()
                }
            }
        } catch {
            setRevisionState(id, "failed", activity: "Claude didn't start: \(error.localizedDescription)")
        }
    }

    /// The last thing the run did, in a few words, from its stream-json lines.
    /// Each step in complete stream-json lines, in plain words: what it looked at or
    /// changed, and what Claude says. Plumbing (loading tools, reading its own rules,
    /// writing its report, polling) is left out (Daniel: the raw list was unreadable).
    nonisolated static func actions(inLines lines: [Substring]) -> [String] {
        var out: [String] = []
        for line in lines {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let content = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            if json["type"] as? String == "user" {
                // What a tool answered, when it's worth a line: an error, or geometry's counts.
                for block in content where block["type"] as? String == "tool_result" {
                    if let result = toolResult(block) { out.append(result) }
                }
                continue
            }
            guard json["type"] as? String == "assistant" else { continue }
            for block in content {
                if block["type"] as? String == "tool_use", let name = block["name"] as? String {
                    if let step = describe(tool: name, input: block["input"] as? [String: Any] ?? [:]) { out.append(step) }
                } else if block["type"] as? String == "text", let text = block["text"] as? String {
                    let first = text.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                    if !first.isEmpty { out.append("💬 " + String(first.prefix(220))) }
                } else if block["type"] as? String == "thinking", let text = block["thinking"] as? String {
                    // A summary of its thinking (showThinkingSummaries); empty when withheld.
                    let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
                    if !flat.isEmpty { out.append("💭 " + String(flat.prefix(600))) }
                }
            }
        }
        return out
    }

    /// A tool's answer as a line: "⚠︎ …" for an error (e.g. an edit rolled back),
    /// back, then Claude tried another way), "→ 27 points, 5 prims at f1045" for geometry.
    nonisolated static func toolResult(_ block: [String: Any]) -> String? {
        let text: String
        if let s = block["content"] as? String { text = s }
        else { text = (block["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ") }
        let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        if block["is_error"] as? Bool == true || json?["ok"] as? Bool == false {
            let error = json?["error"] as? [String: Any]
            let message = (error?["message"] as? String) ?? (json?["error"] as? String) ?? text
            let flat = message.split(whereSeparator: \.isNewline).joined(separator: " ")
            return flat.isEmpty ? nil : "⚠︎ " + String(flat.prefix(200))
        }
        if let points = json?["points"] as? Int, let prims = json?["primitives"] as? Int {
            let frame = (json?["frame"] as? NSNumber).map { " at f\(Int($0.doubleValue))" } ?? ""
            return "→ \(points.formatted()) points, \(prims.formatted()) prims" + frame
        }
        return nil
    }

    /// How far into its thinking it is (claude's "thinking_tokens" events), or 0 once it
    /// acts or speaks again; nil when these lines say nothing about it.
    nonisolated static func thinkingTokens(inLines lines: [Substring]) -> Int? {
        var now: Int?
        for line in lines {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if json["type"] as? String == "system", json["subtype"] as? String == "thinking_tokens" {
                now = (json["estimated_tokens"] as? Int) ?? now
            } else if json["type"] as? String == "assistant" {
                now = 0
            }
        }
        return now
    }

    /// One tool call as a short plain sentence, or nil for plumbing.
    nonisolated static func describe(tool name: String, input: [String: Any]) -> String? {
        let tool = name.replacingOccurrences(of: "mcp__houdini_session__", with: "")
        func last(_ value: Any?) -> String? { (value as? String).map { ($0 as NSString).lastPathComponent } }
        let node = last(input["path"] ?? input["node"] ?? (input["paths"] as? [String])?.first)
        switch tool {
        case "ToolSearch", "request_status", "Glob", "Grep": return nil
        case "Read":
            let file = (input["file_path"] as? String) ?? ""
            if file.hasSuffix("brief.json") { return "Read the brief" }
            if file.hasSuffix("AGENTS.md") || file.hasSuffix("REVISION_RUNS.md") { return nil }
            if file.contains("/attachments/") { return "Looked at the note's annotated frame" }
            return "Read " + (file as NSString).lastPathComponent
        case "Write", "Edit": return nil  // its own report
        case "get_context", "get_shot_context": return "Checked what Houdini has open"
        case "rig_state": return "Read the rig's controls" + (node.map { " (\($0))" } ?? "")
        case "edit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            let parms = edits.compactMap { ($0["parm"] ?? $0["name"]) as? String }
            let nodes = Set(edits.compactMap { last($0["node"] ?? $0["path"]) })
            let on = nodes.count == 1 ? " on \(nodes.first!)" : ""
            if !parms.isEmpty { return "Changed " + parms.joined(separator: ", ") + on }
            return "Made \(edits.count) change\(edits.count == 1 ? "" : "s")" + on
        case "save_scene": return "Saved in place"
        case "capture_houdini": return "Grabbed the current frame to check it"
        case "scene_assets": return "Listed the scene's assets"
        case "search_snippets": return "Searched Houdini snippets" + ((input["query"] as? String).map { " for “\($0)”" } ?? "")
        case "check_controls": return "Checked the rig's controls" + (node.map { " (\($0))" } ?? "")
        case "check_vex": return "Checked some VEX"
        case "list_scenes": return "Listed the shot's scenes"
        case "shot_checklist": return "Read the shot's checklist"
        default:
            let words = tool.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst() + (node.map { " · \($0)" } ?? "")
        }
    }

    nonisolated static func activity(in data: Data) -> String? {
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        for line in lines.reversed() {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  json["type"] as? String == "assistant",
                  let content = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in content.reversed() {
                if block["type"] as? String == "tool_use", let name = block["name"] as? String {
                    return name.replacingOccurrences(of: "mcp__houdini_session__", with: "").replacingOccurrences(of: "_", with: " ")
                }
                if block["type"] as? String == "text", let text = block["text"] as? String, !text.isEmpty {
                    return String(text.prefix(140))
                }
            }
        }
        return nil
    }

    /// The round a run belongs to, by its brief folder (never "the newest").
    private func roundIndex(_ id: Int, folder: String) -> Int? {
        revisionRounds[id]?.firstIndex { $0.folder == folder }
    }

    private func addRevisionActions(_ id: Int, folder: String, _ steps: [String]) {
        guard let i = roundIndex(id, folder: folder) else { return }
        let actions = Array(((revisionRounds[id]?[i].actions ?? []) + steps).suffix(400))
        revisionRounds[id]?[i].actions = actions
        if revisionRounds[id]?[i].state == "running", let last = steps.last { revisionRounds[id]?[i].activity = last }
    }

    private func setRevisionThinking(_ id: Int, folder: String, _ tokens: Int) {
        guard let i = roundIndex(id, folder: folder), revisionRounds[id]?[i].state == "running",
              revisionRounds[id]?[i].thinking != tokens else { return }
        revisionRounds[id]?[i].thinking = tokens
    }

    private func setRevisionActivity(_ id: Int, folder: String, _ activity: String) {
        guard let i = roundIndex(id, folder: folder), revisionRounds[id]?[i].state == "running" else { return }
        revisionRounds[id]?[i].activity = activity
    }

    private func setRevisionState(_ id: Int, _ state: String, activity: String? = nil) {
        guard let last = revisionRounds[id]?.lastIndex(where: { $0.state == "running" }) ?? revisionRounds[id]?.indices.last
        else { return }
        revisionRounds[id]?[last].state = state
        revisionRounds[id]?[last].finished = Date()
        if let activity { revisionRounds[id]?[last].activity = activity }
        saveRevisionRounds()
    }

    /// The run ended: read result.json, check it kept to the plan, then show the playblast.
    private func finishRevisionRound(_ item: Item, folder: URL, exitStatus: Int32) async {
        if revisionProcesses[item.id]?.isRunning != true { revisionProcesses[item.id] = nil }
        guard let last = roundIndex(item.id, folder: folder.path) else { return }
        var round = revisionRounds[item.id]![last]
        if let data = try? Data(contentsOf: folder.appendingPathComponent("result.json")),
           let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // Shape: Houdini-Rigs/REVISION_RUNS.md.
            round.summary = result["summary"] as? String
            round.hdaPublishNeeded = result["hda_publish_needed"] as? Bool
            round.changes = RevisionChange.list(in: result)
            round.sceneOut = ((result["scene_out"] as? [String: Any])?["file"] ?? result["scene_out"]) as? String
            let playblast = result["playblast"] as? [String: Any]
            round.playblast = playblast?["status"] as? String == "done" ? playblast?["folder"] as? String : nil
            round.leftForDaniel = (result["left_for_daniel"] as? [[String: Any]] ?? []).map { row in
                let note = ((row["note"] as? [String: Any])?["text"] ?? row["note"]) as? String
                return [note.map { "\"\($0)\"" }, row["reason"] as? String].compactMap { $0 }.joined(separator: ": ")
            }
            // Stopped by you stays stopped, even with a result.json written along the way.
            round.state = round.state == "stopped" ? "stopped" : (result["partial"] as? Bool ?? false) ? "partial" : "done"
            if round.state == "partial", let why = (result["partial_detail"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
                ?? result["partial_reason"] as? String {
                round.summary = [round.summary, "Stopped part way: \(why)"].compactMap { $0 }.joined(separator: "\n")
            }
        } else {
            round.state = round.state == "stopped" ? "stopped" : "failed"
            // No result.json: the run's own last words say why.
            let lines = ((try? String(contentsOf: folder.appendingPathComponent("transcript.jsonl"), encoding: .utf8)) ?? "")
                .split(separator: "\n")
            let last = lines.reversed().lazy.compactMap { line -> String? in
                guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      json["type"] as? String == "result" else { return nil }
                return json["result"] as? String
            }.first
            round.summary = last.map { String($0.prefix(1200)) }
                ?? "No result.json (exit \(exitStatus)). See transcript.jsonl in \(folder.lastPathComponent)."
        }
        // A run never drives shot_run now (the guard blocks it); flag one that tried.
        let transcript = (try? String(contentsOf: folder.appendingPathComponent("transcript.jsonl"), encoding: .utf8)) ?? ""
        // The run's cost, from claude's result line.
        round.costUSD = transcript.split(separator: "\n").reversed().lazy.compactMap { line -> Double? in
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  json["type"] as? String == "result" else { return nil }
            return (json["total_cost_usd"] as? NSNumber)?.doubleValue
        }.first
        if transcript.contains("\"name\":\"mcp__houdini_session__shot_run\"") {
            round.warning = "The run tried to call shot_run (blocked). Check the shot."
        }
        // Claude's part ends with the saved scene. The playblast is ours, deterministic
        // (Daniel: "that should be the point where it ends"); the round stays running
        // (and locked) until it's done.
        var writeIndex = last
        if round.state == "done", !Demo.enabled {
            round.state = "running"
            round.activity = "Playblasting (the dashboard)"
            revisionRounds[item.id]?[writeIndex] = round
            saveRevisionRounds()
            let previousRunId = shotRuns[item.id]?.run
            if item.linkType == "Asset" {
                await playblastAsset(item)
            } else {
                await readChecklist(item, connection: Self.houdiniConnection)
                await startRun(item, connection: Self.houdiniConnection, until: "playblast", redo: ["playblast"], only: ["playblast"])
            }
            await loadPlayblasts()
            guard let i = roundIndex(item.id, folder: folder.path) else { return }
            writeIndex = i
            round = revisionRounds[item.id]![i]
            let ended = shotRuns[item.id]
            let isNewRun = ended?.run != nil && ended?.run != previousRunId
            if round.state == "stopped" {
                round.summary = [round.summary, "Playblast stopped by you."].compactMap { $0 }.joined(separator: "\n")
            } else if isNewRun, ended?.state == "done", let shot = item.playblastKey {
                round.state = "done"
                round.playblast = workPlayblasts[shot]?.folder ?? ended?.steps.first { $0.id == "playblast" }?.detail
            } else {
                round.state = "partial"
                let why = isNewRun
                    ? (ended?.steps.first { $0.state == "failed" }?.detail ?? "the playblast ended \(ended?.state ?? "without a status")")
                    : "the playblast never started"
                round.summary = [round.summary, "Playblast didn't finish: \(why)"].compactMap { $0 }.joined(separator: "\n")
            }
        }
        round.finished = Date()
        round.activity = nil
        revisionRounds[item.id]?[writeIndex] = round
        saveRevisionRounds()
        log("revisions: round \(round.round) for \(item.linkName ?? "") \(round.state)")
        Metrics.shared.event("round_end", ["shot": Metrics.shot(item), "round": round.round, "state": round.state,
                                           "s": Int((round.finished ?? Date()).timeIntervalSince(round.started)),
                                           "changes": round.changes?.count ?? 0, "left": round.leftForDaniel.count])
        Metrics.shared.mark("roundend:\(item.id)", reset: true)
        notice = Notice(text: "\(item.shortTitle): revisions round \(round.round) \(round.state == "done" ? "ready to review" : round.state)",
                        isError: round.state == "failed")
        if item.linkType == "Shot" { await readChecklist(item, connection: Self.houdiniConnection) }
        await loadPlayblasts()
        await syncRunQueueClaude(itemId: item.id, round: round)
    }

    /// An asset round's playblast: Session Tools' playblast step on the open asset scene
    /// (shot_run with entity_type Asset, 62c6526), followed like a shot's.
    private func playblastAsset(_ item: Item) async {
        guard let assetId = item.linkId else { return }
        let connection = Self.houdiniConnection
        do {
            let started = try await callHoudini(connection, "shot_run", ["shotgrid_id": assetId, "entity_type": "Asset",
                                                                         "plan_steps": ["playblast"], "redo": ["playblast"]])
            guard let run = started["run"] as? String else {
                shotRuns[item.id] = nil
                log("revisions: asset playblast not started: \(started)")
                return
            }
            shotRuns[item.id] = ShotRun(started)
            await followRun(item, run: run, connection: connection)
        } catch {
            log("revisions: asset playblast failed: \(error.localizedDescription)")
            var failed = shotRuns[item.id] ?? ShotRun([:])
            failed.state = "failed"
            shotRuns[item.id] = failed
        }
    }

    /// Reset: the shot's rounds are cleared, so the next one is Round 1 again (Daniel:
    /// "is there no way to reset the round status"). Their brief folders stay on disk.
    /// Asks first; not while a round is running.
    func resetRevisionRounds(_ item: Item) {
        guard let rounds = revisionRounds[item.id], !rounds.isEmpty else { return }
        guard rounds.last?.state != "running" else {
            notice = Notice(text: "Stop the running round first", isError: true)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Reset Claude rounds on \(item.shortTitle)?"
        alert.informativeText = "Its \(rounds.count) round\(rounds.count == 1 ? "" : "s") leave the dashboard and the next round starts at Round 1. The scenes Claude saved and the round folders in cache/briefs stay."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        revisionRounds[item.id] = nil
        revisionDraftImages[item.id] = nil
        saveRevisionRounds()
        log("revisions: reset \(rounds.count) rounds for \(item.linkName ?? "")")
        Metrics.shared.click("round_reset", ["shot": Metrics.shot(item), "rounds": rounds.count])
        notice = Notice(text: "\(item.shortTitle): Claude rounds reset")
    }

    func stopRevisionRound(_ item: Item) {
        Metrics.shared.click("round_stop", ["shot": Metrics.shot(item)])
        setRevisionState(item.id, "stopped", activity: "Stopped by you")
        if let process = revisionProcesses[item.id] {
            process.terminate()
        } else if shotRuns[item.id]?.isActive == true {  // the dashboard's setup or playblast
            Task { await cancelRun(item, connection: Self.houdiniConnection) }
        }
    }

    /// Demo mode: a made-up round.
    private func demoRound(_ item: Item) async {
        let steps = ["Read the brief", "💭 The note wants the sparks brighter and the fade done by 1072; intensity and fade_frames on spark_emit look like the controls, so I'll read those before changing anything.",
                     "Looked at the note's annotated frame", "⚠︎ in method 'new_IntParmTemplate', argument 5 of type 'int64'; changes rolled back",
                     "→ 55 points, 5 prims at f1045", "Checked what Houdini has open",
                     "💬 Preflight passes (v013 open, no unsaved changes). Inspecting the spark controls.",
                     "Read the rig's controls (spark_emit)", "Inspect nodes · spark_emit", "Changed intensity on spark_emit",
                     "Saved in place", "Read the rig's controls (fade)", "Changed fade_frames on spark_emit", "Saved in place",
                     "💬 Checking the look at the current frame.", "Grabbed the current frame to check it",
                     "Listed the scene's assets", "Searched Houdini snippets for “fade”", "Inspect geometry · OUT_GEO",
                     "💬 Spikes still match 1059; the fade now ends by 1072.", "Saved in place", "Checked what Houdini has open"]
        for (index, step) in steps.enumerated() {
            if let folder = revisionRounds[item.id]?.last?.folder {
                addRevisionActions(item.id, folder: folder, [step])
                setRevisionThinking(item.id, folder: folder, index == 1 ? 3100 : 0)
            }
            try? await Task.sleep(for: .milliseconds(Demo.test != nil ? 60 : 700))
        }
        guard let last = revisionRounds[item.id]?.indices.last else { return }
        revisionRounds[item.id]?[last].state = "done"
        revisionRounds[item.id]?[last].finished = Date()
        revisionRounds[item.id]?[last].activity = nil
        revisionRounds[item.id]?[last].summary = "Brightened the secondary sparks (spark_emit/intensity 1.2 → 1.6) and tightened the fade at the end (fade_frames 24 → 14). Checked frames 1010, 1040 and 1072; the spikes still match 1059. The note's COMP and DMP items belong to other departments and weren't touched. The trail's length is driven by the rig's Master Length, which also lengthens the side strands by the same amount; if you want the main trail alone longer, that needs a separate control on the rig, which is rig work. The alembic cache still holds the earlier sparks: re-caching is your click."
        revisionRounds[item.id]?[last].changes = [
            RevisionChange(what: "intensity  1.2 → 1.6", node: "spark_emit", why: "the secondary sparks read too dim"),
            RevisionChange(what: "fade_frames  24 → 14", node: "spark_emit", why: "the fade should end by 1072"),
        ]
        revisionRounds[item.id]?[last].sceneOut = "demo_shot_fx_v013.hip"
        revisionRounds[item.id]?[last].playblast = "/demo/playblast/v013"
        revisionRounds[item.id]?[last].leftForDaniel = ["\"Discuss the timing with anim\": a question for you, not a scene change",
                                                        "\"COMP: blur the sparks a bit\": a COMP item, not FX",
                                                        "\"DMP: rotate the matte\": a DMP item, not FX",
                                                        "Follow-up: the alembic cache still holds the earlier sparks; re-caching is your click"]
    }
}

/// The Run tab's round (Run tab redesign, approved 2026-10-27): what needs you first
/// (left for you), then what changed, Claude's note and steps, your next request, and
/// earlier rounds one line each. The round's state, Stop, Open in slimRV and Submit
/// are the card's, so the tab doesn't repeat them.
struct RevisionPanel: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    @AppStorage("houdiniConnection") private var connection = "studio"
    @State private var dropping = false
    @FocusState private var composing: Bool
    @State private var open: [String: Bool] = [:]
    @AppStorage("revisionStepsHeight") private var stepsHeight: Double = 180

    /// The request being typed, in the store so the card's Try Again can send it.
    private var text: Binding<String> {
        Binding(get: { store.revisionDraftText[item.id] ?? "" },
                set: { store.revisionDraftText[item.id] = $0.isEmpty ? nil : $0 })
    }

    var body: some View {
        let rounds = store.revisionRounds[item.id] ?? []
        let last = rounds.last
        VStack(alignment: .leading, spacing: 14) {
            if let last {
                header(last)
                current(last)
            } else {
                whatClaudeGets
            }
            if last?.state != "running" { composer(last) }
            if last == nil {
                Text("Sets up the scene, works the notes, saves as r1, then the dashboard playblasts it. Stops by itself at \(DashboardStore.roundMinutes) min or $\(DashboardStore.roundBudgetUSD).")
                    .font(Typo.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if rounds.count > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    Self.sectionLabel("Earlier rounds").padding(.bottom, 4)
                    ForEach(Array(rounds.dropLast().reversed()), id: \.folder) { earlier($0) }
                }
            }
        }
    }

    private func fold(_ key: String, opensWhile auto: Bool = false) -> Binding<Bool> {
        Binding(get: { open[key] ?? auto }, set: { open[key] = $0 })
    }

    private func toggle(_ key: String, _ what: String) {
        open[key] = !(open[key] ?? false)
        if open[key] == true { Metrics.shared.click("round_fold", ["what": what, "shot": Metrics.shot(item)]) }
    }

    // MARK: Before the first round

    /// What goes into the brief: the asks from your notes, the scene and its rigs.
    private var whatClaudeGets: some View {
        let notes = (item.notes ?? []).filter(\.isForMe)
        let asks: [(TaskNote, String)] = notes.flatMap { note in store.reading(note.id, note.content).myAsks.map { (note, $0) } }
        let frames = notes.reduce(0) { $0 + ($1.attachments ?? []).filter { $0.frameIndex != nil }.count }
        let scene = store.shotChecklists[item.id]?.scene.map(Self.version)
        let rigs = store.runAssets(item)
        return VStack(alignment: .leading, spacing: 6) {
            Self.sectionLabel("What Claude gets")
            VStack(alignment: .leading, spacing: 0) {
                if asks.isEmpty {
                    Text("No notes for you to work: type what to change below, or paste a screenshot.")
                        .font(Typo.note).foregroundStyle(.secondary).padding(.vertical, 9).padding(.horizontal, 12)
                }
                ForEach(Array(asks.prefix(8).enumerated()), id: \.offset) { index, pair in
                    if index > 0 { Divider().padding(.leading, 12) }
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Avatar(name: pair.0.author, size: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pair.1).font(Typo.note).fixedSize(horizontal: false, vertical: true)
                            Text([pair.0.author?.split(separator: " ").first.map(String.init),
                                  pair.0.createdDate.map(SectionTable.relativeText)].compactMap { $0 }.joined(separator: " · "))
                                .font(Typo.small).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 8).padding(.horizontal, 12)
                }
                if asks.count > 8 {
                    Text("and \(asks.count - 8) more").font(Typo.small).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.bottom, 8)
                }
                Divider()
                Text([scene.map { "Scene " + $0 }, rigs.isEmpty ? nil : "rigs " + rigs.joined(separator: ", "),
                      frames == 0 ? "no frames marked" : "\(frames) marked frame\(frames == 1 ? "" : "s")"]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(Typo.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8).padding(.horizontal, 12)
            }
            .panelCard(radius: 12, padding: 0)
        }
    }

    // MARK: The round

    /// Where a running round is: the dashboard setting up, Claude working, or the
    /// dashboard playblasting (Claude's part is over once it has written its summary).
    private enum Phase: Int { case setup, claude, playblast }

    private func phase(_ round: RevisionRound) -> Phase? {
        guard round.state == "running" else { return nil }
        if round.summary != nil { return .playblast }
        let doing = round.activity ?? ""
        return doing.hasPrefix("Writing the brief") || doing.hasPrefix("Setting up") ? .setup : .claude
    }

    /// The playblast's progress, 0…1, when Session Tools reports it.
    private var playblastProgress: Double? {
        guard let p = store.shotRuns[item.id]?.steps.first(where: { $0.id == "playblast" })?.progress else { return nil }
        if let percent = p.percent { return percent / 100 }
        return p.total > 0 ? Double(p.done) / Double(p.total) : nil
    }

    /// Round number, its state as a pill, the version and how long it took.
    private func header(_ round: RevisionRound) -> some View {
        let (label, color) = status(round)
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text("Round \(round.round)").font(.system(size: 14, weight: .semibold))
            Text(label).font(Typo.pill).foregroundStyle(color)
                .padding(.horizontal, 7).padding(.vertical, 1)
                .background(color.opacity(0.14), in: Capsule())
                .fixedSize()
            Spacer(minLength: 4)
            // On API credits, what it cost ("$1.23"; 0087a50).
            Text([round.state == "running" ? nil : round.sceneOut.map(Self.version), elapsed(round),
                  round.billing == "api" ? (round.costUSD.map { String(format: "$%.2f", $0) } ?? "API") : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(Typo.detail.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                .help(round.billing == "api" ? "Billed to your API credits" : "On your Claude plan")
        }
        .contextMenu {
            Button("Show the Round's Files") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: round.folder)])
            }
            if let summary = round.summary {
                Button("Copy Claude's Note") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary, forType: .string)
                }
            }
            Divider()
            Button("Reset Claude Rounds…") { store.resetRevisionRounds(item) }
                .disabled(round.state == "running")
        }
    }

    private func status(_ round: RevisionRound) -> (String, Color) {
        switch phase(round) {
        case .setup: return ("Setting up", .purple)
        case .claude: return ("Claude working", .purple)
        case .playblast: return ("Playblasting" + (playblastProgress.map { " \(Int($0 * 100))%" } ?? ""), .purple)
        case nil: break
        }
        switch round.state {
        case "done": return ((round.changes ?? []).isEmpty ? "No changes" : "Ready to review", .orange)
        case "partial": return ("Stopped part way", .orange)
        case "stopped": return (round.sceneOut == nil ? "Stopped at setup" : "Stopped", .secondary)
        default: return (round.sceneOut == nil ? "Failed at setup" : "Failed", .red)
        }
    }

    /// Three bars, set up · Claude · playblast, lit up to where the round is.
    private func phases(_ round: RevisionRound) -> some View {
        let at = phase(round)
        let failedAt: Int? = ["failed", "stopped"].contains(round.state) ? (round.sceneOut == nil ? 0 : round.summary == nil ? 1 : 2) : nil
        return HStack(spacing: 4) {
            ForEach(Array(["Set up", "Claude", "Playblast"].enumerated()), id: \.offset) { index, name in
                let color: Color = failedAt == index ? .red
                    : failedAt.map { index < $0 } ?? (at.map { index < $0.rawValue } ?? true) ? .green
                    : at?.rawValue == index ? .purple : Color.primary.opacity(0.12)
                VStack(alignment: .leading, spacing: 4) {
                    Capsule().fill(color).frame(height: 4)
                    HStack(spacing: 4) {
                        Text(name)
                        if index == 2, at == .playblast, let p = playblastProgress { Text("\(Int(p * 100))%").monospacedDigit() }
                    }
                    .font(Typo.small.weight(at?.rawValue == index || failedAt == index ? .semibold : .regular))
                    .foregroundStyle(failedAt == index ? Color.red : at?.rawValue == index ? Color.purple : Color.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func current(_ round: RevisionRound) -> some View {
        let running = round.state == "running"
        if running || ["failed", "stopped"].contains(round.state) { phases(round) }
        if phase(round) == .setup || phase(round) == .claude {
            // Everything it does, thinks and says, in a box that keeps to the newest line
            // (Daniel: fixed height, scrolling, pinned to the latest), what it's on at the bottom.
            stream(round, live: true)
        }
        if ["failed", "stopped"].contains(round.state) { failure(round) }
        if let warning = round.warning {
            Label(warning, systemImage: "exclamationmark.triangle").font(Typo.detail).foregroundStyle(.orange)
        }
        // Once Claude's part is over (also while the dashboard playblasts): what needs
        // you first, then what changed, then Claude's own words.
        if phase(round) == .playblast || !running {
            if !(round.state == "failed" && round.sceneOut == nil) { leftForYou(round) }
            if round.state != "failed" || !(round.changes ?? []).isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    let changes = (round.changes ?? []).filter { !Self.isScratch($0) }
                    Self.sectionLabel("What changed" + (changes.isEmpty ? "" : " · \(Self.joined(changes).count)"))
                    if (round.changes ?? []).isEmpty {
                        Text(round.sceneOut == nil ? "Nothing: the scene wasn't touched." : "No scene changes this round.")
                            .font(Typo.note).foregroundStyle(.secondary)
                    } else {
                        changeList(round.changes ?? [], folder: round.folder)
                    }
                }
            }
            if let summary = round.summary, round.state != "failed" { note(summary, folder: round.folder) }
        }
        if !running || phase(round) == .playblast, let actions = round.actions, !actions.isEmpty {
            DisclosureGroup(isExpanded: fold("steps|\(round.folder)")) {
                stream(round, live: false).padding(.top, 4)
            } label: {
                Text("Claude's steps · \(actions.filter { !$0.hasPrefix("→") }.count)")
                    .font(Typo.detail).foregroundStyle(.secondary)
            }
        }
        if running, round.instructions != nil || !(round.images ?? []).isEmpty {
            // What you asked for, while the round works on it.
            VStack(alignment: .leading, spacing: 5) {
                Self.sectionLabel("You asked")
                if let asked = round.instructions {
                    askedLines(asked)
                        .padding(.leading, 9)
                        .overlay(alignment: .leading) { Capsule().fill(.tertiary).frame(width: 2) }
                }
                if let images = round.images, !images.isEmpty { ImageStrip(paths: images, remove: nil) }
            }
        }
        if running {
            Text("Stops by itself at \(DashboardStore.roundMinutes) min or $\(DashboardStore.roundBudgetUSD).")
                .font(Typo.small).foregroundStyle(.secondary)
        }
    }

    /// Where a failed or stopped round stopped, in its own words, and what it touched.
    private func failure(_ round: RevisionRound) -> some View {
        let untouched = round.sceneOut == nil && (round.changes ?? []).isEmpty
        let words = round.summary ?? round.activity
        return VStack(alignment: .leading, spacing: 6) {
            Text(round.state == "stopped" ? "You stopped this round." : untouched ? "Setup failed, so Claude didn't start." : "The round stopped before it finished.")
                .font(.callout.weight(.semibold)).foregroundStyle(round.state == "stopped" ? Color.primary : .red)
            if let words, round.state != "stopped" {
                Text(words.replacingOccurrences(of: "💬 ", with: "")).font(Typo.note).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(untouched ? "Nothing in the scene changed." : "What it saved stays in \(round.sceneOut.map(Self.version) ?? "the scene").")
                .font(Typo.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Show the Round's Files") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: round.folder)])
            }
            .buttonStyle(.link).font(Typo.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((round.state == "stopped" ? Color.primary.opacity(0.06) : Color.red.opacity(0.10)),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// What Claude couldn't do, open and first: every round so far left something.
    /// Each item is the ask, Claude's reason (two lines, More), and Add to Request.
    @ViewBuilder private func leftForYou(_ round: RevisionRound) -> some View {
        let hda = round.hdaPublishNeeded == true
        if hda || !round.leftForDaniel.isEmpty {
            let before = (store.revisionRounds[item.id] ?? []).last { $0.round < round.round }
            let repeats = round.leftForDaniel.filter { line in before?.leftForDaniel.contains { Self.sameItem($0, line) } ?? false }.count
            // Every item the same as last round: say it once, not on each.
            let allRepeat = repeats > 1 && repeats == round.leftForDaniel.count
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Self.sectionLabel("Left for you · \(round.leftForDaniel.count + (hda ? 1 : 0))")
                    Spacer()
                    if allRepeat, let before { Text("all also in round \(before.round)").font(Typo.small).foregroundStyle(.secondary) }
                }
                CappedScroll(maxHeight: 300) { VStack(alignment: .leading, spacing: 0) {
                    if hda {
                        leftItem(tag: "HDA", ask: "Needs an HDA publish",
                                 why: "The round edited nodes inside the asset's rig. Shots only get it once the HDA is saved and published; the run never publishes.",
                                 key: "hda|\(round.folder)", add: false)
                    }
                    ForEach(Array(round.leftForDaniel.enumerated()), id: \.offset) { index, line in
                        if index > 0 || hda { Divider() }
                        let ask = Self.ask(in: line)
                        let quoted = line.hasPrefix("\"")
                        let why = quoted ? String(line.dropFirst(ask.count + 2)).trimmingCharacters(in: CharacterSet(charactersIn: ": ")) : ""
                        let repeated = before?.leftForDaniel.contains { Self.sameItem($0, line) } ?? false
                        leftItem(tag: repeated && !allRepeat ? "Also in round \(before!.round)" : nil, ask: quoted ? "“\(ask)”" : line,
                                 why: why, key: "left\(index)|\(round.folder)", add: true, askText: ask)
                    }
                } }
                .panelCard(radius: 12, padding: 0)
            }
        }
    }

    private func leftItem(tag: String?, ask: String, why: String, key: String, add: Bool, askText: String = "") -> some View {
        let more = open[key] ?? false
        return VStack(alignment: .leading, spacing: 5) {
            if let tag {
                Text(tag).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(tag == "HDA" ? Color.orange : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background((tag == "HDA" ? Color.orange : Color.primary).opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            }
            Text(ask).font(Typo.note.weight(.medium)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !why.isEmpty {
                Text(why).font(Typo.detail).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(more ? nil : 2).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                if why.count > 110 {
                    Button(more ? "Less" : "More") { toggle(key, "left_more") }.buttonStyle(.link).font(Typo.small)
                }
                Spacer()
                if add {
                    Button("Add to Request") {
                        let now = text.wrappedValue
                        text.wrappedValue = now.isEmpty ? askText : now + "\n" + askText
                        composing = true
                        Metrics.shared.click("left_to_request", ["shot": Metrics.shot(item)])
                    }
                    .buttonStyle(.link).font(Typo.small)
                    .help("Adds this to the request for the next round")
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Claude's summary, two lines until you open it.
    private func note(_ summary: String, folder: String) -> some View {
        let key = "note|\(folder)"
        let more = open[key] ?? false
        return VStack(alignment: .leading, spacing: 4) {
            Self.sectionLabel("Claude's note")
            if more {
                CappedScroll(maxHeight: 180) {
                    Text(summary).font(Typo.detail).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(summary).font(Typo.detail).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Button(more ? "Less" : "More") { toggle(key, "note") }.buttonStyle(.link).font(Typo.small)
        }
    }

    /// A parm's x, y and z set in one go read as one change: "end_pos (a, b, c) → (d, e, f)".
    static func joined(_ changes: [RevisionChange]) -> [RevisionChange] {
        let parm = #/^(\w+?)([xyz])  (.+) → (.+)$/#
        var out: [RevisionChange] = []
        var index = 0
        while index < changes.count {
            if index + 2 < changes.count,
               let a = try? parm.wholeMatch(in: changes[index].what), a.2 == "x",
               let b = try? parm.wholeMatch(in: changes[index + 1].what), b.2 == "y", b.1 == a.1,
               let c = try? parm.wholeMatch(in: changes[index + 2].what), c.2 == "z", c.1 == a.1,
               changes[index].node == changes[index + 1].node, changes[index].node == changes[index + 2].node {
                out.append(RevisionChange(what: "\(a.1)  (\(a.3), \(b.3), \(c.3)) → (\(a.4), \(b.4), \(c.4))",
                                          node: changes[index].node, why: changes[index].why))
                index += 3
            } else {
                out.append(changes[index])
                index += 1
            }
        }
        return out
    }

    /// The changes, one per line: the setting and its values, the node, and why.
    private func changeList(_ all_: [RevisionChange], folder: String) -> some View {
        let changes = Self.joined(all_.filter { !Self.isScratch($0) })
        let scratch = all_.count - all_.filter { !Self.isScratch($0) }.count
        let all = open["changes|\(folder)"] ?? false
        let shown = all ? changes : Array(changes.prefix(5))
        return VStack(alignment: .leading, spacing: 8) {
            CappedScroll(maxHeight: 320) { VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, change in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(change.what).font(.system(size: 11.5, design: .monospaced)).lineLimit(2).truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                        if !change.node.isEmpty {
                            Text(change.node).font(Typo.small).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if let why = change.why {
                        Text(why).font(Typo.detail).foregroundStyle(.secondary).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(why)
                    }
                }
            }
            } }
            if changes.count > 5 {
                Button(all ? "Show fewer" : "Show all \(changes.count) changes") { toggle("changes|\(folder)", "all_changes") }
                    .buttonStyle(.link).font(Typo.small)
            }
            if scratch > 0 {
                Text("\(scratch) scratch node\(scratch == 1 ? "" : "s") added and removed to measure things")
                    .font(Typo.small).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A node a round adds to measure something and deletes again (0470 round 8: tmp_measure_*).
    static func isScratch(_ change: RevisionChange) -> Bool {
        let what = change.what.lowercased()
        return what.contains("tmp_") && (what.hasPrefix("added") || what.hasPrefix("deleted") || what.hasPrefix("removed"))
            || (change.why ?? "").lowercased().hasPrefix("temporary")
    }

    /// The same "left for you" item in two rounds: the same ask (its quoted start).
    static func sameItem(_ a: String, _ b: String) -> Bool { ask(in: a) == ask(in: b) }

    /// The ask a "left for you" line is about: its quoted part ("…": why), else the line.
    static func ask(in line: String) -> String {
        if line.hasPrefix("\""), let end = line.dropFirst().firstIndex(of: "\"") {
            return String(line[line.index(after: line.startIndex)..<end])
        }
        return String(line.prefix(160))
    }

    /// Frames named in your request ("f1038", "frm 1057", "1037 onwards"), in order, once each.
    static func frames(in text: String) -> [Int] {
        let pattern = #"(?i)\b(?:frames?|frm|fr|f)\.? ?(\d{3,4})\b|\b(\d{4})\s+(?:on|onwards|anwards)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seen: [Int] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            for group in 1...2 {
                if let range = Range(match.range(at: group), in: text), let frame = Int(text[range]), !seen.contains(frame) {
                    seen.append(frame)
                }
            }
        }
        return seen
    }

    /// Your feedback, as sent: frame-stamped lines show the frame as a pill.
    private func askedLines(_ asked: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(asked.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                let parts = line.split(separator: ":", maxSplits: 1)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if parts.count == 2, parts[0].hasPrefix("f"), Int(parts[0].dropFirst()) != nil {
                        framePill(String(parts[0]))
                        Text(parts[1].trimmingCharacters(in: .whitespaces)).font(.caption)
                    } else {
                        Text(String(line)).font(.caption)
                    }
                }
            }
        }
    }

    private func framePill(_ frame: String) -> some View {
        Text(frame).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(.quaternary.opacity(0.5), in: Capsule())
    }

    /// An earlier round, one line (its changes, what it left you, how long); a click
    /// opens what you asked, what it changed and its note.
    @ViewBuilder private func earlier(_ round: RevisionRound) -> some View {
        let key = "earlier|\(round.folder)"
        let shown = open[key] ?? false
        let changes = Self.joined((round.changes ?? []).filter { !Self.isScratch($0) }).count
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Button { toggle(key, "earlier") } label: {
                HStack(spacing: 8) {
                    Text("Round \(round.round)").font(Typo.detail.weight(.semibold)).foregroundStyle(.primary)
                    Text(round.state == "done" || round.state == "partial"
                         ? "\(changes) change\(changes == 1 ? "" : "s") · \(round.leftForDaniel.count) left"
                         : round.state)
                        .font(Typo.detail).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(elapsed(round)).font(Typo.detail.monospacedDigit()).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(shown ? 90 : 0))
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if shown {
                VStack(alignment: .leading, spacing: 8) {
                    if let asked = round.instructions { askedLines(asked) }
                    if let roundChanges = round.changes, !roundChanges.isEmpty { changeList(roundChanges, folder: round.folder) }
                    ForEach(round.leftForDaniel, id: \.self) {
                        Text("Left for you: " + $0).font(Typo.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let summary = round.summary { note(summary, folder: round.folder) }
                }
                .padding(.bottom, 4)
            }
        }
    }

    /// The round's stream, newest at the bottom and kept there while it runs: tool steps
    /// in grey, Claude's words in full, its thinking in italics, errors in red, what a
    /// tool found indented. Live, the last line is what it's on (or "Thinking · ~3.1k tokens").
    private func stream(_ round: RevisionRound, live: Bool) -> some View {
        let actions = round.actions ?? []
        let thinking = live ? (round.thinking ?? 0) : 0
        return ScrollViewReader { proxy in
            ScrollBox(height: $stepsHeight, minHeight: 90) {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                        streamLine(action).id(index)
                    }
                    if live {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            ProgressView().controlSize(.mini).tint(.purple).frame(width: 12)
                            // The lines above already say what it did; this says what it's on.
                            Text(thinking > 0 ? "Thinking · ~\(thinking.formatted()) tokens"
                                 : actions.isEmpty ? (round.activity ?? "Getting started") : "Working…")
                                .font(Typo.detail.weight(.medium)).foregroundStyle(.purple).lineLimit(2)
                        }
                        .id("now")
                    }
                }
            }
            .onChange(of: actions.count, initial: true) { _, count in
                guard live else { return }
                withAnimation { proxy.scrollTo("now", anchor: .bottom) }
            }
            .onChange(of: thinking) { _, _ in
                if live { proxy.scrollTo("now", anchor: .bottom) }
            }
        }
    }

    @ViewBuilder private func streamLine(_ action: String) -> some View {
        let said = action.hasPrefix("💬 "), thought = action.hasPrefix("💭 "), error = action.hasPrefix("⚠︎"), found = action.hasPrefix("→")
        let body = said || thought ? String(action.dropFirst(2)) : error ? String(action.dropFirst(2)) : action
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                if said { Image(systemName: "text.bubble").foregroundStyle(Color.accentColor) }
                else if thought { Image(systemName: "brain").foregroundStyle(.secondary) }
                else if error { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                else if found { Color.clear }
                else { Image(systemName: "circle.fill").font(.system(size: 4)).foregroundStyle(.tertiary) }
            }
            .font(.caption).frame(width: 12)
            // Not selectable: selectable text swallows the scroll wheel.
            Text(body)
                .font(thought ? Typo.detail.italic() : Typo.detail)
                .foregroundStyle(said ? Color.primary : error ? Color.red : found ? Color.secondary.opacity(0.8) : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Your request

    /// One field for the next round (Daniel: "just make it a big text field"), compact
    /// until you type, with the screenshots stacked in its top-right corner and the
    /// round's button inside it. Return starts the round, Shift-Return adds a line;
    /// ⌘V, a drop, or the photo button adds screenshots.
    @ViewBuilder private func composer(_ last: RevisionRound?) -> some View {
        let retry = last.map { $0.state != "done" } ?? false
        let pasted = store.revisionDraftImages[item.id] ?? []
        let words = text.wrappedValue
        let empty = words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let needsWords = last != nil && !retry && empty && pasted.isEmpty
        let next = retry ? (last?.round ?? 1) : (last?.round ?? 0) + 1
        let placeholder = last == nil ? "Anything to add? Return starts round 1"
            : retry ? "Anything to change? Return tries again"
            : "What's still off? Return starts round \(next)"
        // Two lines until there's more to show (it took a quarter of the panel empty).
        let tall = words.count > 90 || words.filter { $0 == "\n" }.count >= 2
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: text)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .focused($composing)
                    .onKeyPress(.escape) {
                        composing = false
                        NSApp.keyWindow?.focusContent()
                        return .handled
                    }
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                        if !needsWords { start() }
                        return .handled
                    }
                    .padding(.trailing, pasted.isEmpty ? 0 : 64)
                if empty {
                    Text(placeholder)
                        .font(.callout).foregroundStyle(.tertiary)
                        .padding(.leading, 5).padding(.trailing, pasted.isEmpty ? 0 : 64)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: tall ? 110 : pasted.isEmpty ? 40 : 54)
            .overlay(alignment: .topTrailing) {
                if !pasted.isEmpty { ScreenshotStack(item: item, paths: pasted) }
            }
            HStack(spacing: 6) {
                Button { store.pasteRevisionImage(item.id) } label: { Image(systemName: "photo.badge.plus") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Paste a screenshot (or ⌘V in the field, or drop images on it)")
                ForEach(Self.frames(in: words).prefix(4), id: \.self) { frame in
                    Button { store.openFrame(frame, version: nil, on: item) } label: {
                        Text("f\(frame)").font(.caption.monospacedDigit())
                    }
                    .glassButton().controlSize(.mini)
                    .help("Opens the viewer on frame \(frame)")
                }
                Spacer(minLength: 4)
                APICreditsToggle()
                if item.linkType == "Shot" {
                    let hasDirection = !empty || !pasted.isEmpty || (item.notes ?? []).contains(where: \.isForMe)
                    Button("Queue") {
                        let words = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        text.wrappedValue = ""
                        store.enqueueClaudeJob(item, instructions: words)
                    }
                    .glassButton()
                    .controlSize(.small)
                    .disabled(needsWords || !hasDirection)
                    .help("Add this Claude-directed shot to the Run Queue (playblasts it for your slimRV review pass)")
                }
                Button(retry ? "Try Again" : "Round \(next)") { start() }
                    .glassButton(prominent: !needsWords && (!empty || !pasted.isEmpty || last == nil || retry))
                    .controlSize(.small)
                    .disabled(needsWords)
                    .help("Return starts it · Shift-Return for a new line")
            }
        }
        .padding(.horizontal, 9).padding(.top, 7).padding(.bottom, 7)
        .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(dropping ? Color.accentColor : composing ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.1),
                          lineWidth: dropping ? 2 : 0.5))
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in store.addRevisionImage(item.id, file: url) }
                }
            }
            return true
        }
        .onChange(of: composing, initial: true) { _, focused in
            if focused { store.revisionComposerFocus = item.id }
            else if store.revisionComposerFocus == item.id { store.revisionComposerFocus = nil }
        }
    }

    private func start() {
        let words = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        text.wrappedValue = ""
        Task { await store.startRevisionRound(item, feedback: words) }
    }

    // MARK: Words

    /// "WHAT CHANGED": a small label over a part of the round.
    static func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased()).font(Typo.section).tracking(0.66).foregroundStyle(.tertiary)
            .padding(.top, 2)
    }

    static func version(_ scene: String) -> String {
        DashboardStore.sceneVersion(scene).map { String(format: "v%03d", $0) } ?? (scene as NSString).lastPathComponent
    }

    private func elapsed(_ round: RevisionRound) -> String {
        let seconds = Int((round.finished ?? Date()).timeIntervalSince(round.started))
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min"
    }
}

/// "Shot steps · next: Playblast" or "· writing the caches 40%": Run Shot's checklist,
/// folded under the round, saying where the shot is.
struct ShotStepsFold: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            RunShotPanel(item: item, embedded: true).padding(.top, 4)
        } label: {
            Text("Shot steps · " + Self.where(store, item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// Where the shot's steps are: running (with progress), waiting on you, or next.
    static func `where`(_ store: DashboardStore, _ item: Item) -> String {
        guard let shown = ShotRun.display(store.shotChecklists[item.id], store.shotRuns[item.id]) else { return "not checked yet" }
        if let running = shown.steps.first(where: { $0.state == "running" }) {
            let percent = running.progress.flatMap { $0.percent ?? ($0.total > 0 ? Double($0.done) / Double($0.total) * 100 : nil) }
            let name = StepRow.name(running)
            return name.prefix(1).lowercased() + name.dropFirst() + (percent.map { " \(Int($0))%" } ?? "…")
        }
        if shown.state == "waiting", let waiting = shown.steps.first(where: { $0.state == "waiting" }) {
            return "waiting for you: " + StepRow.name(waiting).prefix(1).lowercased() + StepRow.name(waiting).dropFirst()
        }
        if let next = shown.steps.first(where: { $0.isLeft && $0.id != "wire" }) { return "next: " + StepRow.name(next) }
        return "all done"
    }
}

/// Its content at its own height up to `maxHeight`, then scrolling at that height: long
/// lists keep the panel short (Daniel, 2026-10-27: "fixed height scrolling").
struct CappedScroll<Content: View>: View {
    var maxHeight: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.scrollIndicators(.visible)
        }
        .frame(maxHeight: maxHeight)
    }
}

/// A fixed-height scrolling box with a grab bar to make it taller or shorter (the
/// height is the caller's, so it's remembered). Its height never follows the content.
struct ScrollBox<Content: View>: View {
    @Binding var height: Double
    var minHeight: Double = 80
    var maxHeight: Double = 700
    @ViewBuilder var content: Content
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 2) {
            ScrollView {
                content
                    .padding(.vertical, 6).padding(.leading, 8).padding(.trailing, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            .frame(height: height)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
            Capsule().fill(.tertiary).frame(width: 36, height: 4)
                .frame(maxWidth: .infinity).frame(height: 10)
                .contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { drag in
                        let start = dragStart ?? height
                        dragStart = start
                        height = min(maxHeight, max(minHeight, start + drag.translation.height))
                    }
                    .onEnded { _ in dragStart = nil })
                .help("Drag to resize")
        }
    }
}

/// Collects streamed bytes and hands back only whole lines (thread-safe).
final class LineBuffer: @unchecked Sendable {
    private var rest = Data()
    private let lock = NSLock()

    func complete(_ data: Data) -> [Substring] {
        lock.lock(); defer { lock.unlock() }
        rest.append(data)
        guard let cut = rest.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let whole = String(decoding: rest[..<cut], as: UTF8.self)
        rest = Data(rest[rest.index(after: cut)...])
        return whole.split(separator: "\n")
    }
}

/// A row of screenshot thumbnails; with remove, each gets an ✕.
struct ImageStrip: View {
    let paths: [String]
    var remove: ((String) -> Void)?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(paths, id: \.self) { path in
                    ZStack(alignment: .topTrailing) {
                        if let image = AttachmentImages.thumbnail(URL(fileURLWithPath: path)) {
                            Image(nsImage: image).resizable().scaledToFill()
                                .frame(width: 84, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
                        } else {
                            RoundedRectangle(cornerRadius: 6).fill(.quaternary).frame(width: 84, height: 54)
                        }
                        if let remove {
                            Button { remove(path) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical)
                            }
                            .buttonStyle(.plain).padding(3)
                            .help("Remove this screenshot")
                        }
                    }
                    .onTapGesture(count: 2) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                }
            }
        }
        .scrollIndicators(.never)
        .frame(height: 56)
    }
}

/// Screenshots for the next round, stacked like a small pile in the field's corner:
/// the newest on top, a count when there are several. Click for all of them (open,
/// remove); hover the top one to remove it.
struct ScreenshotStack: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    let paths: [String]
    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        let shown = Array(paths.suffix(3))
        ZStack(alignment: .topTrailing) {
            ForEach(Array(shown.enumerated()), id: \.element) { index, path in
                let depth = Double(shown.count - 1 - index)
                thumb(path)
                    .rotationEffect(.degrees(depth * -4))
                    .offset(x: -depth * 5, y: depth * 3)
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            }
            if paths.count > 1 {
                Text("\(paths.count)").font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.accentColor, in: Capsule())
                    .offset(x: 6, y: -6)
            } else if hovering, let only = paths.first {
                Button { store.removeRevisionImage(item.id, only) } label: {
                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.6))
                }
                .buttonStyle(.plain).offset(x: 6, y: -6)
                .help("Remove the screenshot")
            }
        }
        .frame(width: 64, height: 46, alignment: .topTrailing)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { showing = true }
        .help(paths.count == 1 ? "Click to see it" : "Click to see all \(paths.count)")
        .contextMenu {
            Button(paths.count == 1 ? "Remove Screenshot" : "Remove All \(paths.count) Screenshots") {
                for path in paths { store.removeRevisionImage(item.id, path) }
            }
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                    ForEach(paths, id: \.self) { path in
                        ZStack(alignment: .topTrailing) {
                            if let image = AttachmentImages.thumbnail(URL(fileURLWithPath: path)) {
                                Image(nsImage: image).resizable().scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                                    .help("Open it")
                            }
                            Button { store.removeRevisionImage(item.id, path) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(.plain).padding(4)
                            .help("Remove it")
                        }
                    }
                }
                .padding(10)
            }
            .frame(width: paths.count == 1 ? 260 : 340, height: paths.count <= 2 ? 200 : 320)
        }
        .onChange(of: paths.isEmpty) { _, gone in if gone { showing = false } }
    }

    private func thumb(_ path: String) -> some View {
        Group {
            if let image = AttachmentImages.thumbnail(URL(fileURLWithPath: path)) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: 56, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.8), lineWidth: 1))
    }
}

/// The scene-cache tools (read the scene's cachers, cache, publish by hand), folded.
struct ManualCachingFold: View {
    let item: Item
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            SceneCachesPanel(item: item).padding(.top, 4)
        } label: {
            Text("Manual caching").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Bill Claude rounds to API credits instead of the Claude plan (Daniel, 2026-10-27:
/// "should be a toggle"). Needs his API key in the Keychain; greyed until it's there.
struct APICreditsToggle: View {
    @AppStorage("roundsUseAPICredits") private var useAPI = false
    @State private var keyStored = false

    var body: some View {
        Toggle("API credits", isOn: $useAPI)
            .toggleStyle(.switch).controlSize(.mini)
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize()
            .disabled(!keyStored)
            .help(keyStored
                  ? (useAPI ? "Rounds bill your Anthropic API credits" : "Rounds use your Claude plan; on: your API credits")
                  : "Add your API key to the Keychain first, in Terminal: security add-generic-password -s \(DashboardStore.apiKeyService) -a claude -w (it asks for the key)")
            .onChange(of: useAPI) { _, on in Metrics.shared.event("round_billing", ["api": on]) }
            .task { keyStored = await Task.detached { DashboardStore.apiKeyStored() }.value }
    }
}

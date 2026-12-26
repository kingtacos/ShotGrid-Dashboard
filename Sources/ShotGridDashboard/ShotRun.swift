import SwiftUI

/// Run Shot: a checklist for the shot (Daniel, 2026-10-15: "run shot should feel
/// like a checklist that you're completing"). Each item is a fact about the shot,
/// read again rather than remembered: Session Tools reports the Houdini side
/// (shot_checklist: shot set, scene open, rigs in, saved, playblast and caches for
/// this version); ShotGrid answers the rest (`sgdata.py --shot-facts`: playblast
/// submitted, caches published, QC sent). A run just does the items asked for
/// (shot_run plan_steps), re-checking each when it gets there, and stops to ask at
/// every gate. Starting replaces a run that's only waiting; one mid-step (a cache
/// writing, a playblast) answers busy and is stopped only on a click. Agreed with
/// the Session Tools chat (9c1d191).

struct ShotRun: Equatable {
    struct Progress: Equatable {
        var phase: String?
        var done = 0
        var total = 0
        var percent: Double?
        var etaSeconds: Double?
    }

    struct Item: Equatable, Identifiable {
        var name: String
        /// "load", "present", "unresolved", "needs_setup", "done" or "failed".
        var state: String
        var detail: String?
        var suggestions: [String] = []
        var node: String?
        var id: String { name }
    }

    struct Step: Equatable, Identifiable {
        var id: String
        var title: String
        /// "live" (Daniel's Houdini) or "background" (a hython job).
        var place: String
        /// Checklist: "done", "todo", "na", "blocked" or "unknown" (ShotGrid answers).
        /// In a run: "pending", "running", "waiting", "done", "failed" or "skipped".
        var state: String
        var detail: String?
        var items: [Item] = []
        var progress: Progress?
        var started: Date?
        var finished: Date?
        /// Why a run skipped it: "done_already", "na", "not_requested",
        /// "skipped_by_you" or "stopped".
        var reason: String?
        /// When its output was written: the playblast's frames, the newest cache.
        var writtenAt: Date?
        /// The playblast's Submit Daily Tractor job, when Session Tools found one.
        var submitJob: String?
        /// Doesn't apply (not done): shown as a dash, left out of the count.
        var isNothingToDo: Bool { state == "na" || (state == "skipped" && reason == "na") }
        /// Still to do: not done, and not "nothing to do".
        var isLeft: Bool {
            switch state {
            case "done", "na": false
            case "skipped": !["done_already", "na"].contains(reason ?? "")
            default: true
            }
        }
    }

    struct Choice: Equatable, Identifiable {
        var value: String
        var label: String
        /// "recommended" (looks primary, still not pre-selected), "destructive" or "cancel".
        var role: String?
        var id: String { value }
    }

    struct Question: Equatable, Identifiable {
        var id: String
        var step: String
        /// "unsaved", "build_flavour", "build_elements", "build_done", "unresolved_asset",
        /// "existing_outputs", "inventory", "publish_approval", "playblast_camera",
        /// "playblast_submit", "qc_submit", or "interrupted" (Houdini stopped answering).
        var kind: String
        var text: String
        var choices: [Choice]
    }

    /// A run Session Tools has going (on this shot or another), from the checklist.
    struct Active: Equatable {
        var run: String
        var shot: String?
        var state: String
        var step: String?
    }

    /// shot_run's answer when a run is mid-step (a cache writing, a publish going).
    struct Busy: Equatable {
        var run: String
        var shot: String?
        var step: String?
        /// The step clicked: where the new run should go once the busy one is stopped.
        var until: String?
    }

    var run: String?
    var shotgridId: Int?
    var shot: String?
    /// "checklist", or a run's "running", "waiting", "done", "failed" or "cancelled".
    var state: String
    var scene: String?
    var unsaved = false
    /// Whether the work scene is open in Houdini; when not, the .hip file was read.
    var sceneOpen = false
    var steps: [Step]
    var question: Question?
    var bridgeConnected = true
    var logTail: String?
    var active: Active?

    var isActive: Bool { state == "running" || state == "waiting" }
    /// Two halves with Daniel's review between (2026-10-15): make the playblast (it opens
    /// in slimRV), then finish: caches, publish, QC. Submitting the playblast is part of
    /// reviewing it (Review Playblast, or Submit Daily from RV), not a run step.
    static let makeSteps = ["set_shot", "open", "add_assets", "wire", "save", "playblast"]
    static let finishSteps = ["cache", "publish", "qc"]
    /// Session Tools' shot_run takes publish_approved (06e4d97): Daniel's click is his yes.
    static let publishApprovalByClick = true
    /// Session Tools' shot_run takes redo=["playblast"] (98a26d5).
    static let redoSupported = true

    init(state: String, steps: [Step]) {
        self.state = state
        self.steps = steps
    }

    init(_ json: [String: Any]) {
        func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        func date(_ v: Any?) -> Date? { Self.date(v) }
        if let id = json["run"] as? String { run = id }
        if let a = json["run"] as? [String: Any], let id = a["run"] as? String {
            active = Active(run: id, shot: a["shot"] as? String, state: a["state"] as? String ?? "", step: a["step"] as? String)
        }
        shotgridId = (json["shotgrid_id"] as? NSNumber)?.intValue
        shot = json["shot"] as? String
        state = json["state"] as? String ?? "checklist"
        let scene = json["scene"] as? [String: Any]
        self.scene = scene?["path"] as? String
        unsaved = (scene?["unsaved"] ?? scene?["unsaved_changes"]) as? Bool ?? false
        sceneOpen = scene?["open"] as? Bool ?? (scene?["assets_from"] as? String == "live")
        bridgeConnected = (json["bridge"] as? [String: Any])?["connected"] as? Bool ?? true
        logTail = json["log_tail"] as? String
        let rows = (json["steps"] ?? json["items"]) as? [[String: Any]] ?? []
        steps = rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let progress = (row["progress"] as? [String: Any]).map { p in
                Progress(phase: p["phase"] as? String, done: Int(number(p["done"]) ?? 0), total: Int(number(p["total"]) ?? 0),
                         percent: number(p["percent"]), etaSeconds: number(p["eta_seconds"]))
            }
            let items = (row["items"] as? [[String: Any]] ?? []).compactMap { item -> Item? in
                guard let name = (item["name"] ?? item["node"]) as? String else { return nil }
                return Item(name: name, state: item["state"] as? String ?? "", detail: item["detail"] as? String,
                            suggestions: item["suggestions"] as? [String] ?? [], node: item["node"] as? String)
            }
            let facts = row["facts"] as? [String: Any]
            let written = date(facts?["mtime"])
                ?? (facts?["cachers"] as? [[String: Any]])?.compactMap { date($0["mtime"]) }.max()
            return Step(id: id, title: row["title"] as? String ?? id, place: row["where"] as? String ?? "live",
                        state: row["state"] as? String ?? "pending", detail: row["detail"] as? String,
                        items: items, progress: progress, started: date(row["started"]), finished: date(row["finished"]),
                        reason: row["reason"] as? String, writtenAt: written,
                        submitJob: (facts?["submit"] as? [String: Any]).flatMap { submit in
                            (submit["version"] as? String) ?? submit["jid"].map { "Tractor job \($0)" } })
        }
        if let q = json["question"] as? [String: Any], let id = q["id"] as? String {
            question = Question(id: id, step: q["step"] as? String ?? "", kind: q["kind"] as? String ?? "",
                                text: q["text"] as? String ?? "",
                                choices: (q["choices"] as? [[String: Any]] ?? []).compactMap { c in
                                    guard let value = c["value"] as? String else { return nil }
                                    return Choice(value: value, label: c["label"] as? String ?? value, role: c["role"] as? String)
                                })
        }
    }

    /// Seconds since 1970, or ISO 8601 with or without fractions and offset.
    static func date(_ value: Any?) -> Date? {
        if let seconds = (value as? NSNumber)?.doubleValue { return Date(timeIntervalSince1970: seconds) }
        guard let text = value as? String else { return nil }
        return DateParsing.timestamp(text) ?? SceneAssets.date(text)
    }

    /// What the panel shows: the checklist, with a run's live states over it while it
    /// goes (running, waiting, done this run, failed); a failed step stays red after.
    static func display(_ list: ShotRun?, _ run: ShotRun?) -> ShotRun? {
        // Submit isn't a run step any more (Session Tools drops it too).
        func trimmed(_ run: ShotRun?) -> ShotRun? {
            guard var run else { return nil }
            run.steps.removeAll { $0.id == "submit_playblast" }
            return run
        }
        let list = trimmed(list), run = trimmed(run)
        guard let list else { return run }
        guard let run, run.run != nil else { return list }
        var out = list
        out.run = run.run
        out.state = run.state
        out.question = run.question
        out.bridgeConnected = run.bridgeConnected
        // A run going with no step saying so (it hasn't ticked yet, or Houdini is busy
        // opening a scene and not answering): its next step is the one going.
        let next = run.state == "running" && !run.steps.contains(where: { $0.state == "running" || $0.state == "waiting" })
            ? run.steps.first(where: { $0.state == "pending" })?.id : nil
        out.steps = list.steps.map { item in
            guard let live = run.steps.first(where: { $0.id == item.id }) else { return item }
            if live.id == next {
                var step = item
                step.state = "running"
                return step
            }
            let shows = run.isActive ? ["running", "waiting", "failed", "done"] : ["failed"]
            guard shows.contains(live.state) else { return item }
            var step = live
            step.title = item.title
            return step
        }
        return out
    }

    /// The three items only ShotGrid knows, from `--shot-facts`: submitted after the
    /// playblast was made, published after the caches were written, QC sent after.
    /// changed: the newest note for you or revision round (Daniel: caches published
    /// before it may be out of date, and so is the QC after them).
    func answeringShotGrid(_ facts: [String: Any]?, tags: [String], publishedAs: (String) -> String?,
                           pipeline: [String: PipelinePublish] = [:],
                           changed: (date: Date, what: String)? = nil) -> ShotRun {
        var out = self
        let playblastAt = steps.first { $0.id == "playblast" }?.writtenAt
        let cachedAt = steps.first { $0.id == "cache" }?.writtenAt
        func version(_ key: String) -> (code: String, status: String, created: Date)? {
            guard let v = facts?[key] as? [String: Any], let code = v["code"] as? String,
                  let created = Self.date(v["created"]) else { return nil }
            return (code, v["statusName"] as? String ?? v["status"] as? String ?? "", created)
        }
        let caches = facts?["caches"] as? [String: [String: Any]] ?? [:]
        // Studio (immediate) or ShotGrid (its sync can lag), whichever is newer.
        let published: [(tag: String, created: Date?)] = tags.map { tag in
            let name = publishedAs(tag) ?? tag
            let dates = [Self.date(caches[name]?["created"]), pipeline[tag]?.publishedAt, pipeline[name]?.publishedAt]
            return (tag, dates.compactMap { $0 }.max())
        }
        let shotgridPending = tags.contains { tag in
            caches[publishedAs(tag) ?? tag] == nil && (pipeline[tag] ?? pipeline[publishedAs(tag) ?? tag]) != nil
        }
        let publishedAt = published.compactMap(\.created).max()
        let slack: TimeInterval = 60  // file times and ShotGrid's clock
        // The caches still to write (the scene changed since), or a note or round after
        // the publish: the publish, and the QC after it, aren't done any more.
        let cachesLeft = steps.first { $0.id == "cache" }.map { $0.isLeft && $0.state != "unknown" } ?? false
        let outdatedBy = changed.flatMap { c in
            published.contains { p in p.created.map { c.date > $0.addingTimeInterval(slack) } ?? false } ? c.what : nil
        }
        let qcKickbacks: Set<String> = ["revs", "techkb", "dr-ret", "cl-ret", "cbb"]
        var publishDone = false
        out.steps = steps.map { step in
            // The playblast says whether it's been submitted (Tractor or ShotGrid).
            if step.id == "playblast", step.state == "done" {
                var step = step
                let submitted = step.submitJob
                    ?? version("playblast").flatMap { v in
                        playblastAt.map { v.created >= $0.addingTimeInterval(-slack) } ?? false ? v.code : nil
                    }
                step.detail = (step.detail ?? "") + (submitted.map { " · Submitted: \($0)" } ?? " · Not submitted yet: review it")
                return step
            }
            guard step.state == "unknown" else { return step }
            var step = step
            guard facts != nil else { step.state = "todo"; step.detail = "ShotGrid not checked"; return step }
            switch step.id {
            case "submit_playblast":
                if let v = version("playblast"), playblastAt.map({ v.created >= $0.addingTimeInterval(-slack) }) ?? true {
                    step.state = "done"; step.detail = "\(v.code) · \(v.status)"
                } else {
                    step.state = "todo"
                    step.detail = playblastAt == nil ? "After the playblast" : "This version's playblast isn't submitted yet"
                }
            case "publish":
                let missing = published.filter { p in
                    guard let created = p.created else { return true }
                    return cachedAt.map { created < $0.addingTimeInterval(-slack) } ?? false
                }.map(\.tag)
                if tags.isEmpty { step.state = "na"; step.detail = "No FX tags on the task" }
                else if !missing.isEmpty { step.state = "todo"; step.detail = "To publish: " + missing.joined(separator: ", ") }
                else if cachedAt == nil {  // scene not open: the caches' times aren't known
                    step.state = "todo"
                    step.detail = "Published: " + tags.joined(separator: ", ") + ". Open the scene to check they're the latest caches"
                } else if let outdatedBy {
                    step.state = "todo"
                    step.detail = "Published: " + tags.joined(separator: ", ") + ". May be out of date: \(outdatedBy) came in after"
                } else if cachesLeft {
                    step.state = "todo"
                    step.detail = "Published: " + tags.joined(separator: ", ") + ". Again after the caches are written"
                } else {
                    step.state = "done"
                    publishDone = true
                    step.detail = "Published: " + tags.joined(separator: ", ") + (shotgridPending ? " · ShotGrid pending" : "")
                }
            case "qc":
                let current = publishDone || tags.isEmpty
                let qcFloor = tags.isEmpty ? (playblastAt ?? changed?.date ?? .distantPast) : (publishedAt ?? .distantPast)
                if let v = version("qc"), !current {
                    step.state = "todo"; step.detail = "\(v.code) · \(v.status). Again after the caches are published"
                } else if let v = version("qc"), qcKickbacks.contains(v.status) {
                    step.state = "todo"; step.detail = "\(v.code) · \(v.status) (kicked back)"
                } else if let v = version("qc"), v.created >= qcFloor.addingTimeInterval(-slack) {
                    step.state = "done"; step.detail = "\(v.code) · \(v.status)"
                } else {
                    step.state = "todo"; step.detail = "After the caches are published"
                }
            default:
                step.state = "todo"
            }
            return step
        }
        return out
    }
}

extension DashboardStore {
    /// The newest thing that can make published caches out of date: a note for you, or
    /// a revision round (it changes the scene from its start).
    func lastChange(_ item: Item) -> (date: Date, what: String)? {
        // Only notes that ask for a change: "Director approved, please publish and qc the
        // shot" confirms the caches, it doesn't outdate them (1160, Daniel: "this comes up a lot").
        let note = (item.notes ?? []).filter { $0.isForMe && changesWork($0) }
            .compactMap(\.createdDate).max().map { ($0, "a note") }
        let round = (revisionRounds[item.id] ?? []).filter { ($0.state != "failed" && $0.state != "stopped") || $0.sceneOut != nil }
            .last.map { ($0.started, "revision round \($0.round)") }
        return [note, round].compactMap { $0 }.max { $0.0 < $1.0 }
    }

    /// The FX assets to bring in: the task's tags, as ShotGrid names them (Session
    /// Tools matches them to pipeline assets exactly and reports any it can't).
    /// Version rows (Approvals, Pending Review) have no task tags of their own: the
    /// checklist's tagged caches stand in.
    func runAssets(_ item: Item) -> [String] {
        if let tags = item.fxTags, !tags.isEmpty { return tags }
        let caches = Self.expectedCaches(item)
        return caches.isEmpty ? item.tags : caches
    }

    func runArgs(_ item: Item, _ shotId: Int) -> [String: Any] {
        ["shotgrid_id": shotId, "fx_assets": runAssets(item), "step": (item.taskName ?? "fx").lowercased()]
    }

    /// Reads the checklist: Houdini's side from Session Tools, ShotGrid's from
    /// `--shot-facts`. Read-only, and only on a click or after a run you started.
    func readChecklist(_ item: Item, connection: String) async {
        guard item.linkType == "Shot", let shotId = item.linkId else { return }
        if Demo.enabled { shotChecklists[item.id] = shotChecklists[item.id] ?? DemoRun.checklist(runAssets(item)); return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        log("run: checklist \(item.linkName ?? "") on \(connection) with \(runAssets(item))")
        let sg = self.sg
        async let shotgrid = try? sg.shotFactsJSON(shotId: shotId, taskId: item.taskId)
        do {
            let list = ShotRun(try await callHoudini(connection, "shot_checklist", runArgs(item, shotId)))
            let facts = await shotgrid
            if let publishes = await fetchCachePublishes([item], connection: connection) {
                pipelinePublishes[shotId] = publishes[shotId] ?? []
            }
            let key = { (tag: String) in "\(item.linkType ?? "Shot")/\(shotId)|caches|\(tag)" }
            let read = list.answeringShotGrid(facts, tags: runAssets(item),
                                              publishedAs: { self.checkOverrides[key($0)]?.publishedAs },
                                              pipeline: PipelinePublish.byAsset(pipelinePublishes[shotId] ?? []),
                                              changed: lastChange(item))
            if shotChecklists[item.id] != read { shotChecklists[item.id] = read }
            // A run going on this shot (started before a relaunch, say): follow it.
            if let active = list.active, active.state == "running" || active.state == "waiting",
               active.shot == list.shot, shotRuns[item.id]?.run != active.run {
                Task { await followRun(item, run: active.run, connection: connection) }
            }
        } catch {
            notice = Notice(text: "Checklist not read: \(error.localizedDescription)", isError: true)
        }
    }

    enum StartRunOutcome: Equatable {
        case completed
        case nothingToDo
        case busy
        case failed(String)
    }

    /// Does the items still left, from the top through `until` (a row's ▶), or all
    /// of them (Run All). A run only waiting (a question) is replaced; one mid-step
    /// answers busy and the panel offers to stop it.
    @discardableResult
    func startRun(_ item: Item, connection: String, until: String? = nil, redo: [String] = [],
                  only: [String]? = nil) async -> StartRunOutcome {
        guard var list = shotChecklists[item.id], let shotId = item.linkId else { return .failed("Shot checklist not loaded") }
        list.steps.removeAll { $0.id == "submit_playblast" }
        if let only {  // one half (its Run button): what's left of it, plus the shot and scene for the finish
            // The caches need the shot's scene open; the QC alone doesn't (Session Tools
            // presses Submit in Launcher's QC window by ShotGrid id).
            let needs = only.contains { ["cache", "publish"].contains($0) } ? ["set_shot", "open"] : []
            list.steps = list.steps.filter { only.contains($0.id) || needs.contains($0.id) }
        }
        let end = until.flatMap { id in list.steps.firstIndex { $0.id == id } } ?? list.steps.count - 1
        // Save++ only when it's the step clicked (or Run All): the playblast and the
        // caches save when they need to, and a Save++ on the way to Submit makes a new
        // version that orphans the playblast (1255, v004 to v005).
        // Opening or building a scene makes what was read from the old one moot: the
        // assets and rigs are done again in the new scene (1310: v003 had the rigs, the
        // run builds a fresh v004 without them).
        let reopening = list.steps.prefix(end + 1).contains { $0.id == "open" && $0.isLeft }
        let steps = list.steps.prefix(end + 1)
            .filter { ($0.isLeft && ($0.id != "save" || until == nil)) || $0.id == until || redo.contains($0.id)
                || (reopening && ["add_assets", "wire"].contains($0.id)) }
            .map(\.id)
        guard !steps.isEmpty else { return .nothingToDo }
        shotRunBusy[item.id] = nil
        // A run that changes the scene's output: your done-marks on the shot no longer hold.
        if steps.contains(where: ["save", "playblast", "cache"].contains) { clearDoneMarks(item) }
        log("run: start \(item.linkName ?? "") steps \(steps)")
        Metrics.shared.click("run_start", ["shot": Metrics.shot(item), "steps": Array(steps), "until": until ?? "",
                                           "half": only.map { $0.contains("cache") ? "finish" : "make" } ?? ""])
        if Demo.enabled { DemoRun.start(item.id, steps: steps, store: self); return .completed }
        // Show it going at once (the workstation answers in about a second): the
        // first step spins, the rest wait. The real status replaces this.
        let before = shotRuns[item.id]
        var starting = list
        starting.run = "starting"
        starting.state = "running"
        starting.question = nil
        starting.steps = list.steps.map { step in
            var step = step
            step.state = step.id == steps.first ? "running" : steps.contains(step.id) ? "pending" : step.state
            return step
        }
        shotRuns[item.id] = starting
        do {
            var args = runArgs(item, shotId)
            args["plan_steps"] = steps
            if !redo.isEmpty { args["redo"] = redo }
            // Daniel's click is his yes for this shot's cache publish (2026-10-15), as
            // for the QC press; other callers of shot_run still get asked.
            if ShotRun.publishApprovalByClick, steps.contains("publish") { args["publish_approved"] = true }
            let started = try await callHoudini(connection, "shot_run", args)
            if started["started"] as? Bool == false, let busy = started["busy"] as? [String: Any], let run = busy["run"] as? String {
                shotRunBusy[item.id] = .init(run: run, shot: busy["shot"] as? String, step: busy["step"] as? String, until: until)
                shotRuns[item.id] = before
                return .busy
            }
            guard let run = started["run"] as? String else { throw HoudiniFailure(message: "no run was started") }
            var status = list
            status.run = run
            status.state = "running"
            status.steps = list.steps.map { step in
                var step = step
                step.state = steps.contains(step.id) ? "pending" : "skipped"
                return step
            }
            shotRuns[item.id] = status
            await followRun(item, run: run, connection: connection)
            return .completed
        } catch {
            shotRuns[item.id] = before
            let msg = error.localizedDescription
            notice = Notice(text: "Run not started: \(msg)", isError: true)
            return .failed(msg)
        }
    }

    /// "Stop It and Start This": stops the busy run (after its current edit; a cache
    /// job is told to stop), waits for it to end, then starts this one.
    func stopBusyAndStart(_ item: Item, connection: String) async {
        guard let busy = shotRunBusy[item.id] else { return }
        shotRunBusy[item.id] = nil
        log("run: stopping \(busy.run) on \(busy.shot ?? "?") for \(item.linkName ?? "")")
        notice = Notice(text: "Stopping the run on \(busy.shot ?? "the other shot")…", isProgress: true)
        if !Demo.enabled {
            _ = try? await callHoudini(connection, "shot_cancel", ["run": busy.run])
            var ended = false
            for _ in 0..<90 {
                if let status = try? await callHoudini(connection, "shot_status", ["run": busy.run]), !ShotRun(status).isActive {
                    ended = true; break
                }
                try? await Task.sleep(for: .seconds(2))
            }
            guard ended else {
                notice = Notice(text: "The run on \(busy.shot ?? "the other shot") is still finishing. Try again when it's done.", isError: true)
                return
            }
        }
        notice = nil
        await startRun(item, connection: connection, until: busy.until)
    }

    /// Questions a run never needs you for: question kind -> the answer.
    static let autoAnswers = ["existing_outputs": "new_version", "unsaved": "save_version"]

    /// ⌘. (Shot › Stop the Run): the run or revision round going, wherever it is.
    /// Check revisionRounds before shotRuns so stopping during setup/post-Claude playblast
    /// marks the Claude round stopped rather than failed.
    func stopActiveRun() {
        let items = displaySections.flatMap(\.items)
        if let id = revisionRounds.first(where: { $0.value.last?.state == "running" })?.key,
           let item = items.first(where: { $0.id == id }) {
            stopRevisionRound(item)
        } else if let id = shotRuns.first(where: { $0.value.isActive })?.key,
                  let item = items.first(where: { $0.id == id }) {
            Task { await cancelRun(item, connection: Self.houdiniConnection) }
        }
    }

    var somethingRunning: Bool {
        shotRuns.values.contains(where: \.isActive) || revisionRounds.values.contains { $0.last?.state == "running" }
    }

    /// The run's question when it's yours to answer (not one answered for you).
    func questionForYou(_ item: Item) -> ShotRun.Question? { questionForYou(id: item.id) }

    func questionForYou(id: Int) -> ShotRun.Question? {
        guard let question = shotRuns[id]?.question else { return nil }
        if let value = Self.autoAnswers[question.kind], question.choices.contains(where: { $0.value == value }) { return nil }
        return question
    }

    /// Reads the run's status until it ends, then reads the checklist again. Only
    /// reads: the run goes on without the app.
    func followRun(_ item: Item, run: String, connection: String) async {
        guard !runsFollowed.contains(run) else { return }
        runsFollowed.insert(run)
        Metrics.shared.mark("run:" + run)
        defer { runsFollowed.remove(run) }
        var checks = 0
        var autoAnswered: Set<String> = []
        while true {
            if let status = try? await callHoudini(connection, "shot_status", ["run": run]) {
                var now = ShotRun(status)
                // Houdini answers nothing while Studio Playblast flipbooks, so the run's
                // heartbeat goes quiet: that's not an interruption (Daniel saw one).
                if now.question?.kind == "interrupted", now.steps.contains(where: { $0.id == "playblast" && $0.state == "running" }) {
                    now.question = nil
                    now.state = "running"
                }
                // An answer we sent can take a while to land (Houdini busy: 44 s on 1310);
                // until then the question isn't yours to answer, so it doesn't read as one.
                if let question = now.question, autoAnswered.contains(question.id),
                   let index = now.steps.firstIndex(where: { $0.id == question.step }) {
                    now.question = nil
                    now.state = "running"
                    now.steps[index].state = "running"
                    now.steps[index].detail = (question.kind == "unsaved" ? "Save++ first" : "Writing new versions")
                        + " (answered for you; Houdini is busy)"
                }
                if shotRuns[item.id] != now {
                    shotRuns[item.id] = now
                    Metrics.shared.mark("ui:run", reset: true)
                    await syncRunQueue(itemId: item.id, run: now, connection: connection)
                }
                if let question = now.question, Metrics.shared.mark("q:" + question.id) {
                    Metrics.shared.event("run_question", ["kind": question.kind, "shot": Metrics.shot(item),
                                                          "auto": Self.autoAnswers[question.kind] != nil])
                }
                // Run means "do it all" (Daniel): caches already written get new versions
                // (a new path, nothing overwritten), and the playblast's Save++ goes ahead.
                if let question = now.question, let value = Self.autoAnswers[question.kind],
                   question.choices.contains(where: { $0.value == value }), !autoAnswered.contains(question.id) {
                    autoAnswered.insert(question.id)
                    let ok = await answerRun(item, question: question, value: value, connection: connection)
                    if !ok { autoAnswered.remove(question.id) }
                    continue
                }
            }
            guard let current = shotRuns[item.id], current.run == run, current.isActive else { break }
            // Quick at first (most steps take seconds), then every 4 s; every 5 s while
            // Studio Playblast flipbooks, for its frame count (shot_status answers off
            // Houdini's main thread since Session Tools ce09567).
            checks += 1
            let playblasting = current.steps.contains { $0.id == "playblast" && $0.state == "running" }
            try? await Task.sleep(for: .seconds(playblasting ? 5 : checks < 4 ? 1 : checks < 8 ? 2 : 4))
        }
        if let ended = shotRuns[item.id], ended.run == run {
            Metrics.shared.event("run_end", ["shot": Metrics.shot(item), "state": ended.state,
                                             "s": Metrics.shared.seconds(since: "run:" + run) ?? -1,
                                             "failed": ended.steps.filter { $0.state == "failed" }.map(\.id)])
            if ended.state == "failed" { notice = Notice(text: "\(item.shortTitle): a step failed", isError: true) }
            // Tick what the run did right away; the read below confirms it (no flicker).
            if var list = shotChecklists[item.id] {
                list.steps = list.steps.map { step in
                    guard ended.steps.first(where: { $0.id == step.id })?.state == "done" else { return step }
                    var step = step
                    step.state = "done"
                    return step
                }
                shotChecklists[item.id] = list
            }
        }
        await readChecklist(item, connection: connection)  // a run you started ended: what's true now
        if let ended = shotRuns[item.id], ended.run == run {
            if ended.steps.contains(where: { $0.id == "publish" && $0.state == "done" }),
               let pub = await fetchCachePublishes([item], connection: connection) {
                for (shotId, list) in pub { pipelinePublishes[shotId] = list }
            }
            if ended.steps.contains(where: { $0.id == "qc" && $0.state == "done" }) {
                await checkQCRender(item, connection: connection, silent: true)
            }
            await syncRunQueue(itemId: item.id, run: ended, connection: connection)
        }
    }

    /// The artist's answer to a gate. Returns true when Houdini accepted it.
    @discardableResult
    func answerRun(_ item: Item, question: ShotRun.Question, value: String, connection: String) async -> Bool {
        guard let run = shotRuns[item.id], run.question?.id == question.id else { return false }
        log("run: answer \(question.kind) = \(value)")
        Metrics.shared.click("run_answer", ["kind": question.kind, "value": value, "shot": Metrics.shot(item),
                                            "waited_s": Metrics.shared.seconds(since: "q:" + question.id) ?? -1])
        if Demo.enabled { DemoRun.answer(item.id, question: question, value: value, store: self); return true }
        guard let id = run.run else { return false }
        do {
            shotRuns[item.id] = ShotRun(try await callHoudini(connection, "shot_answer",
                                                              ["run": id, "question": question.id, "value": value]))
            return true
        } catch {
            notice = Notice(text: "Answer not sent: \(error.localizedDescription)", isError: true)
            return false
        }
    }

    func cancelRun(_ item: Item, connection: String) async {
        guard let run = shotRuns[item.id], let id = run.run else { return }
        log("run: cancel \(id)")
        Metrics.shared.click("run_stop", ["shot": Metrics.shot(item)])
        if Demo.enabled { shotRuns[item.id]?.state = "cancelled"; shotRuns[item.id]?.question = nil; return }
        if let status = try? await callHoudini(connection, "shot_cancel", ["run": id]) {
            shotRuns[item.id] = ShotRun(status)
        }
    }
}

// MARK: - Demo

/// Demo mode: a made-up checklist and run that walks the items and stops at the
/// gates, so the panel can be seen and tested without Houdini.
@MainActor
enum DemoRun {
    /// Test stills don't wait on made-up work: a tenth of the time.
    static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(Demo.test != nil ? ms / 10 : ms)) }

    static func checklist(_ assets: [String]) -> ShotRun {
        let names = assets.isEmpty ? ["dust_burst_a"] : assets
        return ShotRun(state: "checklist", steps: [
            .init(id: "set_shot", title: "Set the shot in Houdini", place: "live", state: "todo",
                  detail: "Houdini is on another shot"),
            .init(id: "open", title: "Open the work scene (or build it)", place: "live", state: "todo",
                  detail: "Open demo_shot_fx_v012.hip"),
            .init(id: "add_assets", title: "Add the tagged FX assets", place: "live", state: "todo",
                  detail: "\(names.count) to load: " + names.joined(separator: ", "),
                  items: names.map { .init(name: $0, state: "load", detail: "latest HDA version") }),
            .init(id: "wire", title: "Set up the rigs", place: "live", state: "todo",
                  detail: "\(names.count) rig nodes; assumed to set up automatically"),
            .init(id: "save", title: "Save++", place: "live", state: "na", detail: "scene not open"),
            .init(id: "playblast", title: "Playblast (Studio Playblast)", place: "live", state: "todo",
                  detail: "Through Build Scene's shot camera; Houdini is busy while it runs"),
            .init(id: "cache", title: "Write the caches", place: "background", state: "todo",
                  detail: "\(names.count) cacher\(names.count == 1 ? "" : "s"), f996–1077"),
            .init(id: "publish", title: "Publish the caches", place: "live", state: "todo", detail: "To publish: " + names.joined(separator: ", ")),
            .init(id: "qc", title: "Submit the QC render", place: "live", state: "todo",
                  detail: "After the caches are published"),
        ])
    }

    static func start(_ id: Int, steps: [String], store: DashboardStore) {
        guard let list = store.shotChecklists[id] else { return }
        var run = list
        run.run = "demo"
        run.state = "running"
        run.steps = list.steps.map { step in
            var step = step
            if steps.contains(step.id) { step.state = "pending" } else { step.state = "skipped"; step.reason = "not_requested" }
            return step
        }
        store.shotRuns[id] = run
        Task { await advance(id, store: store) }
    }

    /// Items run one by one; the cache counts frames; the playblast submit and the
    /// publish stop and ask; the QC waits for you.
    static func advance(_ id: Int, store: DashboardStore) async {
        while let run = store.shotRuns[id], run.state == "running",
              let index = run.steps.firstIndex(where: { $0.state == "pending" || $0.state == "running" }) {
            var step = run.steps[index]
            step.state = "running"
            step.started = step.started ?? Date()
            store.shotRuns[id]?.steps[index] = step
            switch step.id {
            case "cache":
                for done in stride(from: 0, through: 82, by: 6) {
                    await pause(250)
                    store.shotRuns[id]?.steps[index].progress = .init(phase: "writing", done: done, total: 82,
                                                                      percent: Double(done) / 82 * 100,
                                                                      etaSeconds: done >= 10 ? Double(82 - done) / 6 : nil)
                }
            case "publish":
                store.shotRuns[id]?.state = "waiting"
                store.shotRuns[id]?.steps[index].state = "waiting"
                store.shotRuns[id]?.question = .init(id: "q-publish", step: "publish", kind: "publish_approval",
                    text: "Publish \((run.steps.first { $0.id == "add_assets" }?.items ?? []).map(\.name).joined(separator: ", ")) to ShotGrid?",
                    choices: [.init(value: "approve", label: "Publish", role: "recommended"),
                              .init(value: "skip", label: "Don't Publish", role: "cancel")])
                return
            case "playblast":
                for done in stride(from: 0, through: 82, by: 9) {
                    await pause(200)
                    store.shotRuns[id]?.steps[index].progress = .init(phase: "rendering", done: done, total: 82,
                                                                      percent: Double(done) / 82 * 100, etaSeconds: Double(82 - done) / 9 * 0.2)
                }
            case "submit_playblast":
                store.shotRuns[id]?.state = "waiting"
                store.shotRuns[id]?.steps[index].state = "waiting"
                store.shotRuns[id]?.steps[index].detail = "Submit Daily open in Houdini: submit it there"
                store.shotRuns[id]?.question = .init(id: "q-playblast", step: "submit_playblast", kind: "playblast_submit",
                    text: "Submit Daily is open in Houdini with this version's playblast. Submit it there, then say so here.",
                    choices: [.init(value: "submitted", label: "I've Submitted It", role: "recommended"),
                              .init(value: "skip", label: "Don't Submit"),
                              .init(value: "cancel", label: "Stop the Run", role: "cancel")])
                return
            case "qc":
                store.shotRuns[id]?.state = "waiting"
                store.shotRuns[id]?.steps[index].state = "waiting"
                store.shotRuns[id]?.steps[index].detail = "QC window open in Houdini: submit it there"
                return
            default:
                await pause(600)
            }
            store.shotRuns[id]?.steps[index].state = "done"
            store.shotRuns[id]?.steps[index].finished = Date()
        }
        if store.shotRuns[id]?.state == "running" { store.shotRuns[id]?.state = "done" }
        reread(id, store: store)
    }

    /// The demo's "read the checklist again": what the run did is now true.
    static func reread(_ id: Int, store: DashboardStore) {
        guard let run = store.shotRuns[id], var list = store.shotChecklists[id] else { return }
        list.steps = list.steps.map { item in
            guard run.steps.first(where: { $0.id == item.id })?.state == "done" else { return item }
            var item = item
            item.state = "done"
            switch item.id {
            case "set_shot": item.detail = "Houdini is on this shot"
            case "open": item.detail = "Open: demo_shot_fx_v012.hip"
            case "add_assets": item.detail = "All \(item.items.count) in the scene"
                item.items = item.items.map { var i = $0; i.state = "present"; i.detail = nil; return i }
            default: break
            }
            return item
        }
        if list.steps.contains(where: { $0.id == "open" && $0.state == "done" }) {
            list.scene = "/demo/sh0130/fx/houdini/demo_shot_fx_v012.hip"
            list.sceneOpen = true
        }
        // Once the scene is open, Save++ has a fact to report (saved, in the demo).
        if let save = list.steps.firstIndex(where: { $0.id == "save" }), list.steps[save].state == "na",
           list.steps.contains(where: { $0.id == "open" && $0.state == "done" }) {
            list.steps[save].state = "done"; list.steps[save].detail = "No unsaved changes"
        }
        store.shotChecklists[id] = list
    }

    static func answer(_ id: Int, question: ShotRun.Question, value: String, store: DashboardStore) {
        guard let index = store.shotRuns[id]?.steps.firstIndex(where: { $0.id == question.step }) else { return }
        store.shotRuns[id]?.question = nil
        if value == "cancel" {
            store.shotRuns[id]?.state = "cancelled"
            store.shotRuns[id]?.steps[index].state = "skipped"
            store.shotRuns[id]?.steps[index].reason = "stopped"
            reread(id, store: store)
            return
        }
        store.shotRuns[id]?.state = "running"
        let done = ["approve", "continue", "submitted"].contains(value)
        store.shotRuns[id]?.steps[index].state = done ? "done" : "skipped"
        if !done { store.shotRuns[id]?.steps[index].reason = "skipped_by_you" }
        store.shotRuns[id]?.steps[index].finished = Date()
        Task { await advance(id, store: store) }
    }
}

// MARK: - View

/// The Run tab's top: the checklist, in the card's three stages (Playblast, Caches, QC).
/// Check the Shot reads it; a step's circle does everything left up to it; Run All at
/// the bottom does all of it. What's running, Stop and questions are on the card, so
/// none of it repeats here (Run tab redesign, approved 2026-10-27).
/// Daniel: "start and stop a run at any time from any point".
struct RunShotPanel: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    /// Folded under a revision round ("Shot steps").
    var embedded = false
    @AppStorage("houdiniConnection") private var connection = "studio"
    /// Stages whose finished steps are shown one by one instead of as one line.
    @State private var unfolded: Set<String> = []
    private var offline: String? { Demo.enabled ? nil : store.houdiniOffline(connection) }

    var body: some View {
        let run = ShotRun.display(store.shotChecklists[item.id], store.shotRuns[item.id])
        VStack(alignment: .leading, spacing: 14) {
            if let run {
                if let offline {
                    Label("\(DashboardStore.houdiniPlace(connection)) is offline. Steps can't run until it's back.",
                          systemImage: "exclamationmark.triangle")
                        .font(Typo.detail).help(offline)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if !run.bridgeConnected {
                    Label("\(DashboardStore.houdiniPlace(connection)) disconnected: live steps wait for it",
                          systemImage: "bolt.horizontal.circle").font(Typo.detail).foregroundStyle(.orange)
                }
                context(run)
                if let busy = store.shotRunBusy[item.id] { busyBar(busy) }
                if let other = run.active, other.shot != run.shot, other.state == "running" || other.state == "waiting",
                   store.shotRuns[item.id]?.isActive != true {
                    Label("\(other.shot ?? "Another shot") has a run \(other.state == "waiting" ? "waiting" : "going")"
                          + (other.step.map { ": \($0)" } ?? ""), systemImage: "arrow.triangle.2.circlepath")
                        .font(Typo.detail).foregroundStyle(.secondary)
                }
                // Under a revision round the rigs are already set up (rounds skip that step).
                let make = run.steps.filter { ShotRun.makeSteps.contains($0.id) && !(embedded && $0.id == "wire") }
                stage(run, "Playblast", make, review: true)
                stage(run, "Caches", run.steps.filter { !ShotRun.makeSteps.contains($0.id) && $0.id != "qc" })
                stage(run, "QC", run.steps.filter { $0.id == "qc" })
                runAll(run)
            } else {
                notChecked
            }
        }
    }

    /// Before the first check: a click reads the shot (Daniel, 2026-10-27: on a click only).
    private var notChecked: some View {
        VStack(alignment: .leading, spacing: 8) {
            let assets = store.runAssets(item)
            Text("Not checked yet" + (assets.isEmpty ? " · no FX assets tagged on the task" : " · with " + assets.joined(separator: ", ")))
                .font(Typo.detail).foregroundStyle(.secondary).lineLimit(2)
            HStack(spacing: 8) {
                Button("Check the Shot") {
                    Metrics.shared.click("run_check", ["shot": Metrics.shot(item), "where": embedded ? "fold" : "tab"])
                    Task { await store.readChecklist(item, connection: connection) }
                }
                .glassButton(prominent: !embedded)
                .controlSize(.small)
                .disabled(store.houdiniBlocked(connection) != nil)
                .help(offline ?? "Reads the shot in Houdini and ShotGrid: what's done and what's left. Nothing changes.")

                Button("Add to Queue") {
                    store.enqueueRunJobs([item], phase: .playblast, connection: connection)
                }
                .glassButton()
                .controlSize(.small)
                .disabled(offline != nil)
                .help("Add this shot to the batch Run Queue")
            }
        }
    }

    /// The scene the steps are about, and ↻ to check again.
    private func context(_ run: ShotRun) -> some View {
        HStack(spacing: 8) {
            Text(sceneLine(run)).font(Typo.detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(run.scene ?? "")
            Spacer(minLength: 4)
            if !run.isActive {
                Button {
                    Metrics.shared.click("run_check", ["shot": Metrics.shot(item), "where": "again"])
                    Task { await store.readChecklist(item, connection: connection) }
                } label: { Image(systemName: "arrow.clockwise") }
                .glassButton()
                .controlSize(.small)
                .disabled(store.houdiniBlocked(connection) != nil)
                .help(offline ?? "Check the shot again: what's done and what's left. Nothing changes.")
            }
        }
    }

    private func sceneLine(_ run: ShotRun) -> String {
        guard let scene = run.scene else { return "No work scene yet" }
        return RevisionPanel.version(scene) + (run.sceneOpen ? " · open" + (run.unsaved ? " · unsaved changes" : "") : " · not open")
    }

    /// One stage: its label and count, its finished steps as one line (click for each),
    /// then the steps left. The playblast's stage ends with your review.
    private func stage(_ run: ShotRun, _ title: String, _ steps: [ShotRun.Step], review: Bool = false) -> some View {
        let counted = steps.filter { !$0.isNothingToDo }
        let done = counted.filter { !$0.isLeft }.count
        let lead = Array(steps.prefix { !$0.isLeft })
        let folded = lead.count >= 2 && !unfolded.contains(title)
        let rest = folded ? Array(steps.dropFirst(lead.count)) : steps
        let mine = store.shotRuns[item.id]
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                RevisionPanel.sectionLabel(title)
                Spacer()
                if !steps.isEmpty, done == counted.count {
                    Text("✓ done").font(Typo.detail).foregroundStyle(.green)
                } else if title == "Caches", !pastApproval, done == 0 {
                    Text("after the director approves").font(Typo.detail).foregroundStyle(.secondary)
                } else if !counted.isEmpty {
                    Text("\(done) of \(counted.count)").font(Typo.detail.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 1) {
                if folded {
                    Button {
                        unfolded.insert(title)
                        Metrics.shared.click("run_fold", ["what": "done_" + title.lowercased(), "shot": Metrics.shot(item)])
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 16)
                            Text("\(lead.count) done · " + lead.map(StepRow.name).joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 4)
                            Text("Show").font(Typo.detail).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 5).padding(.horizontal, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(lead.map { [StepRow.name($0), $0.detail].compactMap { $0 }.joined(separator: ": ") }.joined(separator: "\n"))
                } else if lead.count >= 2 {
                    Button("Fold the done steps") { unfolded.remove(title) }
                        .buttonStyle(.link).font(Typo.small).padding(.horizontal, 6)
                }
                ForEach(rest) { step in
                    StepRow(step: step, runAlone: stepAction(run, step), redo: redoAction(run, step),
                            running: mine?.isActive == true)
                }
                if review { reviewStep }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The end of the playblast's stage, the step no run does for you: your review and
    /// submit, from the card's button or slimRV. Ticked once the playblast is in ShotGrid.
    private var reviewStep: some View {
        let line = store.shownStep(for: item)?.checklist?.first { $0.kind == "playblast" }
        let label = line?.label.lowercased() ?? ""
        let submitted = line?.state == "ok" || label.contains("waiting")
        let ready = !submitted && ShotRun.display(store.shotChecklists[item.id], store.shotRuns[item.id])?
            .steps.first { $0.id == "playblast" }?.state == "done"
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: submitted ? "checkmark.diamond.fill" : "diamond")
                .foregroundStyle(submitted ? Color.green : ready ? Color.accentColor : Color.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(submitted ? "Reviewed and submitted" : "You review and submit")
                    .font(.callout).fontWeight(ready ? .semibold : .regular)
                    .foregroundStyle(submitted || ready ? Color.primary : Color.secondary)
                if ready {
                    Text("Open it from the card's button. It ticks itself once ShotGrid has the version.")
                        .font(Typo.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if !ready {
                Text(submitted ? (line?.detail.flatMap { $0.split(separator: "·").first.map { String($0).trimmingCharacters(in: .whitespaces) } } ?? "") : "in slimRV")
                    .font(Typo.detail).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 5).padding(.horizontal, 6)
        .background(ready ? Color.accentColor.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(line?.detail ?? "Open the playblast from the card, then submit it there or from slimRV's Studio menu")
    }

    /// Director approved (or later): Run All goes on to the caches and QC; before
    /// that it stops after the playblast, for the review.
    private var pastApproval: Bool { ["dpr", "epapr", "capr", "apr", "fin"].contains(item.status ?? "") }

    /// Another run is mid-step (a cache writing, a publish going): stop it on a click.
    private func busyBar(_ busy: ShotRun.Busy) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(busy.shot ?? "Another shot") is busy" + (busy.step.map { ": \($0)" } ?? "")
                  + ". Stopping it ends that step where it is.", systemImage: "hourglass")
                .font(Typo.detail).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Queue Next") {
                    store.shotRunBusy[item.id] = nil
                    store.enqueueRunJobs([item], phase: pastApproval ? .finish : .playblast, connection: connection)
                }
                .glassButton(prominent: true)
                Button("Stop It and Start This", role: .destructive) {
                    Task { await store.stopBusyAndStart(item, connection: connection) }
                }
                .glassButton()
                Button("Leave It") { store.shotRunBusy[item.id] = nil }
                    .glassButton()
            }
            .controlSize(.small)
        }
    }

    /// Run All, quiet, only while nothing runs (Daniel asked for it, 2026-10-15). The
    /// count is in each stage's label; Stop is on the card and the toolbar pill.
    @ViewBuilder private func runAll(_ run: ShotRun) -> some View {
        let left = run.steps.filter(\.isLeft).count
        if store.shotRuns[item.id]?.isActive != true, left > 0 {
            HStack(spacing: 8) {
                Spacer()
                Button("Add to Queue") {
                    store.enqueueRunJobs([item], phase: pastApproval ? .finish : .playblast, connection: connection)
                }
                .glassButton()
                .controlSize(.small)
                .disabled(offline != nil)
                .help("Add to the batch Run Queue")
                Button("Run All") {
                    Metrics.shared.click("run_all", ["shot": Metrics.shot(item), "left": left, "where": embedded ? "fold" : "tab"])
                    Task { await store.startRun(item, connection: connection, only: pastApproval ? nil : ShotRun.makeSteps) }
                }
                .glassButton()
                .controlSize(.small)
                .disabled(offline != nil)
                .help(pastApproval ? "Does every step left, stopping only where you decide"
                                   : "Makes the playblast for your review (stops there; the caches and QC come after approval)")
            }
        }
    }

    /// A step's circle does everything left up to and including it, any time: a run
    /// that's only waiting is replaced; one mid-step asks first (the busy bar).
    private func stepAction(_ run: ShotRun, _ step: ShotRun.Step) -> (() -> Void)? {
        guard offline == nil, step.isLeft, step.state != "running", store.shotRuns[item.id]?.state != "running" else { return nil }
        return { Task { await store.startRun(item, connection: connection, until: step.id) } }
    }

    /// Steps that can be done again once done: the playblast, when it looks off.
    static let redoable: Set<String> = ShotRun.redoSupported ? ["playblast"] : []

    private func redoAction(_ run: ShotRun, _ step: ShotRun.Step) -> (() -> Void)? {
        guard offline == nil, step.state == "done", Self.redoable.contains(step.id),
              store.shotRuns[item.id]?.state != "running" else { return nil }
        return { Task { await store.startRun(item, connection: connection, until: step.id, redo: [step.id]) } }
    }
}

/// One step on one line: its short name and a short value. A click shows what it
/// found; the running, waiting or failed step shows it by itself.
struct StepRow: View {
    let step: ShotRun.Step
    /// Runs up to and including this step (nil when it can't: done, running, offline).
    var runAlone: (() -> Void)? = nil
    /// Does a done step again (a playblast that looks off).
    var redo: (() -> Void)? = nil
    /// A run is going on the shot (the step waiting on you points at the card).
    var running = false
    @State private var hovering = false
    @State private var expanded = false

    /// The step's short name (Session Tools' titles are sentences: "Open the work scene (or build it)").
    static func name(_ step: ShotRun.Step) -> String {
        switch step.id {
        case "set_shot": "Set shot"
        case "open": "Open scene"
        case "add_assets": "Add tagged assets"
        case "wire": "Set up rigs"
        case "save": "Save++"
        case "playblast": "Playblast"
        case "cache": "Write caches"
        case "publish": "Publish caches"
        case "qc": "QC render"
        default: step.title
        }
    }

    /// What fits on the line beside the name: a count, or a detail short enough to read
    /// in full ("v004", "No unsaved changes" doesn't). The rest shows on a click.
    private var value: String? {
        if !step.items.isEmpty { return "\(step.items.count)" }
        guard let detail = step.detail, detail.count <= 14 else { return nil }
        return detail
    }

    private var needsALook: Bool { ["failed", "blocked", "waiting", "running"].contains(step.state) }
    private var showsDetail: Bool { expanded || needsALook }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The circle is the button (Daniel): hover shows what a click does.
            if let action = runAlone ?? redo {
                Button(action: action) {
                    if hovering {
                        Image(systemName: runAlone != nil ? "play.circle.fill" : "arrow.clockwise.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    } else {
                        icon
                    }
                }
                .buttonStyle(.plain)
                .frame(width: 16)
                .help(runAlone != nil ? "Do everything left up to and including this step" : "Do this step again")
                .accessibilityLabel(runAlone != nil ? "Run to \(Self.name(step))" : "\(Self.name(step)) again")
            } else {
                icon.frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.name(step)).font(.callout).lineLimit(1)
                        .fontWeight(needsALook ? .semibold : .regular)
                        .foregroundStyle(step.isLeft ? .primary : .secondary)
                        .layoutPriority(2)
                    Spacer(minLength: 6)
                    if hovering, runAlone != nil {
                        Text("runs to here").font(Typo.detail).foregroundStyle(Color.accentColor)
                    } else if hovering, redo != nil {
                        Text("do again").font(Typo.detail).foregroundStyle(Color.accentColor)
                    } else if !showsDetail, let value {
                        Text(value).font(Typo.detail.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let p = step.progress, step.state == "running", p.total > 0 {
                    ProgressView(value: Double(p.done), total: Double(p.total)).tint(.purple)
                    Text(["\(p.done) of \(p.total) frames", p.percent.map { String(format: "%.0f%%", $0) },
                          p.etaSeconds.map { "about \(SceneCachesPanel.duration($0)) left" }].compactMap { $0 }.joined(separator: " · "))
                        .font(Typo.detail).foregroundStyle(.secondary).monospacedDigit()
                }
                if step.state == "waiting", running {
                    Text("Waiting on you: answer on the card above.").font(Typo.detail).foregroundStyle(.orange)
                }
                if showsDetail, let detail = step.detail {
                    Text(detail).font(Typo.detail)
                        .foregroundStyle(step.state == "failed" ? Color.red : step.state == "blocked" ? .orange : .secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showsDetail, step.place == "background" {
                    Text("Runs in a separate Houdini on the saved scene, so yours stays free.")
                        .font(Typo.detail).foregroundStyle(.tertiary)
                }
                // A missing asset always shows; the rest of the items on a click.
                ForEach(step.items.filter { showsDetail ? true : ["unresolved", "failed"].contains($0.state) }) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Circle().fill(itemColor(item.state)).frame(width: 6, height: 6)
                        Text(item.name).font(Typo.detail)
                        if let detail = item.detail { Text("· " + detail).font(Typo.detail).foregroundStyle(.secondary) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .help(item.suggestions.isEmpty ? (item.node ?? item.name) : "Did you mean: " + item.suggestions.joined(separator: ", "))
                }
                if step.state == "failed", let runAlone {
                    Button("Retry \(Self.name(step))", action: runAlone)
                        .glassButton(prominent: true).controlSize(.small).padding(.top, 3)
                }
            }
        }
        .padding(.vertical, 5).padding(.horizontal, 6)
        .background(tint, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { if !needsALook { expanded.toggle() } }
        .onHover { hovering = $0 }
    }

    private var tint: Color {
        switch step.state {
        case "running": .purple.opacity(0.10)
        case "waiting": .orange.opacity(0.13)
        case "failed": .red.opacity(0.10)
        default: hovering ? RowTint.hover : .clear
        }
    }

    @ViewBuilder private var icon: some View {
        switch step.state {
        case "running": ProgressView().controlSize(.small).tint(.purple)
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case _ where step.isNothingToDo: Image(systemName: "minus.circle").foregroundStyle(.tertiary)
                .help("Nothing to do here")
        case "skipped" where !step.isLeft: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                .help("Already done")
        case "failed": Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        case "waiting": Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case "blocked": Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
                .help("The run will ask you about this step")
        case "skipped": Image(systemName: "minus.circle").foregroundStyle(.secondary)
        default: Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }

    private func itemColor(_ state: String) -> Color {
        switch state {
        case "done", "present": .green
        case "unresolved", "failed": .red
        case "needs_setup": .orange
        default: .secondary
        }
    }
}

/// A gate, on the card (Run tab redesign, 2026-10-27): it replaces the card's live line
/// and reads as a decision. The choices come from Session Tools as they are; none is
/// pre-selected and Return answers nothing ("recommended" only looks primary).
struct RunQuestionView: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    let question: ShotRun.Question
    let connection: String
    /// Set on the first click: the answer can take a while to land (Houdini busy), and
    /// "interrupted → continue" went out 5 times in 9 s on 10-16 with nothing to show it was heard.
    @State private var sent: String?

    var body: some View {
        let step = store.shotRuns[item.id]?.steps.first { $0.id == question.step }
        VStack(alignment: .leading, spacing: 7) {
            Divider().padding(.bottom, 3)
            HStack(spacing: 5) {
                Image(systemName: "questionmark.circle.fill")
                Text(("Needs you" + (step.map { " · " + StepRow.name($0) } ?? "")).uppercased())
                    .font(Typo.section).tracking(0.6)
                Spacer()
                if let sent {
                    ProgressView().controlSize(.mini)
                    Text("Sent: \(sent)").font(Typo.small).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .foregroundStyle(.orange)
            Text(Self.title(question.kind)).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            if !question.text.isEmpty {
                ScrollView {  // build_elements lists every element and its versions
                    Text(question.text).font(Typo.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            }
            // The recommended answer first and in blue; every answer full width so it reads in full.
            let answers = question.choices.filter { $0.role == "recommended" }
                + question.choices.filter { $0.role != "cancel" && $0.role != "recommended" }
            ForEach(answers) { choice($0) }
            let cancels = question.choices.filter { $0.role == "cancel" }
            HStack(spacing: 12) {
                ForEach(cancels) { cancel in
                    Button(cancel.label) { answer(cancel) }
                        .buttonStyle(.link).font(Typo.small).foregroundStyle(.secondary).disabled(sent != nil)
                }
                if cancels.isEmpty {
                    Button("Stop the run") { Task { await store.cancelRun(item, connection: connection) } }
                        .buttonStyle(.link).font(Typo.small).foregroundStyle(.secondary).disabled(sent != nil)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: question.id) { sent = nil }
        .onAppear { Metrics.shared.event("question_shown", ["kind": question.kind, "shot": Metrics.shot(item)]) }
    }

    private func answer(_ choice: ShotRun.Choice) {
        guard sent == nil else { return }
        sent = choice.label
        Task {
            let ok = await store.answerRun(item, question: question, value: choice.value, connection: connection)
            if !ok { sent = nil }
        }
    }

    static func title(_ kind: String) -> String {
        switch kind {
        case "unsaved": "The open scene has unsaved changes"
        case "unresolved_asset": "A tagged asset wasn't found"
        case "rig_setup": "The rigs need setting up"
        case "build_flavour": "Build Scene: which flavour?"
        case "build_elements": "Build Scene: these elements?"
        case "build_done": "Build it in the pipeline window"
        case "playblast_submit": "Submit the playblast for review"
        case "playblast_camera": "Which camera should the playblast use?"
        case "existing_outputs": "Caches are already written"
        case "inventory": "The shot inventory differs"
        case "publish_approval": "Publish these caches?"
        case "qc_submit": "Submit the QC"
        case "interrupted": "The run was interrupted"
        default: "The run needs an answer"
        }
    }

    private func choice(_ choice: ShotRun.Choice) -> some View {
        Button(role: choice.role == "destructive" ? .destructive : nil) { answer(choice) } label: {
            Text(choice.label).frame(maxWidth: .infinity, alignment: .leading)
        }
        .glassButton(prominent: choice.role == "recommended")
        .disabled(sent != nil)
    }
}

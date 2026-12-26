import Foundation

/// Review Playblast (Daniel, 2026-10-15): a playblast made on the workstation but
/// not submitted is the shot's next step, in Ready and Revisions. "Seen" once it's
/// been opened in slimRV; it drops off by itself once it's submitted, from Houdini
/// or from RV, never by a click saying so: a Submit Daily Tractor job for these
/// frames (when Session Tools reports one), or an FX playblast Version in ShotGrid
/// newer than the frames. Session Tools lists the playblasts (`playblasts`, one
/// call per refresh, no scene read) and opens them (`open_playblast`,
/// `submit_playblast_open`); agreed with it on 96500ad.
struct WorkPlayblast: Equatable {
    var folder: String
    var version: String
    var frames: Int
    var first: Int?
    var last: Int?
    var madeAt: Date?
    var seen: Date?
    /// The Submit Daily Tractor job for these frames, when Session Tools found one.
    var submitJob: String?
    /// Opened since these frames were made (a redo makes new frames, unseen).
    var isSeen: Bool {
        guard let seen else { return false }
        return madeAt.map { seen >= $0 } ?? true
    }

    init?(_ json: [String: Any]) {
        guard let folder = json["folder"] as? String else { return nil }
        self.folder = folder
        version = json["version"] as? String ?? ""
        frames = (json["frames"] as? NSNumber)?.intValue ?? 0
        first = (json["first"] as? NSNumber)?.intValue
        last = (json["last"] as? NSNumber)?.intValue
        madeAt = ShotRun.date(json["mtime"])
        seen = ShotRun.date(json["seen"])
        submitJob = ((json["submit"] as? [String: Any])?["jid"]).map { "\($0)" }
    }

    init(folder: String, version: String, frames: Int, madeAt: Date?, seen: Date? = nil) {
        self.folder = folder
        self.version = version
        self.frames = frames
        self.madeAt = madeAt
        self.seen = seen
    }
}

extension DashboardStore {
    /// The rows a playblast can be waiting on: your shot tasks in Ready and Revisions.
    private var playblastRows: [Item] {
        displaySections.filter { ["ready", "revisions"].contains($0.id) }.flatMap(\.items)
            .filter { $0.linkType == "Shot" && $0.linkId != nil && $0.entityKind == "Task" && $0.lookup == nil }
    }

    /// Assets in Ready/Revisions or with Claude rounds: their playblasts come from the same reader (entity_type Asset).
    private var assetPlayblastRows: [Item] {
        displaySections.flatMap { section in
            section.items.filter { item in
                guard item.linkType == "Asset", item.linkId != nil, item.lookup == nil else { return false }
                return ["ready", "revisions"].contains(section.id) || revisionRounds[item.id] != nil
            }
        }
    }

    /// Asks Session Tools for those shots' playblasts, after a refresh. Skipped when
    /// Houdini isn't connected: the lists never wait on it.
    func loadPlayblasts() async {
        if Demo.enabled {
            // One made-up playblast, on the first shot in progress.
            if let row = playblastRows.first(where: { $0.status == "ip" }) ?? playblastRows.first,
               let shot = row.playblastKey, workPlayblasts[shot] == nil {
                workPlayblasts[shot] = WorkPlayblast(folder: "/demo/\(row.shortTitle)/fx/playblast/v004", version: "v004",
                                                     frames: 84, madeAt: Date().addingTimeInterval(-1800))
            }
            return
        }
        let connection = Self.houdiniConnection
        guard houdiniOffline(connection) == nil, bridge[connection]?.state != nil else { return }
        // the pipeline's cache publishes for every shot in the lists (immediate; ShotGrid lags).
        let everyShot = displaySections.flatMap(\.items).filter { $0.lookup == nil }
        if let publishes = await fetchCachePublishes(everyShot, connection: connection) {
            for (shotId, list) in publishes { pipelinePublishes[shotId] = list }
            log("cache publishes: \(publishes.values.map(\.count).reduce(0, +)) on \(publishes.count) shots")
        }
        let queuedPlayblastShots = runQueue.filter { $0.phase == .playblast || $0.phase == .claude }.map(\.shotId)
        let shots = Array(Set(playblastRows.compactMap(\.linkId) + queuedPlayblastShots)).sorted()
        let assets = Array(Set(assetPlayblastRows.compactMap(\.linkId))).sorted()
        guard !shots.isEmpty || !assets.isEmpty else { return }
        let started = Date()
        do {
            let asked = shots.map { ["shotgrid_id": $0, "step": "fx"] as [String: Any] }
                + assets.map { ["shotgrid_id": $0, "step": "fx", "entity_type": "Asset"] as [String: Any] }
            let result = try await callHoudini(connection, "playblasts", ["shots": asked])
            if let tractorError = result["tractor_error"] as? String, !tractorError.isEmpty {
                log("playblasts: tractor warning: \(tractorError)")
            }
            var found: [Int: WorkPlayblast] = [:]
            for row in result["shots"] as? [[String: Any]] ?? [] {
                guard let id = (row["shotgrid_id"] as? NSNumber)?.intValue,
                      let playblast = (row["playblast"] as? [String: Any]).flatMap(WorkPlayblast.init) else { continue }
                // Assets are keyed negative (Item.playblastKey): their ids are another table's.
                // Every row says which it is (Session Tools 8eb538e; "Shot" by default).
                found[(row["entity_type"] as? String) == "Asset" ? -id : id] = playblast
            }
            workPlayblasts = found
            log("playblasts: \(found.count) of \(shots.count + assets.count) shots/assets in \(Self.seconds(since: started))")
        } catch {
            log("playblasts: not read: \(error.localizedDescription)")
        }
    }

    private var dismissedPlayblastsURL: URL { root.appendingPathComponent("cache/dismissed_playblasts.json") }

    func loadDismissedPlayblasts() {
        guard !Demo.enabled,
              let data = try? Data(contentsOf: dismissedPlayblastsURL),
              let saved = try? JSONDecoder().decode([String: Date].self, from: data) else { return }
        dismissedPlayblasts = saved
    }

    private func saveDismissedPlayblasts() {
        guard !Demo.enabled else { return }
        let snapshot = dismissedPlayblasts
        let url = dismissedPlayblastsURL
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// True if you dismissed this playblast and it hasn't been re-rendered since.
    func isDismissed(_ playblast: WorkPlayblast) -> Bool {
        guard let dismissedAt = dismissedPlayblasts[playblast.folder] else { return false }
        return playblast.madeAt.map { $0 <= dismissedAt.addingTimeInterval(1) } ?? true
    }

    func dismissPlayblast(_ playblast: WorkPlayblast, item: Item? = nil) {
        dismissedPlayblasts[playblast.folder] = max(Date(), playblast.madeAt ?? Date())
        saveDismissedPlayblasts()
        if let key = item?.playblastKey {
            workPlayblasts[key] = nil
        }
        if let item, let shotId = item.linkId, item.linkType == "Shot",
           let job = runQueue.first(where: { $0.shotId == shotId && $0.state == .readyForReview }) {
            removeRunJob(job.id)
        }
        log("playblasts: dismissed \(playblast.folder)")
        if let title = item?.shortTitle {
            notice = Notice(text: "Dismissed \(title) \(playblast.version)")
        }
    }

    /// Submitted: Tractor has its Submit Daily job, or ShotGrid has a newer FX playblast.
    func isSubmitted(_ playblast: WorkPlayblast, for item: Item) -> Bool {
        if playblast.submitJob != nil { return true }
        guard let made = playblast.madeAt, let sent = ShotRun.date(item.playblastAt) else { return false }
        return sent >= made.addingTimeInterval(-5)
    }

    /// The step when a playblast is waiting on review; nil otherwise.
    func reviewPlayblastStep(_ item: Item) -> NextStep? {
        guard item.linkType == "Shot", item.entityKind == "Task", item.lookup == nil, let shot = item.linkId,
              let playblast = workPlayblasts[shot], !isSubmitted(playblast, for: item), !isDismissed(playblast),
              playblastRowIDs.contains(item.id) else { return nil }
        let range = playblast.first.flatMap { f in playblast.last.map { "f\(f)–\($0)" } }
        let detail = [playblast.version, "\(playblast.frames) frames", range,
                      playblast.isSeen ? "seen" : "not opened yet"].compactMap { $0 }.joined(separator: " · ")
        return NextStep(text: "Review Playblast", tone: "action", detail: detail, checklist: item.nextStep?.checklist,
                        code: "review_playblast")
    }

    /// Opens the row's playblast in slimRV on the workstation (and counts it as seen).
    func openPlayblast(_ item: Item, connection: String) async {
        guard let shot = item.playblastKey, let id = item.linkId, let playblast = workPlayblasts[shot] else { return }
        guard !Demo.enabled else {
            workPlayblasts[shot]?.seen = Date()
            notice = Notice(text: "Demo mode: slimRV wasn't opened")
            return
        }
        notice = Notice(text: "Opening \(item.shortTitle) \(playblast.version) in slimRV…", isProgress: true)
        Metrics.shared.click("open_playblast", ["shot": Metrics.shot(item), "after_round_s": Metrics.shared.seconds(since: "roundend:\(item.id)") ?? -1])
        Metrics.shared.mark("review:\(item.id)", reset: true)
        log("playblasts: open \(playblast.folder)")
        do {
            _ = try await callHoudini(connection, "open_playblast", ["shotgrid_id": id, "folder": playblast.folder,
                                                                     "entity_type": item.linkType == "Asset" ? "Asset" : "Shot"])
            workPlayblasts[shot]?.seen = max(Date(), playblast.madeAt ?? .distantPast)
            notice = Notice(text: "\(item.shortTitle) \(playblast.version) is open in slimRV")
        } catch {
            notice = Notice(text: "slimRV didn't open: \(error.localizedDescription)", isError: true)
        }
    }

    /// Opens Submit Daily in Houdini for the row's playblast. You submit there (or
    /// from slimRV's Studio menu); the step goes once Tractor or ShotGrid has it.
    func submitPlayblast(_ item: Item, connection: String) async {
        guard let shot = item.playblastKey, let id = item.linkId, let playblast = workPlayblasts[shot] else { return }
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't touched"); return }
        notice = Notice(text: "Opening Submit Daily for \(item.shortTitle) \(playblast.version)…", isProgress: true)
        Metrics.shared.click("submit_playblast", ["shot": Metrics.shot(item), "after_review_s": Metrics.shared.seconds(since: "review:\(item.id)") ?? -1])
        log("playblasts: submit window for \(playblast.folder)")
        do {
            _ = try await callHoudini(connection, "submit_playblast_open", ["shotgrid_id": id, "folder": playblast.folder,
                                                                            "entity_type": item.linkType == "Asset" ? "Asset" : "Shot"])
            notice = Notice(text: "Submit Daily is open in Houdini: submit it there")
        } catch {
            notice = Notice(text: "Submit Daily didn't open: \(error.localizedDescription)", isError: true)
        }
    }
}

extension Item {
    /// workPlayblasts' key: the shot id, or minus the asset id (the two id spaces can overlap).
    var playblastKey: Int? { linkId.map { linkType == "Asset" ? -$0 : $0 } }
}

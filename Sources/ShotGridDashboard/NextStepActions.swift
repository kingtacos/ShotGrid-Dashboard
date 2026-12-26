import SwiftUI

/// Buttons for a row's next step. Each one takes you to the right place; the
/// last click (submitting a QC, publishing) is always yours, in the studio's own
/// window. Houdini buttons that work on the open scene first check which shot
/// Houdini is on; QC opens for the row's shot without switching.

enum NextAction: Equatable {
    case setStatus(type: String, id: Int, code: String, name: String, label: String)
    case statusMenu
    case notesAndVersion
    case openScene
    case openQC
    case checkCaches
    case reviewPlayblast

    /// The button for a step, from its code (nextsteps.py STEP_CODES).
    static func `for`(_ item: Item, step: NextStep? = nil) -> NextAction? {
        guard let step = step ?? item.nextStep else { return nil }
        if step.isKickback { return .notesAndVersion }
        let action: NextAction? = houdiniAction(item, step)
        // The lite build: nothing that goes through Houdini.
        return Build.hasHoudini || action?.needsHoudini != true ? action : nil
    }

    private static func houdiniAction(_ item: Item, _ step: NextStep) -> NextAction? {
        switch step.kind {
        case "flip_final":
            // A Version row's task, or the task row itself (Ready: QC Final, task still open).
            guard let task = item.taskId ?? (item.entityKind == "Task" ? item.id : nil) else { return nil }
            return .setStatus(type: "Task", id: task, code: "fin", name: "Final", label: "\(item.shortTitle) task")
        case "flip_shading":
            return .setStatus(type: "Task", id: item.id, code: "fin", name: "Final", label: "\(item.shortTitle) · FXShading")
        case "flip_by_hand": return .statusMenu
        default: break
        }
        guard item.linkType == "Shot" else { return nil }
        switch step.kind {
        case "review_playblast": return .reviewPlayblast
        case "start": return .openScene
        case "send_qc", "send_qc_optional", "qc_kickback", "qc_render_failed": return .openQC
        case "publish_caches": return .checkCaches
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .setStatus(_, _, _, let name, _): "Set to \(name)"
        case .statusMenu: "Set Status…"
        case .notesAndVersion: "Open Version with Notes"
        case .openScene: "Open Latest Scene"
        case .openQC: "Submit a QC in Houdini"
        case .checkCaches: "Check Scene Caches"
        case .reviewPlayblast: "Open in slimRV"
        }
    }

    var symbol: String {
        switch self {
        case .setStatus: "checkmark.circle"
        case .statusMenu: "circle.dashed"
        case .notesAndVersion: "play.rectangle"
        case .openScene: "arrow.right.circle"
        case .openQC: "film.stack"
        case .checkCaches: "shippingbox"
        case .reviewPlayblast: "play.circle"
        }
    }

    var needsHoudini: Bool { self == .openScene || self == .openQC || self == .checkCaches || self == .reviewPlayblast }
}

/// What a scene's cachers cover of a shot's tagged caches.
struct CacheCheck: Equatable {
    struct Line: Equatable { let element: String; let node: String? }
    let scene: String
    let lines: [Line]
    /// Cacher nodes whose element isn't among the tags.
    let extra: [String]
    let checked = Date()
}

/// A shot's newest QC render on the farm (Tractor, read through Studio Houdini).
struct QCRender: Equatable {
    let jid: Int
    /// "queued", "rendering", "paused", "error" or "done".
    let status: String
    let done: Int
    let total: Int
    let errors: Int
    let spooled: Date?
    /// As Tractor sent it (UTC ISO): passed on to ShotGrid as is.
    let spooledText: String?
    let stopped: Date?
    /// "scene", "rendering", "publishing", "done" or "error" (qc_renders, Session Tools 56f4df7).
    let phase: String?
    let framesDone: Int
    let framesTotal: Int
    let percent: Double?
    let etaSeconds: Double?
    /// "none" when Publish was off in the QC window, else the publish task's state.
    let publish: String?
    let published: Bool
    /// The pipeline render version the farm published ("v005"), once known, and its
    /// Render id: the QC Queue opens exactly this render in RV.
    let publishedVersion: String?
    let publishedRenderId: Int?
    let errored: [(title: String, log: String?)]

    static func == (a: QCRender, b: QCRender) -> Bool {
        a.jid == b.jid && a.status == b.status && a.phase == b.phase && a.framesDone == b.framesDone
            && a.published == b.published && a.publishedRenderId == b.publishedRenderId
            && a.publishedVersion == b.publishedVersion && a.percent == b.percent && a.etaSeconds == b.etaSeconds
            && a.errored.map(\.title) == b.errored.map(\.title)
    }

    init?(_ row: [String: Any]) {
        guard let jid = row["jid"] as? Int, let status = row["status"] as? String else { return nil }
        func number(_ key: String) -> Double? { (row[key] as? NSNumber)?.doubleValue }
        let iso = ISO8601DateFormatter()
        self.jid = jid
        self.status = status
        done = row["done"] as? Int ?? 0
        total = row["total"] as? Int ?? 0
        errors = row["errors"] as? Int ?? 0
        spooledText = row["spooled"] as? String
        spooled = spooledText.flatMap(iso.date(from:))
        stopped = (row["stopped"] as? String).flatMap(iso.date(from:))
        phase = row["phase"] as? String
        framesDone = Int(number("frames_done") ?? 0)
        framesTotal = Int(number("frames_total") ?? 0)
        percent = number("percent")
        etaSeconds = number("eta_seconds")
        publish = row["publish"] as? String
        published = row["published"] as? Bool ?? false
        publishedVersion = row["published_version"] as? String
        publishedRenderId = (row["published_render_id"] as? NSNumber)?.intValue
        errored = (row["errored"] as? [[String: Any]] ?? []).compactMap { task in
            (task["title"] as? String).map { ($0, task["log_tail"] as? String) }
        }
    }
}

/// The shot's newest QC render Version in ShotGrid since the farm job spooled.
/// One Check QC click's answer from ShotGrid: the QC Version, or none.
struct QCCheck: Equatable {
    let version: QCVersion?
    let at: Date
}

struct QCVersion: Equatable {
    let code: String
    let status: String?
    let statusName: String?
    let created: String?
}

/// Houdini has unsaved changes: asked what to do before opening another scene.
struct UnsavedPrompt: Identifiable {
    let item: Item
    let connection: String
    let file: String
    let then: NextAction?
    var id: String { "\(item.id)/\(file)" }
}

/// Houdini is on another shot than the row: asked before acting.
struct HoudiniMismatch: Identifiable {
    let item: Item
    let action: NextAction
    let connection: String
    let houdiniShot: String
    var id: String { "\(item.id)/\(action.title)" }
}

extension DashboardStore {
    /// Runs a next-step button.
    func perform(_ action: NextAction, on item: Item, connection: String) async {
        Metrics.shared.click("next_step", ["button": action.title, "shot": Metrics.shot(item), "step": item.nextStep?.code ?? ""])
        switch action {
        case .setStatus(let type, let id, let code, let name, let label):
            await setStatus(StatusChange(entityType: type, entityId: id, code: code, name: name, label: label))
        case .statusMenu:
            break  // shown as a status menu, not a plain button
        case .notesAndVersion:
            showDetails = true
            if let type = item.linkType, let id = item.linkId {
                let ref = LinkRef(type: type, id: id, name: item.linkName, thumb: nil)
                mediaFocusCode = (pinnedNote(for: item) ?? item.latestNote)?.version
                openMedia(ref)
            }
        case .openScene:
            await openScene(item, connection: connection)
        case .reviewPlayblast:
            await openPlayblast(item, connection: connection)
        case .openQC:
            guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't touched"); return }
            await openQC(item, connection: connection)
        case .checkCaches:
            guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't touched"); return }
            guard !houdiniBusy else { return }
            // Safety: only act on the shot Houdini is on; otherwise ask first.
            sending.insert("houdini")
            do {
                let current = try await houdiniShotName(connection)
                sending.remove("houdini")
                if !Self.sameShot(current, item.linkName) {
                    houdiniMismatch = HoudiniMismatch(item: item, action: action, connection: connection,
                                                      houdiniShot: current ?? "no shot")
                    return
                }
            } catch {
                sending.remove("houdini")
                notice = Notice(text: "\(Self.houdiniPlace(connection)): \(error.localizedDescription)", isError: true)
                return
            }
            await checkCaches(item, connection: connection)
        }
    }

    /// After "Continue" on the mismatch question: the cache check needs the shot's
    /// scene open, so it opens the latest one first.
    func continueAfterSettingShot(_ mismatch: HoudiniMismatch) async {
        await openScene(mismatch.item, connection: mismatch.connection, then: .checkCaches)
    }

    /// Sets the shot and opens its latest work scene (the studio workspace API).
    /// Unsaved changes in Houdini are backed up first (UI audit, 2026-10-16: 20 of 25
    /// opens stopped to ask, and 8 were clicked again within a minute); nothing is lost
    /// and the version file isn't touched. "refuse" still asks, for callers that want it.
    func openScene(_ item: Item, connection: String, unsaved: String = "backup", then next: NextAction? = nil) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't touched"); return }
        // A shot or an asset, by its ShotGrid id.
        let arguments: [String]
        switch item.linkType {
        case "Shot":
            guard let shotId = item.linkId else { return }
            arguments = ["open", String(shotId), unsaved]
        case "Asset":
            guard let assetId = item.linkId else { return }
            arguments = ["openasset", String(assetId), unsaved]
        default:
            return
        }
        guard !houdiniBusy else { return }
        sending.insert("houdini")
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Opening \(item.shortTitle)'s latest scene in \(place)…", isProgress: true)
        log("houdini: open latest scene on \(connection) for \(item.linkName ?? "") (unsaved: \(unsaved))")
        var opened = false
        do {
            let result = try await runHoudini(connection, arguments) as? [String: Any]
            if let problem = result?["problem"] as? String {
                log("houdini: open \(item.linkName ?? ""): \(problem)")
                notice = Notice(text: problem, isError: true)
            } else if result?["needs"] as? String == "unsaved" {
                unsavedPrompt = UnsavedPrompt(item: item, connection: connection,
                                              file: (result?["file"] as? String).map { ($0 as NSString).lastPathComponent } ?? "the open scene",
                                              then: next)
                notice = nil
            } else {
                let file = (result?["opened"] as? String).map { ($0 as NSString).lastPathComponent } ?? "the latest scene"
                // Session Tools 90f3f53: did the first cook land on $FSTART, or the saved frame?
                log("houdini: opened \(file), first cook at \(result?["first_cook_at"] as? String ?? "?")")
                let warned = result?["load_warnings"] is String ? " (with load warnings)" : ""
                notice = Notice(text: "\(place) opened \(file)\(warned)")
                opened = true
            }
        } catch {
            notice = Notice(text: "Scene not opened: \(error.localizedDescription)", isError: true)
        }
        sending.remove("houdini")
        if opened, next == .checkCaches { await checkCaches(item, connection: connection) }
    }

    func houdiniShotName(_ connection: String) async throws -> String? {
        let context = try await runHoudini(connection, ["context"]) as? [String: Any]
        if context?["available"] as? Bool == false { throw HoudiniFailure(message: "the studio pipeline isn't loaded") }
        let level = context?["level"] as? [String: Any]
        return level?["name"] as? String
    }

    /// "sq010_0140" (pipeline) and "s01_sq010_sh0140" (ShotGrid) are the same shot.
    static func sameShot(_ houdini: String?, _ row: String?) -> Bool {
        guard let houdini, let row, !houdini.isEmpty else { return false }
        return houdini == row || row.hasSuffix("_" + houdini) || houdini.hasSuffix("_" + row)
    }

    /// Opens Launcher's QC window for the row's shot; Houdini's own shot isn't changed.
    func openQC(_ item: Item, connection: String) async {
        guard item.linkType == "Shot", let shotId = item.linkId, !houdiniBusy else { return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Opening QC in \(place)…", isProgress: true)
        log("houdini: open QC on \(connection) for \(item.linkName ?? "")")
        do {
            let result = try await runHoudini(connection, ["qc", String(shotId)]) as? [String: Any]
            let step = (result?["step"] as? String).map { " (\($0))" } ?? ""
            notice = Notice(text: "QC window open in \(place)\(step): submit it there")
        } catch {
            notice = Notice(text: "QC not opened: \(error.localizedDescription)", isError: true)
        }
    }

    /// Asks Tractor (through Houdini) for the shot's newest QC render. Read-only;
    /// only when clicked.
    /// Check QC: is a QC already in ShotGrid for this shot (since the row's version)?
    /// Then the farm, when Houdini is connected. Read-only, on the click.
    func checkQC(_ item: Item, connection: String) async {
        guard item.linkType == "Shot", let shotId = item.linkId, !sending.contains("qc") else { return }
        Metrics.shared.click("check_qc", ["shot": Metrics.shot(item)])
        sending.insert("qc")
        qcChecking = item.id
        defer { sending.remove("qc"); qcChecking = nil }
        notice = Notice(text: "Checking \(item.shortTitle)'s QC in ShotGrid…", isProgress: true)
        // A QC from before the approved version belongs to an earlier round (nextsteps.py).
        let since = item.entityKind == "Version" ? item.created : nil
        var found: QCVersion?
        if Demo.enabled {
            found = nil
        } else {
            do {
                found = try await sg.qcVersion(shotId: shotId, since: since)
            } catch {
                notice = Notice(text: "QC not checked: \(error.localizedDescription)", isError: true)
                return
            }
        }
        qcChecks[item.id] = QCCheck(version: found, at: Date())
        log("qc: check \(item.linkName ?? "") → \(found?.code ?? "none")")
        let shotgrid = found.map { "QC in ShotGrid: " + [$0.code, $0.statusName].compactMap { $0 }.joined(separator: " · ") }
            ?? "No QC in ShotGrid" + (since == nil ? "" : " since this version")
        // The farm too, when Houdini is there: a render on its way to ShotGrid.
        if found == nil, !Demo.enabled, houdiniOffline(connection) == nil {
            await checkQCRender(item, connection: connection)
            if let render = qcRenders[item.id] {
                notice = Notice(text: "\(shotgrid) · farm job \(render.jid): \(render.phase ?? render.status)")
                return
            }
        }
        notice = Notice(text: shotgrid)
    }

    /// The step a Check QC found, when ShotGrid has a QC the list didn't know yet.
    func qcCheckedStep(_ item: Item, _ step: NextStep) -> NextStep? {
        guard let v = qcChecks[item.id]?.version, let created = v.created.flatMap(Self.isoDate) else { return nil }
        if let known = step.qcAt.flatMap(Self.isoDate), created <= known.addingTimeInterval(1) { return nil }
        let detail = [v.code, v.statusName, SectionTable.relativeText(created)].compactMap { $0 }.joined(separator: " · ")
        let name = (v.statusName ?? "").lowercased()
        if v.status == "fin" {
            return NextStep(text: "QC finaled: shot done", tone: "done", detail: detail, checklist: step.checklist, code: "qc_done")
        }
        if name.contains("kick") || name.contains("retake") || name.contains("revis") {
            return NextStep(text: "QC kicked back: fix and resubmit QC", tone: "warning", detail: detail,
                            checklist: step.checklist, code: "qc_kickback")
        }
        return NextStep(text: "QC submitted: awaiting final", tone: "waiting", detail: detail,
                        checklist: step.checklist, code: "qc_waiting")
    }

    func checkQCRender(_ item: Item, connection: String, silent: Bool = false) async {
        guard !Demo.enabled else { if !silent { notice = Notice(text: "Demo mode: Tractor wasn't asked") }; return }
        guard item.linkType == "Shot", let name = item.linkName else { return }
        if !silent {
            guard !houdiniBusy else { return }
            sending.insert("houdini")
            notice = Notice(text: "Asking Tractor about \(item.shortTitle)'s QC render…", isProgress: true)
        }
        defer { if !silent { sending.remove("houdini") } }
        log("houdini: QC render status on \(connection) for \(name)")
        do {
            let result = try await runHoudini(connection, ["qcrenders", name]) as? [String: Any]
            let row = (result?["jobs"] as? [String: Any])?[name] as? [String: Any]
            let render = row.flatMap(QCRender.init)
            let rowIDs = Set(displaySections.flatMap(\.items).filter { $0.linkType == "Shot" && $0.linkId == item.linkId }.map(\.id) + [item.id])
            for rid in rowIDs {
                qcRenders[rid] = render
                qcVersions[rid] = nil
            }
            guard let render else {
                if !silent { notice = Notice(text: "No farm QC render found for \(item.shortTitle)") }
                return
            }
            // Same click: is it in ShotGrid yet? The farm publishes a pipeline render;
            // the ShotGrid Version comes from a separate submission.
            if render.phase == "done", let shotId = item.linkId,
               let ver = try? await sg.qcVersion(shotId: shotId, since: render.spooledText) {
                for rid in rowIDs { qcVersions[rid] = ver }
            }
            if !silent { notice = Notice(text: "QC render job \(render.jid): \(render.phase ?? render.status)") }
        } catch {
            if !silent { notice = Notice(text: "QC render not checked: \(error.localizedDescription)", isError: true) }
        }
    }

    /// The step a checked farm QC render implies, while it's newer than the shot's
    /// newest QC Version in ShotGrid (after that, ShotGrid's own step is the truth).
    /// Only from the artist's Check QC Render click: nothing polls.
    /// Rendered and published on the farm, not in ShotGrid yet: to check in RV, then submit from RV.
    func qcAwaitingSubmit(_ item: Item) -> QCRender? {
        guard let render = qcRenders[item.id], render.phase == "done", render.published, qcVersions[item.id] == nil
        else { return nil }
        if let qcAt = item.nextStep?.qcAt.flatMap(Self.isoDate),
           render.spooled.map({ $0 <= qcAt }) ?? true {
            return nil
        }
        return render
    }

    /// Every one of your shots' newest QC render on the farm (one call), then ShotGrid
    /// for those with a finished job (one query): fills qcRenders and qcVersions, and
    /// returns the queue's ShotGrid column, {code: {code, status, created_at} | null}.
    func checkQCRenders(_ connection: String) async -> [String: Any] {
        notice = Notice(text: "Checking your QC renders on the farm and in ShotGrid…", isProgress: true)
        // Your shots in the lists, by code, with their rows (a shot can be in more than one list).
        var rows: [String: (id: Int, items: [Int])] = [:]
        for row in displaySections.flatMap(\.items) where row.linkType == "Shot" {
            guard let code = row.linkName, let id = row.linkId else { continue }
            rows[code, default: (id, [])].items.append(row.id)
        }
        log("houdini: QC renders, checking \(rows.count) shots")
        guard !rows.isEmpty else { qcRendersChecked = Date(); return [:] }
        var shotgrid: [String: Any] = [:]
        do {
            guard let farm = try await runHoudini(connection, ["qcrenders"] + rows.keys.sorted()) as? [String: Any] else {
                notice = Notice(text: "Couldn't read QC renders from the farm", isError: true)
                return [:]
            }
            let jobs = (farm["jobs"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? [String: Any]).flatMap(QCRender.init) }
            // Prune stale qcRenders for shots we just checked that no longer have a job.
            for (code, shot) in rows where jobs[code] == nil {
                for row in shot.items { qcRenders[row] = nil; qcVersions[row] = nil }
            }
            let done = jobs.filter { $0.value.phase == "done" && $0.value.spooledText != nil }
            var sinceDates: [Int: Date] = [:]
            for (code, job) in done {
                if let id = rows[code]?.id, let text = job.spooledText, let date = DateParsing.timestamp(text) {
                    sinceDates[id] = date
                }
            }
            var sgChecked = true
            var found: [Int: QCVersion] = [:]
            if !sinceDates.isEmpty {
                do {
                    found = try await sg.qcVersions(sinceByShot: sinceDates)
                } catch {
                    sgChecked = false
                    log("houdini: QC ShotGrid check failed: \(error.localizedDescription)")
                    notice = Notice(text: "Farm checked, but ShotGrid QC check failed: \(error.localizedDescription)", isError: true)
                }
            }
            for (code, job) in jobs {
                guard let shot = rows[code] else { continue }
                for row in shot.items { qcRenders[row] = job }
                guard sgChecked else { continue }
                for row in shot.items { qcVersions[row] = nil }
                guard job.phase == "done" else { continue }
                if let version = found[shot.id] {
                    for row in shot.items { qcVersions[row] = version }
                    shotgrid[code] = ["code": version.code, "status": version.status ?? "", "created_at": version.created ?? ""]
                } else if sinceDates[shot.id] != nil {
                    shotgrid[code] = NSNull()  // checked: nothing in ShotGrid since that job spooled
                }
            }
            if sgChecked {
                qcRendersChecked = Date()
            }
        } catch {
            log("houdini: QC renders check failed: \(error.localizedDescription)")
            notice = Notice(text: "QC render check failed: \(error.localizedDescription)", isError: true)
        }
        return shotgrid
    }

    /// Approvals shots done but for submitting the QC (Daniel): rendered and published
    /// on the farm, not in ShotGrid. In cut order. Known after a check.
    func qcToReview(in section: PageSection) -> [Item] {
        var seen = Set<Int>()
        return section.items
            .filter { $0.linkType == "Shot" && Self.directorOrLater.contains($0.status ?? "")
                && qcAwaitingSubmit($0) != nil && seen.insert($0.linkId ?? -1).inserted }
            .sorted { ($0.cutOrder ?? .max, $0.linkName ?? "") < ($1.cutOrder ?? .max, $1.linkName ?? "") }
    }

    /// The director's approval or a later one (nextsteps.py DIRECTOR_OR_LATER): only these
    /// go in the QC playlist (Daniel), not AD/sup/tech approvals with an early QC.
    static let directorOrLater: Set<String> = ["dpr", "epapr", "capr", "apr", "fin"]

    /// Approvals shots whose QC isn't rendered yet ("Send QC render"): not in the playlist.
    func qcToRender(in section: PageSection) -> Int {
        section.items.filter { $0.linkType == "Shot" && shownStep(for: $0)?.code == "send_qc" && qcRenders[$0.id] == nil }.count
    }

    /// One RV playlist on the workstation of every Approvals shot waiting on its QC
    /// submission (checked first). Submitting stays Daniel's, from RV's Studio menu.
    func reviewQCPlaylist(_ section: PageSection, connection: String) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: the workstation wasn't touched"); return }
        guard !houdiniBusy else { return }
        Metrics.shared.click("review_qc_renders")
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let shotgrid = await checkQCRenders(connection)
        let shots = qcToReview(in: section)
        guard !shots.isEmpty else {
            notice = Notice(text: "No QC renders waiting to be submitted")
            return
        }
        log("houdini: QC playlist of \(shots.count): \(shots.compactMap(\.linkName))")
        Metrics.shared.event("qc_playlist", ["shots": shots.count])
        do {
            // RV only, no queue window (Daniel).
            let result = try await callHoudini(connection, "qc_queue_open",
                                               ["shotgrid_ids": shots.compactMap(\.linkId), "shotgrid": shotgrid, "review": true,
                                                "window": false])
            let opened = (result["shots"] as? [String: Any] ?? [:]).values.filter { $0 as? String == "opened" }.count
            switch result["review"] as? String {
            case "opened", "partial":
                // Submit Daily sends only the shot under the playhead; the playlist form
                // sends one entry per shot from one dialog (Session Tools, studio_rv 1.13.0).
                let left = (result["shots"] as? [String: Any] ?? [:]).filter { $0.value as? String != "opened" }.keys.sorted()
                notice = Notice(text: "\(opened) QC render\(opened == 1 ? "" : "s") opening in RV: Studio → Submit Dailies (Playlist)…"
                                + (left.isEmpty ? "" : " · not in it: " + left.map { String($0.split(separator: "_").last ?? Substring($0)) }.joined(separator: ", ")))
            default:
                notice = Notice(text: "RV didn't open the QC renders: \(result["error"] as? String ?? "unknown")", isError: true)
            }
        } catch {
            notice = Notice(text: "QC playlist not opened: \(error.localizedDescription)", isError: true)
        }
    }

    /// Opens the QC Queue window on the workstation (Session Tools), with this shot
    /// selected: review the render in RV and submit it to ShotGrid there. Nothing is
    /// viewed on the Mac and nothing is submitted from here. The queue lists every
    /// recent QC render, so this click checks them all: one farm call for your FX
    /// shots, then one ShotGrid query for those with a finished job.
    func openQCQueue(_ item: Item, connection: String) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: the workstation wasn't touched"); return }
        guard let shotId = item.linkId, !houdiniBusy else { return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let place = Self.houdiniPlace(connection)
        let shotgrid = await checkQCRenders(connection)
        do {
            // {"opened": false when it raised a window already open, "selected": shot, ...}
            // review: the shot's published render opens in RV too (Session Tools 642b951),
            // ready for RV's Studio menu → Submit Daily; submitting stays Daniel's click.
            let result = try await callHoudini(connection, "qc_queue_open",
                                               ["shotgrid_id": shotId, "shotgrid": shotgrid, "review": true, "window": false])
            let render = (result["render"] as? String).map { " \($0)" } ?? ""
            switch result["review"] as? String {
            case "opened":
                notice = Notice(text: "QC render\(render) opening in RV on \(place): submit from RV's Studio menu → Submit Daily")
            case "not_published":
                notice = Notice(text: "The QC render isn't published yet" + ((result["detail"] as? String).map { " (\($0))" } ?? ""))
            case "no_render":
                notice = Notice(text: "No QC render on the farm for \(item.shortTitle)")
            case "failed":
                notice = Notice(text: "RV didn't open: \(result["error"] as? String ?? "unknown")", isError: true)
            default:
                let selected = (result["selected"] as? String).map { " on \($0)" } ?? ""
                notice = Notice(text: "QC Queue open in \(place)\(selected) · \(shotgrid.count) shot\(shotgrid.count == 1 ? "" : "s") checked in ShotGrid")
            }
        } catch {
            notice = Notice(text: "QC Queue not opened: \(error.localizedDescription)", isError: true)
        }
    }

    private static let qcKickbackStatuses: Set<String> = ["revs", "techkb", "dr-ret", "cl-ret", "cbb"]

    func qcRenderStep(_ item: Item, _ step: NextStep) -> NextStep? {
        guard let render = qcRenders[item.id] else { return nil }
        if let qcAt = step.qcAt.flatMap(Self.isoDate), render.spooled.map({ $0 <= qcAt }) ?? true { return nil }
        let job = "Job \(render.jid)"
        // Failed farm tasks go in the checklist; their log tails show on click.
        let failed = render.errored.map { check in
            CheckLine(label: check.title, state: "missing", detail: check.log.map { String($0.suffix(400)) }, kind: "qc")
        }
        let lines = (step.checklist ?? []) + failed
        func next(_ text: String, _ tone: String, _ detail: String?, code: String = "qc_farm") -> NextStep {
            NextStep(text: text, tone: tone, detail: detail, checklist: lines.isEmpty ? nil : lines, code: code)
        }
        switch render.phase ?? render.status {
        case "scene", "queued":
            return next("QC render: building the scene", "waiting", job)
        case "rendering":
            let parts = [render.framesTotal > 0 ? "\(render.framesDone)/\(render.framesTotal) frames" : nil,
                         render.percent.map { String(format: "%.0f%%", $0) },
                         render.etaSeconds.map { "about \(SceneCachesPanel.duration($0)) left" }]
            return next("QC rendering", "waiting", ([job] + parts.compactMap { $0 }).joined(separator: " · "))
        case "publishing":
            return next("QC render: publishing on the farm", "waiting", job)
        case "error":
            return next("QC render failed: \(render.errored.count) task\(render.errored.count == 1 ? "" : "s")", "warning",
                        job + (render.errored.first.map { " · " + $0.title } ?? ""), code: "qc_render_failed")
        case "paused":
            return next("QC render paused on the farm", "blocked", job)
        default:  // done
            if let version = qcVersions[item.id] {
                let detail = [version.code, version.statusName].compactMap { $0 }.joined(separator: " · ")
                if let st = version.status, Self.qcKickbackStatuses.contains(st) {
                    return next("QC kicked back", "warning", detail, code: "qc_kickback")
                }
                return next("QC in ShotGrid", "done", detail)
            }
            if render.publish == "none" {
                return next("QC rendered, not published", "warning", "\(job) · Publish was off in the QC window")
            }
            let publishedVer = render.publishedVersion.map { " (qcrender \($0))" } ?? ""
            // Not automatic: Daniel checks the render in the QC Queue on the workstation, then submits it.
            // Never submitted unseen (Daniel): checked in RV, submitted from RV's Studio menu.
            return next("QC rendered\(publishedVer): check it in RV, then submit from RV", "action",
                        "\(job) · on the farm, not in ShotGrid yet")
        }
    }

    private static func isoDate(_ text: String) -> Date? {
        DateParsing.timestamp(text)
    }

    func checkCaches(_ item: Item, connection: String) async {
        guard !houdiniBusy else { return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Reading caches in \(place)…", isProgress: true)
        do {
            let result = try await runHoudini(connection, ["caches"]) as? [String: Any]
            let nodes = (result?["caches"] as? [[String: Any]] ?? []).compactMap { row -> (path: String, elements: [String])? in
                guard let path = row["path"] as? String else { return nil }
                let elements = (row["elements"] as? [String: Any] ?? [:]).values.compactMap { $0 as? String }
                    .filter { !$0.isEmpty }
                return (path, elements)
            }
            let wanted = Self.expectedCaches(item)
            var used = Set<String>()
            let lines = wanted.map { element -> CacheCheck.Line in
                let match = nodes.first { node in node.elements.contains { $0 == element || $0.contains(element) } }
                if let match { used.insert(match.path) }
                return .init(element: element, node: match?.path)
            }
            let extra = nodes.filter { !used.contains($0.path) }.map { $0.elements.first ?? $0.path }
            cacheChecks[item.id] = CacheCheck(scene: result?["scene"] as? String ?? "", lines: lines, extra: extra)
            let found = lines.filter { $0.node != nil }.count
            notice = Notice(text: "\(found) of \(lines.count) tagged caches have a cacher in the scene")
        } catch {
            notice = Notice(text: "Caches not read: \(error.localizedDescription)", isError: true)
        }
    }

    /// The caches a shot should publish: the checklist's cache lines, else the task's tags.
    static func expectedCaches(_ item: Item) -> [String] {
        let checklist = (item.nextStep?.checklist ?? []).filter { $0.kind == "cache" && $0.state != "extra" }.map(\.label)
        return checklist.isEmpty ? item.tags : checklist
    }
}

/// The card's buttons (UI audit, approved 2026-10-16): one button named for the step,
/// full width, and ⋯ for the rest. At the default panel width the old row of four cut
/// off ("Op…", "Ru…"), and starting a Ready shot took the Run tab, a fold, Set Up
/// Checklist and a circle. While a run or round goes, the row is its progress and Stop.
struct NextStepActions: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    var step: NextStep? = nil
    /// The Details tab: a run started here shows its steps in the Run tab.
    @Binding var tab: DetailsTab
    @AppStorage("houdiniConnection") private var connection = "studio"

    typealias Primary = CardPrimary

    var body: some View {
        let primary = self.primary
        // A question takes the live line's place on the card (RunQuestionView, below this).
        let asking = isRunning && store.questionForYou(item) != nil
        VStack(alignment: .leading, spacing: 4) {
            if !asking { HStack(spacing: 8) {
                if isRunning {
                    runProgress.frame(maxWidth: .infinity, alignment: .leading)
                    Button("Stop", role: .destructive) { stop() }
                        .controlSize(.small)
                        .help("Stops the run after its current edit (a cache being written is told to stop)")
                } else if step?.kind == "flip_by_hand" {
                    StatusPicker(entityType: "Task", entityId: item.id, current: item.status, label: item.shortTitle) {
                        Label("Set Status…", systemImage: "circle.dashed").frame(maxWidth: .infinity)
                    }
                    extras(compact: true)
                } else if let primary {
                    // Open Scene and Check QC beside the step's button (Daniel, 2026-10-29: inline,
                    // not a line under it); round icons when the labels don't fit, and a line
                    // under it only when the step's name wouldn't fit beside even those.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { primaryButton(primary); extras(compact: false).controlSize(.large); more }
                        HStack(spacing: 8) { primaryButton(primary); extras(compact: true); more }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) { primaryButton(primary); more }
                            HStack(spacing: 6) { extras(compact: false); Spacer() }.controlSize(.small)
                        }
                    }
                } else {
                    // Empty in the lite build when there's nothing ShotGrid can do: no blank line.
                    if !waitText.isEmpty {
                        Text(waitText).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 0)
                    }
                    extras(compact: !waitText.isEmpty)  // room for labels when nothing's written
                }
                if !(primary != nil && !isRunning && step?.kind != "flip_by_hand") { more }
            } }
            Color.clear.frame(height: 0)
                .onChange(of: store.primaryRequest) { _, request in
                    guard request != nil, !isRunning, let primary, primary.state == .ready,
                          !(primary.needsHoudini && (store.houdiniBlocked(connection) != nil)) else { return }
                    Metrics.shared.click("card_primary", ["button": primary.title, "step": step?.kind ?? "",
                                                          "shot": Metrics.shot(item), "key": true])
                    Task { await primary.act() }
                }
            if !isRunning, let run = store.shotRuns[item.id], run.state == "failed",
               let failed = run.steps.first(where: { $0.state == "failed" }) {
                Text("Stopped at \(StepRow.name(failed))")
                    .font(Typo.detail).foregroundStyle(.red).lineLimit(2)
                    .help(failed.detail ?? "")
            }
            if let offline, primary?.needsHoudini == true, !isRunning {
                Text(offline).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else if primary?.needsHoudini == true, !isRunning, let busy = busyElsewhere {
                Text("Houdini is busy with \(busy): this waits for it, or offers to stop it")
                    .font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
        }
    }

    private var offline: String? { Demo.enabled ? nil : store.houdiniOffline(connection) }

    private struct Prominence: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View {
            content.glassButton(prominent: on)
        }
    }

    // MARK: What the button does

    /// Another shot's run or round, which holds Houdini ("0470").
    private var busyElsewhere: String? {
        let id = store.shotRuns.first { $0.key != item.id && $0.value.isActive }?.key
            ?? store.revisionRounds.first { $0.key != item.id && $0.value.last?.state == "running" }?.key
        guard let id else { return nil }
        let code = store.displaySections.lazy.flatMap(\.items).first { $0.id == id }?.linkName ?? "another shot"
        return code.split(separator: "_").last.map(String.init) ?? code
    }

    private var isRunning: Bool { store.isRunning(item) }

    /// The step's button (CardPrimary.swift), shared with the selected row.
    private var primary: Primary? {
        store.primaryAction(for: item, step: step, connection: connection, showRun: { tab = .run })
    }

    private func stop() {
        Metrics.shared.click("card_stop", ["shot": Metrics.shot(item)])
        if store.shotRuns[item.id]?.isActive == true {
            Task { await store.cancelRun(item, connection: connection) }
        } else {
            store.stopRevisionRound(item)
        }
    }

    /// What the run or round is doing, with its progress.
    @ViewBuilder private var runProgress: some View {
        if let run = store.shotRuns[item.id], run.isActive {
            let current = run.steps.first { $0.state == "running" || $0.state == "waiting" }
            let percent = current?.progress.flatMap { $0.percent ?? ($0.total > 0 ? Double($0.done) / Double($0.total) * 100 : nil) }
            // In purple, the mockup's colour for something running (amber when it waits on you).
            VStack(alignment: .leading, spacing: 3) {
                Text("● " + (run.question != nil ? "Waiting on you: \(current.map(StepRow.name) ?? "a question")"
                     : (current.map(StepRow.name) ?? "Starting") + (percent.map { " \(Int($0))%" } ?? "")))
                    .font(Typo.detail.weight(.medium)).foregroundStyle(run.question != nil ? Color.orange : .purple).lineLimit(1)
                Group {
                    if let percent { ProgressView(value: percent, total: 100) } else { ProgressView().progressViewStyle(.linear) }
                }
                .tint(run.question != nil ? .orange : .purple)
            }
            .modifier(RunPeekOnHover(id: item.id, place: "card"))
        } else if let round = store.revisionRounds[item.id]?.last, round.state == "running" {
            VStack(alignment: .leading, spacing: 3) {
                Text("● Round \(round.round) · " + (round.summary != nil ? "playblasting" : "Claude working"))
                    .font(Typo.detail.weight(.medium)).foregroundStyle(.purple).lineLimit(1)
                ProgressView().progressViewStyle(.linear).tint(.purple)
            }
            .modifier(RunPeekOnHover(id: item.id, place: "card"))
        }
    }

    private var waitText: String {
        switch step?.kind {
        case "wait_upstream": "Waiting on upstream"
        case "wait_director": "Waiting on the director"
        case "qc_waiting": "QC with review"
        case "in_review", "wait_review", "resubmitted": "With review"
        case "tech_check": "With tech check"
        case "on_hold": "On hold"
        default: step == nil || !Build.hasHoudini ? "" : "Nothing to do here yet"
        }
    }

    @ViewBuilder private var more: some View {
        // The lite build's ⋯ would be empty but for a kickback's version.
        // Not in the lite build: all it would hold there is the step button's own action.
        if item.lookup == nil { moreMenu.houdiniOnly() }
    }

    private func primaryButton(_ primary: Primary) -> some View {
        let off = primary.needsHoudini && (store.houdiniBlocked(connection) != nil)
        return Button {
            Metrics.shared.click("card_primary", ["button": primary.title, "step": step?.kind ?? "",
                                                  "shot": Metrics.shot(item)])
            Task { await primary.act() }
        } label: {
            // ⌘↩ beside the title when there's room (the approved mockup).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    primary.label
                    if primary.state == .ready { Text("⌘↩").font(.caption).opacity(0.65) }
                }
                .fixedSize()
                primary.label.lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .modifier(Prominence(on: primary.prominent))
        .controlSize(.large)
        .disabled(off || primary.state != .ready)
        .help(primary.needsHoudini ? offline ?? primary.help : primary.help)
        .demoTarget("nextAction")
    }

    /// Open Scene (the ⋯ menu's most used item, 15 of a week's 30) and, on Approvals,
    /// Check QC, in the step's row.
    @ViewBuilder private func extras(compact: Bool) -> some View {
        if item.lookup == nil, primary?.title != "Open Latest Scene" {
            OpenSceneButton(item: item, place: "card", compact: compact)
        }
        if checksQC, step?.kind != "flip_by_hand" {
            CheckQCButton(item: item, place: "card", compact: compact)
        }
    }

    /// Approvals steps where a QC may already be in (Daniel: check it by hand).
    static let qcCodes: Set<String> = ["wait_director", "publish_caches", "send_qc", "send_qc_optional",
                                        "qc_waiting", "qc_other", "qc_kickback"]

    private var checksQC: Bool { store.checksQC(item, step) }

    // MARK: ⋯

    private var moreMenu: some View {
        let houdiniOff = store.houdiniBlocked(connection) != nil
        // A round glass button, as the mockup's ⋯.
        return GlassIconMenu(systemImage: "ellipsis") {
            if item.linkType == "Shot" {
                Button("Run Shot…") {
                    more("run_shot")
                    tab = .run
                    if store.shotChecklists[item.id] == nil { Task { await store.readChecklist(item, connection: connection) } }
                }
                SetHoudiniButton(item: item, set: setShot)
                if let playblast = item.playblastKey.flatMap({ store.workPlayblasts[$0] }) {
                    Divider()
                    Button("Open \(playblast.version) in slimRV") { more("open_playblast"); Task { await store.openPlayblast(item, connection: connection) } }
                        .disabled(houdiniOff)
                    Button("Submit \(playblast.version)…") { more("submit_playblast"); Task { await store.submitPlayblast(item, connection: connection) } }
                        .disabled(houdiniOff)
                }
                Divider()
                Button("Submit a QC in Houdini") { more("open_qc"); Task { await store.perform(.openQC, on: item, connection: connection) } }
                    .disabled(houdiniOff)
                if store.qcAwaitingSubmit(item) != nil {
                    Button("Review QC in RV") { more("review_qc"); Task { await store.openQCQueue(item, connection: connection) } }
                        .disabled(houdiniOff)
                }
                if step?.kind == "publish_caches" {
                    Button("Check Scene Caches") { more("check_caches"); Task { await store.perform(.checkCaches, on: item, connection: connection) } }
                        .disabled(houdiniOff)
                }
            }
            if item.linkType == "Asset" {
                SetHoudiniButton(item: item, set: setShot)
            }
            if let rounds = store.revisionRounds[item.id], !rounds.isEmpty {
                Divider()
                Button("Reset Claude Rounds…") { more("reset_rounds"); store.resetRevisionRounds(item) }
                    .disabled(rounds.last?.state == "running")
            }
            if step?.isKickback == true {
                Divider()
                Button("Open Version with Notes") { more("notes_version"); Task { await store.perform(.notesAndVersion, on: item, connection: connection) } }
            }
        }
        .help("More: Run Shot, Set Houdini Shot, the playblast, QC")
    }

    private func more(_ what: String) { Metrics.shared.click("card_more", ["item": what, "shot": Metrics.shot(item)]) }

    private func setShot() {
        more("set_shot_studio")
        Task { await store.setHoudiniShot(item, connection: connection) }
    }
}

struct CacheCheckView: View {
    let check: CacheCheck

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("In \(check.scene.isEmpty ? "the open scene" : check.scene)")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(check.lines, id: \.element) { line in
                Label {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(line.element)
                        Text(line.node ?? "No cacher for this one").font(.caption2).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: line.node == nil ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(line.node == nil ? Color.orange : Color.green)
                }
                .font(.callout)
            }
            if !check.extra.isEmpty {
                Text("Also in the scene, not tagged: \(check.extra.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Above the Approvals list (Daniel): the shots done but for submitting their QC,
/// opened as one RV playlist on the workstation. Each click checks the farm and
/// ShotGrid first; submitting stays Daniel's, from RV's Studio menu.
struct QCReviewBar: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    let section: PageSection

    // Houdini only: nothing in the lite build, wherever it's used.
    var body: some View { content.houdiniOnly() }

    @ViewBuilder private var content: some View {
        let ready = store.qcToReview(in: section)
        let checked = store.qcRendersChecked
        let stepCodes = section.items.map { store.shownStep(for: $0)?.code ?? "" }
        HStack(spacing: 8) {
            Button { Task { await store.reviewQCPlaylist(section, connection: connection) } } label: {
                Label(checked == nil ? "Review QC Renders"
                      : ready.isEmpty ? "Check for QC Renders"
                      : "Review \(ready.count) QC Render\(ready.count == 1 ? "" : "s")",
                      systemImage: "play.rectangle.on.rectangle")
            }
            .glassButton(prominent: !ready.isEmpty)
            .disabled(store.houdiniBlocked(connection) != nil)
            .help(store.houdiniOffline(connection)
                  ?? "Checks your QC renders on the farm and in ShotGrid, then opens every shot here that's rendered but not submitted as one RV playlist on the workstation. Submit them from RV's Studio menu → Submit Dailies (Playlist)…, one dialog for the lot.")
            if checked != nil, !ready.isEmpty {
                Text(ready.compactMap { $0.linkName?.split(separator: "_").last.map(String.init) }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            // Counts that filter the list (click again for all).
            ForEach(DashboardStore.approvalsChips, id: \.id) { chip in
                let count = stepCodes.filter { chip.codes.contains($0) }.count
                if count > 0 || store.approvalsFilter == chip.id {
                    let on = store.approvalsFilter == chip.id
                    Button {
                        store.approvalsFilter = on ? nil : chip.id
                        Metrics.shared.click("approvals_chip", ["chip": chip.id, "on": !on])
                    } label: {
                        FilterChip(text: Self.chipText(chip.id, count), color: Self.chipColor(chip.id), on: on)
                    }
                    .buttonStyle(.plain)
                    .help(on ? "Show every approval again" : "Show just these")
                }
            }
            Spacer()
            if let checked {
                Text("checked \(SectionTable.relativeText(checked))").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    /// The mockup's chip colours: blue to do, its dark yellow with review, grey waiting.
    static func chipColor(_ chip: String) -> Color {
        switch chip {
        case "qc": .accentColor
        case "review": Color(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 1, green: 0.839, blue: 0.039, alpha: 1)     // #ffd60a
                : NSColor(srgbRed: 0.541, green: 0.38, blue: 0, alpha: 1)      // #8a6100
        })
        default: .secondary
        }
    }

    static func chipText(_ chip: String, _ count: Int) -> String {
        switch chip {
        case "qc": "\(count) need\(count == 1 ? "s" : "") a QC render"
        case "review": "\(count) QC with review"
        default: "\(count) waiting on director"
        }
    }
}

/// "1 need a QC render": the mockup's filter chip, a coloured pill with a ring when on.
struct FilterChip: View {
    let text: String
    let color: Color
    let on: Bool
    @State private var hovering = false

    var body: some View {
        Text(text).font(Typo.pill).lineLimit(1)
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 2.5)
            .background(color.opacity(hovering ? 0.2 : 0.13), in: Capsule())
            .overlay { if on { Capsule().strokeBorder(color, lineWidth: 1.5) } }
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}

extension DashboardStore {
    /// Shots past approval where a QC may already be in, or with a farm render checked:
    /// Check QC shows beside their step, in the list and on the card (Daniel, 2026-10-21).
    func checksQC(_ item: Item, _ step: NextStep?) -> Bool {
        item.linkType == "Shot" && item.lookup == nil
            && (qcRenders[item.id] != nil || NextStepActions.qcCodes.contains(step?.kind ?? ""))
    }
}

/// A card button beside the step's button: 30 pt glass like the step button and ⋯, a
/// circle for an icon, a capsule for a label (.large). Smaller, the usual glass button.
private struct CompactGlass: ViewModifier {
    let compact: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    func body(content: Content) -> some View {
        if compact {
            content.buttonStyle(.plain).opacity(enabled ? 1 : 0.4).glass(in: Circle(), interactive: true).fixedSize()
        } else if size == .large {
            content.buttonStyle(.plain).opacity(enabled ? 1 : 0.4).glass(in: Capsule(), interactive: true).fixedSize()
        } else {
            content.glassButton()
        }
    }
}

/// The label inside: 30 pt tall at .large, to sit level with the step's button.
private struct RowHeight: ViewModifier {
    @Environment(\.controlSize) private var size
    func body(content: Content) -> some View {
        if size == .large {
            content.font(.system(size: 13)).padding(.horizontal, 14).frame(height: 30).contentShape(Capsule())
        } else {
            content
        }
    }
}

private extension Image {
    func roundIcon() -> some View {
        font(.system(size: 13, weight: .medium)).frame(width: 30, height: 30).contentShape(Circle())
    }
}

/// Opens your newest work scene for the shot or asset, beside the card's step button.
struct OpenSceneButton: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    let item: Item
    /// "card", for metrics.
    let place: String
    var compact = false

    // Houdini only: nothing in the lite build, wherever it's used.
    var body: some View { content.houdiniOnly() }

    @ViewBuilder private var content: some View {
        let offline = store.houdiniOffline(connection)
        Button {
            Metrics.shared.click("open_scene_button", ["where": place, "shot": Metrics.shot(item)])
            Task { await store.openScene(item, connection: connection) }
        } label: {
            if compact { Image(systemName: "arrow.right.circle").roundIcon() } else { Label("Open Scene", systemImage: "arrow.right.circle").lineLimit(1).modifier(RowHeight()) }
        }
        .modifier(CompactGlass(compact: compact))
        .disabled(store.houdiniBlocked(connection) != nil)
        .help(offline ?? "Opens your newest work scene for this \(item.linkType == "Asset" ? "asset" : "shot") in Houdini, at $FSTART")
    }
}

/// Check QC: asks ShotGrid (then the farm, with Houdini) whether a QC is in. Read-only.
struct CheckQCButton: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    let item: Item
    /// "row" or "card", for metrics.
    let place: String
    var compact = false

    var body: some View {
        let checking = store.sending.contains("qc") && store.qcChecking == item.id
        Button {
            // Where it was clicked (checkQC itself logs "check_qc").
            Metrics.shared.click("check_qc_button", ["where": place, "shot": Metrics.shot(item), "step": item.nextStep?.code ?? ""])
            Task { await store.checkQC(item, connection: connection) }
        } label: {
            if checking {
                HStack(spacing: 4) { ProgressView().controlSize(.mini); if !compact { Text("Checking…") } }
                    .modifier(RowHeight())
            } else if compact {
                Image(systemName: "checkmark.seal").roundIcon()
            } else {
                Label("Check QC", systemImage: "checkmark.seal").lineLimit(1).modifier(RowHeight())
            }
        }
        .modifier(CompactGlass(compact: compact))
        .disabled(store.sending.contains("qc"))
        .help(Build.hasHoudini
              ? "Check QC: asks ShotGrid whether a QC has been submitted for this shot since this version, then the farm when Houdini is connected. Nothing changes."
              : "Check QC: asks ShotGrid whether a QC has been submitted for this shot since this version. Nothing changes.")
    }
}

/// A looked-up shot or asset (not assigned to you): set Houdini to it, or open your
/// latest scene for it. Statuses, replies and runs stay with your own shots.
struct LookupHoudiniActions: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    let item: Item

    // Houdini only: nothing in the lite build, wherever it's used.
    var body: some View { content.houdiniOnly() }

    @ViewBuilder private var content: some View {
        let kind = item.linkType == "Asset" ? "Asset" : "Shot"
        let offline = store.houdiniOffline(connection)
        HStack(spacing: 8) {
            Button {
                Metrics.shared.click("lookup_houdini", ["item": "open_scene", "shot": Metrics.shot(item)])
                Task { await store.openScene(item, connection: connection) }
            } label: {
                Label("Open Scene", systemImage: "arrow.right.circle").frame(maxWidth: .infinity)
            }
            .glassButton()
            .disabled(store.houdiniBlocked(connection) != nil)
            .help(offline ?? "Sets Houdini to this \(kind.lowercased()) and opens your newest work scene for it")
            Button {
                Metrics.shared.click("lookup_houdini", ["item": "set_studio", "shot": Metrics.shot(item)])
                Task { await store.setHoudiniShot(item, connection: connection) }
            } label: {
                Label("Set \(kind)", systemImage: "scope")
            }
            .glassButton()
            .disabled(store.houdiniBlocked(connection) != nil)
            .help(offline ?? "Sets Houdini's \(kind.lowercased()) to this one (no scene is opened)")
        }
        .controlSize(.large)
    }

}

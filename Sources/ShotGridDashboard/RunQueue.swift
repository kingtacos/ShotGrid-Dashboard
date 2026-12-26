import SwiftUI

/// A queued batch job in the Run Shot workflow:
/// 1. `.playblast`: runs `set_shot → open → add_assets → wire → save → playblast`, then moves to `.readyForReview`.
/// 2. Artist clicks "Review N Playblasts in slimRV" and submits only the ones they approve.
/// 3. Submitted playblasts (detected via Tractor daily submits / ShotGrid) auto-transition to `.finish`
///    (`set_shot → open → cache → publish → qc`) and run sequentially.
struct RunJob: Identifiable, Equatable, Codable {
    enum Phase: String, Codable {
        case playblast
        case claude
        case finish

        var label: String {
            switch self {
            case .playblast: "Playblast"
            case .claude: "Claude"
            case .finish: "Cache & QC"
            }
        }
    }

    enum State: String, Codable {
        case queued
        case running
        case waiting
        case readyForReview
        case done
        case failed
        case cancelled

        var isPendingOrActive: Bool {
            self == .queued || self == .running || self == .waiting
        }
    }

    let id: UUID
    var itemId: Int
    let shotId: Int
    let shotCode: String
    var phase: Phase
    var state: State
    var addedAt: Date
    var instructions: String? = nil
    var error: String?

    var shortCode: String {
        shotCode.split(separator: "_").last.map(String.init) ?? shotCode
    }
}

// MARK: - Queue Engine

extension DashboardStore {
    private var runQueueURL: URL { root.appendingPathComponent("cache/run_queue.json") }

    func loadRunQueue() {
        guard !Demo.enabled,
              let data = try? Data(contentsOf: runQueueURL),
              var saved = try? JSONDecoder().decode([RunJob].self, from: data) else { return }
        // Any job that was mid-flight before a relaunch resets to queued (never stuck in running).
        for i in saved.indices where saved[i].state == .running || saved[i].state == .waiting {
            saved[i].state = .queued
        }
        runQueue = saved
        let cutoff = Date().addingTimeInterval(-6 * 3600)
        if queuedPlayblastsReady.contains(where: { $0.addedAt >= cutoff }) {
            startSubmitPolling(connection: DashboardStore.houdiniConnection)
        }
    }

    private func saveRunQueue() {
        guard !Demo.enabled else { return }
        let snapshot = runQueue
        let url = runQueueURL
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    var queuedPlayblastsReady: [RunJob] {
        runQueue.filter { ($0.phase == .playblast || $0.phase == .claude) && $0.state == .readyForReview }
    }

    var activeOrQueuedJobs: [RunJob] {
        runQueue.filter { $0.state.isPendingOrActive }
    }

    var completedOrFailedJobs: [RunJob] {
        runQueue.filter { $0.state == .done || $0.state == .failed || $0.state == .cancelled }
    }

    /// Queue one or more shots for the Playblast phase (or Finish phase).
    func enqueueRunJobs(_ items: [Item], phase: RunJob.Phase = .playblast, connection: String = DashboardStore.houdiniConnection) {
        let shots = items.filter { $0.linkType == "Shot" && $0.linkId != nil && $0.lookup == nil }
        guard !shots.isEmpty else { return }
        var added = 0
        for item in shots {
            guard let shotId = item.linkId else { continue }
            // Don't duplicate a shot already queued, active, or waiting for review.
            if let existing = runQueue.firstIndex(where: {
                $0.shotId == shotId && ($0.state.isPendingOrActive || $0.state == .readyForReview)
            }) {
                // Promoting a readyForReview shot to .finish replaces it in place.
                if runQueue[existing].state == .readyForReview && phase == .finish {
                    runQueue[existing].itemId = item.id
                    runQueue[existing].phase = .finish
                    runQueue[existing].state = .queued
                    runQueue[existing].error = nil
                    added += 1
                }
                continue
            }
            // Remove any stale terminal entry for the same shot so the list stays tidy.
            runQueue.removeAll { $0.shotId == shotId && !$0.state.isPendingOrActive && $0.state != .readyForReview }
            runQueue.append(RunJob(
                id: UUID(),
                itemId: item.id,
                shotId: shotId,
                shotCode: item.linkName ?? item.shortTitle,
                phase: phase,
                state: .queued,
                addedAt: Date(),
                error: nil
            ))
            added += 1
        }
        guard added > 0 else { return }
        saveRunQueue()
        let label = phase == .playblast ? "Playblast" : phase == .claude ? "Claude" : "Cache & QC"
        notice = Notice(text: added == 1 ? "Queued \(shots[0].shortTitle) for \(label)" : "Queued \(added) shots for \(label)")
        Metrics.shared.click("queue_add", ["phase": phase.rawValue, "count": added])
        Task { await advanceRunQueue(connection: connection) }
    }

    /// Queue a shot for a Claude-directed round (works from scratch on Ready shots or as a follow-up tweak).
    func enqueueClaudeJob(_ item: Item, instructions: String?, connection: String = DashboardStore.houdiniConnection) {
        guard item.linkType == "Shot", let shotId = item.linkId, item.lookup == nil else { return }
        let trimmed = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = (trimmed?.isEmpty == false) ? trimmed : nil
        let hasImages = !(revisionDraftImages[item.id] ?? []).isEmpty
        let hasNotes = (item.notes ?? []).contains(where: \.isForMe)
        guard dir != nil || hasImages || hasNotes else {
            notice = Notice(text: "\(item.shortTitle) has no notes: type direction for Claude first", isError: true)
            return
        }
        // Replace any existing non-running entry for this shot (e.g. readyForReview or failed).
        if let existing = runQueue.firstIndex(where: { $0.shotId == shotId && ($0.state == .running || $0.state == .waiting) }) {
            notice = Notice(text: "\(runQueue[existing].shortCode) is already active in the queue", isError: true)
            return
        }
        runQueue.removeAll { $0.shotId == shotId }
        runQueue.append(RunJob(
            id: UUID(),
            itemId: item.id,
            shotId: shotId,
            shotCode: item.linkName ?? item.shortTitle,
            phase: .claude,
            state: .queued,
            addedAt: Date(),
            instructions: dir,
            error: nil
        ))
        saveRunQueue()
        notice = Notice(text: "Queued \(item.shortTitle) for Claude")
        Metrics.shared.click("queue_add", ["phase": "claude", "count": 1])
        Task { await advanceRunQueue(connection: connection) }
    }

    func removeRunJob(_ id: UUID, connection: String = DashboardStore.houdiniConnection) {
        guard let idx = runQueue.firstIndex(where: { $0.id == id }) else { return }
        let job = runQueue.remove(at: idx)
        saveRunQueue()
        if job.state == .running || job.state == .waiting,
           let item = itemForJob(job) {
            if job.phase == .claude {
                stopRevisionRound(item)
            } else {
                Task { await cancelRun(item, connection: connection) }
            }
        }
        if queuedPlayblastsReady.isEmpty { stopSubmitPolling() }
    }

    func retryRunJob(_ id: UUID, connection: String = DashboardStore.houdiniConnection) {
        guard let idx = runQueue.firstIndex(where: { $0.id == id }) else { return }
        if runQueue[idx].state == .readyForReview {
            runQueue[idx].phase = .playblast
        }
        runQueue[idx].state = .queued
        runQueue[idx].error = nil
        saveRunQueue()
        Task { await advanceRunQueue(connection: connection) }
    }

    func clearFinishedRunJobs() {
        runQueue.removeAll { $0.state == .done || $0.state == .failed || $0.state == .cancelled }
        saveRunQueue()
    }

    func clearAllRunJobs(connection: String = DashboardStore.houdiniConnection) {
        let active = runQueue.filter { $0.state == .running || $0.state == .waiting }
        runQueue.removeAll()
        saveRunQueue()
        stopSubmitPolling()
        for job in active {
            if let item = itemForJob(job) {
                if job.phase == .claude {
                    stopRevisionRound(item)
                } else {
                    Task { await cancelRun(item, connection: connection) }
                }
            }
        }
    }

    /// Drains `.queued` jobs sequentially until the queue is empty or paused.
    /// `startRun` awaits `followRun` to completion, so a simple loop runs every job
    /// one after another with zero reentrancy issues.
    func advanceRunQueue(connection: String = DashboardStore.houdiniConnection) async {
        guard !runQueueAdvancing else { return }
        runQueueAdvancing = true
        defer { runQueueAdvancing = false }

        while !runQueue.contains(where: { $0.state == .running || $0.state == .waiting }),
              !shotRuns.values.contains(where: \.isActive),
              !revisionRounds.values.contains(where: { $0.last?.state == "running" }),
              let idx = runQueue.firstIndex(where: { $0.state == .queued }) {
            let job = runQueue[idx]
            guard let item = itemForJob(job) else {
                runQueue[idx].state = .failed
                runQueue[idx].error = "Shot is no longer in your lists"
                saveRunQueue()
                continue
            }

            if let offline = houdiniOffline(connection), !Demo.enabled {
                notice = Notice(text: "Queue paused: \(offline)", isError: true)
                return
            }

            runQueue[idx].itemId = item.id
            runQueue[idx].state = .running
            runQueue[idx].error = nil
            saveRunQueue()

            if job.phase == .claude {
                await startRevisionRound(item, feedback: job.instructions)
                // startRevisionRound runs Claude asynchronously; finishRevisionRound calls syncRunQueueClaude when done.
                if revisionRounds[item.id]?.last?.state == "running" {
                    return
                }
                if let cur = runQueue.firstIndex(where: { $0.id == job.id }),
                   runQueue[cur].state == .running {
                    let roundState = revisionRounds[item.id]?.last?.state
                    if roundState == "stopped" {
                        runQueue[cur].state = .cancelled
                    } else {
                        runQueue[cur].state = .failed
                        runQueue[cur].error = revisionRounds[item.id]?.last?.summary ?? notice?.text ?? "Claude round did not start"
                    }
                    saveRunQueue()
                }
                continue
            }

            // Ensure the shot's checklist is loaded before starting.
            if shotChecklists[item.id] == nil {
                await readChecklist(item, connection: connection)
            }
            guard shotChecklists[item.id] != nil else {
                if let cur = runQueue.firstIndex(where: { $0.id == job.id }) {
                    runQueue[cur].state = .failed
                    runQueue[cur].error = "Could not read shot checklist"
                    saveRunQueue()
                }
                continue
            }

            let steps = job.phase == .playblast ? ShotRun.makeSteps : ShotRun.finishSteps
            let outcome = await startRun(item, connection: connection, only: steps)

            switch outcome {
            case .busy:
                if let cur = runQueue.firstIndex(where: { $0.id == job.id }) {
                    let busyShot = shotRunBusy[item.id]?.shot ?? "other run"
                    runQueue[cur].state = .queued
                    runQueue[cur].error = "Waiting on \(busyShot)"
                    saveRunQueue()
                }
                return
            case .failed(let msg):
                if let cur = runQueue.firstIndex(where: { $0.id == job.id }),
                   runQueue[cur].state == .running {
                    runQueue[cur].state = .failed
                    runQueue[cur].error = msg
                    saveRunQueue()
                }
            case .nothingToDo:
                if let cur = runQueue.firstIndex(where: { $0.id == job.id }),
                   runQueue[cur].state == .running {
                    if runQueue[cur].phase == .playblast {
                        runQueue[cur].state = .readyForReview
                        await loadPlayblasts()
                    } else {
                        runQueue[cur].state = .done
                    }
                    saveRunQueue()
                }
            case .completed:
                // followRun already finalized this job via syncRunQueue.
                break
            }
        }
    }

    /// Called by `ShotRun.followRun` whenever a run updates or finishes.
    func syncRunQueue(itemId: Int, run: ShotRun, connection: String) async {
        guard let idx = runQueue.firstIndex(where: {
            ($0.itemId == itemId || (run.shotgridId != nil && $0.shotId == run.shotgridId))
                && ($0.state == .running || $0.state == .waiting)
        }) else {
            // If a non-queue run just finished, kick off any queued jobs that were waiting on Houdini.
            if !run.isActive { await advanceRunQueue(connection: connection) }
            return
        }
        // For `.claude` jobs, ShotRun only runs internal setup/playblast sub-steps;
        // surface gate questions while active, but let `syncRunQueueClaude` own completion.
        if runQueue[idx].phase == .claude {
            let nextState: RunJob.State = (run.isActive && questionForYou(id: itemId) != nil) ? .waiting : .running
            if runQueue[idx].state != nextState {
                runQueue[idx].state = nextState
                saveRunQueue()
            }
            return
        }
        if run.isActive {
            let nextState: RunJob.State = questionForYou(id: itemId) != nil ? .waiting : .running
            if runQueue[idx].state != nextState {
                runQueue[idx].state = nextState
                saveRunQueue()
            }
            return
        }
        switch run.state {
        case "done":
            if runQueue[idx].phase == .playblast {
                runQueue[idx].state = .readyForReview
                saveRunQueue()
                await loadPlayblasts()
            } else {
                runQueue[idx].state = .done
                saveRunQueue()
            }
        case "cancelled":
            runQueue[idx].state = .cancelled
            saveRunQueue()
        default:
            runQueue[idx].state = .failed
            runQueue[idx].error = run.steps.first(where: { $0.state == "failed" })?.detail ?? "A step failed"
            saveRunQueue()
        }
    }

    /// Called by `Revisions.finishRevisionRound` when a Claude round (and its playblast) finishes.
    func syncRunQueueClaude(itemId: Int, round: RevisionRound, connection: String = DashboardStore.houdiniConnection) async {
        guard let idx = runQueue.firstIndex(where: {
            $0.itemId == itemId && $0.phase == .claude && ($0.state == .running || $0.state == .waiting)
        }) else {
            await advanceRunQueue(connection: connection)
            return
        }
        switch round.state {
        case "done":
            runQueue[idx].state = .readyForReview
            saveRunQueue()
        case "stopped":
            runQueue[idx].state = .cancelled
            saveRunQueue()
        default:
            runQueue[idx].state = .failed
            runQueue[idx].error = round.summary ?? "Claude round \(round.state)"
            saveRunQueue()
        }
        await advanceRunQueue(connection: connection)
    }

    /// Opens every `.readyForReview` playblast as a single slimRV playlist on the workstation,
    /// then watches Tractor/ShotGrid for the ones you submit so they auto-queue for Cache & QC.
    func reviewQueuedPlayblasts(connection: String = DashboardStore.houdiniConnection) async {
        let ready = queuedPlayblastsReady
        guard !ready.isEmpty else { return }
        if Demo.enabled {
            notice = Notice(text: "Demo mode: would open \(ready.count) playblast(s) in slimRV")
            return
        }
        if let offline = houdiniOffline(connection) {
            notice = Notice(text: offline, isError: true)
            return
        }
        notice = Notice(text: "Gathering \(ready.count) playblast\(ready.count == 1 ? "" : "s") for slimRV…", isProgress: true)
        await loadPlayblasts()

        var entries: [[String: Any]] = []
        var openedShotIds: [Int] = []
        for job in ready {
            guard let pb = workPlayblasts[job.shotId] else { continue }
            if let item = itemForJob(job), isSubmitted(pb, for: item) { continue }
            entries.append(["shotgrid_id": job.shotId, "folder": pb.folder, "entity_type": "Shot"])
            openedShotIds.append(job.shotId)
        }
        if entries.isEmpty {
            // Maybe they were already submitted! Check right now.
            await checkSubmittedPlayblasts(connection: connection, silentIfNone: false)
            return
        }
        let title = "Playblast Review (\(entries.count))"
        log("queue: open_playblasts (\(entries.count) shots)")
        Metrics.shared.click("queue_review_rv", ["count": entries.count])
        do {
            _ = try await callHoudini(connection, "open_playblasts", ["entries": entries, "name": title])
            let now = Date()
            for sid in openedShotIds {
                workPlayblasts[sid]?.seen = max(now, workPlayblasts[sid]?.madeAt ?? .distantPast)
            }
            notice = Notice(text: "Opened \(entries.count) playblast\(entries.count == 1 ? "" : "s") in slimRV — submit the ones you approve")
            startSubmitPolling(connection: connection)
        } catch {
            notice = Notice(text: "slimRV didn't open: \(error.localizedDescription)", isError: true)
        }
    }

    /// Checks Tractor / ShotGrid for any `.readyForReview` playblasts that you submitted,
    /// and automatically promotes them to `.finish` (`cache → publish → qc`) in the queue.
    func checkSubmittedPlayblasts(connection: String = DashboardStore.houdiniConnection,
                                  silentIfNone: Bool = false,
                                  reload: Bool = true,
                                  lightweight: Bool = false) async {
        let ready = queuedPlayblastsReady
        guard !ready.isEmpty else { stopSubmitPolling(); return }
        guard !Demo.enabled, houdiniOffline(connection) == nil else { return }
        if reload {
            if lightweight {
                await refreshPlayblastsForShots(ready.map(\.shotId), connection: connection)
            } else {
                await loadPlayblasts()
            }
        }

        var promoted: [String] = []
        for job in ready {
            guard let item = itemForJob(job),
                  let pb = workPlayblasts[job.shotId],
                  isSubmitted(pb, for: item),
                  let idx = runQueue.firstIndex(where: { $0.id == job.id }) else { continue }
            runQueue[idx].phase = .finish
            runQueue[idx].state = .queued
            runQueue[idx].error = nil
            promoted.append(job.shortCode)
        }
        if !promoted.isEmpty {
            saveRunQueue()
            log("queue: promoted submitted shots to Cache & QC: \(promoted.joined(separator: ", "))")
            notice = Notice(text: "Submitted \(promoted.joined(separator: ", ")) → queued for Cache & QC")
            if queuedPlayblastsReady.isEmpty { stopSubmitPolling() }
            await advanceRunQueue(connection: connection)
        } else if !silentIfNone {
            notice = Notice(text: "No new submits detected yet")
        }
    }

    /// Lightweight playblast check for a small set of shot IDs (used by background submit
    /// polling so it never fetches 30 shots of pipeline cache publishes every tick).
    private func refreshPlayblastsForShots(_ shotIds: [Int], connection: String) async {
        let unique = Array(Set(shotIds)).sorted()
        guard !unique.isEmpty, bridge[connection]?.state != nil else { return }
        let asked = unique.map { ["shotgrid_id": $0, "step": "fx"] as [String: Any] }
        do {
            let result = try await callHoudini(connection, "playblasts", ["shots": asked])
            for row in result["shots"] as? [[String: Any]] ?? [] {
                guard let id = (row["shotgrid_id"] as? NSNumber)?.intValue else { continue }
                if let pb = (row["playblast"] as? [String: Any]).flatMap(WorkPlayblast.init) {
                    workPlayblasts[id] = pb
                }
            }
        } catch {
            log("queue: submit poll failed: \(error.localizedDescription)")
        }
    }

    func startSubmitPolling(connection: String) {
        runQueueSubmitPollTask?.cancel()
        runQueueSubmitPollTask = Task { [weak self] in
            // Poll every 60s for up to 30 minutes while shots are awaiting slimRV review,
            // pausing whenever Houdini is actively running a shot or Claude round.
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, !self.queuedPlayblastsReady.isEmpty else { break }
                let busy = self.shotRuns.values.contains(where: \.isActive)
                    || self.revisionRounds.values.contains { $0.last?.state == "running" }
                    || self.runQueue.contains { $0.state == .running || $0.state == .waiting }
                if busy { continue }
                await self.checkSubmittedPlayblasts(connection: connection, silentIfNone: true, reload: true, lightweight: true)
            }
        }
    }

    private func stopSubmitPolling() {
        runQueueSubmitPollTask?.cancel()
        runQueueSubmitPollTask = nil
    }

    func itemForJob(_ job: RunJob) -> Item? {
        let items = displaySections.lazy.flatMap(\.items).filter { $0.lookup == nil }
        return items.first { $0.id == job.itemId }
            ?? items.first { $0.linkId == job.shotId && $0.linkType == "Shot" && $0.entityKind == "Task" }
            ?? items.first { $0.linkId == job.shotId && $0.linkType == "Shot" }
    }
}

// MARK: - Queue Popover UI (opened from ActivityPill)

struct RunQueuePopover: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    @State private var directingJobId: UUID?
    @State private var directionText = ""
    let dismiss: () -> Void

    var body: some View {
        let active = store.activeOrQueuedJobs
        let ready = store.queuedPlayblastsReady
        let finished = store.completedOrFailedJobs

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Run Queue").font(.headline)
                Spacer()
                if !finished.isEmpty {
                    Button("Clear Done") { store.clearFinishedRunJobs() }
                        .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
                Button("Clear All") { store.clearAllRunJobs(connection: connection) }
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
            }

            if !active.isEmpty {
                let isPaused = !active.contains { $0.state == .running || $0.state == .waiting }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Active & Queued").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        if isPaused {
                            Button("Resume Queue") {
                                Task { await store.advanceRunQueue(connection: connection) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(store.houdiniOffline(connection) != nil && !Demo.enabled)
                        }
                    }
                    ForEach(active) { job in
                        jobRow(job)
                    }
                }
            }

            if !ready.isEmpty {
                let allPlayblastsDone = !active.contains { $0.phase == .playblast || $0.phase == .claude }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            Task { await store.reviewQueuedPlayblasts(connection: connection) }
                        } label: {
                            Label("Review \(ready.count) Playblast\(ready.count == 1 ? "" : "s") in slimRV",
                                  systemImage: "play.rectangle.on.rectangle")
                                .frame(maxWidth: .infinity)
                        }
                        .glassButton(prominent: allPlayblastsDone)
                        .disabled(store.houdiniOffline(connection) != nil && !Demo.enabled)

                        Button {
                            Task { await store.checkSubmittedPlayblasts(connection: connection, silentIfNone: false) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .glassButton()
                        .help("Check Tractor & ShotGrid for submitted playblasts now")
                    }
                    Text(allPlayblastsDone
                         ? "Submit the ones you approve in slimRV — submitted shots auto-queue for Cache & QC."
                         : "Still playblasting the rest of the queue — you can wait for all of them or review these now.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(ready) { job in
                        jobRow(job)
                    }
                }
                .padding(10)
                .background(Color.accentColor.opacity(allPlayblastsDone ? 0.08 : 0.04),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !finished.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Completed").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(finished) { job in
                        jobRow(job)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    @ViewBuilder
    private func jobRow(_ job: RunJob) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                stateIcon(job)
                let targetId = store.itemForJob(job)?.id ?? job.itemId
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(job.shortCode).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text(job.phase.label)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background((job.phase == .claude ? Color.purple : Color.primary).opacity(0.1), in: Capsule())
                            .foregroundStyle(job.phase == .claude ? Color.purple : .secondary)
                    }
                    if let detail = statusLine(job, targetId: targetId) {
                        Text(detail).font(.caption2).foregroundStyle(job.state == .failed ? .red : .secondary).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    ActivityPill.go(to: targetId, store: store)
                    dismiss()
                }
                Spacer(minLength: 4)
                if job.state == .waiting {
                    Button("Answer") {
                        ActivityPill.go(to: targetId, store: store)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent).controlSize(.mini).tint(.orange)
                } else if job.state == .readyForReview || job.state == .failed {
                    Button {
                        if directingJobId == job.id {
                            directingJobId = nil
                        } else {
                            directionText = job.instructions ?? ""
                            directingJobId = job.id
                        }
                    } label: {
                        Image(systemName: "sparkles").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Queue a Claude-directed pass on this shot")
                    Button {
                        store.retryRunJob(job.id, connection: connection)
                    } label: {
                        Image(systemName: "arrow.counterclockwise").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help(job.state == .failed ? "Retry \(job.phase.label)" : "Re-queue Playblast")
                }
                Button {
                    store.removeRunJob(job.id, connection: connection)
                } label: {
                    Image(systemName: "xmark").font(.caption2).foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .help("Remove from queue")
            }
            if directingJobId == job.id, let item = store.itemForJob(job) {
                HStack(spacing: 6) {
                    TextField("Direction for Claude…", text: $directionText)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit {
                            let words = directionText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !words.isEmpty else { return }
                            directingJobId = nil
                            directionText = ""
                            store.enqueueClaudeJob(item, instructions: words, connection: connection)
                        }
                    Button("Queue") {
                        let words = directionText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !words.isEmpty else { return }
                        directingJobId = nil
                        directionText = ""
                        store.enqueueClaudeJob(item, instructions: words, connection: connection)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.borderedProminent)
                    .disabled(directionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.leading, 22)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func stateIcon(_ job: RunJob) -> some View {
        switch job.state {
        case .running:
            ProgressView().controlSize(.mini).frame(width: 14, height: 14)
        case .waiting:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).frame(width: 14)
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary).frame(width: 14)
        case .readyForReview:
            Image(systemName: "play.rectangle.fill").foregroundStyle(Color.accentColor).frame(width: 14)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 14)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).frame(width: 14)
        case .cancelled:
            Image(systemName: "stop.circle").foregroundStyle(.secondary).frame(width: 14)
        }
    }

    private func statusLine(_ job: RunJob, targetId: Int) -> String? {
        switch job.state {
        case .running:
            return ActivityPill.live(targetId, store)?.text ?? "Running…"
        case .waiting:
            return store.questionForYou(id: targetId).map { "Needs you: \(RunQuestionView.title($0.kind))" } ?? "Waiting for your answer"
        case .queued:
            return job.error ?? job.instructions ?? "Queued"
        case .readyForReview:
            if let pb = store.workPlayblasts[job.shotId] {
                return "\(pb.version) · \(pb.isSeen ? "opened in slimRV" : "ready to review")"
            }
            return "Ready to review in slimRV"
        case .done:
            return "Cached, published & sent for QC"
        case .failed:
            return job.error ?? "Failed"
        case .cancelled:
            return "Cancelled"
        }
    }
}

import SwiftUI

/// In the toolbar (UI audit, approved 2026-10-16): what's running and where, from any
/// list. The grey status-line text was the only sign of a run, and runs take 1-8 minutes
/// while you work on other shots. Amber when a run waits on you; click it to go to the
/// shot's Run tab; Stop on the right. Idle, it's only the Houdini light, so the toolbar
/// (and its search field) keeps its room until something runs.
struct ActivityPill: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    /// A click's dip, so it shows it was taken: a week's metrics had 7 of 13 clicks
    /// repeated within a second (the list it opens can take a moment to draw).
    @State private var tapped = false
    @State private var queueOpen = false

    // Houdini only: nothing in the lite build, wherever it's used.
    var body: some View { content.houdiniOnly() }

    @ViewBuilder private var content: some View {
        // Ticks every second only while something runs (the round's elapsed time).
        TimelineView(.periodic(from: .now, by: store.somethingRunning ? 1 : 60)) { _ in
            let now = Self.activity(store, connection: connection)
            let queuedExtra = store.runQueue.filter { $0.state == .queued }.count
            let readyCount = store.queuedPlayblastsReady.count
            let hasQueue = !store.runQueue.isEmpty
            // The mockup's pill: a 30 pt glass capsule, the dot, the words (the shot's
            // number in bold), a small bar while a run goes, and its one action.
            HStack(spacing: 8) {
                Circle().fill(now.color).frame(width: 8, height: 8)
                // "0470 · Round 9 · Claude 0:06"; "0470 needs you · which camera".
                ((now.lead.map { Text($0).fontWeight(.semibold) + Text(now.needsYou ? " " : " · ") } ?? Text("")) + Text(now.text))
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 230, alignment: .leading)
                if let progress = now.progress {
                    Capsule().fill(Color.primary.opacity(0.14)).frame(width: 54, height: 4)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.accentColor).frame(width: 54 * min(max(progress, 0), 1), height: 4)
                        }
                }
                if queuedExtra > 0 {
                    Text("+\(queuedExtra)")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if readyCount > 0 && now.id != nil {
                    Text("· \(readyCount) ready")
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                }
                if let action = now.action {
                    Button(action) {
                        if now.stoppable, let id = now.id { stop(id) } else { Task { await store.checkBridge(connection) } }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(Color.primary.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
                    .help(now.stoppable ? "Stops it after the current edit" : "Checks the connection again")
                }
            }
            .padding(.leading, 11).padding(.trailing, now.action == nil ? 11 : 6)
            .frame(height: 30)
            .fixedSize()
            .glass(in: Capsule(), interactive: true)
            .scaleEffect(tapped ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: tapped)
            .overlay {
                if now.needsYou {
                    Capsule().strokeBorder(Color.orange.opacity(0.6), lineWidth: 1)
                } else if now.reviewReady {
                    Capsule().strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
            .onTapGesture {
                tapped = true
                Task { try? await Task.sleep(for: .milliseconds(140)); tapped = false }
                if hasQueue {
                    queueOpen.toggle()
                } else if let id = now.id {
                    Self.go(to: id, store: store)
                } else {
                    Task { await store.checkBridge(connection) }
                }
            }
            .popover(isPresented: $queueOpen, arrowEdge: .bottom) {
                RunQueuePopover(dismiss: { queueOpen = false })
                    .environment(store)
            }
            .help(hasQueue ? "Click to open Run Queue" : now.help)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
        }
        .demoTarget("activity")
    }

    struct Activity {
        var id: Int?
        /// The shot's number, in bold before the words ("0470 · Round 9 · Claude 0:06").
        var lead: String? = nil
        var text: String
        /// The pill's one button: Stop for a run or round, Check again when offline.
        var action: String? = nil
        var needsYou = false
        var reviewReady = false
        var color: Color
        var tint: Color? = nil
        var progress: Double? = nil
        var stoppable = false
        var offline = false
        var help: String
    }

    /// What's going on one shot, without its name: a question for you, a run's step,
    /// a round; nil when nothing is. The row and the card show it too (the mockup's
    /// purple line), so they never disagree with the pill.
    static func live(_ id: Int, _ store: DashboardStore) -> Activity? {
        if let run = store.shotRuns[id], run.isActive {
            if let question = store.questionForYou(id: id) {
                return Activity(id: id, text: "needs you · \(RunQuestionView.title(question.kind))",
                                needsYou: true, color: .orange, tint: .orange.opacity(0.25),
                                help: "The run on \(run.shot ?? "the shot") is waiting for your answer. Click to go to it.")
            }
            let planned = run.steps.filter { $0.reason != "not_requested" && $0.id != "submit_playblast" }
            let at = planned.firstIndex { $0.state == "running" || $0.state == "waiting" }
                ?? min(max(planned.count - 1, 0), planned.filter { !["pending", "todo"].contains($0.state) }.count)
            let step = planned.indices.contains(at) ? planned[at] : nil
            let percent = step?.progress.flatMap { $0.percent ?? ($0.total > 0 ? Double($0.done) / Double($0.total) * 100 : nil) }
            return Activity(id: id, text: (step.map(StepRow.name) ?? "Running") + (percent.map { " \(Int($0))%" } ?? ""),
                            action: "Stop", color: .purple, progress: planned.isEmpty ? nil : (Double(at) + (percent ?? 0) / 100) / Double(planned.count),
                            stoppable: true,
                            help: "Run on \(run.shot ?? "the shot"): step \(at + 1) of \(planned.count). Click to go to it.")
        }
        if let round = store.revisionRounds[id]?.last, round.state == "running" {
            let elapsed = Int(Date().timeIntervalSince(round.started))
            let what = round.summary != nil ? "playblasting" : "Claude \(elapsed / 60):" + String(format: "%02d", elapsed % 60)
            return Activity(id: id, text: "Round \(round.round) · \(what)", action: "Stop", color: .purple,
                            stoppable: true, help: "Revision round \(round.round). Click to go to it.")
        }
        return nil
    }

    /// What the pill says: a run waiting on you first, then a run or round going,
    /// then Houdini offline, then the idle light.
    static func activity(_ store: DashboardStore, connection: String) -> Activity {
        let waiting = store.shotRuns.first { $0.value.isActive && store.questionForYou(id: $0.key) != nil }?.key
        let running = store.shotRuns.first { $0.value.isActive }?.key
        let round = store.revisionRounds.first { $0.value.last?.state == "running" }?.key
        if let id = waiting ?? running ?? round, var now = live(id, store) {
            now.lead = shot(id, store.shotRuns[id]?.shot, store)
            return now
        }
        if let offline = store.houdiniOffline(connection), !Demo.enabled {
            return Activity(text: "\(DashboardStore.houdiniPlace(connection)) offline", action: "Check again", color: .red, offline: true,
                            help: "\(DashboardStore.houdiniPlace(connection)): " + offline + ".")
        }
        let ready = store.queuedPlayblastsReady.count
        let queued = store.runQueue.filter { $0.state == .queued }.count
        if ready > 0 && queued == 0 {
            return Activity(text: "Review \(ready) playblast\(ready == 1 ? "" : "s")", reviewReady: true, color: .accentColor,
                            help: "\(ready) playblast\(ready == 1 ? "" : "s") ready to review in slimRV. Click to open Run Queue.")
        }
        if queued > 0 {
            return Activity(text: "Queue paused · \(queued) waiting", color: .secondary,
                            help: "\(queued) queued job\(queued == 1 ? "" : "s") paused. Click to open Run Queue and resume.")
        }
        return Activity(text: "\(DashboardStore.houdiniPlace(connection)) · idle", color: .green,
                        help: "\(DashboardStore.houdiniPlace(connection)): nothing running. Runs and Claude rounds show here. Click to check the connection.")
    }

    private func stop(_ id: Int) {
        guard let item = store.displaySections.lazy.flatMap(\.items).first(where: { $0.id == id }) else { return }
        Metrics.shared.click("pill_stop", ["shot": Metrics.shot(item)])
        if store.revisionRounds[id]?.last?.state == "running" {
            store.stopRevisionRound(item)
        } else if store.shotRuns[id]?.isActive == true {
            Task { await store.cancelRun(item, connection: connection) }
        }
    }

    /// The shot's row, on its Run tab.
    static func go(to id: Int, store: DashboardStore) {
        guard let section = store.displaySections.first(where: { $0.items.contains { $0.id == id } }),
              let item = section.items.first(where: { $0.id == id }) else { return }
        Metrics.shared.click("pill_go", ["shot": Metrics.shot(item)])
        DetailsTab.show(.run)
        store.reveal(item, in: section.id)
    }

    /// "0550" from the row (or the run's shot name).
    private static func shot(_ id: Int, _ name: String?, _ store: DashboardStore) -> String {
        let full = store.displaySections.lazy.flatMap(\.items).first { $0.id == id }?.linkName ?? name ?? "shot"
        return full.split(separator: "_").last.map(String.init) ?? full
    }
}

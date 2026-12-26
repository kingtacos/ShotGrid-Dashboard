import SwiftUI

/// The step's own button (UI audit, approved 2026-10-16): named for what it does, on the
/// Details card and, on the selected row, in the list itself.
struct CardPrimary {
    let title: String
    let symbol: String
    var needsHoudini = true
    var prominent = true
    let help: String
    let act: () async -> Void
    /// Sending (a spinner, not pressable) or done (a tick, not pressable), so a click
    /// shows it was taken (Daniel, 2026-10-29: Set to Final gave no signal).
    var state: State = .ready

    enum State { case ready, working, done }

    /// The button's label: a spinner while it works, else its symbol.
    @ViewBuilder var label: some View {
        if state == .working {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(title) }
        } else {
            Label(title, systemImage: symbol)
        }
    }
}

extension DashboardStore {
    /// A run or Claude round is going on this shot.
    func isRunning(_ item: Item) -> Bool {
        shotRuns[item.id]?.isActive == true || revisionRounds[item.id]?.last?.state == "running"
    }

    /// What the step's button does; nil when there's nothing to press (with review,
    /// waiting on upstream, a lookup). `showRun` opens the Run tab, where a run's steps show.
    func primaryAction(for item: Item, step: NextStep?, connection: String,
                       showRun: @escaping () -> Void) -> CardPrimary? {
        guard item.lookup == nil else { return nil }
        // The lite build drops any button that goes through Houdini, for ShotGrid's own.
        let full = stepPrimary(for: item, step: step, connection: connection, showRun: showRun)
        let shown = Build.hasHoudini || full?.needsHoudini == false ? full : shotgridPrimary(for: item, step: step, connection: connection)
        guard var primary = shown else { return nil }
        // A run that stopped on a failed step: the same button goes on from there (the
        // half re-checks and does what's left), named for where it failed.
        if let run = shotRuns[item.id], run.state == "failed", !revisionWork(item, step),
           ["Run to Playblast", "Publish and Send QC", "Send QC Render", "Send QC Render Early"].contains(primary.title),
           let failed = run.steps.first(where: { $0.state == "failed" }) {
            primary = CardPrimary(title: "Retry from \(StepRow.name(failed))", symbol: "arrow.clockwise",
                                  help: "The run stopped at \(StepRow.name(failed)). This checks the shot again and goes on from there.",
                                  act: primary.act)
        }
        return primary
    }

    private func stepPrimary(for item: Item, step: NextStep?, connection: String,
                             showRun: @escaping () -> Void) -> CardPrimary? {
        let kind = step?.kind
        if revisionWork(item, step) { return roundPrimary(item, connection: connection, showRun: showRun) }
        switch kind ?? "" {
        case "review_playblast":
            let playblast = item.playblastKey.flatMap { workPlayblasts[$0] }
            let version = playblast?.version ?? "the playblast"
            if playblast?.isSeen == true {
                return CardPrimary(title: "Submit \(version)…", symbol: "paperplane",
                                   help: "Opens Submit Daily in Houdini for this playblast; you submit there (or from slimRV's Studio menu)",
                                   act: { await self.submitPlayblast(item, connection: connection) })
            }
            return CardPrimary(title: "Open \(version) in slimRV", symbol: "play.fill",
                               help: "Opens this playblast in slimRV on the workstation (and marks it seen)",
                               act: { await self.openPlayblast(item, connection: connection) })
        case "start" where item.linkType == "Asset":
            // Assets have no Run Shot: their step is the latest scene.
            return CardPrimary(title: "Open Latest Scene", symbol: "arrow.right.circle",
                               help: "Sets Houdini to this asset and opens your latest work scene for it",
                               act: { await self.openScene(item, connection: connection) })
        case "start":
            return CardPrimary(title: "Run to Playblast", symbol: "play.circle",
                               help: "Sets the shot, opens or builds the scene, adds the tagged rigs, Save++ and playblasts. It stops there for your review; the steps show in the Run tab.",
                               act: { await self.runHalf(item, ShotRun.makeSteps, connection: connection, showRun: showRun) })
        case "publish_caches":
            return CardPrimary(title: "Publish and Send QC", symbol: "film.stack",
                               help: "Writes what's left of the caches, publishes them (your click is the yes) and sends the QC render. The steps show in the Run tab.",
                               act: { await self.runHalf(item, ShotRun.finishSteps, connection: connection, showRun: showRun) })
        case "send_qc", "send_qc_optional":
            // The caches are published (ShotGrid says so, and that's what was approved):
            // only the QC goes (Daniel, 1370: it ran the whole shot instead).
            return CardPrimary(title: kind == "send_qc_optional" ? "Send QC Render Early" : "Send QC Render", symbol: "film.stack",
                               prominent: kind != "send_qc_optional",
                               help: "Submits the QC render from Launcher's QC window (its defaults) and waits for the farm job. The caches are already published; nothing else runs.",
                               act: { await self.runHalf(item, ["qc"], connection: connection, showRun: showRun) })
        case "qc_farm" where qcAwaitingSubmit(item) != nil:
            return CardPrimary(title: "Review QC in RV", symbol: "play.rectangle",
                               help: "Opens this shot's QC render in RV on the workstation. Submit from RV's Studio menu → Submit Daily.",
                               act: { await self.openQCQueue(item, connection: connection) })
        case "qc_kickback", "qc_render_failed":
            return CardPrimary(title: "Submit a QC in Houdini", symbol: "film.stack",
                               help: "Opens Launcher's QC window in Houdini for this shot, without changing Houdini's shot. You submit it there.",
                               act: { await self.perform(.openQC, on: item, connection: connection) })
        default:
            break
        }
        return shotgridPrimary(for: item, step: step, connection: connection)
    }

    /// Buttons that only touch ShotGrid: a status to set, the version with its notes.
    private func shotgridPrimary(for item: Item, step: NextStep?, connection: String) -> CardPrimary? {
        if let action = NextAction.for(item, step: step), case .setStatus(let type, let id, let code, let name, _) = action {
            let key = "\(type)/\(id)"
            if statusOverrides[key]?.code == code {
                return CardPrimary(title: "\(type) is \(name)", symbol: "checkmark.circle.fill", needsHoudini: false,
                                   prominent: false, help: "Set to \(name) in ShotGrid. The list catches up on its next refresh.",
                                   act: {}, state: .done)
            }
            let sending = self.sending.contains("status:\(key)")
            return CardPrimary(title: sending ? "Setting to \(name)…" : action.title, symbol: action.symbol, needsHoudini: false,
                               help: action.title, act: { await self.perform(action, on: item, connection: connection) },
                               state: sending ? .working : .ready)
        }
        if step?.isKickback == true {
            return CardPrimary(title: "Open Version with Notes", symbol: "play.rectangle", needsHoudini: false,
                               help: "Plays the version the latest note is on, with the notes in the Details panel",
                               act: { await self.perform(.notesAndVersion, on: item, connection: connection) })
        }
        return nil
    }

    /// Where a Revisions shot's round stands, for the row and the card ("Round 2 ready
    /// to review · v007", as the mockup's detail line); nil for other shots.
    func roundLine(_ item: Item, step: NextStep? = nil) -> String? {
        guard Build.hasHoudini, revisionWork(item, step ?? shownStep(for: item)) else { return nil }
        guard let last = revisionRounds[item.id]?.last else { return "No Claude round yet" }
        let version = last.sceneOut.map(RevisionPanel.version)
        let seen = item.playblastKey.flatMap { workPlayblasts[$0]?.seen }.map { $0 >= (last.finished ?? .distantPast) } ?? false
        let state = switch last.state {
        case "done", "partial": seen ? "seen in slimRV" : "ready to review"
        case "running": "Claude working"
        default: last.state
        }
        return "Round \(last.round) \(state)" + (version.map { " · \($0)" } ?? "")
    }

    /// A Revisions shot's work is the Claude round (in the Revisions list, or kicked back with rounds).
    func revisionWork(_ item: Item, _ step: NextStep?) -> Bool {
        guard item.linkType == "Shot" || item.linkType == "Asset" else { return false }
        let listed = revisionsItemIDs.contains(item.id)
        return listed || (step?.isKickback == true && revisionRounds[item.id] != nil)
    }

    /// The round: start it, then its playblast to open, then to submit once you've seen it.
    private func roundPrimary(_ item: Item, connection: String, showRun: @escaping () -> Void) -> CardPrimary {
        let last = revisionRounds[item.id]?.last
        if let key = item.playblastKey, let playblast = workPlayblasts[key],
           !isSubmitted(playblast, for: item), !isDismissed(playblast) {
            let version = playblast.version.isEmpty ? (last?.sceneOut.map(RevisionPanel.version) ?? "the playblast") : playblast.version
            if playblast.isSeen {
                return CardPrimary(title: "Submit \(version)…", symbol: "paperplane",
                                   help: "Opens Submit Daily in Houdini for this playblast. Not right yet? Say what's off in the Run tab for another round.",
                                   act: { await self.submitPlayblast(item, connection: connection) })
            }
            return CardPrimary(title: "Open \(version) in slimRV", symbol: "play.fill",
                               help: "Opens \(version) in slimRV on the workstation (and marks it seen)",
                               act: { await self.openPlayblast(item, connection: connection) })
        }
        let again = last.map { ["failed", "stopped", "partial"].contains($0.state) } ?? false
        return CardPrimary(title: again ? "Try the Round Again" : "Work Notes with Claude", symbol: "sparkles",
                           help: "Claude works the notes on a new version, then the dashboard playblasts it. It never publishes or submits. Add instructions or screenshots in the Run tab first if you like.",
                           act: {
                               showRun()
                               // What's typed in the Run tab goes with it; a retry reuses the
                               // request the failed round had (Run tab redesign, 2026-10-27).
                               let typed = self.revisionDraftText[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                               self.revisionDraftText[item.id] = nil
                               await self.startRevisionRound(item, feedback: typed.isEmpty ? (again ? last?.instructions : nil) : typed)
                           })
    }

    /// One half of Run Shot (its own Run): the checklist is read first when it hasn't been.
    private func runHalf(_ item: Item, _ steps: [String], connection: String, showRun: () -> Void) async {
        // One click, one run: a double click started 1370's twice in a second.
        guard !runStarting.contains(item.id) else { return }
        runStarting.insert(item.id)
        defer { runStarting.remove(item.id) }
        showRun()
        if shotChecklists[item.id] == nil { await readChecklist(item, connection: connection) }
        await startRun(item, connection: connection, only: steps)
    }
}

/// The Next Step cell: the step and its detail; on the selected row the step is its
/// button, so routine steps don't need the Details panel (the approved mockup).
struct RowStepCell: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"
    let item: Item?
    let selected: Bool

    var body: some View {
        let step = item.flatMap(store.shownStep)
        // Approvals: Check QC beside the step, on every row it applies to (Daniel, 2026-10-21).
        if let item, store.checksQC(item, step) {
            HStack(alignment: .center, spacing: 6) {
                stepContent(step)
                Spacer(minLength: 4)
                CheckQCButton(item: item, place: "row").controlSize(.small)
            }
        } else {
            stepContent(step)
        }
    }

    @ViewBuilder private func stepContent(_ step: NextStep?) -> some View {
        // While something runs on the shot its detail line is the live one (the mockup).
        let live = item.flatMap { ActivityPill.live($0.id, store) }
        let round = item.flatMap { store.roundLine($0, step: step) }
        if selected, let item, !store.isRunning(item),
           let primary = store.primaryAction(for: item, step: step, connection: connection,
                                             showRun: { DetailsTab.show(.run) }) {
            let off = primary.needsHoudini && store.houdiniBlocked(connection) != nil
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    Metrics.shared.click("row_primary", ["button": primary.title, "step": step?.kind ?? "", "shot": Metrics.shot(item)])
                    Task { await primary.act() }
                } label: {
                    primary.label.lineLimit(1)
                }
                .glassButton(prominent: primary.prominent)
                .controlSize(.small)
                .disabled(off || primary.state != .ready)
                .help(primary.help)
                if let live {
                    LiveLine(activity: live)
                } else if let detail = round ?? step?.detail {
                    Text(detail).font(Typo.detail).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        } else {
            NextStepCell(step: step, inRow: true, detailOverride: round, live: live)
        }
    }
}

/// "● Round 9 · Claude 0:06 ▬": a run or round going on the shot, in purple; amber
/// when it waits on you (the mockup's live line under the step).
struct LiveLine: View {
    let activity: ActivityPill.Activity

    var body: some View {
        HStack(spacing: 6) {
            Text("● " + activity.text).lineLimit(1)
            if let progress = activity.progress {
                Capsule().fill(Color.primary.opacity(0.12)).frame(width: 46, height: 3)
                    .overlay(alignment: .leading) {
                        Capsule().fill(activity.color).frame(width: 46 * min(max(progress, 0), 1), height: 3)
                    }
            }
        }
        .font(Typo.detail.weight(.medium))
        .foregroundStyle(activity.color)
        .modifier(RunPeekOnHover(id: activity.id, place: "row"))
    }
}

/// Hovering a run's or round's progress shows its checklist in a popover (Daniel,
/// 2026-10-27); it stays while the pointer is on the bar or on the popover itself.
struct RunPeekOnHover: ViewModifier {
    @Environment(DashboardStore.self) private var store
    let id: Int?
    let place: String
    @State private var overBar = false
    @State private var overPeek = false
    @State private var shown = false

    func body(content: Content) -> some View {
        // Test stills can't catch a popover (its own window): "peek" draws it under the bar.
        if Demo.test?.contains("peek") == true, place == "card", let id {
            VStack(alignment: .leading, spacing: 6) {
                content
                RunPeek(store: store, id: id).background(PanelStyle.card).border(Color.primary.opacity(0.15))
            }
        } else {
            hovering(content)
        }
    }

    private func hovering(_ content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { overBar = $0; settle() }
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                if let id {
                    RunPeek(store: store, id: id)
                        .onHover { overPeek = $0; settle() }
                }
            }
    }

    /// Opens after a short rest on the bar, closes a moment after the pointer leaves both.
    private func settle() {
        guard id != nil else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(overBar || overPeek ? 300 : 250))
            let want = overBar || overPeek
            guard want != shown else { return }
            shown = want
            if want { Metrics.shared.event("run_peek", ["place": place]) }
        }
    }
}

/// The checklist behind a progress bar: a run's steps by stage with the one it's on, or
/// a round's three phases with what Claude is doing (or thinking) now.
struct RunPeek: View {
    let store: DashboardStore
    let id: Int

    var body: some View {
        let item = store.displaySections.lazy.flatMap(\.items).first { $0.id == id }
        let round = store.revisionRounds[id]?.last.flatMap { $0.state == "running" ? $0 : nil }
        let run = ShotRun.display(store.shotChecklists[id], store.shotRuns[id])
        VStack(alignment: .leading, spacing: 8) {
            Text(item?.linkName ?? item?.title ?? "Run").font(.callout.weight(.semibold))
            if let round {
                roundPeek(round)
            }
            if let run, round == nil || store.shotRuns[id]?.isActive == true {
                if round != nil { RevisionPanel.sectionLabel("Setup") }
                runPeek(run, setupOnly: round != nil)
            }
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
    }

    @ViewBuilder private func runPeek(_ run: ShotRun, setupOnly: Bool) -> some View {
        let planned = run.steps.filter { $0.reason != "not_requested" && $0.id != "submit_playblast" }
        let stages: [(String, [ShotRun.Step])] = setupOnly ? [("", planned)] : [
            ("Playblast", planned.filter { ShotRun.makeSteps.contains($0.id) }),
            ("Caches", planned.filter { !ShotRun.makeSteps.contains($0.id) && $0.id != "qc" }),
            ("QC", planned.filter { $0.id == "qc" })]
        ForEach(stages.filter { !$0.1.isEmpty }, id: \.0) { name, steps in
            VStack(alignment: .leading, spacing: 4) {
                if !name.isEmpty { RevisionPanel.sectionLabel(name) }
                ForEach(steps) { step in
                    HStack(spacing: 7) {
                        icon(step).frame(width: 14)
                        Text(StepRow.name(step)).font(Typo.detail)
                            .fontWeight(["running", "waiting", "failed"].contains(step.state) ? .semibold : .regular)
                            .foregroundStyle(step.isLeft ? Color.primary : .secondary)
                        Spacer(minLength: 4)
                        if step.state == "running", let p = step.progress, p.total > 0 {
                            Text("\(p.done)/\(p.total)").font(Typo.small.monospacedDigit()).foregroundStyle(.secondary)
                        } else if step.state == "waiting" {
                            Text("needs you").font(Typo.small).foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }

    private func roundPeek(_ round: RevisionRound) -> some View {
        let phase = round.summary != nil ? 2 : (round.activity ?? "").hasPrefix("Writing the brief") || (round.activity ?? "").hasPrefix("Setting up") ? 0 : 1
        let recent = (round.actions ?? []).suffix(3)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(["Set up", "Claude works the notes", "Playblast"].enumerated()), id: \.offset) { index, name in
                HStack(spacing: 7) {
                    Group {
                        if index < phase { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        else if index == phase { ProgressView().controlSize(.mini).tint(.purple) }
                        else { Image(systemName: "circle").foregroundStyle(.tertiary) }
                    }
                    .frame(width: 14)
                    Text(name).font(Typo.detail).fontWeight(index == phase ? .semibold : .regular)
                        .foregroundStyle(index > phase ? Color.secondary : .primary)
                }
            }
            if phase == 1 {
                Divider().padding(.vertical, 2)
                ForEach(Array(recent.enumerated()), id: \.offset) { _, line in
                    Text(line.replacingOccurrences(of: "💬 ", with: "").replacingOccurrences(of: "💭 ", with: ""))
                        .font(line.hasPrefix("💭") ? Typo.small.italic() : Typo.small)
                        .foregroundStyle(line.hasPrefix("⚠︎") ? Color.red : .secondary).lineLimit(2)
                }
                if let tokens = round.thinking, tokens > 0 {
                    Text("Thinking · ~\(tokens.formatted()) tokens").font(Typo.small.weight(.medium)).foregroundStyle(.purple)
                }
            }
        }
    }

    @ViewBuilder private func icon(_ step: ShotRun.Step) -> some View {
        switch step.state {
        case "running": ProgressView().controlSize(.mini).tint(.purple)
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "waiting": Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case "failed": Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        case _ where !step.isLeft: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        default: Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }
}

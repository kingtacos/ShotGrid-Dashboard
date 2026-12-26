import SwiftUI

/// Manual overrides for a shot's done/to-do checks (Daniel, 2026-10-15): "this is
/// done", or "this tagged cache was published under another name" (ember_swirl_a
/// published as ember_swirl). Kept in this app (cache/check_overrides.json),
/// never written to ShotGrid; overridden lines say "marked by you" and can be undone.
struct CheckOverride: Codable, Equatable {
    /// For a cache: the untagged published cache that stands in for it.
    var publishedAs: String?
    var date: Date
}

extension DashboardStore {
    private var overridesURL: URL { root.appendingPathComponent("cache/check_overrides.json") }

    func loadCheckOverrides() {
        guard let data = try? Data(contentsOf: overridesURL),
              let saved = try? JSONDecoder().decode([String: CheckOverride].self, from: data) else { return }
        checkOverrides = saved
    }

    private func saveCheckOverrides() {
        guard !Demo.enabled else { return }
        try? FileManager.default.createDirectory(at: overridesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(checkOverrides).write(to: overridesURL, options: .atomic)
    }

    /// One check on one shot (or asset): "Shot/35561|caches|ember_swirl_a".
    func overrideKey(_ item: Item, _ line: CheckLine) -> String? {
        guard let type = item.linkType, let id = item.linkId else { return nil }
        return "\(type)/\(id)|\(ChecklistView.part(of: line))|\(line.label)"
    }

    /// A run or revision round changes the scene: your "done" marks on the shot made
    /// before it no longer hold (Daniel). Published-as names stay; they're facts.
    func clearDoneMarks(_ item: Item, before date: Date = Date()) {
        guard let type = item.linkType, let id = item.linkId else { return }
        let prefix = "\(type)/\(id)|"
        let stale = checkOverrides.filter { $0.key.hasPrefix(prefix) && $0.value.publishedAs == nil && $0.value.date < date }
        guard !stale.isEmpty else { return }
        for key in stale.keys { checkOverrides[key] = nil }
        saveCheckOverrides()
    }

    func isOverridden(_ item: Item, _ line: CheckLine) -> Bool {
        overrideKey(item, line).map { checkOverrides[$0] != nil } ?? false
    }

    func markDone(_ item: Item, _ line: CheckLine, publishedAs: String? = nil) {
        guard let key = overrideKey(item, line) else { return }
        checkOverrides[key] = CheckOverride(publishedAs: publishedAs, date: Date())
        saveCheckOverrides()
        log("override: \(key) done\(publishedAs.map { " (published as \($0))" } ?? "")")
    }

    func undoMark(_ item: Item, _ line: CheckLine) {
        guard let key = overrideKey(item, line) else { return }
        checkOverrides[key] = nil
        saveCheckOverrides()
        log("override: \(key) undone")
    }

    /// A cache published before the newest note for you or revision round may be out
    /// of date (e.g. a director note came in two days after the last cache publish).
    func markingOutdated(_ lines: [CheckLine], for item: Item) -> [CheckLine] {
        guard let change = lastChange(item) else { return lines }
        return lines.map { line in
            guard line.kind == "cache", line.state == "ok",
                  let at = line.at.flatMap(DateParsing.timestamp), change.date > at.addingTimeInterval(60) else { return line }
            return CheckLine(label: line.label, state: "stale",
                             detail: (line.detail ?? "Published") + ", before \(change.what). May be out of date",
                             kind: line.kind, at: line.at)
        }
    }

    /// The checks as shown: overridden ones done ("marked by you"), and an untagged
    /// cache standing in for a tagged one shown as used rather than as a problem.
    func applyingOverrides(_ lines: [CheckLine], for item: Item) -> [CheckLine] {
        let lines = markingOutdated(applyingPipelinePublishes(lines, for: item), for: item)  // pipeline publishes, ahead of ShotGrid
        guard let type = item.linkType, let id = item.linkId else { return lines }
        let prefix = "\(type)/\(id)|"
        let mine = checkOverrides.filter { $0.key.hasPrefix(prefix) }
        guard !mine.isEmpty else { return lines }
        // untagged cache name -> the tagged cache it stands in for
        var standIns: [String: String] = [:]
        for (key, value) in mine {
            if let used = value.publishedAs { standIns[used] = String(key.split(separator: "|").last ?? "") }
        }
        return lines.map { line in
            if let key = overrideKey(item, line), let override = checkOverrides[key] {
                let day = override.date.formatted(.dateTime.month(.abbreviated).day())
                let detail = override.publishedAs.map { "Published as \($0) · marked by you, \(day)" } ?? "Done · marked by you, \(day)"
                return CheckLine(label: line.label, state: "ok", detail: detail, kind: line.kind)
            }
            if line.state == "extra", let tagged = standIns[line.label] {
                // keep "Published v001 2 days ago", drop the "not tagged" warning
                let published = line.detail?.components(separatedBy: ", but").first
                return CheckLine(label: line.label, state: "info",
                                 detail: "Used for \(tagged) · marked by you" + (published.map { " · \($0)" } ?? ""), kind: line.kind)
            }
            return line
        }
    }

    /// A next step with overrides applied: its checks, the caches count in its detail,
    /// and "Publish caches" turning into "Send QC render" once every cache is done
    /// (by code, as nextsteps.py for_approvals does once every tagged cache is out).
    func applyingOverrides(_ step: NextStep, for item: Item) -> NextStep {
        guard let checks = step.checklist else { return step }
        let lines = applyingOverrides(checks, for: item)
        guard lines != checks else { return step }
        let tagged = lines.filter { ChecklistView.part(of: $0) == "caches" && $0.state != "extra" && $0.state != "info" }
        let done = tagged.filter { $0.state == "ok" || $0.state == "stale" }.count
        let missingNames = tagged.filter { $0.state == "missing" }.map(\.label)
        var detail = step.detail?.replacingOccurrences(of: #"Caches \d+/\d+"#, with: "Caches \(done)/\(tagged.count)",
                                                       options: .regularExpression)
        if let currentDetail = detail, currentDetail.contains("missing ") {
            let replacement = missingNames.isEmpty ? "" : " · missing \(missingNames.joined(separator: ", "))"
            detail = currentDetail.replacingOccurrences(of: #"\s*·\s*missing .+$"#, with: replacement, options: .regularExpression)
        }
        if done == tagged.count, !tagged.isEmpty {
            let summary = "Caches \(done)/\(tagged.count)"
            switch step.kind {
            case "publish_caches":
                return NextStep(text: "Send QC render", tone: "action", detail: "\(summary) published",
                                checklist: lines, qcAt: step.qcAt, code: "send_qc")
            case "wait_director":
                return NextStep(text: "Optional: send QC render", tone: "optional",
                                detail: "Waiting on director · \(summary) published", checklist: lines,
                                qcAt: step.qcAt, code: "send_qc_optional")
            default: break
            }
        }
        return NextStep(text: step.text, tone: step.tone, detail: detail, checklist: lines, qcAt: step.qcAt, code: step.code)
    }
}

extension CheckLine {
    /// For a tagged cache that isn't published: the one untagged published cache named
    /// like the tag without its variant letter (ember_swirl for ember_swirl_a,
    /// s01_sq020_sh0210). Only a suggestion: nothing counts until you confirm it.
    func likelyPublishedAs(in lines: [CheckLine]) -> String? {
        guard state == "missing", ChecklistView.part(of: self) == "caches",
              let letter = label.range(of: #"_[a-z]$"#, options: .regularExpression) else { return nil }
        let base = String(label[..<letter.lowerBound])
        let matches = lines.filter { ChecklistView.part(of: $0) == "caches" && $0.state == "extra" && $0.label == base }
        return matches.count == 1 ? base : nil
    }
}

/// "Published as ember_swirl?" under a missing cache, with a one-click confirm: the
/// same local mark as right-click › Published as (never written to ShotGrid).
struct CacheSuggestion: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    let line: CheckLine
    let name: String

    var body: some View {
        HStack(spacing: 8) {
            Text("Published as \(name)?").font(.caption).foregroundStyle(.orange)
            Button("Confirm") { store.markDone(item, line, publishedAs: name) }
                .controlSize(.small)
                .glassButton()
                .help("Count \(name) as \(line.label) on this Mac (undo by right-clicking the line)")
        }
        .padding(.top, 2)
    }
}

/// A check line's status icon, clickable: a missing or maybe-stale one (✗, ⚠) marks it
/// done, one you marked (✓) goes back to what ShotGrid says. On this Mac only, as the
/// right-click menu; other icons are just icons.
struct CheckIcon: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    let line: CheckLine

    var body: some View {
        let marked = store.isOverridden(item, line)
        let markable = marked || (line.state != "ok" && line.state != "extra" && line.state != "info")
        let icon = Image(systemName: ChecklistView.symbol(line.state)).foregroundStyle(ChecklistView.color(line.state))
            .frame(width: 14)
        if markable {
            Button {
                Metrics.shared.click("check_mark", ["undo": marked, "state": line.state, "shot": Metrics.shot(item)])
                if marked { store.undoMark(item, line) } else { store.markDone(item, line) }
            } label: {
                icon.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(marked ? "Marked by you: click to go back to what ShotGrid says"
                         : "Click to count this as done on this Mac (ShotGrid isn't changed)")
        } else {
            icon
        }
    }
}

/// Right-click menu for one check line in a shot's checklist.
struct CheckOverrideMenu: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    let line: CheckLine
    /// The shot's other check lines (for "Published as…" / "Use for…").
    let lines: [CheckLine]

    var body: some View {
        if line.state == "info", line.detail?.hasPrefix("Used for") == true {
            EmptyView()  // standing in for a tagged cache: undo it there
        } else if store.isOverridden(item, line) {
            Button("Undo “Marked by You”") { store.undoMark(item, line) }
        } else if line.state == "extra" {
            // An untagged published cache: say which tagged one it stands in for.
            let missing = lines.filter { ChecklistView.part(of: $0) == "caches" && $0.state == "missing" }
            if !missing.isEmpty {
                Menu("Use for") {
                    ForEach(missing, id: \.self) { tagged in
                        Button(tagged.label) { store.markDone(item, tagged, publishedAs: line.label) }
                    }
                }
            }
        } else if line.state != "ok" {
            Button("Mark as Done") { store.markDone(item, line) }
            let extras = lines.filter { ChecklistView.part(of: $0) == "caches" && $0.state == "extra" }
            if ChecklistView.part(of: line) == "caches", !extras.isEmpty {
                Menu("Published as") {
                    ForEach(extras, id: \.self) { extra in
                        Button(extra.label) { store.markDone(item, line, publishedAs: extra.label) }
                    }
                }
            }
        }
    }
}

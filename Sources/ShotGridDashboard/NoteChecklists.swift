import SwiftUI

/// A note split into its separate asks, ticked off as you address them. Kept in
/// the app (cache/checklists.json); nothing goes to ShotGrid.
struct NoteChecklist: Codable, Equatable {
    var items: [String]
    var done: [Bool]
    /// When each item was ticked, and the task's newest version then ("v004"):
    /// later, "when did we fix the flicker?" has an answer. Older lists have neither.
    var ticked: [Date?]? = nil
    var tickedVersion: [String?]? = nil

    var allDone: Bool { !done.isEmpty && done.allSatisfy { $0 } }
}

extension DashboardStore {
    private var checklistsURL: URL { root.appendingPathComponent("cache/checklists.json") }

    func loadChecklists() {
        guard let data = try? Data(contentsOf: checklistsURL),
              let saved = try? JSONDecoder().decode([String: NoteChecklist].self, from: data) else { return }
        checklists = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    private func saveChecklists() {
        guard !Demo.enabled else { return }
        let plain = Dictionary(uniqueKeysWithValues: checklists.map { (String($0.key), $0.value) })
        try? FileManager.default.createDirectory(at: checklistsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(plain).write(to: checklistsURL, options: .atomic)
    }

    /// Only your asks: praise, greetings, headers ("ANIM:", "Thanks!") and other
    /// departments' sections aren't things to tick; they stay as context around
    /// the ticks. A note with no asks keeps every line.
    func makeChecklist(for note: TaskNote) {
        let read = reading(note.id, note.content)
        let items = read.myAsks.isEmpty ? read.asks : read.myAsks
        checklists[note.id] = NoteChecklist(items: items, done: Array(repeating: false, count: items.count))
        saveChecklists()
    }

    func removeChecklist(for note: TaskNote) {
        checklists[note.id] = nil
        saveChecklists()
    }

    func toggle(_ index: Int, in note: TaskNote, newestVersion: String? = nil) {
        guard var list = checklists[note.id], list.done.indices.contains(index) else { return }
        list.done[index].toggle()
        var ticked = list.ticked ?? Array(repeating: nil, count: list.items.count)
        var versions = list.tickedVersion ?? Array(repeating: nil, count: list.items.count)
        ticked[index] = list.done[index] ? Date() : nil
        versions[index] = list.done[index] ? newestVersion : nil
        list.ticked = ticked
        list.tickedVersion = versions
        checklists[note.id] = list
        saveChecklists()
    }

    /// The step to show: once every checklist on the task's notes is ticked, an
    /// "address notes" step becomes "submit playblast".
    func shownStep(for item: Item) -> NextStep? {
        if let review = reviewPlayblastStep(item) { return review }  // made, not submitted yet
        guard let loaded = item.nextStep else { return nil }
        let step = applyingOverrides(loaded, for: item)  // your "marked done" checks
        if let checked = qcCheckedStep(item, step) { return checked }  // Check QC found one
        if let farm = qcRenderStep(item, step) { return farm }
        let lists = (item.notes ?? []).compactMap { checklists[$0.id] }
        guard !lists.isEmpty, lists.allSatisfy(\.allDone) else { return step }
        guard step.isKickback else { return step }
        let count = lists.reduce(0) { $0 + $1.items.count }
        return NextStep(text: "Notes addressed: submit playblast", tone: "action",
                        detail: "All \(count) note item\(count == 1 ? "" : "s") ticked", checklist: nil,
                        code: "notes_addressed")
    }
}

/// The note's asks as ticks, under the note text.
struct NoteChecklistView: View {
    @Environment(DashboardStore.self) private var store
    let note: TaskNote
    let list: NoteChecklist
    /// The task's newest version, recorded with each tick.
    var newestVersion: String? = nil
    /// Asks an earlier note already made, with that note's date.
    var repeats: [String: Date] = [:]
    /// The note's annotated frames, shown under the ask about that frame.
    var attachments: [AttachmentRef] = []
    var firstFrame: Int? = nil
    /// Opens the movie at a frame (from an annotation in the viewer).
    var openFrame: ((Int) -> Void)? = nil

    /// A row of the note in its own order: a tickable ask (its index in the
    /// list), a line kept for context ("Fr 63", "Love it!"), or another
    /// department's section, folded ("Anim · 3 lines").
    private enum Row { case ask(Int), context(String), other(String, [String]) }

    private var rows: [Row] {
        var rows: [Row] = []
        var next = 0
        let reading = store.reading(note.id, note.content)
        let departments = reading.departments
        let foreign = reading.foreign
        for (index, line) in reading.asks.enumerated() {
            if next < list.items.count, list.items[next] == line {
                rows.append(.ask(next))
                next += 1
            } else if foreign[index] {
                let name = (departments[index] ?? []).sorted().joined(separator: "/")
                if case .other(let last, let lines) = rows.last, last == name {
                    rows[rows.count - 1] = .other(name, lines + [line])
                } else {
                    rows.append(.other(name, [line]))
                }
            } else {
                rows.append(.context(line))
            }
        }
        rows += (next..<list.items.count).map { .ask($0) }  // the note changed since the list was made
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                switch row {
                case .ask(let index): askRow(index)
                case .context(let text):
                    Text(text).font(.callout).foregroundStyle(.secondary)
                        .padding(.leading, 22)  // under the ask text, past the tick
                        .padding(.top, 2)
                case .other(let department, let lines):
                    DisclosureGroup {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } label: {
                        Text("\(department) · \(lines.count) line\(lines.count == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.leading, 22)
                }
            }
            let shown = Set(list.items.compactMap(annotation(for:)).map(\.id))
            NoteAttachments(refs: attachments.filter { !shown.contains($0.id) }, firstFrame: firstFrame,
                            group: attachments, asks: list.items, openFrame: openFrame)
            Text("\(list.done.filter { $0 }.count) of \(list.items.count) done · kept in this app")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private func askRow(_ index: Int) -> some View {
        let text = list.items[index]
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { store.toggle(index, in: note, newestVersion: newestVersion) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: list.done[index] ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(list.done[index] ? Color.green : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(text)
                        .strikethrough(list.done[index], color: .secondary)
                        .foregroundStyle(list.done[index] ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                    if !list.done[index], let annotation = annotation(for: text) {
                        AttachmentThumb(ref: annotation, firstFrame: firstFrame, height: 90,
                                        group: attachments, asks: list.items, openFrame: openFrame)
                    }
                    if list.done[index], let line = tickedLine(index) {
                        Text(line).font(.caption2).foregroundStyle(.tertiary)
                    } else if !list.done[index], let earlier = repeats[text] {
                        RepeatLabel(date: earlier)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The annotation drawn on the frame this ask mentions (within 3 frames).
    private func annotation(for ask: String) -> AttachmentRef? {
        guard let frame = NoteFrames.ranges(in: ask).first?.lowerBound else { return nil }
        return attachments.first { ref in
            AttachmentThumb.frame(ref, firstFrame).map { abs($0 - frame) <= 3 } ?? false
        }
    }

    /// "Ticked Oct 12 · v004 was newest".
    private func tickedLine(_ index: Int) -> String? {
        guard let date = list.ticked?[safe: index] ?? nil else { return nil }
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        if let version = list.tickedVersion?[safe: index] ?? nil { return "Ticked \(day) · \(version) was newest" }
        return "Ticked \(day)"
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

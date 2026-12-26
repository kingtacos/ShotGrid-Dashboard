import NaturalLanguage
import SwiftUI

/// A note read into asks: what each line is, by the rules or by Apple's
/// on-device model. Kept in cache/note_readings.json; nothing leaves the Mac.
struct NoteReading: Codable, Equatable {
    var content: String
    var asks: [String]
    var kinds: [AskKind]
    /// "rules", or `modelEngine` when Apple Intelligence settled the praise. Older
    /// "model" readings (the model deciding, 2026-10-13) are read again.
    var engine: String

    var needsAction: Bool { kinds.contains(where: \.needsAction) }
    var requestCount: Int { kinds.filter { $0 == .request }.count }
    var questionCount: Int { kinds.filter { $0 == .question }.count }

    static func rules(_ content: String) -> NoteReading {
        let asks = NoteAsks.split(content)
        return NoteReading(content: content, asks: asks, kinds: asks.map(NoteAsks.classify), engine: "rules")
    }

    /// "3 asks, 1 question" or "Nothing to do".
    var summary: String {
        guard needsAction else { return "Nothing to do" }
        var parts: [String] = []
        if requestCount > 0 { parts.append("\(requestCount) ask\(requestCount == 1 ? "" : "s")") }
        if questionCount > 0 { parts.append("\(questionCount) question\(questionCount == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }

    var engineName: String { engine == Self.modelEngine ? "the rules and Apple Intelligence" : "the built-in rules" }

    static let modelEngine = "rules+model"
}

extension DashboardStore {
    private var readingsURL: URL { root.appendingPathComponent("cache/note_readings.json") }
    private var readsWithModel: Bool { Demo.defaults.object(forKey: "readNotesWithModel") as? Bool ?? true }

    func loadReadings() {
        guard let raw = try? Data(contentsOf: readingsURL),
              let saved = try? JSONDecoder().decode([String: NoteReading].self, from: raw) else { return }
        noteReadings = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    private static let readingsIOQueue = DispatchQueue(label: "shotgrid.readings.io", qos: .utility)

    private func saveReadings() {
        guard !Demo.enabled else { return }
        let plain = Dictionary(uniqueKeysWithValues: noteReadings.map { (String($0.key), $0.value) })
        let url = readingsURL
        Self.readingsIOQueue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(plain).write(to: url, options: .atomic)
        }
    }

    /// The note's reading: the saved one while the text is unchanged, else the rules'.
    /// The note asks for a change to the work: a request or question that isn't only an
    /// approval or a pipeline step (publish, QC, submit, final).
    func changesWork(_ note: TaskNote) -> Bool {
        let reading = reading(note.id, note.content)
        return zip(reading.asks, reading.kinds).contains { ask, kind in kind.needsAction && !NoteAsks.isSignOff(ask) }
    }

    func reading(_ id: Int, _ content: String) -> NoteReading {
        if let hit = noteReadings[id], hit.content == content,
           hit.engine == "rules" || (hit.engine == NoteReading.modelEngine && readsWithModel) { return hit }
        return .rules(content)
    }

    /// Reads every note in the lists and inbox: the rules straight away, then
    /// Apple Intelligence behind them when it's on (one note at a time, ~0.5 s each).
    func readNotes() {
        guard let data else { return }
        var all: [Int: String] = [:]
        for note in data.notes where note.isNote { all[note.id] = note.content }
        for section in data.sections {
            for item in section.items {
                for note in item.notes ?? [] { all[note.id] = note.content }
            }
        }
        // Changed notes, and readings from an older way of reading, start again from the rules.
        for (id, content) in all where noteReadings[id]?.content != content
            || !["rules", NoteReading.modelEngine].contains(noteReadings[id]?.engine ?? "") {
            noteReadings[id] = .rules(content)
        }
        readingTask?.cancel()
        guard readsWithModel, NoteModel.isAvailable else {
            saveReadings()
            return
        }
        let queue = all.filter { noteReadings[$0.key]?.engine != NoteReading.modelEngine }
        guard !queue.isEmpty else { return }
        log("notes: reading \(queue.count) with Apple Intelligence")
        readingTask = Task {
            let start = Date()
            var done = 0
            for (id, content) in queue {
                guard !Task.isCancelled else { break }
                let asks = noteReadings[id]?.asks ?? NoteAsks.split(content)
                if let kinds = await NoteModel.classify(asks) {
                    let settled = zip(kinds, asks).map { NoteAsks.combined($0.0, $0.1) }
                    noteReadings[id] = NoteReading(content: content, asks: asks, kinds: settled, engine: NoteReading.modelEngine)
                    done += 1
                }
            }
            repeatCache = [:]
            saveReadings()
            log("notes: Apple Intelligence read \(done) of \(queue.count) in \(String(format: "%.1f", Date().timeIntervalSince(start)))s")
        }
    }

    // MARK: Repeated asks

    func keywords(_ text: String) -> Set<String> {
        if let hit = keywordCache[text] { return hit }
        if keywordCache.count > 2_000 { keywordCache.removeAll() }
        let words = NoteAsks.keywords(text)
        keywordCache[text] = words
        return words
    }

    /// Same ask in other words: at least two subject words shared and, unless the
    /// overlap is strong, close in meaning by Apple's sentence embedding (which
    /// keeps "remove Hulk and Thor" apart from "have Thor and Hulk enter").
    func sameAsk(_ a: String, _ b: String) -> Bool {
        let (ka, kb) = (keywords(a), keywords(b))
        let shared = ka.intersection(kb).count
        let overlap = NoteAsks.overlap(ka, kb)
        guard shared >= 2, overlap >= 0.5 else { return false }
        if overlap >= 0.8 && shared >= 3 { return true }
        guard let dist = Self.embeddingDistance(a, b) else { return overlap >= 0.8 }
        return dist <= 1.0
    }

    // NLEmbedding (CoreNLP/Montreal) is not thread-safe: serialize all calls across tasks.
    nonisolated(unsafe) private static let sentenceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)
    nonisolated private static let embeddingLock = NSLock()

    nonisolated private static func embeddingDistance(_ a: String, _ b: String) -> Double? {
        embeddingLock.lock()
        defer { embeddingLock.unlock() }
        return sentenceEmbedding?.distance(between: a.lowercased(), and: b.lowercased())
    }

    /// Cached repeats lookup (zero main-thread NLP work).
    func cachedRepeats(in note: TaskNote, among notes: [TaskNote]) -> [String: Date]? {
        guard note.createdDate != nil else { return [:] }
        return repeatCache["\(note.id)/\(notes.count)"]
    }

    /// Off-main-thread calculation of repeated asks using NLTagger + NLEmbedding.
    func loadRepeats(in note: TaskNote, among notes: [TaskNote]) async -> [String: Date] {
        guard let date = note.createdDate else { return [:] }
        let key = "\(note.id)/\(notes.count)"
        if let hit = repeatCache[key] { return hit }
        let read = reading(note.id, note.content)
        let currentAsks = zip(read.asks, read.kinds).filter { $0.1 == .request }.map(\.0)
        guard !currentAsks.isEmpty else {
            repeatCache[key] = [:]
            return [:]
        }
        let older: [(Date, [String])] = notes.compactMap { other in
            guard let when = other.createdDate, when < date.addingTimeInterval(-12 * 3600) else { return nil }
            let r = reading(other.id, other.content)
            let reqs = zip(r.asks, r.kinds).filter { $0.1 == .request }.map(\.0)
            return reqs.isEmpty ? nil : (when, reqs)
        }
        guard !older.isEmpty else {
            repeatCache[key] = [:]
            return [:]
        }
        let found: [String: Date] = await Task.detached(priority: .utility) {
            var kw: [String: Set<String>] = [:]
            func keywordsOf(_ text: String) -> Set<String> {
                if let hit = kw[text] { return hit }
                let w = NoteAsks.keywords(text)
                kw[text] = w
                return w
            }
            func isSame(_ a: String, _ b: String) -> Bool {
                let (ka, kb) = (keywordsOf(a), keywordsOf(b))
                let shared = ka.intersection(kb).count
                let overlap = NoteAsks.overlap(ka, kb)
                guard shared >= 2, overlap >= 0.5 else { return false }
                if overlap >= 0.8 && shared >= 3 { return true }
                guard let dist = Self.embeddingDistance(a, b) else { return overlap >= 0.8 }
                return dist <= 1.0
            }
            var result: [String: Date] = [:]
            for ask in currentAsks {
                if let hit = older.filter({ $0.1.contains { isSame(ask, $0) } }).map(\.0).min() {
                    result[ask] = hit
                }
            }
            return result
        }.value
        if repeatCache.count > 500 { repeatCache.removeAll() }
        repeatCache[key] = found
        return found
    }

    /// Asks in `note` that a note at least half a day older already made, with
    /// that older note's date. Copies posted the same day (kickoff notes pasted
    /// twice) don't count.
    func repeats(in note: TaskNote, among notes: [TaskNote]) -> [String: Date] {
        guard let date = note.createdDate else { return [:] }
        let key = "\(note.id)/\(notes.count)"
        if let hit = repeatCache[key] { return hit }
        let read = reading(note.id, note.content)
        let older = notes.compactMap { other -> (Date, [String])? in
            guard let when = other.createdDate, when < date.addingTimeInterval(-12 * 3600) else { return nil }
            let r = reading(other.id, other.content)
            return (when, zip(r.asks, r.kinds).filter { $0.1 == .request }.map(\.0))
        }
        var found: [String: Date] = [:]
        for (ask, kind) in zip(read.asks, read.kinds) where kind == .request {
            if let hit = older.filter({ $0.1.contains { sameAsk(ask, $0) } }).map(\.0).min() {
                found[ask] = hit
            }
        }
        if repeatCache.count > 500 { repeatCache.removeAll() }
        repeatCache[key] = found
        return found
    }

    // MARK: Versions

    /// The task's own versions on the shot timeline, newest first (the timeline
    /// loads with the details panel). FX tasks match "_fx_" in the version code.
    func taskVersions(for item: Item) -> [(code: String, date: Date)] {
        guard let type = item.linkType, let id = item.linkId,
              let events = timelines["\(type)/\(id)"]?.events else { return [] }
        let step = "_\((item.taskName ?? "fx").lowercased())_"
        return events.filter { $0.kind == "version" && $0.title.lowercased().contains(step) }
            .compactMap { event in event.date.map { (event.title, $0) } }
            .sorted { $0.date > $1.date }
    }

    /// Requests per version the notes were given on, oldest first ("playblast v003", 4).
    func asksPerVersion(_ notes: [TaskNote]) -> [(label: String, asks: Int)] {
        var byVersion: [String: (first: Date, asks: Int)] = [:]
        for note in notes {
            guard let version = note.version, let date = note.createdDate else { continue }
            let asks = reading(note.id, note.content).requestCount
            let entry = byVersion[version] ?? (date, 0)
            byVersion[version] = (min(entry.first, date), entry.asks + asks)
        }
        return byVersion.sorted { $0.value.first < $1.value.first }.map { code, entry in
            (code.split(separator: "_").suffix(2).joined(separator: " "), entry.asks)
        }
    }

    func toggleStar(_ person: String?) {
        guard let person else { return }
        if starredPeople.contains(person) { starredPeople.remove(person) } else { starredPeople.insert(person) }
    }

    /// Opens the viewer on the note's version, paused on a frame.
    func openFrame(_ frame: Int, version: String?, on item: Item) {
        mediaFocusCode = version
        mediaFocusFrame = frame
        openMedia(for: item)
    }

    func openFrame(_ frame: Int, in note: NoteItem) {
        guard let entity = note.entity else { return }
        mediaFocusFrame = frame
        openMedia(entity, focus: note.version?.id)
    }

    // MARK: Recurring notes

    /// Your notes' asks grouped by subject across shots, biggest first: what keeps
    /// coming back is worth checking before you submit.
    func recurringAsks(minShots: Int = 3) -> [(topic: String, asks: [(shot: String, text: String, date: Date?)])] {
        var seen = Set<Int>()
        var asks: [(shot: String, text: String, date: Date?, words: Set<String>)] = []
        for section in data?.sections ?? [] {
            for item in section.items {
                for note in item.notes ?? [] where note.isForMe && seen.insert(note.id).inserted {
                    let read = reading(note.id, note.content)
                    // "Director approved, please publish and QC" is routine, not a pattern.
                    for (ask, kind) in zip(read.asks, read.kinds)
                    where kind == .request && ask.range(of: "approv", options: .caseInsensitive) == nil {
                        let words = keywords(ask)
                        if words.count >= 2 {
                            asks.append((item.linkName ?? item.title ?? "", ask, note.createdDate, words))
                        }
                    }
                }
            }
        }
        var groups: [[Int]] = []
        for (index, ask) in asks.enumerated() {
            if let g = groups.firstIndex(where: { group in group.contains { sameAsk(asks[$0].text, ask.text) } }) {
                groups[g].append(index)
            } else {
                groups.append([index])
            }
        }
        return groups.compactMap { group in
            let shots = Set(group.map { asks[$0].shot })
            guard shots.count >= minShots else { return nil }
            var counts: [String: Int] = [:]
            for i in group { for word in asks[i].words { counts[word, default: 0] += 1 } }
            let topic = counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(3).map(\.key).joined(separator: " · ")
            return (topic, group.map { (asks[$0].shot, asks[$0].text, asks[$0].date) })
        }
        .sorted { $0.asks.count > $1.asks.count }
    }
}

extension NoteAsks {
    /// "Prio 1" from "PRIO 1"; "Minor" for "minor note", "for later", "nice to have".
    static func priority(_ text: String) -> String? {
        if let m = text.range(of: #"\bprio(rity)?\s*(\d)"#, options: [.regularExpression, .caseInsensitive]) {
            return "Prio \(text[m].last!)"
        }
        if text.range(of: #"\b(minor note|for later|nice to have|if (there'?s|we have) time|optional|not a priority)\b"#,
                      options: [.regularExpression, .caseInsensitive]) != nil { return "Minor" }
        return nil
    }
}

// MARK: - Views

/// Note text as written, with praise and info dimmed (setting) and frame
/// mentions ("f1040", "frames 1012-1030") as links that open the viewer there.
struct NoteText: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var houdiniConnection = "studio"
    let content: String
    let reading: NoteReading
    var dim = true
    var openFrame: ((Int) -> Void)? = nil
    /// The note font (Typo.note in the Details panel; the inbox reads at body size).
    var fontSize: CGFloat = 12.5
    var lineSpacing: CGFloat = 3

    var body: some View {
        // AppKit text, so it can be selected and copied in part (Daniel: SwiftUI's
        // .textSelection on the note cards didn't let him select).
        SelectableText(text: attributed) { url in
            guard url.scheme == "sgd-frame", let frame = Int(url.host ?? "") else { return false }
            if NSEvent.modifierFlags.contains(.option) {  // ⌥-click: Houdini instead of the viewer
                Task { await store.houdiniFrame(frame, connection: houdiniConnection) }
            } else {
                openFrame?(frame)
            }
            return true
        }
    }

    private static let attributedCache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 400
        return c
    }()

    private var attributed: NSAttributedString {
        let cacheKey = "\(content.hashValue)|\(reading.needsAction ? 1 : 0)|\(reading.asks.count)|\(reading.kinds.map(\.rawValue).joined())|\(dim ? 1 : 0)|\(openFrame != nil ? 1 : 0)|\(fontSize)|\(lineSpacing)|\(content.count)" as NSString
        if let hit = Self.attributedCache.object(forKey: cacheKey), hit.string == content {
            return hit
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let text = NSMutableAttributedString(string: content, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        let whole = content as NSString
        if dim && reading.needsAction {  // a note with nothing to do is dimmed whole by the card
            // Praise, info and other departments' sections step back.
            var cursor = 0
            let foreign = reading.foreign
            for (index, ask) in reading.asks.enumerated() {
                let found = whole.range(of: ask, range: NSRange(location: cursor, length: whole.length - cursor))
                guard found.location != NSNotFound else { continue }
                cursor = found.location + found.length
                if !reading.kinds[index].needsAction || foreign[index] {
                    text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: found)
                }
            }
        }
        if openFrame != nil {
            for mention in NoteFrames.mentions(in: content) {
                guard let url = URL(string: "sgd-frame://\(mention.frames.lowerBound)") else { continue }
                text.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue],
                                   range: NSRange(mention.range, in: content))
            }
        }
        Self.attributedCache.setObject(text, forKey: cacheKey)
        return text
    }
}

extension NSAttributedString {
    /// Plain text at a system size, for SelectableText.
    static func plain(_ text: String, size: CGFloat) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor])
    }
}

/// Read-only AppKit text that wraps to its width, can be selected and copied, and
/// hands links to `open` (true when handled).
struct SelectableText: NSViewRepresentable {
    let text: NSAttributedString
    var open: (URL) -> Bool = { _ in false }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var open: (URL) -> Bool = { _ in false }
        var lastText: NSAttributedString?
        var cachedWidth: CGFloat = -1
        var cachedSize: CGSize = .zero
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return false }
            return open(url)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                   .cursor: NSCursor.pointingHand]
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.open = open
        let same = context.coordinator.lastText === text || context.coordinator.lastText?.isEqual(to: text) == true
        if !same {
            context.coordinator.lastText = text
            context.coordinator.cachedWidth = -1
            view.textStorage?.setAttributedString(text)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 300
        guard width > 0, let container = view.textContainer, let layout = view.layoutManager else { return nil }
        if abs(context.coordinator.cachedWidth - width) < 0.5, context.coordinator.cachedSize.height > 0 {
            return context.coordinator.cachedSize
        }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let size = CGSize(width: width, height: ceil(used.height))
        context.coordinator.cachedWidth = width
        context.coordinator.cachedSize = size
        return size
    }
}

/// "Asked before · Oct 3".
struct RepeatLabel: View {
    let date: Date

    var body: some View {
        Label("Asked before · \(date.formatted(.dateTime.month(.abbreviated).day()))", systemImage: "arrow.counterclockwise")
            .font(.caption2.weight(.medium)).foregroundStyle(.orange)
            .help("An earlier note on this task asked for the same thing")
    }
}

/// Small chips for a note: questions, priority, nothing to do.
struct NoteBadges: View {
    let reading: NoteReading
    let content: String

    var body: some View {
        HStack(spacing: 4) {
            if reading.questionCount > 0 {
                chip(reading.questionCount == 1 ? "Question" : "\(reading.questionCount) Questions",
                     "questionmark.bubble", .orange)
                    .help("Asks you something: worth a reply, not just a new version")
            }
            if let priority = NoteAsks.priority(content) {
                chip(priority, priority == "Minor" ? "arrow.down" : "flag", priority == "Minor" ? .secondary : .red)
            }
            if !reading.needsAction {
                chip("Nothing to do", "checkmark", .secondary)
                    .help("Read as praise or info by \(reading.engineName)")
            }
        }
    }

    private func chip(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// "Asks by version: 6 on playblast v001, 3 on v002, 1 on qcrender v001", oldest
/// first, versions without asks left out; only when there's a trend to see.
struct AsksPerVersionLine: View {
    let counts: [(label: String, asks: Int)]

    var body: some View {
        let shown = counts.filter { $0.asks > 0 }
        if shown.count > 1 {
            let falling = (shown.last?.asks ?? 0) < (shown.first?.asks ?? 0)
            Label {
                Text("Asks by version: " + shown.map { "\($0.asks) on \($0.label)" }.joined(separator: ", "))
            } icon: {
                Image(systemName: falling ? "arrow.down.right" : "arrow.up.right")
            }
            .font(.caption).foregroundStyle(.secondary)
            .help(falling ? "Fewer asks on each new version: the shot is converging." : "Asks aren't going down yet.")
        }
    }
}

/// View ▸ Recurring Notes: your asks that keep coming back across shots.
struct RecurringNotesView: View {
    @Environment(DashboardStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [(topic: String, asks: [(shot: String, text: String, date: Date?)])]?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recurring Notes").font(.title3.weight(.semibold))
                    Text("Asks in your notes that came up on three or more shots. Worth a look before you submit.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()
            if let groups {
                if groups.isEmpty {
                    ContentUnavailableView("Nothing recurring", systemImage: "checkmark.circle",
                                           description: Text("No ask came up on three or more shots in the loaded notes."))
                        .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                            Section {
                                ForEach(Array(group.asks.enumerated()), id: \.offset) { _, ask in
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(ask.text).lineLimit(2)
                                        Text([ask.shot, ask.date.map { $0.formatted(date: .abbreviated, time: .omitted) }]
                                            .compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } header: {
                                Text("\(group.topic) · \(Set(group.asks.map(\.shot)).count) shots")
                            }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 560, height: 520)
        .task { groups = store.recurringAsks() }
    }
}

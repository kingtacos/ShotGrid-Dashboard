import Foundation

/// Usage metrics for later UI work (Daniel, 2026-10-16: "record more metrics moving
/// forward so that we can do further improvements later on"). One JSON object per line
/// in logs/metrics.jsonl: what was clicked, how long things took, where you waited.
/// `scripts/metrics_report.py` summarises it.
///
/// Every line names its process and mode ("app", "dev", "test", "demo", "profile"),
/// because test and demo runs share logs/ with the app (in dashboard.log they're
/// interleaved with real sessions). Shot codes, counts and timings only: never note
/// text, replies or credentials. Written on a background queue, never on the main thread.
final class Metrics: @unchecked Sendable {
    static let shared = Metrics()

    private let queue = DispatchQueue(label: "metrics", qos: .utility)
    private var url: URL?
    private let pid = Int(ProcessInfo.processInfo.processIdentifier)
    let mode: String = {
        let env = ProcessInfo.processInfo.environment
        if env["SGD_TEST"] != nil { return "test" }
        if env["SGD_PROFILE"] != nil { return "profile" }
        if env["SGD_DEMO"] != nil { return "demo" }
        return (Bundle.main.bundleURL.lastPathComponent.contains("Dev")) ? "dev" : "app"
    }()
    /// What's on screen when an event happens ("list", "tab"), read on the main thread.
    private var context: () -> [String: Any] = { [:] }
    /// Last time each click key was seen, for repeat clicks.
    private var lastClick: [String: Date] = [:]
    private let lock = NSLock()
    /// When the list on screen was shown, for time spent per list.
    private var shown: (list: String, at: Date)?

    func start(root: URL, context: @escaping () -> [String: Any]) {
        lock.withLock {
            url = root.appendingPathComponent("logs/metrics.jsonl")
            self.context = context
        }
        event("launch", ["build": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"])
    }

    /// One event. `fields` must be JSON values (strings, numbers, bools, arrays of them).
    func event(_ name: String, _ fields: [String: Any] = [:]) {
        let (url, contextFn) = lock.withLock { (self.url, self.context) }
        guard let url else { return }
        var line: [String: Any] = ["t": Self.stamp(), "ev": name, "pid": pid, "mode": mode]
        if Thread.isMainThread {
            for (key, value) in contextFn() where fields[key] == nil { line[key] = value }
        }
        for (key, value) in fields { line[key] = value }
        guard JSONSerialization.isValidJSONObject(line),
              let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        queue.async {
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            handle.seekToEndOfFile()
            handle.write(data + Data("\n".utf8))
            try? handle.close()
        }
    }

    /// A button or menu click. The same click again within 2 s is also logged as
    /// "repeat_click": a sign the first one gave no feedback (the audit found bursts of
    /// 3 and 5 identical answers within seconds).
    func click(_ action: String, _ fields: [String: Any] = [:]) {
        let key = action + "|" + ((fields["shot"] as? String) ?? "")
        let now = Date()
        lock.lock()
        let previous = lastClick[key]
        lastClick[key] = now
        lock.unlock()
        var all = fields
        all["action"] = action
        event("click", all)
        if let previous, now.timeIntervalSince(previous) < 2 {
            all["gap_ms"] = Int(now.timeIntervalSince(previous) * 1000)
            event("repeat_click", all)
        }
    }

    /// The list on screen changed: logs how long the previous one was shown.
    func screen(_ list: String) {
        let now = Date()
        if let shown, shown.list != list {
            event("dwell", ["list": shown.list, "s": Int(now.timeIntervalSince(shown.at))])
        }
        if shown?.list != list { shown = (list, now) }
    }

    /// Moments to measure from ("q:<question id>", "review:<row id>"): set once, read later.
    private var marks: [String: Date] = [:]

    /// Marks `key` now. Returns true when it wasn't marked yet (or `reset` replaced it).
    @discardableResult
    func mark(_ key: String, reset: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if !reset, marks[key] != nil { return false }
        marks[key] = Date()
        return true
    }

    /// Milliseconds since `key` was marked, or nil.
    func millis(since key: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return marks[key].map { Int(Date().timeIntervalSince($0) * 1000) }
    }

    /// Whole seconds since `key` was marked, or nil.
    func seconds(since key: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return marks[key].map { Int(Date().timeIntervalSince($0)) }
    }

    private static let frameMentionsRegex = try! NSRegularExpression(pattern: #"(?i)\b(?:frames?|frm|fr|f)\.? ?\d{3,4}"#)

    /// How many frames a request names ("f1038", "frm 1057", "frames 1012-1030").
    static func frameMentions(_ text: String) -> Int {
        frameMentionsRegex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// Milliseconds since `start`, for timings.
    static func ms(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    private static func stamp() -> String {
        Date().ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    }

    /// The shot's code for a metrics line ("s01_107b_axtca_0470"), or nil.
    static func shot(_ item: Item?) -> String { item?.linkName ?? item?.title ?? "" }
}

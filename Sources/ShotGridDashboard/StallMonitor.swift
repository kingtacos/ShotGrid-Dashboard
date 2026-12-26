import Foundation

/// Logs when the interface stops answering for a moment (Daniel, 2026-10-16: "fix the
/// jank"). A background thread asks the main thread to check in every 50 ms; a check-in
/// later than 150 ms is a stall, logged with how long and what was on screen, so the
/// real hitches in a working session show up in logs/dashboard.log ("stall:").
final class StallMonitor: @unchecked Sendable {
    static let shared = StallMonitor()
    private let threshold: TimeInterval = 0.15
    private var context: () -> String = { "" }
    private var log: (String) -> Void = { _ in }
    private var started = false

    func start(context: @escaping () -> String, log: @escaping (String) -> Void) {
        self.context = context
        self.log = log
        guard !started else { return }
        started = true
        let thread = Thread { [weak self] in self?.watch() }
        thread.name = "StallMonitor"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func watch() {
        while true {
            let sent = Date()
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { answered.signal() }
            // Wait for the main thread; past the threshold, time how long it really took.
            if answered.wait(timeout: .now() + threshold) == .timedOut {
                answered.wait()
                let stalled = Date().timeIntervalSince(sent)
                DispatchQueue.main.async { [self] in
                    Metrics.shared.event("stall", ["ms": Int(stalled * 1000),
                                                   "after_switch_ms": Metrics.shared.millis(since: "ui:switch") ?? -1,
                                                   "after_select_ms": Metrics.shared.millis(since: "ui:select") ?? -1,
                                                   "after_data_ms": Metrics.shared.millis(since: "ui:data") ?? -1,
                                                   "after_run_ms": Metrics.shared.millis(since: "ui:run") ?? -1])
                    log("stall: \(Int(stalled * 1000)) ms · \(context())")
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}

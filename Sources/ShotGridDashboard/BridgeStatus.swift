import SwiftUI

/// Whether the Houdini bridge (Session Tools) can be reached, shown in the toolbar.
/// Checked on launch, when the machine is switched or on "Check Again", and kept
/// current by every Houdini call. The check runs nothing in Houdini (studio pings
/// over PCoIP only when it's been quiet for a minute).
struct BridgeStatus: Equatable {
    /// "connected", "offline" or "unknown" (studio over the relay isn't checked ahead).
    let state: String
    let detail: String?
    let checked: Date

    static func connected() -> BridgeStatus { BridgeStatus(state: "connected", detail: nil, checked: Date()) }
}

extension DashboardStore {
    /// The studio workstation, always (Daniel, 2026-11-06: no This Computer). Kept as one
    /// place so the bridge code can still name its connection.
    nonisolated static var houdiniConnection: String { "studio" }

    func checkBridge(_ connection: String = DashboardStore.houdiniConnection) async {
        guard Build.hasHoudini, !Demo.enabled, !checkingBridge.contains(connection) else { return }
        // A command in flight already answers the question when it returns.
        guard !houdiniBusy else { return }
        checkingBridge.insert(connection)
        defer { checkingBridge.remove(connection) }
        let wasReady = bridge[connection].map { $0.state != "offline" } ?? false
        do {
            let result = try await runHoudini(connection, ["status"]) as? [String: Any]
            let state = result?["state"] as? String ?? "unknown"
            bridge[connection] = BridgeStatus(state: state,
                                              detail: result?["detail"] as? String, checked: Date())
            if state == "offline" {
                startBridgeReconnectPoll(connection)
            } else {
                stopBridgeReconnectPoll(connection)
                if !wasReady && !displaySections.isEmpty {
                    Task { await loadPlayblasts() }
                }
            }
        } catch {
            bridge[connection] = BridgeStatus(state: "offline", detail: error.localizedDescription, checked: Date())
            startBridgeReconnectPoll(connection)
        }
    }

    /// When PCoIP / studio Houdini is offline, ping every 5 seconds until it comes back online.
    func startBridgeReconnectPoll(_ connection: String) {
        guard Build.hasHoudini, !Demo.enabled, bridgePollTasks[connection] == nil else { return }
        bridgePollTasks[connection] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { break }
                guard self.bridge[connection]?.state == "offline" else { break }
                await self.checkBridge(connection)
                if self.bridge[connection]?.state != "offline" { break }
            }
            if !Task.isCancelled { self?.bridgePollTasks[connection] = nil }
        }
    }

    func stopBridgeReconnectPoll(_ connection: String) {
        bridgePollTasks.removeValue(forKey: connection)?.cancel()
    }

    /// Why Houdini buttons for this machine are off, when its bridge is known to be down.
    /// A Houdini request is in flight; one at a time.
    var houdiniBusy: Bool { sending.contains("houdini") }

    /// Why a Houdini button can't be used right now (offline, or busy), else nil. Every
    /// button that needs Houdini disables on this and shows it as its tooltip.
    func houdiniBlocked(_ connection: String) -> String? {
        houdiniOffline(connection) ?? (houdiniBusy ? "Houdini is busy with another request" : nil)
    }

    func houdiniOffline(_ connection: String) -> String? {
        guard Build.hasHoudini else { return "Not in this build" }  // nothing calls Houdini
        guard let status = bridge[connection], status.state == "offline" else { return nil }
        return "\(Self.houdiniPlace(connection)) isn't connected" + (status.detail.map { ": \($0)" } ?? "")
    }
}

/// Status line: a light for the chosen Houdini, with the reason and the machine picker.
struct HoudiniConnectionMenu: View {
    @Environment(DashboardStore.self) private var store
    @AppStorage("houdiniConnection") private var connection = "studio"

    // Houdini only: nothing in the lite build, wherever it's used.
    var body: some View { content.houdiniOnly() }

    @ViewBuilder private var content: some View {
        let status = store.bridge[connection]
        Menu {
            Section(headline(status)) {
                if let detail = status?.detail { Text(detail) }
                if let checked = status?.checked {
                    Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                }
            }
            Button("Check Again") { Task { await store.checkBridge(connection) } }
        } label: {
            // "Studio Houdini connected (PCoIP relay)", as the mockup's status bar says it.
            HStack(spacing: 4) {
                Circle().fill(color(status)).frame(width: 6, height: 6)
                Text(statusText(status)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        // Plain, so it reads as part of the status line.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(headline(status) + (status?.detail.map { ". " + $0 } ?? ""))
        .onChange(of: connection) { _, value in Task { await store.checkBridge(value) } }
    }

    private func headline(_ status: BridgeStatus?) -> String {
        let place = DashboardStore.houdiniPlace(connection)
        if store.checkingBridge.contains(connection) && status == nil { return "Checking \(place)…" }
        switch status?.state {
        case "connected": return "\(place) is connected"
        case "offline": return "\(place) isn't connected"
        case "unknown": return "\(place): connection not checked"
        default: return "\(place): not checked yet"
        }
    }

    private func statusText(_ status: BridgeStatus?) -> String {
        let place = DashboardStore.houdiniPlace(connection)
        switch status?.state {
        case "connected": return "\(place) connected" + (status?.detail.map { " (\($0))" } ?? "")
        case "offline": return "\(place) not answering"
        default: return store.checkingBridge.contains(connection) ? "Checking \(place)…" : "\(place) not checked yet"
        }
    }

    private func icon(_ status: BridgeStatus?) -> String {
        status?.state == "offline" ? "exclamationmark.circle.fill" : "circle.fill"
    }

    private func color(_ status: BridgeStatus?) -> Color {
        switch status?.state {
        case "connected": .green
        case "offline": .orange
        default: .secondary
        }
    }
}

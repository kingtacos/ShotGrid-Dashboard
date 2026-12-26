import SwiftUI

/// Cache and publish from the Details panel (Session Tools T58): read the open
/// scene's elements and cachers, cache the ticked ones in a background hython job
/// (after Save++), and publish them through the studio Animation Publisher. Every
/// action is a click with a confirmation naming the cachers; the inventory
/// question is always asked, never defaulted.

struct SceneCacher: Identifiable, Hashable {
    let path: String
    let name: String
    let element: String?
    let version: String?
    let frames: [Int]
    let written: Bool
    let files: Int
    let bytes: Int64
    let writtenAt: Date?

    var id: String { path }

    init?(_ row: [String: Any]) {
        guard let path = row["path"] as? String else { return nil }
        self.path = path
        name = row["name"] as? String ?? (path as NSString).lastPathComponent
        element = row["element"] as? String
        version = (row["version"] as? String) ?? (row["version"] as? Int).map { String(format: "v%03d", $0) }
        frames = (row["frames"] as? [Any] ?? []).compactMap { ($0 as? Int) ?? ($0 as? Double).map(Int.init) }
        written = row["written"] as? Bool ?? false
        files = row["files"] as? Int ?? 0
        bytes = (row["bytes"] as? Int64) ?? (row["bytes"] as? Int).map(Int64.init) ?? 0
        writtenAt = (row["written_at"] as? String).flatMap(SceneAssets.date)
    }

    /// "v003 · f1001–1072".
    var summary: String {
        var parts: [String] = []
        if let version { parts.append(version) }
        if frames.count == 2 { parts.append("f\(frames[0])–\(frames[1])") }
        return parts.joined(separator: " · ")
    }
}

struct SceneAsset: Identifiable {
    let node: String
    let element: String
    /// False: the element isn't in the shot inventory, so publishing it asks about the inventory.
    let inInventory: Bool?
    let cachers: [SceneCacher]
    var id: String { node }
}

struct SceneAssets {
    let scene: String
    let unsaved: Bool
    /// The shot Houdini's scene belongs to (the pipeline's name, "sq010_0140").
    let shot: String?
    let assets: [SceneAsset]
    /// Cachers that don't belong to an element.
    let other: [SceneCacher]
    let read = Date()
    /// Read from the shot's latest saved .hip without opening it (hip_assets): no
    /// frame ranges, and caching or publishing still needs the scene open.
    let fromFile: Bool
    let fileVersion: Int?

    var allCachers: [SceneCacher] { assets.flatMap(\.cachers) + other }

    init(_ result: [String: Any]) {
        fromFile = result["scene"] == nil && result["hip"] != nil
        scene = (result["scene"] as? String) ?? (result["hip"] as? String) ?? ""
        fileVersion = (result["version"] as? NSNumber)?.intValue
        unsaved = result["unsaved_changes"] as? Bool ?? false
        if let name = result["shot"] as? String {
            shot = name
        } else if let level = result["shot"] as? [String: Any] {
            shot = (level["name"] as? String) ?? (level["code"] as? String)
        } else {
            shot = nil
        }
        assets = (result["assets"] as? [[String: Any]] ?? []).compactMap { row in
            guard let node = row["node"] as? String else { return nil }
            return SceneAsset(node: node, element: row["element"] as? String ?? (node as NSString).lastPathComponent,
                              inInventory: row["in_inventory"] as? Bool,
                              cachers: (row["cachers"] as? [[String: Any]] ?? []).compactMap(SceneCacher.init))
        }
        other = (result["other_cachers"] as? [[String: Any]] ?? []).compactMap(SceneCacher.init)
    }

    static func date(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        plain.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = plain.date(from: text) { return date }
        // cacher rows: "2026-10-13 10:05:00", the workstation's local time.
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return local.date(from: String(text.prefix(19)).replacingOccurrences(of: "T", with: " "))
    }
}

/// A background cache job's last status (cache_status).
struct CacheJob: Equatable {
    /// Per-frame progress while writing (updated at most twice a second).
    struct Progress: Equatable {
        var frame: Int?
        var framesDone = 0
        var framesTotal = 0
        var jobFramesDone = 0
        var jobFramesTotal = 0
        var percent: Double?
        var etaSeconds: Double?
    }

    struct Result: Equatable {
        let path: String
        let ok: Bool
        let errors: [String]
        let seconds: Double?
    }

    let job: String
    var cachers: [String]
    /// "starting", "running", "done", "failed" or "died".
    var state = "starting"
    var current: String?
    var results: [Result] = []
    var pending: [String] = []
    var logTail: String?
    /// Why the whole job failed (the saved scene didn't load).
    var error: String?
    /// "houdini_starting" (~35 s while hython loads the studio plugins),
    /// "loading_scene", "writing" or "finished".
    var phase: String?
    var progress: Progress?
    var elapsed: Double?

    var finished: Bool { ["done", "failed", "died"].contains(state) }
    /// The scene the job cached (a listed job's "hip").
    var hip: String?

    /// A job from cache_status's list (the last run, after a re-read).
    init?(listed row: [String: Any]) {
        guard let job = row["job"] as? String else { return nil }
        let results = (row["results"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        let current = (row["current"] as? String).map { [$0] } ?? []
        self.init(job: job, cachers: results + current + (row["pending"] as? [String] ?? []))
        hip = row["hip"] as? String
        update(row)
    }

    init(job: String, cachers: [String]) {
        self.job = job
        self.cachers = cachers
    }

    /// JSON numbers arrive as Int or Double.
    static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

    mutating func update(_ status: [String: Any]) {
        state = status["state"] as? String ?? state
        current = status["current"] as? String
        pending = status["pending"] as? [String] ?? []
        logTail = status["log_tail"] as? String
        error = status["error"] as? String
        phase = status["phase"] as? String
        elapsed = Self.number(status["elapsed_seconds"])
        if let row = status["progress"] as? [String: Any] {
            func int(_ key: String) -> Int { Self.number(row[key]).map(Int.init) ?? 0 }
            progress = Progress(frame: Self.number(row["frame"]).map { Int($0.rounded()) },  // 1035.999 is f1036
                                framesDone: int("frames_done"), framesTotal: int("frames_total"),
                                jobFramesDone: int("job_frames_done"), jobFramesTotal: int("job_frames_total"),
                                percent: Self.number(row["percent"]), etaSeconds: Self.number(row["eta_seconds"]))
        }
        results = (status["results"] as? [[String: Any]] ?? []).compactMap { row in
            guard let path = row["path"] as? String else { return nil }
            let errors = (row["errors"] as? [String]) ?? (row["errors"] as? String).map { [$0] } ?? []
            return Result(path: path, ok: row["ok"] as? Bool ?? false, errors: errors, seconds: row["seconds"] as? Double)
        }
    }
}

/// A publish waiting on the artist's inventory answer.
struct InventoryQuestion: Identifiable {
    let item: Item
    let cachers: [String]
    let connection: String
    /// Elements that aren't in the shot inventory.
    let elements: [String]
    var id: Int { item.id }
}

extension DashboardStore {
    /// Reads the open scene's elements and cachers. Read-only.
    func readSceneAssets(_ item: Item, connection: String) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't asked"); return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        guard !houdiniBusy else { return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Reading the scene in \(place)…", isProgress: true)
        log("houdini: scene assets on \(connection) for \(item.linkName ?? "")")
        do {
            let result = try await runHoudini(connection, ["assets"]) as? [String: Any] ?? [:]
            let assets = SceneAssets(result)
            sceneAssets[item.id] = assets
            // The last cache run on this scene (Save++ keeps the folder), shown again after a re-read.
            if cacheJobs[item.id] == nil, !assets.scene.isEmpty,
               let listed = try? await runHoudini(connection, ["cachestatus"]) as? [String: Any] {
                let folder = (assets.scene as NSString).deletingLastPathComponent
                let last = (listed["jobs"] as? [[String: Any]] ?? []).compactMap(CacheJob.init(listed:))
                    .first { ($0.hip.map { ($0 as NSString).deletingLastPathComponent }) == folder }
                if let last {
                    cacheJobs[item.id] = last
                    if !last.finished { Task { await followCacheJob(item, last, connection: connection) } }
                }
            }
            notice = Notice(text: "\(assets.allCachers.count) cacher\(assets.allCachers.count == 1 ? "" : "s") in \((assets.scene as NSString).lastPathComponent)")
        } catch {
            notice = Notice(text: "Scene not read: \(error.localizedDescription)", isError: true)
        }
    }

    /// Reads the shot's latest saved scene file without opening it (Houdini's open
    /// scene isn't touched). Read-only, and only on the artist's click: never on
    /// load, refresh, selection or a timer, and never for other shots ahead of time.
    func readSavedScene(_ item: Item, connection: String) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't asked"); return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        guard item.linkType == "Shot", let shotId = item.linkId, !houdiniBusy else { return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        notice = Notice(text: "Reading \(item.shortTitle)'s latest scene file…", isProgress: true)
        log("houdini: saved scene assets on \(connection) for \(item.linkName ?? "") (\(shotId))")
        do {
            let result = try await runHoudini(connection, ["hipassets", String(shotId)]) as? [String: Any] ?? [:]
            if let problem = result["problem"] as? String {
                notice = Notice(text: problem, isError: true)
                return
            }
            let assets = SceneAssets(result)
            sceneAssets[item.id] = assets
            notice = Notice(text: "\(assets.allCachers.count) cacher\(assets.allCachers.count == 1 ? "" : "s") in \((assets.scene as NSString).lastPathComponent) (saved file)")
        } catch {
            notice = Notice(text: "Scene file not read: \(error.localizedDescription)", isError: true)
        }
    }

    /// Whether the scene read for this row is the row's shot, open in Houdini
    /// (Cache and Publish are off otherwise).
    func sceneIsRowShot(_ item: Item) -> Bool {
        guard let read = sceneAssets[item.id], !read.fromFile, let shot = read.shot else { return false }
        return Self.sameShot(shot, item.linkName)
    }

    /// Save++ then cache these cachers in a background job; polls it until it ends.
    func startCache(_ item: Item, cachers: [String], existing: String, connection: String) async {
        guard !Demo.enabled, sceneIsRowShot(item), !cachers.isEmpty, !houdiniBusy else { return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        sending.insert("houdini")
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Saving and starting the cache in \(place)…", isProgress: true)
        log("houdini: cache \(cachers.joined(separator: ",")) on \(connection) (existing: \(existing))")
        var started: CacheJob?
        do {
            let result = try await runHoudini(connection, ["cache"] + cachers + ["--existing", existing]) as? [String: Any] ?? [:]
            if result["started"] as? Bool == true, let job = (result["job"] as? String) ?? (result["job"] as? Int).map(String.init) {
                started = CacheJob(job: job, cachers: result["cachers"] as? [String] ?? cachers)
                // {"saved": path, "version": n} after Save++; nil when nothing needed saving.
                let file = ((result["saved"] as? [String: Any])?["saved"] as? String) ?? (result["saved"] as? String)
                let saved = file.map { " · saved " + ($0 as NSString).lastPathComponent } ?? ""
                notice = Notice(text: "Caching \(cachers.count) in \(place)\(saved)")
            } else {
                let problem = result["problem"] as? String ?? (result["stage"] as? String).map { "stopped at \($0)" } ?? "nothing was started"
                notice = Notice(text: "Cache not started: \(problem)", isError: true)
            }
        } catch {
            notice = Notice(text: "Cache not started: \(error.localizedDescription)", isError: true)
        }
        sending.remove("houdini")
        guard let job = started else { return }
        await followCacheJob(item, job, connection: connection)
    }

    /// Reads a job's status until it ends (the job runs on its own), then reads
    /// the scene again for what's written.
    func followCacheJob(_ item: Item, _ start: CacheJob, connection: String) async {
        var job = start
        cacheJobs[item.id] = job
        let place = Self.houdiniPlace(connection)
        while !job.finished {
            try? await Task.sleep(for: .seconds(1.5))  // progress updates at most twice a second
            guard let status = try? await runHoudini(connection, ["cachestatus", job.job]) as? [String: Any] else { continue }
            job.update(status)
            cacheJobs[item.id] = job
        }
        let failed = job.results.filter { !$0.ok }.count
        notice = Notice(text: job.state == "done" && failed == 0 ? "Cache finished in \(place)"
                        : "Cache \(job.state)\(failed > 0 ? " · \(failed) failed" : "")", isError: job.state != "done" || failed > 0)
        await readSceneAssets(item, connection: connection)  // written state, versions
    }

    /// Publishes through the studio Animation Publisher. Without an inventory answer it
    /// stops at an inventory difference and asks.
    func publishCaches(_ item: Item, cachers: [String], inventory: String? = nil, connection: String) async {
        guard !Demo.enabled, sceneIsRowShot(item), !cachers.isEmpty, !houdiniBusy else { return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let place = Self.houdiniPlace(connection)
        notice = Notice(text: "Publishing \(cachers.count) in \(place)… (the studio publisher can take a few minutes)", isProgress: true)
        log("houdini: publish \(cachers.joined(separator: ",")) on \(connection) (inventory: \(inventory ?? "ask"))")
        do {
            let result = try await runHoudini(connection, ["publish"] + cachers + (inventory.map { ["--inventory", $0] } ?? []))
                as? [String: Any] ?? [:]
            if result["published"] as? Bool == true {
                let versions = (result["versions"] as? [[String: Any]] ?? []).map { row in
                    [row["product_type"] as? String, (row["version"] as? Int).map { String(format: "v%03d", $0) } ?? row["version"] as? String]
                        .compactMap { $0 }.joined(separator: " ")
                }
                publishResults[item.id] = versions.isEmpty ? ["Published"] : versions
                notice = Notice(text: "Published: " + (versions.isEmpty ? "\(cachers.count) caches" : versions.joined(separator: ", ")))
                if let pub = await fetchCachePublishes([item], connection: connection) {
                    for (shotId, list) in pub { pipelinePublishes[shotId] = list }
                }
            } else if result["stage"] as? String == "inventory" {
                let missing = (sceneAssets[item.id]?.assets ?? []).filter { $0.inInventory == false }.map(\.element)
                inventoryQuestion = InventoryQuestion(item: item, cachers: cachers, connection: connection, elements: missing)
                notice = nil
            } else {
                let stage = (result["stage"] as? String).map { " (\($0))" } ?? ""
                notice = Notice(text: "Not published\(stage): \(result["problem"] as? String ?? "unknown problem")", isError: true)
            }
        } catch {
            notice = Notice(text: "Not published: \(error.localizedDescription). Check Houdini before retrying.", isError: true)
        }
    }
}

// MARK: - Views

/// Details panel, shot rows: the scene's cachers with Cache and Publish.
struct SceneCachesPanel: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    @AppStorage("houdiniConnection") private var connection = "studio"
    @State private var picked: Set<String> = []
    @State private var confirmCache = false
    @State private var confirmPublish = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: item.id) { picked = [] }
    }

    private var busy: Bool { store.houdiniBusy }
    private var offline: String? { store.houdiniOffline(connection) }

    @ViewBuilder private var content: some View {
        if let scene = store.sceneAssets[item.id] {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text((scene.scene as NSString).lastPathComponent).font(.caption.weight(.medium)).lineLimit(1)
                    Text((scene.fromFile ? "Saved file, not opened · " : "Open in Houdini · ")
                         + "read \(scene.read.formatted(.relative(presentation: .named)))\(scene.unsaved ? " · unsaved changes" : "")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                readButtons
            }
            if scene.fromFile {
                Label("Read from the saved file. Open this shot's scene in Houdini to cache or publish.",
                      systemImage: "doc.text.magnifyingglass")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !store.sceneIsRowShot(item) {
                Label("Houdini is on \(scene.shot ?? "another shot"), not \(item.shortTitle). Open this shot's scene to cache or publish.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if scene.allCachers.isEmpty {
                Text("No cachers in this scene.").font(.caption).foregroundStyle(.secondary)
            }
            if !scene.allCachers.isEmpty { cacherList(scene) }
            if let job = store.cacheJobs[item.id] { jobView(job) }
            if let published = store.publishResults[item.id] {
                Label("Published: " + published.joined(separator: ", "), systemImage: "checkmark.seal.fill")
                    .font(.caption).foregroundStyle(.green)
            }
            actions(scene)
        } else {
            Text("Lists the scene's cachers. Reading changes nothing.")
                .font(.caption).foregroundStyle(.secondary)
            readButtons
        }
        if let offline {
            Label(offline, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Both reads are clicks only: nothing is read on load, refresh or selection.
    private var readButtons: some View {
        HStack(spacing: 6) {
            Button("Read Open Scene") { Task { await store.readSceneAssets(item, connection: connection) } }
                .help("Reads the scene open in \(DashboardStore.houdiniPlace(connection)): frame ranges, sizes, inventory. Nothing changes.")
            Button("Read Saved Scene") { Task { await store.readSavedScene(item, connection: connection) } }
                .help("Reads \(item.shortTitle)'s latest work scene file without opening it. Houdini's open scene isn't touched.")
        }
        .disabled(busy || offline != nil)
    }

    /// The scene's cachers as one list, a section per element. Select rows (⌘ and ⇧
    /// add to it) and Cache… or Publish… act on them.
    private func cacherList(_ scene: SceneAssets) -> some View {
        let sections = scene.assets.filter { !$0.cachers.isEmpty }
        let headers = sections.count + (scene.other.isEmpty ? 0 : 1)
        return List(selection: $picked) {
            ForEach(sections) { asset in
                Section {
                    ForEach(asset.cachers) { cacherRow($0).tag($0.path) }
                } header: {
                    HStack(spacing: 6) {
                        Text(asset.element)
                        if asset.inInventory == false {
                            Text("Not in shot inventory").foregroundStyle(.orange)
                                .help("Publishing it asks whether to update the shot inventory")
                        }
                    }
                }
            }
            if !scene.other.isEmpty {
                Section("Other cachers") {
                    ForEach(scene.other) { cacherRow($0).tag($0.path) }
                }
            }
        }
        .listStyle(.bordered(alternatesRowBackgrounds: true))
        .environment(\.defaultMinListRowHeight, 22)
        // Rows ~24 pt, section headers with their spacing ~44 pt; scrolls past 360.
        .frame(height: min(CGFloat(scene.allCachers.count) * 24 + CGFloat(headers) * 44 + 8, 360))
    }

    private func cacherRow(_ cacher: SceneCacher) -> some View {
        HStack(spacing: 6) {
            Circle().fill(cacher.written ? Color.green : .orange).frame(width: 7, height: 7)
                .help(cacher.written ? "Written" : "Not written")
            Text(cacher.name).lineLimit(1)
            Text(cacher.summary).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Spacer(minLength: 6)
            Text(cacher.written
                 ? (cacher.bytes > 0 ? ByteCountFormatter.string(fromByteCount: cacher.bytes, countStyle: .file) : "Written")
                    + (cacher.writtenAt.map { " · " + $0.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)) } ?? "")
                 : "Not written")
                .font(.caption).foregroundStyle(cacher.written ? Color.secondary : Color.orange).lineLimit(1)
        }
        .help(cacher.written ? "\(cacher.files) file\(cacher.files == 1 ? "" : "s") · \(cacher.path)" : cacher.path)
    }

    private func names(_ paths: Set<String>, in scene: SceneAssets) -> [String] {
        scene.allCachers.filter { paths.contains($0.path) }.map(\.name)
    }

    @ViewBuilder private func actions(_ scene: SceneAssets) -> some View {
        let chosen = scene.allCachers.filter { picked.contains($0.path) }
        let ready = store.sceneIsRowShot(item) && !busy && offline == nil && !chosen.isEmpty
        let running = store.cacheJobs[item.id].map { !$0.finished } ?? false
        HStack(spacing: 8) {
            Button("Cache…") { confirmCache = true }
                .disabled(!ready || running)
                .help("Saves the scene as a new version (Save++), then caches the selected cachers in the background")
            Button("Publish…") { confirmPublish = true }
                .disabled(!ready || running || chosen.contains { !$0.written })
                .help(chosen.contains { !$0.written } ? "Cache the selected cachers first" : "Publishes the selected caches through the studio Animation Publisher")
            // QC goes after the caches are published; prominent once a publish went through.
            Button {
                Task { await store.openQC(item, connection: connection) }
            } label: {
                Label("Submit QC", systemImage: "film.stack")
            }
            .modifier(Prominent(on: store.publishResults[item.id] != nil))
            .disabled(busy || offline != nil || running)
            .help("Opens Launcher's QC window for \(item.shortTitle) without changing Houdini's shot. You submit it there.")
        }
        .confirmationDialog("Cache \(chosen.count) cacher\(chosen.count == 1 ? "" : "s") in \(DashboardStore.houdiniPlace(connection))?",
                            isPresented: $confirmCache, titleVisibility: .visible) {
            let paths = chosen.map(\.path)
            Button("Cache, Skip Ones Already Written") { run(paths, "skip") }
            Button("Cache as New Versions") { run(paths, "new_version") }
            Button("Cache, Overwrite Written Files", role: .destructive) { run(paths, "overwrite") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(chosen.map(\.name).joined(separator: ", "))\n\nThe scene is saved as a new version first (Save++). Then a background job writes the cache files.")
        }
        .confirmationDialog("Publish \(chosen.count) cache\(chosen.count == 1 ? "" : "s") to ShotGrid?",
                            isPresented: $confirmPublish, titleVisibility: .visible) {
            Button("Publish") {
                let paths = chosen.map(\.path)
                Task { await store.publishCaches(item, cachers: paths, connection: connection) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(chosen.map { "\($0.name) \($0.summary)" }.joined(separator: "\n"))\n\nthe studio Animation Publisher opens in Houdini with exactly these ticked and publishes them. If the shot inventory differs, you'll be asked first.")
        }
    }

    private func run(_ paths: [String], _ existing: String) {
        Task { await store.startCache(item, cachers: paths, existing: existing, connection: connection) }
    }

    @ViewBuilder private func jobView(_ job: CacheJob) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(jobTitle(job)).font(.caption.weight(.semibold))
            if !job.finished { progressBar(job) }
            ForEach(job.results, id: \.path) { result in
                Label {
                    Text(((result.path as NSString).lastPathComponent) + (result.seconds.map { String(format: " · %.0f s", $0) } ?? "")
                         + (result.errors.first.map { " · " + $0 } ?? ""))
                        .lineLimit(2)
                } icon: {
                    Image(systemName: result.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.ok ? Color.green : .red)
                }
                .font(.caption)
            }
            if let error = job.error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if let tail = job.logTail, job.state == "died" {
                Text(tail).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(8).textSelection(.enabled)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    /// Indeterminate while Houdini starts and loads the scene (about 40 s before the
    /// first frame), then frames written across the whole job. The ETA waits for 10
    /// frames: the first ones cook slowly, so early estimates run high.
    @ViewBuilder private func progressBar(_ job: CacheJob) -> some View {
        let elapsed = job.elapsed.map { " · \(Self.duration($0))" } ?? ""
        switch job.phase {
        case "writing":
            if let p = job.progress, p.jobFramesTotal > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    ProgressView(value: Double(p.jobFramesDone), total: Double(p.jobFramesTotal))
                    Text([p.frame.map { "f\($0)" }, "\(p.framesDone)/\(p.framesTotal) frames of this cacher",
                          p.percent.map { String(format: "%.0f%%", $0) }, p.jobFramesDone >= 10 ? p.etaSeconds.map { "about \(Self.duration($0)) left" } : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                }
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        case "loading_scene":
            VStack(alignment: .leading, spacing: 2) {
                ProgressView().progressViewStyle(.linear)
                Text("Loading the saved scene\(elapsed)").font(.caption2).foregroundStyle(.secondary)
            }
        default:  // houdini_starting, or no phase yet
            VStack(alignment: .leading, spacing: 2) {
                ProgressView().progressViewStyle(.linear)
                Text("Starting Houdini in the background (loads the studio plugins, about 40 s)\(elapsed)")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "45 s", "2 min 10 s".
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s) s" : "\(s / 60) min" + (s % 60 > 0 ? " \(s % 60) s" : "")
    }

    private func jobTitle(_ job: CacheJob) -> String {
        let total = job.cachers.count
        switch job.state {
        case "done": return "Cache job \(job.job) done · \(job.results.filter(\.ok).count) of \(total) written"
        case "failed": return "Cache job \(job.job) failed"
        case "died": return "Cache job \(job.job) stopped unexpectedly"
        default:
            let current = job.current.map { " · " + ($0 as NSString).lastPathComponent } ?? ""
            return "Caching \(job.results.count + 1) of \(total)\(current)"
        }
    }
}

/// The next button to press, in the accent colour.
struct Prominent: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.glassButton(prominent: true) } else { content }
    }
}

/// The inventory question: three plain buttons, none of them the default, so
/// Return can't answer it.
struct InventoryQuestionSheet: View {
    @Environment(DashboardStore.self) private var store
    let question: InventoryQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("The shot inventory differs").font(.headline)
            Text(question.elements.isEmpty
                 ? "the studio publisher reports elements that aren't in \(question.item.shortTitle)'s shot inventory."
                 : "Not in \(question.item.shortTitle)'s shot inventory: \(question.elements.joined(separator: ", ")).")
                .fixedSize(horizontal: false, vertical: true)
            Text("Publish and leave the inventory as it is, or update the shot inventory with the new elements? The publisher is waiting in Houdini.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") {
                    store.inventoryQuestion = nil
                    store.notice = Notice(text: "Not published. the studio publisher is still open in Houdini; close it there.")
                }
                Spacer()
                Button("Publish, Leave Inventory") { answer("skip") }
                Button("Update Shot Inventory") { answer("update") }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func answer(_ inventory: String) {
        let q = question
        store.inventoryQuestion = nil
        Task { await store.publishCaches(q.item, cachers: q.cachers, inventory: inventory, connection: q.connection) }
    }
}

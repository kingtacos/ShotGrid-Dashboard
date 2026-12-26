import Foundation

/// "Published" from the studio pipeline database, which is immediate (Daniel, 2026-10-15). ShotGrid's
/// PublishEvents come from a studio sync that ran 45+ minutes behind on 1255; Session
/// Tools' `cache_publishes` reads Studio directly (bed93b1). When Houdini is up it
/// decides; when Studio has a publish ShotGrid doesn't yet, the line reads
/// "Published · ShotGrid pending"; with Houdini away, ShotGrid alone, as before.
struct PipelinePublish: Equatable {
    var asset: String
    var element: String
    var version: Int
    var publishedAt: Date

    init?(_ json: [String: Any]) {
        guard let element = json["element"] as? String,
              let at = (json["published_epoch"] as? NSNumber).map({ Date(timeIntervalSince1970: $0.doubleValue) }) else { return nil }
        self.element = element
        asset = json["asset"] as? String ?? element
        version = (json["version"] as? NSNumber)?.intValue ?? 0
        publishedAt = at
    }

    /// Newest publish per asset (the task's tag names an asset).
    static func byAsset(_ list: [PipelinePublish]) -> [String: PipelinePublish] {
        var out: [String: PipelinePublish] = [:]
        for p in list where out[p.asset].map({ p.publishedAt > $0.publishedAt }) ?? true { out[p.asset] = p }
        return out
    }
}

extension DashboardStore {
    /// One call for many shots: the pipeline's newest cache publishes, for the tagged assets.
    func fetchCachePublishes(_ items: [Item], connection: String) async -> [Int: [PipelinePublish]]? {
        var shots: [Int: [String]] = [:]
        for item in items where item.linkType == "Shot" {
            guard let id = item.linkId else { continue }
            shots[id, default: []].append(contentsOf: runAssets(item))
        }
        guard !shots.isEmpty else { return [:] }
        let args = shots.keys.sorted().map { id -> [String: Any] in
            ["shotgrid_id": id, "fx_assets": Array(Set(shots[id] ?? [])).sorted(), "step": "fx"]
        }
        guard let result = try? await callHoudini(connection, "cache_publishes", ["shots": args]) else { return nil }
        var found: [Int: [PipelinePublish]] = [:]
        for row in result["shots"] as? [[String: Any]] ?? [] {
            guard let id = (row["shotgrid_id"] as? NSNumber)?.intValue, row["error"] == nil else { continue }
            found[id] = (row["publishes"] as? [[String: Any]] ?? []).compactMap(PipelinePublish.init)
        }
        return found
    }

    /// The lists' cache lines with pipeline publishes: a tag ShotGrid hasn't caught up
    /// with (either missing, or with a newer Studio publish than ShotGrid's) reads as
    /// published, "ShotGrid pending".
    func applyingPipelinePublishes(_ lines: [CheckLine], for item: Item) -> [CheckLine] {
        guard let shot = item.linkId, let publishes = pipelinePublishes[shot], !publishes.isEmpty else { return lines }
        let newest = PipelinePublish.byAsset(publishes)
        return lines.map { line in
            guard line.kind == "cache", ["missing", "stale", "ok"].contains(line.state) else { return line }
            let alias = overrideKey(item, line).flatMap { checkOverrides[$0]?.publishedAs }
            guard let p = newest[line.label] ?? alias.flatMap({ newest[$0] }) else { return line }
            if line.state != "missing",
               let sgAt = line.at.flatMap(DateParsing.timestamp),
               p.publishedAt <= sgAt.addingTimeInterval(5) {
                return line
            }
            return CheckLine(label: line.label, state: "ok",
                             detail: String(format: "Published v%03d · ShotGrid pending", p.version), kind: line.kind,
                             at: p.publishedAt.ISO8601Format())
        }
    }
}

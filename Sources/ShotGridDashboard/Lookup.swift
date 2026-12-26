import Foundation
import SwiftUI

/// A looked-up shot or asset: who has its FX task, and whether that's you.
struct LookupInfo: Codable, Hashable {
    let mine: Bool
    let fxArtists: [String]
}

/// A shot or asset in the project, from ⌘K's ShotGrid search (`sgdata.py --find`).
struct FoundEntity: Codable, Hashable, Identifiable {
    let type: String
    let id: Int
    let code: String
    let episode: String?
    var assetType: String? = nil
    let fxArtists: [String]
    let fxStatus: String?
    let fxStatusName: String?
    let mine: Bool
    /// Your finished work (`--past-work`): the thumbnail file and when the task last changed.
    var thumb: String? = nil
    var finished: String? = nil
    /// The shot's hover-scrub strip, and the FX elements tagged on the task.
    var filmstrip: String? = nil
    var tags: [String]? = nil

    var key: String { "\(type)/\(id)" }

    var finishedDate: Date? { finished.flatMap(DateParsing.timestamp) }
}

extension FoundEntity {
    /// A shot or asset named by a link (the inbox's note), for openFound: the rest is
    /// filled in when it's looked up.
    init?(_ link: LinkRef) {
        guard ["Shot", "Asset"].contains(link.type), let name = link.name else { return nil }
        self.init(type: link.type, id: link.id, code: name, episode: nil, fxArtists: [], fxStatus: nil,
                  fxStatusName: nil, mine: false)
    }
}

private struct FindResult: Codable { let results: [FoundEntity] }

/// Project-wide lookup: any shot or asset in the configured project, found
/// from ⌘K and shown read-only in the Details panel. One search or one shot at a time,
/// only on Daniel's typing or click; nothing on load, refresh or a timer.
extension DashboardStore {
    /// One ShotGrid search by code (the app debounces typing before calling).
    func findInProject(_ text: String) async throws -> [FoundEntity] {
        if Demo.enabled { return Demo.find(text, in: displaySections) }
        let started = Date()
        let results = try await sg.findEntities(text)
        log("find “\(text)”: \(results.count) in \(Self.seconds(since: started))")
        return results
    }

    private var pastWorkURL: URL { root.appendingPathComponent("cache/past_work.json") }

    /// ⌘K opened: your finished work from the last copy at once, and a fresh copy from
    /// ShotGrid when that's over half an hour old (one query; thumbnails are cached).
    func loadPastWork() {
        if Demo.enabled {
            // The demo's own shots, as if finished a week apart.
            if pastWork.isEmpty {
                pastWork = Demo.project(displaySections).filter(\.found.mine).enumerated().map { index, pair in
                    var found = pair.found
                    found.thumb = pair.item.thumb
                    found.filmstrip = pair.item.filmstrip
                    found.tags = pair.item.fxTags
                    found.finished = Date().addingTimeInterval(-Double(index) * 7 * 86_400).ISO8601Format()
                    return found
                }
            }
            return
        }
        if pastWork.isEmpty, let data = try? Data(contentsOf: pastWorkURL),
           let saved = try? JSONDecoder().decode(FindResult.self, from: data) {
            pastWork = saved.results
            // A copy from before --past-work sent elements (tags) is fetched again at once.
            pastWorkFetched = saved.results.contains { $0.tags != nil }
                ? (try? pastWorkURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate : nil
        }
        guard !pastWorkFetching, Date().timeIntervalSince(pastWorkFetched ?? .distantPast) > 30 * 60 else { return }
        pastWorkFetching = true
        Task {
            defer { pastWorkFetching = false }
            let started = Date()
            do {
                let results = try await sg.pastWork()
                pastWork = results
                pastWorkFetched = Date()
                let url = pastWorkURL
                Task.detached(priority: .utility) {
                    if let encoded = try? JSONEncoder().encode(FindResult(results: results)) {
                        try? encoded.write(to: url, options: .atomic)
                    }
                }
                log("past work: \(pastWork.count) in \(Self.seconds(since: started))")
            } catch {
                log("past work failed: \(error.localizedDescription)")
            }
        }
    }

    /// The Done tab: your finished shot or asset in the Details panel, as a lookup
    /// (never its list row: the tab stays up).
    func openPast(_ found: FoundEntity) {
        // Leave Inbox/Done immediately so the Details panel's LookupLoading state is visible right away
        // instead of looking unresponsive for 3-4 seconds while ShotGrid answers.
        let list = Demo.defaults.string(forKey: ListID.key) ?? "ready"
        if list == ListID.inbox || list == ListID.review {
            let target = Demo.defaults.string(forKey: "lastList") ?? "ready"
            selectedRows[target] = []
            ListID.show(target)
        }
        lookupPending = found
        showDetails = true
        Task {
            do {
                let item = try await loadLookup(found)
                guard lookupPending == found else { return }
                lookupPending = nil
                lookup = item
            } catch {
                if lookupPending == found { lookupPending = nil }
                notice = Notice(text: "Couldn't open \(found.code): \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// Row in your lists for this shot or asset, if it's there (FX task first).
    func listRow(for type: String, _ id: Int) -> (section: PageSection, item: Item)? {
        let rows = displaySections.flatMap { section in
            section.items.filter { $0.linkType == type && $0.linkId == id }.map { (section, $0) }
        }
        return rows.first { $0.1.taskName?.lowercased() == "fx" } ?? rows.first
    }

    /// Opens a found shot: its row when it's in your lists, otherwise a read-only
    /// lookup in the Details panel. ⌘Return also opens the viewer, ⇧Return Quick Look.
    func openFound(_ found: FoundEntity, viewer: Bool = false, quickLook: Bool = false) {
        rememberLookup(found)
        if let (section, item) = listRow(for: found.type, found.id), reveal(item, in: section.id) {
            if viewer { openMedia(for: item) } else if quickLook { self.quickLook = true }
            return
        }
        // Leave Inbox/Done immediately so the Details panel's LookupLoading state is visible right away
        // instead of looking unresponsive for 3-4 seconds while ShotGrid answers.
        let list = Demo.defaults.string(forKey: ListID.key) ?? "ready"
        if list == ListID.inbox || list == ListID.review {
            let target = Demo.defaults.string(forKey: "lastList") ?? "ready"
            selectedRows[target] = []
            ListID.show(target)
        }
        lookupPending = found
        showDetails = true
        Task {
            do {
                let item = try await loadLookup(found)
                guard lookupPending == found else { return }  // another lookup since
                lookupPending = nil
                showLookup(item)
                if viewer { openMedia(for: item) } else if quickLook { self.quickLook = true }
            } catch {
                if lookupPending == found { lookupPending = nil }
                notice = Notice(text: "Couldn't open \(found.code): \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// Shows a looked-up item in the Details panel; the list's own selection is
    /// cleared so Space, Return and the menus act on the lookup.
    func showLookup(_ item: Item) {
        let list = Demo.defaults.string(forKey: ListID.key) ?? "ready"
        if list == ListID.inbox || list == ListID.review { ListID.show(Demo.defaults.string(forKey: "lastList") ?? "ready") }
        let shown = Demo.defaults.string(forKey: ListID.key) ?? "ready"
        selectedRows[shown] = []
        lookup = item
        showDetails = true
    }

    func closeLookup() {
        lookup = nil
        lookupPending = nil
    }

    private func loadLookup(_ found: FoundEntity) async throws -> Item {
        if Demo.enabled { return Demo.lookup(found, in: displaySections) }
        let started = Date()
        let item = try await sg.lookup(entityType: found.type, entityId: found.id)
        log("lookup \(found.code): \(item.notes?.count ?? 0) notes in \(Self.seconds(since: started))")
        return item
    }

    /// Recent lookups, newest first, shown in ⌘K before you type. On this Mac only.
    var recentLookups: [FoundEntity] {
        guard let data = Demo.defaults.data(forKey: "recentLookups") else { return [] }
        return (try? JSONDecoder().decode([FoundEntity].self, from: data)) ?? []
    }

    private func rememberLookup(_ found: FoundEntity) {
        let list = [found] + recentLookups.filter { $0.key != found.key }
        if let data = try? JSONEncoder().encode(Array(list.prefix(8))) {
            Demo.defaults.set(data, forKey: "recentLookups")
        }
    }
}

extension Demo {
    /// Made-up project for ⌘K in demo and test mode: the demo shots, plus
    /// "other artist" copies of them numbered 9000 and up, so a search can find
    /// shots that aren't in your lists.
    static func project(_ sections: [PageSection]) -> [(found: FoundEntity, item: Item)] {
        var seen = Set<String>()
        var out: [(FoundEntity, Item)] = []
        for item in sections.flatMap(\.items) where item.linkType != nil && item.linkId != nil {
            guard seen.insert("\(item.linkType!)/\(item.linkId!)").inserted else { continue }
            out.append((FoundEntity(type: item.linkType!, id: item.linkId!, code: item.linkName ?? "", episode: item.episode,
                                    fxArtists: ["Demo Artist"], fxStatus: item.status, fxStatusName: item.statusName, mine: true), item))
        }
        let others = ["Morgan Diaz", "Sam Okafor", "Jordan Lee"]
        let copies = out.filter { $0.0.type == "Shot" }.sorted { ($0.1.notes?.count ?? 0) > ($1.1.notes?.count ?? 0) }.prefix(6).enumerated().compactMap { index, pair -> (FoundEntity, Item)? in
            let (found, item) = pair
            let code = String(found.code.dropLast(4)) + String(9000 + index * 10)
            let artist = others[index % others.count]
            guard var json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(item))) as? [String: Any] else { return nil }
            json["id"] = 900_000 + index
            json["linkId"] = 90_000 + index
            json["linkName"] = code
            json["title"] = code
            json["status"] = "ip"
            json["statusName"] = "In Progress"
            json["nextStep"] = ["text": "Not assigned to you", "tone": "info",
                                "detail": "FX: \(artist) · In Progress",
                                "checklist": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(item.nextStep?.checklist ?? []))) ?? []]
            json["lookup"] = ["mine": false, "fxArtists": [artist]]
            guard let data = try? JSONSerialization.data(withJSONObject: json),
                  let copy = try? JSONDecoder().decode(Item.self, from: data) else { return nil }
            return (FoundEntity(type: "Shot", id: 90_000 + index, code: code, episode: item.episode,
                                fxArtists: [artist], fxStatus: "ip", fxStatusName: "In Progress", mine: false), copy)
        }
        return out + copies
    }

    static func find(_ text: String, in sections: [PageSection]) -> [FoundEntity] {
        let words = text.lowercased().split(separator: " ")
        return project(sections).map(\.found)
            .filter { found in words.allSatisfy { found.code.lowercased().contains($0) } }
            .prefix(16).map { $0 }
    }

    static func lookup(_ found: FoundEntity, in sections: [PageSection]) -> Item {
        let project = project(sections)
        return (project.first { $0.found.key == found.key } ?? project[0]).item
    }
}

/// Top of the Details panel for a lookup: says it isn't one of your rows and
/// closes back to the list's selection. Quiet on purpose: one glass line, no accent.
struct LookupBanner: View {
    @Environment(DashboardStore.self) private var store
    let lookup: LookupInfo

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            Text(lookup.mine ? "Your task, not in your lists" : "Looked up · not assigned to you")
                .font(.caption.weight(.medium))
            Spacer(minLength: 4)
            Button { store.closeLookup() } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close the lookup (selecting a row also closes it)")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .glass(in: Capsule())
        .help(Build.hasHoudini ? "Notes, History, the viewer and Quick Look work, and ⋯ sets Houdini to it or opens your latest scene for it; statuses, replies and runs are for your own shots." : "Notes, History, the viewer and Quick Look work; statuses and replies are for your own shots")
    }
}

/// The Details panel while a lookup is fetched (one shot, a few seconds).
struct LookupLoading: View {
    let found: FoundEntity

    var body: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Looking up \(found.code)…").font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

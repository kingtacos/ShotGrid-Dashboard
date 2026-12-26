import SwiftUI

/// Searching your finished work, shared by ⌘K's "Your finished work" and the Done tab's
/// search and its suggestions, so the two match the same way (Daniel, 2026-10-29).
enum PastWorkSearch {
    /// What a search looks at: name, episode, asset type and the FX elements.
    static func text(_ past: FoundEntity) -> String {
        ([past.code, past.episode, past.assetType] + (past.tags ?? []).map(Optional.some))
            .compactMap { $0?.lowercased() }.joined(separator: " ")
    }

    static func words(_ query: String) -> [String] {
        query.lowercased().split(separator: " ").map(String.init)
    }

    /// Every word typed is somewhere in the item (all of them when nothing's typed).
    static func matches(_ query: String, in items: [FoundEntity]) -> [FoundEntity] {
        let words = words(query)
        guard !words.isEmpty else { return items }
        return items.filter { past in
            let text = text(past)
            return words.allSatisfy { text.contains($0) }
        }
    }

    enum Suggestion: Identifiable, Hashable {
        case element(String, count: Int)
        case episode(String, count: Int)
        case item(FoundEntity)

        var id: String {
            switch self {
            case .element(let name, _): "element/\(name)"
            case .episode(let name, _): "episode/\(name)"
            case .item(let past): "item/\(past.key)"
            }
        }
    }

    /// As you type: elements and episodes whose name contains it (most used first), then
    /// shots and assets that match. Names starting with what's typed come first.
    static func suggestions(_ query: String, in items: [FoundEntity], limit: Int = 8) -> [Suggestion] {
        let typed = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return [] }
        func counted(_ names: [String]) -> [(String, Int)] {
            Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
                .filter { $0.key.lowercased().contains(typed) }
                .sorted { a, b in
                    let sa = a.key.lowercased().hasPrefix(typed), sb = b.key.lowercased().hasPrefix(typed)
                    return sa != sb ? sa : a.value != b.value ? a.value > b.value : a.key < b.key
                }
        }
        let elements = counted(items.flatMap { $0.tags ?? [] }).prefix(3).map { Suggestion.element($0.0, count: $0.1) }
        let episodes = counted(items.compactMap(\.episode)).prefix(2).map { Suggestion.episode($0.0, count: $0.1) }
        let found = matches(query, in: items).sorted { a, b in
            let sa = a.code.lowercased().contains(typed), sb = b.code.lowercased().contains(typed)
            return sa && !sb
        }
        let rest = max(limit - elements.count - episodes.count, 3)
        return elements + episodes + found.prefix(rest).map(Suggestion.item)
    }
}

/// One finished shot or asset as a row: thumbnail, name, type and episode, status, and
/// when it was last touched. ⌘K's "Your finished work" and the Done search's suggestions.
struct PastWorkRow: View {
    @Environment(DashboardStore.self) private var store
    let past: FoundEntity
    var showStatus = true

    var body: some View {
        HStack(spacing: 10) {
            Thumbnail(url: past.thumb.map { store.root.appendingPathComponent($0) }, width: 48, radius: 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(past.code).fontWeight(.medium).lineLimit(1)
                Text(([past.type == "Asset" ? (past.assetType ?? "Asset") : nil, past.episode] + (past.tags ?? []).map(Optional.some))
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if showStatus, let status = past.fxStatus {
                StatusPill(code: status, name: past.fxStatusName)
            }
            Text(past.finishedDate.map { SectionTable.relativeText($0) } ?? "")
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 90, alignment: .trailing)
        }
    }
}

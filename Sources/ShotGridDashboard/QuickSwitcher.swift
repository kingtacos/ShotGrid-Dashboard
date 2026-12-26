import SwiftUI

/// ⌘K: type part of a shot or asset name to find it in any list, or anywhere in
/// the project. Your lists answer first; when nothing in them matches, one ShotGrid
/// search by code runs after a pause in typing (Lookup.swift). With matches in your
/// lists, the last row searches the project on Return. Empty: your recent lookups, then
/// your finished work, newest first, which typing also matches at once (Lookup.swift).
/// Return goes to its row (or opens a lookup), ⌘Return the viewer, ⇧Return Quick Look; Esc closes.
struct QuickSwitcher: View {
    @Environment(DashboardStore.self) private var store
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    /// ShotGrid results for `searchedFor` (the query when the search ran).
    @State private var found: [FoundEntity] = []
    @State private var searchedFor: String?
    @State private var searching = false
    @State private var searchFailed: String?
    @State private var search: Task<Void, Never>?

    struct Match: Identifiable {
        let section: PageSection
        let item: Item
        var id: String { "\(section.id)/\(item.entityKind)/\(item.id)" }
    }

    enum Entry: Identifiable {
        case row(Match)
        case found(FoundEntity)
        /// Yours and Final, from `--past-work`.
        case past(FoundEntity)
        case searchProject

        var id: String {
            switch self {
            case .row(let match): "row/\(match.id)"
            case .found(let found): "found/\(found.key)"
            case .past(let found): "past/\(found.key)"
            case .searchProject: "searchProject"
            }
        }
    }

    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    private var matches: [Match] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let all = store.displaySections.flatMap { section in section.items.map { Match(section: section, item: $0) } }
        let found = all.filter { match in
            let text = [match.item.linkName, match.item.title, match.item.taskName, match.item.episode]
                .compactMap { $0?.lowercased() }.joined(separator: " ")
            return words.allSatisfy { text.contains($0) }
        }
        // Names that start with what was typed (after the episode prefix) first.
        return found.sorted { a, b in
            let aStarts = a.item.shortTitle.lowercased().hasPrefix(words[0])
            let bStarts = b.item.shortTitle.lowercased().hasPrefix(words[0])
            return aStarts && !bStarts
        }.prefix(12).map { $0 }
    }

    /// Your finished work matching every word typed (all of it before you type).
    private var pastMatches: [FoundEntity] { PastWorkSearch.matches(query, in: store.pastWork) }

    private func entries(_ local: [Match], _ past: [FoundEntity]) -> [Entry] {
        if trimmed.isEmpty {
            let recent = store.recentLookups
            let shown = Set(recent.map(\.key))
            return recent.map(Entry.found) + past.filter { !shown.contains($0.key) }.map(Entry.past)
        }
        // A shot or asset shows once: your row, else your finished work, else the project's.
        var listed = Set(local.compactMap { m in m.item.linkId.map { "\(m.item.linkType ?? "")/\($0)" } })
        var out = local.map(Entry.row)
        let pastShown = past.filter { !listed.contains($0.key) }.prefix(20)
        out += pastShown.map(Entry.past)
        listed.formUnion(pastShown.map(\.key))
        if searchedFor == trimmed {
            out += found.filter { !listed.contains($0.key) }.map(Entry.found)
        } else if !out.isEmpty && trimmed.count >= 3 {
            out.append(.searchProject)
        }
        return out
    }

    var body: some View {
        let local = matches
        let past = pastMatches
        let results = entries(local, past)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Go to shot or asset", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { go(results, modifiers: NSEvent.modifierFlags) }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(results.count - 1, 0)); return .handled }
                    .onKeyPress(.escape) { store.switcherOpen = false; return .handled }
                    .onChange(of: query) { _, _ in
                        highlighted = 0
                        queryChanged(localCount: matches.count + pastMatches.count)
                    }
                if searching { ProgressView().controlSize(.small) }
            }
            .padding(14)
            if !results.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, entry in
                            if let title = header(results, index) {
                                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 10).padding(.top, index == 0 ? 2 : 8).padding(.bottom, 2)
                            }
                            row(entry, highlighted: index == highlighted)
                                .contentShape(Rectangle())
                                .onTapGesture { highlighted = index; go(results, modifiers: []) }
                        }
                    }
                    .padding(6)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 460)
                .fixedSize(horizontal: false, vertical: true)
                Divider()
                Text("Return: go to row or look up   ⌘Return: viewer   ⇧Return: Quick Look   Esc: close")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .padding(.vertical, 6)
            } else if !trimmed.isEmpty {
                Divider()
                Text(emptyText).font(.callout).foregroundStyle(.secondary).padding(14)
            }
        }
        .frame(width: 560)
        .glass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .onAppear {
            store.loadPastWork()
            if let seed = store.switcherSeed { query = seed; store.switcherSeed = nil }
        }
        .onDisappear { search?.cancel() }
        .task {
            // Focus once the field is in the window: setting it on appear was too
            // early, so typing needed a click first.
            for _ in 0..<10 where !focused {
                try? await Task.sleep(for: .milliseconds(30))
                focused = true
            }
        }
    }

    private var emptyText: String {
        if let searchFailed { return "Couldn't search \(store.projectName): \(searchFailed)" }
        if searching || (searchedFor != trimmed && trimmed.count >= 3) { return "Searching \(store.projectName)…" }
        if trimmed.count < 3 { return "Nothing in your lists matches “\(trimmed)”. Type 3 characters to search \(store.projectName)." }
        return "Nothing in \(store.projectName) matches “\(trimmed)”"
    }

    /// Section titles: "Recent lookups" before you type; "Your finished work"; "In <project>"
    /// above ShotGrid results under your rows.
    private func header(_ results: [Entry], _ index: Int) -> String? {
        if case .past = results[index] {
            if index > 0, case .past = results[index - 1] { return nil }
            return "Your finished work"
        }
        guard case .found = results[index] else { return nil }
        if index > 0, case .found = results[index - 1] { return nil }
        return trimmed.isEmpty ? "Recent lookups" : "In \(store.projectName)"
    }

    /// Typing: a ShotGrid search only when your lists have nothing, after a pause,
    /// and at most one at a time (a newer query cancels the wait for an older one).
    private func queryChanged(localCount: Int) {
        search?.cancel()
        searchFailed = nil
        if searchedFor != trimmed { found = []; searchedFor = nil; searching = false }
        guard localCount == 0, trimmed.count >= 3 else { return }
        runSearch(after: .milliseconds(450))
    }

    private func runSearch(after delay: Duration = .zero) {
        let text = trimmed
        search?.cancel()
        search = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            searching = true
            defer { if trimmed == text { searching = false } }
            do {
                let results = try await store.findInProject(text)
                guard !Task.isCancelled, trimmed == text else { return }
                found = results
                searchedFor = text
            } catch {
                guard trimmed == text else { return }
                searchFailed = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func row(_ entry: Entry, highlighted: Bool) -> some View {
        Group {
            switch entry {
            case .row(let match): listRow(match)
            case .found(let found): foundRow(found)
            case .past(let found): PastWorkRow(past: found)
            case .searchProject:
                Label("Search \(store.projectName) for “\(trimmed)”", systemImage: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 3)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(highlighted ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func listRow(_ match: Match) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(match.item.versionHeadline?.shot ?? match.item.shortTitle).fontWeight(.medium)
                    if let step = match.item.versionHeadline?.rest ?? match.item.taskName {
                        Text(step).foregroundStyle(.secondary)
                    }
                }
                if let step = match.item.nextStep?.text {
                    Text(step).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            StatusPill(code: match.item.status, name: match.item.statusName)
            Text(ContentView.shortTitle(match.section)).font(.caption).foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
        }
    }

    /// A project shot: its code, who has FX and the FX status. No accent: these aren't your rows.
    private func foundRow(_ found: FoundEntity) -> some View {
        let inLists = store.listRow(for: found.type, found.id) != nil
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(found.code).fontWeight(.medium).lineLimit(1)
                Text([found.type == "Asset" ? (found.assetType ?? "Asset") : nil, found.episode]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let status = found.fxStatus {
                StatusPill(code: status, name: found.fxStatusName)
            }
            HStack(spacing: 4) {
                if let artist = found.fxArtists.first, !found.mine { Avatar(name: artist, size: 14) }
                Text(found.mine ? (inLists ? "Your list" : "Yours") : found.fxArtists.first ?? "No FX artist")
                    .lineLimit(1)
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(width: 130, alignment: .trailing)
        }
    }

    private func go(_ results: [Entry], modifiers: NSEvent.ModifierFlags) {
        guard results.indices.contains(highlighted) else { return }
        let kind = switch results[highlighted] {
        case .row: "your_lists"; case .found: "project"; case .past: "past_work"; case .searchProject: "search"
        }
        Metrics.shared.click("go_to_shot", ["result": kind, "position": highlighted])
        switch results[highlighted] {
        case .row(let match):
            store.switcherOpen = false
            store.reveal(match.item, in: match.section.id)
            if modifiers.contains(.command) {
                store.openMedia(for: match.item)
            } else if modifiers.contains(.shift) {
                store.quickLook = true
            }
        case .found(let found), .past(let found):
            store.switcherOpen = false
            store.openFound(found, viewer: modifiers.contains(.command), quickLook: modifiers.contains(.shift))
        case .searchProject:
            runSearch()
        }
    }
}

import SwiftUI

/// The Done tab (Daniel, 2026-10-29: "a tab where I can browse past work, with search
/// and good filters"): your Final shots and assets as a grid of thumbnails, with a
/// search, Shots/Assets, episode, when and sort. Picking one shows it in the Details
/// panel as a lookup (notes, history, playblasts, Open Scene). Data: `--past-work`,
/// one ShotGrid query, refreshed when the tab opens and the copy is half an hour old.
struct PastWorkView: View, Equatable {
    static func == (a: Self, b: Self) -> Bool { a.isActive == b.isActive }
    @Environment(DashboardStore.self) private var store
    let isActive: Bool
    @AppStorage("detailsPanelWidth") private var detailWidth: Double = 300

    @State private var query = ""
    @AppStorage("doneKind") private var kind = Kind.all
    @AppStorage("doneEpisode") private var episode = ""
    /// One FX element (the task's tags, e.g. lantern_glow_a), or "" for all.
    @AppStorage("doneElement") private var element = ""
    @AppStorage("doneWhen") private var when = When.any
    @AppStorage("doneOrder") private var sort = Sort.name
    @FocusState private var searchFocused: Bool
    /// The search's suggestions (PastWorkSearch): the highlighted one, and hidden after a pick or Esc.
    @State private var suggestion = 0
    @State private var suggestionsHidden = false

    enum Kind: String, CaseIterable { case all = "All", shots = "Shots", assets = "Assets" }
    enum When: String, CaseIterable {
        case any = "Any Time", week = "Past Week", month = "Past Month", quarter = "Past 3 Months", older = "Older"
    }
    /// Order inside each episode (Daniel: by episode, not time).
    enum Sort: String, CaseIterable { case name = "Name", newest = "Newest" }

    var body: some View {
        let shown = filtered
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ListHeader(title: "Done", summary: summary(shown))
                Divider()
                filterBar
                Divider()
                grid(shown)
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            if store.showDetails {
                Divider()
                Group {
                    if let pending = store.lookupPending {
                        LookupLoading(found: pending)
                    } else if let item = store.lookup {
                        NotesPanel(item: item)
                    } else {
                        ContentUnavailableView("Pick a shot or asset", systemImage: "square.grid.2x2",
                                               description: Text("Its notes, history and playblasts show here."))
                    }
                }
                .frame(width: detailWidth)
                .frame(maxHeight: .infinity)
                .background(PanelStyle.panel)
                .clipped()
            }
        }
        .onChange(of: isActive, initial: true) { _, active in
            if active { store.loadPastWork() }
            if active, let seed = store.doneSearchSeed {
                store.doneSearchSeed = nil
                query = seed
                searchFocused = true
            }
        }
    }

    // MARK: Filters

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search name, episode or element", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onChange(of: query) { _, _ in suggestion = 0; suggestionsHidden = false }
                    .onKeyPress(.downArrow) { suggestion = min(suggestion + 1, max(suggestions.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { suggestion = max(suggestion - 1, 0); return .handled }
                    .onKeyPress(.escape) {
                        guard showingSuggestions else { return .ignored }
                        suggestionsHidden = true
                        return .handled
                    }
                    .onSubmit {
                        if showingSuggestions, suggestions.indices.contains(suggestion) { pick(suggestions[suggestion]) }
                    }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                }
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 12).frame(height: 28)
            // Fixed: a flexible field gave way when Clear appeared and shifted the filters.
            .frame(width: 260)
            .glass(in: Capsule())
            .overlay(alignment: .topLeading) {
                if showingSuggestions { suggestionList.offset(y: 34) }
            }
            .zIndex(1)
            GlassSegmented(options: Kind.allCases.map { ($0, $0.rawValue) },
                           selection: Binding(get: { kind }, set: { kind = $0; logFilter("kind", $0.rawValue) }), neutral: true)
                .fixedSize()
            filterMenu(episode.isEmpty ? "All Episodes" : episode, active: !episode.isEmpty) {
                Button("All Episodes") { episode = ""; logFilter("episode", "all") }
                Divider()
                ForEach(episodes, id: \.self) { name in
                    Button(name) { episode = name; logFilter("episode", name) }
                }
            }
            filterMenu(element.isEmpty ? "All Elements" : element, active: !element.isEmpty) {
                Button("All Elements") { element = ""; logFilter("element", "all") }
                Divider()
                ForEach(elements, id: \.name) { tag in
                    Button("\(tag.name)  \(tag.count)") { element = tag.name; logFilter("element", tag.name) }
                }
            }
            filterMenu(when.rawValue, active: when != .any) {
                ForEach(When.allCases, id: \.self) { option in
                    Button(option.rawValue) { when = option; logFilter("when", option.rawValue) }
                }
            }
            filterMenu("By \(sort.rawValue)", active: false) {
                ForEach(Sort.allCases, id: \.self) { option in
                    Button(option.rawValue) { sort = option; logFilter("sort", option.rawValue) }
                }
            }
            Spacer(minLength: 0)
            // Always laid out, shown only while something filters: appearing moved the row.
            let filtering = kind != .all || !episode.isEmpty || !element.isEmpty || when != .any || !query.isEmpty
            Button("Clear") {
                query = ""; kind = .all; episode = ""; element = ""; when = .any
                logFilter("clear", "")
            }
            .glassButton()
            .controlSize(.small)
            .opacity(filtering ? 1 : 0)
            .disabled(!filtering)
            .accessibilityHidden(!filtering)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.bar)
        .zIndex(1)  // the suggestions hang over the grid
    }

    // MARK: Suggestions

    private var suggestions: [PastWorkSearch.Suggestion] { PastWorkSearch.suggestions(query, in: store.pastWork) }

    private var showingSuggestions: Bool { searchFocused && !suggestionsHidden && !suggestions.isEmpty }

    private var suggestionList: some View {
        let list = suggestions
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(list.enumerated()), id: \.element.id) { index, entry in
                Group {
                    switch entry {
                    case .element(let name, let count):
                        Label { Text(name) + Text("  \(count)").foregroundColor(.secondary) } icon: { Image(systemName: "sparkles") }
                    case .episode(let name, let count):
                        Label { Text(name) + Text("  \(count)").foregroundColor(.secondary) } icon: { Image(systemName: "film.stack") }
                    case .item(let past):
                        PastWorkRow(past: past, showStatus: false)
                    }
                }
                .font(.system(size: 12.5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(index == suggestion ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture { pick(entry) }
            }
        }
        .padding(6)
        .frame(width: 440)
        // Solid under the glass: the grid's thumbnails showed through and fought the text.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 16, y: 6)
    }

    /// An element or episode becomes its filter (the typing is cleared); a shot opens.
    private func pick(_ entry: PastWorkSearch.Suggestion) {
        switch entry {
        case .element(let name, _):
            element = name; query = ""
            logFilter("suggest_element", name)
        case .episode(let name, _):
            episode = name; query = ""
            logFilter("suggest_episode", name)
        case .item(let past):
            Metrics.shared.click("done_open", ["shot": past.code, "from": "suggestion"])
            store.openPast(past)
        }
        suggestionsHidden = true
    }

    /// A plain menu in a glass capsule, like the inbox's Unread menu; tinted when it filters.
    private func filterMenu<Content: View>(_ title: String, active: Bool, @ViewBuilder content: @escaping () -> Content) -> some View {
        GlassPillMenu {
            Text(title).font(Typo.segment).foregroundStyle(active ? Color.accentColor : .primary)
        } items: {
            content()
        }
    }

    private func logFilter(_ filter: String, _ value: String) {
        Metrics.shared.click("done_filter", ["filter": filter, "to": value])
    }

    /// FX elements on your finished work, most used first (46 on 2026-10-29; 54 of 134 had none).
    private var elements: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for past in store.pastWork { for tag in past.tags ?? [] { counts[tag, default: 0] += 1 } }
        return counts.map { ($0.key, $0.value) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    }

    /// Episodes in your finished work, in the grid's order.
    private var episodes: [String] {
        Array(Set(store.pastWork.compactMap(\.episode))).sorted(by: Self.episodeFirst)
    }

    /// Regular episodes newest first (s01_sq040 above s01_sq010), then the shorts
    /// (s01_s104: done at the start of the season, Daniel), then the rest
    /// (s01_rm, 999_marketing, 999_s01_tests).
    static func episodeFirst(_ a: String, _ b: String) -> Bool {
        func kind(_ name: String) -> Int {
            // "s01" then "sq040" (an episode) or "s104" (a short); anything else is 2.
            let parts = name.split(separator: "_")
            guard parts.count >= 2, parts[0].first == "s", parts[0].dropFirst().allSatisfy(\.isNumber) else { return 2 }
            if parts[1].first?.isNumber == true { return 0 }
            if parts[1].first == "s", parts[1].dropFirst().first?.isNumber == true { return 1 }
            return 2
        }
        let ka = kind(a), kb = kind(b)
        return ka != kb ? ka < kb : a > b
    }

    private var filtered: [FoundEntity] {
        let words = PastWorkSearch.words(query)
        let now = Date()
        let items = store.pastWork.filter { past in
            switch kind {
            case .all: break
            case .shots: if past.type != "Shot" { return false }
            case .assets: if past.type != "Asset" { return false }
            }
            if !episode.isEmpty, past.episode != episode { return false }
            if !element.isEmpty, !(past.tags ?? []).contains(element) { return false }
            if when != .any {
                let days = past.finishedDate.map { now.timeIntervalSince($0) / 86_400 } ?? .infinity
                switch when {
                case .any: break
                case .week: if days > 7 { return false }
                case .month: if days > 31 { return false }
                case .quarter: if days > 92 { return false }
                case .older: if days <= 92 { return false }
                }
            }
            guard !words.isEmpty else { return true }
            let text = PastWorkSearch.text(past)
            return words.allSatisfy { text.contains($0) }
        }
        // Episodes in episodeFirst's order (none last); inside one, by name or newest.
        let rank = Dictionary(items.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { a, _ in a })
        return items.sorted { a, b in
            let ea = a.episode ?? "", eb = b.episode ?? ""
            if ea != eb { return ea.isEmpty ? false : eb.isEmpty ? true : Self.episodeFirst(ea, eb) }
            return sort == .name ? a.code < b.code : rank[a.key, default: 0] < rank[b.key, default: 0]
        }
    }

    private func summary(_ shown: [FoundEntity]) -> String {
        if store.pastWork.isEmpty { return store.pastWorkFetching ? "Loading your finished work…" : "Nothing finished yet" }
        let shots = shown.filter { $0.type == "Shot" }.count
        let total = shown.count == store.pastWork.count ? "\(shown.count) finished" : "\(shown.count) of \(store.pastWork.count)"
        return "\(total) · \(shots) shots · \(shown.count - shots) assets"
    }

    // MARK: Grid

    /// One group per episode.
    private func groups(_ items: [FoundEntity]) -> [(title: String?, items: [FoundEntity])] {
        let key: (FoundEntity) -> String = { $0.episode ?? "No episode" }
        var out: [(title: String?, items: [FoundEntity])] = []
        for item in items {
            let k = key(item)
            if out.last?.title == k { out[out.count - 1].items.append(item) } else { out.append((k, [item])) }
        }
        return out
    }

    private func grid(_ items: [FoundEntity]) -> some View {
        ScrollView {
            if items.isEmpty && !store.pastWork.isEmpty {
                Text("Nothing matches these filters").foregroundStyle(.secondary).padding(40)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 196, maximum: 196), spacing: 14, alignment: .top)],
                      alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                ForEach(groups(items), id: \.title) { group in
                    Section {
                        ForEach(group.items, id: \.key) { past in card(past) }
                    } header: {
                        if let title = group.title {
                            HStack(spacing: 6) {
                                Text(title).font(.system(size: 12, weight: .semibold))
                                Text("\(group.items.count)").font(Typo.small).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .background(Color(nsColor: .controlBackgroundColor))
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private func card(_ past: FoundEntity) -> some View {
        let isSelected = store.lookupPending.map { $0.key == past.key }
            ?? (store.lookup?.linkType == past.type && store.lookup?.linkId == past.id)
        return VStack(alignment: .leading, spacing: 5) {
            Thumbnail(url: past.thumb.map { store.root.appendingPathComponent($0) }, width: 196, radius: 8,
                      filmstrip: past.filmstrip.map { store.root.appendingPathComponent($0) })
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 3)
                }
            Text(past.code).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Text([past.type == "Asset" ? (past.assetType ?? "Asset") : nil, past.episode,
                  past.finishedDate.map { SectionTable.relativeText($0) }].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            if let tags = past.tags, !tags.isEmpty {
                Text(tags.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
            }
        }
        .frame(width: 196, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            Metrics.shared.click("done_open", ["shot": past.code])
            store.openPast(past)
        }
        .help(([past.code] + (past.tags ?? [])).joined(separator: "\n"))
    }
}

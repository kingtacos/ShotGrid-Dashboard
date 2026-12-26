import AppKit
import SwiftUI

/// Each ShotGrid person gets one colour, the same everywhere in the app.
///
/// The colour comes from a stable hash of the name (Swift's own hashing changes
/// every launch, so it isn't used), picked from 13 hues. Each hue has a light
/// and a dark version tuned to at least 4.5:1 contrast (WCAG AA for text)
/// against the window, list and selected-row backgrounds, with a little margin.
enum Person {
    /// (hue°, saturation, brightness) for light mode, then for dark mode.
    private static let palette: [(hue: Double, light: (Double, Double), dark: (Double, Double))] = [
        (0, (0.85, 0.75), (0.50, 0.95)),
        (22, (0.85, 0.62), (0.50, 0.83)),
        (38, (0.85, 0.50), (0.50, 0.74)),
        (95, (0.85, 0.42), (0.50, 0.68)),
        (140, (0.85, 0.43), (0.50, 0.70)),
        (170, (0.85, 0.42), (0.50, 0.69)),
        (192, (0.85, 0.49), (0.50, 0.74)),
        (212, (0.85, 0.70), (0.50, 0.87)),
        (235, (0.85, 0.82), (0.42, 0.96)),
        (258, (0.85, 0.82), (0.42, 0.95)),
        (280, (0.85, 0.82), (0.50, 0.97)),
        (305, (0.85, 0.68), (0.50, 0.90)),
        (330, (0.85, 0.72), (0.50, 0.93)),
    ]

    private static var cache: [String: Color] = [:]

    static func color(_ name: String?) -> Color {
        guard let name, !name.isEmpty, name != "Unknown", name != "Someone" else { return .secondary }
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        if let hit = cache[key] { return hit }
        // FNV-1a: the same name gives the same colour on every launch and every Mac.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        let entry = palette[Int(hash % UInt64(palette.count))]
        let color = Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let (s, b) = dark ? entry.dark : entry.light
            return NSColor(hue: entry.hue / 360, saturation: s, brightness: b, alpha: 1)
        })
        cache[key] = color
        return color
    }

    /// A name in its colour, for building lines like "Riley Park · 2 days ago".
    static func text(_ name: String?) -> Text {
        Text(name ?? "Unknown").foregroundStyle(color(name))
    }

    /// "Riley Park · 2 days ago": the name coloured, the rest secondary.
    static func byline(_ name: String?, _ rest: [String?]) -> Text {
        let tail = rest.compactMap { $0 }.joined(separator: " · ")
        let head = name.map { text($0) } ?? Text("")
        guard !tail.isEmpty else { return head }
        return (name == nil ? Text("") : head + Text(" · ").foregroundStyle(.secondary)) + Text(tail).foregroundStyle(.secondary)
    }
}

/// People's ShotGrid pictures, kept on disk: each name is looked up once (one
/// query for everyone new), the picture downloads once, and the answer, including
/// "no picture", is remembered for a week in cache/people.json.
@MainActor
@Observable
final class Avatars {
    static let shared = Avatars()
    private struct Entry: Codable { var path: String?; var checked: Date }
    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored weak var store: DashboardStore? { didSet { loadIfNeeded() } }

    private var file: URL? { store?.root.appendingPathComponent("cache/people.json") }

    /// The cached picture for a name; asks for it (batched) when it isn't known yet.
    func path(for name: String) -> String? {
        if let entry = entries[name], Date().timeIntervalSince(entry.checked) < 7 * 86400 { return entry.path }
        request(name)
        return entries[name]?.path
    }

    private func loadIfNeeded() {
        guard !loaded, let file else { return }
        loaded = true
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = saved
        }
    }

    private func request(_ name: String) {
        guard !Demo.enabled, name != "Unknown", name != "Automation" else { return }
        pending.insert(name)
        guard !scheduled else { return }
        scheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(400))  // gather everyone on screen
            let names = Array(pending)
            pending = []
            scheduled = false
            await fetch(names)
        }
    }

    private func fetch(_ names: [String]) async {
        guard let store, !names.isEmpty,
              let found = try? await store.sg.people(names: names) else { return }
        let now = Date()
        for name in names { entries[name] = Entry(path: found[name] ?? nil, checked: now) }
        if let file {
            let snapshot = entries
            Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: file, options: .atomic)
                }
            }
        }
    }
}

/// A person's round picture, or their initials in their colour when there isn't one.
struct Avatar: View {
    @Environment(DashboardStore.self) private var store
    let name: String?
    var size: CGFloat = 18
    @State private var loaded: NSImage?

    var body: some View {
        let path = name.flatMap { Avatars.shared.path(for: $0) }
        let url = path.map { store.root.appendingPathComponent($0) }
        Group {
            if let url, let image = ThumbnailCache.cached(for: url) ?? loaded {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Circle().fill(Person.color(name).opacity(0.22))
                    Text(initials).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(Person.color(name))
                }
            }
        }
        .task(id: url) {
            guard let url else { loaded = nil; return }
            if let hit = ThumbnailCache.cached(for: url) { loaded = hit; return }
            loaded = nil
            loaded = await ThumbnailCache.load(for: url)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .help(name ?? "")
    }

    private var initials: String {
        let parts = (name ?? "?").split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}

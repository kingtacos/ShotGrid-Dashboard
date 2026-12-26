import os
import AppKit
import ImageIO
import SwiftUI

// Notes, continued: whose each line is, annotated frames, what's still open,
// questions waiting on you, what's blocked, word-form search, frames to Houdini.

extension NoteReading {
    /// Who each line is for (NoteAsks.departments).
    var departments: [Set<String>?] { NoteAsks.departments(asks) }

    /// Lines for other departments in a note that also has asks for you (FX, or
    /// no department named): context for you, not asks. Notes for one other
    /// department only keep everything.
    var foreign: [Bool] {
        let departments = departments
        let isOther = departments.map { $0.map { !$0.contains("FX") } ?? false }
        let hasMine = zip(kinds, isOther).contains { $0.0.needsAction && !$0.1 }
        return hasMine ? isOther : asks.map { _ in false }
    }

    /// The asks that are yours.
    var myAsks: [String] {
        let foreign = foreign
        return asks.indices.filter { kinds[$0].needsAction && !foreign[$0] }.map { asks[$0] }
    }
}

extension DashboardStore {
    // MARK: Annotations

    /// Downloads a note's images the first time it's shown; on disk after that.
    func loadAttachments(_ refs: [AttachmentRef]) {
        let folder = root.appendingPathComponent("cache/attachments")
        var missing: [Int] = []
        for ref in refs where attachmentFiles[ref.id] == nil {
            let ext = (ref.name as NSString).pathExtension.lowercased()
            let local = folder.appendingPathComponent("\(ref.id).\(ext.isEmpty ? "png" : ext)")
            if FileManager.default.fileExists(atPath: local.path) {
                attachmentFiles[ref.id] = "cache/attachments/\(local.lastPathComponent)"
            } else if !attachmentsRequested.contains(ref.id) {
                missing.append(ref.id)
            }
        }
        guard !missing.isEmpty, !Demo.enabled else { return }
        attachmentsRequested.formUnion(missing)
        Task {
            do {
                for (id, path) in try await sg.attachments(ids: missing) {
                    if let id = Int(id) { attachmentFiles[id] = path }
                }
            } catch {
                log("attachments \(missing): \(error.localizedDescription)")
                attachmentsRequested.subtract(missing)  // try again next time it's shown
            }
        }
    }

    // MARK: Still open

    /// Your asks on the task not dealt with yet: unticked checklist items, or the
    /// asks in notes since the task's newest version (the newest note when the
    /// history isn't loaded).
    func openAsks(for item: Item) -> [String] {
        let mine = (item.notes ?? []).filter(\.isForMe)
        let since = taskVersions(for: item).first?.date
        let recent = since.map { date in mine.filter { ($0.createdDate ?? .distantPast) > date } } ?? Array(mine.prefix(1))
        return recent.flatMap { note -> [String] in
            if let list = checklists[note.id] {
                return list.items.indices.filter { !list.done[$0] }.map { list.items[$0] }
            }
            return reading(note.id, note.content).myAsks
        }
    }

    // MARK: Questions

    /// Inbox notes that ask you something and have no reply from you yet.
    func isUnansweredQuestion(_ note: NoteItem) -> Bool {
        guard note.isNote, let me = data?.user, note.author != me,
              reading(note.id, note.content).questionCount > 0 else { return false }
        let thread = threads[note.id] ?? note.thread ?? []
        return !thread.contains { $0.author == me }
    }

    // MARK: Blocked

    /// "Blocked: Anim" when the task's newest note (or its last reply) is waiting
    /// on another department ("pending anim", "hold until we get the cam from anim").
    func blockedOn(_ item: Item) -> String? {
        guard let note = item.latestNote else { return nil }
        let texts = [note.replies.last?.content, note.content].compactMap { $0 }
        // Read once per note text (it's asked on every redraw of every row).
        let key = texts.joined(separator: "\u{1F}")
        if let known = Self.blockedCache.withLock({ $0[key] }) { return known ?? nil }
        var found: String? = nil
        for text in texts {
            if let department = NoteAsks.split(text).lazy.compactMap(NoteAsks.blockedOn).first { found = department; break }
        }
        let result = found
        Self.blockedCache.withLock { cache in
            if cache.count > 5_000 { cache.removeAll() }
            cache[key] = .some(result)
        }
        return result
    }
    private static let blockedCache = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])

    // MARK: Search

    /// Same meaning in VFX notes, beyond word forms ("crashing" already finds "crash").
    private static let synonyms: [Set<String>] = [
        ["smoke", "smoky", "smoggy", "haze", "hazy", "fog", "foggy", "mist"],
        ["bright", "brightness", "hot", "blown", "blowout", "overexposed"],
        ["dark", "darker", "crushed", "dim"],
        ["shake", "shaky", "jitter", "jittery", "wobble"],
        ["crash", "intersect", "intersection", "clip", "clipping", "penetrate", "penetration"],
        ["pop", "popping", "snap", "jump"],
        ["slow", "slower", "fast", "faster", "speed", "timing", "quick", "quicker"],
        ["big", "bigger", "large", "larger", "scale", "small", "smaller", "size"],
        ["glow", "glowing", "emission", "bloom"],
        ["spark", "sparkle", "sparkles", "glitter", "ember", "embers"],
        ["debris", "rubble", "chunks", "pieces"],
        ["dust", "dusty", "puff", "poof"],
    ]

    /// Every word of the query is in the note, as written or in another form
    /// or a VFX synonym ("smoggy" for "smoke").
    func notesMention(_ query: String, in texts: [String]) -> Bool {
        let wanted = keywords(query)
        guard !wanted.isEmpty else { return false }
        return texts.contains { text in
            let have = keywords(text)
            return wanted.allSatisfy { word in
                have.contains(word) || Self.synonyms.contains { $0.contains(word) && !$0.isDisjoint(with: have) }
            }
        }
    }

    // MARK: Houdini

    /// Puts Houdini on a frame (from a note's frame link, or the viewer's playhead).
    func houdiniFrame(_ frame: Int, connection: String) async {
        guard !Demo.enabled else { notice = Notice(text: "Demo mode: Houdini wasn't changed"); return }
        if let offline = houdiniOffline(connection) { notice = Notice(text: offline, isError: true); return }
        guard !houdiniBusy else { return }
        sending.insert("houdini")
        defer { sending.remove("houdini") }
        let place = Self.houdiniPlace(connection)
        log("houdini: \(connection) to frame \(frame)")
        do {
            _ = try await runHoudini(connection, ["frame", String(frame)])
            notice = Notice(text: "\(place) is on frame \(frame)")
        } catch {
            notice = Notice(text: "\(place) not changed: \(error.localizedDescription)", isError: true)
        }
    }
}

// MARK: - Views

/// A note's annotated frames and screengrabs as thumbnails; click one to open it
/// in Preview. Annotations show their frame ("f1017").
struct NoteAttachments: View {
    @Environment(DashboardStore.self) private var store
    let refs: [AttachmentRef]
    /// The clip's first frame with handles (where annotation numbering starts).
    var firstFrame: Int?
    var height: CGFloat = 64
    /// All the note's images (when this strip shows only some), its asks, and
    /// how to open the movie at a frame, for the viewer.
    var group: [AttachmentRef]? = nil
    var asks: [String] = []
    var openFrame: ((Int) -> Void)? = nil

    var body: some View {
        if !refs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(refs) { ref in
                        AttachmentThumb(ref: ref, firstFrame: firstFrame, height: height,
                                        group: group ?? refs, asks: asks, openFrame: openFrame)
                    }
                }
            }
            .task(id: refs.map(\.id)) { store.loadAttachments(refs) }
        }
    }
}

struct AttachmentThumb: View {
    @Environment(DashboardStore.self) private var store
    let ref: AttachmentRef
    var firstFrame: Int?
    var height: CGFloat = 64
    /// The note's other images (← → in the viewer), its asks (the one about this
    /// frame shows under the image), and how to open the movie at a frame.
    var group: [AttachmentRef] = []
    var asks: [String] = []
    var openFrame: ((Int) -> Void)? = nil
    @State private var loaded: NSImage?

    var body: some View {
        let file = store.attachmentFiles[ref.id].map { store.root.appendingPathComponent($0) }
        Button {
            let all = group.contains(ref) ? group : [ref]
            store.attachmentPreview = AttachmentPreview(refs: all, index: all.firstIndex(of: ref) ?? 0,
                                                        firstFrame: firstFrame, asks: asks, openFrame: openFrame)
        } label: {
            ZStack(alignment: .bottomLeading) {
                if let file, let image = AttachmentImages.cached(file) ?? loaded {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(.quaternary).aspectRatio(16 / 9, contentMode: .fit)
                        .overlay { ProgressView().controlSize(.small) }
                }
                if let frame = Self.frame(ref, firstFrame) {
                    Text(verbatim: "f\(frame)").font(.caption2.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(.white).padding(3)
                }
            }
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help(file == nil ? "Downloading \(ref.name)…" : "Open \(ref.name)")
        .task(id: file) {
            if let file, AttachmentImages.cached(file) == nil { loaded = await AttachmentImages.load(file) }
        }
    }

    /// The frame an annotation is on: from its own version's first frame, else the
    /// clip's; 996 when neither is known (1001 with this show's 5-frame handles).
    static func frame(_ ref: AttachmentRef, _ firstFrame: Int?) -> Int? {
        ref.frameIndex.map { (ref.firstFrame ?? firstFrame ?? 996) + $0 }
    }
}

/// A note's images open in the app: which, and what to show with them.
struct AttachmentPreview {
    var refs: [AttachmentRef]
    var index: Int
    var firstFrame: Int?
    var asks: [String]
    var openFrame: ((Int) -> Void)?

    var current: AttachmentRef { refs[index] }
    var frame: Int? { AttachmentThumb.frame(current, firstFrame) }

    /// The ask about this image's frame (within 3 frames).
    var ask: String? {
        guard let frame else { return nil }
        return asks.first { ask in NoteFrames.ranges(in: ask).contains { abs($0.lowerBound - frame) <= 3 } }
    }
}

extension DashboardStore {
    func stepAttachment(_ delta: Int) {
        guard var preview = attachmentPreview, preview.refs.count > 1 else { return }
        preview.index = (preview.index + delta + preview.refs.count) % preview.refs.count
        attachmentPreview = preview
    }
}

/// A note's drawover or screengrab over the window, as large as fits: its frame,
/// the ask about that frame, ← → through the note's other images, Esc to close.
struct AttachmentViewer: View {
    @Environment(DashboardStore.self) private var store
    let preview: AttachmentPreview
    @State private var zoom = ZoomPan()
    @State private var loadedImage: NSImage?

    var body: some View {
        let ref = preview.current
        let file = store.attachmentFiles[ref.id].map { store.root.appendingPathComponent($0) }
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()
                .onTapGesture { store.attachmentPreview = nil }
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    if let frame = preview.frame {
                        Text(verbatim: "f\(frame)").font(.headline).monospacedDigit()
                    }
                    Text(ref.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    if preview.refs.count > 1 {
                        Text("\(preview.index + 1) of \(preview.refs.count)").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let frame = preview.frame, let open = preview.openFrame {
                        Button {
                            store.attachmentPreview = nil
                            open(frame)
                        } label: {
                            Label { Text(verbatim: "Play from f\(frame)") } icon: { Image(systemName: "play.rectangle") }
                        }
                        .glassButton()
                        .help("Open the movie in the viewer, paused on this frame")
                    }
                    Button { store.attachmentPreview = nil } label: { Label("Close", systemImage: "xmark") }
                        .glassButton()
                        .help("Close (Esc)")
                }
                .foregroundStyle(.white)
                ZStack {
                    if let image = loadedImage {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                            .zoomed(zoom)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .zoomGestures($zoom, place: "note_image")
                    } else {
                        ProgressView().controlSize(.large)
                    }
                    if preview.refs.count > 1 {
                        HStack {
                            arrow("chevron.left", -1)
                            Spacer()
                            arrow("chevron.right", 1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let ask = preview.ask {
                    Text(ask).font(.title3).foregroundStyle(.white)
                        .multilineTextAlignment(.center).frame(maxWidth: 720)
                }
            }
            .padding(24)
        }
        .environment(\.colorScheme, .dark)  // always over a dark backdrop, so its buttons read in light mode too
        .task(id: ref.id) { store.loadAttachments([ref]) }
        .task(id: file) {
            guard let file else { loadedImage = nil; return }
            loadedImage = nil
            loadedImage = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOf: file)
            }.value
        }
        .onChange(of: ref.id) { _, _ in zoom = ZoomPan() }  // the next image starts at fit
    }

    private func arrow(_ symbol: String, _ delta: Int) -> some View {
        Button { store.stepAttachment(delta) } label: {
            Image(systemName: symbol).font(.title.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 44, height: 64)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(delta < 0 ? "Previous (←)" : "Next (→)")
    }
}

/// Small thumbnails of big PNGs, decoded once.
enum AttachmentImages {
    nonisolated(unsafe) private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 100
        cache.totalCostLimit = 64 * 1024 * 1024  // 64 MB
        return cache
    }()

    /// Already decoded, or nil (never decodes).
    static func cached(_ url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }

    /// Decodes on a background thread, then keeps it.
    static func load(_ url: URL) async -> NSImage? {
        if let hit = cached(url) { return hit }
        guard let cg = await Task.detached(priority: .userInitiated, operation: { decode(url) }).value else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return image
    }

    nonisolated private static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
        ] as CFDictionary)
    }

    static func thumbnail(_ url: URL) -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return image
    }
}

/// Above the next step: your asks still open on this task, before you submit.
struct OpenAsksBanner: View {
    @Environment(DashboardStore.self) private var store
    let item: Item
    /// The Details card keeps this row (greyed) when nothing's open, so its rows don't move.
    var placeholder = false
    @State private var showing = false

    var body: some View {
        let open = store.openAsks(for: item)
        if open.isEmpty && placeholder {
            // What the newest FX note asks, so the card says what the shot wants.
            if let note = item.latestNote, let ask = store.reading(note.id, note.content).myAsks.first {
                HStack(spacing: 6) {
                    Avatar(name: note.author, size: 16)
                    (Text(ask).foregroundStyle(.primary)
                     + Text("  " + [note.author?.split(separator: " ").first.map(String.init),
                                    note.createdDate.map(SectionTable.relativeText)].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary))
                        .lineLimit(1).truncationMode(.tail)
                }
                .font(Typo.note)
                .help("\(note.author ?? "Newest FX note"): \(ask)")
            } else {
                Label("No FX notes yet", systemImage: "bubble").font(Typo.note).foregroundStyle(.secondary)
            }
        } else if !open.isEmpty {
            Button { showing.toggle() } label: {
                // The newest open ask as the mockup's line: who asked, the ask, who and when;
                // the count in orange says there's more to tick.
                let note = (item.notes ?? []).first { store.reading($0.id, $0.content).myAsks.contains(open[0]) }
                HStack(spacing: 6) {
                    Avatar(name: note?.author, size: 16)
                    (Text(open[0]).foregroundStyle(.primary)
                     + Text("  " + [note?.author?.split(separator: " ").first.map(String.init),
                                    note?.createdDate.map(SectionTable.relativeText)].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                     + Text(open.count > 1 ? " · \(open.count) open" : "").foregroundStyle(.orange))
                        .lineLimit(1).truncationMode(.tail)
                }
                .font(Typo.note)
            }
            .buttonStyle(.plain)
            .help("Asks in your notes since the last version that aren't ticked. Worth a check before you submit.")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Still open").font(.headline)
                    ForEach(Array(open.enumerated()), id: \.offset) { _, ask in
                        Label(ask, systemImage: "circle").font(.callout)
                    }
                }
                .padding(12)
                .frame(width: 320, alignment: .leading)
            }
        }
    }
}

/// "Blocked: Anim".
struct BlockedChip: View {
    let department: String

    var body: some View {
        Label("Blocked: \(department)", systemImage: "hourglass")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.purple.opacity(0.15), in: Capsule())
            .foregroundStyle(.purple)
            .help("The latest note is waiting on \(department)")
    }
}

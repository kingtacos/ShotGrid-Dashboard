import AVKit
import CryptoKit
import ImageIO
import SwiftUI

// MARK: - Data (from `sgdata.py --media`)

struct MediaData: Decodable {
    let entityType: String
    let entityId: Int
    let tracks: [String]
    let versions: [MediaVersion]
}

struct MediaVersion: Decodable, Identifiable, Hashable {
    let id: Int
    let code: String
    let track: String
    let task: String?
    let status: String?
    let statusName: String?
    let created: String?
    let author: String?
    let thumb: String?
    /// "movie" (streamed mp4 transcode) or "image" (the uploaded still).
    let kind: String
    let mediaURL: String?
    /// ShotGrid's filmstrip (hover-scrub strip) for movies.
    let filmstrip: String?
    let fps: Double
    let frames: Int?
    let firstFrame: Int?
    let notes: [MediaNote]

    var createdDate: Date? { created.flatMap(DateParsing.timestamp) }
    var url: URL? { mediaURL.flatMap(URL.init(string:)) }
    /// "v003" from "..._v003".
    var versionLabel: String { code.split(separator: "_").last.map(String.init) ?? code }
}

/// Frame numbers a note mentions ("f1001", "fr 59", "frames 1001-1020", "1012–1030").
enum NoteFrames {
    private static let pattern = try! NSRegularExpression(
        // "f1001", "fr 59", "frames 1012 to 1030"; bare numbers only as a range
        // ("1001-1020"), since notes often start with a shot number ("1470 - FX").
        pattern: #"(?i)\bf(?:r(?:ames?)?)?\.?\s?(\d{1,4})(?:\s?(?:-|–|to)\s?(\d{1,4}))?|\b([1-9]\d{3})\s?(?:-|–)\s?([1-9]\d{3})\b"#)

    static func ranges(in text: String) -> [ClosedRange<Int>] {
        mentions(in: text).map(\.frames)
    }

    /// Each mention with where it sits in the text, to make it a link.
    static func mentions(in text: String) -> [(range: Range<String.Index>, frames: ClosedRange<Int>)] {
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            func group(_ i: Int) -> Int? {
                let r = match.range(at: i)
                return r.location == NSNotFound ? nil : Int(ns.substring(with: r))
            }
            guard let start = group(1) ?? group(3), let range = Range(match.range, in: text) else { return nil }
            let end = max(group(2) ?? group(4) ?? start, start)
            return (range, start...end)
        }
    }

    /// Seconds into a clip: frames at or past the first frame are absolute; smaller
    /// numbers count from the start of the shot ("fr 59" is the 59th frame).
    static func seconds(_ frame: Int, firstFrame: Int, fps: Double) -> Double {
        Double(frame >= firstFrame ? frame - firstFrame : max(frame - 1, 0)) / fps
    }
}

struct MediaNote: Decodable, Identifiable, Hashable {
    let id: Int
    let author: String?
    let created: String?
    let content: String
    let replies: Int

    var createdDate: Date? { created.flatMap(DateParsing.timestamp) }
}

/// What the viewer is showing: one shot or asset.
struct MediaTarget: Identifiable, Equatable {
    let entityType: String
    let entityId: Int
    let title: String
    var id: String { "\(entityType)/\(entityId)" }
}

// MARK: - Players

/// Plays one Version, kept in sync with another when comparing.
@MainActor
@Observable
final class Clip {
    let player = AVPlayer()
    var version: MediaVersion?
    /// True until the stream has its first frames (and while it stalls), so the
    /// viewer can show the thumbnail and a spinner instead of black.
    var isLoading = false
    /// The video layer has a decoded frame on screen.
    var frameOnScreen = false
    /// Playing from the saved copy on disk: ready in a frame or two, so no
    /// low-res filmstrip stand-in is needed (it only flickered).
    var isSaved = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    func load(_ version: MediaVersion?, warm: AVURLAsset? = nil) {
        self.version = version
        frameOnScreen = false
        isSaved = false
        observations = []
        if let version, version.kind == "movie", let url = version.url {
            // Plays the saved copy when there is one; otherwise streams (a
            // prefetched asset already has its connection) and saves the movie
            // in the background for next time.
            let item: AVPlayerItem
            if let file = VideoCache.file(for: url) {
                isSaved = true
                item = AVPlayerItem(url: file)
            } else {
                item = warm.map { AVPlayerItem(asset: $0) } ?? AVPlayerItem(url: url)
                VideoCache.save(url)
            }
            item.preferredForwardBufferDuration = 1  // start on a small buffer
            player.automaticallyWaitsToMinimizeStalling = false
            player.replaceCurrentItem(with: item)
            isLoading = true
            observations = [
                item.observe(\.status) { [weak self] _, _ in Task { @MainActor in self?.updateLoading() } },
                item.observe(\.isPlaybackLikelyToKeepUp) { [weak self] _, _ in Task { @MainActor in self?.updateLoading() } },
                player.observe(\.timeControlStatus) { [weak self] _, _ in Task { @MainActor in self?.updateLoading() } },
            ]
        } else {
            player.replaceCurrentItem(with: nil)
            isLoading = false
        }
    }

    private func updateLoading() {
        guard let item = player.currentItem else { isLoading = false; return }
        isLoading = item.status != .readyToPlay || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }
}

/// One transport for one or two clips: play/pause, scrub, frame step.
@MainActor
@Observable
final class Transport {
    var clips: [Clip] = []
    var isPlaying = false
    /// Quick Look loops; the full viewer stops at the end.
    var loops = false
    /// When false, the player's clock doesn't drive `seconds` (Quick Look,
    /// before hand-over: the scrubber follows the filmstrip instead). Two
    /// writers fighting over it made the seek bar jump back and forth.
    var followsPlayer = true
    var seconds: Double = 0
    var duration: Double = 0
    /// Length to assume before the version list or stream arrives (Quick Look:
    /// the row's filmstrip length). Without it the scrubber's range was 0 and
    /// the knob sat pinned at the end until the video took over.
    var expectedDuration: Double = 0
    private var observer: Any?
    private var observed: AVPlayer?

    var fps: Double { clips.first?.version?.fps ?? 24 }
    var frame: Int { Int((seconds * fps).rounded()) }

    func attach(_ clips: [Clip]) {
        detach()
        self.clips = clips
        isPlaying = false
        seconds = 0
        followsPlayer = true
        guard let lead = clips.first?.player else { return }
        observed = lead
        observer = lead.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self, weak lead] time in
            MainActor.assumeIsolated {
                guard let self, let lead else { return }
                let d = lead.currentItem?.duration.seconds ?? 0
                if d.isFinite { self.duration = d }
                guard self.followsPlayer else { return }
                self.seconds = time.seconds
                if !self.loops && lead.rate == 0 && self.isPlaying && self.seconds >= self.duration - 0.05 {
                    self.isPlaying = false
                }
            }
        }
    }

    func detach() {
        if let observer, let observed { observed.removeTimeObserver(observer) }
        observer = nil
        observed = nil
        clips.forEach { $0.player.pause() }
        clips = []
        isPlaying = false
    }

    func togglePlay() {
        if isPlaying {
            clips.forEach { $0.player.pause() }
            isPlaying = false
        } else {
            // Line clips up first. Uses the known length: before the stream loads,
            // `duration` is 0, which used to send every first play back to frame 1.
            let atEnd = knownDuration > 0 && seconds >= knownDuration - 0.05
            if atEnd || clips.count > 1 { seek(to: atEnd ? 0 : seconds) }
            clips.forEach { $0.player.play() }
            isPlaying = true
        }
    }

    /// True while a seek is taking a while (over 150 ms); the stage shows the
    /// filmstrip frame meanwhile, so scrubbing never shows a stale or black
    /// picture. Quick seeks (pause, play, frame steps) never flash the low-res strip.
    var isSeeking = false
    @ObservationIgnored private var pendingSeeks = 0

    func seek(to time: Double) {
        let limit = duration > 0 ? duration : (clips.first?.version?.frames).map { Double($0) / fps } ?? time
        let target = CMTime(seconds: max(0, min(time, limit)), preferredTimescale: 600)
        if !clips.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                MainActor.assumeIsolated {
                    if let self, self.pendingSeeks > 0 { self.isSeeking = true }
                }
            }
        }
        for clip in clips {
            pendingSeeks += 1
            clip.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.pendingSeeks = max(0, self.pendingSeeks - 1)
                    if self.pendingSeeks == 0 { self.isSeeking = false }
                }
            }
        }
        seconds = target.seconds
    }

    /// Loop back to the start without the scrub overlay: a programmatic seek
    /// shouldn't flash the low-res filmstrip on every loop of a short clip.
    func restartLoop() {
        for clip in clips {
            clip.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            clip.player.play()
        }
        seconds = 0
    }

    /// Clip length, known from the version before the stream has loaded.
    var knownDuration: Double {
        if duration > 0 { return duration }
        return (clips.first?.version?.frames).map { Double($0) / fps } ?? expectedDuration
    }

    func step(_ frames: Int) {
        if isPlaying { togglePlay() }
        seek(to: seconds + Double(frames) / fps)
    }
}

/// AVPlayerView without its own controls; the viewer drives playback.
/// Video surface (an AVPlayerLayer) that reports when it actually has a frame
/// to show, so hand-overs never fade to black.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    var onReady: (Bool) -> Void = { _ in }

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        var observation: NSKeyValueObservation?
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer = playerLayer
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
        }
        required init?(coder: NSCoder) { fatalError() }
        // Clicks and drags go to SwiftUI around it (zoom panning, the stage's taps).
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.player = player
        let report = onReady
        view.observation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor in report(ready) }
        }
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

/// ShotGrid filmstrips, downloaded once per version (a single small JPEG) and
/// kept in memory for the session.
@MainActor
@Observable
final class FilmstripStore {
    static let shared = FilmstripStore()
    private(set) var strips: [Int: CGImage] = [:]
    @ObservationIgnored private var stripOrder: [Int] = []
    @ObservationIgnored private var loading: Set<Int> = []
    private static let maxStrips = 24
    /// Width of one frame in a ShotGrid filmstrip.
    nonisolated static let tileWidth = 240

    func strip(for version: MediaVersion) -> CGImage? {
        if let strip = strips[version.id] {
            if stripOrder.last != version.id {
                stripOrder.removeAll { $0 == version.id }
                stripOrder.append(version.id)
            }
            return strip
        }
        load(version)
        return nil
    }

    private func store(_ image: CGImage, for id: Int) {
        strips[id] = image
        stripOrder.removeAll { $0 == id }
        stripOrder.append(id)
        while stripOrder.count > Self.maxStrips {
            let evicted = stripOrder.removeFirst()
            strips.removeValue(forKey: evicted)
        }
    }

    private func load(_ version: MediaVersion) {
        guard let string = version.filmstrip, let url = URL(string: string), !loading.contains(version.id) else { return }
        loading.insert(version.id)
        let disk = Self.diskURL(for: url)
        let id = version.id
        Task {
            defer { loading.remove(id) }
            let image: CGImage? = await Task.detached(priority: .userInitiated) {
                let data: Data?
                if url.isFileURL {
                    data = try? Data(contentsOf: url)
                } else if let cached = try? Data(contentsOf: disk) {
                    data = cached  // already on disk: no download
                } else {
                    data = try? await URLSession.shared.data(from: url).0
                    if let data {
                        try? FileManager.default.createDirectory(at: disk.deletingLastPathComponent(),
                                                                 withIntermediateDirectories: true)
                        try? data.write(to: disk, options: .atomic)
                    }
                }
                guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, nil)
            }.value
            if let image { store(image, for: id) }
        }
    }

    /// Set by the store at launch (the project folder).
    static var cacheRoot: URL?

    /// On-disk copy, keyed by the stored file's path without the signed query
    /// string: a version's filmstrip never changes, and a re-upload is a new
    /// path, so a file is only fetched when it's actually new.
    static func diskURL(for url: URL) -> URL {
        let digest = Insecure.SHA1.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = cacheRoot ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("cache/filmstrips/\(digest.prefix(20)).jpg")
    }

    /// The filmstrip frame nearest `progress` (0-1 through the clip).
    func frame(for version: MediaVersion, progress: Double) -> CGImage? {
        guard let strip = strip(for: version) else { return nil }
        let tiles = max(strip.width / Self.tileWidth, 1)
        let index = min(max(Int(progress * Double(tiles)), 0), tiles - 1)
        return strip.cropping(to: CGRect(x: index * Self.tileWidth, y: 0, width: Self.tileWidth, height: strip.height))
    }
}

/// Shows the filmstrip frame for the transport's position, or the thumbnail
/// and a spinner if there's no filmstrip yet.
struct FilmstripFrame: View {
    let version: MediaVersion
    let transport: Transport
    let loading: Bool

    var body: some View {
        let length = transport.knownDuration
        let progress = length > 0 ? transport.seconds / length : 0
        ZStack {
            Color.black
            if let frame = FilmstripStore.shared.frame(for: version, progress: progress) {
                Image(decorative: frame, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                if loading {
                    ProgressView().controlSize(.small)
                        .padding(8)
                        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(10)
                }
            } else {
                LoadingPoster(version: version)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The version's thumbnail with a spinner, shown until the stream is playable.
struct LoadingPoster: View {
    @Environment(DashboardStore.self) private var store
    let version: MediaVersion

    var body: some View {
        ZStack {
            if let thumb = version.thumb, let image = ThumbnailCache.image(for: store.root.appendingPathComponent(thumb)) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).opacity(0.6)
            }
            VStack(spacing: 8) {
                ProgressView()
                Text("Loading \(version.versionLabel)…").font(.caption).foregroundStyle(.white.opacity(0.85))
            }
            .padding(12)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        }
        .allowsHitTesting(false)
    }
}

/// Play/pause, frame step, scrubber and frame counter for a Transport.
struct TransportBar: View {
    let transport: Transport
    var firstFrame = 1
    var compact = false
    /// Spans (in seconds) that notes mention, drawn on the scrub bar.
    var markers: [ClosedRange<Double>] = []

    var body: some View {
        HStack(spacing: 10) {
            if !compact {
                Button { transport.step(-1) } label: { Image(systemName: "backward.frame") }
                    .help("Previous frame (←)")
            }
            Button { transport.togglePlay() } label: {
                Image(systemName: transport.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .help("Play / pause")
            if !compact {
                Button { transport.step(1) } label: { Image(systemName: "forward.frame") }
                    .help("Next frame (→)")
            }
            Slider(value: Binding(get: { transport.seconds },
                                  set: { value in
                                      if transport.isPlaying { transport.togglePlay() }  // scrubbing pauses
                                      transport.seek(to: value)
                                  }),
                   in: 0...max(transport.knownDuration, 0.01))
                .overlay {
                    GeometryReader { geo in
                        let length = max(transport.knownDuration, 0.01)
                        let inset: CGFloat = 8  // the slider's track starts inside its knob radius
                        let width = geo.size.width - inset * 2
                        ForEach(Array(markers.enumerated()), id: \.offset) { _, span in
                            let x = inset + width * CGFloat(min(span.lowerBound / length, 1))
                            let w = max(width * CGFloat((span.upperBound - span.lowerBound) / length), 3)
                            Capsule().fill(Color.orange.opacity(0.85))
                                .frame(width: w, height: 4)
                                .position(x: x + w / 2, y: geo.size.height / 2 + 7)
                        }
                    }
                    .allowsHitTesting(false)
                }
            Text(verbatim: String(transport.frame + firstFrame))  // no "1,001" grouping
                .monospacedDigit()
                .frame(width: 52, alignment: .trailing)
                .help("Frame")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 6 : 8)
        // Floating Liquid Glass controls, like QuickTime's on macOS 26.
        .glass(in: Capsule(), interactive: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

// MARK: - Viewer

/// Full-window viewer for a shot's or asset's Versions: flip through a track,
/// read each Version's notes, and compare two side by side with one transport.
struct MediaViewer: View {
    @Environment(DashboardStore.self) private var store
    let target: MediaTarget
    let close: () -> Void

    @State private var data: MediaData?
    @State private var error: String?
    @State private var track = ""
    @State private var comparing = false
    @State private var selected: MediaVersion?
    /// Switching versions at the playhead: the new version's frame at that moment
    /// (exact from a saved movie, else its filmstrip tile) stands in until its video
    /// has drawn that frame; the previous version's picture fades out on top.
    @State private var standIns: [ObjectIdentifier: CGImage] = [:]
    /// R: open a reply at the current frame on the selected version's newest note.
    @State private var replyRequest = 0
    /// Compare: the side the keys act on (0 left, 1 right); click a side or press Tab.
    @State private var activeSide = 0
    @State private var switchID = 0
    @State private var left = Clip()
    @State private var right = Clip()
    @State private var transport = Transport()
    /// Pinch zoom on the stage, shared by both sides when comparing (same region on both).
    @State private var zoom = ZoomPan()
    @State private var compareLeft: MediaVersion?
    @AppStorage("houdiniConnection") private var houdiniConnection = "studio"
    @State private var compareRight: MediaVersion?

    private var trackVersions: [MediaVersion] { data?.versions.filter { $0.track == track } ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let data {
                if comparing {
                    compareView(data)
                } else {
                    singleView
                }
            } else if let error {
                ContentUnavailableView("Couldn't load media", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView("Loading versions…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background { shortcuts }
        .task(id: target.id) { await load() }
        .onDisappear {
            switchID += 1
            transport.detach()
            left.player.pause()
            right.player.pause()
            store.viewerComparing = false
        }
        .onChange(of: comparing, initial: true) { _, value in store.viewerComparing = value }
        // A new version or comparison starts at fit.
        .onChange(of: [selected?.id, compareLeft?.id, compareRight?.id, comparing ? 1 : 0]) { _, _ in zoom = ZoomPan() }
        .onChange(of: store.demoViewerCommand) { _, command in runDemo(command) }
        .onChange(of: store.testViewerZoom) { _, value in if let value { zoom = value } }
        .onChange(of: store.viewerKey) { _, key in
            if comparing, let key = key?.key, ["up", "down", "shift-left", "shift-right", "tab"].contains(key) {
                compareKey(key)
                return
            }
            switch key?.key {
            case "up": flip(-1)
            case "down": flip(1)
            case "left": transport.step(-1)
            case "right": transport.step(1)
            case "space": transport.togglePlay()
            case "reply": replyRequest += 1
            case "shift-left": switchTrack(-1)
            case "shift-right": switchTrack(1)
            default: break
            }
        }
    }

    private func load(reuse: Bool = true) async {
        data = nil
        error = nil
        do {
            let loaded = try await store.loadMedia(target, reuse: reuse)
            data = loaded
            track = loaded.tracks.first ?? ""
            // Opened on a particular version (from the inbox): start there.
            if let version = loaded.versions.first(where: { $0.id == store.mediaFocus })
                ?? loaded.versions.first(where: { $0.code == store.mediaFocusCode }) {
                track = version.track
                select(version)
            } else {
                select(trackVersions.first)
            }
            // Opened from a note's frame link: paused on that frame.
            if let frame = store.mediaFocusFrame, let version = selected, version.kind == "movie" {
                if transport.isPlaying { transport.togglePlay() }
                transport.seek(to: NoteFrames.seconds(frame, firstFrame: version.firstFrame ?? 1001, fps: version.fps))
            }
            store.mediaFocus = nil
            store.mediaFocusCode = nil
            store.mediaFocusFrame = nil
            compareLeft = loaded.versions.first { $0.track == "Animation" } ?? loaded.versions.first
            compareRight = loaded.versions.first { $0.track == "FX QC" }
                ?? loaded.versions.first { $0.track == "FX" } ?? loaded.versions.dropFirst().first
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Switching versions keeps the playhead where it was (and keeps playing),
    /// so flipping between versions compares the same moment instead of restarting.
    private func select(_ version: MediaVersion?) {
        selected = version
        swap(left, to: version, playing: [left])
        prepareNeighbours(of: version)
    }

    /// Loads `version` into `clip` at the playhead: a hard cut to that version's
    /// picture at the same moment (exact from a saved movie, else its filmstrip),
    /// held until its video has drawn that frame. Other clips stay in sync.
    private func swap(_ clip: Clip, to version: MediaVersion?, playing clips: [Clip]) {
        let key = ObjectIdentifier(clip)
        let carry = clip.version != nil && version?.kind == "movie" ? transport.seconds : nil
        let wasPlaying = transport.isPlaying
        standIns[key] = carry.flatMap { time in version.flatMap { stillFrame($0, at: time) } }
        clip.load(version)
        transport.attach(clips)
        guard let carry else { return }
        // The playhead holds still (the new player reports 0 until it has seeked).
        transport.seconds = carry
        transport.followsPlayer = false
        switchID += 1
        let id = switchID
        Task {
            for _ in 0..<100 where clip.player.currentItem?.status != .readyToPlay {
                try? await Task.sleep(for: .milliseconds(20))
            }
            let length = transport.knownDuration
            let target = CMTime(seconds: length > 0 ? min(carry, length - 0.01) : carry, preferredTimescale: 600)
            for other in clips {
                await other.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            for _ in 0..<50 where !clip.frameOnScreen { try? await Task.sleep(for: .milliseconds(10)) }
            guard id == switchID else { return }  // another switch came in meanwhile
            standIns[key] = nil  // same frame, now live
            transport.followsPlayer = true
            if wasPlaying { clips.forEach { $0.player.play() }; transport.isPlaying = true }
        }
    }

    /// A version's picture at a moment: exact from its saved movie, else its filmstrip.
    private func stillFrame(_ version: MediaVersion, at seconds: Double) -> CGImage? {
        if let url = version.url, let file = VideoCache.file(for: url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            generator.appliesPreferredTrackTransform = true
            if let image = try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) {
                return image
            }
        }
        return stripFrame(version, at: seconds)
    }

    private func stripFrame(_ version: MediaVersion, at seconds: Double) -> CGImage? {
        guard let frames = version.frames, frames > 0 else { return nil }
        return FilmstripStore.shared.frame(for: version, progress: seconds / (Double(frames) / version.fps))
    }

    /// Readies the versions just above and below for the next ↑/↓: their
    /// filmstrips and movies (saved in the background). Only these two, only in
    /// the open viewer; nothing is fetched for the rest of the task list.
    private func prepareNeighbours(of version: MediaVersion?) {
        guard let version, let index = trackVersions.firstIndex(where: { $0.id == version.id }) else { return }
        for neighbour in [index - 1, index + 1] where trackVersions.indices.contains(neighbour) {
            let other = trackVersions[neighbour]
            guard other.kind == "movie", let url = other.url else { continue }
            _ = FilmstripStore.shared.strip(for: other)
            VideoCache.save(url)
        }
    }

    /// The frame on screen now, read from the movie (fast for saved files).
    static func currentFrame(of player: AVPlayer) -> CGImage? {
        // Saved files only: reading a streamed movie here could stall the UI.
        guard let asset = player.currentItem?.asset as? AVURLAsset, asset.url.isFileURL else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.appliesPreferredTrackTransform = true
        return try? generator.copyCGImage(at: player.currentTime(), actualTime: nil)
    }

    private func startCompare() {
        let time = transport.seconds
        left.load(compareLeft)
        right.load(compareRight)
        transport.attach([left, right])
        transport.seek(to: time)  // same moment as the single view was on
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Label("Back", systemImage: "chevron.left")
            }
            .glassButton()
            .help("Back to the list (Esc)")
            Text(target.title).font(.headline)
            Spacer()
            if target.entityType == "Shot", let version = selected, version.kind == "movie", !comparing {
                let frame = transport.frame + (version.firstFrame ?? 1001)
                Button {
                    Task { await store.houdiniFrame(frame, connection: houdiniConnection) }
                } label: {
                    Label { Text(verbatim: "Houdini to f\(frame)") } icon: { Image(systemName: "arrow.right.circle") }
                }
                .glassButton()
                .disabled(store.houdiniBlocked(houdiniConnection) != nil)
                .help(store.houdiniOffline(houdiniConnection)
                      ?? "Put \(DashboardStore.houdiniPlace(houdiniConnection)) on this frame (it should already be on this shot)")
                .houdiniOnly()
            }
            Button {
                Task { await load(reuse: false) }
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .glassButton()
            .help("Media links expire after ~15 minutes; reload if playback stops working")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Centred on the window, whatever the widths of the title and buttons.
        .overlay {
                if let data, data.versions.count > 1 {
                    GlassSegmented(options: data.tracks.map { ($0, $0) }
                                   + (data.versions.contains(where: { $0.kind == "movie" }) ? [("Compare", "Compare")] : []),
                                   selection: Binding(
                        get: { comparing ? "Compare" : track },
                        set: { value in
                            if value == "Compare" {
                                comparing = true
                                startCompare()
                            } else {
                                comparing = false
                                track = value
                                select(trackVersions.first)
                            }
                        }))
                    .demoTarget("viewerTracks")
                }
        }
    }

    // MARK: Single track

    private var singleView: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                stage(left).zoomGestures($zoom, place: "viewer")
                if selected?.kind == "movie" { transportBar }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            versionList
                .frame(width: 300)
        }
    }

    @ViewBuilder
    private func stage(_ clip: Clip) -> some View {
        ZStack {
            Color.black
            if let version = clip.version {
                if version.kind == "image", let url = version.url {
                    DesignImage(version: version, url: url).zoomed(zoom)
                } else if version.url != nil {
                    ZStack {
                        PlayerSurface(player: clip.player) { clip.frameOnScreen = $0 }
                        // Not on pause: a frame is already on screen then.
                        if let standIn = standIns[ObjectIdentifier(clip)] {
                            Image(decorative: standIn, scale: 1).resizable().interpolation(.medium)
                                .aspectRatio(contentMode: .fit)
                        } else if !clip.isSaved && ((clip.isLoading && !clip.frameOnScreen) || transport.isSeeking) {
                            FilmstripFrame(version: version, transport: transport, loading: clip.isLoading)
                        }
                    }
                    .zoomed(zoom)
                } else {
                    Text("No media on this version").foregroundStyle(.secondary)
                }
            } else {
                Text("Nothing to show").foregroundStyle(.secondary)
            }
        }
        .clipped()
    }

    private var versionList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(trackVersions) { version in
                        let isSelected = version.id == selected?.id
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Thumbnail(url: version.thumb.map { store.root.appendingPathComponent($0) }, width: 108,
                                          filmstrip: version.filmstrip.flatMap(URL.init(string:)).map(FilmstripStore.diskURL(for:))
                                            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil })
                                    .task { if version.filmstrip != nil { _ = FilmstripStore.shared.strip(for: version) } }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(version.versionLabel).font(.headline)
                                    HStack(spacing: 6) {
                                        StatusPill(code: version.status, name: version.statusName)
                                        if let date = version.createdDate {
                                            Text(SectionTable.relativeText(date)).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    if let author = version.author {
                                        Text(author).font(.caption).foregroundStyle(Person.color(author))
                                    }
                                }
                            }
                            if isSelected {
                                if version.notes.isEmpty {
                                    Text("No notes on this version").font(.caption).foregroundStyle(.secondary)
                                }
                                ForEach(version.notes) { note in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Avatar(name: note.author, size: 16)
                                            Person.byline(note.author, [note.createdDate.map(SectionTable.relativeText)])
                                                .font(.caption.weight(.semibold))
                                        }
                                        Text(note.content).font(.callout).textSelection(.enabled)
                                        let frames = NoteFrames.ranges(in: note.content)
                                        if !frames.isEmpty, version.kind == "movie" {
                                            HStack(spacing: 6) {
                                                ForEach(Array(frames.enumerated()), id: \.offset) { _, span in
                                                    Button {
                                                        if transport.isPlaying { transport.togglePlay() }
                                                        transport.seek(to: NoteFrames.seconds(span.lowerBound, firstFrame: version.firstFrame ?? 1001, fps: version.fps))
                                                    } label: {
                                                        Label {
                                                            // verbatim: no "1,012" grouping in frame numbers
                                                            Text(verbatim: span.count > 1 ? "f\(span.lowerBound)–\(span.upperBound)" : "f\(span.lowerBound)")
                                                        } icon: {
                                                            Image(systemName: "arrow.right.to.line")
                                                        }
                                                        .font(.caption)
                                                    }
                                                    .buttonStyle(.borderless)
                                                    .help("Jump to this frame")
                                                }
                                            }
                                        }
                                        if version.kind == "movie" {
                                            ReplyBox(noteId: note.id,
                                                     prefix: { "f\(transport.frame + (version.firstFrame ?? 1001)): " },
                                                     openRequest: note.id == version.notes.first?.id ? replyRequest : 0)
                                        }
                                    }
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? Color.accentColor.opacity(0.18) : .clear)
                        .contentShape(Rectangle())
                        .onTapGesture { select(version) }
                        .id(version.id)
                        Divider()
                    }
                }
            }
            .onChange(of: selected?.id) { _, id in
                if let id { withAnimation { proxy.scrollTo(id) } }
            }
        }
    }

    // MARK: Compare

    private func compareView(_ data: MediaData) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 1) {
                comparePane(side: 0, clip: left, version: compareLeft, data: data)
                comparePane(side: 1, clip: right, version: compareRight, data: data)
            }
            transportBar
        }
    }

    /// One side of Compare: step pills, then that step's versions in a short
    /// dropdown, over its picture. The active side (outlined) takes ↑/↓ and
    /// ⇧←/⇧→; click a side or press Tab.
    private func comparePane(side: Int, clip: Clip, version: MediaVersion?, data: MediaData) -> some View {
        let movies = data.versions.filter { $0.kind == "movie" }
        let steps = data.tracks.filter { track in movies.contains { $0.track == track } }
        let inStep = movies.filter { $0.track == version?.track }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                GlassSegmented(options: steps.map { ($0, steps.count > 4 ? Self.shortStep($0) : $0) },
                               selection: Binding(
                                   get: { version?.track ?? steps.first ?? "" },
                                   set: { step in
                                       if let newest = movies.first(where: { $0.track == step }) { setCompare(side, newest) }
                                   }))
                Menu {
                    ForEach(inStep) { option in
                        Button {
                            setCompare(side, option)
                        } label: {
                            if option.id == version?.id {
                                Label("\(option.versionLabel) · \(option.statusName ?? "")", systemImage: "checkmark")
                            } else {
                                Text("\(option.versionLabel) · \(option.statusName ?? "")")
                            }
                        }
                    }
                } label: {
                    Text(version?.versionLabel ?? "—").monospacedDigit()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                if let version { StatusPill(code: version.status, name: version.statusName) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            stage(clip)
                .overlay {
                    // Click to make this side the one the keys act on.
                    Color.clear.contentShape(Rectangle()).onTapGesture { activeSide = side }
                }
                .overlay {
                    if activeSide == side {
                        Rectangle().stroke(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
                    }
                }
                .zoomGestures($zoom, place: "compare")
        }
    }

    static func shortStep(_ step: String) -> String {
        switch step {
        case "Animation": "Anim"
        case "QC Renders": "QC"
        case "Layout": "Lay"
        default: step
        }
    }

    private func setCompare(_ side: Int, _ version: MediaVersion) {
        activeSide = side
        if side == 0 { compareLeft = version } else { compareRight = version }
        swap(side == 0 ? left : right, to: version, playing: [left, right])
    }

    /// Keys in Compare, for the active side: ↑/↓ version within its category,
    /// ⇧←/⇧→ category (⇧← past the first leaves Compare), Tab switches side.
    private func compareKey(_ key: String) {
        guard let data else { return }
        if key == "tab" { activeSide = 1 - activeSide; return }
        let current = activeSide == 0 ? compareLeft : compareRight
        let movies = data.versions.filter { $0.kind == "movie" }
        switch key {
        case "up", "down":
            let list = movies.filter { $0.track == current?.track }
            guard let index = list.firstIndex(where: { $0.id == current?.id }) else { return }
            let next = min(max(index + (key == "up" ? -1 : 1), 0), list.count - 1)
            if next != index { setCompare(activeSide, list[next]) }
        default:
            let tracks = data.tracks.filter { track in movies.contains { $0.track == track } }
            let index = tracks.firstIndex(of: current?.track ?? "") ?? 0
            let next = index + (key == "shift-left" ? -1 : 1)
            if next < 0 { switchTrack(-1); return }  // back out of Compare
            guard next < tracks.count, let newest = movies.first(where: { $0.track == tracks[next] }) else { return }
            setCompare(activeSide, newest)
        }
    }

    // MARK: Transport

    /// Frames the selected version's notes mention, as spans on the scrub bar.
    private var noteMarkers: [ClosedRange<Double>] {
        guard !comparing, let version = selected, version.kind == "movie" else { return [] }
        let first = version.firstFrame ?? 1001
        return version.notes.flatMap { NoteFrames.ranges(in: $0.content) }.map { range in
            let lo = range.lowerBound < first && range.upperBound >= first
                ? 0
                : NoteFrames.seconds(range.lowerBound, firstFrame: first, fps: version.fps)
            let hi = NoteFrames.seconds(range.upperBound, firstFrame: first, fps: version.fps)
            return min(lo, hi)...max(lo, hi)
        }
    }

    private var transportBar: some View {
        TransportBar(transport: transport, firstFrame: left.version?.firstFrame ?? 1, markers: noteMarkers)
    }

    // MARK: Keys

    private var shortcuts: some View {
        Group {
            // Space and the arrows come from the app's key monitor (store.viewerKey).
            Button("") { close() }.keyboardShortcut(.escape, modifiers: [])
        }
        .disabled(store.isTyping)
        .accessibilityHidden(true)
        .opacity(0)
        .allowsHitTesting(false)
    }

    /// Demo tour hooks: "next", "track:<name>", "compare", "play".
    private func runDemo(_ command: String?) {
        guard let command else { return }
        if command == "next" { flip(1) }
        if command == "play" { transport.togglePlay() }
        if command == "compare" {
            comparing = true
            startCompare()
        }
        if command.hasPrefix("track:") {
            comparing = false
            track = String(command.dropFirst(6))
            select(trackVersions.first)
        }
        store.demoViewerCommand = nil
    }

    /// ↑/↓ flip through the track's versions.
    /// ⇧←/⇧→: the previous or next playblast category, same rules as ↑/↓ (the
    /// playhead stays, the newest version there fades in at the same moment).
    private func switchTrack(_ step: Int) {
        guard let data, !data.tracks.isEmpty else { return }
        // Compare is the last stop, as on the slider, when there are movies to compare.
        let stops = data.tracks + (data.versions.contains { $0.kind == "movie" } ? ["Compare"] : [])
        let current = comparing ? stops.count - 1 : (stops.firstIndex(of: track) ?? 0)
        let next = min(max(current + step, 0), stops.count - 1)
        guard next != current else { return }
        store.log("viewer: track \(stops[next])")
        if stops[next] == "Compare" {
            comparing = true
            startCompare()
            return
        }
        comparing = false
        track = stops[next]
        select(trackVersions.first)
    }

    private func flip(_ step: Int) {
        guard !comparing, let current = trackVersions.firstIndex(where: { $0.id == selected?.id }) else { return }
        let next = min(max(current + step, 0), trackVersions.count - 1)
        store.log("viewer: \(trackVersions[next].code)")
        select(trackVersions[next])
    }
}


// MARK: - Quick Look

/// Space-bar preview, like Finder's Quick Look: the newest relevant version of
/// the selected row, looping silently. ↑/↓ move through rows and it follows;
/// Space or Esc closes; double-click opens the full viewer.
struct QuickLookPanel: View {
    @Environment(DashboardStore.self) private var store
    let item: Item

    @State private var version: MediaVersion?
    @State private var loading = true
    @State private var clip = Clip()
    @State private var transport = Transport()
    @State private var looper: Any?
    @State private var zoom = ZoomPan()
    /// When the preview opened; drives the instant filmstrip playback.
    @State private var opened = Date()
    @State private var loggedReady = false
    /// Set once the video is playing the frame the filmstrip was on; the
    /// filmstrip then fades out over it.
    @State private var handedOver = false
    /// True once the video is moving in sync and owns the clock: the filmstrip
    /// locks to `clip.player.currentTime()` through the fade so both layers
    /// display the exact same frame with zero jitter.
    @State private var handingOver = false
    /// Set after the fade-out animation finishes so the filmstrip TimelineView pauses.
    @State private var stripHidden = false
    /// True only when the movie was already known to be saved on disk at open time;
    /// prevents snapping a filmstrip that already started playing back to frame 0.
    @State private var heldAtStart = false

    /// The row's own filmstrip, already on disk.
    private var rowStrip: URL? { item.filmstrip.map { store.root.appendingPathComponent($0) } }

    /// The version the preview is about to play; known at once when the row's
    /// media was prefetched on selection.
    private var upcoming: MediaVersion? {
        version ?? store.cachedMedia(for: item).flatMap { DashboardStore.previewPick(for: item, in: $0) }
    }

    /// The whole filmstrip to show before the video takes over. Always the
    /// strip of the version that will play; the row's strip is only used before
    /// that version is known (pressed Space before the prefetch finished).
    /// The movie about to play is saved on disk (VideoCache).
    private var upcomingSaved: Bool {
        upcoming?.url.map(VideoCache.isSaved) ?? false
    }

    private var strip: CGImage? {
        guard let upcoming else { return rowStrip.flatMap(StripCache.image(at:)) }
        guard let remote = upcoming.filmstrip.flatMap(URL.init(string:)) else { return nil }
        // Same file on disk as the row's strip in the normal case (the row's strip
        // is the shot's newest playblast too), so it's read straight away and
        // nothing switches or flashes.
        let disk = FilmstripStore.diskURL(for: remote)
        if let image = StripCache.image(at: disk) { return image }
        return FilmstripStore.shared.strip(for: upcoming)  // not on disk yet: fetch
            ?? rowStrip.flatMap(StripCache.image(at:))
    }

    /// Consistent clip length used by both the filmstrip and hand-over math.
    private var clipLength: Double {
        let mp4 = clip.player.currentItem?.duration.seconds ?? 0
        if mp4.isFinite && mp4 > 0 { return mp4 }
        if let v = upcoming, let frames = v.frames, frames > 0, v.fps > 0 {
            return Double(frames) / v.fps
        }
        return item.filmstripSeconds ?? 0
    }

    /// Where the filmstrip is, 0-1 through the clip. Before hand-over it runs
    /// on the wall clock at the clip's real speed; once the video takes over
    /// (`handingOver`) it locks to the player's own clock, so both layers show
    /// the exact same frame throughout the fade.
    private func stripProgress(at date: Date) -> Double {
        let length = clipLength
        if handingOver, length > 0 {
            let t = clip.player.currentTime().seconds
            if t.isFinite && t >= 0 {
                return (t / length).truncatingRemainder(dividingBy: 1)
            }
        }
        if length > 0 {
            return (date.timeIntervalSince(opened) / length).truncatingRemainder(dividingBy: 1)
        }
        guard let strip else { return 0 }
        let tiles = Double(max(strip.width / FilmstripStore.tileWidth, 1))
        return (date.timeIntervalSince(opened) * 12 / tiles).truncatingRemainder(dividingBy: 1)
    }

    /// Instant layer: the filmstrip playing, or the thumbnail until it arrives.
    @ViewBuilder
    private var instantPreview: some View {
        if let strip {
            TimelineView(.animation(paused: stripHidden)) { context in
                let tiles = max(strip.width / FilmstripStore.tileWidth, 1)
                // Only hold frame 0 if we knew at open time the movie was already on disk.
                let progress = (heldAtStart && !handingOver) ? 0 : stripProgress(at: context.date)
                let index = min(max(Int(progress * Double(tiles)), 0), tiles - 1)
                if let frame = strip.cropping(to: CGRect(x: index * FilmstripStore.tileWidth, y: 0,
                                                        width: FilmstripStore.tileWidth, height: strip.height)) {
                    Image(decorative: frame, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                }
            }
        } else if let thumb = item.thumb, let image = ThumbnailCache.image(for: store.root.appendingPathComponent(thumb)) {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
        }
    }

    var body: some View {
        let isImage = version?.kind == "image"
        let hasMovie = version?.kind == "movie" && version?.url != nil
        let hasNoMedia = !loading && version == nil
        ZStack {
            Color.black.opacity(0.25)
                .contentShape(Rectangle())
                .onTapGesture { store.quickLook = false }
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    Group {
                        if isImage, let version, let url = version.url {
                            DesignImage(version: version, url: url)
                        } else if hasNoMedia {
                            Text("No media for this item").foregroundStyle(.secondary)
                        } else {
                            // Keep PlayerSurface and instantPreview at stable structural
                            // positions across loading -> loaded so SwiftUI never tears
                            // down and recreates the filmstrip when `version` arrives.
                            PlayerSurface(player: clip.player) { clip.frameOnScreen = $0 }
                                .opacity(hasMovie ? 1 : 0)
                            instantPreview
                                .opacity(handedOver ? 0 : 1)
                                .allowsHitTesting(false)
                            if let version, handedOver && transport.isSeeking {
                                FilmstripFrame(version: version, transport: transport, loading: false)
                            }
                        }
                    }
                    .zoomed(zoom)
                }
                .clipped()
                .aspectRatio(16 / 9, contentMode: .fit)
                // Double-click here opens the full viewer, so it doesn't reset the zoom.
                .zoomGestures($zoom, doubleClickResets: false, place: "quicklook")
                // Always there for shots (inactive until the video takes over), so
                // nothing pops in and shifts the layout at hand-over.
                if item.linkType != "Asset" {
                    // Frame numbers from the row until the version list arrives, so the
                    // counter doesn't jump from "3" to "1034".
                    TransportBar(transport: transport,
                                 firstFrame: version?.firstFrame ?? item.filmstripFirstFrame ?? 1, compact: true)
                        .disabled(!handedOver)
                        .opacity(handedOver ? 1 : 0.45)
                        .animation(.easeOut(duration: 0.2), value: handedOver)
                }
                HStack(spacing: 8) {
                    Text(item.shortTitle).font(.headline)
                    if let version {
                        Text("\(version.track) · \(version.versionLabel)").foregroundStyle(.secondary)
                        StatusPill(code: version.status, name: version.statusName)
                        if !version.notes.isEmpty {
                            Label("\(version.notes.count)", systemImage: "text.bubble").foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text("Double-click for the full viewer").font(.caption).foregroundStyle(.tertiary)
                }
                .padding(10)
            }
            .frame(maxWidth: 760)
            // Inner corners follow the outer ones at the padding's distance, so the
            // video sits inside the rounded glass instead of being cut by it.
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            // The panel floats on Liquid Glass, like Quick Look in Finder on macOS 26.
            .padding(12)
            .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
            .padding(40)
            .onTapGesture(count: 2) {
                store.quickLook = false
                store.openMedia(for: item)
            }
        }
        .task(id: item.id) { await load() }
        .onChange(of: item.id) { _, _ in zoom = ZoomPan() }
        .task(id: item.id) {
            // Before the video takes over, the (dimmed) scrubber follows the strip,
            // so it doesn't sit at 0 and then jump at hand-over.
            while !Task.isCancelled && !handingOver && !handedOver {
                let length = clipLength
                if length > 0 { transport.seconds = (heldAtStart ? 0 : stripProgress(at: Date())) * length }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        .onChange(of: store.quickLookStep) { _, step in
            guard let step else { return }
            // Stepping before the video has taken over used to be ignored; now it
            // ends the hand-over on the spot (paused, on the strip's frame) and steps.
            if !handedOver, version?.kind == "movie" {
                handingOver = true
                transport.followsPlayer = true
                handedOver = true
                stripHidden = true
            }
            transport.step(step.delta)
            store.lastFrameStep = Date()
            store.quickLookStep = nil
        }
        .onDisappear {
            if let looper { NotificationCenter.default.removeObserver(looper); self.looper = nil }
            transport.detach()
            clip.player.pause()
        }
        .onChange(of: clip.isLoading) { _, isLoading in
            guard !isLoading, !loggedReady, version != nil else { return }
            loggedReady = true
            store.log("quicklook \(item.shortTitle): first video frame after \(Int(Date().timeIntervalSince(opened) * 1000)) ms")
        }
    }

    /// How long a paused, pre-seeked player takes to start moving; learned per run.
    @MainActor static var startLatency = 0.12

    /// Filmstrip → video without a jump: wait (paused) until the stream can
    /// play, seek it to the frame the filmstrip is showing right then, start it,
    /// lock the filmstrip to the player's clock, and cross-fade once moving.
    private func handOver(to version: MediaVersion) async {
        let player = clip.player
        for _ in 0..<200 where player.currentItem?.status != .readyToPlay {  // up to ~10 s
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled, player.currentItem?.status == .readyToPlay else { return }
        let frames = Double(version.frames ?? 0)
        let length = clipLength
        let isLocal = version.url.flatMap(VideoCache.file(for:)) != nil

        // Saved on disk: seeking a local file is near-instant. If we held the
        // strip at frame 0 from open, start at 0; if the strip already played
        // forward while metadata loaded, seek straight to the strip's frame so
        // it never snaps back to 0.
        if isLocal {
            let startAt = (heldAtStart || strip == nil || length <= 0)
                ? 0.0
                : stripProgress(at: Date()) * length
            await player.seek(to: CMTime(seconds: startAt, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            player.play()
            transport.isPlaying = true
            for _ in 0..<40 where !clip.frameOnScreen || player.currentTime().seconds <= startAt + 0.005 {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !Task.isCancelled else { return }
            handingOver = true
            transport.followsPlayer = true
            withAnimation(.easeOut(duration: heldAtStart ? 0.12 : 0.2)) { handedOver = true }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                if handedOver { stripHidden = true }
            }
            store.log("quicklook \(item.shortTitle): played saved movie at \(Int(Date().timeIntervalSince(opened) * 1000)) ms (from \(String(format: "%.2fs", startAt)))")
            return
        }

        var target = 0.0
        if strip != nil, length > 0 {
            // Seek the paused video *ahead* of the strip, wait for that frame to be
            // decoded and buffered, then start it the moment the strip (still playing
            // on the wall clock) arrives there.
            var lead = 0.45
            for _ in 0..<6 {
                guard !Task.isCancelled else { return }
                let stripTime = stripProgress(at: Date()) * length
                target = (stripTime + lead).truncatingRemainder(dividingBy: length)
                if length - target < 0.25 { target = 0 }  // don't start a few frames before the loop
                await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                  toleranceBefore: .zero, toleranceAfter: .zero)
                // Wait for both a decoded frame and a small forward buffer so the
                // video doesn't stutter immediately after the fade.
                let minBuffer = min(target + 0.35, max(length - 0.05, 0))
                for _ in 0..<40 {
                    guard !Task.isCancelled else { return }
                    let buffered = player.currentItem?.loadedTimeRanges
                        .map { $0.timeRangeValue.end.seconds }
                        .max() ?? 0
                    let readyToStream = (player.currentItem?.isPlaybackLikelyToKeepUp ?? false) || buffered >= minBuffer
                    if clip.frameOnScreen && readyToStream { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard !Task.isCancelled else { return }
                var wait = target - stripProgress(at: Date()) * length
                if wait < -length / 2 { wait += length }  // strip wrapped round meanwhile
                let startLatency = Self.startLatency
                if wait > startLatency {
                    try? await Task.sleep(for: .seconds(wait - startLatency))
                    guard !Task.isCancelled else { return }
                    break
                }
                lead += 0.3  // too slow this time: aim further ahead
            }
        }
        guard !Task.isCancelled else { return }
        let pressedPlay = Date()
        player.play()
        transport.isPlaying = true
        // Don't fade until the picture is actually advancing.
        for _ in 0..<100 where player.currentTime().seconds <= target + 0.005 {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard !Task.isCancelled else { return }
        let measured = Date().timeIntervalSince(pressedPlay)
        if measured < 0.5 { Self.startLatency = Self.startLatency * 0.5 + measured * 0.5 }  // learn it
        // Still hidden under the strip: if the video started a few frames off,
        // nudge its speed until it's on the strip's frame, then lock and fade.
        if strip != nil, length > 0 {
            let frame = 1 / version.fps
            for _ in 0..<60 {
                guard !Task.isCancelled else { player.rate = 1; return }
                var diff = stripProgress(at: Date()) * length - player.currentTime().seconds
                if diff > length / 2 { diff -= length }
                if diff < -length / 2 { diff += length }
                if abs(diff) < frame * 0.75 { break }
                player.rate = Float(min(max(1 + diff / 0.25, 0.5), 2))
                try? await Task.sleep(for: .milliseconds(20))
            }
            player.rate = 1
        }
        guard !Task.isCancelled else { return }
        // Diagnostics: what the strip shows vs what the video shows at the fade.
        let mp4Length = player.currentItem?.duration.seconds ?? .nan
        let rawClipLength = frames / version.fps
        let tiles = strip.map { max($0.width / FilmstripStore.tileWidth, 1) } ?? 0
        let now = player.currentTime().seconds
        let stripTile = Int(stripProgress(at: Date()) * Double(tiles))
        let videoFrame = Int((now * version.fps).rounded())
        let playable = player.currentItem?.loadedTimeRanges.first?.timeRangeValue.end.seconds ?? 0
        store.log(String(format: "handoff %@ %@: clip %.3fs (%d fr @ %.2f) mp4 %.3fs, tiles %d, target %.3fs, now %.3fs, video frame %d, strip tile %d (= frames %d-%d), buffered to %.2fs",
                         item.shortTitle, version.versionLabel, rawClipLength, Int(frames), version.fps, mp4Length, tiles,
                         target, now, videoFrame, stripTile, stripTile * Int(frames) / max(tiles, 1),
                         (stripTile + 1) * Int(frames) / max(tiles, 1) - 1, playable))
        // Lock the filmstrip to the player's own clock through the entire cross-fade
        // so both layers advance on the exact same frame with zero pop or drift.
        handingOver = true
        transport.followsPlayer = true
        withAnimation(.easeOut(duration: 0.22)) { handedOver = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            if handedOver { stripHidden = true }
        }
        Task { [player, store, item] in  // stalls just after hand-over
            var stalls = 0
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(50))
                if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { stalls += 1 }
            }
            if stalls > 0 { store.log("handoff \(item.shortTitle): stalled \(stalls * 50) ms in the 2 s after") }
        }
        store.log("quicklook \(item.shortTitle): handed over to video at \(Int(Date().timeIntervalSince(opened) * 1000)) ms")
    }

    private func load() async {
        opened = Date()
        loggedReady = false
        handedOver = false
        handingOver = false
        stripHidden = false
        loading = true
        version = nil
        heldAtStart = upcomingSaved
        clip.load(nil)
        transport.expectedDuration = item.filmstripSeconds ?? 0
        defer { loading = false }
        guard let data = try? await store.loadPreview(for: item), !Task.isCancelled else { return }
        store.log("quicklook \(item.shortTitle): media list after \(Int(Date().timeIntervalSince(opened) * 1000)) ms")
        let pick = DashboardStore.previewPick(for: item, in: data)
        // If the filmstrip was already playing with an estimated/fallback speed before
        // metadata arrived, rebase `opened` so the strip never jumps backward/forward
        // when the true clip duration becomes known.
        if !heldAtStart, let pick, let frames = pick.frames, frames > 0, pick.fps > 0 {
            let now = Date()
            let currentProgress = stripProgress(at: now)
            let newLength = Double(frames) / pick.fps
            opened = now.addingTimeInterval(-currentProgress * newLength)
        }
        version = pick
        if pick?.kind != "movie" {
            handedOver = true
            stripHidden = true
        }
        if let pick, pick.filmstrip != nil, store.cachedMedia(for: item) == nil || version == nil {
            _ = FilmstripStore.shared.strip(for: pick)
        }
        clip.load(pick, warm: pick.flatMap { store.warmAsset(for: $0.id) })
        clip.player.isMuted = true
        let shown = transport.seconds  // the strip is already playing; don't snap the knob to 0
        transport.attach([clip])
        transport.seconds = shown
        transport.loops = true
        transport.followsPlayer = false  // the strip drives the scrubber until hand-over
        if let looper { NotificationCenter.default.removeObserver(looper) }
        looper = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: clip.player.currentItem, queue: .main
        ) { [transport] _ in
            MainActor.assumeIsolated {
                // Loop while playing; a scrubbed/paused clip stays where it is.
                guard transport.isPlaying else { return }
                transport.restartLoop()
            }
        }
        if pick?.kind == "movie", let pick {
            await handOver(to: pick)
        }
    }
}

import AVFoundation
import AppKit
import ScreenCaptureKit
import SwiftUI

/// Demo mode for the explainer video (SGD_DEMO=1): made-up shows, people,
/// notes and media from demo/demo.json; no ShotGrid calls at all.
/// SGD_DEMO_TOUR=1 also plays a captioned tour and records the app's own
/// window to build/demo/explainer.mp4.
enum Demo {
    static let enabled = ProcessInfo.processInfo.environment["SGD_DEMO"] == "1" || test != nil
    /// SGD_TEST=1 (or a comma list of screens, e.g. "ready,inbox"): demo data,
    /// one still per screen to build/test/<screen>.png, then quit. A few seconds,
    /// for checking layout; the tour is for the explainer video.
    static let test: Set<String>? = ProcessInfo.processInfo.environment["SGD_TEST"].map { value in
        value == "1" ? [] : Set(value.split(separator: ",").map { String($0) })
    }
    static let tour = ["1", "trailer"].contains(ProcessInfo.processInfo.environment["SGD_DEMO_TOUR"] ?? "")
    /// SGD_DEMO_TOUR=trailer: short takes of every feature for demo/trailer.swift.
    static let trailer = ProcessInfo.processInfo.environment["SGD_DEMO_TOUR"] == "trailer"
    /// Demo and test runs keep their settings (list, tabs, filters, folds) in their
    /// own domain, wiped at launch, so a run beside your dashboard never moves it
    /// or puts its own settings back over yours when it quits (Daniel, 2026-10-15).
    /// Profiling (SGD_PROFILE) drives lists on real saved data: its own settings too.
    static let separateSettings = enabled || ProcessInfo.processInfo.environment["SGD_PROFILE"] == "1"
    static let defaultsDomain = separateSettings ? "com.kingtacos.shotgrid-dashboard.demo"
                                                 : (Bundle.main.bundleIdentifier ?? "ShotGridDashboard")
    static let defaults: UserDefaults = {
        guard separateSettings, let suite = UserDefaults(suiteName: defaultsDomain) else { return .standard }
        suite.removePersistentDomain(forName: defaultsDomain)
        return suite
    }()

    struct File: Decodable {
        let project: String
        let patch: DashboardPatch
        let shotMedia: MediaData
        let assetMedia: MediaData
    }

    /// Loads demo.json, pointing media paths at local files, and draws any
    /// thumbnails and movies it references that don't exist yet.
    static func load(root: URL) throws -> File {
        var text = try String(contentsOf: root.appendingPathComponent("demo/demo.json"), encoding: .utf8)
        text = text.replacingOccurrences(of: "\"demo/media/", with: "\"\(root.appendingPathComponent("demo/media").absoluteString)/")
        let file = try JSONDecoder().decode(File.self, from: Data(text.utf8))
        try prepare(file, root: root)
        return file
    }

    private static func prepare(_ file: File, root: URL) throws {
        let fm = FileManager.default
        for dir in ["demo/thumbs", "demo/media"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let thumbs = Set(file.patch.sections.flatMap(\.items).compactMap(\.thumb))
        for path in thumbs {
            let url = root.appendingPathComponent(path)
            if !fm.fileExists(atPath: url.path) {
                try png(frame(name: url.deletingPathExtension().lastPathComponent, size: CGSize(width: 480, height: 270), t: 0.3), to: url)
            }
        }
        for version in file.shotMedia.versions + file.assetMedia.versions {
            guard let url = version.url, !fm.fileExists(atPath: url.path) else { continue }
            if version.kind == "image" {
                try png(frame(name: version.code, size: CGSize(width: 1280, height: 720), t: 0.6), to: url)
            } else {
                try movie(name: version.code, frames: version.frames ?? 48, to: url)
            }
        }
    }

    /// Stable 0-1 hue from a name (String.hashValue changes every run).
    static func hue(for name: String) -> CGFloat {
        CGFloat(name.unicodeScalars.reduce(0) { ($0 * 31 + Int($1.value)) % 997 }) / 997
    }

    /// A stand-in "FX" frame: muted gradient, a soft orb drifting slowly with t,
    /// and a label. Colour depends only on `seed`, so clips never flicker.
    static func frame(name: String, size: CGSize, t: CGFloat, seed: String? = nil) -> CGImage {
        let hue = Self.hue(for: seed ?? name)
        let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let top = NSColor(hue: hue, saturation: 0.55, brightness: 0.35, alpha: 1).cgColor
        let bottom = NSColor(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.12, alpha: 1).cgColor
        let gradient = CGGradient(colorsSpace: nil, colors: [top, bottom] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: .zero, options: [])
        let center = CGPoint(x: size.width * (0.35 + 0.3 * t), y: size.height * (0.5 + 0.06 * sin(t * .pi)))
        let glow = CGGradient(colorsSpace: nil, colors: [
            NSColor(hue: (hue + 0.1).truncatingRemainder(dividingBy: 1), saturation: 0.35, brightness: 0.85, alpha: 0.7).cgColor,
            NSColor(hue: (hue + 0.1).truncatingRemainder(dividingBy: 1), saturation: 0.5, brightness: 0.8, alpha: 0).cgColor,
        ] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center,
                               endRadius: size.height * 0.28, options: [])
        let nsctx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsctx
        let label = NSAttributedString(string: name, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size.height * 0.07, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.85),
        ])
        label.draw(at: CGPoint(x: size.height * 0.06, y: size.height * 0.06))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    private static func png(_ image: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }

    private static func movie(name: String, frames: Int, to url: URL) throws {
        let size = CGSize(width: 960, height: 540)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            let image = frame(name: "\(name)  f\(1001 + index)", size: size,
                              t: CGFloat(index) / CGFloat(max(frames - 1, 1)), seed: name)
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32ARGB, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            ctx.draw(image, in: CGRect(origin: .zero, size: size))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 24))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
    }
}

/// One still of this app's main window (test mode).
@MainActor
enum WindowStill {
    static func save(_ window: NSWindow, to url: URL) async throws {
        let content = try await SCShareableContent.current
        guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw NSError(domain: "WindowStill", code: 1, userInfo: [NSLocalizedDescriptionKey: "window not shareable"])
        }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * window.backingScaleFactor)
        config.height = Int(window.frame.height * window.backingScaleFactor)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: scWindow), configuration: config)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try png.write(to: url)
    }
}

/// Records this app's main window (only) to a movie with ScreenCaptureKit.
@available(macOS 15.0, *)
@MainActor
final class WindowRecorder: NSObject, SCRecordingOutputDelegate {
    private var stream: SCStream?
    private var output: SCRecordingOutput?

    func start(window: NSWindow, overlay: NSWindow? = nil, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let content = try await SCShareableContent.current
        guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw NSError(domain: "WindowRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "window not shareable"])
        }
        let config = SCStreamConfiguration()
        let scale = window.backingScaleFactor
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        let filter: SCContentFilter
        if let overlay, let scOverlay = content.windows.first(where: { $0.windowID == CGWindowID(overlay.windowNumber) }),
           let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: window.frame.midX, y: 0)) }) ?? content.displays.first {
            // Only our two windows, cropped to the app window (Quartz: top-left origin).
            filter = SCContentFilter(display: display, including: [scWindow, scOverlay])
            let mainHeight = NSScreen.screens.first?.frame.height ?? 0
            let quartzY = mainHeight - window.frame.maxY
            config.sourceRect = CGRect(x: window.frame.minX - display.frame.minX, y: quartzY - display.frame.minY,
                                       width: window.frame.width, height: window.frame.height)
        } else {
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = false
        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = url
        recordingConfig.outputFileType = .mp4
        let output = SCRecordingOutput(configuration: recordingConfig, delegate: self)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()
        self.stream = stream
        self.output = output
    }

    private var finished: CheckedContinuation<Void, Never>?
    private var didFinish = false

    /// Stops and waits (up to 5 s) until the movie file is finalized.
    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        guard output != nil, !didFinish else { return }
        await withCheckedContinuation { continuation in
            finished = continuation
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                self.finish()
            }
        }
        output = nil
    }

    private func finish() {
        didFinish = true
        finished?.resume()
        finished = nil
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
        Task { @MainActor in self.finish() }
    }
}

/// Caption shown along the bottom of the window during the demo tour.
struct DemoCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.title3.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .background(.black.opacity(0.78), in: Capsule())
            .foregroundStyle(.white)
            .shadow(radius: 12)
            .padding(.bottom, 28)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .id(text)
    }
}

// MARK: - Tour cursor and keystrokes

/// Named UI spots the tour's cursor can travel to (demo tour only).
@MainActor
enum DemoTargets {
    private static var views: [String: WeakView] = [:]

    final class WeakView { weak var view: NSView?; init(_ v: NSView) { view = v } }

    static func register(_ name: String, _ view: NSView) { views[name] = WeakView(view) }

    /// Current on-screen rect (Cocoa screen coordinates).
    static func screenRect(_ name: String) -> CGRect? {
        guard let view = views[name]?.view, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

private struct DemoTargetReporter: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DemoTargets.register(name, view)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { DemoTargets.register(name, view) }
}

extension View {
    /// Marks a control so the demo tour's cursor can point at it. No-op normally.
    @ViewBuilder
    func demoTarget(_ name: String) -> some View {
        if Demo.tour {
            background(DemoTargetReporter(name: name))
        } else {
            self
        }
    }
}

/// Fake pointer and key caps for the recording, drawn in a transparent
/// window floating over the app window.
@MainActor
@Observable
final class DemoPointer {
    var point = CGPoint.zero     // Cocoa screen coordinates
    var pressed = false
    var keys: String?
    var visible = false
    @ObservationIgnored var window: NSWindow?
    /// Called on every click and key press (the trailer logs them for its click sounds).
    @ObservationIgnored var onAction: (() -> Void)?

    func show(over main: NSWindow) {
        let overlay = NSWindow(contentRect: main.frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.ignoresMouseEvents = true
        overlay.hasShadow = false
        overlay.level = .floating
        overlay.contentView = NSHostingView(rootView: DemoPointerView(pointer: self, frame: { [weak overlay] in
            overlay?.frame ?? .zero
        }))
        overlay.orderFront(nil)
        window = overlay
        point = CGPoint(x: main.frame.midX, y: main.frame.midY)
        visible = true
    }

    func hide() { window?.orderOut(nil); window = nil }

    /// `at` is a 0-1 position across the control (e.g. one segment of a picker);
    /// rows default to their name rather than their middle.
    func move(to name: String, at: CGFloat? = nil) async {
        guard let rect = DemoTargets.screenRect(name) else { return }
        let x = at.map { rect.minX + rect.width * $0 }
            ?? (name.hasPrefix("row:") || name.hasPrefix("inbox:") ? rect.minX + 110 : rect.midX)
        withAnimation(.easeInOut(duration: 0.55)) { point = CGPoint(x: x, y: rect.midY) }
        try? await Task.sleep(for: .milliseconds(650))
    }

    /// Moves to a control, shows a click, then runs the action.
    func click(_ name: String, at: CGFloat? = nil, _ action: () -> Void = {}) async {
        await move(to: name, at: at)
        withAnimation(.easeOut(duration: 0.12)) { pressed = true }
        onAction?()
        action()
        try? await Task.sleep(for: .milliseconds(180))
        withAnimation(.easeOut(duration: 0.25)) { pressed = false }
        try? await Task.sleep(for: .milliseconds(250))
    }

    /// Shows a key cap (e.g. "Space", "↓", "⌘R") while running the action.
    func press(_ label: String, _ action: () -> Void = {}) async {
        // The trailer draws its own key captions.
        if !Demo.trailer { withAnimation(.easeOut(duration: 0.15)) { keys = label } }
        onAction?()
        action()
        try? await Task.sleep(for: .milliseconds(900))
        withAnimation(.easeIn(duration: 0.25)) { keys = nil }
        try? await Task.sleep(for: .milliseconds(250))
    }
}

private struct DemoPointerView: View {
    let pointer: DemoPointer
    let frame: () -> CGRect

    var body: some View {
        GeometryReader { _ in
            let f = frame()
            let local = CGPoint(x: pointer.point.x - f.minX, y: f.maxY - pointer.point.y)
            ZStack(alignment: .topLeading) {
                if pointer.visible {
                    Circle()
                        .fill(Color.accentColor.opacity(pointer.pressed ? 0.35 : 0))
                        .frame(width: pointer.pressed ? 34 : 12, height: pointer.pressed ? 34 : 12)
                        .position(local)
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(.black)
                        .shadow(color: .white, radius: 0.5)
                        .shadow(color: .white, radius: 1.5)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
                        .scaleEffect(pointer.pressed ? 0.88 : 1)
                        .position(x: local.x + 8, y: local.y + 12)  // arrow tip on the point
                }
                if let keys = pointer.keys {
                    Text(keys)
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.35), lineWidth: 1))
                        .foregroundStyle(.white)
                        .position(x: f.width / 2, y: f.height - 90)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .frame(width: f.width, height: f.height)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Shot list for the product edit

/// Chapter marks written alongside the raw recording; demo/edit_video.swift
/// turns them into headline overlays and zooms.
@MainActor
final class DemoShotList {
    struct Mark: Encodable {
        let t: Double
        let title: String
        let subtitle: String
        /// Focus area, 0-1 of the window, top-left origin; nil = whole window.
        let focus: [Double]?
    }

    struct Payload: Encodable {
        let duration: Double
        let marks: [Mark]
        let clicks: [Double]
    }

    let start = Date()
    let window: NSWindow
    private(set) var marks: [Mark] = []
    private(set) var clicks: [Double] = []
    private var pending: (t: Double, title: String, subtitle: String, focus: [String])?

    init(window: NSWindow) { self.window = window }

    /// `focus` names one or more demo targets; the edit zooms to their union.
    /// It's measured when the chapter ends, once its views are on screen.
    func mark(_ title: String, _ subtitle: String, focus: [String] = []) {
        closePending()
        pending = (Date().timeIntervalSince(start), title, subtitle, focus)
    }

    /// A click or key press at this moment of the recording.
    func click() { clicks.append(Date().timeIntervalSince(start)) }

    private func closePending() {
        guard let p = pending else { return }
        var area: [Double]?
        let rects = p.focus.compactMap(DemoTargets.screenRect)
        if let first = rects.first {
            let rect = rects.dropFirst().reduce(first) { $0.union($1) }
            let f = window.frame
            area = [(rect.minX - f.minX) / f.width, (f.maxY - rect.maxY) / f.height,
                    rect.width / f.width, rect.height / f.height]
        }
        marks.append(Mark(t: p.t, title: p.title, subtitle: p.subtitle, focus: area))
        pending = nil
    }

    func write(to url: URL) throws {
        closePending()
        try JSONEncoder().encode(Payload(duration: Date().timeIntervalSince(start), marks: marks, clicks: clicks)).write(to: url)
    }
}

extension NSWindow {
    /// The dashboard window keeps its size and place across launches and rebuilds, under
    /// a fixed name (the lite app has its own defaults, so its own place).
    func rememberFrame() {
        let name = "Dashboard Main Window"
        guard frameAutosaveName != name else { return }
        let saved = UserDefaults.standard.string(forKey: "NSWindow Frame \(name)") != nil
        setFrameAutosaveName(name)
        if saved { setFrameUsingName(name) }  // the first launch keeps where it opened, and saves that
    }

    /// Demo and test windows: no frame autosave and no restore state, so their
    /// off-screen frame never becomes where your dashboard opens.
    func stopSavingState() {
        if !frameAutosaveName.isEmpty { setFrameAutosaveName("") }
        if isRestorable { isRestorable = false }
    }
}

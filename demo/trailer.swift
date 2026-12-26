// Cuts the trailer takes into a ~70-second product film with its own score.
//
//   open -n --env SGD_DEMO=1 --env SGD_DEMO_TOUR=trailer "build/ShotGrid Dashboard.app"
//   swiftc -O demo/trailer.swift -o build/trailer/edit && build/trailer/edit .
//
// Reads build/trailer/raw.mp4 and takes.json, writes build/trailer/trailer.mp4
// (1920x1080, 30 fps, H.264 + AAC). One continuous product shot: the window
// floats on a soft wallpaper; each feature is a still wide shot, then a still
// close-up spotlighting the part that matters, joined by a short dissolve. Picture and score share a 100 BPM grid (beat b = b * 0.6 s).
// `edit . stills 30 45` writes build/trailer/still-<beat>.jpg for checking.
import AVFoundation
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let dir = root.appendingPathComponent("build/trailer")
let rawURL = dir.appendingPathComponent("raw.mp4")
let framesDir = dir.appendingPathComponent("frames")
let silentURL = dir.appendingPathComponent("picture.mp4")
let wavURL = dir.appendingPathComponent("music.wav")
let outURL = dir.appendingPathComponent("trailer.mp4")

let W = 1920.0, H = 1080.0, FPS = 30.0, SPB = 0.6
let totalBeats = 96.0
let duration = totalBeats * SPB
let frameCount = Int(duration * FPS)
let screen = CGRect(x: 0, y: 0, width: W, height: H)
func tb(_ b: Double) -> Double { b * SPB }

// MARK: - Easing

func clamp(_ x: Double, _ a: Double = 0, _ b: Double = 1) -> Double { min(max(x, a), b) }
func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
func easeInOut(_ t: Double) -> Double { let t = clamp(t); return t < 0.5 ? 8 * t * t * t * t : 1 - pow(-2 * t + 2, 4) / 2 }
func easeOut(_ t: Double) -> Double { 1 - pow(1 - clamp(t), 4) }
func smooth(_ t: Double) -> Double { let t = clamp(t); return t * t * (3 - 2 * t) }

// MARK: - Takes

struct TakeFile: Decodable {
    struct Mark: Decodable { let t: Double; let title: String }
    let marks: [Mark]
    let clicks: [Double]?
}
let takeFile = try JSONDecoder().decode(TakeFile.self, from: Data(contentsOf: dir.appendingPathComponent("takes.json")))
var takeStart: [String: Double] = [:]
for mark in takeFile.marks { takeStart[mark.title] = mark.t }

// MARK: - Camera

/// Where the window sits. cx/cy: the window point (0-1, top-left origin) at the
/// screen centre (+dx/dy px). zoom 1: the window is 80% of the screen's width.
struct Cam {
    var cx = 0.5, cy = 0.5, zoom = 1.0, rotX = 0.0, rotY = 0.0, dx = 0.0, dy = 0.0
    static func mix(_ a: Cam, _ b: Cam, _ t: Double) -> Cam {
        Cam(cx: lerp(a.cx, b.cx, t), cy: lerp(a.cy, b.cy, t), zoom: lerp(a.zoom, b.zoom, t), rotX: lerp(a.rotX, b.rotX, t),
            rotY: lerp(a.rotY, b.rotY, t), dx: lerp(a.dx, b.dx, t), dy: lerp(a.dy, b.dy, t))
    }
}
struct R { var x, y, w, h: Double }
/// Frames a window region (0-1, top-left origin).
func focus(_ r: R, max: Double = 1.75) -> Cam {
    let plate = 0.8 * W
    let zoom = clamp(min(0.86 * W / (r.w * plate), 0.8 * H / (r.h * plate * 9 / 16)), 1.0, max)
    return Cam(cx: r.x + r.w / 2, cy: r.y + r.h / 2, zoom: zoom)
}
/// The window low on screen with room for a headline above it.
let overview = Cam(zoom: 0.78, dy: -76)

/// Locked-off shots: each holds still until the next, joined by a short dissolve.
var shots: [(b: Double, cam: Cam, spot: R?)] = []
var segments: [(b0: Double, b1: Double, take: String, off: Double, rate: Double)] = []

enum Caption { case card([(String, Bool)]), headline(String, String), logo, key(String, String) }
var captions: [(b0: Double, b1: Double, c: Caption)] = []
var swishes: [Double] = []

// Open on the name, then straight into the app.
captions.append((0.4, 7.4, .logo))

struct Feature { var title: String; var sub: String; var spot: R?; var cam: Cam
    var parts: [(String, Double, Double, Double)] }  // take, length in beats, source offset, rate
let features: [Feature] = [
    Feature(title: "Everything on your plate.", sub: "Your ShotGrid page, grouped by what's due.",
            spot: R(x: 0.004, y: 0.075, w: 0.757, h: 0.36), cam: focus(R(x: 0.004, y: 0.075, w: 0.757, h: 0.36)),
            parts: [("ready", 8, 0.0, 0.95)]),
    Feature(title: "Always know what's next.", sub: "Every task shows its next step, and why.",
            spot: R(x: 0.766, y: 0.065, w: 0.229, h: 0.18), cam: focus(R(x: 0.766, y: 0.065, w: 0.229, h: 0.18)),
            parts: [("nextstep", 8, 0.0, 1.0)]),
    Feature(title: "Notes, sorted for you.", sub: "Yours first. Pin one. Tick off every ask.",
            spot: R(x: 0.768, y: 0.31, w: 0.227, h: 0.29), cam: focus(R(x: 0.768, y: 0.31, w: 0.227, h: 0.29)),
            parts: [("notes", 5, 0.0, 1.0), ("checklist", 3, 0.45, 1.2)]),
    Feature(title: "The whole story of a shot.", sub: "Its timeline, every step, every version.",
            spot: R(x: 0.768, y: 0.255, w: 0.227, h: 0.36), cam: focus(R(x: 0.768, y: 0.255, w: 0.227, h: 0.36)),
            parts: [("timeline", 5, 0.3, 1.0), ("steps", 1.6, 0.6, 1.0), ("versions", 1.4, 0.6, 1.0)]),
    Feature(title: "Approvals, double-checked.", sub: "Cache publishes and QC renders, verified for you.",
            spot: R(x: 0.766, y: 0.17, w: 0.229, h: 0.24), cam: focus(R(x: 0.766, y: 0.17, w: 0.229, h: 0.24)),
            parts: [("approvals", 8, 1.2, 1.0)]),
    Feature(title: "Never miss a note.", sub: "Everything you follow, in one inbox.",
            spot: R(x: 0.004, y: 0.105, w: 0.758, h: 0.32), cam: focus(R(x: 0.004, y: 0.105, w: 0.758, h: 0.32)),
            parts: [("inbox", 8, 0.5, 1.0)]),
    Feature(title: "Press Space. See the shot.", sub: "Scrub any playblast, right from the list.",
            spot: R(x: 0.255, y: 0.235, w: 0.49, h: 0.595), cam: focus(R(x: 0.255, y: 0.235, w: 0.49, h: 0.595), max: 1.45),
            parts: [("quicklook", 8, 0.3, 0.9)]),
    Feature(title: "Review side by side.", sub: "Animation and QC renders on one transport.",
            spot: nil, cam: Cam(cx: 0.5, cy: 0.5, zoom: 1.2),
            parts: [("viewer", 4.6, 0.2, 1.0), ("compare", 3.4, 0.75, 1.0)]),
]

// Each feature: a wide shot under its headline, then a close-up with the spotlight.
for (k, f) in features.enumerated() {
    let b = 8 + Double(k) * 8
    shots.append((b, overview, nil))
    shots.append((b + 4.2, f.cam, f.spot))
    swishes.append(b + 4.2)
    captions.append((b + 0.3, b + 4.0, .headline(f.title, f.sub)))
    var s = b
    for (take, len, off, rate) in f.parts { segments.append((s, s + len, take, off, rate)); s += len }
}
// Keyboard.
shots.append((72, overview, nil))
segments += [(72, 76, "switcher", 0.0, 1.0), (76, 80, "design", 0.5, 1.0), (80, 84, "revisions", 0.0, 1.0)]
captions.append((72.3, 83.4, .headline("Made for the keyboard.", "Jump anywhere without reaching for the mouse.")))
captions += [(72.8, 75.8, .key("⌘K", "Go to any shot")), (76.6, 79.8, .key("↓", "Next version")), (80.6, 83.6, .key("⌘2", "Switch lists"))]
// Finale: the window gives way to the name.
shots.append((84, overview, nil))
segments.append((84, 90, "ready", 0.0, 0.6))
captions.append((86, 96, .logo))

func track(_ keys: [(Double, Double)], _ b: Double) -> Double {
    guard let first = keys.first else { return 0 }
    if b <= first.0 { return first.1 }
    for i in 1..<keys.count where b <= keys[i].0 {
        let a = keys[i - 1]; let t = (b - a.0) / (keys[i].0 - a.0)
        return lerp(a.1, keys[i].1, smooth(t))
    }
    return keys.last!.1
}
let windowAlpha: [(Double, Double)] = [(7.6, 0), (8.7, 1), (85, 1), (86.4, 0)]
let wallAlpha: [(Double, Double)] = [(7.2, 0), (8.7, 1), (92, 1), (95, 0)]

let dissolve = 0.6  // beats
func shotIndex(_ b: Double) -> Int { shots.lastIndex { $0.b <= b } ?? 0 }
/// How far a shot's spotlight has come up (it settles in just after the cut).
func spotAmount(_ i: Int, _ b: Double) -> Double { shots[i].spot == nil ? 0 : smooth((b - shots[i].b - 0.2) / 0.9) }

// MARK: - Source frames

func segment(at b: Double) -> Int? { segments.lastIndex { b >= $0.b0 && b < $0.b1 } }
func sourceTime(_ i: Int, _ t: Double) -> Double {
    let s = segments[i]
    return (takeStart[s.take] ?? 0) + s.off + (t - tb(s.b0)) * s.rate
}
let crossfade = 0.35
/// Source frames (and their mix) behind the window at time t.
func contentFrames(_ t: Double) -> [(Int, Double)] {
    let b = t / SPB
    guard let i = segment(at: b) else { return [] }
    let k = Int((sourceTime(i, t) * FPS).rounded())
    let into = t - tb(segments[i].b0)
    if into < crossfade, i > 0, segments[i - 1].b1 == segments[i].b0 {
        let p = Int((sourceTime(i - 1, t) * FPS).rounded())
        return [(p, 1), (k, smooth(into / crossfade))]
    }
    return [(k, 1)]
}

var needed = Set<Int>()
for f in 0..<frameCount { for (k, _) in contentFrames(Double(f) / FPS) { needed.insert(k) } }

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let ci = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: srgb])

func extractFrames() throws {
    try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
    let missing = needed.sorted().filter { !FileManager.default.fileExists(atPath: framesDir.appendingPathComponent("\($0).jpg").path) }
    guard !missing.isEmpty else { return }
    let asset = AVURLAsset(url: rawURL)
    let track = asset.tracks(withMediaType: .video)[0]
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    reader.startReading()
    var queue = missing[...]
    var previous: CIImage?
    func save(_ image: CIImage, _ k: Int) {
        try? ci.writeJPEGRepresentation(of: image, to: framesDir.appendingPathComponent("\(k).jpg"), colorSpace: srgb,
                                        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.94])
    }
    // The recording only has frames when the window changed: use the newest one.
    while let sample = output.copyNextSampleBuffer() {
        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        let image = CIImage(cvPixelBuffer: buffer)
        while let k = queue.first, Double(k) / FPS < pts {
            autoreleasepool { save(previous ?? image, k) }
            queue.removeFirst()
        }
        previous = image
        if queue.isEmpty { break }
    }
    if let previous { for k in queue { save(previous, k) } }
    reader.cancelReading()
}

// MARK: - Graphics

extension CIImage {
    func alpha(_ a: Double) -> CIImage {
        a >= 0.999 ? self : applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(a, 0)))])
    }
    func moved(_ x: Double, _ y: Double) -> CIImage { transformed(by: CGAffineTransform(translationX: x, y: y)) }
    func scaled(_ s: Double, about p: CGPoint) -> CIImage {
        transformed(by: CGAffineTransform(translationX: -p.x, y: -p.y).concatenating(.init(scaleX: s, y: s))
            .concatenating(.init(translationX: p.x, y: p.y)))
    }
    func over(_ below: CIImage) -> CIImage { composited(over: below) }
    func blurred(_ r: Double) -> CIImage {
        r < 0.3 ? self : clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": r]).cropped(to: extent)
    }
    func tinted(_ k: Double) -> CIImage {
        applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                                                     "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                                                     "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0)])
    }
    func shadow(_ a: Double, blur: Double, y: Double) -> CIImage {
        applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(a))])
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": blur]).moved(0, y)
    }
}
func rounded(_ rect: CGRect, _ radius: Double, _ color: CIColor = .white) -> CIImage {
    let g = CIFilter.roundedRectangleGenerator()
    g.extent = rect; g.radius = Float(radius); g.color = color
    return g.outputImage!
}
func stroke(_ rect: CGRect, _ radius: Double, width: Double, _ color: CIColor) -> CIImage {
    guard let g = CIFilter(name: "CIRoundedRectangleStrokeGenerator") else { return .empty() }
    g.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
    g.setValue(radius, forKey: "inputRadius"); g.setValue(width, forKey: "inputWidth"); g.setValue(color, forKey: "inputColor")
    return g.outputImage ?? .empty()
}
func masked(_ image: CIImage, _ mask: CIImage) -> CIImage {
    image.applyingFilter("CIBlendWithAlphaMask", parameters: ["inputBackgroundImage": CIImage.empty(), "inputMaskImage": mask])
}

struct TextImage { let image: CIImage; let width: Double; let ascent: Double; let descent: Double; let pad: Double }
var textCache: [String: TextImage] = [:]
let gray = NSColor(red: 0.63, green: 0.63, blue: 0.66, alpha: 1)
let warm = [CIColor(red: 1.0, green: 0.62, blue: 0.04), CIColor(red: 1.0, green: 0.22, blue: 0.37), CIColor(red: 0.75, green: 0.35, blue: 0.95)]

func makeText(_ s: String, size: Double, weight: NSFont.Weight, color: NSColor = .white, kern: Double? = nil, gradient: Bool = false) -> TextImage {
    let key = "\(s)|\(size)|\(weight.rawValue)|\(color)|\(gradient)"
    if let hit = textCache[key] { return hit }
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let attributed = NSAttributedString(string: s, attributes: [.font: font, .kern: kern ?? -size * 0.018, .foregroundColor: color])
    let line = CTLineCreateWithAttributedString(attributed)
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
    let pad = ceil(size * 0.3)
    let w = Int(ceil(width + pad * 2)), h = Int(ceil(ascent + descent + pad * 2))
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.textPosition = CGPoint(x: pad, y: pad + descent)
    CTLineDraw(line, ctx)
    var image = CIImage(cgImage: ctx.makeImage()!)
    if gradient {
        let g = CIFilter.smoothLinearGradient()
        g.point0 = CGPoint(x: pad, y: 0); g.point1 = CGPoint(x: pad + width, y: 0)
        g.color0 = warm[0]; g.color1 = warm[1]
        let g2 = CIFilter.smoothLinearGradient()
        g2.point0 = CGPoint(x: pad + width * 0.5, y: 0); g2.point1 = CGPoint(x: pad + width, y: 0)
        g2.color0 = CIColor(red: 1, green: 0.22, blue: 0.37, alpha: 0); g2.color1 = warm[2]
        let fill = g2.outputImage!.over(g.outputImage!).cropped(to: image.extent)
        image = masked(fill, image)
    }
    let result = TextImage(image: image, width: Double(width), ascent: Double(ascent), descent: Double(descent), pad: Double(pad))
    textCache[key] = result
    return result
}
/// Text with its baseline's left end at (x, y).
func place(_ t: TextImage, x: Double, y: Double) -> CIImage { t.image.moved(x - t.pad, y - t.pad - t.descent) }

/// Fade, rise and un-blur in; fade out.
func reveal(_ image: CIImage, local: Double, len: Double, delay: Double = 0, rise: Double = 22) -> CIImage {
    let p = easeOut((local - delay) / 0.75)
    let out = smooth((len - local) / 0.45)
    guard p > 0, out > 0 else { return .empty() }
    return image.blurred(9 * (1 - p)).moved(0, -rise * (1 - p)).alpha(min(p * 1.15, 1) * out)
}

let icon: CIImage = {
    let image = NSImage(contentsOf: root.appendingPathComponent("icon/AppIcon-preview.png"))!
    return CIImage(cgImage: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
}()

let sourceSize: CGSize = AVURLAsset(url: rawURL).tracks(withMediaType: .video)[0].naturalSize
let SW = Double(sourceSize.width), SH = Double(sourceSize.height)
let px = SW / 1600  // source pixels per point
let windowMask = rounded(CGRect(origin: .zero, size: sourceSize), 26 * px)
let windowEdge = stroke(CGRect(origin: .zero, size: sourceSize).insetBy(dx: 0.5 * px, dy: 0.5 * px), 26 * px, width: 1 * px,
                        CIColor(red: 1, green: 1, blue: 1, alpha: 0.16))

/// macOS-style wallpaper: deep blue with soft violet and teal light.
let wallpaper: CIImage = {
    let size = CGRect(x: 0, y: 0, width: 2400, height: 1350)
    var image = CIImage(color: CIColor(red: 0.03, green: 0.04, blue: 0.11)).cropped(to: size)
    let blobs: [(Double, Double, Double, CIColor)] = [
        (0.22, 0.78, 950, CIColor(red: 0.30, green: 0.20, blue: 0.70, alpha: 0.85)),
        (0.82, 0.70, 900, CIColor(red: 0.10, green: 0.42, blue: 0.68, alpha: 0.75)),
        (0.62, 0.12, 800, CIColor(red: 0.55, green: 0.22, blue: 0.62, alpha: 0.6)),
        (0.10, 0.10, 800, CIColor(red: 0.08, green: 0.20, blue: 0.48, alpha: 0.8)),
        (0.48, 0.50, 700, CIColor(red: 0.18, green: 0.30, blue: 0.75, alpha: 0.45)),
        (0.95, 0.15, 600, CIColor(red: 0.85, green: 0.35, blue: 0.45, alpha: 0.35)),
    ]
    for (x, y, r, c) in blobs {
        let g = CIFilter.radialGradient()
        g.center = CGPoint(x: x * 2400, y: y * 1350); g.radius0 = 0; g.radius1 = Float(r)
        g.color0 = c; g.color1 = CIColor(red: c.red, green: c.green, blue: c.blue, alpha: 0)
        image = g.outputImage!.cropped(to: size).over(image)
    }
    let soft = image.blurred(120)
    return CIImage(cgImage: ci.createCGImage(soft, from: size)!)
}()

let dither: CIImage = CIFilter.randomGenerator().outputImage!.cropped(to: CGRect(x: 0, y: 0, width: W + 200, height: H + 200))
    .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.012)])

/// Dims and softens the window around a region.
func spotlit(_ image: CIImage, _ r: R, _ a: Double) -> CIImage {
    guard a > 0.01 else { return image }
    let rect = CGRect(x: r.x * SW, y: (1 - r.y - r.h) * SH, width: r.w * SW, height: r.h * SH).insetBy(dx: -6 * px, dy: -6 * px)
    let rest = image.blurred(7 * a).tinted(1 - 0.58 * a)
    let shape = rounded(rect, 12 * px)
    let lifted = masked(image.cropped(to: rect), shape)
    let center = CGPoint(x: rect.midX, y: rect.midY)
    let lift = 1.0
    let edge = stroke(rect, 12 * px, width: 1.2 * px, CIColor(red: 1, green: 1, blue: 1, alpha: 0.28 * a))
    return edge.over(lifted).scaled(lift, about: center)
        .over(shape.shadow(0.55 * a, blur: 22 * px, y: -8 * px).scaled(lift, about: center))
        .over(rest)
}

func keycap(_ key: String, _ label: String, behind: CIImage) -> CIImage {
    let k = makeText(key, size: 38, weight: .semibold)
    let l = makeText(label, size: 30, weight: .medium, color: NSColor(white: 0.9, alpha: 1), kern: 0)
    let capW = max(k.width + 34, 64), h = 64.0
    let total = capW + 18 + l.width + 40
    let x = (W - total) / 2, y = 64.0
    let pill = CGRect(x: x, y: y, width: total, height: h)
    let glass = masked(behind.cropped(to: pill.insetBy(dx: -60, dy: -60)).blurred(26).tinted(0.55).cropped(to: pill), rounded(pill, 32))
    let fill = rounded(pill, 32, CIColor(red: 1, green: 1, blue: 1, alpha: 0.08))
    let edge = stroke(pill, 32, width: 1, CIColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    let cap = CGRect(x: x + 10, y: y + 9, width: capW, height: h - 18)
    let capFill = rounded(cap, 12, CIColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    let kImage = place(k, x: cap.midX - k.width / 2, y: cap.minY + 12)
    let lImage = place(l, x: cap.maxX + 18, y: y + 22)
    return lImage.over(kImage).over(capFill).over(edge).over(fill).over(glass)
}

/// The window as framed by shot i, with its shadow.
func windowShot(_ content: CIImage, _ i: Int, _ b: Double) -> CIImage {
    var lit = content
    if let r = shots[i].spot { lit = spotlit(content, r, spotAmount(i, b)) }
    var plate = windowEdge.over(masked(lit, windowMask))
    let c = shots[i].cam
    let plateW = c.zoom * 0.8 * W, scale = plateW / SW, plateH = SH * scale
    let pivot = CGPoint(x: W / 2 + c.dx, y: H / 2 + c.dy)
    plate = plate.transformed(by: CGAffineTransform(scaleX: scale, y: scale)
        .concatenating(.init(translationX: pivot.x - c.cx * plateW, y: pivot.y - (1 - c.cy) * plateH)))
        .cropped(to: screen.insetBy(dx: -300, dy: -300))
    var shadowed = plate
    if plateW < W * 1.2 { shadowed = plate.over(plate.shadow(0.35, blur: 10, y: -5)).over(plate.shadow(0.55, blur: 60, y: -40)) }
    return shadowed.cropped(to: screen)
}

func render(frame: Int, source: (Int) -> CIImage?) -> CIImage {
    let t = Double(frame) / FPS
    let b = t / SPB
    var image = CIImage(color: .black).cropped(to: screen)
    let shot = shotIndex(b)
    let spotA = spotAmount(shot, b)

    let wa = track(wallAlpha, b)
    if wa > 0.001 {
        let k = 1.08 * W / 2400 * 1.05
        let wall = wallpaper.transformed(by: CGAffineTransform(scaleX: k, y: k))
        image = wall.moved((W - wall.extent.width) / 2, (H - wall.extent.height) / 2)
            .tinted(1 - 0.35 * spotA).alpha(wa).over(image).cropped(to: screen)
    }

    let alpha = track(windowAlpha, b)
    let frames = contentFrames(t)
    if alpha > 0.001, !frames.isEmpty {
        var content = CIImage.empty()
        for (k, mix) in frames { if let f = source(k) { content = f.alpha(mix).over(content) } }
        var window = windowShot(content, shot, b)
        let into = b - shots[shot].b
        if shot > 0, into < dissolve { window = window.alpha(smooth(into / dissolve)).over(windowShot(content, shot - 1, b)) }
        image = window.alpha(alpha).over(image).cropped(to: screen)
    }

    for cap in captions where b >= cap.b0 && b < cap.b1 {
        let local = t - tb(cap.b0), len = tb(cap.b1) - tb(cap.b0)
        switch cap.c {
        case .card(let parts):
            let texts = parts.map { makeText($0.0, size: 104, weight: .semibold, gradient: $0.1) }
            var x = (W - texts.reduce(0) { $0 + $1.width }) / 2
            var line = CIImage.empty()
            for t in texts { line = place(t, x: x, y: H / 2 - 36).over(line); x += t.width }
            image = reveal(line, local: local, len: len).over(image)
        case .headline(let title, let sub):
            let ti = makeText(title, size: 74, weight: .semibold)
            let si = makeText(sub, size: 34, weight: .regular, color: gray, kern: -0.2)
            image = reveal(place(ti, x: (W - ti.width) / 2, y: H - 178), local: local, len: len).over(image)
            image = reveal(place(si, x: (W - si.width) / 2, y: H - 238), local: local, len: len, delay: 0.14).over(image)
        case .logo:
            let size = 210.0
            let p = easeOut(local / 1.4), out = smooth((len - local) / 0.6)
            let center = CGPoint(x: W / 2, y: H / 2 + 105)
            let s = size / icon.extent.width * (0.94 + 0.06 * p)
            let iconImage = icon.transformed(by: CGAffineTransform(scaleX: s, y: s))
                .moved(center.x - icon.extent.width * s / 2, center.y - icon.extent.height * s / 2)
            image = iconImage.alpha(p * out).over(iconImage.shadow(0.5 * p * out, blur: 30, y: -16)).over(image)
            let name = makeText("ShotGrid Dashboard", size: 80, weight: .semibold)
            image = reveal(place(name, x: (W - name.width) / 2, y: H / 2 - 92), local: local, len: len, delay: 0.45).over(image)
            let line = makeText("Your whole FX day. One window.", size: 36, weight: .regular, color: gray, kern: -0.2)
            image = reveal(place(line, x: (W - line.width) / 2, y: H / 2 - 158), local: local, len: len, delay: 1.3).over(image)
        case .key(let key, let label):
            image = reveal(keycap(key, label, behind: image), local: local, len: len, rise: 14).over(image)
        }
    }
    // Final fade to black.
    let fade = smooth((duration - t) / 2.2)
    if fade < 1 { image = image.tinted(fade) }
    return dither.moved(-Double(frame % 7) * 23, -Double(frame % 5) * 31).cropped(to: screen).over(image).cropped(to: screen)
}

// MARK: - Score

let SR = 44100.0
let N = Int((duration + 1) * SR)
final class Bus {
    var l = [Float](repeating: 0, count: N), r = [Float](repeating: 0, count: N)
    @inline(__always) func add(_ i: Int, _ v: Double, pan: Double = 0) {
        guard i >= 0 && i < N else { return }
        l[i] += Float(v * min(1, 1 - pan)); r[i] += Float(v * min(1, 1 + pan))
    }
}
let keys = Bus(), drums = Bus(), fx = Bus(), send = Bus()
var rng = SystemRandomNumberGenerator()
func noise() -> Double { Double.random(in: -1...1, using: &rng) }
func idx(_ t: Double) -> Int { Int(t * SR) }
func midi(_ n: Double) -> Double { 440 * pow(2, (n - 69) / 12) }

struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0, x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    enum Kind { case lp, hp, bp }
    init(_ kind: Kind, _ f: Double, _ q: Double) { set(kind, f, q) }
    mutating func set(_ kind: Kind, _ f: Double, _ q: Double) {
        let w = 2 * .pi * min(f, SR * 0.45) / SR, c = cos(w), a = sin(w) / (2 * q), a0 = 1 + a
        switch kind {
        case .lp: b0 = (1 - c) / 2; b1 = 1 - c; b2 = (1 - c) / 2
        case .hp: b0 = (1 + c) / 2; b1 = -(1 + c); b2 = (1 + c) / 2
        case .bp: b0 = a; b1 = 0; b2 = -a
        }
        b0 /= a0; b1 /= a0; b2 /= a0; a1 = -2 * c / a0; a2 = (1 - a) / a0
    }
    mutating func run(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// FM electric piano: warm body, a little bark on hard hits, slow stereo tremolo.
func epiano(_ t0: Double, _ note: Double, _ len: Double, vel: Double) {
    let f = midi(note), rel = 0.35
    let ph = Double.random(in: 0..<6.28)
    for i in 0..<idx(len + rel) {
        let t = Double(i) / SR
        let env = min(1, t / 0.004) * (0.65 * exp(-t * 1.8) + 0.35 * exp(-t * 0.35)) * (t > len ? max(0, 1 - (t - len) / rel) : 1)
        let index = (1.1 + 1.4 * vel) * exp(-t * 6) + 0.22
        let body = sin(2 * .pi * f * t + index * sin(2 * .pi * f * t))
        let tine = 0.10 * vel * sin(2 * .pi * f * 7 * t) * exp(-t * 16)
        let v = (body + tine) * env * vel * 0.07
        let pan = 0.35 * sin(2 * .pi * 4.2 * t + ph)
        keys.add(idx(t0) + i, v, pan: pan); send.add(idx(t0) + i, v * 0.32)
    }
}
func marimba(_ t0: Double, _ note: Double, vel: Double, pan: Double = 0.15) {
    let f = midi(note)
    for i in 0..<idx(1.6) {
        let t = Double(i) / SR
        var v = sin(2 * .pi * f * t) * exp(-t * 4.5) + 0.32 * sin(2 * .pi * f * 3.93 * t) * exp(-t * 22)
        v += 0.08 * sin(2 * .pi * f * 9.2 * t) * exp(-t * 60)
        v *= min(1, t / 0.0015) * vel * 0.11
        keys.add(idx(t0) + i, v, pan: pan); send.add(idx(t0) + i, v * 0.38)
    }
}
func bell(_ t0: Double, _ note: Double, vel: Double, pan: Double) {
    let f = midi(note)
    for i in 0..<idx(3) {
        let t = Double(i) / SR
        var v = sin(2 * .pi * f * t) * exp(-t * 1.5) + 0.4 * sin(2 * .pi * f * 2.76 * t) * exp(-t * 3.5)
        v += 0.15 * sin(2 * .pi * f * 5.4 * t) * exp(-t * 7)
        v *= min(1, t / 0.002) * vel * 0.05
        fx.add(idx(t0) + i, v, pan: pan); send.add(idx(t0) + i, v * 0.6)
    }
}
func bass(_ t0: Double, _ note: Double, _ len: Double, vel: Double = 1) {
    let f = midi(note)
    var lp = Biquad(.lp, 700, 0.7)
    for i in 0..<idx(len + 0.05) {
        let t = Double(i) / SR
        let env = min(1, t / 0.006) * (t > len ? max(0, 1 - (t - len) / 0.05) : 1) * (0.75 + 0.25 * exp(-t * 6))
        var v = sin(2 * .pi * f * t) + 0.35 * sin(4 * .pi * f * t) * exp(-t * 5)
        v += 0.12 * sin(6 * .pi * f * t) * exp(-t * 9)
        v = lp.run(tanh(v * 1.3)) * env * vel * 0.30
        keys.add(idx(t0) + i, v)
    }
}
func pad(_ t0: Double, _ notes: [Double], _ len: Double, vel: Double) {
    var fl = Biquad(.lp, 1100, 0.6), fr = Biquad(.lp, 1150, 0.6)
    let voices = notes.flatMap { n in [-0.07, 0.0, 0.07].map { midi(n + $0) } }
    var phase = voices.map { _ in Double.random(in: 0..<1) }
    for i in 0..<idx(len + 1.5) {
        let t = Double(i) / SR
        let env = min(1, t / 0.9) * (t > len ? max(0, 1 - (t - len) / 1.5) : 1)
        var l = 0.0, r = 0.0
        for v in 0..<voices.count {
            phase[v] += voices[v] / SR
            let s = 2 * (phase[v] - floor(phase[v])) - 1
            if v % 2 == 0 { l += s } else { r += s }
        }
        let a = fl.run(l) * env * vel * 0.03, b = fr.run(r) * env * vel * 0.03
        keys.add(idx(t0) + i, a, pan: -0.6); keys.add(idx(t0) + i, b, pan: 0.6)
        send.add(idx(t0) + i, (a + b) * 0.4)
    }
}
func kick(_ t0: Double, vel: Double = 1) {
    var phase = 0.0
    for i in 0..<idx(0.4) {
        let t = Double(i) / SR
        phase += (48 + 62 * exp(-t * 32)) / SR
        var v = sin(2 * .pi * phase) * exp(-t * 8.5)
        if i < 60 { v += noise() * 0.12 * (1 - Double(i) / 60) }
        drums.add(idx(t0) + i, tanh(1.4 * v) * 0.62 * vel)
    }
}
func snap(_ t0: Double, vel: Double = 1) {
    var bp = Biquad(.bp, 2300, 1.4), body = Biquad(.bp, 1100, 1.0)
    for i in 0..<idx(0.16) {
        let t = Double(i) / SR
        let n = noise()
        let v = (bp.run(n) * exp(-t * 55) * 1.6 + body.run(n) * exp(-t * 90) * 0.8) * vel * 0.42
        drums.add(idx(t0) + i, v, pan: -0.08); send.add(idx(t0) + i, v * 0.45)
    }
}
func shaker(_ t0: Double, vel: Double) {
    var hp = Biquad(.hp, 6500, 0.7)
    for i in 0..<idx(0.09) {
        let t = Double(i) / SR
        let env = min(1, t / 0.012) * exp(-t * 42)
        drums.add(idx(t0) + i, hp.run(noise()) * env * vel * 0.11, pan: 0.3)
    }
}
func hat(_ t0: Double, vel: Double) {
    var hp = Biquad(.hp, 9000, 0.7)
    for i in 0..<idx(0.05) {
        let t = Double(i) / SR
        drums.add(idx(t0) + i, hp.run(noise()) * exp(-t * 85) * vel * 0.12, pan: -0.3)
    }
}
func swish(_ t0: Double, _ len: Double = 0.9, vel: Double = 1) {
    var f = Biquad(.bp, 800, 0.8)
    for i in 0..<idx(len) {
        let x = Double(i) / SR / len
        if i % 64 == 0 { f.set(.bp, 500 + 2200 * sin(.pi * x), 0.7) }
        let v = f.run(noise()) * pow(sin(.pi * x), 2.5) * 0.05 * vel
        fx.add(idx(t0) + i, v, pan: (x - 0.5) * 0.6); send.add(idx(t0) + i, v * 0.3)
    }
}
func click(_ t0: Double) {
    var hp = Biquad(.hp, 2500, 0.7)
    for i in 0..<idx(0.03) {
        let t = Double(i) / SR
        let v = (sin(2 * .pi * 1700 * t) * exp(-t * 260) * 0.6 + hp.run(noise()) * exp(-t * 700)) * 0.06
        fx.add(idx(t0) + i, v); send.add(idx(t0) + i, v * 0.15)
    }
}

// Gmaj9, D/F#, Em9, A9sus: a warm loop in D.
let chords: [[Double]] = [[55, 59, 62, 66, 69], [54, 57, 62, 64, 69], [52, 55, 59, 62, 66], [57, 62, 64, 67, 71]]
let roots: [Double] = [31, 30, 28, 33]
let dmaj9: [Double] = [50, 54, 57, 61, 64, 69]
func bar(_ b: Double) -> Int { Int(b / 4) % 4 }

func compose() {
    func comp(_ b: Double, vel: Double) {
        let c = chords[bar(b)]
        for (o, len, v) in [(0.0, 1.3, 1.0), (1.5, 0.45, 0.75), (2.5, 0.4, 0.7), (3.0, 0.9, 0.85)] {
            for n in c { epiano(tb(b + o), n, tb(len), vel: vel * v) }
        }
    }
    // Opening: chimes on the name, the harmony arriving under it.
    for (i, n) in [74.0, 78, 81, 85, 86, 90].enumerated() { bell(tb(0.4 + Double(i) * 0.25), n, vel: 1.1, pan: Double(i % 2) * 0.5 - 0.25) }
    for b in [0.0, 4] {
        pad(tb(b), chords[bar(b)], tb(4), vel: 1.2)
        comp(b, vel: 0.6)
        bass(tb(b), roots[bar(b)], tb(3.8), vel: 0.7)
    }
    for b in stride(from: 4.0, to: 8, by: 0.25) { shaker(tb(b), vel: 0.25 + 0.5 * (b - 4) / 4) }
    snap(tb(5)); snap(tb(7)); snap(tb(7.5), vel: 0.6); snap(tb(7.75), vel: 0.8)

    // The groove.
    func groove(_ from: Double, _ to: Double, hats: Bool, busy: Bool = true) {
        for b in stride(from: from, to: to, by: 4) {
            let r = roots[bar(b)]
            comp(b, vel: 0.85)
            if busy {
                for (o, n, len) in [(0.0, r, 0.45), (0.75, r, 0.2), (1.5, r + 12, 0.25), (2.0, r, 0.45), (2.75, r + 7, 0.2), (3.5, r + 12, 0.3)] {
                    bass(tb(b + o), n, tb(len))
                }
                for o in [0.0, 2.0] { kick(tb(b + o)) }
                kick(tb(b + 2.75), vel: 0.55)
            } else {
                bass(tb(b), r, tb(3.8), vel: 0.8)
            }
            for o in [1.0, 3.0] { snap(tb(b + o)) }
            for s in stride(from: 0.0, to: 4, by: 0.25) {
                let swing = Int(s * 4) % 2 == 1 ? 0.04 : 0
                shaker(tb(b + s + swing), vel: [0.5, 0.22, 0.8, 0.3][Int(s * 4) % 4])
                if hats && Int(s * 4) % 4 == 2 { hat(tb(b + s), vel: 0.7) }
            }
        }
    }
    groove(8, 40, hats: false)
    groove(40, 84, hats: true)
    groove(84, 92, hats: false, busy: false)
    // Hook on marimba, over two-bar phrases.
    let hook: [(Double, Double)] = [(0, 78), (0.5, 81), (1.0, 83), (1.75, 81), (2.5, 78), (3.0, 76),
                                    (4, 74), (4.5, 76), (5.5, 78), (6.0, 81), (7.0, 78)]
    for start in [24.0, 32, 56, 64] {
        for (o, n) in hook { marimba(tb(start + o), n, vel: 0.85) }
    }
    for start in [72.0, 80] {
        for (o, n) in hook { marimba(tb(start + o), n + 12, vel: 0.45, pan: -0.25) }
    }
    // Ending: resolve to D and let it ring.
    for n in dmaj9 { epiano(tb(92), n, tb(4), vel: 0.8) }
    pad(tb(92), dmaj9, tb(3.5), vel: 0.8)
    bass(tb(92), 38, tb(3.5), vel: 0.8); bass(tb(92), 26, tb(3.5), vel: 0.5)
    kick(tb(92), vel: 0.8); snap(tb(92), vel: 0.6)
    for (i, n) in [81.0, 85, 86, 90, 93].enumerated() { bell(tb(92.25 + Double(i) * 0.4), n, vel: 0.6, pan: Double(i % 2) * 0.6 - 0.3) }

    for b in swishes { swish(tb(b) - 0.2, 0.6, vel: 0.6) }
    swish(tb(8) - 0.5, 1.0)
    // A soft click wherever the recording had one, while the window is on screen.
    for s in segments {
        let start = (takeStart[s.take] ?? 0) + s.off
        for c in takeFile.clicks ?? [] {
            let out = tb(s.b0) + (c - start) / s.rate
            if out >= tb(s.b0) + 0.05 && out < tb(s.b1) && track(windowAlpha, out / SPB) > 0.5 { click(out) }
        }
    }
}

func reverb(_ input: [Float], offset: Int) -> [Float] {
    let pre = 900
    let combs = [1557, 1617, 1491, 1422, 1277, 1356, 1188, 1116].map { $0 + offset }
    var out = [Float](repeating: 0, count: input.count)
    for d in combs {
        var buffer = [Float](repeating: 0, count: d), pos = 0, store: Float = 0
        for i in 0..<input.count {
            let y = buffer[pos]
            store = y * 0.6 + store * 0.4
            buffer[pos] = (i >= pre ? input[i - pre] : 0) + store * 0.86
            pos = (pos + 1) % d
            out[i] += y / Float(combs.count)
        }
    }
    for d in [556 + offset, 441 + offset, 341 + offset, 225 + offset] {
        var buffer = [Float](repeating: 0, count: d), pos = 0
        for i in 0..<out.count {
            let b = buffer[pos], x = out[i]
            buffer[pos] = x + b * 0.5
            out[i] = b - x * 0.5
            pos = (pos + 1) % d
        }
    }
    return out
}

func mixdown() throws {
    compose()
    let wetL = reverb(send.l, offset: 0), wetR = reverb(send.r, offset: 23)
    var left = [Float](repeating: 0, count: N), right = left
    // Gentle bus compression, then normalise to -1 dBFS.
    var env: Float = 0
    let attack = Float(exp(-1 / (0.01 * SR))), release = Float(exp(-1 / (0.2 * SR)))
    let threshold: Float = 0.25
    var peak: Float = 0
    for i in 0..<N {
        let l = keys.l[i] + drums.l[i] + fx.l[i] + wetL[i] * 0.55
        let r = keys.r[i] + drums.r[i] + fx.r[i] + wetR[i] * 0.55
        let level = max(abs(l), abs(r))
        env = level > env ? attack * env + (1 - attack) * level : release * env + (1 - release) * level
        let gain: Float = env > threshold ? pow(threshold / env, 0.6) : 1
        left[i] = l * gain; right[i] = r * gain
        peak = max(peak, abs(left[i]), abs(right[i]))
    }
    let norm = 0.89 / max(peak, 0.0001)
    let fadeStart = idx(duration - 2.2)
    let format = AVAudioFormat(standardFormatWithSampleRate: SR, channels: 2)!
    let count = idx(duration)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    buffer.frameLength = AVAudioFrameCount(count)
    for i in 0..<count {
        let fade: Float = i > fadeStart ? max(0, 1 - Float(i - fadeStart) / Float(idx(2.2))) : 1
        buffer.floatChannelData![0][i] = left[i] * norm * fade
        buffer.floatChannelData![1][i] = right[i] * norm * fade
    }
    try? FileManager.default.removeItem(at: wavURL)
    let file = try AVAudioFile(forWriting: wavURL, settings: format.settings)
    try file.write(from: buffer)
}

// MARK: - Picture and mux

func renderPicture() throws {
    try? FileManager.default.removeItem(at: silentURL)
    let writer = try AVAssetWriter(outputURL: silentURL, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(W), AVVideoHeightKey: Int(H),
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 18_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Int(W),
        kCVPixelBufferHeightKey as String: Int(H)])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    var cache: [Int: CIImage] = [:]
    func source(_ k: Int) -> CIImage? {
        if let hit = cache[k] { return hit }
        guard let image = CIImage(contentsOf: framesDir.appendingPathComponent("\(k).jpg")) else { return nil }
        if cache.count > 8 { cache.removeAll() }
        cache[k] = image
        return image
    }
    for frame in 0..<frameCount {
        autoreleasepool {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            ci.render(render(frame: frame, source: source), to: pb!, bounds: screen, colorSpace: srgb)
            adaptor.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(FPS)))
        }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? NSError(domain: "trailer", code: 1) }
}

func mux() throws {
    try? FileManager.default.removeItem(at: outURL)
    let video = AVURLAsset(url: silentURL), audio = AVURLAsset(url: wavURL)
    let vTrack = video.tracks(withMediaType: .video)[0], aTrack = audio.tracks(withMediaType: .audio)[0]
    let vReader = try AVAssetReader(asset: video), aReader = try AVAssetReader(asset: audio)
    let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
    let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
                                                                         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true])
    vReader.add(vOut); aReader.add(aOut)
    let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
    let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vTrack.formatDescriptions.first as! CMFormatDescription)
    let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: SR,
                                                                      AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000])
    writer.add(vIn); writer.add(aIn)
    vReader.startReading(); aReader.startReading()
    writer.startWriting(); writer.startSession(atSourceTime: .zero)
    let group = DispatchGroup()
    for (input, output, name) in [(vIn, vOut, "v"), (aIn, aOut, "a")] {
        group.enter()
        input.requestMediaDataWhenReady(on: DispatchQueue(label: name)) {
            while input.isReadyForMoreMediaData {
                if let sample = output.copyNextSampleBuffer() { input.append(sample) } else {
                    input.markAsFinished(); group.leave(); return
                }
            }
        }
    }
    group.wait()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? NSError(domain: "trailer", code: 2) }
}

if CommandLine.arguments.count > 2, CommandLine.arguments[2] == "stills" {
    try extractFrames()
    for b in CommandLine.arguments.dropFirst(3).compactMap(Double.init) {
        let image = render(frame: Int(tb(b) * FPS)) { CIImage(contentsOf: framesDir.appendingPathComponent("\($0).jpg")) }
        try ci.writeJPEGRepresentation(of: image, to: dir.appendingPathComponent("still-\(b).jpg"), colorSpace: srgb)
    }
    exit(0)
}
print("frames: \(needed.count)"); try extractFrames()
print("score"); try mixdown()
print("picture"); try renderPicture()
print("mux"); try mux()
print("wrote \(outURL.path)")

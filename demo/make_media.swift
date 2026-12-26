// Renders the demo's stand-in dailies: FX playblasts (a glowing trail with
// smoke and embers over a dusk landscape), grey animation playblasts, a QC
// render, design sheets and list thumbnails. Everything is procedural.
//
//   swiftc -O demo/make_media.swift -o build/make_media && build/make_media .
//
// Overwrites demo/media/*.mp4|png and demo/thumbs/*.png.
import AVFoundation
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let space = CGColorSpace(name: CGColorSpace.sRGB)!

// MARK: - Noise and helpers

struct V3 { var x, y, z: Double
    static func + (a: V3, b: V3) -> V3 { V3(x: a.x + b.x, y: a.y + b.y, z: a.z + b.z) }
    static func * (a: V3, s: Double) -> V3 { V3(x: a.x * s, y: a.y * s, z: a.z * s) }
    static func * (a: V3, b: V3) -> V3 { V3(x: a.x * b.x, y: a.y * b.y, z: a.z * b.z) }
}
func mix(_ a: V3, _ b: V3, _ t: Double) -> V3 { a * (1 - t) + b * t }
func clamp(_ x: Double, _ a: Double = 0, _ b: Double = 1) -> Double { min(max(x, a), b) }
func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t) }
func hash(_ x: Int, _ y: Int, _ s: Int = 0) -> Double {
    var h = UInt64(bitPattern: Int64(x &* 374761393 &+ y &* 668265263 &+ s &* 982451653))
    h = (h ^ (h >> 13)) &* 1274126177
    return Double((h ^ (h >> 16)) & 0xFFFF) / 65535
}
func noise(_ x: Double, _ y: Double, _ s: Int) -> Double {
    let xi = Int(floor(x)), yi = Int(floor(y)), xf = x - floor(x), yf = y - floor(y)
    let u = xf * xf * (3 - 2 * xf), v = yf * yf * (3 - 2 * yf)
    let a = hash(xi, yi, s), b = hash(xi + 1, yi, s), c = hash(xi, yi + 1, s), d = hash(xi + 1, yi + 1, s)
    return (a + (b - a) * u) * (1 - v) + (c + (d - c) * u) * v
}
func fbm(_ x: Double, _ y: Double, _ s: Int, octaves: Int = 5) -> Double {
    var sum = 0.0, amp = 0.5, f = 1.0
    for o in 0..<octaves { sum += amp * noise(x * f, y * f, s + o * 17); f *= 2.03; amp *= 0.5 }
    return sum
}
/// Inclusive index range clipped to 0..<n (empty when outside).
func span(_ a: Int, _ b: Int, _ n: Int) -> [Int] { let lo = max(0, a), hi = min(n - 1, b); return lo <= hi ? Array(lo...hi) : [] }
func seedOf(_ name: String) -> Int { name.unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) % 100_003 } }

// MARK: - Scene

struct Look {
    var top: V3, mid: V3, horizon: V3, glow: V3, smoke: V3
    var hills: [V3]
}
func palette(_ seed: Int) -> Look {
    let looks = [
        Look(top: V3(x: 0.03, y: 0.04, z: 0.12), mid: V3(x: 0.20, y: 0.12, z: 0.32), horizon: V3(x: 0.98, y: 0.55, z: 0.36),
             glow: V3(x: 1.0, y: 0.62, z: 0.28), smoke: V3(x: 0.45, y: 0.38, z: 0.52),
             hills: [V3(x: 0.30, y: 0.20, z: 0.34), V3(x: 0.16, y: 0.10, z: 0.22), V3(x: 0.06, y: 0.04, z: 0.10)]),
        Look(top: V3(x: 0.02, y: 0.05, z: 0.12), mid: V3(x: 0.06, y: 0.20, z: 0.34), horizon: V3(x: 0.55, y: 0.80, z: 0.92),
             glow: V3(x: 0.45, y: 0.85, z: 1.0), smoke: V3(x: 0.40, y: 0.52, z: 0.62),
             hills: [V3(x: 0.14, y: 0.26, z: 0.36), V3(x: 0.07, y: 0.14, z: 0.22), V3(x: 0.02, y: 0.05, z: 0.09)]),
        Look(top: V3(x: 0.06, y: 0.03, z: 0.10), mid: V3(x: 0.34, y: 0.12, z: 0.30), horizon: V3(x: 1.0, y: 0.45, z: 0.52),
             glow: V3(x: 1.0, y: 0.45, z: 0.75), smoke: V3(x: 0.52, y: 0.36, z: 0.50),
             hills: [V3(x: 0.32, y: 0.14, z: 0.28), V3(x: 0.17, y: 0.07, z: 0.17), V3(x: 0.06, y: 0.02, z: 0.07)]),
        Look(top: V3(x: 0.02, y: 0.06, z: 0.06), mid: V3(x: 0.08, y: 0.24, z: 0.22), horizon: V3(x: 0.85, y: 0.92, z: 0.55),
             glow: V3(x: 0.70, y: 1.0, z: 0.50), smoke: V3(x: 0.42, y: 0.55, z: 0.45),
             hills: [V3(x: 0.14, y: 0.28, z: 0.24), V3(x: 0.06, y: 0.15, z: 0.13), V3(x: 0.02, y: 0.06, z: 0.05)]),
    ]
    return looks[seed % looks.count]
}

enum Kind { case fx(density: Double, rim: Double), anim(timing: Double), qc, design(variant: Int) }

/// The trail's path across the frame, 0-1 coordinates (y up), s from tail (0) to head (1).
func path(_ s: Double, _ seed: Int) -> (Double, Double) {
    let k = Double(seed % 5) * 0.03
    let x = 0.08 + 0.84 * s
    let y = 0.30 + k + 0.42 * sin(s * .pi * 0.9) - 0.12 * s
    return (x, y)
}

func render(width: Int, height: Int, t: Double, name: String, seed: Int, kind: Kind, slate: String?, frame: Int?) -> CGImage {
    let w = Double(width), h = Double(height), aspect = w / h
    let look = palette(seed)
    var px = [V3](repeating: V3(x: 0, y: 0, z: 0), count: width * height)
    let isAnim: Bool, density: Double, rim: Double
    switch kind {
    case .anim: isAnim = true; density = 0; rim = 0
    case .fx(let d, let r): isAnim = false; density = d; rim = r
    case .qc: isAnim = false; density = 0.85; rim = 1
    case .design: isAnim = false; density = 0.6; rim = 1
    }
    let head = 0.25 + 0.7 * t
    var timing = 1.0
    if case .anim(let tm) = kind { timing = tm }

    // Background.
    let ridges: [(Double, Double, Double)] = [(0.30, 2.1, 0.05), (0.22, 3.3, 0.04), (0.13, 5.0, 0.035)]
    for j in 0..<height {
        let v = 1 - Double(j) / h  // 0 bottom, 1 top
        for i in 0..<width {
            let u = Double(i) / w
            var c: V3
            if isAnim {
                c = mix(V3(x: 0.22, y: 0.23, z: 0.25), V3(x: 0.42, y: 0.43, z: 0.45), v)
                // Viewport ground grid below the horizon.
                if v < 0.32 {
                    let depth = 0.32 - v
                    let gz = 0.05 / max(depth, 0.004)
                    let gx = (u - 0.5) * gz * 8
                    let lineZ = abs(gz * 4 - floor(gz * 4 + 0.5)) < 0.04 * gz
                    let lineX = abs(gx - floor(gx + 0.5)) < 0.02 * gz
                    c = mix(V3(x: 0.30, y: 0.31, z: 0.32), V3(x: 0.20, y: 0.21, z: 0.22), depth / 0.32)
                    if lineZ || lineX { c = c + V3(x: 0.06, y: 0.06, z: 0.06) * (1 - depth * 2) }
                }
            } else {
                c = v > 0.45 ? mix(look.mid, look.top, smooth(0.45, 1, v)) : mix(look.horizon, look.mid, smooth(0.18, 0.45, v))
                // Haze glow near the horizon.
                let dx = (u - 0.62) * aspect, dy = v - 0.22
                let haze: Double = 0.35 * exp(-(dx * dx + dy * dy * 4) * 3.5)
                c = c + look.horizon * haze
                if v > 0.45 && hash(i, j, seed) > 0.9985 { c = c + V3(x: 0.8, y: 0.8, z: 0.9) * (0.3 + 0.7 * hash(j, i, seed)) }
                for (k, r) in ridges.enumerated() {
                    let ph = Double(seed % 97) * 0.13 + Double(k) * 1.7
                    let ridge = r.0 + r.2 * sin(u * r.1 * .pi + ph) + r.2 * 0.6 * sin(u * r.1 * 2.7 + ph * 2) + 0.012 * (fbm(u * 18, Double(k), seed) - 0.5)
                    if v < ridge { c = look.hills[k] + look.horizon * (0.08 * Double(2 - k)) }
                }
            }
            px[j * width + i] = c
        }
    }

    if isAnim {
        // A grey lantern ball travelling the trail's path, with a contact shadow.
        let (bx, by) = path(clamp(pow(head, timing)), seed)
        let r = 0.07
        for j in 0..<height {
            for i in 0..<width {
                let x = (Double(i) / w - bx) * aspect, y = (1 - Double(j) / h) - by
                let sx = (Double(i) / w - bx) * aspect, sy = (1 - Double(j) / h) - 0.12
                let sd = (sx * sx) / 0.02 + (sy * sy) / 0.0008
                if sd < 1 { px[j * width + i] = px[j * width + i] * (0.6 + 0.4 * sd) }
                let d2 = x * x + y * y
                if d2 < r * r {
                    let nz = sqrt(r * r - d2) / r, nx = x / r, ny = y / r
                    let lambert = clamp(nx * -0.4 + ny * 0.6 + nz * 0.7)
                    px[j * width + i] = V3(x: 0.55, y: 0.55, z: 0.57) * (0.25 + 0.75 * lambert)
                }
            }
        }
    } else {
        // Trail density on a coarse grid, from splats along the path.
        let gw = width / 4 + 1, gh = height / 4 + 1
        var field = [Double](repeating: 0, count: gw * gh)
        var core = [Double](repeating: 0, count: gw * gh)
        let steps = 220
        for k in 0...steps {
            let s = head * Double(k) / Double(steps)
            let age = head - s
            let (x, y) = path(s, seed)
            let wobble = 0.02 * (fbm(s * 6, t * 2, seed) - 0.5)
            let cx = x * Double(gw), cy = (1 - y - wobble - age * 0.08) * Double(gh)
            let radius = (0.012 + 0.07 * age) * Double(gh) * (0.7 + 0.6 * density)
            let ir = Int(radius * 2.5) + 1
            for gy in span(Int(cy) - ir, Int(cy) + ir, gh) {
                for gx in span(Int(cx) - ir, Int(cx) + ir, gw) {
                    let dx = Double(gx) - cx, dy = Double(gy) - cy
                    let g = exp(-(dx * dx + dy * dy) / (2 * radius * radius))
                    field[gy * gw + gx] += g * 0.05 * (1 - age * 0.7)
                    let cr = max(1.2, radius * 0.25)
                    core[gy * gw + gx] += exp(-(dx * dx + dy * dy) / (2 * cr * cr)) * 0.06 * exp(-age * 5)
                }
            }
        }
        func sample(_ f: [Double], _ x: Double, _ y: Double) -> Double {
            let gx = clamp(x / 4, 0, Double(gw - 1)), gy = clamp(y / 4, 0, Double(gh - 1))
            let x0 = Int(gx), y0 = Int(gy), x1 = min(x0 + 1, gw - 1), y1 = min(y0 + 1, gh - 1)
            let fx = gx - Double(x0), fy = gy - Double(y0)
            return (f[y0 * gw + x0] * (1 - fx) + f[y0 * gw + x1] * fx) * (1 - fy) + (f[y1 * gw + x0] * (1 - fx) + f[y1 * gw + x1] * fx) * fy
        }
        let (hx, hy) = path(head, seed)
        for j in 0..<height {
            for i in 0..<width {
                let d = sample(field, Double(i), Double(j))
                let cr = sample(core, Double(i), Double(j))
                var c = px[j * width + i]
                if d > 0.002 {
                    let u = Double(i) / w * aspect * 3.2, v = Double(j) / h * 3.2
                    let n = fbm(u + t * 0.6, v - t * 0.9, seed)
                    let smoke = clamp(smooth(0.25, 0.85, d * (0.6 + n)) * density * 0.95)
                    let lit = mix(look.smoke, look.glow, clamp(cr * 3 + rim * 0.25 * n))
                    c = mix(c, lit, smoke)
                    if rim > 0 { c = c + look.glow * (smooth(0.3, 0.6, d * (0.6 + n)) - smooth(0.6, 0.9, d * (0.6 + n))) * 0.25 * rim }
                }
                c = c + look.glow * (cr * 2.2) + V3(x: 1, y: 1, z: 1) * clamp(cr * 1.2 - 0.6)
                // Head flare.
                let dx = (Double(i) / w - hx) * aspect, dy = (1 - Double(j) / h) - hy
                let r2 = dx * dx + dy * dy
                c = c + look.glow * (0.9 * exp(-r2 * 900)) + V3(x: 1, y: 1, z: 1) * (0.8 * exp(-r2 * 6000))
                px[j * width + i] = c
            }
        }
        // Embers drifting up off the trail.
        for e in 0..<160 {
            let s = hash(e, 1, seed) * head
            let life = (t * 1.6 + hash(e, 2, seed)).truncatingRemainder(dividingBy: 1)
            let (x, y) = path(s, seed)
            let ex = x + (hash(e, 3, seed) - 0.5) * 0.05 + 0.03 * sin(life * 6 + Double(e))
            let ey = y + life * 0.22 * (0.5 + hash(e, 4, seed))
            let bright = (1 - life) * (0.5 + 0.5 * sin(Double(e) + t * 40)) * (0.4 + density * 0.3)
            let cx = ex * w, cy = (1 - ey) * h, rad = 1.2 + 1.8 * hash(e, 5, seed)
            for j in span(Int(cy) - 6, Int(cy) + 6, height) {
                for i in span(Int(cx) - 6, Int(cx) + 6, width) {
                    let dd = (Double(i) - cx) * (Double(i) - cx) + (Double(j) - cy) * (Double(j) - cy)
                    px[j * width + i] = px[j * width + i] + look.glow * (bright * exp(-dd / (rad * rad)))
                }
            }
        }
    }

    // Tone map into 8-bit.
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    let grade = { (x: Double) -> UInt8 in UInt8(clamp(pow(1 - exp(-x * 1.15), 1 / 1.05)) * 255) }
    for k in 0..<(width * height) {
        let c = px[k]
        bytes[k * 4] = grade(c.x); bytes[k * 4 + 1] = grade(c.y); bytes[k * 4 + 2] = grade(c.z)
    }
    let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    // Slate: letterbox bars with the version and frame, like dailies.
    if let slate {
        let bar = h * 0.075
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: bar)); ctx.fill(CGRect(x: 0, y: h - bar, width: w, height: bar))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let font = NSFont.monospacedSystemFont(ofSize: bar * 0.42, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.85, alpha: 1)]
        NSAttributedString(string: slate, attributes: attrs).draw(at: CGPoint(x: bar * 0.6, y: h - bar * 0.72))
        let right = NSAttributedString(string: "DEMO SHOW", attributes: attrs)
        right.draw(at: CGPoint(x: w - right.size().width - bar * 0.6, y: h - bar * 0.72))
        if let frame {
            let f = NSAttributedString(string: "\(frame)", attributes: attrs)
            f.draw(at: CGPoint(x: w - f.size().width - bar * 0.6, y: bar * 0.28))
            NSAttributedString(string: "1001–1048", attributes: [.font: font, .foregroundColor: NSColor(white: 0.5, alpha: 1)])
                .draw(at: CGPoint(x: bar * 0.6, y: bar * 0.28))
        }
        NSGraphicsContext.restoreGraphicsState()
    }
    if case .design(let variant) = kind {
        // Design sheet: palette swatches and a title.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let sheet = palette(seed + variant)
        for (k, c) in [sheet.top, sheet.mid, sheet.smoke, sheet.horizon, sheet.glow].enumerated() {
            ctx.setFillColor(CGColor(red: c.x, green: c.y, blue: c.z, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: w * 0.06 + Double(k) * h * 0.09, y: h * 0.07, width: h * 0.07, height: h * 0.07))
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.5)); ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: CGRect(x: w * 0.06 + Double(k) * h * 0.09, y: h * 0.07, width: h * 0.07, height: h * 0.07))
        }
        NSAttributedString(string: name.uppercased(), attributes: [.font: NSFont.systemFont(ofSize: h * 0.045, weight: .bold),
                                                                   .kern: 3, .foregroundColor: NSColor(white: 1, alpha: 0.9)])
            .draw(at: CGPoint(x: w * 0.06, y: h * 0.88))
        NSAttributedString(string: "FX DESIGN  ·  V00\(variant + 1)", attributes: [.font: NSFont.monospacedSystemFont(ofSize: h * 0.025, weight: .medium),
                                                                                    .foregroundColor: NSColor(white: 1, alpha: 0.6)])
            .draw(at: CGPoint(x: w * 0.06, y: h * 0.84))
        NSGraphicsContext.restoreGraphicsState()
    }
    return ctx.makeImage()!
}

// MARK: - Output

func png(_ image: CGImage, _ url: URL) throws {
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: url)
}

func movie(_ code: String, kind: Kind, seed: Int) throws {
    let url = root.appendingPathComponent("demo/media/\(code).mp4")
    try? FileManager.default.removeItem(at: url)
    let width = 960, height = 540
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for index in 0..<48 {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        let image = render(width: width, height: height, t: Double(index) / 47, name: code, seed: seed, kind: kind,
                           slate: code, frame: 1001 + index)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32ARGB, nil, &buffer)
        guard let buffer else { continue }
        CVPixelBufferLockBaseAddress(buffer, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 24))
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    print("wrote \(code).mp4")
}

let shot = "s01_sq010_sh0140", shotSeed = seedOf(shot)
try movie("\(shot)_anm_v001", kind: .anim(timing: 1.25), seed: shotSeed)
try movie("\(shot)_anm_v002", kind: .anim(timing: 1.0), seed: shotSeed)
try movie("\(shot)_fx_v001", kind: .fx(density: 1.5, rim: 0), seed: shotSeed)
try movie("\(shot)_fx_v002", kind: .fx(density: 1.1, rim: 0.4), seed: shotSeed)
try movie("\(shot)_fx_v003", kind: .fx(density: 0.75, rim: 1), seed: shotSeed)
try movie("\(shot)_qc_v001", kind: .qc, seed: shotSeed)
for v in 0..<3 {
    let image = render(width: 1280, height: 720, t: 0.75, name: "comet_trail_a", seed: seedOf("comet_trail_a") + v,
                       kind: .design(variant: v), slate: nil, frame: nil)
    try png(image, root.appendingPathComponent("demo/media/comet_trail_a_design_v00\(v + 1).png"))
}
let thumbs = (try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("demo/thumbs").path)).filter { $0.hasSuffix(".png") }
for file in thumbs {
    let name = String(file.dropLast(4))
    let isAsset = !name.hasPrefix("s01_")
    let image = render(width: 480, height: 270, t: 0.45 + 0.4 * Double(seedOf(name) % 10) / 10, name: name, seed: seedOf(name),
                       kind: isAsset ? .design(variant: 0) : .fx(density: 0.9, rim: 0.6), slate: nil, frame: nil)
    try png(image, root.appendingPathComponent("demo/thumbs/\(file)"))
}
print("wrote \(thumbs.count) thumbnails")

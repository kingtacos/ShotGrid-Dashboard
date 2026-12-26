// Turns the raw demo recording into a product-style video.
//
//   swift demo/edit_video.swift build/demo/raw.mp4 build/demo/shotlist.json \
//       icon/AppIcon-preview.png build/demo/explainer.mp4
//
// Intro card, chapter headlines (lower thirds), smooth zooms into each
// chapter's focus area, and an outro card. 1920x1080, 30 fps, H.264.
import AVFoundation
import AppKit
import CoreImage

struct Mark: Decodable { let t: Double; let title: String; let subtitle: String; let focus: [Double]? }
struct ShotList: Decodable { let duration: Double; let marks: [Mark] }

let args = CommandLine.arguments
let rawURL = URL(fileURLWithPath: args[1])
let shots = try JSONDecoder().decode(ShotList.self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
let icon = NSImage(contentsOfFile: args[3])!
let outURL = URL(fileURLWithPath: args[4])

let W = 1920, H = 1080
let fps = 30.0
let intro = 3.6, outro = 3.6, fade = 0.7
let ci = CIContext(options: [.cacheIntermediates: false])
let space = CGColorSpaceCreateDeviceRGB()

// MARK: Cards and text

func drawCG(_ draw: (CGContext) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    draw(ctx)
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func text(_ string: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat = 1) -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    return NSAttributedString(string: string, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor.white.withAlphaComponent(alpha),
        .paragraphStyle: style,
        .kern: size > 60 ? -1.2 : 0,
    ])
}

func card(title: String, tagline: String, footnote: String) -> CGImage {
    drawCG { ctx in
        let gradient = CGGradient(colorsSpace: space, colors: [
            NSColor(red: 0.20, green: 0.17, blue: 0.45, alpha: 1).cgColor,
            NSColor(red: 0.55, green: 0.26, blue: 0.52, alpha: 1).cgColor,
        ] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: H), end: CGPoint(x: W, y: 0), options: [])
        let glow = CGGradient(colorsSpace: space, colors: [
            NSColor.white.withAlphaComponent(0.12).cgColor, NSColor.white.withAlphaComponent(0).cgColor,
        ] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: W / 2, y: H / 2 + 120), startRadius: 0,
                               endCenter: CGPoint(x: W / 2, y: H / 2 + 120), endRadius: 700, options: [])
        icon.draw(in: NSRect(x: CGFloat(W) / 2 - 130, y: CGFloat(H) / 2 + 20, width: 260, height: 260))
        text(title, size: 92, weight: .bold).draw(in: NSRect(x: 0, y: CGFloat(H) / 2 - 110, width: CGFloat(W), height: 120))
        text(tagline, size: 38, weight: .medium, alpha: 0.88)
            .draw(in: NSRect(x: 0, y: CGFloat(H) / 2 - 175, width: CGFloat(W), height: 60))
        text(footnote, size: 22, weight: .regular, alpha: 0.6)
            .draw(in: NSRect(x: 0, y: 70, width: CGFloat(W), height: 40))
    }
}

func lowerThird(index: Int, title: String, subtitle: String) -> CGImage {
    drawCG { ctx in
        let left = NSMutableParagraphStyle()
        left.alignment = .left
        let titleText = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 52, weight: .bold), .foregroundColor: NSColor.white, .kern: -0.6,
        ])
        let subText = NSAttributedString(string: subtitle, attributes: [
            .font: NSFont.systemFont(ofSize: 28, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.85),
        ])
        let number = NSAttributedString(string: String(format: "%02d", index), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .bold),
            .foregroundColor: NSColor(red: 0.98, green: 0.62, blue: 0.80, alpha: 1),
        ])
        let width = max(titleText.size().width, subText.size().width) + 96 + 60
        let panel = CGRect(x: 72, y: 72, width: width, height: 150)
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 30, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setFillColor(NSColor(red: 0.10, green: 0.09, blue: 0.16, alpha: 0.86).cgColor)
        ctx.addPath(CGPath(roundedRect: panel, cornerWidth: 22, cornerHeight: 22, transform: nil))
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0)
        ctx.setFillColor(NSColor(red: 0.98, green: 0.45, blue: 0.62, alpha: 1).cgColor)
        ctx.fill(CGRect(x: panel.minX + 30, y: panel.minY + 30, width: 5, height: panel.height - 60))
        number.draw(at: CGPoint(x: panel.minX + 56, y: panel.minY + 98))
        titleText.draw(at: CGPoint(x: panel.minX + 104, y: panel.minY + 78))
        subText.draw(at: CGPoint(x: panel.minX + 106, y: panel.minY + 36))
    }
}

let introCard = CIImage(cgImage: card(title: "ShotGrid Dashboard",
                                     tagline: "Your FX artist page, native on the Mac",
                                     footnote: "Demo with made-up shows, shots and notes"))
let outroCard = CIImage(cgImage: card(title: "ShotGrid Dashboard",
                                     tagline: "Know what's next. Review without leaving.",
                                     footnote: "Read-only · built on the ShotGrid API · made-up data in this video"))
let chapters = shots.marks.filter { !$0.title.isEmpty }
let thirds = chapters.enumerated().map { CIImage(cgImage: lowerThird(index: $0.offset + 1, title: $0.element.title,
                                                                      subtitle: $0.element.subtitle)) }

// MARK: Camera

/// Normalised crop (x, y from top, size; square in normalised units = 16:9
/// in pixels since the source is 16:9) framing a focus area.
func crop(for focus: [Double]?) -> CGRect {
    guard let f = focus else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
    let pad = 0.06
    var size = max(f[2], f[3]) + pad * 2
    size = min(max(size, 0.58), 1)  // never more than ~1.7x
    var x = f[0] + f[2] / 2 - size / 2
    var y = f[1] + f[3] / 2 - size / 2
    x = min(max(x, 0), 1 - size)
    y = min(max(y, 0), 1 - size)
    return CGRect(x: x, y: y, width: size, height: size)
}

func ease(_ t: Double) -> Double { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }

func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
    CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
           width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
}

let crops = shots.marks.map { crop(for: $0.focus) }
func camera(at t: Double) -> CGRect {
    var current = CGRect(x: 0, y: 0, width: 1, height: 1)
    for (i, mark) in shots.marks.enumerated() where t >= mark.t {
        let previous = i == 0 ? CGRect(x: 0, y: 0, width: 1, height: 1) : crops[i - 1]
        let p = min((t - mark.t) / 1.1, 1)
        current = lerp(previous, crops[i], ease(p))
    }
    return current
}

func thirdAlpha(at t: Double) -> (Int, Double)? {
    for (i, mark) in chapters.enumerated() {
        let next = i + 1 < chapters.count ? chapters[i + 1].t : (shots.marks.last?.t ?? shots.duration)
        guard t >= mark.t + 0.3, t < next else { continue }
        let fadeIn = min((t - mark.t - 0.3) / 0.4, 1)
        let fadeOut = min(max((next - 0.25 - t) / 0.35, 0), 1)
        return (i, min(fadeIn, fadeOut))
    }
    return nil
}

func withAlpha(_ image: CIImage, _ a: Double) -> CIImage {
    image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: a)])
}

// MARK: Read, compose, write

let asset = AVURLAsset(url: rawURL)
let track = asset.tracks(withMediaType: .video).first!
let reader = try AVAssetReader(asset: asset)
let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
])
reader.add(readerOutput)
reader.startReading()

try? FileManager.default.removeItem(at: outURL)
let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 9_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

let footage = shots.duration
var current: CIImage?
var pending: CMSampleBuffer? = readerOutput.copyNextSampleBuffer()
let black = CIImage(color: CIColor(red: 0.07, green: 0.06, blue: 0.1)).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))

/// Latest source frame at or before footage time t.
func sourceFrame(at t: Double) -> CIImage? {
    while let buffer = pending, CMSampleBufferGetPresentationTimeStamp(buffer).seconds <= t {
        if let pixels = CMSampleBufferGetImageBuffer(buffer) { current = CIImage(cvPixelBuffer: pixels) }
        pending = readerOutput.copyNextSampleBuffer()
    }
    return current
}

func footageFrame(at t: Double) -> CIImage {
    guard let source = sourceFrame(at: t) else { return black }
    let extent = source.extent
    let cam = camera(at: t)
    let rect = CGRect(x: cam.minX * extent.width, y: extent.height - cam.maxY * extent.height,
                      width: cam.width * extent.width, height: cam.height * extent.height)
    let scale = CGFloat(W) / rect.width
    var frame = source.cropped(to: rect)
        .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY).concatenating(.init(scaleX: scale, y: scale)))
        .cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    if let (i, a) = thirdAlpha(at: t), a > 0 { frame = withAlpha(thirds[i], a).composited(over: frame) }
    return frame.composited(over: black)
}

let total = intro + footage + outro
let frameCount = Int(total * fps)
for index in 0..<frameCount {
    let t = Double(index) / fps
    var image: CIImage
    if t < intro {
        image = introCard
    } else if t < intro + footage {
        let ft = t - intro
        image = footageFrame(at: ft)
        if ft < fade { image = withAlpha(introCard, 1 - ease(ft / fade)).composited(over: image) }
        if ft > footage - fade { image = withAlpha(outroCard, ease((ft - (footage - fade)) / fade)).composited(over: image) }
    } else {
        image = outroCard
    }
    while !input.isReadyForMoreMediaData { usleep(2000) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
    ci.render(image, to: buffer!, bounds: CGRect(x: 0, y: 0, width: W, height: H), colorSpace: space)
    adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)))
    if index % 300 == 0 { print("frame \(index)/\(frameCount)") }
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
print("wrote \(outURL.path) (\(String(format: "%.1f", total)) s)")

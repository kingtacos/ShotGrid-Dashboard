// Draws the app icon and writes icon/AppIcon.iconset (+ AppIcon-preview.png).
// Run: swift icon/make_icon.swift icon && iconutil -c icns icon/AppIcon.iconset -o icon/AppIcon.icns
//
// What it is now (2026-10-29): ShotGrid's own mark (Flow Production Tracking's green
// slab with its folded left edge and white F), made ours: the F's middle bar is the
// ▶ Run the dashboard drives, and an FX sparkle sits on its top bar. Dark green
// squircle behind, so it sits on the macOS icon grid.
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

func render(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    let s = size / 1024
    func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect { NSRect(x: x * s, y: y * s, width: w * s, height: h * s) }
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * s, y: y * s) }

    // The macOS icon grid: an 824 pt squircle on the 1024 canvas.
    let squircle = NSBezierPath(roundedRect: r(100, 100, 824, 824), xRadius: 186 * s, yRadius: 186 * s)
    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow()
    drop.shadowColor = NSColor.black.withAlphaComponent(0.28)
    drop.shadowOffset = NSSize(width: 0, height: -10 * s)
    drop.shadowBlurRadius = 24 * s
    drop.set()
    color(0x0C2E1B).setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    NSGradient(colors: [color(0x0A2717), color(0x124A2B), color(0x1C6B3C)],
               atLocations: [0, 0.6, 1], colorSpace: .sRGB)!.draw(in: squircle, angle: 70)
    // A soft sheen at the top (glass).
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.14), NSColor.white.withAlphaComponent(0)])!
        .draw(in: r(100, 640, 824, 284), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // The slab: a darker back face down and right, the front face, the folded left edge.
    let front = r(318, 236, 446, 520)
    NSGraphicsContext.saveGraphicsState()
    let lift = NSShadow()
    lift.shadowColor = NSColor.black.withAlphaComponent(0.35)
    lift.shadowOffset = NSSize(width: 0, height: -16 * s)
    lift.shadowBlurRadius = 34 * s
    lift.set()
    color(0x1D6E35).setFill()
    NSBezierPath(roundedRect: front.offsetBy(dx: 46 * s, dy: -46 * s), xRadius: 34 * s, yRadius: 34 * s).fill()
    NSGraphicsContext.restoreGraphicsState()

    let fold = NSBezierPath()
    fold.move(to: p(318, 756))
    fold.line(to: p(248, 812))
    fold.line(to: p(248, 300))
    fold.line(to: p(318, 236))
    fold.close()
    NSGradient(colors: [color(0x7ACB8E), color(0x5BB574)])!.draw(in: fold, angle: -90)

    let face = NSBezierPath(roundedRect: front, xRadius: 30 * s, yRadius: 30 * s)
    NSGradient(colors: [color(0x2FA457), color(0x22894A)])!.draw(in: face, angle: -90)

    // The F: stem and top bar in white; the middle bar is a ▶.
    NSColor.white.setFill()
    NSBezierPath(roundedRect: r(426, 330, 92, 340), xRadius: 8 * s, yRadius: 8 * s).fill()
    NSBezierPath(roundedRect: r(426, 578, 252, 92), xRadius: 8 * s, yRadius: 8 * s).fill()
    let play = NSBezierPath()
    play.move(to: p(540, 534))
    play.line(to: p(650, 474))
    play.line(to: p(540, 414))
    play.close()
    play.lineJoinStyle = .round
    play.lineWidth = 22 * s
    NSColor.white.setStroke()
    play.fill()
    play.stroke()

    // The FX sparkle on the top bar's end.
    func sparkle(_ c: NSPoint, _ radius: CGFloat, _ fill: NSColor) {
        let path = NSBezierPath()
        let k = radius * 0.16
        path.move(to: NSPoint(x: c.x, y: c.y + radius))
        path.curve(to: NSPoint(x: c.x + radius, y: c.y), controlPoint1: NSPoint(x: c.x + k, y: c.y + k), controlPoint2: NSPoint(x: c.x + k, y: c.y + k))
        path.curve(to: NSPoint(x: c.x, y: c.y - radius), controlPoint1: NSPoint(x: c.x + k, y: c.y - k), controlPoint2: NSPoint(x: c.x + k, y: c.y - k))
        path.curve(to: NSPoint(x: c.x - radius, y: c.y), controlPoint1: NSPoint(x: c.x - k, y: c.y - k), controlPoint2: NSPoint(x: c.x - k, y: c.y - k))
        path.curve(to: NSPoint(x: c.x, y: c.y + radius), controlPoint1: NSPoint(x: c.x - k, y: c.y + k), controlPoint2: NSPoint(x: c.x - k, y: c.y + k))
        fill.setFill()
        path.fill()
    }
    let head = p(712, 690)
    NSGradient(colors: [color(0xFFE7A3, 0.85), color(0xFFE7A3, 0)])!
        .draw(fromCenter: head, radius: 0, toCenter: head, radius: 130 * s, options: [])
    sparkle(head, 100 * s, color(0xFFD54A))
    sparkle(head, 44 * s, NSColor.white)
    sparkle(p(800, 808), 34 * s, NSColor.white.withAlphaComponent(0.85))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = root.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(CGFloat(base)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(CGFloat(base * 2)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try! render(1024).write(to: root.appendingPathComponent("AppIcon-preview.png"))
print("wrote \(iconset.path)")

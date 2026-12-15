// Draws the Hushlock app icon (a dark keycap with a crossed-out microphone and a red
// Caps Lock LED) and writes AppIcon.icns directly (no iconutil needed).
// Usage: swiftc make-icon.swift -o make-icon && ./make-icon AppIcon.icns
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns")

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024   // design on a 1024 grid

    // Body: the standard macOS icon footprint (824 x 824 rounded square, centred).
    let body = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 24 * s
    shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(calibratedWhite: 0.27, alpha: 1), ending: NSColor(calibratedWhite: 0.11, alpha: 1))!
        .draw(in: bodyPath, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Keycap top: a lighter dished face, as on a mechanical key.
    let top = body.insetBy(dx: 92 * s, dy: 92 * s).offsetBy(dx: 0, dy: 22 * s)
    let topPath = NSBezierPath(roundedRect: top, xRadius: 110 * s, yRadius: 110 * s)
    NSGradient(starting: NSColor(calibratedWhite: 0.36, alpha: 1), ending: NSColor(calibratedWhite: 0.20, alpha: 1))!
        .draw(in: topPath, angle: -90)
    NSColor(calibratedWhite: 1, alpha: 0.10).setStroke()
    topPath.lineWidth = 4 * s
    topPath.stroke()

    // Caps Lock LED, lit red, with a glow.
    let led = NSRect(x: top.minX + 70 * s, y: top.maxY - 120 * s, width: 50 * s, height: 50 * s)
    let glow = NSShadow()
    glow.shadowColor = NSColor(calibratedRed: 1, green: 0.15, blue: 0.1, alpha: 0.9)
    glow.shadowBlurRadius = 40 * s
    NSGraphicsContext.saveGraphicsState()
    glow.set()
    NSColor(calibratedRed: 1, green: 0.23, blue: 0.19, alpha: 1).setFill()
    NSBezierPath(ovalIn: led).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor(calibratedRed: 1, green: 0.65, blue: 0.6, alpha: 1).setFill()
    NSBezierPath(ovalIn: led.insetBy(dx: 15 * s, dy: 15 * s).offsetBy(dx: -5 * s, dy: 5 * s)).fill()

    // Crossed-out microphone (SF Symbol), white.
    let config = NSImage.SymbolConfiguration(pointSize: 330 * s, weight: .semibold)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    if let mic = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let size = mic.size
        let rect = NSRect(x: top.midX - size.width / 2, y: top.midY - size.height / 2 - 30 * s,
                          width: size.width, height: size.height)
        mic.draw(in: rect)
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// ICNS: "icns" + total length, then one (type, length, PNG data) entry per size.
// Lengths are big-endian and include the 8-byte headers.
let entries: [(String, Int)] = [
    ("icp4", 16), ("ic11", 32), ("icp5", 32), ("ic12", 64), ("ic07", 128),
    ("ic13", 256), ("ic08", 256), ("ic14", 512), ("ic09", 512), ("ic10", 1024),
]
func be32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).bigEndian) { Data($0) } }
var body = Data()
for (type, px) in entries {
    let png = render(px)
    body += Data(type.utf8) + be32(png.count + 8) + png
}
try (Data("icns".utf8) + be32(body.count + 8) + body).write(to: out)
print("wrote \(out.path) (\(body.count + 8) bytes)")

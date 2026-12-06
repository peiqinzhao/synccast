// Generates the SyncCast and SyncCast Satellite app icons with CoreGraphics.
//
//   swiftc -O make-icons.swift -o make-icons && ./make-icons <output-dir>
//
// Writes <output-dir>/SyncCast.iconset and <output-dir>/Satellite.iconset (all sizes that
// `iconutil -c icns` expects), plus 1024 px previews.
//
// The mark: a source dot casting three arcs ("cast"); the arcs' ends meet one shared line (every
// speaker reached at the same moment: "sync"). SyncCast is the bright sender: white mark on an
// ultraviolet→magenta field. Satellite is the receiver: the same arcs mirrored, arriving at a
// speaker, in the brand gradient on a pale field.
import AppKit
import CoreGraphics
import Foundation

let canvas: CGFloat = 1024

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// macOS icon grid: 824 pt body centred in 1024, continuous-corner radius ≈ 185.
func bodyPath() -> CGPath {
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    return CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)
}

func linearGradient(_ ctx: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// The arcs, centred at `c`, opening towards +x (or −x when `mirrored`). Each arc ends on the
/// vertical line `c.x ± chord`, so outer arcs sweep wider.
func arcs(_ ctx: CGContext, center c: CGPoint, radii: [CGFloat], chord: CGFloat, width: CGFloat, mirrored: Bool) {
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    for r in radii {
        let half = acos(min(chord / r, 1))
        let start = mirrored ? CGFloat.pi - half : -half
        let end = mirrored ? CGFloat.pi + half : half
        ctx.addArc(center: c, radius: r, startAngle: start, endAngle: end, clockwise: false)
        ctx.strokePath()
    }
}

func drawBody(_ ctx: CGContext, top: CGColor, bottom: CGColor, glow: CGColor?) {
    // Drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: color(0x000000, 0.28))
    ctx.addPath(bodyPath())
    ctx.setFillColor(bottom)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath())
    ctx.clip()
    linearGradient(ctx, [top, bottom], from: CGPoint(x: 220, y: 924), to: CGPoint(x: 804, y: 100))
    if let glow {
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [glow, color(0xFFFFFF, 0)] as CFArray, locations: nil)!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 330, y: 760), startRadius: 0,
                               endCenter: CGPoint(x: 330, y: 760), endRadius: 560, options: [])
    }
    // Hairline inner highlight along the top edge.
    ctx.addPath(bodyPath())
    ctx.setStrokeColor(color(0xFFFFFF, 0.18))
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()
}

func drawSyncCast(_ ctx: CGContext) {
    drawBody(ctx, top: color(0x6A46F2), bottom: color(0xB0339A), glow: color(0x9C8CFF, 0.55))
    let c = CGPoint(x: 345, y: 512)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18, color: color(0x2A0F5C, 0.35))
    ctx.setFillColor(color(0xFFFFFF))
    ctx.fillEllipse(in: CGRect(x: c.x - 62, y: c.y - 62, width: 124, height: 124))
    ctx.setStrokeColor(color(0xFFFFFF))
    arcs(ctx, center: c, radii: [150, 245, 340], chord: 72, width: 50, mirrored: false)
    ctx.restoreGState()
}

func drawSatellite(_ ctx: CGContext) {
    drawBody(ctx, top: color(0xFBFAFF), bottom: color(0xE6DEFA), glow: nil)
    // Receiver: a speaker cone (ring + dot) at right; arcs arrive from the left.
    let c = CGPoint(x: 682, y: 512)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 14, color: color(0x3B1E8F, 0.22))
    // Brand gradient as the ink: draw the mark into a mask, then fill the gradient through it.
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setStrokeColor(color(0x000000))
    ctx.setFillColor(color(0x000000))
    ctx.setLineWidth(36)
    ctx.strokeEllipse(in: CGRect(x: c.x - 88, y: c.y - 88, width: 176, height: 176))
    ctx.fillEllipse(in: CGRect(x: c.x - 36, y: c.y - 36, width: 72, height: 72))
    arcs(ctx, center: c, radii: [195, 285, 375], chord: 112, width: 46, mirrored: true)
    ctx.setBlendMode(.sourceIn)
    linearGradient(ctx, [color(0x5B3FE6), color(0xC2369A)], from: CGPoint(x: 200, y: 800), to: CGPoint(x: 820, y: 220))
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func render(_ draw: (CGContext) -> Void, pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: CGFloat(pixels) / canvas, y: CGFloat(pixels) / canvas)
    draw(ctx)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: url)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: make-icons <output-dir>\n".data(using: .utf8)!)
    exit(2)
}
let out = URL(fileURLWithPath: args[1], isDirectory: true)
let sizes: [(String, Int)] = [
    ("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
    ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024),
]
for (name, draw) in [("SyncCast", drawSyncCast as (CGContext) -> Void), ("Satellite", drawSatellite)] {
    let set = out.appendingPathComponent("\(name).iconset", isDirectory: true)
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    for (suffix, px) in sizes {
        try writePNG(render(draw, pixels: px), to: set.appendingPathComponent("icon_\(suffix).png"))
    }
    try writePNG(render(draw, pixels: 1024), to: out.appendingPathComponent("\(name)-preview.png"))
}
print("icons written to \(out.path)")

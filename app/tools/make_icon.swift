// Hello Book icon: an open book with a speech bubble saying "Hi".
//   swift tools/make_icon.swift OUT.png STYLE [ios|mac]     one icon (STYLE: teal | sunrise | sunny)
//   swift tools/make_icon.swift OUT.png sheet               preview of all styles side by side
// iOS: full-bleed square (the system rounds the corners). mac: rounded tile with margin + shadow.
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
struct Style { let bgTop: UInt32, bgBottom: UInt32, page: UInt32, lines: UInt32, bubble: UInt32, hi: UInt32 }
let styles: [String: Style] = [
    "teal":    Style(bgTop: 0x5FD3C0, bgBottom: 0x1F8F86, page: 0xFFFFFF, lines: 0xB8E3DC, bubble: 0xFFC83D, hi: 0x1B2B28),
    "sunrise": Style(bgTop: 0xFFB25B, bgBottom: 0xF25F5C, page: 0xFFF8EE, lines: 0xF6CDB0, bubble: 0x2BB3A3, hi: 0xFFFFFF),
    "sunny":   Style(bgTop: 0xFFE066, bgBottom: 0xFFB627, page: 0xFFFFFF, lines: 0xF3DFA8, bubble: 0x2E7DF6, hi: 0xFFFFFF),
]
let order = ["teal", "sunrise", "sunny"]

func draw(_ ctx: CGContext, in tile: CGRect, _ st: Style, mac: Bool) {
    ctx.saveGState()
    var tile = tile
    if mac {
        tile = tile.insetBy(dx: tile.width * 0.098, dy: tile.height * 0.098)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -tile.height * 0.012), blur: tile.height * 0.035, color: rgb(0x000000, 0.4))
        ctx.addPath(CGPath(roundedRect: tile, cornerWidth: tile.width * 0.225, cornerHeight: tile.width * 0.225, transform: nil))
        ctx.setFillColor(rgb(st.bgBottom)); ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(CGPath(roundedRect: tile, cornerWidth: tile.width * 0.225, cornerHeight: tile.width * 0.225, transform: nil)); ctx.clip()
    }
    ctx.clip(to: tile)
    let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(st.bgTop), rgb(st.bgBottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: tile.minX, y: tile.maxY), end: CGPoint(x: tile.maxX, y: tile.minY), options: [])
    ctx.translateBy(x: tile.minX, y: tile.minY)
    ctx.scaleBy(x: tile.width / 1024, y: tile.height / 1024)
    let cx: CGFloat = 512

    // open book
    func page(_ d: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx + d * 12, y: 215))
        p.addCurve(to: CGPoint(x: cx + d * 350, y: 255), control1: CGPoint(x: cx + d * 120, y: 275), control2: CGPoint(x: cx + d * 250, y: 270))
        p.addLine(to: CGPoint(x: cx + d * 350, y: 545))
        p.addCurve(to: CGPoint(x: cx + d * 12, y: 515), control1: CGPoint(x: cx + d * 250, y: 570), control2: CGPoint(x: cx + d * 120, y: 580))
        p.closeSubpath(); return p
    }
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.22))
    for d: CGFloat in [-1, 1] { ctx.addPath(page(d)); ctx.setFillColor(rgb(st.page)); ctx.fillPath() }
    ctx.restoreGState()
    ctx.setStrokeColor(rgb(st.lines)); ctx.setLineWidth(18); ctx.setLineCap(.round)
    for d: CGFloat in [-1, 1] {
        for (i, y) in [455.0, 390.0, 325.0].enumerated() {
            let inner = cx + d * 70, outer = cx + d * (i == 2 ? 210 : 290)
            ctx.move(to: CGPoint(x: inner, y: CGFloat(y) + 14))
            ctx.addQuadCurve(to: CGPoint(x: outer, y: CGFloat(y) + 6), control: CGPoint(x: (inner + outer) / 2, y: CGFloat(y) + 28))
            ctx.strokePath()
        }
    }

    // speech bubble with "Hi"
    let b = CGRect(x: cx - 200, y: 610, width: 400, height: 250)
    let path = CGMutablePath()
    path.addPath(CGPath(roundedRect: b, cornerWidth: 125, cornerHeight: 125, transform: nil))
    path.move(to: CGPoint(x: cx - 70, y: 640)); path.addLine(to: CGPoint(x: cx - 20, y: 545)); path.addLine(to: CGPoint(x: cx + 50, y: 640)); path.closeSubpath()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.25))
    ctx.addPath(path); ctx.setFillColor(rgb(st.bubble)); ctx.fillPath()
    ctx.restoreGState()
    var font = NSFont.systemFont(ofSize: 170, weight: .heavy)
    if let r = font.fontDescriptor.withDesign(.rounded) { font = NSFont(descriptor: r, size: 170) ?? font }
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Hi", attributes: [.font: font, .foregroundColor: NSColor(cgColor: rgb(st.hi))!]))
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    ctx.textPosition = CGPoint(x: b.midX - bounds.midX, y: b.midY - bounds.midY)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

func save(_ ctx: CGContext, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
    print("wrote", url.path)
}
func canvas(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

let a = CommandLine.arguments
let out = URL(fileURLWithPath: a[1])
if a[2] == "sheet" {
    let s = 520, gap = 60
    let ctx = canvas(order.count * (s + gap) + gap, s + 2 * gap)
    ctx.setFillColor(rgb(0xF2F2F2)); ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
    for (i, name) in order.enumerated() {
        let r = CGRect(x: gap + i * (s + gap), y: gap, width: s, height: s)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: CGFloat(s) * 0.225, cornerHeight: CGFloat(s) * 0.225, transform: nil)); ctx.clip()
        draw(ctx, in: r, styles[name]!, mac: false)
        ctx.restoreGState()
    }
    save(ctx, out)
} else {
    let ctx = canvas(1024, 1024)
    draw(ctx, in: CGRect(x: 0, y: 0, width: 1024, height: 1024), styles[a[2]]!, mac: a.count > 3 && a[3] == "mac")
    save(ctx, out)
}

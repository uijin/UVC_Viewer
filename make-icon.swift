// Renders the UVC_Viewer app icon (1024×1024 PNG). Usage: swift make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(
    data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
}
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}
func fillVertical(_ path: CGPath, top: CGColor, bottom: CGColor) {
    let box = path.boundingBox
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.drawLinearGradient(
        gradient([top, bottom]), start: CGPoint(x: 0, y: box.maxY),
        end: CGPoint(x: 0, y: box.minY), options: [])
    ctx.restoreGState()
}

// Background tile (macOS icon grid: 824pt tile centred in 1024 canvas)
let tile = rounded(CGRect(x: 100, y: 100, width: 824, height: 824), 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0x000000, 0.35))
ctx.addPath(tile)
ctx.setFillColor(rgb(0x1A2540))
ctx.fillPath()
ctx.restoreGState()
fillVertical(tile, top: rgb(0x2E4473), bottom: rgb(0x111829))

// Antennas (diversity pair: omni mushroom + directional patch), drawn before the body
func stalk(_ base: CGPoint, _ tip: CGPoint) {
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineWidth(30)
    ctx.setStrokeColor(rgb(0x15181D))
    ctx.move(to: base)
    ctx.addLine(to: tip)
    ctx.strokePath()
    ctx.setLineWidth(9)
    ctx.setStrokeColor(rgb(0x4A515C))
    ctx.move(to: CGPoint(x: base.x - 6, y: base.y))
    ctx.addLine(to: CGPoint(x: tip.x - 6, y: tip.y))
    ctx.strokePath()
    ctx.restoreGState()
}
func tilted(at p: CGPoint, angle: CGFloat, _ draw: () -> Void) {
    ctx.saveGState()
    ctx.translateBy(x: p.x, y: p.y)
    ctx.rotate(by: angle)
    draw()
    ctx.restoreGState()
}
func mushroom(base: CGPoint, tip: CGPoint) {
    stalk(base, tip)
    tilted(at: tip, angle: atan2(base.x - tip.x, tip.y - base.y)) {
        let r: CGFloat = 72
        let dome = CGMutablePath()  // flat-bottomed dome
        dome.move(to: CGPoint(x: -r, y: 0))
        dome.addCurve(
            to: CGPoint(x: 0, y: r * 0.95), control1: CGPoint(x: -r, y: r * 0.62),
            control2: CGPoint(x: -r * 0.55, y: r * 0.95))
        dome.addCurve(
            to: CGPoint(x: r, y: 0), control1: CGPoint(x: r * 0.55, y: r * 0.95),
            control2: CGPoint(x: r, y: r * 0.62))
        dome.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 12, color: rgb(0x000000, 0.45))
        ctx.addPath(dome)
        ctx.setFillColor(rgb(0xA01124))
        ctx.fillPath()
        ctx.restoreGState()
        fillVertical(dome, top: rgb(0xFF6468), bottom: rgb(0xC61229))
        let rim = rounded(CGRect(x: -r - 4, y: -14, width: (r + 4) * 2, height: 20), 10)
        fillVertical(rim, top: rgb(0x2A2F37), bottom: rgb(0x111317))
    }
}
func patch(base: CGPoint, tip: CGPoint) {
    stalk(base, tip)
    tilted(at: tip, angle: atan2(base.x - tip.x, tip.y - base.y)) {
        let w: CGFloat = 118
        let h: CGFloat = 118
        let panel = rounded(CGRect(x: -w / 2, y: -18, width: w, height: h), 22)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 12, color: rgb(0x000000, 0.45))
        ctx.addPath(panel)
        ctx.setFillColor(rgb(0x15181D))
        ctx.fillPath()
        ctx.restoreGState()
        fillVertical(panel, top: rgb(0x3A404A), bottom: rgb(0x16191E))
        let face = rounded(CGRect(x: -w / 2 + 15, y: -3, width: w - 30, height: h - 30), 11)
        fillVertical(face, top: rgb(0xFF6468), bottom: rgb(0xC61229))
    }
}
mushroom(base: CGPoint(x: 334, y: 640), tip: CGPoint(x: 262, y: 790))
patch(base: CGPoint(x: 690, y: 640), tip: CGPoint(x: 740, y: 766))

// Stand
let neck = rounded(CGRect(x: 482, y: 168, width: 60, height: 70), 10)
fillVertical(neck, top: rgb(0x2A2F37), bottom: rgb(0x15181D))
let foot = rounded(CGRect(x: 362, y: 150, width: 300, height: 34), 17)
fillVertical(foot, top: rgb(0x3A404A), bottom: rgb(0x181B21))

// Monitor body
let bodyRect = CGRect(x: 170, y: 222, width: 684, height: 448)
let body = rounded(bodyRect, 58)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0x000000, 0.5))
ctx.addPath(body)
ctx.setFillColor(rgb(0x23272E))
ctx.fillPath()
ctx.restoreGState()
fillVertical(body, top: rgb(0x454B55), bottom: rgb(0x1C1F25))
ctx.saveGState()  // top-edge highlight
ctx.addPath(rounded(bodyRect.insetBy(dx: 2, dy: 2), 56))
ctx.setLineWidth(3)
ctx.setStrokeColor(rgb(0xFFFFFF, 0.12))
ctx.strokePath()
ctx.restoreGState()

// Screen
let screenRect = CGRect(x: 204, y: 262, width: 616, height: 374)
let screen = rounded(screenRect, 24)
ctx.saveGState()
ctx.addPath(screen)
ctx.clip()
let c = CGPoint(x: screenRect.midX, y: screenRect.midY - 10)
ctx.translateBy(x: c.x, y: c.y)
ctx.rotate(by: -0.2)  // banked horizon
ctx.drawLinearGradient(
    gradient([rgb(0x1E5BB8), rgb(0x4C9BE8), rgb(0xFFC48A)], [0, 0.62, 1]),
    start: CGPoint(x: 0, y: 420), end: CGPoint(x: 0, y: 0), options: [.drawsAfterEndLocation])
ctx.clip(to: CGRect(x: -800, y: -800, width: 1600, height: 800))
ctx.drawLinearGradient(
    gradient([rgb(0x3F8F4A), rgb(0x1C4A26)]),
    start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: -300), options: [.drawsAfterEndLocation])
ctx.restoreGState()

// OSD overlay
ctx.saveGState()
ctx.addPath(screen)
ctx.clip()
ctx.setShadow(offset: .zero, blur: 6, color: rgb(0x000000, 0.55))
ctx.setStrokeColor(rgb(0xFFFFFF))
ctx.setLineWidth(9)
ctx.setLineCap(.round)
for (a, b) in [
    (CGPoint(x: c.x - 92, y: c.y), CGPoint(x: c.x - 34, y: c.y)),
    (CGPoint(x: c.x + 34, y: c.y), CGPoint(x: c.x + 92, y: c.y)),
    (CGPoint(x: c.x, y: c.y + 34), CGPoint(x: c.x, y: c.y + 62)),
] {
    ctx.move(to: a)
    ctx.addLine(to: b)
}
ctx.strokePath()
ctx.setFillColor(rgb(0xFFFFFF))
ctx.fillEllipse(in: CGRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18))
// REC dot (top-left)
ctx.setFillColor(rgb(0xEF4444))
ctx.fillEllipse(in: CGRect(x: 236, y: 584, width: 26, height: 26))
// Signal bars (top-right)
ctx.setFillColor(rgb(0xFFFFFF))
for i in 0..<4 {
    let h = CGFloat(12 + i * 10)
    ctx.addPath(rounded(CGRect(x: 718 + CGFloat(i) * 18, y: 584, width: 11, height: h), 3))
}
ctx.fillPath()
// Battery (bottom-left)
ctx.setStrokeColor(rgb(0xFFFFFF))
ctx.setLineWidth(5)
ctx.addPath(rounded(CGRect(x: 236, y: 290, width: 76, height: 32), 6))
ctx.strokePath()
ctx.setFillColor(rgb(0xFFFFFF))
ctx.fill(CGRect(x: 312, y: 299, width: 7, height: 14))
ctx.setFillColor(rgb(0x4ADE80))
ctx.addPath(rounded(CGRect(x: 243, y: 297, width: 50, height: 18), 3))
ctx.fillPath()
ctx.restoreGState()

// Glass sheen + screen inner edge
ctx.saveGState()
ctx.addPath(screen)
ctx.clip()
let sheen = CGMutablePath()
sheen.move(to: CGPoint(x: screenRect.minX, y: screenRect.maxY))
sheen.addLine(to: CGPoint(x: screenRect.minX + 360, y: screenRect.maxY))
sheen.addLine(to: CGPoint(x: screenRect.minX + 120, y: screenRect.minY))
sheen.addLine(to: CGPoint(x: screenRect.minX, y: screenRect.minY))
ctx.addPath(sheen)
ctx.clip()
ctx.drawLinearGradient(
    gradient([rgb(0xFFFFFF, 0.16), rgb(0xFFFFFF, 0.02)]),
    start: CGPoint(x: screenRect.minX, y: screenRect.maxY),
    end: CGPoint(x: screenRect.minX + 300, y: screenRect.minY), options: [])
ctx.restoreGState()
ctx.addPath(screen)
ctx.setLineWidth(4)
ctx.setStrokeColor(rgb(0x000000, 0.6))
ctx.strokePath()

// Power LED on bezel
ctx.setShadow(offset: .zero, blur: 8, color: rgb(0x4ADE80, 0.9))
ctx.setFillColor(rgb(0x4ADE80))
ctx.fillEllipse(in: CGRect(x: 796, y: 235, width: 14, height: 14))

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("Wrote \(out)")

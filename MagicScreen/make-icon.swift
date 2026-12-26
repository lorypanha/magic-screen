// Draws the icon, in the style of Magic Dial and Magic Ring (MouseRing/make-icon.swift):  swift make-icon.swift <folder ending in .iconset> <iPad icon.png> [Android drawable folder]
import AppKit

let out = CommandLine.arguments[1], pad = CommandLine.arguments[2]
let android = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : nil          // Android wants the plate and what stands on it apart
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func hex(_ v: Int, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: rgb, components: [CGFloat(v >> 16 & 255) / 255, CGFloat(v >> 8 & 255) / 255, CGFloat(v & 255) / 255, a])! }

/// On a 1024-point canvas. The Mac's plate is 824 wide, as macOS wants; the iPad rounds the corners itself, so there the plate fills everything.
enum Part { case all, plate, things }
func draw(_ c: CGContext, full: Bool, part: Part = .all) {
    if full { c.translateBy(x: 512, y: 512); c.scaleBy(x: 1024 / 824, y: 1024 / 824); c.translateBy(x: -512, y: -512) }
    let box = CGRect(x: 100, y: 100, width: 824, height: 824), r: CGFloat = full ? 0 : 186
    let plate = CGPath(roundedRect: box, cornerWidth: r, cornerHeight: r, transform: nil)
    func round(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath { CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil) }
    func fill(_ p: CGPath, _ top: CGColor, _ bottom: CGColor) {
        let b = p.boundingBox; c.saveGState(); c.addPath(p); c.clip()
        c.drawLinearGradient(CGGradient(colorsSpace: rgb, colors: [top, bottom] as CFArray, locations: nil)!, start: CGPoint(x: 512, y: b.maxY), end: CGPoint(x: 512, y: b.minY), options: []); c.restoreGState()
    }
    func shadow(_ p: CGPath, _ dy: CGFloat, _ blur: CGFloat, _ col: CGColor, _ under: CGColor) {
        c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: dy), blur: blur, color: col); c.addPath(p); c.setFillColor(under); c.fillPath(); c.restoreGState()
    }
    if !full { shadow(plate, -12, 28, hex(0, 0.3), hex(0xD5DCE9)) }
    c.saveGState(); c.addPath(plate); c.clip()
    if part != .things { fill(plate, hex(0xF7F9FD), hex(0xB3BED3)) }
    if part == .plate { c.restoreGState(); return }
    // The Mac's screen, on its stand.
    let foot = round(292, 262, 236, 34, 17), neck = round(366, 280, 88, 110, 0)
    fill(neck, hex(0x59606F), hex(0x7C8598)); shadow(foot, -8, 18, hex(0x1B2A4D, 0.35), hex(0x59606F)); fill(foot, hex(0x8B94A6), hex(0x59606F))
    let mac = round(172, 372, 500, 356, 46)
    shadow(mac, -16, 40, hex(0x1B2A4D, 0.45), hex(0x14171E)); fill(mac, hex(0x343A47), hex(0x0D0F14))
    fill(round(198, 398, 448, 304, 24), hex(0x2B303B), hex(0x14171E))
    // The iPad in front, carrying the light.
    let body = round(520, 236, 332, 440, 58)
    shadow(body, -22, 50, hex(0x0A1B4D, 0.6), hex(0xFFFFFF)); fill(body, hex(0xFFFFFF), hex(0xD5E0FA))
    let screen = round(550, 266, 272, 380, 32)
    shadow(screen, 0, 40, hex(0x2F6BFF, 0.75), hex(0x2F6BFF)); fill(screen, hex(0x5C95FF), hex(0x1740D6))
    c.restoreGState()
    guard !full else { return }
    // A thin light edge along the top.
    c.saveGState(); c.addPath(plate); c.clip(); c.addPath(plate); c.setLineWidth(6); c.replacePathWithStrokedPath(); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: rgb, colors: [hex(0xFFFFFF, 0.9), hex(0xFFFFFF, 0)] as CFArray, locations: nil)!, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 420), options: []); c.restoreGState()
}

func save(_ n: Int, _ f: String, full: Bool) {
    // The iPad's icon may not have see-through parts.
    let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: rgb, bitmapInfo: (full ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue)!
    c.interpolationQuality = .high; c.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024); draw(c, full: full)
    try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: f))
}
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] { for x in [1, 2] { save(pt * x, "\(out)/icon_\(pt)x\(pt)\(x == 2 ? "@2x" : "").png", full: false) } }
save(1024, pad, full: true)

if let android {
    for part in [Part.plate, .things] {
        let n = 432, c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .high; c.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
        // Android cuts the edges off in any shape it likes, so everything important stays in the middle.
        if part == .things { c.translateBy(x: 512, y: 512); c.scaleBy(x: 0.6, y: 0.6); c.translateBy(x: -512, y: -494) }
        draw(c, full: true, part: part)
        try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(android)/\(part == .plate ? "icon_back" : "icon_front").png"))
    }
}

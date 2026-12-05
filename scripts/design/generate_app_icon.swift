
import Foundation
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: generate_app_icon.swift <output-directory>\n".utf8))
    exit(2)
}
let here = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try! FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func hex(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
            blue: CGFloat(v & 0xff) / 255, alpha: a)
}

func hexString(_ v: UInt32) -> String { String(format: "#%06X", v) }

func mix(_ a: UInt32, _ b: UInt32, _ f: CGFloat) -> UInt32 {
    var out: UInt32 = 0
    for s in [16, 8, 0] {
        let x = CGFloat((a >> UInt32(s)) & 0xff), y = CGFloat((b >> UInt32(s)) & 0xff)
        out |= UInt32((x + (y - x) * f).rounded()) << UInt32(s)
    }
    return out
}


let sMaj: CGFloat = 210, sMin: CGFloat = 84, theta: CGFloat = 36

struct Stop { var at: CGFloat; var color: UInt32; var alpha: CGFloat }

struct Terrace {
    var r: CGFloat
    var c: CGPoint
    var top: UInt32
    var bot: UInt32
    var rim: CGFloat
    var shadow: Bool
    var crest: [Stop]? = nil
    var rx: CGFloat { r * sMaj }
    var ry: CGFloat { r * sMin }

    var path: CGPath {
        var t = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: theta * .pi / 180)
        return CGPath(ellipseIn: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry), transform: &t)
    }
    var g0: CGPoint { CGPoint(x: c.x - 0.50 * rx, y: c.y + 0.65 * rx) }
    var g1: CGPoint { CGPoint(x: c.x + 0.50 * rx, y: c.y - 0.65 * rx) }
}

let crestAlpha: [(CGFloat, CGFloat, CGFloat)] = [
    (0.00, 0.000, 1.00), (0.30, 0.100, 0.88), (0.58, 0.410, 0.54), (0.82, 0.875, 0.20), (1.00, 1.000, 0.00),
]

func T(_ r: CGFloat, _ x: CGFloat, _ y: CGFloat, _ top: UInt32, _ bot: UInt32, rim: CGFloat, shadow: Bool,
       radial: Bool = false) -> Terrace {
    var t = Terrace(r: r, c: CGPoint(x: x, y: y), top: top, bot: bot, rim: rim, shadow: shadow)
    if radial { t.crest = crestAlpha.map { Stop(at: $0.0, color: mix(top, bot, $0.1), alpha: $0.2) } }
    return t
}

let full: [Terrace] = {
    var s1 = T(0.64, -39, +33, 0xFFFFFF, 0x6AE0FF, rim: 0, shadow: false, radial: true)
    s1.crest = [Stop(at: 0.00, color: 0xFFFFFF, alpha: 1.00), Stop(at: 0.30, color: 0xF0FCFF, alpha: 0.88),
                Stop(at: 0.58, color: 0xC2F2FF, alpha: 0.54), Stop(at: 0.82, color: 0x7CE4FF, alpha: 0.20),
                Stop(at: 1.00, color: 0x6AE0FF, alpha: 0.00)]
    return [
        T(2.14,  +2, -24, 0x3B6FA3, 0x26486D, rim: 0.36, shadow: false),
        T(1.60, -16,  +2, 0x299BE3, 0x176499, rim: 0.42, shadow: true),
        T(1.10, -33, +26, 0x6AE0FF, 0x22ACE8, rim: 0.55, shadow: true),
        s1,
    ]
}()

let small32: [Terrace] = [
    T(2.14,  +2, -24, 0x457CB3, 0x27496B, rim: 0, shadow: false),
    T(1.60, -16,  +2, 0x2FA2EB, 0x1A6CA3, rim: 0, shadow: true),
    T(1.10, -33, +26, 0x6EE2FF, 0x24B0EC, rim: 0, shadow: true),
    T(0.68, -39, +33, 0xFFFFFF, 0x6EE2FF, rim: 0, shadow: false, radial: true),
]

let small16: [Terrace] = [
    T(2.16,  +2, -18, 0x4A84BD, 0x2B5075, rim: 0, shadow: false),
    T(1.34, -22, +14, 0x68DFFF, 0x22ACE8, rim: 0, shadow: true),
    T(0.72, -30, +24, 0xFFFFFF, 0x68DFFF, rim: 0, shadow: false, radial: true),
]

func terraces(forArtPx px: CGFloat) -> [Terrace] {
    px < 22 ? small16 : (px < 40 ? small32 : full)
}


func deviceScale(_ ctx: CGContext) -> CGFloat { abs(ctx.userSpaceToDeviceSpaceTransform.a) }

func linear(_ ctx: CGContext, _ a: UInt32, _ aa: CGFloat, _ b: UInt32, _ ba: CGFloat, _ p0: CGPoint, _ p1: CGPoint,
            extend: Bool = true) {
    let g = CGGradient(colorsSpace: srgb, colors: [hex(a, aa), hex(b, ba)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: p0, end: p1, options: extend ? [.drawsBeforeStartLocation, .drawsAfterEndLocation] : [])
}

var shadowOffset = CGSize(width: 7, height: -12)
var shadowBlur: CGFloat = 30
var shadowAlpha: CGFloat = 0.32
let shadowColor: UInt32 = 0x040B14
var rimWidth: CGFloat = 5.0

func drawCrest(_ ctx: CGContext, _ t: Terrace, _ stops: [Stop]) {
    let g = CGGradient(colorsSpace: srgb, colors: stops.map { hex($0.color, $0.alpha) } as CFArray,
                       locations: stops.map(\.at))!
    ctx.saveGState()
    ctx.translateBy(x: t.c.x, y: t.c.y)
    ctx.rotate(by: theta * .pi / 180)
    ctx.scaleBy(x: t.rx, y: t.ry)
    ctx.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
    ctx.restoreGState()
}

func drawTerrace(_ ctx: CGContext, _ t: Terrace, px: CGFloat) {
    if let stops = t.crest { drawCrest(ctx, t, stops); return }
    let k = deviceScale(ctx)
    let path = t.path
    if t.shadow {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: shadowOffset.width * k, height: shadowOffset.height * k),
                      blur: shadowBlur * k, color: hex(shadowColor, shadowAlpha))
        ctx.addPath(path); ctx.setFillColor(hex(t.bot)); ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    linear(ctx, t.top, 1, t.bot, 1, t.g0, t.g1)
    if t.rim > 0 && px >= 48 {
        ctx.addPath(path); ctx.setLineWidth(rimWidth); ctx.replacePathWithStrokedPath(); ctx.clip()
        let p0 = CGPoint(x: t.c.x - 0.40 * t.rx, y: t.c.y + 0.60 * t.rx)
        let p1 = CGPoint(x: t.c.x + 0.20 * t.rx, y: t.c.y - 0.20 * t.rx)
        linear(ctx, 0xFFFFFF, t.rim, 0xFFFFFF, 0, p0, p1, extend: false)
    }
    ctx.restoreGState()
}

func drawMark(_ ctx: CGContext, px: CGFloat) {
    for t in terraces(forArtPx: px) { drawTerrace(ctx, t, px: px) }
}

func squirclePath(_ rect: CGRect) -> CGPath {
    RoundedRectangle(cornerRadius: rect.width * 185.4 / 824, style: .continuous).path(in: rect).cgPath
}

func drawBackground(_ ctx: CGContext, rim: Bool) {
    linear(ctx, 0x161B22, 1, 0x0C0F14, 1, CGPoint(x: 0, y: 512), CGPoint(x: 0, y: -512))
    guard rim else { return }
    let p = squirclePath(CGRect(x: -512, y: -512, width: 1024, height: 1024))
    ctx.saveGState()
    ctx.addPath(p); ctx.clip()
    ctx.addPath(p); ctx.setLineWidth(6); ctx.replacePathWithStrokedPath(); ctx.clip()
    linear(ctx, 0xFFFFFF, 0.18, 0xFFFFFF, 0, CGPoint(x: 0, y: 512), CGPoint(x: 0, y: 0), extend: false)
    ctx.restoreGState()
}


func makeContext(_ n: Int) -> CGContext {
    let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 16, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
    ctx.setShouldAntialias(true); ctx.interpolationQuality = .high
    return ctx
}

func place(_ ctx: CGContext, _ rect: CGRect, _ body: (CGContext) -> Void) {
    ctx.saveGState()
    ctx.translateBy(x: rect.midX, y: rect.midY)
    ctx.scaleBy(x: rect.width / 1024, y: rect.height / 1024)
    body(ctx)
    ctx.restoreGState()
}

func downsample(_ src: CGContext, to n: Int) -> CGImage {
    let f = src.width / n
    precondition(f * n == src.width)
    let dst = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = src.data!.assumingMemoryBound(to: UInt16.self), d = dst.data!.assumingMemoryBound(to: UInt8.self)
    let sb = src.bytesPerRow / 2, db = dst.bytesPerRow
    let dither = n >= 128
    for j in 0..<n { for i in 0..<n {
        var acc = [Int](repeating: 0, count: 4)
        for y in (j * f)..<((j + 1) * f) { for x in (i * f)..<((i + 1) * f) {
            let o = y * sb + x * 4
            for c in 0..<4 { acc[c] += Int(s[o + c]) }
        } }
        var h = UInt32(truncatingIfNeeded: j &* n &+ i) &+ 0x9e3779b9
        h ^= h >> 16; h = h &* 0x85ebca6b; h ^= h >> 13; h = h &* 0xc2b2ae35; h ^= h >> 16
        let u = dither ? Double(h & 0xffff) / 65536 : 0.5
        let a = (Double(acc[3]) / Double(f * f) / 65535 * 255).rounded()
        d[j * db + i * 4 + 3] = UInt8(a)
        for c in 0..<3 {
            let v = Double(acc[c]) / Double(f * f) / 65535 * 255
            d[j * db + i * 4 + c] = UInt8(min((v + u).rounded(.down), a))
        }
    } }
    return dst.makeImage()!
}

func savePNG(_ img: CGImage, _ name: String) {
    let d = CGImageDestinationCreateWithURL(here.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
}

func renderFull(_ n: Int) -> CGImage {
    let ss = 2, big = n * ss, ctx = makeContext(big)
    place(ctx, CGRect(x: 0, y: 0, width: big, height: big)) { c in
        drawBackground(c, rim: false); drawMark(c, px: CGFloat(n))
    }
    return downsample(ctx, to: n)
}

func bodyRect(_ n: Int) -> CGRect {
    switch n {
    case 16: return CGRect(x: 2, y: 2, width: 12, height: 12)
    case 32: return CGRect(x: 3, y: 3, width: 26, height: 26)
    case 64: return CGRect(x: 6, y: 6, width: 52, height: 52)
    default:
        let s = CGFloat(n) / 1024
        return CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    }
}

func renderMasked(_ n: Int, mark: Bool = true) -> CGImage {
    let ss = n <= 64 ? 16 : (n <= 256 ? 4 : 2)
    let big = n * ss, ctx = makeContext(big)
    let s = CGFloat(ss), u = CGFloat(big) / 1024
    let b = bodyRect(n)
    let body = CGRect(x: b.minX * s, y: b.minY * s, width: b.width * s, height: b.height * s)
    let path = squirclePath(body)
    let blur = max(24 * u, 1.4 * s), alpha: CGFloat = n <= 32 ? 0.12 : (n <= 64 ? 0.32 : 0.42)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -max(10 * u, 0.35 * s)), blur: blur, color: hex(0x000000, alpha))
    ctx.addPath(path); ctx.setFillColor(hex(0x000000)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    place(ctx, body) { c in drawBackground(c, rim: true); if mark { drawMark(c, px: b.width) } }
    ctx.restoreGState()
    return downsample(ctx, to: n)
}


func svgLayer(_ t: Terrace) -> Data {
    let f3 = { (v: CGFloat) in String(format: "%.3f", v) }
    precondition(t.crest == nil, "the crest ships as a PNG layer")
    func sv(_ p: CGPoint) -> String { String(format: "%.3f %.3f", 512 + p.x, 512 - p.y) }
    let a = theta * .pi / 180
    let u = CGPoint(x: cos(a), y: sin(a)), v = CGPoint(x: -sin(a), y: cos(a))
    func at(_ du: CGFloat, _ dv: CGFloat) -> CGPoint {
        CGPoint(x: t.c.x + u.x * du + v.x * dv, y: t.c.y + u.y * du + v.y * dv)
    }
    let pts = [at(t.rx, 0), at(0, t.ry), at(-t.rx, 0), at(0, -t.ry)]
    let arc = String(format: "A %.3f %.3f %.1f 0 0", t.rx, t.ry, -theta)
    var d = "M \(sv(pts[0]))"
    for i in 1...4 { d += " \(arc) \(sv(pts[i % 4]))" }
    d += " Z"
    return """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
      <defs>
        <linearGradient id="g" gradientUnits="userSpaceOnUse" x1="\(f3(512 + t.g0.x))" y1="\(f3(512 - t.g0.y))" x2="\(f3(512 + t.g1.x))" y2="\(f3(512 - t.g1.y))">
          <stop offset="0" stop-color="\(hexString(t.top))"/>
          <stop offset="1" stop-color="\(hexString(t.bot))"/>
        </linearGradient>
      </defs>
      <path d="\(d)" fill="url(#g)"/>
    </svg>

    """.data(using: .utf8)!
}

func srgbString(_ v: UInt32) -> String {
    String(format: "srgb:%.5f,%.5f,%.5f,1.00000", Double((v >> 16) & 0xff) / 255, Double((v >> 8) & 0xff) / 255, Double(v & 0xff) / 255)
}

var iconFill: UInt32 = 0x101318

let tintedGrey: [String: Double] = ["s1": 1.0, "s2": 0.90, "s3": 0.78, "s4": 0.66]

func layer(_ name: String, glass: Bool, ext: String = "svg") -> String {
    let g = String(format: "%.5f", tintedGrey[name]!)
    return """
    {
              "name" : "\(name)", "image-name" : "\(name).\(ext)", "glass" : \(glass),
              "fill-specializations" : [
                { "appearance" : "tinted", "value" : { "solid" : "srgb:\(g),\(g),\(g),1.00000" } }
              ]
            }
    """
}

func group(_ name: String, _ layers: [String], specular: Bool, shadow: Double?) -> String {
    let sh = shadow.map { "{ \"kind\" : \"neutral\", \"opacity\" : \($0) }" } ?? "{ \"kind\" : \"none\", \"opacity\" : 0 }"
    return """
    {
          "name" : "\(name)",
          "layers" : [
            \(layers.joined(separator: ",\n        "))
          ],
          "lighting" : "individual",
          "shadow" : \(sh),
          "specular" : \(specular),
          "translucency" : { "enabled" : false, "value" : 0.5 }
        }
    """
}

func writeIconBundle() {
    let fm = FileManager.default
    let dir = here.appendingPathComponent("EasySplat.icon")
    try? fm.removeItem(at: dir)
    try! fm.createDirectory(at: dir.appendingPathComponent("Assets"), withIntermediateDirectories: true)
    for (i, t) in full.enumerated() where t.crest == nil {
        try! svgLayer(t).write(to: dir.appendingPathComponent("Assets/s\(4 - i).svg"))
    }
    let ctx = makeContext(2048)
    place(ctx, CGRect(x: 0, y: 0, width: 2048, height: 2048)) { c in drawTerrace(c, full[3], px: 1024) }
    let png = CGImageDestinationCreateWithURL(dir.appendingPathComponent("Assets/s1.png") as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(png, downsample(ctx, to: 1024), nil); CGImageDestinationFinalize(png)
    let json = """
    {
      "fill" : { "solid" : "\(srgbString(iconFill))" },
      "groups" : [
        \(group("Crest", [layer("s1", glass: false, ext: "png")], specular: false, shadow: nil)),
        \(group("Core", [layer("s2", glass: true)], specular: true, shadow: 0.35)),
        \(group("Field", [layer("s3", glass: false), layer("s4", glass: false)], specular: true, shadow: 0.35))
      ],
      "supported-platforms" : { "squares" : [ "macOS" ] }
    }

    """
    try! json.data(using: .utf8)!.write(to: dir.appendingPathComponent("icon.json"))
}


savePNG(renderFull(1024), "icon-1024.png")
savePNG(renderMasked(1024), "icon-1024-masked.png")
for n in [512, 256, 128, 64, 32, 16] { savePNG(renderMasked(n), "icon-\(n).png") }
writeIconBundle()

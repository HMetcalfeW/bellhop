#!/usr/bin/env swift
// Renders Bellhop's app icon and packs it into Resources/AppIcon.icns (+ docs/icon-preview.png).
//   swift scripts/make-icon.swift
//
// Kyoto dusk gradient + digits texture (the "needs you" palette), a black notch hanging
// from the top edge, a row of three tiny state tiles (working / needs you / your turn)
// and one orange pulse dot. The rule is by pixel size, not by iconset name: up to 64 px drops
// the digits, tiles and halo (so 32@2x is clean too); up to 32 px (16, 16@2x, 32) also enlarges the
// notch and dot. Either way only gradient, notch and orange dot remain. 128 px and up are the full design.

import AppKit
import CoreGraphics

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func gradient(_ hex: [UInt32]) -> CGGradient {
    let n = CGFloat(hex.count - 1)
    return CGGradient(colorsSpace: space, colors: hex.map { rgb($0) } as CFArray,
                      locations: hex.indices.map { CGFloat($0) / n })!
}
let kyoto = gradient([0x0A1633, 0x1E3D6E, 0x8294A8, 0xEBAE7E, 0xE66C27])
let indigo = gradient([0x23284F, 0x403D6E, 0x826B97, 0xDBA29E, 0xF4C99E])
let moon = gradient([0x3A404E, 0xA19D98, 0xE2D8C7, 0x747B83, 0x232836])
let orange = rgb(0xF08A4B)

// Superellipse approximating the macOS continuous-corner squircle.
func squircle(_ r: CGRect, n: Double = 5) -> CGPath {
    let p = CGMutablePath()
    let steps = 360
    for i in 0...steps {
        let t = Double(i) / Double(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = r.midX + r.width / 2 * CGFloat(c.sign == .minus ? -pow(-c, 2 / n) : pow(c, 2 / n))
        let y = r.midY + r.height / 2 * CGFloat(s.sign == .minus ? -pow(-s, 2 / n) : pow(s, 2 / n))
        i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
    }
    p.closeSubpath()
    return p
}

func hash(_ a: Int, _ b: Int) -> Int {
    var x = UInt64(truncatingIfNeeded: a &* 73_856_093) ^ UInt64(truncatingIfNeeded: b &* 19_349_663)
    x ^= x >> 33; x &*= 0xFF51_AFD7_ED55_8CCD; x ^= x >> 33
    return Int(x % 9973)
}

/// Draws the icon on a 1024-unit, y-down canvas scaled to `px` pixels.
func render(_ px: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(px) / 1024
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: k, y: -k)
    ctx.interpolationQuality = .high

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(body)
    let tiny = px <= 32
    let small = px <= 64

    // Drop shadow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 24, color: rgb(0x000000, 0.45))
    ctx.addPath(shape); ctx.setFillColor(rgb(0x0A1633)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()

    // Kyoto dusk gradient, top (night) to bottom (ember).
    ctx.drawLinearGradient(kyoto, start: CGPoint(x: 0, y: body.minY), end: CGPoint(x: 0, y: body.maxY), options: [])

    // Digits texture, fading in toward the bottom like the app's.
    if !small {
        let cell: CGFloat = px >= 512 ? 30 : 40
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        let font = NSFont.monospacedSystemFont(ofSize: cell * 0.86, weight: .medium)
        let cols = Int(ceil(body.width / cell)), rows = Int(ceil(body.height / cell))
        for r in 0..<rows {
            let a = 0.07 + 0.5 * CGFloat(r) / CGFloat(rows - 1)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(a)]
            for c in 0..<cols {
                let s = NSAttributedString(string: String(hash(c, r) % 10), attributes: attrs)
                let sz = s.size()
                s.draw(at: CGPoint(x: body.minX + (CGFloat(c) + 0.5) * cell - sz.width / 2,
                                   y: body.minY + (CGFloat(r) + 0.5) * cell - sz.height / 2))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    // Notch: black, flush with the top edge, rounded at the bottom.
    let nw: CGFloat = tiny ? 520 : 480, nh: CGFloat = tiny ? 190 : 156
    let notch = CGRect(x: 512 - nw / 2, y: body.minY - 2, width: nw, height: nh + 2)
    let nr: CGFloat = tiny ? 84 : 62
    let np = CGMutablePath()
    np.move(to: CGPoint(x: notch.minX, y: notch.minY))
    np.addLine(to: CGPoint(x: notch.minX, y: notch.maxY - nr))
    np.addArc(tangent1End: CGPoint(x: notch.minX, y: notch.maxY), tangent2End: CGPoint(x: notch.minX + nr, y: notch.maxY), radius: nr)
    np.addLine(to: CGPoint(x: notch.maxX - nr, y: notch.maxY))
    np.addArc(tangent1End: CGPoint(x: notch.maxX, y: notch.maxY), tangent2End: CGPoint(x: notch.maxX, y: notch.maxY - nr), radius: nr)
    np.addLine(to: CGPoint(x: notch.maxX, y: notch.minY))
    np.closeSubpath()
    ctx.setFillColor(rgb(0x000000)); ctx.addPath(np); ctx.fillPath()

    let cy = body.minY + nh / 2

    // Three state tiles (working / needs you / your turn), like the collapsed wing.
    if !small {
        let tw: CGFloat = 46, th: CGFloat = 60, gap: CGFloat = 12
        let x0 = notch.minX + 52
        for (i, g) in [indigo, kyoto, moon].enumerated() {
            let r = CGRect(x: x0 + CGFloat(i) * (tw + gap), y: cy - th / 2, width: tw, height: th)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: 12, cornerHeight: 12, transform: nil)); ctx.clip()
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.maxY), options: [])
            ctx.restoreGState()
        }
    }

    // The pulse dot, with a soft halo ring.
    let dr: CGFloat = tiny ? 58 : 26
    let dc = CGPoint(x: notch.maxX - (tiny ? 150 : 84), y: cy)
    if !small {
        ctx.setFillColor(rgb(0xF08A4B, 0.22))
        ctx.fillEllipse(in: CGRect(x: dc.x - dr * 1.75, y: dc.y - dr * 1.75, width: dr * 3.5, height: dr * 3.5))
    }
    ctx.setFillColor(orange)
    ctx.fillEllipse(in: CGRect(x: dc.x - dr, y: dc.y - dr, width: dr * 2, height: dr * 2))

    // Hairline rim light for definition on dark backgrounds.
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape); ctx.setStrokeColor(rgb(0xFFFFFF, 0.14)); ctx.setLineWidth(2.5); ctx.strokePath()
    ctx.restoreGState()
    return ctx.makeImage()!
}

func png(_ img: CGImage, to url: URL) {
    let rep = NSBitmapImageRep(cgImage: img)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

// MARK: iconset -> icns

let fm = FileManager.default
let tmp = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
let set = tmp.appendingPathComponent("Bellhop-\(getpid()).iconset")
try? fm.removeItem(at: set)
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
var cache: [Int: CGImage] = [:]
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let img = cache[px] ?? render(px)
        cache[px] = img
        png(img, to: set.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
    }
}
let out = root.appendingPathComponent("Resources/AppIcon.icns")
try! fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
try? fm.removeItem(at: set)
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote \(out.path)")

// MARK: preview sheet (true pixel size top right, magnified below)

let W = 1700, H = 1180
let sheet = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func place(_ img: CGImage, _ x: Int, _ yTop: Int, scale: Int = 1, pixelated: Bool = false) {
    sheet.interpolationQuality = pixelated ? .none : .high
    sheet.draw(img, in: CGRect(x: x, y: H - yTop - img.height * scale, width: img.width * scale, height: img.height * scale))
}
func panel(_ x: Int, _ w: Int, _ light: Bool) {
    sheet.setFillColor(light ? rgb(0xECE8E1) : rgb(0x16181F))
    sheet.fill(CGRect(x: x, y: 0, width: w, height: H))
}
panel(0, 1100, false); panel(1100, 600, true)
place(render(1024), 38, 38)
place(render(128), 1130, 60)
place(render(32), 1300, 60)
place(render(16), 1370, 60)
place(render(128), 1130, 260, scale: 3, pixelated: true)
place(render(32), 1130, 680, scale: 8, pixelated: true)
place(render(16), 1130 + 290, 680, scale: 8, pixelated: true)
let rep = NSBitmapImageRep(cgImage: sheet.makeImage()!)
let prev = root.appendingPathComponent("docs/icon-preview.png")
try! rep.representation(using: .png, properties: [:])!.write(to: prev)
print("wrote \(prev.path)")

import CoreGraphics
import SwiftUI

// Colour follows meaning, and a texture carries it even where colour alone wouldn't:
//
//   needs you  Kyoto amber · digits      (a flickering counter)
//   your turn  Jade        · film grain  (still, quiet)
//   working    Blue hour   · hatching    (drifting diagonal lines)
//   error      Ember       · cross-hatch (static; distinct from working without colour)
//   ready      Graphite    · flow lines  (static)
//
// Palettes after Damir Sokolovsky's "textured gradients" set, five stops each, deep to luminous.

extension Color {
    init(hex: String) {
        let v = UInt64(hex, radix: 16) ?? 0
        self.init(
            .sRGB,
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255,
            opacity: 1
        )
    }
}

enum Texture {
    case hatching, crossHatch, flowLines, filmGrain, digits

    var name: String {
        switch self {
        case .hatching: "hatching"
        case .crossHatch: "cross-hatch"
        case .flowLines: "flow lines"
        case .filmGrain: "film grain"
        case .digits: "digits"
        }
    }
}

struct Swatch {
    let name: String
    let hex: [String]
    let colors: [Color]
    let texture: Texture

    init(_ name: String, _ hex: [String], _ texture: Texture) {
        self.name = name
        self.hex = hex
        self.colors = hex.map(Color.init(hex:))
        self.texture = texture
    }
}

enum Theme {
    static let blueHour = Swatch("Blue hour", ["0A1A33", "103D73", "1F6FB8", "46A6E0", "A8E0F2"], .hatching)
    static let kyotoAmber = Swatch("Kyoto amber", ["1C1006", "5C2C0A", "C2561A", "F08A2B", "F7C47E"], .digits)
    static let jade = Swatch("Jade", ["0A1F19", "124536", "2C7D5A", "67C08C", "CDEFD2"], .filmGrain)
    static let ember = Swatch("Ember", ["1A0B0D", "4A1418", "8E2A2E", "D2564A", "F2A285"], .crossHatch)
    static let graphite = Swatch("Graphite", ["141619", "2A2E34", "4A5059", "7C838D", "B9BEC5"], .flowLines)

    static let skyHex = "5CB8F2"       // working
    static let amberHex = "F5A23A"     // needs you
    static let mintHex = "7ED9A2"      // your turn
    static let redHex = "E5484D"       // error: darker than amber, so it separates without hue
    static let graphiteTintHex = "8C939D"  // ready

    static let sky = Color(hex: skyHex)
    static let amber = Color(hex: amberHex)
    static let mint = Color(hex: mintHex)
    static let red = Color(hex: redHex)
    static let graphiteTint = Color(hex: graphiteTintHex)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Swatch {
    /// How strongly the texture shows on a 32 pt identity tile, behind an emoji.
    var markTextureStrength: Double {
        switch texture {
        case .hatching, .crossHatch: 0.6
        case .flowLines: 0.7
        case .filmGrain: 0.2
        case .digits: 0.4
        }
    }

    /// Glows over black, brightest first: horizon, peek, fuse.
    var glowStops: [Color] { colors.reversed() }
    /// A row's light: luminous, middle, deep.
    var washStops: [Color] { [colors[3], colors[2], colors[1]] }
    /// The identity tile: everything but the near-black base, so an emoji keeps contrast.
    var markStops: [Color] { Array(colors[1...4]) }

    var glowHex: [String] { Array(hex.reversed()) }
    var washHex: [String] { [hex[3], hex[2], hex[1]] }
}

extension Phase {
    var swatch: Swatch {
        switch self {
        case .working: Theme.blueHour
        case .attention: Theme.kyotoAmber
        case .yourTurn: Theme.jade
        case .idle: Theme.graphite
        case .error: Theme.ember
        }
    }

    var tint: Color {
        switch self {
        case .working: Theme.sky
        case .attention: Theme.amber
        case .yourTurn: Theme.mint
        case .idle: Theme.graphiteTint
        case .error: Theme.red
        }
    }

    var tintHex: String {
        switch self {
        case .working: Theme.skyHex
        case .attention: Theme.amberHex
        case .yourTurn: Theme.mintHex
        case .idle: Theme.graphiteTintHex
        case .error: Theme.redHex
        }
    }

    var legend: String {
        switch self {
        case .working: "working"
        case .attention: "needs you"
        case .yourTurn: "your turn"
        case .idle: "ready"
        case .error: "error"
        }
    }
}

// MARK: - Texture rendering

enum TextureRenderer {
    /// Texture only, scaled as a whole by `strength` (the textures set their own inner opacities).
    static func drawTexture(_ tex: Texture, in ctx: inout GraphicsContext, size: CGSize, t: Double, strength: Double) {
        var c = ctx
        c.opacity = strength
        c.drawLayer { layer in
            var l = layer
            drawTexture(tex, in: &l, size: size, t: t)
        }
    }

    /// Texture only, no gradient: for marks and surfaces that paint their own fill.
    static func drawTexture(_ tex: Texture, in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        switch tex {
        case .hatching: hatching(&ctx, size, t)
        case .crossHatch: crossHatch(&ctx, size)
        case .flowLines: flowLines(&ctx, size, t)
        case .filmGrain: filmGrain(&ctx, size)
        case .digits: digits(&ctx, size, t)
        }
    }

    static func hatching(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let period = min(11, max(3, min(size.width, size.height) / 5))
        let shift = CGFloat((t * 5).truncatingRemainder(dividingBy: Double(period)))
        var p = Path()
        var x = -size.height - period + shift
        while x < size.width + period {
            p.move(to: CGPoint(x: x, y: size.height))
            p.addLine(to: CGPoint(x: x + size.height, y: 0))
            x += period
        }
        ctx.stroke(p, with: .color(.white.opacity(0.34)), lineWidth: max(0.6, period * 0.2))
    }

    static func crossHatch(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let period = min(11, max(3.5, min(size.width, size.height) / 4.5))
        var p = Path()
        var x = -size.height - period
        while x < size.width + period {
            p.move(to: CGPoint(x: x, y: size.height))
            p.addLine(to: CGPoint(x: x + size.height, y: 0))
            p.move(to: CGPoint(x: x, y: 0))
            p.addLine(to: CGPoint(x: x + size.height, y: size.height))
            x += period
        }
        ctx.stroke(p, with: .color(.white.opacity(0.3)), lineWidth: max(0.6, period * 0.16))
    }

    static func flowLines(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let spacing = max(2.5, size.height / 11)
        var p = Path()
        var y = spacing * 0.5
        while y < size.height + spacing {
            var x: CGFloat = 0
            var first = true
            while x <= size.width + 1.5 {
                let wave = sin(Double(x) * 0.28 + Double(y) * 0.45 + t * 0.9)
                let pt = CGPoint(x: x, y: y + CGFloat(wave) * spacing * 0.32)
                if first { p.move(to: pt); first = false } else { p.addLine(to: pt) }
                x += 1.5
            }
            y += spacing
        }
        ctx.stroke(p, with: .color(.white.opacity(0.26)), lineWidth: 0.6)
    }

    static func filmGrain(_ ctx: inout GraphicsContext, _ size: CGSize, amount: Double = 0.6) {
        var c = ctx
        c.blendMode = .overlay
        c.opacity = amount
        let img = Image(decorative: Noise.image, scale: 2)
        let tile = CGFloat(Noise.size) / 2
        var y: CGFloat = 0
        while y < size.height {
            var x: CGFloat = 0
            while x < size.width {
                c.draw(img, in: CGRect(x: x, y: y, width: tile, height: tile))
                x += tile
            }
            y += tile
        }
    }

    static func digits(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        // Cells stay legible at small sizes (≥5 pt) instead of dissolving into mud.
        let cell = min(16, max(5, min(size.width, size.height) / 3.2))
        let cols = Int(ceil(size.width / cell))
        let rows = Int(ceil(size.height / cell))
        let font = Font.system(size: cell * 0.9, weight: .medium, design: .monospaced)
        let glyphs = (0...9).map { ctx.resolve(Text(String($0)).font(font).foregroundStyle(.white)) }
        for r in 0..<rows {
            var c = ctx
            c.opacity = 0.2 + 0.6 * Double(r) / Double(max(rows - 1, 1))
            for col in 0..<cols {
                let rate = 1.5 + Double(hash(col, r, 1) % 4)  // calmer flicker
                let d = hash(col, r, Int(t * rate)) % 10
                c.draw(glyphs[d], at: CGPoint(x: (CGFloat(col) + 0.5) * cell, y: (CGFloat(r) + 0.5) * cell))
            }
        }
    }

    static func hash(_ a: Int, _ b: Int, _ c: Int) -> Int {
        var x = UInt64(truncatingIfNeeded: a &* 73_856_093)
            ^ UInt64(truncatingIfNeeded: b &* 19_349_663)
            ^ UInt64(truncatingIfNeeded: c &* 83_492_791)
        x ^= x >> 33
        x &*= 0xFF51_AFD7_ED55_8CCD
        x ^= x >> 33
        return Int(x % 9973)
    }
}

enum Noise {
    static let size = 128
    static let image: CGImage = {
        var bytes = [UInt8](repeating: 0, count: size * size)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }()
}

// MARK: - Colour maths

/// The numbers behind the legibility and colour-blindness rules, so tests can assert them.
enum ColorMath {
    typealias RGB = (r: Double, g: Double, b: Double)  // sRGB, 0...1

    static func rgb(_ hex: String) -> RGB {
        let v = UInt64(hex, radix: 16) ?? 0
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
    }

    static func linear(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    static func gamma(_ c: Double) -> Double {
        c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
    }

    /// WCAG relative luminance.
    static func luminance(_ c: RGB) -> Double {
        0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
        (a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t)
    }

    static func scaled(_ c: RGB, _ k: Double) -> RGB { (c.r * k, c.g * k, c.b * k) }

    /// Deuteranopia, Machado et al. 2009 (severity 1), applied in linear RGB.
    static func deuteranopia(_ c: RGB) -> RGB {
        let r = linear(c.r), g = linear(c.g), b = linear(c.b)
        let out = (
            0.367322 * r + 0.860646 * g - 0.227968 * b,
            0.280085 * r + 0.672501 * g + 0.047413 * b,
            -0.011820 * r + 0.042940 * g + 0.968881 * b
        )
        func clamp(_ x: Double) -> Double { gamma(min(max(x, 0), 1)) }
        return (clamp(out.0), clamp(out.1), clamp(out.2))
    }

    /// CIE L*a*b* under D65.
    static func lab(_ c: RGB) -> (l: Double, a: Double, b: Double) {
        let r = linear(c.r), g = linear(c.g), b = linear(c.b)
        let x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047
        let y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b
        let z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        let fx = f(x), fy = f(y), fz = f(z)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// CIE76 colour difference.
    static func deltaE(_ p: RGB, _ q: RGB) -> Double {
        let a = lab(p), b = lab(q)
        return sqrt(pow(a.l - b.l, 2) + pow(a.a - b.a, 2) + pow(a.b - b.b, 2))
    }
}

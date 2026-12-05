import CoreGraphics
import SwiftUI

// Palettes after Damir Sokolovsky's "textured gradients" set: five stops each,
// and a texture that carries the meaning even when colour alone wouldn't.
//
//   working    Indigo hour  · hatching    (drifting diagonal lines)
//   needs you  Kyoto dusk   · digits      (flickering counter)
//   your turn  Moon haze    · film grain  (still, quiet)
//   ready      Cedar smoke  · flow lines  (slow swell)
//   error      Ember        · cross-hatch (static; distinct from working without colour)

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
    let colors: [Color]
    let texture: Texture

    init(_ name: String, _ hex: [String], _ texture: Texture) {
        self.name = name
        self.colors = hex.map(Color.init(hex:))
        self.texture = texture
    }
}

enum Theme {
    static let indigoHour = Swatch("Indigo hour", ["23284F", "403D6E", "826B97", "DBA29E", "F4C99E"], .hatching)
    static let kyotoDusk = Swatch("Kyoto dusk", ["0A1633", "1E3D6E", "8294A8", "EBAE7E", "E66C27"], .digits)
    static let moonHaze = Swatch("Moon haze", ["3A404E", "A19D98", "E2D8C7", "747B83", "232836"], .filmGrain)
    static let cedarSmoke = Swatch("Cedar smoke", ["1E1A17", "3A312A", "685B50", "A09487", "CFC8BA"], .flowLines)
    static let ember = Swatch("Ember", ["1A0B0D", "4A1418", "8E2A2E", "D2564A", "F2A285"], .crossHatch)

    static let orange = Color(hex: "F08A4B")
    static let cream = Color(hex: "E2D8C7")
    static let lavender = Color(hex: "C9B3E6")
    static let sand = Color(hex: "B3A797")
    static let coral = Color(hex: "F2675B")  // error: redder than "needs you" orange

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Phase {
    var swatch: Swatch {
        switch self {
        case .working: Theme.indigoHour
        case .attention: Theme.kyotoDusk
        case .yourTurn: Theme.moonHaze
        case .idle: Theme.cedarSmoke
        case .error: Theme.ember
        }
    }

    var tint: Color {
        switch self {
        case .working: Theme.lavender
        case .attention: Theme.orange
        case .yourTurn: Theme.cream
        case .idle: Theme.sand
        case .error: Theme.coral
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

struct TextureSwatch: View {
    let swatch: Swatch
    var animated = false
    var corner: CGFloat = 8

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animated)) { tl in
            Canvas { ctx, size in
                TextureRenderer.draw(swatch, in: &ctx, size: size, t: tl.date.timeIntervalSinceReferenceDate)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(.white.opacity(0.1), lineWidth: 0.5)
        )
    }
}

enum TextureRenderer {
    static func draw(_ s: Swatch, in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let rect = CGRect(origin: .zero, size: size)
        let last = CGFloat(max(s.colors.count - 1, 1))
        let stops = s.colors.enumerated().map { Gradient.Stop(color: $0.element, location: CGFloat($0.offset) / last) }
        ctx.fill(
            Path(rect),
            with: .linearGradient(Gradient(stops: stops), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
        )
        switch s.texture {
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

    static func filmGrain(_ ctx: inout GraphicsContext, _ size: CGSize) {
        var c = ctx
        c.blendMode = .overlay
        c.opacity = 0.6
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

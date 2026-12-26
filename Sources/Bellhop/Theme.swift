import CoreGraphics
import SwiftUI

// Classic uses flat black, with text in white at four levels. State colour belongs to the state
// dots, short status labels on gradient rows, the count in the collapsed island and the amber decision bell:
//
//   needs you  amber   · you have a decision to make
//   your turn  green   · the agent is done and waiting for you
//   working    blue    · the agent is busy
//   error      red     · something failed
//   ready      grey    · nothing to do
//
// Opt-in island backdrops, palette samples, settings root tiles and provider icons may also use hue.
//
// Every colour, level and fill lives here. No other file but Snapshot contains a hex literal or a
// white opacity.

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

/// White at one of the four text levels. Views use the increased opacity when Increase Contrast
/// is on. Otherwise, an active gradient uses the gradient opacity when set, with `nil` falling
/// back to normal. A Canvas or Core Animation layer uses `color(increased:)` or
/// `hexOnBlack(increased:)` directly.
struct TextLevel: ShapeStyle {
    let normal: Double
    let increased: Double
    let gradient: Double?

    func resolve(in environment: EnvironmentValues) -> Color {
        if environment.islandGradientActive, !environment.contrastIncreased, let gradient {
            return .white.opacity(gradient)
        }
        return color(increased: environment.contrastIncreased)
    }

    func alpha(increased: Bool) -> Double { increased ? self.increased : normal }

    func color(increased: Bool) -> Color { .white.opacity(alpha(increased: increased)) }

    /// The level over the black surface, as a hex string (for `CALayer`s).
    func hexOnBlack(increased: Bool) -> String {
        let v = Int((alpha(increased: increased) * 255).rounded())
        return String(format: "%02X%02X%02X", v, v, v)
    }
}

/// A fill with its own Increase Contrast value. Views use it as a `ShapeStyle`; a Canvas picks
/// `color(increased:)` itself.
struct ContrastFill: ShapeStyle {
    let normal: Color
    let increased: Color

    func resolve(in environment: EnvironmentValues) -> Color {
        color(increased: environment.contrastIncreased)
    }

    func color(increased isIncreased: Bool) -> Color { isIncreased ? increased : normal }
}

enum Theme {
    static let needsYouHex = "FF9F0A"  // systemOrange
    static let yourTurnHex = "3CE480"  // systemGreen, moved until it separates from red under deuteranopia
    static let workingHex = "0A84FF"   // systemBlue
    static let errorHex = "FF453A"     // systemRed
    static let readyHex = "8E8E93"     // systemGray

    static let surface = Color.black
    static let decisionBell = Color(hex: needsYouHex)
    static let islandGradientUsageBacking = surface.opacity(0.45)
    static let sessionStateBackingHex = "232328"
    static let sessionStateBacking = Color(hex: sessionStateBackingHex)

    struct SessionStateTint: Equatable {
        let dot: String
        let label: String
    }

    static func sessionStateTint(_ phase: Phase, preferences: AppearancePreferences) -> SessionStateTint? {
        guard let stops = preferences.gradientStops else { return nil }
        let dot: String
        let label: String
        switch phase {
        case .attention: (dot, label) = (needsYouHex, "FFC362")
        case .error: (dot, label) = (errorHex, "FF847E")
        case .yourTurn:
            label = stateTint(stops.base, neutral: "FFFFFF", amount: 0.78)
            dot = label
        case .working:
            dot = stateTint(stops.shadow, neutral: "EEF0FF", amount: 0.60)
            label = stateTint(stops.shadow, neutral: "EEF0FF", amount: 0.82)
        case .idle:
            dot = stateTint(stops.base, neutral: "C1C1CA", amount: 0.88)
            label = stateTint(stops.base, neutral: "E9E9F1", amount: 0.88)
        }
        return SessionStateTint(dot: dot, label: label)
    }

    private static func stateTint(_ color: String, neutral: String, amount: Double) -> String {
        let rgb = ColorMath.mix(ColorMath.rgb(color), ColorMath.rgb(neutral), amount)
        return String(format: "%02X%02X%02X", Int((rgb.r * 255).rounded()),
                      Int((rgb.g * 255).rounded()), Int((rgb.b * 255).rounded()))
    }

    static let initialCustomStops = AppearancePreferences.GradientStops(base: "566AFF", light: "F7A1BC", shadow: "A42ADE")!

    static func gradientStops(
        for palette: AppearancePreferences.Palette,
        custom: AppearancePreferences.GradientStops
    ) -> AppearancePreferences.GradientStops? {
        typealias Stops = AppearancePreferences.GradientStops
        return switch palette {
        case .classic, .focus: nil
        case .glacier: Stops(base: "2975FF", light: "1AE7EC", shadow: "7842FC")
        case .iris: Stops(base: "9053FF", light: "EF74ED", shadow: "495DFF")
        case .ember: Stops(base: "E23468", light: "FFB455", shadow: "8B3FFF")
        case .jade: Stops(base: "10977A", light: "B9FC75", shadow: "1381E3")
        case .pearl: Stops(base: "8595BC", light: "FFE6CF", shadow: "C79AB9")
        case .dune: Stops(base: "D0A878", light: "FFE3BC", shadow: "725A50")
        case .custom: custom
        }
    }

    /// Titles, the question, header counts, selected items.
    static let text1 = TextLevel(normal: 0.92, increased: 1.0, gradient: 0.90)
    /// Activity line, state label, history titles, option hints.
    static let text2 = TextLevel(normal: 0.60, increased: 0.75, gradient: 0.79)
    /// Meta, times, section headers, glyphs at rest.
    static let text3 = TextLevel(normal: 0.46, increased: 0.60, gradient: 0.72)
    static let glanceSectionBacking = surface.opacity(0.24)
    static let glanceTitle = TextLevel(normal: text1.normal, increased: text1.increased, gradient: 0.90)
    static let glanceActivity = TextLevel(normal: text2.normal, increased: text2.increased, gradient: 0.75)
    static let glanceMetadata = TextLevel(normal: text3.normal, increased: text3.increased, gradient: 0.70)
    /// A field's name on the approval card. On a gradient `text2` is too close to the request's own
    /// text to tell the two apart.
    static let approvalFieldName = TextLevel(normal: text2.normal, increased: text2.increased, gradient: text3.gradient)
    /// Never text: the peek fuse, waveform bars outside the clip window.
    static let text4 = TextLevel(normal: 0.28, increased: 0.46, gradient: nil)
    static let islandDestinationTitle = Font.system(size: 12, weight: .semibold)

    /// Hover and keyboard highlight: one step over whatever surface the row sits on.
    static let fillHover = Color.white.opacity(0.06)
    /// The settings group's surface on black (`#1C1C1E`, iOS's dark grouped cell). Also the text
    /// field, the segmented track, the header discs, a button on black and the fallback icon tile.
    static let fillRaisedHex = "1C1C1E"
    static let fillRaised = Color(hex: fillRaisedHex)
    static let islandGradientSettingsGroup = fillRaised.opacity(0.78)
    /// The overview strip's viewport. Controls on a group use `fillControl` instead, because
    /// `#2C2C2E` disappears on a group.
    static let fillStrong = Color(hex: "2C2C2E")
    /// The clip window over the waveform.
    static let fillWindow = Color.white.opacity(0.10)
    /// Between rows of a group; one step brighter under Increase Contrast.
    static let hairline = ContrastFill(normal: .white.opacity(0.10), increased: .white.opacity(0.20))

    /// One step above a group, as the group is above black: the off switch's track, the selected
    /// segment, a key cap, the slider track and a button inside a group.
    static let fillControl = ContrastFill(normal: Color(hex: fillControlHex), increased: Color(hex: fillControlIncreasedHex))
    static let fillControlHex = "3A3A3C"
    static let fillControlIncreasedHex = "48484A"
    /// The on switch's track: graphite, with a white knob. The same under Increase Contrast, where
    /// a lighter track would cost the knob its contrast.
    static let fillSwitchOnHex = "8E8E93"
    static let fillSwitchOn = Color(hex: fillSwitchOnHex)
    /// The switch's knob, on and off.
    static let knob = Color.white
    /// A fallback glyph's tile inside a group.
    static let fillTileHex = "636366"
    static let fillTile = Color(hex: fillTileHex)
    /// The approval card's Deny button: a step above `fillControl` so it reads as a live control
    /// beside the card's quiet text link, and one step brighter again under Increase Contrast
    /// (white text on it stays above 4.5:1).
    static let fillDeny = ContrastFill(normal: Color(hex: fillTileHex), increased: Color(hex: fillDenyIncreasedHex))
    static let fillDenyIncreasedHex = "727276"

    /// The root's category tiles, under a white glyph (System Settings' own pairing).
    static let tileSoundsHex = "FF2D55"   // systemPink
    static let tilePhoneHex = "40C8E0"    // systemTeal (dark)
    static let tileAgentsHex = "A2845E"   // systemBrown (light): no other tile's hue and no state's, 3.5:1 under white
    static let tileHooksHex = "5E5CE6"    // systemIndigo: Apple's link blue is the island's working colour
    static let tileSmartHex = "BF5AF2"    // systemPurple: Smart Titles; not a state dot's hue
    static let tileNeutralHex = "8E8E93"  // systemGray: General and About
    static let tileSounds = Color(hex: tileSoundsHex)
    static let tilePhone = Color(hex: tilePhoneHex)
    static let tileAgents = Color(hex: tileAgentsHex)
    static let tileHooks = Color(hex: tileHooksHex)
    static let tileSmart = Color(hex: tileSmartHex)
    static let tileNeutral = Color(hex: tileNeutralHex)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Phase {
    var tintHex: String {
        switch self {
        case .working: Theme.workingHex
        case .attention: Theme.needsYouHex
        case .yourTurn: Theme.yourTurnHex
        case .idle: Theme.readyHex
        case .error: Theme.errorHex
        }
    }

    var tint: Color { Color(hex: tintHex) }

    func islandTintHex(fullStateColors: Bool) -> String {
        if fullStateColors { return tintHex }
        switch self {
        case .attention, .error: return tintHex
        case .working, .yourTurn, .idle: return Theme.readyHex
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

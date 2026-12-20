import AppKit
import SwiftUI

// The island's identity and its few shared pieces: each row's mark is the harness's own icon with
// one small state dot on its corner. Icons are read at runtime from apps and editor extensions
// installed on this Mac; nothing third-party is bundled, and snapshots use the fallback glyphs
// unless asked otherwise.

// MARK: - Agent icon

enum AgentIcon {
    struct Found {
        var image: NSImage
        /// Extension icons are full-bleed squares; app icons carry their own margin.
        var fullBleed: Bool
    }

    enum Source: Equatable {
        case app(String)
        case extensionIcon(String)
    }

    struct Lookup {
        var app: (String) -> NSImage?
        var extensionIcon: (String) -> NSImage?

        static let installed = Lookup(app: { AgentIcon.appIcon($0) }, extensionIcon: { AgentIcon.extensionIcon(prefix: $0) })
    }

    /// The order icons are tried in: the agent's own desktop app, then its editor extension where it
    /// has one (Antigravity is the app only). The host app is never tried: the mark means "harness",
    /// and a Terminal icon on a Claude row would mislabel it.
    static func order(agent: String) -> [Source] {
        switch agent {
        case "codex": [.app("com.openai.codex"), .app("com.openai.chat"), .extensionIcon("openai.chatgpt-")]
        case "claude": [.app("com.anthropic.claudefordesktop"), .extensionIcon("anthropic.claude-code-")]
        case "agy": [.app("com.google.antigravity")]
        default: []
        }
    }

    static func resolve(agent: String, lookup: Lookup = .installed) -> Found? {
        for source in order(agent: agent) {
            switch source {
            case .app(let id):
                if let image = lookup.app(id) { return Found(image: image, fullBleed: false) }
            case .extensionIcon(let prefix):
                if let image = lookup.extensionIcon(prefix) { return Found(image: image, fullBleed: true) }
            }
        }
        return nil
    }

    /// Shown when no icon is installed.
    static func fallbackSymbol(agent: String) -> String {
        switch agent {
        case "claude": "asterisk"
        case "codex": "chevron.left.forwardslash.chevron.right"
        case "agy": "atom"
        default: "terminal"
        }
    }

    static func appIcon(_ bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// The `icon` an installed VS Code or Cursor extension declares in its package.json.
    static func extensionIcon(prefix: String, home: String = NSHomeDirectory()) -> NSImage? {
        let fm = FileManager.default
        for root in [".vscode/extensions", ".cursor/extensions"] {
            let dir = URL(fileURLWithPath: home).appendingPathComponent(root)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for n in names.filter({ $0.hasPrefix(prefix) }).sorted().reversed() {
                let base = dir.appendingPathComponent(n)
                guard let data = try? Data(contentsOf: base.appendingPathComponent("package.json")),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let icon = obj["icon"] as? String,
                      let img = NSImage(contentsOf: base.appendingPathComponent(icon)) else { continue }
                return img
            }
        }
        return nil
    }
}

/// Icons resolved once per agent for the launch, off the main thread.
@Observable
final class AgentIcons {
    static let shared = AgentIcons()

    /// Off in snapshots, so committed screenshots never carry a third-party logo.
    @ObservationIgnored var enabled = true
    private var entries: [String: AgentIcon.Found?] = [:]
    @ObservationIgnored private var inflight: Set<String> = []
    @ObservationIgnored private let queue = DispatchQueue(label: "bellhop.icons", qos: .utility)

    /// The cached icon, or nil while it resolves (the fallback glyph shows meanwhile).
    func found(agent: String) -> AgentIcon.Found? {
        guard enabled else { return nil }
        if let hit = entries[agent] { return hit }
        request(agent)
        return nil
    }

    private func request(_ agent: String) {
        guard inflight.insert(agent).inserted else { return }
        queue.async { [weak self] in
            let result = AgentIcon.resolve(agent: agent)
            DispatchQueue.main.async {
                self?.entries[agent] = .some(result)
                self?.inflight.remove(agent)
            }
        }
    }

    /// Synchronous, for `--snapshot --local-icons`.
    func resolveNow(agent: String, lookup: AgentIcon.Lookup = .installed) {
        entries[agent] = .some(AgentIcon.resolve(agent: agent, lookup: lookup))
    }

    /// The cached entry whether or not icons are enabled, for tests.
    func cached(agent: String) -> AgentIcon.Found? { entries[agent] ?? nil }

    /// Puts a found icon in the cache, for tests; nil forgets it.
    func inject(_ found: AgentIcon.Found?, agent: String) {
        entries[agent] = found.map { .some($0) }
    }
}

// MARK: - Mark

/// The harness's own icon in its own colours, or a monochrome glyph on a neutral tile when none is
/// installed, icons are disabled (snapshots) or one is still resolving.
struct HarnessIcon: View {
    let agent: String
    var size: CGFloat = 32
    var icons: AgentIcons = .shared

    var body: some View {
        let icon = icons.found(agent: agent)
        Group {
            if let icon, icon.fullBleed {
                Image(nsImage: icon.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            } else if let icon {
                // macOS app icons carry about 10 % transparent margin; draw larger so the
                // squircle itself matches `size`.
                Image(nsImage: icon.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size * 1.12, height: size * 1.12)
            } else {
                RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                    .fill(Theme.fillRaised)
                    .overlay(
                        Image(systemName: AgentIcon.fallbackSymbol(agent: agent))
                            .font(.system(size: size * 0.44, weight: .medium))
                            .foregroundStyle(Theme.text1)
                    )
            }
        }
        .frame(width: size, height: size)
    }
}

/// A live row's mark: the harness icon with the row's state dot on its bottom-trailing corner
/// (8 pt, inside a 12 pt black disc, its centre 3 pt inside the corner).
struct HarnessMark: View {
    let phase: Phase
    let agent: String
    var size: CGFloat = 32
    var stateTint: String? = nil
    @Environment(\.islandFullStateColors) private var fullStateColors

    var body: some View {
        HarnessIcon(agent: agent, size: size)
            .overlay(alignment: .bottomTrailing) {
                ZStack {
                    Circle().fill(Theme.surface).frame(width: 12, height: 12)
                    Circle().fill(Color(hex: stateTint ?? phase.islandTintHex(fullStateColors: fullStateColors)))
                        .frame(width: 8, height: 8)
                }
                .offset(x: 3, y: 3)
            }
    }
}

// MARK: - Hover

/// The one hover and keyboard-highlight treatment: a faint fill, shown over `Motion.rowHover`.
struct HoverFill: View {
    let hot: Bool
    var radius: CGFloat = 10

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Theme.fillHover)
            .opacity(hot ? 1 : 0)
            .animation(Motion.rowHover, value: hot)
    }
}

/// `HoverFill` as a circle, for the remove and play glyphs.
struct HoverDisc: View {
    let hot: Bool

    var body: some View {
        Circle()
            .fill(Theme.fillHover)
            .opacity(hot ? 1 : 0)
            .animation(Motion.rowHover, value: hot)
    }
}

// MARK: - Dots and fuse

/// A flat dot in the state's colour. Only a pulsing one (the collapsed needs-you or error count)
/// moves, and only while animation is allowed.
struct StateDot: View {
    let phase: Phase
    var diameter: CGFloat = 5
    var pulses = false
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.bellhopAnimate) private var animate
    @Environment(\.islandFullStateColors) private var fullStateColors

    var body: some View {
        let tint = phase.islandTintHex(fullStateColors: fullStateColors)
        Group {
            if snapshot || !pulses {
                Circle().fill(Color(hex: tint))
            } else {
                SignalDot(hex: tint, diameter: diameter, pulses: true, animating: animate)
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

/// The peek's countdown: a flat 2 pt line that shortens until the peek closes.
struct PeekFuse: View {
    let duration: TimeInterval
    var paused = false
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            if snapshot {
                GeometryReader { geo in
                    Capsule().fill(Theme.text4)
                        .frame(width: geo.size.width * 0.62, height: 2)
                        .frame(maxWidth: .infinity)
                }
            } else {
                FuseLayer(hex: Theme.text4.hexOnBlack(increased: contrast == .increased), duration: duration, paused: paused)
            }
        }
        .frame(height: 2)
    }
}

/// The service bell from the island's decision cue, drawn in points so it stays clear at notch size.
struct DecisionBell: View {
    nonisolated static let glyphWidth: CGFloat = 15
    nonisolated static let countSpacing: CGFloat = 4

    let count: Int?

    var body: some View {
        HStack(spacing: Self.countSpacing) {
            ServiceBellShape()
                .stroke(style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
                .frame(width: Self.glyphWidth, height: 13)
            if let count {
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .foregroundStyle(Color(hex: Theme.needsYouHex))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count.map { $0 == 1 ? "1 session waiting for a decision" : "\($0) sessions waiting for a decision" }
                            ?? "Decision waiting")
    }

    private struct ServiceBellShape: Shape {
        func path(in rect: CGRect) -> Path {
            let x = rect.width / 15
            let y = rect.height / 13
            func point(_ px: CGFloat, _ py: CGFloat) -> CGPoint { CGPoint(x: px * x, y: py * y) }
            var outline = Path()
            outline.move(to: point(2.4, 9.6))
            outline.addCurve(to: point(12.6, 9.6), control1: point(2.7, 2.6), control2: point(12.3, 2.6))
            outline.closeSubpath()
            outline.move(to: point(0.9, 12))
            outline.addLine(to: point(14.1, 12))
            outline.move(to: point(7.5, 4.1))
            outline.addLine(to: point(7.5, 1.5))
            outline.move(to: point(6.1, 1.5))
            outline.addLine(to: point(8.9, 1.5))
            return outline
        }
    }
}

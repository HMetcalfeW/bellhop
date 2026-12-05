import AppKit
import SwiftUI

// The island's identity and surfaces (design C): a per-task emoji tile with the agent's icon as a
// badge, the dominant state's horizon, a light behind each live row, and the wing dots.
// Agent icons are read at runtime from apps and editor extensions installed on this Mac;
// nothing third-party is bundled, and snapshots use the fallback glyphs unless asked otherwise.

// MARK: - Task emoji

enum TaskEmoji {
    /// Ordered: the first rule with a matching word wins. Words match at a word start
    /// ("test" matches "tests", "testing"; "ui" does not match "build").
    static let rules: [(emoji: String, words: [String])] = [
        ("🔒", ["secur", "auth", "login", "password", "token", "secret", "vuln", "cve", "sandbox", "encrypt"]),
        ("🧪", ["test", "spec", "flaky", "coverage", "e2e"]),
        ("⚡", ["perf", "slow", "fast", "speed", "latency", "p99", "optimi", "cache", "lag"]),
        ("🔧", ["fix", "bug", "crash", "broken", "regression", "stuck", "error", "fail", "issue"]),
        ("🚀", ["deploy", "release", "ship", "publish", "ci", "pipeline", "docker", "k8s", "launch"]),
        ("♻️", ["refactor", "cleanup", "clean up", "rename", "simplify", "port", "rewrite", "dedupe"]),
        ("🎨", ["ui", "ux", "design", "layout", "css", "style", "animat", "hero", "landing", "icon", "theme", "color", "font", "screen"]),
        ("📝", ["doc", "readme", "changelog", "write-up", "guide", "draft", "plan", "spec out", "comment"]),
        ("🗄️", ["db", "database", "sql", "sqlite", "postgres", "schema", "migration", "query", "index", "data"]),
        ("🔌", ["api", "endpoint", "http", "server", "webhook", "grpc", "request", "client"]),
        ("🧰", ["install", "setup", "set up", "config", "hook", "toolchain", "bump", "upgrade", "dependenc", "build"]),
        ("🔍", ["why", "investigate", "explore", "research", "understand", "audit", "review", "find", "debug"]),
        ("🔀", ["merge", "rebase", "branch", "conflict", "commit", "cherry"]),
        ("🧠", ["model", "prompt", "llm", "eval", "embedding", "agent"]),
        ("📱", ["ios", "android", "mobile", "iphone", "ipad"]),
    ]

    /// Calm objects for sessions the table says nothing about, chosen by a stable hash of the id.
    static let fallback = ["🪴", "🧭", "🪐", "🧩", "🔭", "🪁", "🧵", "🫧"]

    /// The first rule's emoji, or nil when nothing in the text matches.
    static func match(_ text: String) -> String? {
        let haystack = " " + text.lowercased()
        return rules.first { $0.words.contains { matchesWordStart(haystack, $0) } }?.emoji
    }

    static func pick(title: String?, prompt: String?, id: String) -> String {
        match([title, prompt].compactMap { $0 }.joined(separator: " ")) ?? fallbackEmoji(id)
    }

    static func fallbackEmoji(_ id: String) -> String { fallback[stableHash(id) % fallback.count] }

    static func matchesWordStart(_ text: String, _ word: String) -> Bool {
        var search = text.startIndex..<text.endIndex
        while let r = text.range(of: word, range: search) {
            let before = r.lowerBound == text.startIndex ? " " : text[text.index(before: r.lowerBound)]
            if !(before.isLetter || before.isNumber) { return true }
            search = r.upperBound..<text.endIndex
        }
        return false
    }

    /// FNV-1a, so the same id picks the same emoji in every launch.
    static func stableHash(_ s: String) -> Int {
        var h: UInt64 = 1_469_598_103_934_665_603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
        return Int(h % 1_000_003)
    }
}

/// The first real (non-fallback) pick for a session is kept in memory, so the emoji does not
/// change when its title is refined. A fallback is not kept: a better pick may still come.
final class EmojiPins: @unchecked Sendable {
    static let shared = EmojiPins()
    static let capacity = 512

    private var pins: [String: String] = [:]
    private let lock = NSLock()

    func emoji(title: String?, prompt: String?, id: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let pinned = pins[id] { return pinned }
        guard let match = TaskEmoji.match([title, prompt].compactMap { $0 }.joined(separator: " ")) else {
            return TaskEmoji.fallbackEmoji(id)
        }
        if pins.count >= Self.capacity { pins.removeAll() }
        pins[id] = match
        return match
    }
}

extension AgentSession {
    /// Matched against the title (hook title and looked-up ai-title) plus the first prompt.
    var emoji: String {
        let titles = [title, foundTitle].compactMap { $0 }.joined(separator: " ")
        return EmojiPins.shared.emoji(title: titles, prompt: firstPrompt, id: id)
    }
}

extension HistoryEntry {
    var emoji: String { TaskEmoji.pick(title: title, prompt: nil, id: id) }
}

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

    /// The order icons are tried in: the agent's own desktop app, then its editor extension,
    /// then the host the session runs in.
    static func order(agent: String, host: String?) -> [Source] {
        var sources: [Source]
        switch agent {
        case "codex":
            sources = [.app("com.openai.codex"), .app("com.openai.chat"), .extensionIcon("openai.chatgpt-")]
        case "claude":
            sources = [.app("com.anthropic.claudefordesktop"), .extensionIcon("anthropic.claude-code-")]
        default:
            sources = []
        }
        if let host, !host.isEmpty { sources.append(.app(host)) }
        return sources
    }

    static func host(env: [String: String]) -> String? {
        env["__CFBundleIdentifier"] ?? Jumper.bundleID(forTermProgram: env["TERM_PROGRAM"])
    }

    static func resolve(agent: String, host: String?, lookup: Lookup = .installed) -> Found? {
        for source in order(agent: agent, host: host) {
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
        agent == "codex" ? "chevron.left.forwardslash.chevron.right" : "sparkle"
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

/// Icons resolved once per agent and host for the launch, off the main thread.
@Observable
final class AgentIcons {
    static let shared = AgentIcons()

    /// Off in snapshots, so committed screenshots never carry a third-party logo.
    @ObservationIgnored var enabled = true
    private var entries: [String: AgentIcon.Found?] = [:]
    @ObservationIgnored private var inflight: Set<String> = []
    @ObservationIgnored private let queue = DispatchQueue(label: "bellhop.icons", qos: .utility)

    private func key(_ agent: String, _ host: String?) -> String { agent + "|" + (host ?? "") }

    /// The cached icon, or nil while it resolves (the fallback glyph shows meanwhile).
    func found(agent: String, env: [String: String]) -> AgentIcon.Found? {
        guard enabled else { return nil }
        let host = AgentIcon.host(env: env)
        let k = key(agent, host)
        if let hit = entries[k] { return hit }
        request(k, agent, host)
        return nil
    }

    private func request(_ k: String, _ agent: String, _ host: String?) {
        guard inflight.insert(k).inserted else { return }
        queue.async { [weak self] in
            let result = AgentIcon.resolve(agent: agent, host: host)
            DispatchQueue.main.async {
                self?.entries[k] = .some(result)
                self?.inflight.remove(k)
            }
        }
    }

    /// Synchronous, for `--snapshot --local-icons`.
    func resolveNow(agent: String, env: [String: String]) {
        let host = AgentIcon.host(env: env)
        entries[key(agent, host)] = .some(AgentIcon.resolve(agent: agent, host: host))
    }
}

// MARK: - Contrast model

/// The light the surfaces put behind text, as numbers: the views draw from these same stops, and
/// the tests hold the result to the legibility rules (plan: luminance under text).
enum SurfaceModel {
    struct Stop {
        var index: Int
        var alpha: Double
        var location: Double
    }

    /// Indices into `glowStops`, brightest first: g4 at the top of the band, g0 at the bottom.
    static let horizon: [Stop] = [
        Stop(index: 4, alpha: 0, location: 0),
        Stop(index: 3, alpha: 0.42, location: 0.5),
        Stop(index: 2, alpha: 0.30, location: 0.82),
        Stop(index: 1, alpha: 0.40, location: 0.95),
        Stop(index: 0, alpha: 0.60, location: 1),
    ]
    static let horizonBandMax: CGFloat = 240
    static let horizonBandShare: CGFloat = 0.45
    static let grainAmount: Double = 0.12
    static let floorHeight: CGFloat = 22
    static let floorStrength: Double = 0.6
    static let peekStrength: Double = 0.75
    static let emptyStrength: Double = 0.8
    static let increasedContrastStrength: Double = 0.5

    /// Indices into `washStops`: bright, middle, deep.
    static let wash: [Stop] = [
        Stop(index: 0, alpha: 0.40, location: 0),
        Stop(index: 1, alpha: 0.20, location: 0.35),
        Stop(index: 2, alpha: 0.08, location: 0.7),
        Stop(index: 2, alpha: 0, location: 1),
    ]
    static let washStretch: CGFloat = 7
    static let washReach: CGFloat = 0.8
    static let washHotBoost: Double = 1.25
    /// The mark's centre, from the left edge of the glow (10 pt list inset, 10 pt row inset, 16).
    static let markCenterX: CGFloat = 36
    /// Distance from the mark's centre where text is sampled: the title's first glyphs plus 10 pt,
    /// as the design measured it (the first glyph itself sits at 28).
    static let textSampleDX: CGFloat = 38
    /// How far above the panel's bottom edge the last text row's glyphs sit.
    static let lastTextRowInset: CGFloat = 34

    static func bandHeight(body: CGFloat) -> CGFloat { min(horizonBandMax, horizonBandShare * body) }

    /// The colour of the horizon `fromBottom` pt above the bottom edge, over black.
    static func horizonRGB(_ s: Swatch, fromBottom: CGFloat, band: CGFloat = horizonBandMax,
                           strength: Double = 1) -> ColorMath.RGB {
        let p = Double(1 - fromBottom / band)
        return composite(horizon, glow: s.glowHex, at: p, strength: strength)
    }

    /// The colour of a row's wash `dx` pt right of the mark's centre, over black.
    static func washRGB(_ s: Swatch, dx: CGFloat, rowHeight: CGFloat = Metrics.rowBase, hot: Bool) -> ColorMath.RGB {
        let radius = washReach * rowHeight
        let p = Double(dx / washStretch / radius)
        return composite(wash, glow: s.washHex, at: p, strength: hot ? washHotBoost : 1)
    }

    private static func composite(_ stops: [Stop], glow: [String], at p: Double, strength: Double) -> ColorMath.RGB {
        guard let last = stops.last, p < last.location else { return (0, 0, 0) }
        for i in 1..<stops.count where p <= stops[i].location {
            let a = stops[i - 1], b = stops[i]
            let t = b.location == a.location ? 1 : (p - a.location) / (b.location - a.location)
            let color = ColorMath.mix(ColorMath.rgb(glow[a.index]), ColorMath.rgb(glow[b.index]), t)
            return ColorMath.scaled(color, (a.alpha + (b.alpha - a.alpha) * t) * strength)
        }
        return (0, 0, 0)
    }
}

extension Metrics {
    /// The state that lights the island, in the right wing's priority: needs you, error, your
    /// turn, working, ready. nil with no sessions.
    static func dominant(_ ss: [AgentSession]) -> Phase? {
        for phase in [Phase.attention, .error, .yourTurn, .working] where ss.contains(where: { $0.phase == phase }) {
            return phase
        }
        return ss.isEmpty ? nil : .idle
    }
}

// MARK: - Mark

/// A 32 pt tile of the state's textured gradient with the task's emoji, and the agent's icon as a
/// badge on its corner.
struct TaskMark: View {
    let phase: Phase
    let emoji: String
    let agent: String
    let env: [String: String]
    var size: CGFloat = 32
    var showsBadge = true
    @Environment(\.bellhopAnimate) private var animate

    var body: some View {
        tile
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                if showsBadge {
                    AgentGlyph(agent: agent, env: env, size: 15, badge: true).offset(x: 4, y: 4)
                }
            }
    }

    var tile: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        return ZStack {
            MarkBackdrop(swatch: phase.swatch, animated: animate && (phase == .working || phase == .attention))
            Text(emoji)
                .font(.system(size: 18))
                .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                lineWidth: 0.75)
        )
    }
}

/// Gradient plus the state's texture at reduced strength, so the emoji stays the subject.
/// Only hatching (working) and digits (needs you) ever move, and only while `animated`.
struct MarkBackdrop: View {
    let swatch: Swatch
    var animated = false

    var body: some View {
        let interval = swatch.texture == .digits ? Motion.digitsInterval : Motion.canvasInterval
        TimelineView(.animation(minimumInterval: interval, paused: !animated)) { tl in
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                    Gradient(colors: swatch.markStops),
                    startPoint: CGPoint(x: size.width * 0.2, y: 0),
                    endPoint: CGPoint(x: size.width * 0.8, y: size.height)))
                var c = ctx
                TextureRenderer.drawTexture(swatch.texture, in: &c, size: size,
                                            t: animated ? tl.date.timeIntervalSinceReferenceDate : 0,
                                            strength: swatch.markTextureStrength)
            }
        }
    }
}

struct AgentGlyph: View {
    let agent: String
    let env: [String: String]
    var size: CGFloat = 32
    var badge = false

    var body: some View {
        let icon = AgentIcons.shared.found(agent: agent, env: env)
        ZStack {
            if badge {
                RoundedRectangle(cornerRadius: (size + 4) * 0.3, style: .continuous)
                    .fill(Color.black)
                    .frame(width: size + 4, height: size + 4)
            }
            if let icon, icon.fullBleed {
                Image(nsImage: icon.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size * 0.84, height: size * 0.84)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.2, style: .continuous))
                    .frame(width: size, height: size)
            } else if let icon {
                // macOS app icons carry about 10 % transparent margin; draw larger so the
                // squircle itself matches `size`.
                Image(nsImage: icon.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size * 1.12, height: size * 1.12)
                    .frame(width: size, height: size)
            } else {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Color.white.opacity(0.1))
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: AgentIcon.fallbackSymbol(agent: agent))
                            .font(.system(size: size * 0.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    )
            }
        }
    }
}

// MARK: - Surfaces

/// The expanded and peek surface: black where it meets the hardware, the dominant state's
/// gradient rising from the bottom edge, and its texture only in the text-free floor.
struct PanelSurface: View {
    let phase: Phase
    var band: CGFloat = SurfaceModel.horizonBandMax
    var floor: CGFloat = SurfaceModel.floorHeight
    var strength: Double = 1
    var animated = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            HorizonLayer(phase: phase, band: band, floor: floor, strength: strength, animated: animated)
                .id(phase)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: Motion.horizonCrossfade), value: phase)
    }
}

private struct HorizonLayer: View {
    let phase: Phase
    let band: CGFloat
    let floor: CGFloat
    let strength: Double
    let animated: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let increased = contrast == .increased
        let g = phase.swatch.glowStops
        let k = increased ? SurfaceModel.increasedContrastStrength : strength
        ZStack(alignment: .bottom) {
            LinearGradient(
                stops: SurfaceModel.horizon.map { .init(color: g[$0.index].opacity($0.alpha), location: $0.location) },
                startPoint: .top, endPoint: .bottom)
                .frame(height: band)
                .opacity(k)
            if !increased {
                GrainLayer(opacity: SurfaceModel.grainAmount)
                    .frame(height: band)
                    .mask(LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom))
                if floor > 0 {
                    TextureFloor(swatch: phase.swatch, animated: animated)
                        .frame(height: floor)
                        .mask(LinearGradient(colors: [.clear, .white.opacity(0.9)], startPoint: .top, endPoint: .bottom))
                        .opacity(k)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

struct GrainLayer: View {
    var opacity: Double = 0.4

    var body: some View {
        Canvas { ctx, size in
            var c = ctx
            TextureRenderer.filmGrain(&c, size, amount: opacity)
        }
        .allowsHitTesting(false)
    }
}

/// The state's own texture, drawn in light over the bottom of the surface, where no text sits.
struct TextureFloor: View {
    let swatch: Swatch
    var animated = false

    var body: some View {
        let animates = animated && (swatch.texture == .hatching || swatch.texture == .digits)
        let interval = swatch.texture == .digits ? Motion.digitsInterval : Motion.canvasInterval
        TimelineView(.animation(minimumInterval: interval, paused: !animates)) { tl in
            Canvas { ctx, size in
                // A virtual height that gives the reference's scale: hatching ~5.5 pt, digit
                // cells ~8 pt, flow lines ~6 pt apart.
                let vh: CGFloat = swatch.texture == .flowLines ? 66 : 26
                var c = ctx
                c.translateBy(x: 0, y: size.height - vh)
                TextureRenderer.drawTexture(swatch.texture, in: &c, size: CGSize(width: size.width, height: vh),
                                            t: animates ? tl.date.timeIntervalSinceReferenceDate : 0,
                                            strength: SurfaceModel.floorStrength)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

/// A live row's light: the state's palette glowing out of the mark, gone by mid-row, soft at the
/// top and bottom so rows never read as cards. Working rows carry a shimmer.
struct RowWash: View {
    let phase: Phase
    var hot = false
    var shimmers = false
    var rowHeight: CGFloat = Metrics.rowBase
    @Environment(\.bellhopAnimate) private var animate
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        if contrast == .increased {
            shape.fill(.white.opacity(hot ? 0.07 : 0))
        } else {
            ZStack {
                glow
                if shimmers && animate && !snapshot {
                    ShimmerLayer(hex: phase.swatch.washHex[0], animating: true)
                }
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.3),
                                         .init(color: .white, location: 0.7), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .padding(.leading, -10)  // run to the panel edge so the glow is never cut inside the island
            .overlay {
                if hot {
                    let w = phase.swatch.washStops
                    shape.strokeBorder(
                        LinearGradient(colors: [w[0].opacity(0.45), w[1].opacity(0.15), .white.opacity(0.04)],
                                       startPoint: .leading, endPoint: .trailing), lineWidth: 0.75)
                }
            }
        }
    }

    private var glow: some View {
        let w = phase.swatch.washStops
        let k = hot ? SurfaceModel.washHotBoost : 1
        let staticShimmer = shimmers && !(animate && !snapshot)
        return Canvas { ctx, size in
            let cx = SurfaceModel.markCenterX, cy = size.height / 2
            let stretch = SurfaceModel.washStretch
            var c = ctx
            c.translateBy(x: cx, y: cy)
            c.scaleBy(x: stretch, y: 1)
            let r = CGRect(x: -cx / stretch, y: -cy, width: size.width / stretch, height: size.height)
            c.fill(Path(r), with: .radialGradient(
                Gradient(stops: SurfaceModel.wash.map { .init(color: w[$0.index].opacity($0.alpha * k), location: $0.location) }),
                center: .zero, startRadius: 0, endRadius: SurfaceModel.washReach * rowHeight))
            if staticShimmer {
                let s = ctx
                let band = Motion.shimmerBand
                let x = -band + 0.55 * (size.width * Motion.shimmerSweep + band)
                s.fill(Path(CGRect(x: x, y: 0, width: band, height: size.height)), with: .linearGradient(
                    Gradient(colors: [.clear, w[0].opacity(Motion.shimmerAlpha), .clear]),
                    startPoint: CGPoint(x: x, y: 0), endPoint: CGPoint(x: x + band, y: 0)))
            }
        }
    }
}

// MARK: - Wing dots, rim and fuse

/// A flat 5 or 6 pt dot in the phase's tint. Working dots breathe, a pulsing one carries a ring.
struct StateDot: View {
    let phase: Phase
    var diameter: CGFloat = 5
    /// Position among the wing dots, for the 0.2 s phase offset between breathing dots.
    var index = 0
    var ring = false
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.bellhopAnimate) private var animate

    var body: some View {
        let side = ring ? diameter + 8 : diameter
        Group {
            if snapshot {
                ZStack {
                    if ring {
                        Circle().strokeBorder(phase.tint.opacity(0.35), lineWidth: 1).frame(width: side * 0.8, height: side * 0.8)
                    }
                    Circle().fill(phase.tint).frame(width: diameter, height: diameter)
                }
            } else {
                SignalDot(hex: phase.tintHex, diameter: diameter,
                          breatheDelay: phase == .working ? Motion.breathePhase * Double(index) : nil,
                          ring: ring, animating: animate)
            }
        }
        .frame(width: side, height: side)
    }
}

/// The 1.5 pt lit rim along the bottom of the wings, in the dominant state's palette.
struct WingRim: View {
    let phase: Phase
    let wing: CGFloat
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.bellhopAnimate) private var animate

    var body: some View {
        if snapshot {
            GeometryReader { geo in
                let stops = WingRimLayer.stops(wing: wing, width: geo.size.width)
                let lit = phase.tint, mid = phase.swatch.washStops[1]
                UnevenRoundedRectangle(bottomLeadingRadius: Motion.radiusCollapsed, bottomTrailingRadius: Motion.radiusCollapsed,
                                       style: .continuous)
                    .strokeBorder(LinearGradient(
                        stops: stops.map { .init(color: ($0.tint ? lit : mid).opacity($0.alpha), location: $0.location) },
                        startPoint: .leading, endPoint: .trailing), lineWidth: WingRimLayer.lineWidth)
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0.45), .init(color: .white, location: 0.8)],
                                         startPoint: .top, endPoint: .bottom))
            }
        } else {
            WingRimLayer(tintHex: phase.tintHex, midHex: phase.swatch.washHex[1], wing: wing,
                         breathing: animate && phase == .attention)
        }
    }
}

/// The peek's countdown: a 2 pt line of the state's gradient that shortens until the peek closes.
struct PeekFuse: View {
    let phase: Phase
    let duration: TimeInterval
    var paused = false
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        let hexes = [phase.swatch.glowHex[2], phase.swatch.glowHex[1], phase.swatch.glowHex[0]]
        Group {
            if snapshot {
                GeometryReader { geo in
                    Capsule()
                        .fill(LinearGradient(colors: [phase.swatch.glowStops[2], phase.swatch.glowStops[1], phase.swatch.glowStops[0]], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * 0.62, height: 2)
                        .frame(maxWidth: .infinity)
                }
            } else {
                FuseLayer(hexes: hexes, duration: duration, paused: paused)
            }
        }
        .frame(height: 2)
    }
}

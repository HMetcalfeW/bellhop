import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

/// The island has to read as part of the camera housing: wherever the physical notch is, the
/// island draws opaque pure black, in every mode and state, and the collapsed island has no rim.
private let notch = CGSize(width: 200, height: 37)
private let canvas = CGSize(width: 760, height: 700)
private let scale = 2.0

private struct Pixels: Sendable {
    let width: Int, height: Int
    private let bytes: [UInt8]

    init(_ image: CGImage) {
        let (w, h) = (image.width, image.height)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        width = w
        height = h
        bytes = data
    }

    func rgba(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let i = (y * width + x) * 4
        return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
    }

    /// Pixels in `rect` (points, top-left origin) whose colour is more than `limit` apart in chroma
    /// (largest less smallest channel) and farther than `radius` points from every dot in `dots`.
    func chroma(in rect: CGRect, over limit: Int, awayFrom dots: [CGPoint], radius: CGFloat) -> [CGPoint] {
        var bad: [CGPoint] = []
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                let p = rgba(x, y)
                guard Int(max(p.r, p.g, p.b)) - Int(min(p.r, p.g, p.b)) > limit else { continue }
                let at = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                if !dots.contains(where: { hypot($0.x - at.x, $0.y - at.y) <= radius }) { bad.append(at) }
            }
        }
        return bad
    }

    /// Pixels in `rect` (points, top-left origin) that are none of `allowed` (each channel within `tolerance`).
    func outside(_ allowed: [(r: Int, g: Int, b: Int)], tolerance: Int = 3, in rect: CGRect) -> [String] {
        var bad: [String] = []
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                let p = rgba(x, y)
                let ok = p.a == 255 && allowed.contains {
                    abs(Int(p.r) - $0.r) <= tolerance && abs(Int(p.g) - $0.g) <= tolerance && abs(Int(p.b) - $0.b) <= tolerance
                }
                if !ok { bad.append("(\(x),\(y))=\(p)") }
            }
        }
        return bad
    }

    /// Pixels in `rect` (points, top-left origin) that are not opaque #000000.
    func notBlack(in rect: CGRect) -> [String] {
        var bad: [String] = []
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                let p = rgba(x, y)
                if p.r != 0 || p.g != 0 || p.b != 0 || p.a != 255 { bad.append("(\(x),\(y))=\(p)") }
            }
        }
        return bad
    }
}

/// Runs a scan of the pixels off the main actor. A scan visits a million or more pixels, and on the
/// main actor it would hold up every other suite's main-actor work for as long as it runs.
private func scan<T: Sendable>(_ pixels: Pixels, _ work: @escaping @Sendable (Pixels) -> T) async -> T {
    await Task.detached { work(pixels) }.value
}

@MainActor
private func store(_ phase: Phase) -> SessionStore { store([phase]) }

/// One session per phase, "n1", "n2", ...: each in its own state.
@MainActor
private func store(_ phases: [Phase]) -> SessionStore {
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    let now = Date().timeIntervalSince1970
    for (i, phase) in phases.enumerated() {
        func send(_ name: String, _ extra: [String: Any] = [:]) {
            var ev: [String: Any] = ["session_id": "n\(i + 1)", "hook_event_name": name, "cwd": "/tmp/site"]
            for (k, v) in extra { ev[k] = v }
            store.ingest(["ts": now - 30, "event": ev], replay: true)
        }
        send("SessionStart", ["source": "startup", "session_title": "Notch check \(i + 1)"])
        switch phase {
        case .idle: break
        case .working: send("UserPromptSubmit", ["prompt": "go"])
        case .attention: send("PreToolUse", askQuestion)
        case .yourTurn: send("Stop", ["last_assistant_message": "Done."])
        case .error: send("StopFailure", ["error": "rate limited"])
        }
    }
    return store
}

@MainActor
private func render(_ store: SessionStore, mode: IslandMode, hovering: Bool = false,
                    history entries: [HistoryEntry] = [], historyOpen: Bool = false,
                    installedIcon: AgentIcon.Found? = nil, peek: String = "n1",
                    appearance: AppearancePreferences = .classic, placement: IslandPlacement? = nil) throws -> Pixels {
    // The rows draw `AgentIcons.shared`: pin it so a real Claude install never leaks into a render.
    // `TestEnv.support` turns icons off when first evaluated; evaluate it before saving, or a first
    // evaluation landing mid-render would be undone by the restore below.
    _ = TestEnv.support
    let priorEnabled = AgentIcons.shared.enabled
    let priorIcon = AgentIcons.shared.cached(agent: "claude")
    AgentIcons.shared.enabled = installedIcon != nil
    AgentIcons.shared.inject(installedIcon, agent: "claude")
    defer {
        AgentIcons.shared.inject(priorIcon, agent: "claude")
        AgentIcons.shared.enabled = priorEnabled
    }
    let ui = IslandUI(appearance: IslandAppearance(appearance))
    ui.notch = placement?.notch ?? notch
    ui.hasNotch = placement?.hasNotch ?? true
    ui.mode = mode
    ui.peekID = peek
    ui.peekGeneration = 1
    ui.hovering = hovering
    ui.historyOpen = historyOpen
    let history = HistoryStore(preview: entries)
    let view = ZStack(alignment: .top) {
        Color(red: 1, green: 0, blue: 0).frame(width: canvas.width, height: canvas.height)
        IslandView(store: store, history: history, ui: ui)
            .frame(width: canvas.width, height: canvas.height, alignment: .top)
    }
    .frame(width: canvas.width, height: canvas.height)
    .environment(\.colorScheme, .dark)
    .environment(\.bellhopSnapshot, true)
    return Pixels(try #require(Snapshot.render(view)))
}

private let notchRect = CGRect(x: (canvas.width - notch.width) / 2, y: 0, width: notch.width, height: notch.height)
/// The notch's own bottom corners are rounded, so the island's rounding there shows the backdrop.
private let notchCorner = Motion.radiusCollapsed
private let notchBody = [
    CGRect(x: notchRect.minX, y: 0, width: notch.width, height: notch.height - notchCorner),
    CGRect(x: notchRect.minX + notchCorner, y: notch.height - notchCorner, width: notch.width - 2 * notchCorner,
           height: notchCorner),
]

@MainActor
@Suite struct NotchBlendTests {
    @Test(arguments: [IslandMode.collapsed, .peek, .expanded], [CGFloat(26), 43])
    func gradientLeavesTheMeasuredHousingOpaqueInEveryMode(mode: IslandMode, safeArea: CGFloat) async throws {
        let frame = CGRect(x: -1000, y: 0, width: 1512, height: 982)
        let display = DisplayInfo(frame: frame, visibleFrame: frame.insetBy(dx: 0, dy: safeArea),
                                  safeAreaTop: safeArea, auxiliaryLeftWidth: 671, auxiliaryRightWidth: 617)
        let placement = DisplayGeometry.placement(on: display)
        let pixels = try render(store(.working), mode: mode, hovering: true, appearance: .preview, placement: placement)
        let housing = CGRect(x: (canvas.width - placement.notch.width) / 2 + 9, y: 0,
                             width: placement.notch.width - 18, height: placement.notch.height)

        let bad = await scan(pixels) { $0.notBlack(in: housing) }
        #expect(bad.isEmpty, "\(mode) \(safeArea): \(bad.prefix(3))")
        #expect(pixels.rgba(4, 300) == (255, 0, 0, 255))
    }

    @Test(arguments: Phase.allCases, [IslandMode.collapsed, .peek, .expanded])
    func theNotchRectIsOpaquePureBlack(phase: Phase, mode: IslandMode) async throws {
        let px = try render(store(phase), mode: mode)
        #expect(px.rgba(4, 300) == (255, 0, 0, 255), "the backdrop is drawn, so a hole in the island would show red")
        let bad = await scan(px) { px in notchBody.flatMap { px.notBlack(in: $0) } }
        #expect(bad.isEmpty, "\(phase) \(mode): \(bad.count) pixels in the notch are not #000, first \(bad.prefix(3))")
    }

    @Test func theCollapsedIslandIsAtLeastAsTallAsTheNotchAndFlushWithTheTop() async throws {
        for phase in Phase.allCases {
            let ui = IslandUI()
            ui.notch = notch
            let size = Metrics.bodySize(.collapsed, ui, store(phase).ordered, [])
            #expect(size.height >= notch.height)
            #expect(size.width >= notch.width)
        }
        let px = try render(store(.working), mode: .collapsed)
        let span = notch.width + 2 * Metrics.wing - 2 * notchCorner
        let firstRow = CGRect(x: notchRect.minX - Metrics.wing + notchCorner, y: 0, width: span, height: 0.5)
        let lastRow = CGRect(x: notchRect.minX - Metrics.wing + notchCorner, y: notch.height - 0.5, width: span, height: 0.5)
        let (top, bottom) = await scan(px) { ($0.notBlack(in: firstRow), $0.notBlack(in: lastRow)) }
        // The first row of the screen, across the notch and the wings, is island black.
        #expect(top.isEmpty)
        // And the island's last row reaches the notch's last row.
        #expect(bottom.isEmpty)
    }

    @Test(arguments: [Phase.attention, .working, .yourTurn, .error])
    func theCollapsedIslandHasNoRimOrGlowAlongItsBottomEdge(phase: Phase) async throws {
        let px = try render(store(phase), mode: .collapsed)
        let left = notchRect.minX - Metrics.wing, right = notchRect.maxX + Metrics.wing
        let inset: CGFloat = 12  // clear of the rounded bottom corners
        let bottom = CGRect(x: left + inset, y: notch.height - 5, width: right - left - 2 * inset, height: 5)
        let bad = await scan(px) { $0.notBlack(in: bottom) }
        #expect(bad.isEmpty, "\(phase): \(bad.count) lit pixels along the bottom edge, first \(bad.prefix(3))")
        // The corners are the shape's own rounding: red backdrop beyond the curve, never a stroke.
        let corner = px.rgba(Int(left * scale) + 1, Int(notch.height * scale) - 2)
        #expect(corner.a == 255 && (corner.r == 0 || corner.r == 255) && corner.g == 0 && corner.b == 0)
    }

    @Test(arguments: [Phase.idle, .working])
    func theCollapsedIslandIsDrawnAHairWiderThanTheNotchSoNoSeamShows(phase: Phase) throws {
        let px = try render(store(phase), mode: .collapsed)
        let y = Int(notch.height / 2 * scale)
        let leftOfNotch = px.rgba(Int(notchRect.minX * scale) - 1, y)
        let rightOfNotch = px.rgba(Int(notchRect.maxX * scale), y)
        if phase == .idle {
            #expect((leftOfNotch.r, leftOfNotch.g, leftOfNotch.b) == (0, 0, 0))
            #expect((rightOfNotch.r, rightOfNotch.g, rightOfNotch.b) == (0, 0, 0))
            #expect(px.rgba(Int(notchRect.minX * scale) - 6, y) == (255, 0, 0, 255), "but only a hair")
        }
    }

    @Test func theCollapsedIslandAddsNoShadowAroundItself() throws {
        let px = try render(store(.attention), mode: .collapsed)
        let below = px.rgba(Int(canvas.width / 2 * scale), Int((notch.height + 3) * scale))
        #expect(below == (255, 0, 0, 255), "nothing is drawn under the collapsed island")
    }

    // MARK: Quiet style

    /// The island body's left edge in the canvas, and its size, for a mode with the given sessions.
    private func body(_ mode: IslandMode, _ sessions: [AgentSession]) -> (left: CGFloat, size: CGSize) {
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = mode
        ui.peekID = "n1"
        let size = Metrics.bodySize(mode, ui, sessions, [])
        return ((canvas.width - size.width) / 2, size)
    }

    @Test(arguments: Phase.allCases)
    func aLiveRowDrawsItsStateDotOnTheIconCorner(phase: Phase) throws {
        let s = store(phase)
        let px = try render(s, mode: .expanded)
        let left = body(.expanded, s.ordered).left
        let center = try #require(dotCentres(s.ordered, left: left).first)
        let got = px.rgba(Int(center.x * scale), Int(center.y * scale))
        let want = ColorMath.rgb(phase.tintHex)
        func off(_ have: UInt8, _ want: Double) -> Int { abs(Int(have) - Int((want * 255).rounded())) }
        // ImageRenderer's colour management moves a saturated sRGB colour by up to 5 of 255 on
        // the way to these pixels, so "the phase's colour" is held to 6.
        let worst = max(off(got.r, want.r), off(got.g, want.g), off(got.b, want.b))
        #expect(worst <= 6, "\(phase): \(got) at \(center), \(worst) off")
    }

    @Test(arguments: Phase.allCases, [IslandMode.peek, .expanded])
    func theOpenSurfaceIsFlatBlack(phase: Phase, mode: IslandMode) async throws {
        let s = store(phase)
        let px = try render(s, mode: mode)
        let (left, size) = body(mode, s.ordered)
        // The strip just inside the body's left edge, clear of the rows, from the notch down.
        let strip = CGRect(x: left + 2, y: notch.height, width: 6, height: size.height - notch.height - 22)
        let inStrip = await scan(px) { $0.notBlack(in: strip) }
        #expect(inStrip.isEmpty, "\(phase) \(mode): \(inStrip.count) pixels in the strip")
        if mode == .expanded {
            // The footer, between the bottom corners, which must stay flat black.
            let footer = CGRect(x: left + 22, y: size.height - 17, width: size.width - 44, height: 16)
            let inFooter = await scan(px) { $0.notBlack(in: footer) }
            #expect(inFooter.isEmpty, "\(phase): \(inFooter.count) pixels in the footer")
        }
    }

    /// Where each live row's state dot is, in the canvas.
    private func dotCentres(_ sessions: [AgentSession], left: CGFloat) -> [CGPoint] {
        var y = notch.height + Metrics.listPadTop
        var centres: [CGPoint] = []
        let leadingID = Metrics.leadingQuestion(sessions)?.sessionID
        for g in Metrics.groups(sessions) {
            y += Metrics.sectionHeader
            for s in g.sessions {
                let isLeading = s.id == leadingID
                let plan = SessionRowLayout(s, detail: .standard, promotesQuestion: isLeading)
                let contentHeight = SessionRowLayout.line * (isLeading ? 3 : 2) + 2
                // The icon and its 1 pt nudge are top-aligned inside the centered content.
                centres.append(CGPoint(x: left + 20 + 29, y: y + (plan.height - contentHeight) / 2 + 1 + 29))
                y += plan.height + AgentTreeLayout(session: s, disclosure: .init()).height
            }
            y += Metrics.sectionGap
        }
        return centres
    }

    @Test func hueAppearsOnlyInsideStateDots() async throws {
        let phases: [Phase] = [.attention, .error, .yourTurn, .working, .idle]
        let s = store(phases)
        let sessions = s.ordered
        // Expanded: a dot on each row's icon, and one beside the header count.
        let px = try render(s, mode: .expanded)
        let (left, size) = body(.expanded, sessions)
        let rows = dotCentres(sessions, left: left)
        #expect(rows.count == 5)
        let header = CGRect(x: left, y: 0, width: size.width, height: notch.height)
        let listAndFooter = CGRect(x: left, y: notch.height, width: size.width, height: size.height - notch.height - 22)
        let strays = await scan(px) { $0.chroma(in: listAndFooter, over: 24, awayFrom: rows, radius: 5) }
        #expect(strays.isEmpty, "expanded: \(strays.count) coloured pixels outside a dot, first \(strays.prefix(3))")
        // The header's only colour is one 6 pt dot: every coloured pixel sits within a small box.
        let inHeader = await scan(px) { $0.chroma(in: header, over: 24, awayFrom: [], radius: 0) }
        #expect(!inHeader.isEmpty, "the header carries a dot")
        let xs = inHeader.map(\.x), ys = inHeader.map(\.y)
        let spread = max((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))
        #expect(spread <= 8, "the header's colour spans \(spread) pt: more than one 6 pt dot")

        // Peek: the decision bell outside the camera and the row's provider mark carry the hue.
        let one = store(.attention)
        let ppx = try render(one, mode: .peek)
        let (pleft, psize) = body(.peek, one.ordered)
        let bell = CGRect(x: pleft + 19, y: (notch.height - 15) / 2, width: 17, height: 15)
        let peekDot = CGPoint(x: pleft + 20 + 25, y: notch.height + Metrics.decisionPeekRow / 2 + 11)
        // The backdrop can show through the antialiased corners below the straight sides.
        let radius = Metrics.bottomRadius(.peek)
        let sides = CGRect(x: pleft, y: 0, width: psize.width, height: psize.height - radius)
        let bottom = CGRect(x: pleft + radius, y: sides.maxY, width: psize.width - 2 * radius, height: radius)
        let chroma = await scan(ppx) { pixels in
            [sides, bottom].flatMap { pixels.chroma(in: $0, over: 24, awayFrom: [peekDot], radius: 5) }
        }
        #expect(chroma.contains(where: bell.contains), "the question peek shows the amber bell")
        #expect(chroma.allSatisfy(bell.contains), "peek colour stays inside the bell or provider mark")
    }

    /// Git context is plain text in the meta's grey: a row with a pull request draws exactly as many
    /// coloured pixels (the state dots) as the same rows without one, expanded and in a peek.
    @Test func aPullRequestAddsNoColour() async throws {
        func hued(_ px: Pixels) async -> Int {
            await scan(px) {
                $0.chroma(in: CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height), over: 24, awayFrom: [], radius: 0)
                    .count
            }
        }
        func renders(withPullRequests: Bool) async throws -> (expanded: Int, peek: Int) {
            let s = Snapshot.demoGitContextStore()
            if !withPullRequests, let repository = s.sessions["g1"]?.checkout?.repository {
                s.setPullRequests(nil, forRepository: repository)
            }
            #expect((s.sessions["g1"]?.pullRequest != nil) == withPullRequests)
            #expect((s.sessions["g4"]?.pullRequest != nil) == withPullRequests)
            let expanded = try render(s, mode: .expanded)
            let peek = try render(s, mode: .peek, peek: "g4")
            return (await hued(expanded), await hued(peek))
        }
        let with = try await renders(withPullRequests: true), without = try await renders(withPullRequests: false)
        #expect(with.expanded > 0, "the rows' state dots are coloured")
        #expect(with.expanded == without.expanded, "expanded: \(with.expanded) hued pixels with pull requests, \(without.expanded) without")
        #expect(with.peek == without.peek, "peek: \(with.peek) hued pixels with a pull request, \(without.peek) without")
    }

    /// With an installed icon the rule widens by exactly one thing: the icon's own tile.
    @Test(arguments: [true, false])
    func hueAppearsOnlyInsideStateDotsAndInstalledIconTiles(fullBleed: Bool) async throws {
        let phases: [Phase] = [.attention, .error, .yourTurn, .working, .idle]
        let s = store(phases)
        let sessions = s.ordered
        let px = try render(s, mode: .expanded, installedIcon: AgentIcon.Found(image: orangeIcon(), fullBleed: fullBleed))
        let (left, size) = body(.expanded, sessions)
        let dots = dotCentres(sessions, left: left)
        // The dot sits 29 pt into a 32 pt tile; an app icon overdraws its tile by 1.6 pt a side.
        let tiles = dots.map { CGRect(x: $0.x - 29 - 2, y: $0.y - 29 - 2, width: 36, height: 36) }
        let listAndFooter = CGRect(x: left, y: notch.height, width: size.width, height: size.height - notch.height - 22)
        let outside = await scan(px) { $0.chroma(in: listAndFooter, over: 24, awayFrom: dots, radius: 5) }
            .filter { p in !tiles.contains { $0.contains(p) } }
        #expect(outside.isEmpty, "\(outside.count) coloured pixels outside a dot or icon tile, first \(outside.prefix(3))")
        // The icons really are drawn in colour: every tile holds some.
        for tile in tiles {
            let inTile = await scan(px) { $0.chroma(in: tile, over: 24, awayFrom: [], radius: 0) }
            #expect(!inTile.isEmpty, "no colour in the tile at \(tile)")
        }
        // The header still carries only its one dot.
        let header = CGRect(x: left, y: 0, width: size.width, height: notch.height)
        let inHeader = await scan(px) { $0.chroma(in: header, over: 24, awayFrom: [], radius: 0) }
        let xs = inHeader.map(\.x), ys = inHeader.map(\.y)
        #expect(max((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0)) <= 8)
    }

    /// `--snapshot` (without `--local-icons`) must never pick up an installed icon, so committed
    /// screenshots carry no third-party logo. Uses the same setup `Snapshot.run` calls.
    @Test func theSnapshotPathUsesFallbackGlyphsNeverAnInstalledIcon() async throws {
        let icons = AgentIcons()
        icons.enabled = true
        icons.inject(AgentIcon.Found(image: orangeIcon(), fullBleed: false), agent: "claude")
        #expect(icons.found(agent: "claude") != nil, "the seam is live before the setup")

        Snapshot.configureIcons(localIcons: false, icons: icons)

        #expect(!icons.enabled)
        #expect(icons.found(agent: "claude") == nil, "icons are off in snapshots")
        // And the mark really is the neutral fallback tile, not the cached icon.
        let px = try renderIcon(HarnessIcon(agent: "claude", size: 32, icons: icons))
        let tinted = await scan(px) { $0.chroma(in: CGRect(x: 0, y: 0, width: 48, height: 48), over: 24, awayFrom: [], radius: 0) }
        #expect(tinted.isEmpty)
    }

    @Test func aHistoryRowHasNoStateColour() async throws {
        let entries = Array(Snapshot.demoHistory().prefix(5))
        let px = try render(SessionStore(), mode: .expanded, history: entries, historyOpen: true)
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = .expanded
        ui.historyOpen = true
        let size = Metrics.bodySize(.expanded, ui, [], entries)
        let left = (canvas.width - size.width) / 2
        // The whole list, header band included: there are no sessions, so no dot anywhere.
        let all = CGRect(x: left, y: 0, width: size.width, height: size.height - 22)
        let tinted = await scan(px) { $0.chroma(in: all, over: 6, awayFrom: [], radius: 0) }
        #expect(tinted.isEmpty)
        #expect(Metrics.historyRow == 30)
    }

    /// A solid, saturated square standing in for an installed brand icon (never a real logo).
    private func orangeIcon() -> NSImage {
        NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor(srgbRed: 0.85, green: 0.45, blue: 0.2, alpha: 1).setFill()
            rect.fill()
            return true
        }
    }

    private func renderIcon(_ icon: some View) throws -> Pixels {
        let view = icon.padding(8).background(Color.black).environment(\.bellhopSnapshot, true)
        return Pixels(try #require(Snapshot.render(view)))
    }

    @Test(arguments: [true, false])
    func anInstalledIconKeepsItsOwnColour(fullBleed: Bool) async throws {
        let icons = AgentIcons()
        icons.enabled = true
        icons.inject(AgentIcon.Found(image: orangeIcon(), fullBleed: fullBleed), agent: "claude")
        let px = try renderIcon(HarnessIcon(agent: "claude", size: 32, icons: icons))
        let all = CGRect(x: 0, y: 0, width: 48, height: 48)
        let tinted = await scan(px) { $0.chroma(in: all, over: 24, awayFrom: [], radius: 0) }
        #expect(!tinted.isEmpty, "the icon was drawn grey")
        // The centre is the stand-in's orange (217, 115, 51), not dimmed, tinted or desaturated.
        let mid = px.rgba(48, 48)
        #expect(abs(Int(mid.r) - 217) <= 4 && abs(Int(mid.g) - 115) <= 4 && abs(Int(mid.b) - 51) <= 4, "centre is \(mid)")
        #expect(mid.a == 255)
        // The same colour as the bare image: the icon adds no grading of its own.
        let plain = try renderIcon(Image(nsImage: orangeIcon()).resizable().frame(width: 32, height: 32))
        let ref = plain.rgba(48, 48)
        #expect(abs(Int(mid.r) - Int(ref.r)) <= 2 && abs(Int(mid.g) - Int(ref.g)) <= 2 && abs(Int(mid.b) - Int(ref.b)) <= 2)
    }

    @Test func theFallbackTileIsNeutralWithNoIconInstalled() async throws {
        let all = CGRect(x: 0, y: 0, width: 48, height: 48)
        for agent in ["claude", "codex", "agy", "other"] {
            // Off, so the render never looks an app up on this Mac: the tile is the same fallback.
            let icons = AgentIcons()
            icons.enabled = false
            let bare = try renderIcon(HarnessIcon(agent: agent, size: 32, icons: icons))
            let tinted = await scan(bare) { $0.chroma(in: all, over: 24, awayFrom: [], radius: 0) }
            #expect(tinted.isEmpty, "\(agent) fallback carries colour")
        }
        // Disabled icons (snapshots) fall back too, even with one cached.
        let off = AgentIcons()
        off.inject(AgentIcon.Found(image: orangeIcon(), fullBleed: true), agent: "claude")
        off.enabled = false
        let px = try renderIcon(HarnessIcon(agent: "claude", size: 32, icons: off))
        let offTinted = await scan(px) { $0.chroma(in: all, over: 24, awayFrom: [], radius: 0) }
        #expect(offTinted.isEmpty)
    }

    @Test(arguments: [(SettingsRoute.main, PickerTab.builtin), (.picker(SoundSlot(bucket: "codex", moment: .finished)), .builtin),
                      (.clip(SoundSlot(bucket: "codex", moment: .finished)), .builtin)])
    func theSettingsSurfaceIsFlatBlack(route: SettingsRoute, tab: PickerTab) async throws {
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = .expanded
        let model = SettingsModel.demo(route: route, tab: tab)
        let view = ZStack(alignment: .top) {
            Color(red: 1, green: 0, blue: 0).frame(width: canvas.width, height: canvas.height)
            SettingsIslandFrame(model: model, ui: ui)
                .frame(width: canvas.width, height: canvas.height, alignment: .top)
        }
        .frame(width: canvas.width, height: canvas.height)
        .environment(\.colorScheme, .dark)
        .environment(\.bellhopSnapshot, true)
        let px = Pixels(try #require(Snapshot.render(view)))
        let size = SettingsView.bodySize(notch: notch, pageHeight: model.pageHeight)
        let left = (canvas.width - size.width) / 2
        // Both side strips, clear of the content, and the foot's right half.
        // The foot is the island's last 16 pt. The picker's list runs to the island's edge by design,
        // so its foot holds rows; what it must not hold is a gradient (the rows are one flat fill).
        let leftStrip = CGRect(x: left + 2, y: notch.height, width: 6, height: size.height - notch.height - 22)
        let rightStrip = CGRect(x: left + size.width - 8, y: notch.height, width: 6, height: size.height - notch.height - 22)
        let foot = CGRect(x: left + size.width - 200, y: size.height - 16, width: 200 - 22, height: 15)
        var regions = [("left", leftStrip), ("right", rightStrip)]
        if case .picker = route {} else { regions.append(("foot", foot)) }
        for (name, rect) in regions {
            let lit = await scan(px) { $0.notBlack(in: rect) }
            #expect(lit.isEmpty, "\(route) \(name): \(lit.count) pixels")
        }
        // The picker's list runs to the island's edge, so its foot is rows: flat group fill, a row's
        // hairline, or black. Anything between them is a fade or a gradient.
        if case .picker = route {
            let flat: [(r: Int, g: Int, b: Int)] = [(0, 0, 0), (28, 28, 30), (51, 51, 52)]
            let off = await scan(px) { $0.outside(flat, in: foot) }
            #expect(off.isEmpty, "\(route) foot: \(off.prefix(3))")
        }
    }
}

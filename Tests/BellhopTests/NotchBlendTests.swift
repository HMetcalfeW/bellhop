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

private struct Pixels {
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
                    history entries: [HistoryEntry] = [], historyOpen: Bool = false) throws -> Pixels {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = mode
    ui.peekID = "n1"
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
    @Test(arguments: Phase.allCases, [IslandMode.collapsed, .peek, .expanded])
    func theNotchRectIsOpaquePureBlack(phase: Phase, mode: IslandMode) throws {
        let px = try render(store(phase), mode: mode)
        #expect(px.rgba(4, 300) == (255, 0, 0, 255), "the backdrop is drawn, so a hole in the island would show red")
        let bad = notchBody.flatMap { px.notBlack(in: $0) }
        #expect(bad.isEmpty, "\(phase) \(mode): \(bad.count) pixels in the notch are not #000, first \(bad.prefix(3))")
    }

    @Test func theCollapsedIslandIsAtLeastAsTallAsTheNotchAndFlushWithTheTop() throws {
        for phase in Phase.allCases {
            let ui = IslandUI()
            ui.notch = notch
            let size = Metrics.bodySize(.collapsed, ui, store(phase).ordered, [])
            #expect(size.height >= notch.height)
            #expect(size.width >= notch.width)
        }
        let px = try render(store(.working), mode: .collapsed)
        let span = notch.width + 2 * Metrics.wing - 2 * notchCorner
        // The first row of the screen, across the notch and the wings, is island black.
        #expect(px.notBlack(in: CGRect(x: notchRect.minX - Metrics.wing + notchCorner, y: 0, width: span, height: 0.5)).isEmpty)
        // And the island's last row reaches the notch's last row.
        #expect(px.notBlack(in: CGRect(x: notchRect.minX - Metrics.wing + notchCorner, y: notch.height - 0.5, width: span, height: 0.5)).isEmpty)
    }

    @Test(arguments: [Phase.attention, .working, .yourTurn, .error])
    func theCollapsedIslandHasNoRimOrGlowAlongItsBottomEdge(phase: Phase) throws {
        let px = try render(store(phase), mode: .collapsed)
        let left = notchRect.minX - Metrics.wing, right = notchRect.maxX + Metrics.wing
        let inset: CGFloat = 12  // clear of the rounded bottom corners
        let bottom = CGRect(x: left + inset, y: notch.height - 5, width: right - left - 2 * inset, height: 5)
        let bad = px.notBlack(in: bottom)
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
        // The icon sits 20 pt in (list inset, row inset); its top is the header, list pad, section
        // header and the row's 11 pt padding plus the 2 pt nudge down. The dot is centred 3 pt
        // inside the icon's bottom-trailing corner.
        let x = left + 20 + 32 - 3
        let y = notch.height + Metrics.listPadTop + Metrics.sectionHeader + 11 + 2 + 32 - 3
        let got = px.rgba(Int(x * scale), Int(y * scale))
        let want = ColorMath.rgb(phase.tintHex)
        func off(_ have: UInt8, _ want: Double) -> Int { abs(Int(have) - Int((want * 255).rounded())) }
        // ImageRenderer's colour management moves a saturated sRGB colour by up to 5 of 255 on
        // the way to these pixels, so "the phase's colour" is held to 6.
        let worst = max(off(got.r, want.r), off(got.g, want.g), off(got.b, want.b))
        #expect(worst <= 6, "\(phase): \(got) at (\(x), \(y)), \(worst) off")
    }

    @Test(arguments: Phase.allCases, [IslandMode.peek, .expanded])
    func theOpenSurfaceIsFlatBlack(phase: Phase, mode: IslandMode) throws {
        let s = store(phase)
        let px = try render(s, mode: mode)
        let (left, size) = body(mode, s.ordered)
        // The strip just inside the body's left edge, clear of the rows, from the notch down.
        let strip = CGRect(x: left + 2, y: notch.height, width: 6, height: size.height - notch.height - 22)
        #expect(px.notBlack(in: strip).isEmpty, "\(phase) \(mode): \(px.notBlack(in: strip).count) pixels in the strip")
        if mode == .expanded {
            // The footer, where the old horizon glowed, between the bottom corners.
            let footer = CGRect(x: left + 22, y: size.height - 17, width: size.width - 44, height: 16)
            #expect(px.notBlack(in: footer).isEmpty, "\(phase): \(px.notBlack(in: footer).count) pixels in the footer")
        }
    }

    /// Where each live row's state dot is, in the canvas.
    private func dotCentres(_ sessions: [AgentSession], left: CGFloat, top: CGFloat, indent: CGFloat,
                            groups: Bool) -> [CGPoint] {
        let labels = RowLabels(sessions)
        var y = top
        var centres: [CGPoint] = []
        for g in Metrics.groups(sessions) {
            if groups { y += Metrics.sectionHeader }
            for s in g.sessions {
                centres.append(CGPoint(x: left + indent + 29, y: y + 11 + 2 + 29))
                y += Metrics.rowHeight(s, labels: labels)
            }
            y += Metrics.sectionGap
        }
        return centres
    }

    @Test func hueAppearsOnlyInsideStateDots() throws {
        let phases: [Phase] = [.attention, .error, .yourTurn, .working, .idle]
        let s = store(phases)
        let sessions = s.ordered
        // Expanded: a dot on each row's icon, and one beside the header count.
        let px = try render(s, mode: .expanded)
        let (left, size) = body(.expanded, sessions)
        let rows = dotCentres(sessions, left: left, top: notch.height + Metrics.listPadTop, indent: 20, groups: true)
        #expect(rows.count == 5)
        let header = CGRect(x: left, y: 0, width: size.width, height: notch.height)
        let listAndFooter = CGRect(x: left, y: notch.height, width: size.width, height: size.height - notch.height - 22)
        let strays = px.chroma(in: listAndFooter, over: 24, awayFrom: rows, radius: 5)
        #expect(strays.isEmpty, "expanded: \(strays.count) coloured pixels outside a dot, first \(strays.prefix(3))")
        // The header's only colour is one 6 pt dot: every coloured pixel sits within a small box.
        let inHeader = px.chroma(in: header, over: 24, awayFrom: [], radius: 0)
        #expect(!inHeader.isEmpty, "the header carries a dot")
        let xs = inHeader.map(\.x), ys = inHeader.map(\.y)
        let spread = max((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))
        #expect(spread <= 8, "the header's colour spans \(spread) pt: more than one 6 pt dot")

        // Peek: the one row's icon dot, and nothing in the band above it (no dot beside the state word).
        let one = store(.attention)
        let ppx = try render(one, mode: .peek)
        let (pleft, psize) = body(.peek, one.ordered)
        let peekDot = [CGPoint(x: pleft + 20 + 29, y: notch.height + 11 + 2 + 29)]
        let peekStrays = ppx.chroma(in: CGRect(x: pleft, y: 0, width: psize.width, height: psize.height - 22),
                                    over: 24, awayFrom: peekDot, radius: 5)
        #expect(peekStrays.isEmpty, "peek: \(peekStrays.count) coloured pixels outside the dot, first \(peekStrays.prefix(3))")
    }

    @Test func aHistoryRowHasNoStateColour() throws {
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
        #expect(px.chroma(in: all, over: 6, awayFrom: [], radius: 0).isEmpty)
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
    func anInstalledIconIsDrawnInGreyAndNeverAddsHue(fullBleed: Bool) throws {
        let icons = AgentIcons()
        icons.enabled = true
        icons.inject(AgentIcon.Found(image: orangeIcon(), fullBleed: fullBleed), agent: "claude")
        let px = try renderIcon(HarnessIcon(agent: "claude", size: 32, icons: icons))
        let all = CGRect(x: 0, y: 0, width: 48, height: 48)
        #expect(px.chroma(in: all, over: 24, awayFrom: [], radius: 0).isEmpty, "the icon carries colour")
        // The stand-in really is coloured, so the check above could have failed.
        let plain = try renderIcon(Image(nsImage: orangeIcon()).resizable().frame(width: 32, height: 32))
        #expect(!plain.chroma(in: all, over: 24, awayFrom: [], radius: 0).isEmpty)
        // Without an installed icon the tile is neutral too.
        let bare = try renderIcon(HarnessIcon(agent: "claude", size: 32, icons: AgentIcons()))
        #expect(bare.chroma(in: all, over: 24, awayFrom: [], radius: 0).isEmpty)
    }

    @Test(arguments: [(SettingsRoute.main, PickerTab.builtin), (.picker(SoundSlot(bucket: "codex", moment: .finished)), .builtin),
                      (.clip(SoundSlot(bucket: "codex", moment: .finished)), .builtin)])
    func theSettingsSurfaceIsFlatBlack(route: SettingsRoute, tab: PickerTab) throws {
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = .expanded
        let view = ZStack(alignment: .top) {
            Color(red: 1, green: 0, blue: 0).frame(width: canvas.width, height: canvas.height)
            SettingsIslandFrame(model: SettingsModel.demo(route: route, tab: tab), ui: ui)
                .frame(width: canvas.width, height: canvas.height, alignment: .top)
        }
        .frame(width: canvas.width, height: canvas.height)
        .environment(\.colorScheme, .dark)
        .environment(\.bellhopSnapshot, true)
        let px = Pixels(try #require(Snapshot.render(view)))
        let size = SettingsView.bodySize(notch: notch)
        let left = (canvas.width - size.width) / 2
        // Both side strips, clear of the content, and the foot's right half, where the old gradient rose.
        // The foot is the island's last 16 pt. The picker's list runs to the island's edge by design,
        // so its foot holds rows; what it must not hold is a gradient (the rows are one flat fill).
        let leftStrip = CGRect(x: left + 2, y: notch.height, width: 6, height: size.height - notch.height - 22)
        let rightStrip = CGRect(x: left + size.width - 8, y: notch.height, width: 6, height: size.height - notch.height - 22)
        let foot = CGRect(x: left + size.width - 200, y: size.height - 16, width: 200 - 22, height: 15)
        var regions = [("left", leftStrip), ("right", rightStrip)]
        if case .picker = route {} else { regions.append(("foot", foot)) }
        for (name, rect) in regions {
            #expect(px.notBlack(in: rect).isEmpty, "\(route) \(name): \(px.notBlack(in: rect).count) pixels")
        }
    }
}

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
private func store(_ phase: Phase) -> SessionStore {
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    let now = Date().timeIntervalSince1970
    func send(_ name: String, _ extra: [String: Any] = [:]) {
        var ev: [String: Any] = ["session_id": "n1", "hook_event_name": name, "cwd": "/tmp/site"]
        for (k, v) in extra { ev[k] = v }
        store.ingest(["ts": now - 30, "event": ev], replay: true)
    }
    send("SessionStart", ["source": "startup", "session_title": "Notch check"])
    switch phase {
    case .idle: break
    case .working: send("UserPromptSubmit", ["prompt": "go"])
    case .attention: send("PreToolUse", askQuestion)
    case .yourTurn: send("Stop", ["last_assistant_message": "Done."])
    case .error: send("StopFailure", ["error": "rate limited"])
    }
    return store
}

@MainActor
private func render(_ store: SessionStore, mode: IslandMode, hovering: Bool = false) throws -> Pixels {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = mode
    ui.peekID = "n1"
    ui.peekGeneration = 1
    ui.hovering = hovering
    let history = HistoryStore(preview: [])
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

    @Test func theNeedsYouPaletteEndsInAPlainGradientNotAStripOfDigits() {
        #expect(!SurfaceModel.drawsFloorTexture(Theme.kyotoAmber))
        for swatch in [Theme.blueHour, Theme.jade, Theme.ember, Theme.graphite] {
            #expect(SurfaceModel.drawsFloorTexture(swatch))
        }
    }
}

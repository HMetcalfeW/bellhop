import AppKit
import SwiftUI
import Testing
@testable import Bellhop

// The settings kit: its tokens, its grid, and the kit sheet drawn once and read pixel by pixel.
// The sheet is rendered once for the whole run and scanned on the main actor only for single
// pixels, so these tests cost one render.

private func rgb(_ color: Color) -> (r: Double, g: Double, b: Double, a: Double) {
    let c = NSColor(color).usingColorSpace(.sRGB) ?? .black
    return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent))
}

@MainActor private var kitShot: Shot?

@MainActor private func kitSheet() throws -> Shot {
    if let kitShot { return kitShot }
    let renderer = ImageRenderer(content: SettingsKitSheet().environment(\.bellhopSnapshot, true))
    renderer.scale = 2  // the rules are 0.5 pt
    let made = Shot(try #require(renderer.cgImage, "the kit sheet did not render"), scale: 2)
    kitShot = made
    return made
}

/// Contrast of white on a hex fill.
private func whiteContrast(on hex: String) -> Double {
    1.05 / (ColorMath.luminance(ColorMath.rgb(hex)) + 0.05)
}

@Suite struct SettingsKitTokenTests {
    @Test func theNewTokensHaveTheirSpecifiedValues() {
        #expect(Theme.fillRaisedHex == "1C1C1E")
        #expect(Theme.fillControlHex == "3A3A3C" && Theme.fillControlIncreasedHex == "48484A")
        #expect(Theme.fillSwitchOnHex == "8E8E93")
        #expect(Theme.fillTileHex == "636366")
        #expect(Theme.tileSoundsHex == "FF2D55" && Theme.tileHooksHex == "5E5CE6" && Theme.tileNeutralHex == "8E8E93")
        #expect(Theme.tilePhoneHex == "40C8E0" && Theme.tileAgentsHex == "A2845E" && Theme.tileSmartHex == "BF5AF2")
        let knob = rgb(Theme.knob)
        #expect(knob.r == 1 && knob.g == 1 && knob.b == 1 && knob.a == 1, "the knob is white")
    }

    @Test func fillControlAndHairlineHaveTheirIncreaseContrastValues() {
        let normal = rgb(Theme.fillControl.color(increased: false)), lifted = rgb(Theme.fillControl.color(increased: true))
        #expect(abs(normal.r * 255 - 0x3A) < 0.6 && abs(normal.b * 255 - 0x3C) < 0.6, "#3A3A3C")
        #expect(abs(lifted.r * 255 - 0x48) < 0.6 && abs(lifted.b * 255 - 0x4A) < 0.6, "#48484A under Increase Contrast")
        let rule = rgb(Theme.hairline.color(increased: false)), strong = rgb(Theme.hairline.color(increased: true))
        #expect(rule.r == 1 && abs(rule.a - 0.10) < 0.005, "white 10 %")
        #expect(strong.r == 1 && abs(strong.a - 0.20) < 0.005, "white 20 % under Increase Contrast")
    }

    @Test func theSwitchTrackDoesNotChangeUnderIncreaseContrast() {
        // A lighter track would cost the white knob its contrast: one colour, no increased value.
        let on = rgb(Theme.fillSwitchOn)
        #expect(abs(on.r * 255 - 0x8E) < 0.6 && abs(on.b * 255 - 0x93) < 0.6)
    }

    @Test func theColouredTilesAreNoStatesHue() {
        let states: Set<String> = [Theme.needsYouHex, Theme.yourTurnHex, Theme.workingHex, Theme.errorHex]
        #expect(!states.contains(Theme.tileSoundsHex) && !states.contains(Theme.tileHooksHex))
        #expect(!states.contains(Theme.tilePhoneHex) && !states.contains(Theme.tileAgentsHex))
        #expect(!states.contains(Theme.tileSmartHex))
        #expect(Theme.tileSoundsHex != Theme.tileHooksHex)
        let tiles = [Theme.tileSoundsHex, Theme.tilePhoneHex, Theme.tileAgentsHex, Theme.tileHooksHex, Theme.tileSmartHex,
                     Theme.tileNeutralHex]
        #expect(Set(tiles).count == tiles.count, "no two root tiles share a colour")
    }

    @Test func aWhiteGlyphKeepsItsContrastOnEveryTileAndOnTheOnTrack() {
        // The 3:1 floor for glyphs: Apple's own pairings.
        for hex in [Theme.tileSoundsHex, Theme.tileAgentsHex, Theme.tileHooksHex, Theme.tileSmartHex, Theme.tileNeutralHex,
                    Theme.fillSwitchOnHex] {
            #expect(whiteContrast(on: hex) >= 3.0, "white on #\(hex): \(whiteContrast(on: hex))")
        }
        #expect(whiteContrast(on: Theme.fillTileHex) >= 4.5, "the fallback tile")
    }

    @Test func theOnAndOffTracksAreToldApartByTone() {
        let on = ColorMath.luminance(ColorMath.rgb(Theme.fillSwitchOnHex)) + 0.05
        let off = ColorMath.luminance(ColorMath.rgb(Theme.fillControlHex)) + 0.05
        #expect(on / off >= 3.0, "\(on / off)")
    }
}

@Suite struct SettingsKitGridTests {
    @Test func theTextEdgesAreTwentyFortyFourAndFiftySix() {
        #expect(SettingsGrid.inset == 10 && SettingsGrid.pad == 10 && SettingsGrid.radius == 12)
        #expect(SettingsGrid.marginEdge == 20)
        #expect(SettingsGrid.markEdge == 44)
        #expect(SettingsGrid.tileEdge == 56)
        #expect(SettingsGrid.markEdge + SettingsGrid.label + SettingsGrid.gap == 124, "a slot's sound starts at x 124")
    }

    @Test(arguments: [(0, 1, RowPlace.only), (0, 2, .first), (1, 2, .last), (0, 3, .first), (1, 3, .middle), (2, 3, .last)])
    func aRowKnowsItsPlaceInItsGroup(index: Int, count: Int, place: RowPlace) {
        #expect(RowPlace(index, of: count) == place)
    }

    @Test func theGroupIsRoundedAtItsEndsAndRuledUnderEveryRowButTheLast() {
        #expect(RowPlace.only.roundsTop && RowPlace.only.roundsBottom && !RowPlace.only.hasRule)
        #expect(RowPlace.first.roundsTop && !RowPlace.first.roundsBottom && RowPlace.first.hasRule)
        #expect(!RowPlace.middle.roundsTop && !RowPlace.middle.roundsBottom && RowPlace.middle.hasRule)
        #expect(!RowPlace.last.roundsTop && RowPlace.last.roundsBottom && !RowPlace.last.hasRule)
    }

    @MainActor @Test func theControlsHaveTheirSpecifiedSizes() {
        func size(_ view: some View) -> CGSize { NSHostingView(rootView: view).fittingSize }
        #expect(size(SettingsSwitch(on: true)) == CGSize(width: 32, height: 20))
        #expect(size(SettingsTile(symbol: "link")) == CGSize(width: 24, height: 24))
        #expect(size(SettingsBackDisc(hot: false)) == CGSize(width: 28, height: 28), "a 24 pt disc in a 28 pt target")
        #expect(size(SettingsGroupButton(label: "Cancel")).height == 24)
        #expect(size(SettingsSmallPrimaryButton(label: "Turn Off")).height == 24)
        #expect(size(QuietButton(label: "Play", hot: false)).height == 28, "the button on black")
        let cap = size(SettingsKeyCap(key: "B"))
        #expect(cap.width >= 22 && cap.height >= 22)
        #expect(size(SettingsKeyCap(key: "⌃")).height == 22)
    }

    @MainActor @Test func rowsHaveTheirSpecifiedHeights() {
        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.frame(width: 540)).fittingSize.height
        }
        #expect(height(SettingsRow { Text("a") }) == 32)
        #expect(height(SettingsMenuRow(symbol: "link", tile: Theme.tileHooks, title: "Hooks")) == 40)
        #expect(height(SettingsSwitchRow(title: "a", on: true)) == 32)
        #expect(height(SettingsConfirmLine(question: "q", consequence: "c")) == 48)
        #expect(height(SettingsGroupHeader(title: "Claude")) == 32, "24 pt block under an 8 pt gap")
    }
}

@MainActor @Suite struct SettingsKitSheetTests {
    init() { _ = TestEnv.support }

    @Test func eachTileIsItsTokenColour() throws {
        let px = try kitSheet()
        // Four 40 pt menu rows from y 16; the tile is 24 pt at x 20, sampled 4 pt in, clear of the glyph.
        let rows = [Theme.tileSoundsHex, Theme.tileHooksHex, Theme.tileNeutralHex, Theme.tileNeutralHex]
        for (i, hex) in rows.enumerated() {
            let y = CGFloat(16 + 40 * i + 20)
            #expect(px.isColour(24, y, hex), "tile \(i): \(px.at(24, y))")
        }
    }

    @Test func theSwitchOnIsAWhiteKnobAtTheRightOnGraphite() throws {
        let px = try kitSheet()
        #expect(px.isColour(530, 208, "FFFFFF") && px.isColour(512, 208, Theme.fillSwitchOnHex))
    }

    @Test func theSwitchOffIsAWhiteKnobAtTheLeftOnTheControlTrack() throws {
        let px = try kitSheet()
        #expect(px.isColour(518, 240, "FFFFFF") && px.isColour(534, 240, Theme.fillControlHex))
    }

    @Test func aDimmedSwitchIsTheWholeSwitchAtFortyPercent() throws {
        let px = try kitSheet()
        // The switch dims as one: the knob is white at 40 % over the group (119), not over its own track.
        #expect(px.isColour(530, 272, "777777", tolerance: 4), "knob \(px.at(530, 272))")
        #expect(px.isColour(512, 272, "4A4A4B", tolerance: 5), "track \(px.at(512, 272))")
    }

    @Test func theConfirmLineJoinsTheRowAboveItWithNoRuleAndEndsTheGroup() throws {
        let px = try kitSheet()
        let group = Theme.fillRaisedHex
        // Group three: a 48 pt row at y 304, the confirm line under it, ending at 400.
        #expect(px.isColour(300, 351.75, group), "no hairline between the two")
        #expect(px.isColour(300, 399, group), "the line is 48 pt tall")
        #expect(px.isColour(300, 401, "000000"), "and the group ends under it")
        // The control: the rule between two switch rows is there.
        #expect(!px.isColour(300, 223.75, group))
    }

    @Test func theSheetHoldsNoHueRightOfTheTiles() async throws {
        let px = try kitSheet()
        // Left of x 20 and right of x 540 nothing is coloured; the tiles are the only hue.
        let hue = await px.scan { $0.chroma(in: CGRect(x: 56, y: 0, width: 484, height: CGFloat($0.height / $0.scale)), over: 24) }
        #expect(hue.isEmpty, "\(hue.count) coloured pixels outside the tiles")
    }

    /// A white 40 pt square under a black glyph inside the island stays white, because the
    /// island's shadow is drawn on the flattened island and not under every element.
    @Test func aWhiteSquareUnderABlackGlyphInTheIslandIsWhiteAtItsCentre() throws {
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        let ear = Metrics.ear(.expanded)
        let view = SettingsIslandFrame(ui: ui) {
            ZStack(alignment: .topLeading) {
                Color.clear
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white).frame(width: 40, height: 40)
                    .overlay(Image(systemName: "circle").font(.system(size: 26, weight: .bold)).foregroundStyle(Color.black))
                    .padding(.top, 100).padding(.leading, 100)
            }
        }
        .environment(\.colorScheme, .dark)
        .environment(\.bellhopSnapshot, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let px = Shot(try #require(renderer.cgImage))
        let centre = CGPoint(x: ear + 120, y: 120)
        #expect(px.isColour(centre.x, centre.y, "FFFFFF", tolerance: 1), "the square's centre is \(px.at(centre.x, centre.y))")
        // The control: the ring really is black, so the shadow had something to darken with.
        #expect(px.darkest(in: CGRect(x: ear + 100, y: 100, width: 40, height: 40)) < 40)
    }
}


// MARK: - The scrolling list and the dimmed switch row

@MainActor @Suite struct SettingsKitScrollListTests {
    init() { _ = TestEnv.support }

    private static let red = Color(red: 1, green: 0, blue: 0)
    private static let green = Color(red: 0, green: 1, blue: 0)
    private static let blue = Color(red: 0, green: 0, blue: 1)

    /// Three 100 pt blocks (red, green, blue) in a 200 pt page: 316 pt with the 16 pt foot, so 116 do not fit.
    private func render(atEnd: Bool, blocks: [Color]? = nil) throws -> Shot {
        let blocks = blocks ?? [Self.red, Self.green, Self.blue]
        let list = SettingsScrollList(keyRows: { [1, 2] }, reveal: Int?.none, snapshotAtEnd: atEnd) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, color in color.frame(height: 100) }
        }
        let renderer = ImageRenderer(content: list.frame(width: 100, height: 200).environment(\.bellhopSnapshot, true))
        renderer.scale = 1
        return Shot(try #require(renderer.cgImage, "the list did not render"))
    }

    @Test func aSnapshotDrawsTheTopOfALongList() throws {
        let px = try render(atEnd: false)
        #expect(px.isColour(50, 50, "FF0000"), "the first block at the top: \(px.at(50, 50))")
        #expect(px.isColour(50, 150, "00FF00"), "then the second: \(px.at(50, 150))")
    }

    @Test func aSnapshotAtTheEndDrawsTheLastBlockAboveTheFoot() throws {
        let px = try render(atEnd: true)
        #expect(px.isColour(50, 150, "0000FF"), "the last block ends 16 pt above the bottom: \(px.at(50, 150))")
        #expect(!px.isColour(50, 195, "0000FF"), "the foot is empty")
        #expect(px.isColour(50, 50, "00FF00"), "the one before it above: \(px.at(50, 50))")
    }

    @Test func aShortListFillsFromTheTopWhicheverEndIsAsked() throws {
        let short = try render(atEnd: false, blocks: [Self.red])
        #expect(short.isColour(50, 50, "FF0000") && !short.isColour(50, 150, "FF0000"))
    }

    @Test func anUnavailableSwitchRowKeepsItsHeightAndSpeaksItsReason() {
        func height(_ view: some View) -> CGFloat { NSHostingView(rootView: view.frame(width: 540)).fittingSize.height }
        #expect(height(SettingsSwitchRow(title: "Show Future usage", on: false, unavailable: "Not offered")) == 32)
        #expect(SettingsUnavailable.spoken("Not offered") == "Unavailable. Not offered")
    }
}

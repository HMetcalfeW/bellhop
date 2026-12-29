import AppKit
import Testing
@testable import Bellhop

/// Which display the island lives on, how it is presented there, and where the panel goes under a
/// menu bar item.
@Suite struct DisplayGeometryTests {
    /// A 14-inch laptop panel: 1512 x 982, a 200 pt housing at the top centre, a 37 pt menu bar.
    static let notchLaptop = DisplayInfo(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
        safeAreaTop: 37, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656
    )
    /// An older laptop panel: 1440 x 900, a 24 pt menu bar, no housing.
    static let plainLaptop = DisplayInfo(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876)
    )
    /// An external monitor to the right of and below the laptop.
    static let external = DisplayInfo(
        frame: CGRect(x: 1440, y: -540, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1440, y: -540, width: 2560, height: 1416)
    )
    /// A notched panel mirrored onto another display: one entry, with no safe area.
    static let mirroredNotchPanel = DisplayInfo(
        frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1056),
        safeAreaTop: 0, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656
    )
    private var notchLaptop: DisplayInfo { Self.notchLaptop }
    private var plainLaptop: DisplayInfo { Self.plainLaptop }
    private var external: DisplayInfo { Self.external }

    /// The number is what tells two displays apart at the same coordinates. A machine with no screen
    /// has none to read.
    @MainActor @Test func aRealScreenCarriesTheSystemsNumberForIt() {
        let ids = NSScreen.screens.map { DisplayInfo($0).id }
        #expect(!ids.contains(nil))
        #expect(Set(ids).count == ids.count)
    }

    // MARK: chooseScreen

    @Test func aNotchLaptopAloneIsChosen() {
        #expect(DisplayGeometry.chooseScreen(screens: [notchLaptop]) == 0)
    }

    @Test func aNoNotchLaptopAloneIsChosen() {
        #expect(DisplayGeometry.chooseScreen(screens: [plainLaptop]) == 0)
    }

    @Test func theNotchWinsOverAnExternalDisplayWhateverTheOrder() {
        #expect(DisplayGeometry.chooseScreen(screens: [notchLaptop, external]) == 0)
        // The external display carries the menu bar (first) and the laptop is second: the notch still wins.
        #expect(DisplayGeometry.chooseScreen(screens: [external, notchLaptop]) == 1)
    }

    @Test func withNoNotchTheMenuBarDisplayWinsNotTheOneWithFocus() {
        // `NSScreen.main` follows keyboard focus; the first screen is the menu bar's.
        #expect(DisplayGeometry.chooseScreen(screens: [plainLaptop, external]) == 0)
        #expect(DisplayGeometry.chooseScreen(screens: [external, plainLaptop]) == 0)
    }

    @Test func aClosedLidLeavesTheExternalDisplay() {
        #expect(DisplayGeometry.chooseScreen(screens: [external]) == 0)
    }

    @Test func zeroScreensChooseNothingSoTheGeometryIsKept() {
        #expect(DisplayGeometry.chooseScreen(screens: []) == nil)
    }

    @Test func aSafeAreaWithoutMenuBarGapsIsNotANotch() {
        // An inset with no auxiliary areas (a display that only reserves space) has no housing to centre on.
        var odd = plainLaptop
        odd.safeAreaTop = 20
        #expect(!odd.hasNotch)
        #expect(DisplayGeometry.chooseScreen(screens: [odd, notchLaptop]) == 1)
    }

    // MARK: Presentation

    @Test func aNotchedDisplayIsPresentedAsTheNotchIsland() {
        let p = DisplayGeometry.placement(on: notchLaptop)
        #expect(p.presentation == .notch && p.hasNotch)
        #expect(p.notch == CGSize(width: 200, height: 37))
        #expect(p.centerX == 756)
        #expect(p.top == 982)
    }

    @Test func aDisplayWithoutANotchGetsAMenuBarItem() {
        let p = DisplayGeometry.placement(on: plainLaptop)
        #expect(p.presentation == .statusItem && !p.hasNotch)
        #expect(p.notch == CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight))
        // The fallback when the item has no frame: centred, under the menu bar.
        #expect(p.centerX == 720)
        #expect(p.top == 876)
    }

    @Test(arguments: [
        ("a notch laptop alone", [DisplayGeometryTests.notchLaptop], Presentation.notch),
        ("a plain laptop alone", [DisplayGeometryTests.plainLaptop], .statusItem),
        ("a laptop with a notch and an external display", [DisplayGeometryTests.notchLaptop, DisplayGeometryTests.external], .notch),
        ("the external display first, the notch laptop second", [DisplayGeometryTests.external, DisplayGeometryTests.notchLaptop], .notch),
        ("a closed lid with an external display only", [DisplayGeometryTests.external], .statusItem),
        ("a notched panel mirrored to a monitor", [DisplayGeometryTests.mirroredNotchPanel], .statusItem),
    ])
    func theModeFollowsTheChosenScreen(name: String, screens: [DisplayInfo], expected: Presentation) throws {
        let index = try #require(DisplayGeometry.chooseScreen(screens: screens), Comment(rawValue: name))
        #expect(DisplayGeometry.placement(on: screens[index]).presentation == expected, Comment(rawValue: name))
    }

    @Test func aMirroredNotchedPanelHasNoNotchToSitOn() {
        let mirrored = Self.mirroredNotchPanel
        #expect(!mirrored.hasNotch, "the auxiliary areas alone are not a housing: the safe area is zero")
        #expect(DisplayGeometry.chooseScreen(screens: [mirrored]) == 0)
    }

    // MARK: Anchoring under the menu bar item

    private let panel = Metrics.panelSize(notch: CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight))
    private let bodyWidth = Metrics.expandedWidth + 2 * Metrics.ear(.expanded)

    private func under(_ anchor: CGRect, on displays: [DisplayInfo]) -> CGRect? {
        DisplayGeometry.anchoredFrame(anchor: anchor, panel: panel, bodyWidth: bodyWidth, displays: displays)
    }

    @Test func theIslandIsCentredUnderTheItemWithItsTopAtTheBottomOfTheMenuBar() throws {
        let anchor = CGRect(x: 700, y: 876, width: 40, height: 24)
        let frame = try #require(under(anchor, on: [plainLaptop]))
        #expect(frame.midX == anchor.midX)
        #expect(frame.maxY == 876)
        #expect(frame.size == panel)
    }

    @Test func anItemAtTheRightEdgeKeepsTheIslandOnScreen() throws {
        let anchor = CGRect(x: 1380, y: 876, width: 40, height: 24)
        let frame = try #require(under(anchor, on: [plainLaptop]))
        let bodyRight = frame.midX + bodyWidth / 2
        #expect(bodyRight == plainLaptop.frame.maxX - DisplayGeometry.edgeMargin)
        #expect(frame.midX < anchor.midX)
    }

    @Test func anItemAtTheLeftEdgeKeepsTheIslandOnScreen() throws {
        let anchor = CGRect(x: 2, y: 876, width: 40, height: 24)
        let frame = try #require(under(anchor, on: [plainLaptop]))
        #expect(frame.midX - bodyWidth / 2 == plainLaptop.frame.minX + DisplayGeometry.edgeMargin)
    }

    @Test func anItemOnAnExternalDisplayAnchorsOnThatDisplay() throws {
        let anchor = CGRect(x: 3000, y: -540 + 1416, width: 40, height: 24)
        let frame = try #require(under(anchor, on: [plainLaptop, external]))
        #expect(frame.midX == anchor.midX)
        #expect(frame.maxY == CGFloat(876))
        // The same x on the laptop alone has no display to hold it.
        #expect(under(anchor, on: [plainLaptop]) == nil)
    }

    @Test func aHiddenMenuBarPutsTheTopAtTheScreenTop() throws {
        // With the bar auto-hidden the item's window sits above the screen.
        var hidden = plainLaptop
        hidden.visibleFrame = hidden.frame
        let anchor = CGRect(x: 700, y: 900, width: 40, height: 24)
        let frame = try #require(under(anchor, on: [hidden]))
        #expect(frame.maxY == 900)
        let far = CGRect(x: 700, y: 930, width: 40, height: 24)
        #expect(try #require(under(far, on: [hidden])).maxY == 900, "never above the screen's top")
    }

    @Test func anItemThatIsNotInTheMenuBarHasNoAnchor() {
        // An unplaced window sits at the origin; an empty frame has no centre.
        #expect(under(CGRect(x: 0, y: 0, width: 40, height: 24), on: [plainLaptop]) == nil)
        #expect(under(.zero, on: [plainLaptop]) == nil)
    }

    @Test func aDisplayNarrowerThanTheIslandCentresIt() throws {
        let narrow = DisplayInfo(frame: CGRect(x: 0, y: 0, width: 500, height: 800),
                                 visibleFrame: CGRect(x: 0, y: 0, width: 500, height: 776))
        let frame = try #require(under(CGRect(x: 450, y: 776, width: 40, height: 24), on: [narrow]))
        #expect(frame.midX == 250)
    }

    @Test func thePanelFitsOnTheDisplayItSitsOn() {
        for display in [notchLaptop, plainLaptop, external] {
            let p = DisplayGeometry.placement(on: display)
            let size = Metrics.panelSize(notch: p.notch)
            #expect(p.centerX - size.width / 2 >= display.frame.minX)
            #expect(p.centerX + size.width / 2 <= display.frame.maxX)
            #expect(p.top - size.height >= display.frame.minY - Metrics.shadowBelow)
        }
    }

    @Test func theHeaderBandHoldsTheHeaderControls() {
        // The 28 pt discs of the header sit inside the band.
        #expect(DisplayGeometry.noNotchHeaderHeight >= 28)
    }
}

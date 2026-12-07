import Foundation
import Testing
@testable import Bellhop

/// Which display the island lives on, where it sits there, and the compact pill it becomes on a
/// display with no camera housing.
@MainActor
@Suite struct DisplayGeometryTests {
    init() { _ = TestEnv.support }

    // MARK: Fixtures

    /// A 14-inch laptop panel: 1512 x 982, a 200 pt housing at the top centre, a 37 pt menu bar.
    private let notchLaptop = DisplayInfo(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
        safeAreaTop: 37, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656
    )
    /// An older laptop panel: 1440 x 900, a 24 pt menu bar, no housing.
    private let plainLaptop = DisplayInfo(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876)
    )
    /// An external monitor to the right and a little lower than the laptop.
    private let external = DisplayInfo(
        frame: CGRect(x: 1440, y: -540, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1440, y: -540, width: 2560, height: 1416)
    )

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

    // MARK: Placement

    @Test func theIslandSitsFlushOnTheNotchCentredOnTheHousing() {
        let p = DisplayGeometry.placement(on: notchLaptop)
        #expect(p.hasNotch)
        #expect(p.notch == CGSize(width: 200, height: 37))
        #expect(p.centerX == 756)
        #expect(p.top == 982)
    }

    @Test func aPlainDisplayHangsTheIslandFromTheBottomOfTheMenuBar() {
        let p = DisplayGeometry.placement(on: plainLaptop)
        #expect(!p.hasNotch)
        #expect(p.notch == CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight))
        #expect(p.centerX == 720)
        #expect(p.top == 876)
    }

    @Test func anExternalDisplayIsCentredOnItsOwnFrameNotTheMainOne() {
        let p = DisplayGeometry.placement(on: external)
        #expect(p.centerX == CGFloat(2720))
        #expect(p.top == CGFloat(876))
        #expect(p.top < external.frame.maxY)
    }

    @Test func anAutoHiddenMenuBarPutsTheIslandAtTheScreenTop() {
        var display = plainLaptop
        display.visibleFrame = display.frame
        #expect(DisplayGeometry.placement(on: display).top == 900)
    }

    @Test func thePanelFitsOnTheDisplayItSitsOn() {
        for display in [notchLaptop, plainLaptop, external] {
            let p = DisplayGeometry.placement(on: display)
            let panel = Metrics.panelSize(notch: p.notch)
            #expect(p.centerX - panel.width / 2 >= display.frame.minX)
            #expect(p.centerX + panel.width / 2 <= display.frame.maxX)
            #expect(p.top - panel.height >= display.frame.minY - Metrics.shadowBelow)
        }
    }

    // MARK: The pill

    private func sessions(_ phases: [String]) -> [AgentSession] {
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { _ in })
        for (i, phase) in phases.enumerated() {
            let id = "p\(i)"
            store.ingest(envelope("SessionStart", session: id, ts: Double(i), cwd: "/tmp/p\(i)"))
            switch phase {
            case "working":
                store.ingest(envelope("UserPromptSubmit", session: id, ts: 100, cwd: "/tmp/p\(i)", extra: ["prompt": "go"]))
            case "attention":
                store.ingest(envelope("PermissionRequest", session: id, ts: 100, cwd: "/tmp/p\(i)", extra: [
                    "tool_name": "Bash", "tool_input": ["command": "ls"],
                ]))
            default:
                break
            }
        }
        return store.ordered
    }

    private func pillUI() -> IslandUI {
        let ui = IslandUI()
        let p = DisplayGeometry.placement(on: plainLaptop)
        ui.notch = p.notch
        ui.hasNotch = p.hasNotch
        return ui
    }

    @Test func theIdlePillIsASmallPillOfTheHeaderHeight() {
        let ui = pillUI()
        let body = Metrics.bodySize(.collapsed, ui, [], [])
        #expect(body == CGSize(width: Metrics.idlePillWidth, height: DisplayGeometry.noNotchHeaderHeight))
        #expect(body.width < 100)
    }

    @Test func aLivePillIsSizedToItsContentNotToANotch() {
        let ui = pillUI()
        let one = sessions(["working"])
        let body = Metrics.bodySize(.collapsed, ui, one, [])
        #expect(body.width == Metrics.pillWidth(one, quiet: false))
        #expect(body.width > Metrics.idlePillWidth)
        // The notched island is the housing plus two 44 pt wings: 288 pt here.
        #expect(body.width < 200)
        #expect(body.height == DisplayGeometry.noNotchHeaderHeight)
    }

    @Test func theWaitingPillGrowsWithMoreDotsAndWithMoreDigits() {
        let one = Metrics.pillWidth(sessions(["attention"]), quiet: false)
        let three = Metrics.pillWidth(sessions(["attention", "working", "working"]), quiet: false)
        #expect(three > one)
        let ten = Metrics.pillWidth(sessions(Array(repeating: "working", count: 10)), quiet: false)
        let nine = Metrics.pillWidth(sessions(Array(repeating: "working", count: 9)), quiet: false)
        #expect(ten > nine)
    }

    @Test func aQuietListCollapsesToTheIdlePill() {
        #expect(Metrics.pillWidth(sessions(["working"]), quiet: true) == Metrics.idlePillWidth)
        #expect(Metrics.pillWidth([], quiet: false) == Metrics.idlePillWidth)
    }

    @Test func theNotchedIslandKeepsItsWings() {
        // The negative case: a display with a housing is untouched by the pill.
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        #expect(Metrics.bodySize(.collapsed, ui, [], []).width == 200)
        #expect(Metrics.bodySize(.collapsed, ui, sessions(["working"]), []).width == 200 + 2 * Metrics.wing)
    }

    @Test func peekAndExpandedAreNarrowerOrEqualToThePanelAndKeepTheirWidths() {
        let ui = pillUI()
        let live = sessions(["attention", "working"])
        ui.peekID = live.first?.id
        let peek = Metrics.bodySize(.peek, ui, live, [])
        let expanded = Metrics.bodySize(.expanded, ui, live, [])
        #expect(peek.width == Metrics.peekWidth)
        #expect(expanded.width == Metrics.expandedWidth)
        // The header band is the pill's height, so nothing hangs above the menu bar's bottom edge.
        #expect(peek.height >= DisplayGeometry.noNotchHeaderHeight)
        #expect(expanded.height >= DisplayGeometry.noNotchHeaderHeight)
        let panel = Metrics.panelSize(notch: ui.notch)
        #expect(Metrics.windowSize(for: Metrics.frameSize(.expanded, ui, live, []), .expanded).height <= panel.height)
    }

    @Test func headerControlsFitTheNoNotchHeaderBand() {
        // The 28 pt discs of the header sit inside the band.
        #expect(DisplayGeometry.noNotchHeaderHeight >= 28)
    }
}

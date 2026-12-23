import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

// The Agents pages as drawn: the demo states render at the island body's size, colour sits only
// in dots, the groups, tabs and rows are where the grid puts them, and only the rows that should
// be targets are. Everything runs on the demo states and inert
// stores: no process starts and nothing reads a real home. Click targets are a stub (`stub`) because
// these tests do not cover how an `AgentsAction` is wired into the shared settings types.

private let notch = CGSize(width: 200, height: 37)
private let bodyWidth = Metrics.expandedWidth
private let pageHeight = AgentsSettingsView.height

/// Any one-to-one mapping will do: the view only registers frames and compares `ui.hovered`.
private func stub(_ action: AgentsAction) -> IslandTarget { .jump("agents:\(action)") }
private let stubTargets = AgentsTargets(map: stub)

private func notchUI(hovering action: AgentsAction? = nil) -> IslandUI {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    ui.hovered = action.map(stub)
    return ui
}

// MARK: - Rendering

/// A page as the snapshots draw it: inside the island frame, under the notch band.
@MainActor private func render(_ model: AgentsSettingsModel, route: AgentsRoute = .home, hover: AgentsAction? = nil,
                               focus: AgentsAction? = nil, scrollsToEnd: Bool = false,
                               snapshotOffset: CGFloat = 0) throws -> Shot {
    let ui = notchUI(hovering: hover)
    let view = SettingsIslandFrame(ui: ui, route: .main, pageHeight: pageHeight) {
        VStack(spacing: 0) {
            Color.clear.frame(height: notch.height)
            AgentsSettingsView(model: model, ui: ui, route: route, targets: stubTargets, keyFocus: focus,
                               scrollsToEnd: scrollsToEnd, snapshotOffset: snapshotOffset)
                .frame(height: pageHeight)
        }
    }
    .environment(\.bellhopSnapshot, true)
    .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return Shot(try #require(renderer.cgImage, "the page did not render"))
}

@MainActor private var shotCache: [String: Shot] = [:]

/// Each demo state is rendered once for the whole run.
@MainActor private func shot(_ state: AgentsDemoState) throws -> Shot {
    if let cached = shotCache[state.rawValue] { return cached }
    let made = try render(.demo(state), route: state.route ?? .home, scrollsToEnd: state.scrollsToEnd)
    shotCache[state.rawValue] = made
    return made
}

/// One row view on its own, 560 wide with the group's 10 pt inset: content from x 20 to 540.
@MainActor private func rowShot(_ row: some View) throws -> Shot {
    let view = row.padding(.horizontal, SettingsGrid.inset)
        .frame(width: bodyWidth, height: 32)
        .background(Color.black)
        .environment(\.bellhopSnapshot, true)
        .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return Shot(try #require(renderer.cgImage, "the row did not render"))
}

/// The coloured pixels of a render, grouped into the dots they belong to.
private func dots(in px: Shot) -> [CGRect] {
    let found = px.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(px.width), height: CGFloat(px.height)), over: 24)
    var boxes: [CGRect] = []
    for point in found {
        let cell = CGRect(x: point.x, y: point.y, width: 0, height: 0)
        if let index = boxes.firstIndex(where: { $0.insetBy(dx: -3, dy: -3).contains(point) }) {
            boxes[index] = boxes[index].union(cell)
        } else {
            boxes.append(cell)
        }
    }
    return boxes
}

// MARK: - Live hosting, for click targets

/// What a live page registers: every target frame and the list's visible region.
private final class LiveProbe {
    var targets: [TargetFrame] = []
    var region: CGRect?

    func frame(_ action: AgentsAction) -> CGRect? { targets.first { $0.target == stub(action) }?.rect }

    /// The registered actions among `candidates`, top to bottom.
    func actions(among candidates: [AgentsAction]) -> [AgentsAction] {
        candidates.compactMap { action in frame(action).map { (action, $0.minY) } }
            .sorted { $0.1 < $1.1 }.map(\.0)
    }
}

/// The page laid out live (a ScrollView, a lazy list), where targets and the list region register.
@MainActor private func live(_ model: AgentsSettingsModel, route: AgentsRoute = .home,
                             expectsTargets: Bool = true, height: CGFloat = pageHeight,
                             until ready: (LiveProbe) -> Bool = { _ in true }) async throws -> LiveProbe {
    let probe = LiveProbe()
    let ui = notchUI()
    let size = CGSize(width: bodyWidth, height: notch.height + height)
    let view = VStack(spacing: 0) {
        Color.clear.frame(height: notch.height)
        AgentsSettingsView(model: model, ui: ui, route: route, targets: stubTargets).frame(height: height)
    }
    .frame(width: size.width, height: size.height, alignment: .top)
    .coordinateSpace(name: IslandSpace.name)
    .environment(\.colorScheme, .dark)
    .onPreferenceChange(TargetFramesKey.self) { probe.targets = $0 }
    .onPreferenceChange(ScrollRegionsKey.self) { probe.region = $0[.subMode] }
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    // Waits for the list region and, where the page has any, its targets, then for `ready`: the control the
    // test names, drawn by the update whose absences it reads.
    try await mainActorWait { probe.region != nil && (!expectsTargets || !probe.targets.isEmpty) && ready(probe) }
    withExtendedLifetime((window, host)) {}
    return probe
}

private let pageTop = notch.height + SettingsMetrics.pageInset
private let searchTop = pageTop + SettingsMetrics.tabRowHeight + SettingsMetrics.sectionGap
private let listTop = searchTop + SettingsMetrics.fieldHeight + SettingsMetrics.sectionGap
private let bottom = notch.height + pageHeight

/// The groups of a render, top to bottom: the runs of group fill in the 10 pt margin left of the text.
private func groupRuns(_ px: Shot) -> [ClosedRange<CGFloat>] {
    let x = Metrics.ear(.expanded) + 14
    var runs: [ClosedRange<CGFloat>] = []
    for y in stride(from: pageTop - SettingsMetrics.pageInset, to: bottom, by: 1)
    where px.isColour(x, y, Theme.fillRaisedHex) {
        if let last = runs.last, y - last.upperBound <= 1 { runs[runs.count - 1] = last.lowerBound...y }
        else { runs.append(y...y) }
    }
    return runs
}

/// The list a setting's own page draws.
@MainActor private func listBody(_ model: AgentsSettingsModel, _ id: String) -> AgentListPage? {
    guard case .list(let list)? = model.detail(HarnessRowID(id))?.body else { return nil }
    return list
}

private func model(claude readings: [HarnessReading], files: [HarnessFile] = []) -> AgentsSettingsModel {
    let snapshot = HarnessSnapshot(harness: .claude, version: "sha256:test", files: files, readings: readings)
    return AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(snapshot)]), home: "/Users/you")
}

private func user(_ id: String, _ value: HarnessValue, instance: String? = nil) -> HarnessReading {
    HarnessReading(id: id, instance: instance, value: value, origin: .user,
                   layers: [HarnessLayerValue(layer: .user, value: value)], inUserFile: instance == nil ? nil : true)
}

// MARK: - Size, groups and the grid

@MainActor @Suite struct AgentsSettingsViewRenderTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)

    @Test(arguments: AgentsDemoState.allCases.filter { $0.route != nil })
    func everyAgentsShotRendersAtTheIslandBodySize(state: AgentsDemoState) throws {
        let px = try shot(state)
        #expect(CGFloat(px.width) == bodyWidth + 2 * ear, "\(state)")
        #expect(CGFloat(px.height) == notch.height + SettingsLayout.full, "\(state)")
        #expect(pageHeight == 488)
    }

    @Test func theFolderGroupIsFillRaisedFromX10To550AndBlackOutsideIt() throws {
        let px = try shot(.claude)
        let y = listTop + 16
        #expect(px.isColour(ear + 12, y, Theme.fillRaisedHex) && px.isColour(ear + 548, y, Theme.fillRaisedHex))
        #expect(px.isColour(ear + 8, y, "000000") && px.isColour(ear + 552, y, "000000"), "black outside the group")
        #expect(px.isColour(ear + 500, listTop - 2, "000000"), "the gap below search")
        #expect(px.isColour(ear + 500, listTop + 2, Theme.fillRaisedHex))
        #expect(px.isColour(ear + 500, listTop + 30, Theme.fillRaisedHex), "a 32 pt row")
        #expect(px.isColour(ear + 500, listTop + 34, "000000"), "then the gap before the topics")
    }

    @Test func theSegmentedControlIsAt8To36AndTheShownAgentIsTheSelectedSegment() throws {
        let px = try shot(.claude)
        let mid = pageTop + 14
        #expect(px.isColour(ear + 30, mid, Theme.fillControlHex), "Claude Code is selected: fillControl")
        #expect(px.isColour(ear + 210, mid, Theme.fillRaisedHex), "Codex is not: the track")
        #expect(px.isColour(ear + 380, mid, Theme.fillRaisedHex), "nor is the dimmed Antigravity CLI")
        #expect(px.isColour(ear + 30, pageTop - 1, "000000") && px.isColour(ear + 30, pageTop + 1, Theme.fillRaisedHex),
                "the track begins at y 8")
        #expect(px.isColour(ear + 30, pageTop + 27, Theme.fillRaisedHex) && px.isColour(ear + 30, pageTop + 29, "000000"),
                "and is 28 tall")

        let codex = try shot(.codex)
        #expect(codex.isColour(ear + 30, mid, Theme.fillRaisedHex) && codex.isColour(ear + 210, mid, Theme.fillControlHex))
        #expect(codex.isColour(ear + 380, mid, Theme.fillRaisedHex), "the dimmed segment is never selected")
    }

    @Test func switchingTheTabMovesTheSelectionAndRefreshesNothingOnAnInertStore() throws {
        let agents = AgentsSettingsModel.demo(.claude)
        let before = try render(agents)
        #expect(agents.perform(.tab(.codex)) == nil)
        let after = try render(agents)
        let mid = pageTop + 14
        #expect(before.isColour(ear + 30, mid, Theme.fillControlHex) && after.isColour(ear + 210, mid, Theme.fillControlHex))
        let kept = try #require(agents.store.last[.codex])
        #expect(agents.store.load(.codex) == .loaded(kept), "the demo store is untouched")
    }

    @Test func aHighlightedRowIsLitAndAnUnlitOneIsNot() throws {
        let y = listTop + 16
        let plain = try render(.demo(.claude))
        let lit = try render(.demo(.claude), hover: .openFolder)
        #expect(plain.isColour(ear + 250, y, Theme.fillRaisedHex))
        #expect(!lit.isColour(ear + 250, y, Theme.fillRaisedHex), "the keyboard's or pointer's highlight fills the row")
        #expect(lit.isColour(ear + 8, y, "000000"), "and stops at the group's edge")
    }

    @Test func configuredShowsSelectionAndFocusIndependently() throws {
        let off = AgentsSettingsModel.demo(.claude)
        let on = AgentsSettingsModel.demo(.configured)
        let selected = try render(on)
        let focused = try render(on, focus: .configuredOnly)
        let hovered = try render(on, hover: .configuredOnly)
        let unselected = try render(off)
        let unselectedFocused = try render(off, focus: .configuredOnly)
        let y = listTop - SettingsMetrics.sectionGap - SettingsMetrics.fieldHeight / 2
        let interior = ear + 546
        let edge = ear + 549
        #expect(selected.at(interior, y).r > unselected.at(interior, y).r + 8)
        #expect(abs(selected.at(interior, y).r - focused.at(interior, y).r) <= 1)
        #expect(focused.at(edge, y).r > selected.at(edge, y).r + 40)
        #expect(abs(hovered.at(edge, y).r - focused.at(edge, y).r) <= 1)
        #expect(unselectedFocused.at(edge, y).r > unselected.at(edge, y).r + 40)
        #expect(abs(unselectedFocused.at(interior, y).r - unselected.at(interior, y).r) <= 1)
    }

    @Test func theFolderRowEndsInAChevronAndAnInformationRowDoesNot() throws {
        let px = try shot(.claude)
        let chevron = CGRect(x: ear + 531, y: listTop + 8, width: 9, height: 16)
        #expect(px.brightest(in: chevron) > 60, "the Folder row opens a page")
        let info = try rowShot(AgentsValueRow(label: "Model", value: "Fable", ui: notchUI(), targets: stubTargets))
        #expect(info.brightest(in: CGRect(x: 541, y: 4, width: 9, height: 24)) < 60, "nothing past x 540 on a plain row")
    }
}

// MARK: - Colour only in dots

@MainActor @Suite struct AgentsSettingsViewHueTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)

    @Test(arguments: [AgentsDemoState.claude, .codex, .project, .managed, .long, .loading, .folder, .list, .topic,
                      .topicOpen, .topicContext, .more, .detailUnset, .detailToggle, .detailMode, .detailLong])
    func aPageWithNothingToWarnAboutHasNoHueAtAll(state: AgentsDemoState) throws {
        let px = try shot(state)
        #expect(dots(in: px).isEmpty, "\(state): \(dots(in: px).prefix(3))")
    }

    @Test(arguments: [(AgentsDemoState.failed, Phase.error.tintHex), (.invalid, Phase.error.tintHex),
                      (.failedStale, Phase.error.tintHex), (.noCodex, Phase.attention.tintHex)])
    func aReadFailureHasExactlyOneDotWhoseColourIsItsSeverity(state: AgentsDemoState, hex: String) throws {
        let px = try shot(state)
        let found = dots(in: px)
        try #require(found.count == 1, "\(state): \(found)")
        let dot = found[0]
        #expect(dot.width <= 7 && dot.height <= 7, "one 6 pt dot, not a block: \(dot)")
        #expect(px.isColour(dot.midX, dot.midY, hex, tolerance: 8), "\(state)")
        #expect(dot.minX < ear + 30, "at the status line's left, x 20")
    }

    @Test func aNoPromptModeLightsOneAmberDotPerWarningOnTheHomeAndNothingElse() throws {
        let found = dots(in: try shot(.noPrompt))
        #expect(found.count == 2, "Prompts off and Full access: \(found)")
        let px = try shot(.noPrompt)
        for dot in found {
            #expect(dot.width <= 7 && dot.height <= 7, "\(dot)")
            #expect(px.isColour(dot.midX, dot.midY, Phase.attention.tintHex, tolerance: 8), "\(dot)")
            #expect(dot.minX > ear + 200, "the dot sits before its word, on the value side: \(dot)")
        }
    }

    @Test func aWarningRowDrawsADotBeforeItsValueAndAnOrdinaryRowDoesNot() throws {
        let dotted = try rowShot(AgentsValueRow(label: "Sandbox", value: "Full access", warning: .fullAccess,
                                                ui: notchUI(), targets: stubTargets))
        let plain = try rowShot(AgentsValueRow(label: "Sandbox", value: "Full access",
                                               ui: notchUI(), targets: stubTargets))
        #expect(dots(in: dotted).count == 1)
        #expect(dots(in: plain).isEmpty)
        let dot = try #require(dots(in: dotted).first)
        #expect(dot.maxX < 540 - 60, "left of the value, which is right-aligned and about 70 pt wide")
    }

    @Test func aLockedRowShowsItsLockInGreyAndItsOriginWithoutHue() throws {
        let row = try #require(AgentsSettingsModel.demo(.managed).topicRows.first { $0.locked })
        #expect(row.origin == "Managed" && row.action == nil)
        let px = try rowShot(AgentsTopicRowView(item: AgentTopicRow(row: row, explanation: nil, detail: nil, keyAction: nil),
                                                   harness: .claude, place: .only, ui: notchUI(), targets: stubTargets))
        #expect(dots(in: px).isEmpty)
    }
}

// MARK: - Rows

@MainActor @Suite struct AgentsSettingsViewRowTests {
    init() { _ = TestEnv.support }

    private func lit(_ px: Shot, columns: ClosedRange<Int>) -> Bool {
        columns.contains { px.brightest(in: CGRect(x: $0, y: 4, width: 1, height: 24)) > 50 }
    }

    @Test func aLockIsDrawnAfterTheValueAndTheValueMovesLeftOfIt() throws {
        let ui = notchUI()
        let free = try rowShot(AgentsValueRow(label: "Web search", value: "MMMM", ui: ui, targets: stubTargets))
        let locked = try rowShot(AgentsValueRow(label: "Web search", value: "MMMM", locked: true, ui: ui, targets: stubTargets))
        #expect(lit(free, columns: 526...529), "the value runs to x 540")
        #expect(!lit(locked, columns: 527...530), "a gap before the lock")
        #expect(lit(locked, columns: 533...539), "the lock ends at x 540")
    }

    @Test func aChevronRowEndsAtX540WithTheValueEightPointsBeforeIt() throws {
        let ui = notchUI()
        let plain = try rowShot(AgentsValueRow(label: "Folder", value: "MMMM", ui: ui, targets: stubTargets))
        let chevron = try rowShot(AgentsValueRow(label: "Folder", value: "MMMM", chevron: true, ui: ui, targets: stubTargets))
        #expect(lit(plain, columns: 536...539))
        #expect(!lit(chevron, columns: 528...531), "the value stops short of the chevron")
        #expect(lit(chevron, columns: 534...539), "a chevron ends the row")
    }

    @Test func theLabelKeepsAtLeast160PointsAndALongValueIsCutInTheMiddle() throws {
        let long = String(repeating: "M", count: 60)
        let px = try rowShot(AgentsValueRow(label: "Model", value: long, ui: notchUI(), targets: stubTargets))
        #expect(!lit(px, columns: 80...176), "the label's 160 pt are its own")
        #expect(lit(px, columns: 200...530), "the value takes the rest")
        #expect(px.brightest(in: CGRect(x: 541, y: 4, width: 9, height: 24)) < 60, "and stops at x 540")
    }

    @Test func theOriginIsDrawnAfterTheValueAtTertiaryWeight() throws {
        let ui = notchUI()
        let bare = try rowShot(AgentsValueRow(label: "Model", value: "Fable", ui: ui, targets: stubTargets))
        let sourced = try rowShot(AgentsValueRow(label: "Model", value: "Fable", origin: "settings.json", ui: ui,
                                                 targets: stubTargets))
        let end = CGRect(x: 470, y: 4, width: 70, height: 24)
        #expect(sourced.brightest(in: end) > 60, "the origin ends the row")
        #expect(sourced.brightest(in: end) < bare.brightest(in: end), "11 pt tertiary, dimmer than the value that ends a bare row")
        #expect(bare.brightest(in: CGRect(x: 380, y: 4, width: 60, height: 24)) < 60, "nothing there without an origin")
    }

    @Test func anUnsetValueIsDrawnDimmerThanASetOne() throws {
        let ui = notchUI()
        let set = try rowShot(AgentsValueRow(label: "Fast mode", value: "On", ui: ui, targets: stubTargets))
        let unset = try rowShot(AgentsValueRow(label: "Fast mode", value: "On", unset: true, ui: ui, targets: stubTargets))
        let box = CGRect(x: 500, y: 4, width: 40, height: 24)
        #expect(set.brightest(in: box) > unset.brightest(in: box))
        #expect(unset.brightest(in: box) > 60, "still readable")
    }

    @Test func aLongFolderRowKeepsItsValueWithinTheRow() throws {
        let px = try shot(.long)
        let ear = Metrics.ear(.expanded)
        #expect(px.brightest(in: CGRect(x: ear + 552, y: listTop, width: 6, height: 40)) < 20, "nothing past the group's edge")
        #expect(AgentsSettingsModel.demo(.long).folderValue.count <= AgentsSettingsModel.folderLimit)
    }

    @Test func aLongFolderAndItsChevronStayInPlaceWhileChecking() throws {
        let folder = "~/WWW Working Group/archive/export"
        #expect(folder.count == AgentsSettingsModel.folderLimit)
        let ui = notchUI()
        func draw(checking: Bool) throws -> Shot {
            try rowShot(AgentsValueRow(label: "Folder", value: folder, chevron: true, action: .openFolder,
                                       symbol: "folder", checking: checking, ui: ui, targets: stubTargets))
        }
        let loaded = try draw(checking: false)
        let refreshing = try draw(checking: true)
        let valueAndChevron = CGRect(x: SettingsGrid.markEdge + 160, y: 4, width: 337, height: 24)
        #expect(loaded.matches(valueAndChevron, refreshing, valueAndChevron))
        let labelEnd = try #require((44..<90).last { lit(loaded, columns: $0...$0) })
        #expect(!lit(loaded, columns: 90...200))
        #expect(lit(refreshing, columns: 90...200), "checking is visible beside Folder")
        #expect(!lit(refreshing, columns: (labelEnd + 1)...(labelEnd + 5)),
                "a gap separates the label and the checking text")
    }
}

// MARK: - The failure and loading states

@MainActor @Suite struct AgentsSettingsViewStateTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)

    @Test func loadingShowsTheFolderRowAndOneQuietLineAndNoGroups() throws {
        let px = try shot(.loading)
        let line = CGRect(x: ear + 20, y: listTop + 40, width: 300, height: 30)
        #expect(px.brightest(in: line) > 60, "Reading Codex's settings…")
        #expect(px.isColour(ear + 500, listTop + 48 + 60, "000000"), "nothing below it")
        #expect(AgentsSettingsModel.demo(.loading).readingText == "Reading Codex's settings…")
        #expect(AgentsSettingsModel().readingText == "Reading Claude Code's settings…")
    }

    @Test func aFailureWithNothingCachedShowsAStatusLineAndAButtonOnBlack() throws {
        let px = try shot(.failed)
        // The button on black is a 28 pt raised pill at x 10, under the status line.
        let button = CGRect(x: ear + 10, y: listTop + 32 + 8, width: 120, height: 80)
        let raised = px.brightness(in: button).filter { $0 > 20 && $0 < 40 }
        #expect(raised.count > 28 * 40, "a fillRaised button, not a group")
        #expect(px.isColour(ear + 500, listTop + 100, "000000"), "no group under it")
        #expect(px.brightest(in: CGRect(x: ear + 20, y: listTop + 36, width: 300, height: 20)) > 100, "the status words")
    }

    @Test func aFailureOverACachedReadKeepsTheGroupsUnderTheStatusLine() throws {
        let px = try shot(.failedStale)
        let stale = AgentsSettingsModel.demo(.failedStale)
        #expect(stale.home != nil && stale.pageState != .loaded)
        // Below the button the first headed group still draws its rows on fillRaised.
        let rows = px.brightness(in: CGRect(x: ear + 12, y: listTop + 120, width: 6, height: 300))
        #expect(rows.filter { $0 > 20 && $0 < 40 }.count > 600, "groups are drawn under the status")
    }

    @Test func cachedRefreshKeepsReviewDetailSourcesInPlace() throws {
        let loaded = AgentsSettingsModel.demo(.claudeReview)
        let snapshot = try #require(loaded.snapshot)
        let store = HarnessSettingsStore(demo: [.claude: .loading], kept: [.claude: snapshot])
        let refreshing = AgentsSettingsModel(store: store, home: "/Users/you")
        try #require(refreshing.pageState == .refreshing)
        let route = AgentsRoute.list(HarnessRowID("claude.mode"))
        let before = try render(loaded, route: route)
        let during = try render(refreshing, route: route)
        let groups = groupRuns(before)
        try #require(!groups.isEmpty)
        #expect(groupRuns(during) == groups)
        #expect(!during.isEqual(to: before), "the inline checking message is visible")
    }

    @Test(arguments: [
        ("codex.sandbox", .string("read-only")),
        ("codex.profile", .string(":read-only")),
        ("claude.sandbox", .bool(true)),
        ("claude.blockWrites", .bool(true)),
    ] as [(String, HarnessValue)])
    func cachedRefreshShowsInlineCheckingOnPermissionDetails(settingID: String, value: HarnessValue) throws {
        let setting = try #require(HarnessCatalog.setting(settingID))
        let id = HarnessRowID(settingID)
        let reading = HarnessReading(id: settingID, value: value, origin: .user,
                                     layers: [HarnessLayerValue(layer: .user, value: value)])
        let snapshot = HarnessSnapshot(harness: setting.harness, version: "sha256:test", readings: [reading])
        let fake = FakeHarnessRunner()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
        let model = AgentsSettingsModel(store: store, home: "/Users/you")
        if setting.harness == .claude { model.pageDidOpen() } else { model.perform(.tab(.codex)) }
        fake.answer(0, 0, harnessJSON(snapshot))
        let page = try #require(model.detail(id))
        #expect(page.reviewScope == nil)
        #expect(page.metaNote == AgentTopics.readOnlyNote)

        let before = try render(model, route: .list(id))
        model.perform(.retry)
        try #require(model.pageState == .refreshing)
        #expect(model.detail(id) == page)
        let during = try render(model, route: .list(id))
        let groups = groupRuns(before)
        let first = try #require(groups.first)
        #expect(groupRuns(during) == groups)
        let details = CGRect(x: ear + 65, y: pageTop, width: 220, height: first.lowerBound - pageTop)
        #expect(!during.matches(details, before, details), "checking is visible in the detail text")
    }

    @Test func aStaleReadHasItsStatusLineWhereAFailedOneDoes() throws {
        let stale = try #require(dots(in: try shot(.failedStale)).first)
        let failed = try #require(dots(in: try shot(.failed)).first)
        #expect(stale.midY == failed.midY, "nothing comes between the Folder row and the status line")
    }

    @Test func aPageDrawnFromItsEndShowsTheFooterAndTheSixteenPointFootAndNotTheStart() throws {
        let end = try shot(.choiceModels)
        let start = try render(.demo(.choiceModels), route: .list(HarnessRowID("codex.model")))
        #expect(end.brightness(in: CGRect(x: ear, y: pageTop, width: 560, height: 40))
                != start.brightness(in: CGRect(x: ear, y: pageTop, width: 560, height: 40)), "scrolled past the top")
        #expect(end.brightest(in: CGRect(x: ear + 20, y: bottom - 16 - 30, width: 520, height: 28)) > 60, "the footer")
        #expect(end.brightest(in: CGRect(x: ear, y: bottom - 14, width: 560, height: 12)) < 5, "a 16 pt foot under it")
    }

    @Test func aRowThatOnlyStatesAFactIsNoKeyRow() throws {
        let agents = AgentsSettingsModel.demo(.claude)
        let page = try #require(agents.topicPage(.provider))
        let fact = try #require(page.rows.first { $0.detail == nil })
        #expect(fact.row.label == "Provider" && fact.keyAction == nil)
        #expect(!agents.keyRows(for: .topic(.provider)).contains(.open(fact.id)))
    }
}

// MARK: - Folder and list pages

@MainActor @Suite struct AgentsSettingsViewPagesTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)

    private func rowY(_ index: Int) -> CGFloat { pageTop + 32 * CGFloat(index) + 16 }

    @Test func theFolderPageTicksOnlyTheChosenFolderInTheMarkColumn() throws {
        let agents = AgentsSettingsModel.demo(.folder)
        let rows = agents.folderRows
        let chosen = try #require(rows.firstIndex { $0.selected })
        #expect(rows.count == 4 && chosen == 2)
        let px = try shot(.folder)
        for index in rows.indices {
            let tick = px.brightest(in: CGRect(x: ear + 22, y: rowY(index) - 5, width: 12, height: 10))
            #expect((tick > 150) == (index == chosen), "row \(index): brightest \(tick)")
        }
    }

    @Test func theFolderPageIsOneGroupWithItsTextAtX44AndItsFooterBelow() throws {
        let px = try shot(.folder)
        let rows = AgentsSettingsModel.demo(.folder).folderRows.count
        let end = pageTop + 32 * CGFloat(rows)
        #expect(px.isColour(ear + 500, rowY(0), Theme.fillRaisedHex) && px.isColour(ear + 500, end - 2, Theme.fillRaisedHex))
        #expect(px.isColour(ear + 500, end + 2, "000000"), "one group of 32 pt rows")
        #expect(px.brightest(in: CGRect(x: ear + 44, y: rowY(0) - 6, width: 80, height: 12)) > 150, "Your defaults at x 44")
        #expect(px.brightest(in: CGRect(x: ear + 20, y: end + 6, width: 300, height: 30)) > 60, "the footer")
        #expect(px.isColour(ear + 8, rowY(1), "000000") && px.isColour(ear + 12, rowY(1), Theme.fillRaisedHex))
    }

    @Test func aLongFolderIsCutToTheRowAndStaysInsideTheGroup() throws {
        let agents = AgentsSettingsModel.demo(.long)
        let folders = AgentsSettingsModel.demo(.folder).folderRows
        #expect(folders.contains { $0.title.contains("…") }, "the long folder is cut in the middle")
        #expect(agents.folderRows.allSatisfy { $0.title.count <= AgentsSettingsModel.folderLimit })
    }

    @Test func theListPageDrawsItsItemsInOneGroupAndNoSegmentedControl() throws {
        let px = try shot(.list)
        let agents = AgentsSettingsModel.demo(.list)
        let page = try #require(listBody(agents, "claude.plugins"))
        #expect(page.items.count == 11)
        #expect(!px.isColour(ear + 30, pageTop + 14, Theme.fillControlHex), "there is no tab row")
        let items = try #require(groupRuns(px).last)
        #expect(items.upperBound - items.lowerBound > 150, "the items are one group of 32 pt rows: \(groupRuns(px))")
        let whole = try render(agents, route: .list(HarnessRowID("claude.plugins")), scrollsToEnd: true)
        let end = try #require(groupRuns(whole).last)
        // On and Off are drawn at the right of each row, in secondary.
        for index in 0..<4 {
            let y = end.upperBound - 32 * CGFloat(index) - 16
            #expect(whole.brightest(in: CGRect(x: ear + 500, y: y - 8, width: 40, height: 16)) > 100, "row \(index)")
        }
    }

    @Test func aListWithAFooterDrawsItAndOneWithoutDoesNot() throws {
        let effort = model(claude: [user("claude.effortAll", .string("high"))])
        let folders = model(claude: [user("claude.extraFolders", .list(["/Users/you/notes"]))])
        let withFooter = try render(effort, route: .list(HarnessRowID("claude.effortAll")))
        let without = try render(folders, route: .list(HarnessRowID("claude.extraFolders")))
        #expect(listBody(effort, "claude.effortAll")?.footer
                == "Current models ignore this in your own settings, but follow it in a project’s.")
        let extra = try #require(listBody(folders, "claude.extraFolders"))
        #expect(extra.footer == nil)
        func under(_ px: Shot) throws -> Int {
            let group = try #require(groupRuns(px).last)
            return px.brightest(in: CGRect(x: ear + 20, y: group.upperBound + 6, width: 520, height: 40))
        }
        #expect(try under(withFooter) > 60)
        #expect(try under(without) < 5)
    }

    @Test func aListThatIsGoneShowsNoneOnBlackAndNoGroup() throws {
        // The Codex tab has no Claude Plugins list: the page the route names does not exist.
        let agents = AgentsSettingsModel.demo(.codex)
        #expect(agents.detail(HarnessRowID("claude.plugins")) == nil)
        let px = try render(agents, route: .list(HarnessRowID("claude.plugins")))
        #expect(px.isColour(ear + 500, rowY(0), "000000"), "no group")
        #expect(px.brightest(in: CGRect(x: ear + 20, y: rowY(0) - 8, width: 60, height: 16)) > 60, "None")
    }

    @Test func aListedItemTooLongForItsRowIsCutWithinTheGroup() throws {
        let rule = "Bash(" + String(repeating: "m", count: 140) + " *)"
        let agents = model(claude: [user("claude.extraFolders", .list([rule, "/short"]))])
        let px = try render(agents, route: .list(HarnessRowID("claude.extraFolders")))
        let items = try #require(groupRuns(px).last)
        #expect(px.brightest(in: CGRect(x: ear + 552, y: items.lowerBound, width: 6, height: 64)) < 20)
        #expect(px.brightest(in: CGRect(x: ear + 20, y: items.lowerBound + 8, width: 500, height: 16)) > 100)
    }
}

// MARK: - Click targets

@MainActor @Suite struct AgentsSettingsViewTargetTests {
    init() { _ = TestEnv.support }

    /// A page tall enough to lay out every row of the demo catalog, the last row included.
    private static let tall: CGFloat = 1_200
    /// A row of Tools & plugins, one on each tab: the controls that rows register their actions at all.
    private static let claudeCatalogRow = AgentsAction.open(HarnessRowID("claude.plugins"))
    private static let codexCatalogRow = AgentsAction.open(HarnessRowID("codex.web"))

    private func candidates(_ agents: AgentsSettingsModel, _ route: AgentsRoute = .home) -> [AgentsAction] {
        agents.keyRows(for: route) + [.tab(.claude), .tab(.codex), .retry]
    }

    @Test func theFolderRowIsAFullWidthThirtyTwoPointTargetBelowSearch() async throws {
        let probe = try await live(.demo(.claude), until: { $0.frame(.openFolder) != nil })
        let folder = try #require(probe.frame(.openFolder))
        #expect(folder == CGRect(x: 10, y: listTop, width: 540, height: 32), "\(folder)")
    }

    @Test func theLiveSegmentsAreTwentyEightPointTargetsAtY8AboveTheListAndShareTheTrackWithADimmedThird() async throws {
        let probe = try await live(.demo(.claude), until: { $0.frame(.tab(.claude)) != nil && $0.frame(.tab(.codex)) != nil })
        let claude = try #require(probe.frame(.tab(.claude))), codex = try #require(probe.frame(.tab(.codex)))
        #expect(claude.minY == pageTop && claude.height == 28 && codex.minY == pageTop && codex.height == 28)
        let third = (548 - 12) / 3.0
        #expect(claude.minX == 12 && abs(claude.width - third) < 1 && abs(codex.width - third) < 1, "\(claude) \(codex)")
        #expect(abs(codex.maxX - (12 + 2 * third)) < 1, "the third segment is the dimmed one: \(codex)")
        let region = try #require(probe.region)
        #expect(region.minY == listTop && region.maxY == bottom, "the list runs from search to the island's foot: \(region)")
        #expect(!region.contains(CGPoint(x: claude.midX, y: claude.midY)), "a segment is not a row of the list")
        #expect(region.minX == 10 && region.maxX == 550)
    }

    @Test func theHomesPointerTargetsMatchTheModelsOrderIncludingTheSearchField() async throws {
        let agents = AgentsSettingsModel.demo(.claude)
        let keys = agents.keyRows(for: .home)
        #expect(keys == [.focusSearch, .configuredOnly, .openFolder] + AgentsTopic.homeList.map { .openTopic($0) })
        let probe = try await live(agents, height: Self.tall, until: { $0.frame(.openTopic(.more)) != nil })
        #expect(probe.actions(among: keys) == keys)
    }

    @Test func searchRegistersOnlyMatchingSettingsAndKeepsTheFilterAboveTheList() async throws {
        let agents = AgentsSettingsModel.demo(.claude)
        agents.setSearchQuery("first one is unavailable")
        let result = AgentsAction.open(HarnessRowID("claude.fallback"))
        let probe = try await live(agents, until: { $0.frame(result) != nil && $0.frame(.clearSearch) != nil })
        let configured = try #require(probe.frame(.configuredOnly))
        let search = try #require(probe.frame(.focusSearch))
        let clear = try #require(probe.frame(.clearSearch))
        let region = try #require(probe.region)
        #expect(configured.maxY < region.minY)
        #expect(search.height == SettingsMetrics.fieldHeight && search.contains(clear))
        #expect(probe.frame(.openFolder) != nil)
        #expect(AgentsTopic.homeList.allSatisfy { probe.frame(.openTopic($0)) == nil })
        #expect(probe.actions(among: agents.keyRows(for: .home)) == [.focusSearch, .configuredOnly, .openFolder, result])
    }

    @Test(arguments: [true, false])
    func filteringDismissesTheRestartQuestionAndLeavesRestartReachable(configured: Bool) async throws {
        let agents = AgentsSettingsModel.demo(.restartConfirm)
        let id = try #require(agents.restart.confirmingID)
        if configured { agents.perform(.configuredOnly) } else { agents.setSearchQuery("no matching setting") }
        let restart = AgentsAction.restart(id)
        #expect(agents.restart.confirmingID == nil)
        #expect(agents.accepts(restart, on: .home))
        let probe = try await live(agents, until: { $0.frame(restart) != nil })
        #expect(probe.frame(.confirmRestart) == nil)
        #expect(!agents.keyRows(for: .home).contains(restart))
        agents.perform(restart)
        #expect(agents.restart.confirmingID == id)
    }

    @Test(arguments: [AgentsRoute.home, .topic(.permissions)])
    func cachedRefreshKeepsClickTargetsInPlace(route: AgentsRoute) async throws {
        let snapshot = try #require(AgentsSettingsModel.demo(.claudeReview).snapshot)
        let output = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        var finishRead: ((Int32, String) -> Void)?
        let store = HarnessSettingsStore(binary: "test-hook") { _, _, completion in finishRead = completion }
        let agents = AgentsSettingsModel(store: store, home: "/Users/you")
        let harness = snapshot.harness
        store.refresh(harness, cwd: snapshot.cwd, force: true)
        let finishInitialRead = try #require(finishRead)
        finishInitialRead(0, output)
        try #require(agents.pageState == .loaded)
        let keys = agents.keyRows(for: route)
        try #require(keys.count > 1)

        func frames() async throws -> [CGRect] {
            let probe = try await live(agents, route: route, height: Self.tall, until: { probe in
                keys.allSatisfy { probe.frame($0) != nil }
            })
            return try keys.map { try #require(probe.frame($0)) }
        }

        let before = try await frames()
        finishRead = nil
        store.refresh(harness, cwd: snapshot.cwd, force: true)
        try #require(agents.pageState == .refreshing)
        let during = try await frames()
        let finishRefresh = try #require(finishRead)
        finishRefresh(0, output)
        try #require(agents.pageState == .loaded)
        let after = try await frames()
        #expect(during == before)
        #expect(after == before)
    }

    @Test func aRowBelowTheFoldIsNotLaidOutSoItHasNoGeometryButKeysStillReachIt() async throws {
        let agents = AgentsSettingsModel.demo(.more)
        let probe = try await live(agents, route: .topic(.more), height: 90, until: { $0.frame(.openTopic(.git)) != nil })
        #expect(agents.keyRows(for: .topic(.more)).last == .reveal(.claude))
        #expect(probe.frame(.reveal(.claude)) == nil, "the list is lazy: the last row is not laid out")
    }

    @Test func aListRowIsInListAndASegmentIsNot() {
        let agents = AgentsSettingsModel.demo(.claude)
        let id = HarnessRowID("claude.plugins")
        for action in [AgentsAction.openFolder, .pickFolder(nil), .open(id), .reveal(.claude)] {
            #expect(action.inList && action.isRow, "\(action)")
        }
        for action in [AgentsAction.tab(.claude), .tab(.codex), .retry] {
            #expect(!action.inList && !action.isRow, "\(action)")
        }
        let keys = agents.keyRows(for: .home)
        #expect(Array(keys.prefix(2)) == [.focusSearch, .configuredOnly])
        #expect(keys.prefix(2).allSatisfy { $0.isRow && !$0.inList })
        #expect(keys.dropFirst(2).allSatisfy { $0.inList })
    }

    @Test func loadingRegistersTheTabsSearchControlsAndTheFolderRow() async throws {
        let probe = try await live(.demo(.loading), until: { $0.frame(.openFolder) != nil && $0.frame(.tab(.codex)) != nil })
        #expect(probe.targets.count == 5, "\(probe.targets.map(\.target))")
        #expect(probe.frame(.retry) == nil && probe.frame(.openFolder) != nil)
        let inert = try await live(AgentsSettingsModel(), until: { $0.frame(.openFolder) != nil && $0.frame(.tab(.codex)) != nil })
        #expect(inert.targets.count == 5, "an inert store reads as loading")
    }

    @Test func aFailureWithNothingCachedOffersTryAgainAsAButtonOnBlackAndNoRows() async throws {
        let probe = try await live(.demo(.failed), until: { $0.frame(.retry) != nil })
        let retry = try #require(probe.frame(.retry))
        #expect(retry.minX == 10 && retry.height == 28, "\(retry)")
        #expect(retry.minY > listTop + 32, "under the Folder row and the status line")
        #expect(probe.targets.count == 6, "two segments, Search, Configured, Folder and Try Again: \(probe.targets.map(\.target))")
        let invalid = try await live(.demo(.invalid), until: { $0.frame(.retry) != nil })
        #expect(invalid.frame(.retry) != nil && invalid.targets.count == 6)
        let none = try await live(.demo(.noCodex), until: { $0.frame(.retry) != nil })
        #expect(none.frame(.retry) != nil, "Codex not installed can still be tried again")
    }

    @Test func aFailureOverACachedReadPutsTryAgainUnderTheFolderRowInsideTheScrollingList() async throws {
        let agents = AgentsSettingsModel.demo(.failedStale)
        let probe = try await live(agents, until: { $0.frame(.openFolder) != nil && $0.frame(.retry) != nil })
        let folder = try #require(probe.frame(.openFolder)), retry = try #require(probe.frame(.retry))
        #expect(folder.maxY <= retry.minY)
        for row in probe.actions(among: agents.keyRows(for: .home).filter(\.inList)).dropFirst() {
            #expect(try #require(probe.frame(row)).minY > retry.maxY, "\(row) is under the button")
        }
        let region = try #require(probe.region)
        #expect(region.contains(CGPoint(x: retry.midX, y: retry.midY)), "Try Again scrolls with the list")
    }

    @Test func aLoadedPageOffersNoTryAgain() async throws {
        for state in [AgentsDemoState.claude, .codex, .project, .managed, .noPrompt, .long] {
            // The Folder row and the first segment are the controls: a Try Again would be drawn in the same update.
            let probe = try await live(.demo(state), until: { $0.frame(.openFolder) != nil && $0.frame(.tab(.claude)) != nil })
            #expect(probe.frame(.retry) == nil, "\(state)")
        }
    }

    @Test func theFolderPageRegistersOneFullWidthTargetPerFolderInOrder() async throws {
        let agents = AgentsSettingsModel.demo(.folder)
        let rows = agents.folderRows
        let probe = try await live(agents, route: .folder, until: { $0.frame(.pickFolder(rows.last?.path)) != nil })
        #expect(probe.targets.count == rows.count)
        for (index, row) in rows.enumerated() {
            let frame = try #require(probe.frame(.pickFolder(row.path)), "\(row.title)")
            #expect(frame == CGRect(x: 10, y: pageTop + 32 * CGFloat(index), width: 540, height: 32), "\(frame)")
        }
        #expect(agents.keyRows(for: .folder) == rows.map { .pickFolder($0.path) })
        let region = try #require(probe.region)
        #expect(region.minY == pageTop && region.maxY == bottom)
    }

    @Test func aFolderPageWithNoLiveSessionHoldsOnlyYourDefaults() async throws {
        let agents = AgentsSettingsModel()
        let probe = try await live(agents, route: .folder, until: { $0.frame(.pickFolder(nil)) != nil })
        #expect(agents.folderRows.count == 1 && probe.targets.count == 1)
        #expect(probe.frame(.pickFolder(nil)) != nil)
    }

    @Test func aListPageRegistersNoTargetBecauseListsAreReadOnly() async throws {
        let probe = try await live(.demo(.list), route: .list(HarnessRowID("claude.plugins")), expectsTargets: false)
        #expect(probe.targets.isEmpty, "\(probe.targets.map(\.target))")
        #expect(probe.region?.minY == pageTop)
    }

    @Test func theShownTabChoosesWhichRowsAreTargets() async throws {
        let agents = AgentsSettingsModel.demo(.claude)
        let (claudeRow, codexRow) = (Self.claudeCatalogRow, Self.codexCatalogRow)
        let route = AgentsRoute.topic(.tools)
        let claude = try await live(agents, route: route, height: Self.tall, until: { $0.frame(claudeRow) != nil })
        agents.perform(.tab(.codex))
        let codex = try await live(agents, route: route, height: Self.tall, until: { $0.frame(codexRow) != nil })
        #expect(claude.frame(codexRow) == nil, "a Codex row is not on the Claude tab")
        #expect(codex.frame(claudeRow) == nil, "a Claude row is not on the Codex tab")
    }

    @Test func eachActionTheViewRegistersIsOneOfTheModelsOrATabOrTryAgain() async throws {
        for state in [AgentsDemoState.claude, .codex, .project, .managed, .noPrompt, .long, .failedStale] {
            let agents = AgentsSettingsModel.demo(state)
            let probe = try await live(agents, until: { $0.frame(.openFolder) != nil })
            let known = candidates(agents)
            for target in probe.targets {
                #expect(known.contains { stub($0) == target.target }, "\(state): \(target.target)")
            }
        }
    }
}

// MARK: - Changing settings

@MainActor @Suite struct AgentsSettingsViewChangeTests {
    init() { _ = TestEnv.support }
    private let fast = HarnessRowID("claude.fast")
    private static let tall: CGFloat = 1_200

    @Test func aChoicePageRegistersOnePickTargetPerChoiceThatIsNotTheHandSetOne() async throws {
        let agents = AgentsSettingsModel.demo(.choice)
        let id = HarnessRowID("claude.model")
        let probe = try await live(agents, route: .list(id), height: Self.tall)
        let keys = agents.keyRows(for: .list(id))
        #expect(!keys.isEmpty)
        #expect(probe.actions(among: keys) == keys, "every choice of the page is a target, top to bottom")
        for key in keys {
            let rect = try #require(probe.frame(key))
            #expect(rect.width == 540 && rect.height == 32, "\(key): a full-width 32 pt row")
        }
        #expect(probe.frame(.confirm) == nil && probe.frame(.cancel) == nil, "no question is open")
    }

    @Test func theProjectNoteSitsAboveTheSavedChoicesAndAddsNoTargets() async throws {
        let route = AgentsRoute.list(HarnessRowID("claude.model"))
        let defaults = AgentsSettingsModel.demo(.choiceSaved)
        let project = AgentsSettingsModel.demo(.choiceOverridden)
        let keys = defaults.keyRows(for: route)
        let first = try #require(keys.first)
        let defaultsProbe = try await live(defaults, route: route, height: Self.tall)
        let projectProbe = try await live(project, route: route, height: Self.tall)
        let firstDefault = try #require(defaultsProbe.frame(first))
        let firstAfterSummary = try #require(projectProbe.frame(first))
        #expect(firstAfterSummary.minY > firstDefault.minY)
        #expect(project.keyRows(for: route) == keys)
        #expect(projectProbe.actions(among: keys) == keys)
        #expect(projectProbe.targets.count == defaultsProbe.targets.count)
        // Where it comes from and your default: the note is text between them, not a group.
        let noted = groupRuns(try shot(.choiceOverridden)), plain = groupRuns(try shot(.choiceSaved))
        try #require(noted.count == 2 && plain.count == 2)
        #expect(noted[1].lowerBound - noted[0].upperBound > plain[1].lowerBound - plain[0].upperBound)
    }

    @Test func theQuestionRegistersItsTwoButtonsAndTheChoicesStayTargets() async throws {
        let agents = AgentsSettingsModel.demo(.choiceConfirm)
        let id = HarnessRowID("claude.model")
        let probe = try await live(agents, route: .list(id), height: Self.tall)
        let confirm = try #require(probe.frame(.confirm)), cancel = try #require(probe.frame(.cancel))
        #expect(cancel.maxX < confirm.minX, "Cancel then the confirm button")
        #expect(confirm.maxX <= 550)
        #expect(probe.actions(among: agents.keyRows(for: .list(id))).count == agents.keyRows(for: .list(id)).count)
    }

    @Test func whileSavingNoChoiceIsATargetAndTheRowSaysSaving() async throws {
        let agents = AgentsSettingsModel.demo(.choiceSaving)
        let id = HarnessRowID("claude.model")
        #expect(agents.saving != nil)
        let probe = try await live(agents, route: .list(id), expectsTargets: false)
        #expect(probe.targets.allSatisfy { target in
            ![AgentsAction.confirm, .cancel].contains { stub($0) == target.target }
        })
        #expect(agents.keyRows(for: .list(id)).isEmpty)
        #expect(!probe.targets.contains { target in (0..<40).contains { stub(.pick($0)) == target.target } })
    }

    @Test func aSwitchIsA44By32TargetEndingAtX540AndTheQuestionOpensUnderItsRow() async throws {
        let agents = AgentsSettingsModel.demo(.topicOpen)
        agents.perform(.toggle(fast))
        #expect(agents.question?.row == fast)
        let probe = try await live(agents, route: .topic(.model), height: Self.tall)
        let frame = try #require(probe.frame(.toggle(fast)))
        #expect(frame.width == 44 && frame.height == 32)
        #expect(frame.maxX == 546, "the switch drawn in its middle ends at x 540, as on the Hooks page")
        let row = try #require(probe.frame(.open(fast)))
        let confirm = try #require(probe.frame(.confirm))
        #expect(confirm.minY >= row.maxY, "the question is under the row it asks about")
        #expect(probe.frame(.cancel) != nil)
    }

    @Test func aSwitchThatCannotBeChangedRegistersNoSwitchTarget() async throws {
        let saving = AgentsSettingsModel.demo(.choiceSaving)
        saving.perform(.fold(.model))
        let probe = try await live(saving, route: .topic(.model), height: Self.tall,
                                   until: { $0.frame(.open(fast)) != nil })
        #expect(probe.frame(.toggle(fast)) == nil, "while a write runs")
        let locked = model(claude: [HarnessReading(id: "claude.fast", value: .bool(true), origin: .managed,
                                                   layers: [HarnessLayerValue(layer: .managed, value: .bool(true))],
                                                   locked: true)])
        locked.perform(.fold(.model))
        let lockedProbe = try await live(locked, route: .topic(.model), height: Self.tall,
                                         until: { $0.frame(.open(fast)) != nil })
        #expect(lockedProbe.frame(.toggle(fast)) == nil, "locked by managed settings")
        let projected = model(claude: [HarnessReading(id: "claude.fast", value: .bool(true), origin: .project,
                                                      layers: [HarnessLayerValue(layer: .project, value: .bool(true))])])
        projected.perform(.fold(.model))
        let projectedProbe = try await live(projected, route: .topic(.model), height: Self.tall,
                                            until: { $0.frame(.open(fast)) != nil })
        #expect(projectedProbe.frame(.toggle(fast)) == nil, "a project turns it on and the user has not")
    }

    @Test func aResultIsDrawnOnTheHomeTheFolderPageATopicAndTheDetailPage() throws {
        let agents = AgentsSettingsModel.demo(.choiceSaved)
        let status = try #require(agents.writeStatus)
        #expect(status.dot == nil)
        let route = AgentsRoute.list(HarnessRowID("claude.model"))
        let routes: [AgentsRoute] = [.home, .folder, .topic(.model), route]
        let drawn = try routes.map { try render(agents, route: $0) }
        agents.settingsDidOpen()
        #expect(agents.writeStatus == nil, "opening Settings again drops the last write")
        let area = CGRect(x: 0, y: pageTop, width: bodyWidth, height: pageHeight - 16)
        for (page, before) in zip(routes, drawn) {
            #expect(try render(agents, route: page).brightness(in: area) != before.brightness(in: area), "\(page)")
        }
        #expect(dots(in: try #require(drawn.last)).isEmpty, "a quiet result has no dot")
    }

    @Test(arguments: [AgentsDemoState.choiceOverridden, .choiceConflict, .choiceRefused, .choiceReadonly])
    func aResultThatNeedsAttentionDrawsOneDot(state: AgentsDemoState) throws {
        let agents = AgentsSettingsModel.demo(state)
        #expect(agents.writeStatus?.dot != nil, "\(state)")
        let px = try shot(state)
        #expect(dots(in: px).count >= 1, "\(state)")
    }

    /// The refused-value shot shows only text the hook sends: it relays one fixed phrase, never Codex's own.
    @Test func theRefusedChoiceShotShowsAPhraseTheHookSends() throws {
        let status = try #require(AgentsSettingsModel.demo(.choiceRefused).writeStatus)
        #expect(HarnessContract.codexRefusalPhrases.contains(status.text), "\(status.text)")
    }

    @Test func aLongModelListScrollsAndItsNamesAreCutInsideTheRow() async throws {
        let agents = AgentsSettingsModel.demo(.choiceModels)
        let page = try #require(agents.choicePage(HarnessRowID("codex.model")))
        #expect(page.rows.count >= 18)
        let probe = try await live(agents, route: .list(HarnessRowID("codex.model")))
        #expect(probe.targets.count < page.rows.count + 2, "the list is lazy: rows below the fold are not laid out")
    }

    @Test func everyChangeShotHasItsStateOnTheModel() {
        #expect(AgentsSettingsModel.demo(.choiceConfirm).question?.text == "Set Model to Opus for Claude Code?")
        #expect(AgentsSettingsModel.demo(.choiceUnknownModel).choicePage(HarnessRowID("codex.effort"))?
            .footer.hasSuffix("Codex didn't list this model's choices.") == true)
        #expect(AgentsSettingsModel.demo(.choiceCompact).choicePage(HarnessRowID("codex.compactAt"))?
            .rows.contains { $0.note == "Set by hand" && $0.ticked } == true)
        #expect(AgentsSettingsModel.demo(.choiceReadonly).choicePage(HarnessRowID("codex.web"))?.locked == true)
        let mcp = AgentsSettingsModel.demo(.toggleConfirm)
        #expect(mcp.question?.text == "Turn off MCP server · linear for Codex?")
        #expect(mcp.question?.confirm == "Turn Off")
        #expect(mcp.question?.detail == "Open Codex sessions reload it.")
    }
}

// MARK: - Tabs from the registry

@MainActor @Suite struct AgentsSettingsViewTabTests {
    init() { _ = TestEnv.support }

    private static func future(_ harnessSettings: AgentDescriptor.Support?) -> AgentDescriptor {
        var support = AgentDescriptor.claude.support
        support[.harnessSettings] = harnessSettings
        return AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                               processModel: .ownProcess, approvalTiming: nil, support: support)
    }

    /// The targets registered in the segmented control's row.
    private func segmentTargets(_ probe: LiveProbe) -> [TargetFrame] {
        probe.targets.filter { $0.rect.minY == pageTop && $0.rect.height == SettingsMetrics.tabRowHeight }
    }

    @Test func theDimmedAntigravitySegmentRegistersNoTarget() async throws {
        let probe = try await live(.demo(.claude), until: { $0.frame(.tab(.claude)) != nil && $0.frame(.tab(.codex)) != nil })
        let targets = segmentTargets(probe)
        #expect(targets.map(\.target) == [stub(.tab(.claude)), stub(.tab(.codex))], "\(targets.map(\.target))")
        let codex = try #require(probe.frame(.tab(.codex)))
        let gap = CGPoint(x: codex.maxX + 20, y: codex.midY)
        #expect(!probe.targets.contains { $0.rect.contains(gap) }, "nothing answers a click on the third segment")
    }

    @Test func anAgentWithNoReaderAddsNoTargetWhetherOrNotItDeclaresSettings() async throws {
        for extra in [Self.future(.native), Self.future(.unsupported("not yet")), Self.future(nil)] {
            let agents = AgentsSettingsModel(roster: [.claude, .codex, .agy, extra])
            let probe = try await live(agents, until: { $0.frame(.openFolder) != nil })
            #expect(segmentTargets(probe).count == 2, "\(extra.support[.harnessSettings] as Any)")
            #expect(probe.targets.count == 5, "two segments, Search, Configured and Folder: \(probe.targets.map(\.target))")
        }
    }

    @Test func theDimmedSegmentIsDrawnAtFortyPercentInGrey() throws {
        let px = try render(AgentsSettingsModel())
        let top = notch.height + SettingsMetrics.pageInset
        let ear = Metrics.ear(.expanded)
        let third = CGFloat(548 - 12) / 3
        func text(_ index: Int) -> Int {
            px.brightest(in: CGRect(x: ear + 12 + third * CGFloat(index) + 20, y: top + 4, width: third - 40, height: 20))
        }
        let (selected, live, dimmed) = (text(0), text(1), text(2))
        #expect(selected > live && live > dimmed && dimmed > 0, "\(selected) \(live) \(dimmed)")
        let colours = px.chroma(in: CGRect(x: ear + 12, y: top, width: third * 3, height: 28), over: 12)
        #expect(colours.isEmpty, "the segments are greys only")
    }

    @Test func eachNoteIsDrawnAtTheEndOfTheHomeListInEveryPageState() throws {
        let loaded = HarnessSnapshot(harness: .claude, version: "sha256:t", readings: [])
        let states: [(String, [AgentHarness: HarnessSettingsStore.Load])] = [
            ("loading", [:]),
            ("failed", [.claude: .failed(.unparsable)]),
            ("loaded", [.claude: .loaded(loaded)]),
        ]
        let area = CGRect(x: 0, y: listTop, width: bodyWidth, height: bottom - listTop)
        for (name, loads) in states {
            let both = AgentsSettingsModel(roster: [.claude, .codex], store: HarnessSettingsStore(demo: loads))
            let three = AgentsSettingsModel(roster: [.claude, .codex, .agy], store: HarnessSettingsStore(demo: loads))
            let without = try render(both, scrollsToEnd: true).brightness(in: area)
            let with = try render(three, scrollsToEnd: true).brightness(in: area)
            #expect(with != without, "\(name): the note is drawn under the page")
        }
    }
}

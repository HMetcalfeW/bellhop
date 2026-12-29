import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// The panel is created once at `Metrics.panelSize` and never resized, so the island body plus
/// its shadow must fit in it in every mode. Any counter-example fails.
@MainActor
@Suite struct PanelGeometryTests {
    init() { _ = TestEnv.support }

    struct Case: CustomTestStringConvertible, Sendable {
        var notch: CGSize
        var hasNotch: Bool
        var sessions: Int
        var mode: IslandMode
        var testDescription: String {
            "notch \(Int(notch.width))x\(Int(notch.height)) \(hasNotch ? "" : "pill ")\(sessions) sessions \(mode)"
        }
    }

    nonisolated static let notches: [(CGSize, Bool)] = [
        (CGSize(width: 200, height: 37), true),
        (CGSize(width: 180, height: 32), true),
        (CGSize(width: 232, height: 38), true),
        (CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight), false),  // the no-notch pill
    ]

    nonisolated static let cases: [Case] = notches.flatMap { notch, has in
        [0, 1, 12].flatMap { n in
            [IslandMode.collapsed, .peek, .expanded].map { Case(notch: notch, hasNotch: has, sessions: n, mode: $0) }
        }
    }

    /// `count` sessions; the first is a question with options, the second a permission with a
    /// command: the two tallest peek rows. The rest are working.
    private func store(_ count: Int) -> SessionStore {
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { _ in })
        for i in 0..<count {
            let id = "s\(i)"
            let cwd = "/tmp/proj\(i % 5)"
            store.ingest(envelope("SessionStart", session: id, ts: Double(i), cwd: cwd))
            switch i {
            case 0:
                store.ingest(envelope("PreToolUse", session: id, ts: 100, cwd: cwd, extra: [
                    "tool_name": "AskUserQuestion",
                    "tool_input": ["questions": [["question": "Which one should it be?",
                                                  "options": [["label": "A"], ["label": "B"], ["label": "C"]]]]],
                ]))
            case 1:
                store.ingest(envelope("PermissionRequest", session: id, ts: 100, cwd: cwd, extra: [
                    "tool_name": "Bash", "tool_input": ["command": "npm run migrate -- --env staging"],
                ]))
            default:
                store.ingest(envelope("UserPromptSubmit", session: id, ts: 100, cwd: cwd, extra: ["prompt": "go"]))
            }
        }
        return store
    }

    private func history(_ count: Int) -> HistoryStore {
        HistoryStore(preview: (0..<count).map {
            HistoryEntry(id: "h\($0)", cwd: "/tmp/p\($0)", title: "Session \($0)", lastActive: at(Double($0)))
        })
    }

    private func ui(_ c: Case, peek: String?) -> IslandUI {
        let ui = IslandUI()
        ui.notch = c.notch
        ui.hasNotch = c.hasNotch
        ui.mode = c.mode
        ui.peekID = peek
        return ui
    }

    @Test(arguments: cases)
    func bodyAndShadowFitThePanel(c: Case) {
        let store = store(c.sessions)
        let history = history(12)
        let sessions = store.ordered
        let peek = sessions.first { $0.phase == .attention }?.id ?? sessions.first?.id
        let ui = ui(c, peek: peek)
        let hist = Metrics.historyShown(history, sessions)
        let effective = Metrics.mode(ui, sessions)
        let frame = Metrics.frameSize(effective, ui, sessions, hist)
        let panel = Metrics.panelSize(notch: c.notch)

        let window = Metrics.windowSize(for: frame, effective)
        #expect(window.width <= panel.width, "window \(window.width) wider than panel \(panel.width)")
        #expect(window.height <= panel.height, "window \(window.height) taller than panel \(panel.height)")

        // The shadow itself, not just the margins `windowSize` assumes.
        #expect(frame.width + 2 * Metrics.shadowRadius <= panel.width)
        #expect(frame.height + Metrics.shadowRadius + Metrics.shadowY <= panel.height)
        // Hover acknowledgement draws the collapsed shape wider.
        #expect(frame.width + 2 * Motion.hoverGrow <= panel.width)
        // Nothing hangs above the screen top or outside the panel horizontally.
        #expect(frame.height >= c.notch.height)
    }

    @Test(arguments: notches)
    func attentionPeekIsTheTallestPeekAndStillFits(notch: CGSize, hasNotch: Bool) {
        // Two attention rows with actions: the peek shows one, so it must not be taller than one.
        let store = store(3)
        let sessions = store.ordered
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = .peek
        for peek in sessions.map(\.id) {
            ui.peekID = peek
            let frame = Metrics.frameSize(.peek, ui, sessions, [])
            let window = Metrics.windowSize(for: frame, .peek)
            let panel = Metrics.panelSize(notch: notch)
            #expect(window.width <= panel.width)
            #expect(window.height <= panel.height)
            #expect(frame.height <= notch.height + Metrics.rowAttention + 10)
        }
    }

    @Test(arguments: notches)
    func expandedIsTheLargestMode(notch: CGSize, hasNotch: Bool) {
        let sessions = store(12).ordered
        let hist = Metrics.historyShown(history(12), sessions)
        let ui = IslandUI()
        ui.notch = notch
        ui.peekID = sessions.first?.id
        // Every source on with a reading each: the tallest the usage strip ever is.
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: .installed, agyStatus: .installed)
        let window = LimitWindow(minutes: 300, used: 10, reset: nil)!
        for source in UsageSource.allCases { usage.record(UsageReading(windows: [window], seenAt: Date()), for: source) }
        ui.taskUsage = usage
        let panel = Metrics.panelSize(notch: notch)
        let expanded = Metrics.windowSize(for: Metrics.frameSize(.expanded, ui, sessions, hist), .expanded)
        // 12 sessions with history overflow the list, so the expanded body is at its cap.
        #expect(expanded.height == panel.height)
        #expect(expanded.width <= panel.width)
        for mode in [IslandMode.collapsed, .peek] {
            let w = Metrics.windowSize(for: Metrics.frameSize(mode, ui, sessions, hist), mode)
            #expect(w.width <= expanded.width)
            #expect(w.height <= expanded.height)
        }
    }

    @Test func shadowMarginsCoverTheShadow() {
        #expect(Metrics.shadowSide >= Metrics.shadowRadius)
        #expect(Metrics.shadowBelow >= Metrics.shadowRadius + Metrics.shadowY)
    }

    @Test func panelSizeIsDerivedFromTheLayoutConstants() {
        let n = CGSize(width: 200, height: 37)
        let p = Metrics.panelSize(notch: n)
        #expect(p.width == Metrics.expandedWidth + 2 * Motion.earOpen + 2 * Metrics.shadowSide)
        #expect(p.height == n.height + Metrics.maxList + UsageStrip.height + Metrics.footer + Metrics.shadowBelow)
        // A taller notch (or a different one) moves only what depends on it.
        let taller = Metrics.panelSize(notch: CGSize(width: 260, height: 50))
        #expect(taller.width == p.width)
        #expect(taller.height == p.height + 13)
    }

    @Test func buildingWithoutADisplayPreservesTheInitialGeometry() throws {
        let controller = IslandController(store: store(0), history: history(0), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.layoutScreens = { [] }
        let notch = CGSize(width: 232, height: 38)
        controller.ui.notch = notch
        controller.ui.hasNotch = true

        controller.buildWindow()

        let panel = try #require(controller.islandPanel)
        #expect(panel.frame == CGRect(x: 0, y: 0, width: 200, height: 32))
        #expect(controller.ui.notch == notch && controller.ui.hasNotch)
    }

    @Test func hoveringDoesNotChangeTheHitRect() {
        let sessions = store(3).ordered
        let ui = IslandUI()
        let still = Metrics.bodySize(.collapsed, ui, sessions, [])
        ui.hovering = true
        #expect(Metrics.bodySize(.collapsed, ui, sessions, []) == still)
        #expect(Metrics.frameSize(.collapsed, ui, sessions, []).width == still.width + 2 * Motion.earCollapsed)
    }

    @Test func aPeekWithoutItsSessionIsCollapsed() {
        let sessions = store(2).ordered
        #expect(Metrics.effectiveMode(.peek, peekID: "gone", sessions) == .collapsed)
        #expect(Metrics.effectiveMode(.peek, peekID: sessions[0].id, sessions) == .peek)
        #expect(Metrics.effectiveMode(.expanded, peekID: "gone", sessions) == .expanded)
        #expect(Metrics.effectiveMode(.collapsed, peekID: nil, sessions) == .collapsed)
    }

    // MARK: Design C sizes

    @Test func designCSizes() {
        #expect(Metrics.wing == 44)
        #expect(Metrics.peekWidth == 480)
        #expect(Metrics.expandedWidth == 560)
        #expect(Metrics.footer == 18)
        #expect(Metrics.maxList == 640)
        #expect(Metrics.rowBase == 58)
        #expect(Metrics.rowAttention == 80)
        #expect(Metrics.rowBase + Metrics.childLine == 78)
        #expect(Metrics.historyRow == 30)
        #expect(Metrics.historyLimit == 5)
        #expect(Metrics.bottomRadius(.collapsed) == 9)
        #expect(Metrics.bottomRadius(.expanded) == 22)
        #expect(Metrics.bottomRadius(.peek) == 22)
        #expect(Metrics.ear(.collapsed) == 6)
        #expect(Metrics.ear(.expanded) == 12)
        #expect(Metrics.textInset == 10 + Metrics.markColumn + 12)
    }

    @Test func peekIsFourEightyWideAndHoldsOneRow() throws {
        let sessions = store(3).ordered
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.peekID = sessions[0].id
        let body = Metrics.bodySize(.peek, ui, sessions, [])
        #expect(body.width == 480)
        #expect(body.height == 37 + Metrics.decisionPeekRow + 10)
        #expect(Metrics.frameSize(.peek, ui, sessions, []).width == 480 + 2 * Metrics.ear(.peek))

        let working = try #require(sessions.first { $0.phase == .working })
        ui.peekID = working.id
        let regular = Metrics.bodySize(.peek, ui, sessions, [])
        let row = Metrics.rowHeight(working, peek: true, labels: RowLabels(sessions))
        #expect(regular.width == 480)
        #expect(regular.height == 37 + row + 10)
    }

    @Test func theRecoveryNoticeAddsItsHeightToTheExpandedBody() {
        let sessions = store(2).ordered
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        let plain = Metrics.bodySize(.expanded, ui, sessions, [])
        ui.jumpRecovery = JumpRecovery(sessionID: sessions[0].id, issue: .tabUnavailable)
        let withNotice = Metrics.bodySize(.expanded, ui, sessions, [])
        #expect(withNotice.height == plain.height + Metrics.jumpRecoveryHeight)
        #expect(withNotice.width == plain.width)
        // It never pushes the body past the fixed maximum.
        let many = store(12).ordered
        #expect(Metrics.bodySize(.expanded, ui, many, []).height <= 37 + Metrics.maxList + Metrics.footer)
        // A collapsed island ignores it.
        ui.jumpRecovery = nil
        let collapsed = Metrics.bodySize(.collapsed, ui, sessions, [])
        ui.jumpRecovery = JumpRecovery(sessionID: sessions[0].id, issue: .tabUnavailable)
        #expect(Metrics.bodySize(.collapsed, ui, sessions, []) == collapsed)
    }

    @Test func theDecisionBellKeepsTheFortyFourPointWings() {
        let sessions = store(3).ordered
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        #expect(Metrics.bodySize(.collapsed, ui, sessions, []).width == 200 + 2 * Metrics.wing)
        #expect(Metrics.bodySize(.collapsed, ui, [], []).width == 200)
    }

    @Test(arguments: notches)
    func theFullestExpandedIslandStillFitsThePanel(notch: CGSize, hasNotch: Bool) {
        // Twelve live rows plus the full history cache, with the live order frozen.
        let sessions = store(12).ordered
        let hist = Metrics.historyShown(history(30), sessions, expanded: true)
        #expect(hist.count == 30)
        let ui = IslandUI()
        ui.notch = notch
        ui.historyOpen = true
        ui.historyExpanded = true
        ui.frozen = FrozenOrder(Metrics.groups(sessions))
        let panel = Metrics.panelSize(notch: notch)
        let frame = Metrics.frameSize(.expanded, ui, sessions, hist)
        let window = Metrics.windowSize(for: frame, .expanded)
        #expect(window.width <= panel.width)
        #expect(window.height <= panel.height)
        #expect(frame.height == notch.height + Metrics.maxList + Metrics.footer)
    }

    @Test func agentDisclosureHasSeparateSpaceWithinTheListCap() {
        let store = store(3)
        store.ingest(envelope("SubagentStart", session: "s2", ts: 200, extra: ["agent_id": "a1", "agent_type": "Explore"]))
        let sessions = store.ordered
        let worker = sessions.first { $0.id == "s2" }!
        #expect(worker.subagents.count == 1)
        #expect(Metrics.rowHeight(worker) == Metrics.rowBase)
        #expect(AgentTreeLayout(session: worker, disclosure: .init()).height == AgentTreeLayout.summaryHeight)
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        #expect(Metrics.bodySize(.expanded, ui, sessions, []).height <= 37 + Metrics.maxList + Metrics.footer)
    }
}

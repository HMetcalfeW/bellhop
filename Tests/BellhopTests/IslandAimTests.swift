import AppKit
import Foundation
import Testing
@testable import Bellhop

// MARK: - Pure rules

@Suite struct FrozenGroupsTests {
    private func rows(_ ids: [(String, Phase)]) -> [AgentSession] {
        ids.enumerated().map { i, pair in
            var s = AgentSession(id: pair.0, at: at(Double(i)))
            s.phase = pair.1
            return s
        }
    }

    private func ids(_ groups: [SessionGroup]) -> [String] { groups.flatMap(\.sessions).map(\.id) }

    @Test func aNewSessionNeverPushesAFrozenRowDown() {
        let frozen = FrozenOrder(Metrics.groups(rows([("c", .yourTurn), ("a", .working), ("b", .working)])))
        // "d" is a your-turn session: live order would put it in the first section, ahead of a and b.
        let after = rows([("c", .yourTurn), ("a", .working), ("b", .working), ("d", .yourTurn)])
        let held = Metrics.groups(after, frozen: frozen)
        #expect(ids(held) == ["c", "a", "b", "d"])
        #expect(ids(held).firstIndex(of: "a") == 1, "a keeps its place under the pointer")
        #expect(ids(Metrics.groups(after)) == ["c", "d", "a", "b"], "the live order would have moved a to index 2")
    }

    @Test func newcomersJoinTheLastSectionInArrivalOrder() {
        let frozen = FrozenOrder(Metrics.groups(rows([("a", .working)])))
        let after = rows([("a", .working), ("n1", .attention), ("n2", .yourTurn)])
        let held = Metrics.groups(after, frozen: frozen)
        #expect(held.map(\.title) == ["Working"])
        #expect(ids(held) == ["a", "n1", "n2"])
    }

    @Test func aRemovedRowLeavesAndTheRestKeepTheirOrder() {
        let frozen = FrozenOrder(Metrics.groups(rows([("c", .yourTurn), ("a", .working), ("b", .working)])))
        let after = rows([("b", .working), ("a", .working)])
        #expect(ids(Metrics.groups(after, frozen: frozen)) == ["a", "b"])
    }

    @Test func aFrozenRowKeepsItsRelativeOrderWhenPhasesSwap() {
        let frozen = FrozenOrder(Metrics.groups(rows([("a", .attention), ("b", .working), ("c", .working)])))
        let after = rows([("a", .working), ("b", .attention), ("c", .yourTurn)])
        #expect(ids(Metrics.groups(after, frozen: frozen)) == ["a", "b", "c"])
    }

    @Test func theFrozenYourTurnSectionKeepsItsRowsAndCountsTheirLiveStates() throws {
        let before = rows([("done", .yourTurn), ("ready", .idle), ("waiting", .idle),
                           ("worker", .idle), ("stale", .idle), ("unknown", .idle)])
        let frozen = FrozenOrder(Metrics.groups(before))
        var ready = session("ready")
        ready.apply("SessionStart", [:], at: at(5))
        var stale = session("stale")
        stale.phase = .working
        stale.updatedAt = at(-400)
        let after = rows([("unknown", .idle), ("worker", .working), ("waiting", .attention), ("done", .yourTurn)])
            + [stale, ready]

        func counts(_ group: SessionGroup) -> [RowText.SectionCount] {
            let readouts = SessionReadout.make(group.sessions, now: at(12), home: "/")
            return RowText.sectionCounts(group, readouts: Dictionary(uniqueKeysWithValues: readouts.map { ($0.id, $0) }))
        }

        let held = try #require(Metrics.groups(after, frozen: frozen).first)
        #expect(held.title == "Your turn")
        #expect(held.sessions.map(\.id) == before.map(\.id))
        #expect(counts(held) == [
            .init(title: "Your turn", count: 1), .init(title: "Needs you", count: 1),
            .init(title: "Ready", count: 1), .init(title: "Working", count: 1),
            .init(title: "Stale", count: 1), .init(title: "Unknown", count: 1),
        ])

        let working = rows(after.map { ($0.id, .working) })
        let stillHeld = try #require(Metrics.groups(working, frozen: frozen).first)
        #expect(stillHeld.sessions.map(\.id) == before.map(\.id))
        #expect(counts(stillHeld) == [.init(title: "Working", count: before.count)])
    }

    @MainActor @Test func jumpHintsMatchFrozenTargetsThroughTheNinthLiveRow() {
        let before = rows([("waiting", .attention), ("ready", .idle)] + (1...8).map { ("w\($0)", .working) })
        let frozen = FrozenOrder(Metrics.groups(before))
        let after = rows([("w8", .attention), ("ready", .working), ("waiting", .yourTurn)]
                         + (1...7).map { ("w\($0)", .working) })
        let held = Metrics.groups(after, frozen: frozen).flatMap(\.sessions)
        #expect(held.map(\.id) == before.map(\.id))

        let keyRows: [IslandTarget] = [.approvalCard] + held.map { .jump($0.id) } + [.historyToggle, .resume("past")]
        let ui = IslandUI()
        ui.mode = .expanded
        ui.showsJumpHints = true
        ui.frozen = frozen
        let labels = RowLabels(after)
        let hints = held.enumerated().map { index, session in
            SessionRow(session: session, ui: ui, labels: labels, order: index, referenceDate: nil).jumpHint
        }
        #expect(hints == (1...9).map { Optional($0) } + [nil])
        for (index, hint) in hints.enumerated() {
            if let hint {
                #expect(KeyPolicy.jumpTarget(index: hint - 1, order: keyRows) == .jump(held[index].id))
            }
        }
    }

    @Test func aFreezeOfNothingLetsTheLiveOrderStand() {
        let frozen = FrozenOrder(Metrics.groups([]))
        let after = rows([("w", .working), ("t", .yourTurn)])
        #expect(ids(Metrics.groups(after, frozen: frozen)) == ["t", "w"])
        // Every frozen row gone: the survivors are all new, so they sort live too.
        let gone = FrozenOrder(Metrics.groups(rows([("x", .working)])))
        #expect(ids(Metrics.groups(after, frozen: gone)) == ["t", "w"])
    }
}

@Suite struct TargetAimPolicyTests {
    private let row = IslandTarget.jump("a")

    private func input(_ target: IslandTarget?, sinceOpen: TimeInterval? = 5, sinceChange: TimeInterval? = nil,
                       highlighted: IslandTarget? = nil, keyboard: Bool = false) -> ClickInput {
        ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: sinceOpen,
                   sinceTargetChange: sinceChange, highlighted: highlighted, highlightFollowsKeyboard: keyboard)
    }

    @Test func aJumpSoonAfterTheTargetsChangedIsDropped() {
        #expect(InteractionPolicy.click(input(row, sinceChange: 0.1)) == .none)
        #expect(InteractionPolicy.click(input(row, sinceChange: 0.39)) == .none)
        #expect(InteractionPolicy.click(input(row, sinceChange: -0.1)) == .none)
    }

    @Test func aJumpLongAfterTheTargetsChangedGoesThrough() {
        #expect(InteractionPolicy.click(input(row, sinceChange: 0.5)) == .perform(row))
        #expect(InteractionPolicy.click(input(row, sinceChange: Motion.targetSettle)) == .perform(row))
        #expect(InteractionPolicy.click(input(row, sinceChange: nil)) == .perform(row))
    }

    @Test(arguments: [IslandTarget.jump("a"), .resume("h"), .dismiss("a")])
    func everyRowThatNamesASessionIsHeldBackAndReleased(target: IslandTarget) {
        #expect(InteractionPolicy.click(input(target, sinceChange: 0.1)) == .none)
        #expect(InteractionPolicy.click(input(target, sinceChange: 0.5)) == .perform(target))
    }

    @Test(arguments: [IslandTarget.showMore, .historyToggle, .find, .notice(.restart)])
    func controlsThatDoNotNameASessionIgnoreTheRule(target: IslandTarget) {
        #expect(InteractionPolicy.click(input(target, sinceChange: 0.1, highlighted: .jump("z"))) == .perform(target))
    }

    @Test func theGearIsNotHeldBackByRowsMoving() {
        let gear = IslandTarget.settings(.open)
        #expect(InteractionPolicy.click(input(gear, sinceChange: 0.1)) == .perform(gear))
    }

    @Test func aStaleHighlightOnAnotherRowDropsTheClick() {
        #expect(InteractionPolicy.click(input(row, highlighted: .jump("b"))) == .none)
        #expect(InteractionPolicy.click(input(row, highlighted: .jump("a"))) == .perform(row))
        #expect(InteractionPolicy.click(input(.dismiss("a"), highlighted: .jump("a"))) == .perform(.dismiss("a")),
                "the × is the row's own")
        #expect(InteractionPolicy.click(input(.dismiss("a"), highlighted: .jump("b"))) == .none)
        #expect(InteractionPolicy.click(input(row, highlighted: nil)) == .perform(row), "nothing was highlighted to contradict it")
    }

    @Test func aKeyboardHighlightSaysNothingAboutTheAim() {
        #expect(InteractionPolicy.click(input(row, highlighted: .jump("b"), keyboard: true)) == .perform(row))
        #expect(InteractionPolicy.click(input(row, sinceChange: 0.1, highlighted: .jump("b"), keyboard: true)) == .none,
                "a row that just moved is still held back")
    }

    @Test func aClickThatArrivedWithTheMovedPointerIgnoresAStaleHighlight() {
        var i = input(row, highlighted: .jump("b"))
        #expect(InteractionPolicy.click(i) == .none)
        i.pointerMoved = true
        #expect(InteractionPolicy.click(i) == .perform(row), "the pointer only just got here: the highlight is old, not wrong")
        i.sinceTargetChange = 0.1
        #expect(InteractionPolicy.click(i) == .none, "rows that moved under a resting pointer still hold the click back")
    }

    @Test func theOpenGuardStillAppliesFirst() {
        #expect(InteractionPolicy.click(input(row, sinceOpen: 0.1)) == .none)
    }
}

// MARK: - The controller

@MainActor
@Suite struct IslandAimTests {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    @MainActor struct Rig {
        struct LayoutWaitExpired: Error, CustomStringConvertible {
            let description: String
        }

        let controller: IslandController
        let pointer = Box(NSPoint(x: -5000, y: -5000))
        let clock = Box<TimeInterval>(100)
        let jumps = Box<[String]>([])
        let closes = Box<[DispatchWorkItem]>([])

        var panel: IslandPanel { controller.islandPanel! }
        var ui: IslandUI { controller.ui }
        var store: SessionStore { controller.store }
        var centre: CGFloat { panel.frame.width / 2 }

        init(sessions: [String] = ["a", "b", "n"], expanded: Bool = true) async throws {
            _ = TestEnv.support
            let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            let c = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                     taskUsage: tempTaskUsage())
            controller = c
            let (pointer, clock, jumps, closes) = (pointer, clock, jumps, closes)
            c.pointerLocation = { pointer.value }
            c.uptime = { clock.value }
            c.scheduleClose = { _, work in closes.value.append(work) }
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            c.runJump = { session, done in
                jumps.value.append(session.id)
                done(nil)
            }
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
            let settings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                              legacySound: { true })
            c.soundStore = settings
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: settings, library: library, output: RecordingOutput())
            c.buildWindow()
            c.islandPanel?.ordersFront = false
            c.islandPanel?.setFrame(NSRect(origin: c.islandPanel!.frame.origin, size: Metrics.panelSize(notch: c.ui.notch)), display: true)
            c.connectStore()
            for (i, id) in sessions.enumerated() {
                store.ingest(envelope("SessionStart", session: id, ts: Double(i + 1)))
            }
            if expanded {
                c.set(.expanded, opener: .click)
                try await settleHops("expanded rows \(sessions) to appear") {
                    sessions.allSatisfy { id in c.ui.targets.contains { $0.target == .jump(id) } }
                }
            }
        }

        /// Island coordinates, top-left origin.
        func point(_ x: CGFloat?, _ y: CGFloat = 0) {
            pointer.value = x.map { NSPoint(x: panel.frame.minX + $0, y: panel.frame.maxY - y) } ?? NSPoint(x: -5000, y: -5000)
            controller.refreshPointer()
        }

        func click(_ x: CGFloat, _ y: CGFloat, at timestamp: TimeInterval) {
            let v = panel.contentView!
            controller.click(inWindow: v.convert(CGPoint(x: x, y: v.isFlipped ? y : v.bounds.height - y), to: nil),
                             timestamp: timestamp, clickCount: 1)
        }

        /// A row's frame, 56 pt tall, where the test says it is.
        func row(_ id: String, y: CGFloat) -> TargetFrame {
            TargetFrame(target: .jump(id), rect: CGRect(x: centre - 250, y: y, width: 500, height: 56))
        }

        /// A shared edge fully inside the rendered list, regardless of row height.
        func adjacentRowFrames() throws -> (upper: CGRect, lower: CGRect) {
            let row = try #require(ui.targets.first { $0.target == .jump("a") }).rect
            let (upper, lower) = row.divided(atDistance: row.height / 2, from: .minYEdge)
            return (upper, lower)
        }

        /// Lets the view lay out and the controller's queued re-reads of the pointer run.
        func settleHops(_ condition: String, sourceLocation: SourceLocation = #_sourceLocation,
                        _ until: () -> Bool) async throws {
            try Task.checkCancellation()
            if until() { return }
            try await waitForLayout(condition, sourceLocation: sourceLocation) {
                try await pause()
                return until()
            }
        }

        /// Until the frames stop changing: the rows have finished moving.
        func settleStable(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            var last = ui.targets, same = 0
            try await waitForLayout("five matching target frame comparisons", sourceLocation: sourceLocation) {
                try await pause()
                same = ui.targets == last ? same + 1 : 0
                last = ui.targets
                return same == 5
            }
        }

        /// A pass budget lets a missing frame fail the test without putting a deadline on the main actor.
        func waitForLayout(_ condition: String, passes: Int = 240, sourceLocation: SourceLocation = #_sourceLocation,
                           _ pass: () async throws -> Bool) async throws {
            for _ in 0..<passes {
                try Task.checkCancellation()
                let done = try await pass()
                try Task.checkCancellation()
                if done { return }
            }
            let frames = ui.targets.map { "\($0.target) at \($0.rect)" }
            throw LayoutWaitExpired(description: "\(sourceLocation): Waited \(passes) layout passes for \(condition). "
                + "mode=\(ui.mode), hovered=\(ui.hovered as Any), panel=\(panel.frame), targets=\(frames)")
        }

        /// Leave room for SwiftUI transitions, lay out the offscreen host and drain queued frame reports.
        private func pause() async throws {
            try await Task.sleep(nanoseconds: 5_000_000)
            if let host = panel.contentView {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
            }
            await turn()
        }

        func turn() async {
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        }

        /// The highlight and the targets, read by the next block on the main queue: right behind
        /// whatever was queued before this call, such as the controller's re-read of the pointer.
        func readBehindQueuedWork() async -> (hovered: IslandTarget?, targets: [TargetFrame]) {
            await withCheckedContinuation { c in
                DispatchQueue.main.async { [ui] in
                    MainActor.assumeIsolated { c.resume(returning: (ui.hovered, ui.targets)) }
                }
            }
        }
    }

    @Test func theLayoutWaitCanSucceedOnItsLastPass() async throws {
        let rig = try await Rig(sessions: [], expanded: false)
        var passes = 0
        try await rig.waitForLayout("a frame on the second pass", passes: 2) {
            passes += 1
            return passes == 2
        }
        #expect(passes == 2)
    }

    @Test func theLayoutWaitFailsBeforeALateFrame() async throws {
        let rig = try await Rig(sessions: [], expanded: false)
        var passes = 0
        do {
            try await rig.waitForLayout("a frame on the third pass", passes: 2) {
                passes += 1
                return passes == 3
            }
            Issue.record("The layout wait accepted a frame beyond its pass limit")
        } catch let failure as Rig.LayoutWaitExpired {
            #expect(failure.description.contains("Waited 2 layout passes for a frame on the third pass"))
        }
        #expect(passes == 2)
    }

    // MARK: The highlight and the click follow the rows

    /// Where the view put a row, and a point inside it.
    private static func middle(_ rig: Rig, _ id: String) -> (x: CGFloat, y: CGFloat) {
        let r = rig.ui.targets.first { $0.target == .jump(id) }!.rect
        return (r.midX, r.midY)
    }

    @Test func theHighlightFollowsRowsThatMoveUnderAStillPointer() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        rig.point(a.x, a.y)
        #expect(rig.ui.hovered == .jump("a"))
        // The session under the pointer ends and the rows below it move up; the pointer has not moved.
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 30))
        try await rig.settleHops("row b to be highlighted") { rig.ui.hovered == .jump("b") }
        #expect(rig.ui.hovered == .jump("b"), "the highlight is on the row under the pointer now")
    }

    @Test func theHighlightFollowsAFramesChangeThatLeavesTheIslandTheSameSize() async throws {
        let rig = try await Rig()
        try await rig.settleStable()  // the open spring is done, so the view stops reporting new frames
        let a = rig.ui.targets.first { $0.target == .jump("a") }!.rect
        rig.point(a.midX, a.midY)
        #expect(rig.ui.hovered == .jump("a"))
        try await rig.settleHops("row a's dismiss button to appear") {
            rig.ui.targets.contains { $0.target == .dismiss("a") }
        }
        // The same height, so no frame report: only the targets say a row moved.
        let moved = [TargetFrame(target: .jump("n"), rect: a), TargetFrame(target: .jump("a"), rect: a.offsetBy(dx: 0, dy: a.height))]
        // The live view keeps reporting its own rows while its animations run out, and a report that lands
        // between the swap and the reading puts the real rows back, so that reading says nothing. A reading
        // that still has the swapped rows is the one the controller's re-read must have answered.
        var hovered: IslandTarget?
        try await rig.waitForLayout("a highlight reading with the swapped rows") {
            rig.ui.targets = moved
            let reading = await rig.readBehindQueuedWork()
            if reading.targets == moved { hovered = reading.hovered }
            return hovered != nil
        }
        #expect(hovered == .jump("n"))
    }

    @Test func aClickRightAfterRowsMovedIsDroppedAndALaterOneLandsOnTheRowUnderThePointer() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        rig.point(a.x, a.y)
        rig.clock.value = 101
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 30))
        try await rig.settleHops("row b to be highlighted") { rig.ui.hovered == .jump("b") }
        rig.clock.value = 101.1
        rig.click(a.x, a.y, at: 101.1)
        await rig.turn()
        #expect(rig.jumps.value.isEmpty, "aimed at a, now over b, and the rows moved 0.1 s ago")
        rig.click(a.x, a.y, at: 101.5)
        await rig.turn()
        #expect(rig.jumps.value == ["b"], "later, the click lands on the row under the pointer")
    }

    @Test func aClickBeforeTheLayoutPassWasReportedIsStillHeldBack() async throws {
        let rig = try await Rig()
        try await rig.settleStable()
        let a = rig.ui.targets.first { $0.target == .jump("a") }!.rect
        rig.point(a.midX, a.midY)
        rig.clock.value = 101
        // The frames changed but the controller has not yet been told (its hop is queued, and nothing runs the loop).
        rig.ui.targets = [TargetFrame(target: .jump("n"), rect: a), TargetFrame(target: .jump("a"), rect: a.offsetBy(dx: 0, dy: a.height))]
        rig.click(a.midX, a.midY, at: 101.05)
        #expect(rig.ui.hovered == .jump("n"), "the click still refreshed the highlight")
        await rig.turn()
        #expect(rig.jumps.value.isEmpty)
    }

    @Test func aStaleHighlightDropsTheClickEvenWhenTheMoveIsOld() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        rig.point(a.x, a.y)
        rig.clock.value = 200
        rig.ui.hovered = .jump("b")  // a highlight that the pointer does not back
        rig.click(a.x, a.y, at: 200)
        #expect(rig.ui.hovered == .jump("a"), "the click refreshed it")
        rig.click(a.x, a.y, at: 200.01)
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test func aNewSessionUnderAFreezeLeavesTheRowUnderThePointerWhereItWas() async throws {
        let rig = try await Rig()
        for id in ["a", "b", "n"] { rig.store.ingest(envelope("UserPromptSubmit", session: id, ts: 5, extra: ["prompt": "go"])) }
        try await rig.settleStable()
        let b = Self.middle(rig, "b")
        rig.point(b.x, b.y)
        #expect(rig.ui.frozen != nil)
        // A started-but-idle session would sort above the working ones, and push every row down.
        rig.store.ingest(envelope("SessionStart", session: "new", ts: 40))
        try await rig.settleHops("the new row to appear") { rig.ui.targets.contains { $0.target == .jump("new") } }
        try await rig.settleStable()
        #expect(rig.ui.hovered == .jump("b"))
        #expect(rig.controller.hit(CGPoint(x: b.x, y: b.y)) == .jump("b"))
        // Settling animations move a row by a fraction of a point; a push down is a whole row.
        #expect(abs(Self.middle(rig, "b").y - b.y) < 2)
    }

    @Test func aSubagentStartingAboveAFrozenRowLeavesTheRowUnderThePointerWhereItWas() async throws {
        let rig = try await Rig()
        for id in ["a", "b", "n"] { rig.store.ingest(envelope("UserPromptSubmit", session: id, ts: 5, extra: ["prompt": "go"])) }
        try await rig.settleStable()
        let b = Self.middle(rig, "b")
        #expect(Self.middle(rig, "a").y < b.y)
        rig.point(b.x, b.y)
        #expect(rig.ui.frozen != nil)
        rig.store.ingest(envelope("SubagentStart", session: "a", ts: 40, extra: ["agent_id": "w1", "agent_type": "Explore"]))
        #expect(rig.store.sessions["a"]?.runningSubagentCount == 1)
        try await rig.settleHops("row b to appear under the freeze") { rig.ui.targets.contains { $0.target == .jump("b") } }
        try await rig.settleStable()
        #expect(rig.ui.hovered == .jump("b"))
        #expect(rig.controller.hit(CGPoint(x: b.x, y: b.y)) == .jump("b"))
        #expect(abs(Self.middle(rig, "b").y - b.y) < 2)
        #expect(!rig.ui.targets.contains { $0.target == .agentTree("a") }, "the tree the freeze has no room for is not drawn")

        // Re-opened with the pointer outside, the freeze lets go: the tree is laid out and b sits below it.
        rig.point(nil)
        // Give the offscreen view a layout turn while the pending close still holds the rows.
        try await rig.settleStable()
        #expect(rig.ui.frozen != nil)
        #expect(!rig.ui.hovering)
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.ui.frozen == nil)
        let laidOut = { [ui = rig.ui] in
            ui.targets.contains { $0.target == .agentTree("a") } && ui.targets.contains { $0.target == .jump("b") }
        }
        try await rig.settleHops("row a's tree and row b to appear after reopening", laidOut)
        try await rig.settleStable()
        try #require(laidOut())
        #expect(abs(Self.middle(rig, "b").y - (b.y + AgentTreeLayout.summaryHeight)) < 2)
    }

    @Test func openingATreeUnderAFreezeMakesRoomForItsRows() async throws {
        let rig = try await Rig()
        for id in ["a", "b", "n"] { rig.store.ingest(envelope("UserPromptSubmit", session: id, ts: 5, extra: ["prompt": "go"])) }
        rig.store.ingest(envelope("SubagentStart", session: "a", ts: 40, extra: ["agent_id": "w1", "agent_type": "Explore"]))
        try await rig.settleHops("row a's tree to appear") { rig.ui.targets.contains { $0.target == .agentTree("a") } }
        try await rig.settleStable()
        let summary = try #require(rig.ui.targets.first { $0.target == .agentTree("a") }).rect
        let b = Self.middle(rig, "b")
        #expect(summary.maxY <= b.y, "b sits below a's tree")
        rig.clock.value = 500
        rig.point(summary.midX, summary.midY)
        #expect(rig.ui.frozen?.treeHeights["a"] == AgentTreeLayout.summaryHeight)
        rig.clock.value = 501
        rig.click(summary.midX, summary.midY, at: 501)
        let opened = { [ui = rig.ui] in
            ui.targets.contains { $0.target == .agentNode(session: "a", agent: "w1") } && ui.targets.contains { $0.target == .jump("b") }
        }
        try await rig.settleHops("row a's opened tree and row b to appear", opened)
        try await rig.settleStable()
        try #require(opened())
        // The owner asked for the rows, so the freeze takes the open height and b moves down by one line.
        #expect(rig.ui.frozen?.treeHeights["a"] == AgentTreeLayout.summaryHeight + AgentTreeLayout.rowHeight)
        #expect(abs(Self.middle(rig, "b").y - (b.y + AgentTreeLayout.rowHeight)) < 2)
    }

    @Test func aClickWithNoMouseMovedBeforeItLandsOnTheRowUnderThePointer() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        let b = Self.middle(rig, "b")
        rig.point(a.x, a.y)
        rig.clock.value = 200
        // The pointer jumps to b and clicks with no mouse-moved event between: the highlight is still on a.
        rig.pointer.value = NSPoint(x: rig.panel.frame.minX + b.x, y: rig.panel.frame.maxY - b.y)
        #expect(rig.ui.hovered == .jump("a"))
        rig.click(b.x, b.y, at: 200)
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
    }

    @Test func rowsThatMovedWithAScrollAreNotHeldBack() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        rig.point(a.x, a.y)
        rig.clock.value = 300
        rig.controller.noteScroll()
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 30))  // stands in for the list moving
        try await rig.settleHops("row b to be highlighted") { rig.ui.hovered == .jump("b") }
        rig.clock.value = 300.05
        rig.click(a.x, a.y, at: 300.05)
        await rig.turn()
        #expect(rig.jumps.value == ["b"], "the highlight followed the scroll, so the click lands on what is highlighted")
    }

    @Test func movingThePointerAfterRowsMovedClearsTheHoldBack() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        rig.point(a.x, a.y)
        rig.clock.value = 400
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 30))
        try await rig.settleHops("row b to be highlighted") { rig.ui.hovered == .jump("b") }
        rig.clock.value = 400.05
        rig.point(a.x + 6, a.y)  // the owner re-aims, still on the row that is now there
        rig.clock.value = 400.1
        rig.click(a.x + 6, a.y, at: 400.1)
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
    }

    @Test func aNudgeAcrossARowEdgeIsThePointerMovingNotTheRows() async throws {
        let rig = try await Rig()
        try await rig.settleStable()
        let (upper, lower) = try rig.adjacentRowFrames()
        let x = upper.midX, edge = upper.maxY
        rig.ui.targets = [TargetFrame(target: .jump("a"), rect: upper), TargetFrame(target: .jump("b"), rect: lower)]
        rig.ui.listRegion = nil
        rig.clock.value = 600
        rig.point(x, edge - 0.4)
        #expect(rig.ui.hovered == .jump("a"))
        rig.clock.value = 601
        rig.point(x, edge + 0.4)  // under two points, over the edge
        #expect(rig.ui.hovered == .jump("b"))
        rig.click(x, edge + 0.4, at: 601.1)
        await rig.turn()
        #expect(rig.jumps.value == ["b"], "nothing moved but the pointer, so the click is not held back")
    }

    @Test func aNudgeWhileTheRowsReallyMovedIsStillHeldBack() async throws {
        let rig = try await Rig()
        try await rig.settleStable()
        let (upper, lower) = try rig.adjacentRowFrames()
        let x = upper.midX, edge = upper.maxY
        rig.ui.targets = [TargetFrame(target: .jump("a"), rect: upper), TargetFrame(target: .jump("b"), rect: lower)]
        rig.ui.listRegion = nil
        rig.clock.value = 700
        rig.point(x, edge - 0.4)
        #expect(rig.ui.hovered == .jump("a"))
        rig.clock.value = 701
        rig.ui.targets = [TargetFrame(target: .jump("b"), rect: upper), TargetFrame(target: .jump("a"), rect: lower)]
        rig.point(x, edge + 0.4)
        #expect(rig.ui.hovered == .jump("a"))
        rig.click(x, edge + 0.4, at: 701.1)
        await rig.turn()
        #expect(rig.jumps.value.isEmpty)
    }

    @Test func aPointerJitterBelowTwoPointsDoesNotClearTheHoldBack() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        rig.point(a.x, a.y)
        rig.clock.value = 500
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 30))
        try await rig.settleHops("row b to be highlighted") { rig.ui.hovered == .jump("b") }
        rig.point(a.x + 1, a.y)
        rig.clock.value = 500.1
        rig.click(a.x + 1, a.y, at: 500.1)
        await rig.turn()
        #expect(rig.jumps.value.isEmpty)
    }

    @Test func movingThePointerOntoARowDoesNotDelayTheClick() async throws {
        let rig = try await Rig()
        let a = Self.middle(rig, "a")
        let b = Self.middle(rig, "b")
        rig.point(a.x, a.y)
        rig.clock.value = 105
        rig.point(b.x, b.y)  // the pointer moves: that is the owner's aim, not a layout change
        rig.click(b.x, b.y, at: 105.05)
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
    }

    // MARK: Peek

    @Test func aPeekThatSwitchesSessionsHoldsBackAClickForTheSettleTime() async throws {
        let rig = try await Rig(sessions: [], expanded: false)
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 1))
        rig.store.ingest(envelope("SessionStart", session: "b", ts: 2))
        rig.controller.set(.collapsed)
        rig.store.ingest(agentEnvelope("StopFailure", session: "a", ts: 10, extra: ["error": "rate limited"]))
        #expect(rig.ui.mode == .peek && rig.ui.peekID == "a")
        try await rig.settleHops("the peek row for a to appear") { rig.ui.targets.contains { $0.target == .jump("a") } }
        // From here on nothing runs the loop, so the view cannot replace these frames: the same
        // row sits under the pointer before and after the swap, and only the swap itself is timed.
        rig.ui.targets = [rig.row("b", y: 40)]
        rig.point(rig.centre, 60)
        #expect(rig.ui.hovering)
        rig.clock.value = 105
        rig.store.ingest(agentEnvelope("PreToolUse", session: "b", ts: 20, extra: askQuestion))
        #expect(rig.ui.peekID == "b", "a question outranks an error")
        rig.click(rig.centre, 60, at: 105.3)  // past the 0.25 s open guard, inside 0.4 s
        await rig.turn()
        #expect(rig.jumps.value.isEmpty, "the row under the pointer changed 0.3 s ago")
        rig.click(rig.centre, 60, at: 105.5)
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
    }

    // MARK: The freeze

    @Test func brushingOutAndBackWithinTheLeaveDelayKeepsTheFrozenOrder() async throws {
        let rig = try await Rig()
        rig.point(rig.centre, 100)
        let frozen = rig.ui.frozen
        #expect(frozen != nil, "the pointer is in the open island")
        // A newcomer: a rebuilt freeze would include it.
        rig.store.ingest(envelope("SessionStart", session: "late", ts: 50))
        rig.point(nil)
        #expect(!rig.ui.hovering)
        #expect(rig.closes.value.count == 1, "the leave close is waiting")
        #expect(rig.ui.frozen == frozen, "the order holds through the delay")
        rig.point(rig.centre, 100)
        #expect(rig.ui.frozen == frozen, "back inside, the same rows are where they were")
        #expect(rig.ui.frozen?.slots["late"] == nil)
        #expect(rig.ui.mode == .expanded)
    }

    @Test func theFreezeEndsWhenTheIslandCollapses() async throws {
        let rig = try await Rig()
        rig.point(rig.centre, 100)
        #expect(rig.ui.frozen != nil)
        rig.point(nil)
        rig.closes.value.forEach { $0.perform() }
        #expect(rig.ui.mode == .collapsed)
        #expect(rig.ui.frozen == nil)
    }

    @Test func openingTheFinderWithThePointerOutsideReleasesTheFreeze() async throws {
        let rig = try await Rig()
        rig.point(rig.centre, 100)
        #expect(rig.ui.frozen != nil)
        rig.point(nil)
        #expect(rig.ui.frozen != nil, "held through the leave delay")
        rig.panel.keyAllowed = true
        rig.controller.key(keyCode: 3, characters: "f", modifiers: [.command])  // find
        #expect(rig.ui.finderOpen)
        #expect(rig.ui.frozen == nil, "the leave close was cancelled, so nothing holds the order")
    }

    @Test func reopeningExpandedWithThePointerOutsideReleasesTheFreeze() async throws {
        let rig = try await Rig()
        rig.point(rig.centre, 100)
        rig.point(nil)
        #expect(rig.ui.frozen != nil)
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.ui.frozen == nil)
        // With the pointer inside, a re-open keeps the order.
        rig.point(rig.centre, 100)
        #expect(rig.ui.frozen != nil)
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.ui.frozen != nil)
    }

    @Test func aFreshOpenFreezesTheOrderAfresh() async throws {
        let rig = try await Rig()
        rig.point(rig.centre, 100)
        rig.controller.set(.collapsed)
        #expect(rig.ui.frozen == nil)
        rig.store.ingest(envelope("SessionStart", session: "late", ts: 50))
        rig.controller.set(.expanded, opener: .click)
        rig.point(rig.centre, 100)
        #expect(rig.ui.frozen?.slots["late"] != nil, "a new open starts from the live order")
    }

    @Test func aPointerThatNeverEnteredFreezesNothing() async throws {
        let rig = try await Rig()
        #expect(rig.ui.frozen == nil)
        rig.point(nil)
        #expect(rig.ui.frozen == nil)
    }
}

// MARK: - Rows in one folder

@Suite struct SameFolderRowLabelTests {
    private let utc = TimeZone(identifier: "UTC")!
    private let gb = Locale(identifier: "en_GB")

    private func rows(_ specs: [(id: String, cwd: String, branch: String?, start: Double)]) -> [AgentSession] {
        specs.map { spec in
            var s = AgentSession(id: spec.id, at: at(spec.start))
            s.cwd = spec.cwd
            s.branch = spec.branch
            s.startedAt = at(spec.start)
            return s
        }
    }

    private func labels(_ rows: [AgentSession]) -> RowLabels { RowLabels(rows, timeZone: utc, locale: gb) }

    @Test func twoRowsInOneFolderWithNoBranchShowWhenEachStarted() {
        let l = labels(rows([("a", "/w/app", nil, 0), ("b", "/w/app", nil, 3600)]))
        #expect(l.tags == ["a": "started 13:46", "b": "started 14:46"])
        #expect(l.trailing("a") == "started 13:46")
    }

    @Test func rowsThatStartedInTheSameMinuteShowAShortIdInstead() {
        let l = labels(rows([("a1b2c3", "/w/app", nil, 0), ("a1b2d4", "/w/app", nil, 10)]))
        #expect(l.tags == ["a1b2c3": "id a1b2c", "a1b2d4": "id a1b2d"])
        let plain = labels(rows([("f00dbeef", "/w/app", nil, 0), ("c0ffee11", "/w/app", nil, 10)]))
        #expect(plain.tags == ["f00dbeef": "id f00d", "c0ffee11": "id c0ff"])
    }

    @Test func aCodexThreadsTagIsTheEndOfItsIdBecauseTheStartIsATimestamp() {
        // Two threads made a second apart share their first characters; the tag is read from the end.
        let a = "019a4f00-2c1d-7000-8000-0000000007a1", b = "019a4f00-2c1e-7000-8000-0000000007b2"
        let l = labels(rows([(a, "/w/app", nil, 0), (b, "/w/app", nil, 10)]))
        #expect(l.tags == [a: "id 07a1", b: "id 07b2"])
        // From the start they would both read "id 019a" and tell nothing.
        #expect(String(a.prefix(4)) == String(b.prefix(4)))
    }

    @Test func everyIdTagStopsAtSixCharacters() {
        let ids = ["abcdef01", "abcdef02"]  // share six characters: cannot be told apart within the cap
        let l = labels(rows([(ids[0], "/w/app", nil, 0), (ids[1], "/w/app", nil, 10)]))
        #expect(l.tags == [ids[0]: "id abcdef", ids[1]: "id abcdef"])
        let uuids = ["019a4f00-2c1d-7000-8000-000012345678", "019a4f00-2c1e-7000-8000-ff0012345678"]
        let u = labels(rows([(uuids[0], "/w/app", nil, 0), (uuids[1], "/w/app", nil, 10)]))
        #expect(u.tags.values.allSatisfy { $0.count <= "id ".count + RowLabels.idTagLimit })
    }

    @Test func aRowWithNoKnownStartShowsAShortId() {
        var rs = rows([("a1b2c3", "/w/app", nil, 0), ("zzzz99", "/w/app", nil, 3600)])
        rs[0].startedAt = .distantPast
        let l = labels(rs)
        #expect(l.tags["a1b2c3"] == "id a1b2")
        #expect(l.tags["zzzz99"] == "started 14:46")
    }

    @Test func rowsOnDifferentBranchesNeedNoTag() {
        let l = labels(rows([("a", "/w/app", "feat/x", 0), ("b", "/w/app", "feat/y", 60)]))
        #expect(l.tags.isEmpty)
        #expect(l.trailing("a") == nil)
    }

    @Test func aRowOnTheDefaultBranchBesideAFeatureBranchIsTheOneTagged() {
        let l = labels(rows([("a", "/w/app", "feat/x", 0), ("b", "/w/app", "main", 3600)]))
        #expect(l.tags == ["b": "started 14:46"])
        #expect(l.trailing("a") == nil)
    }

    @Test func twoRowsOnTheSameBranchAreBothTagged() {
        let rs = rows([("a", "/w/app", "feat/x", 0), ("b", "/w/app", "feat/x", 3600)])
        let l = labels(rs)
        #expect(l.tags == ["a": "started 13:46", "b": "started 14:46"])
        #expect(l.trailing("a") == "· started 13:46", "after the branch, which is the same on both")
        let plan = RowMeasure.plan(rs[0], labels: l, peek: false)
        #expect(plan.parts.last == "feat/x · started 13:46", "\(plan.parts)")
    }

    @Test func aPullRequestKeepsItsPlaceAndTheTagFollowsIt() {
        var rs = rows([("a", "/w/app", "feat/x", 0), ("b", "/w/app", "feat/x", 3600)])
        rs[0].pullRequest = PullRequest(number: 27, isDraft: true, url: URL(string: "https://example.test/pull/27")!)
        let l = labels(rs)
        #expect(l.trailing("a") == "#27 draft · started 13:46")
        #expect(l.trailing("b") == "· started 14:46")
    }

    @Test func rowsInDifferentFoldersAndLoneRowsAreLeftAlone() {
        #expect(labels(rows([("a", "/w/app", nil, 0), ("b", "/w/api", nil, 3600)])).tags.isEmpty)
        #expect(labels(rows([("a", "/w/app", nil, 0)])).tags.isEmpty)
        #expect(labels([]).tags.isEmpty)
    }

    @Test func aTrailingSlashIsTheSameFolderAndAnEmptyOneIsNoFolder() {
        #expect(labels(rows([("a", "/w/app", nil, 0), ("b", "/w/app/", nil, 3600)])).tags.count == 2)
        #expect(labels(rows([("a", "", nil, 0), ("b", "", nil, 3600)])).tags.isEmpty)
    }

    @Test func onlyTheRowsSharingAFolderAreTagged() {
        let l = labels(rows([("a", "/w/app", nil, 0), ("b", "/w/app", nil, 3600), ("c", "/w/api", nil, 60)]))
        #expect(Set(l.tags.keys) == ["a", "b"])
    }

    @Test func theTagIsDrawnWhereABranchWouldBe() {
        var rs = rows([("a", "/w/app", nil, 0), ("b", "/w/app", nil, 3600)])
        rs[0].title = "Fix the parser"
        rs[1].title = "Fix the lexer"
        let l = labels(rs)
        let plan = RowMeasure.plan(rs[0], labels: l, peek: false)
        #expect(plan.parts.last == "started 13:46", "\(plan.parts)")
        let none = RowMeasure.plan(rs[0], labels: labels([rs[0]]), peek: false)
        #expect(!none.parts.contains { $0.hasPrefix("started") })
    }

    @Test func aLongTitleKeepsTheTagOnItsOwnLine() {
        var rs = rows([("a", "/w/app", nil, 0), ("b", "/w/app", nil, 3600)])
        for i in rs.indices { rs[i].title = String(repeating: "A very long title that fills the line ", count: 3) + "\(i)" }
        let plan = RowMeasure.plan(rs[1], labels: labels(rs), peek: false)
        #expect(plan.placement == .below)
        #expect(plan.parts.last == "started 14:46")
    }
}

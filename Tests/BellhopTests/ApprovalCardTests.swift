import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// MARK: - Fixtures

private let home = "/Users/test"

private func request(_ id: String, session: String, agent: String = "claude", tool: String = "Bash",
                     input: [String: Any]? = ["command": "npm test"], age: TimeInterval = 10,
                     oversize: Bool = false) -> LocalRequest {
    LocalRequest(id: id, agent: agent, sessionID: session, agentID: nil, tool: tool, cwd: "\(home)/Projects/site",
                 detail: ApprovalDetail.render(tool: tool, input: input, cwd: "\(home)/Projects/site",
                                               oversize: oversize, home: home),
                 offeredAt: -age)
}

private func lines(_ count: Int) -> String { (0..<count).map { "line \($0 + 1)" }.joined(separator: "\n") }

// MARK: - The drawn width of a row is the width that was measured

@MainActor
@Suite struct ApprovalCardRowWidthTests {
    init() { _ = TestEnv.support }

    private static let samples: [(String, [String: Any])] = [
        ("Bash", ["command": "npm test -- --filter RetryPolicy"]),
        ("Bash", ["command": "echo caf\u{E9} \u{202E}evil\u{200B}\u{200B}\u{200B}\u{200B} done"]),
        ("Bash", ["command": String(repeating: "abcdefghij", count: 20)]),
        ("Bash", ["command": "swift test --filter 'ClickPolicyTests|KeyPolicyTests' --parallel --enable-code-coverage --verbose --skip-build"]),
        ("Edit", ["file_path": "Sources/Bellhop/Motion.swift", "old_string": "a = 0.12", "new_string": "a = 0.08\u{200B}"]),
        ("Edit", ["file_path": "notes.md", "old_string": "na\u{EF}ve \u{2014} caf\u{E9}", "new_string": "\u{65E5}\u{672C}\u{8A9E}"]),
        ("Write", ["file_path": "a.txt", "content": lines(6)]),
    ]

    private final class Width { var value: CGFloat = 0 }

    /// The width the view draws a row at: what SwiftUI's layout gave it, read from inside the render.
    private func drawn(_ runs: [ApprovalDetail.Run]) -> CGFloat {
        let width = Width()
        let view = ApprovalRowView(runs: runs).background(GeometryReader { proxy in
            width.value = proxy.size.width
            return Color.clear
        })
        _ = ImageRenderer(content: view).cgImage
        return width.value
    }

    @Test func everyRowDrawsAtTheWidthItWasMeasuredAt() async {
        for (tool, input) in Self.samples {
            let detail = ApprovalDetail.render(tool: tool, input: input, cwd: "\(home)/Projects/site", oversize: false, home: home)
            let all = [detail.question] + detail.directory + detail.rows
            for runs in all {
                let measured = ApprovalDetail.width(of: runs)
                let width = drawn(runs)
                #expect(abs(width - measured) <= 0.5, "\(tool): drawn \(width) measured \(measured) for \(ApprovalDetail.spoken(runs))")
                if detail.complete {
                    #expect(width <= ApprovalDetail.boxWidth + 0.5, "\(tool): a row of a complete request is wider than the box")
                }
            }
        }
    }

    @Test func aWrappedRowIsCountedWithItsMark() async {
        let detail = ApprovalDetail.render(tool: "Bash", input: ["command": String(repeating: "x", count: 150)],
                                           cwd: "\(home)/p", oversize: false, home: home)
        #expect(detail.rows.count > 1)
        #expect(detail.rows.dropFirst().allSatisfy { $0.first == .wrap })
        for row in detail.rows {
            #expect(abs(drawn(row) - ApprovalDetail.width(of: row)) <= 0.5, "\(row): drawn \(drawn(row)) measured \(ApprovalDetail.width(of: row))")
        }
    }

    @Test func theTextColumnGivesTheBoxItsMeasuredWidth() async {
        #expect(ApprovalLayout.textColumn - 2 * ApprovalLayout.boxHorizontal == ApprovalDetail.boxWidth)
    }
}

// MARK: - The rig: a real panel, a fake coordinator, an injected clock

@MainActor
private final class CardRig {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    let controller: IslandController
    let pointer = Box(NSPoint(x: -5000, y: -5000))
    let clock = Box<TimeInterval>(100)
    /// Every effect in the order it happened: "decide r1 allow", "handBack s1", "jump s1".
    let events = Box<[String]>([])
    let requests: Box<[LocalRequest]>
    /// What `decide` answers; a refused decision leaves the request waiting.
    let accepts = Box(true)
    let timers = Box<[DispatchWorkItem]>([])

    var panel: IslandPanel { controller.islandPanel! }
    var ui: IslandUI { controller.ui }
    var decisions: [String] { events.value.filter { $0.hasPrefix("decide") } }

    private static let iconsOff: Void = { AgentIcons.shared.enabled = false }()

    /// A rig with the island opened the way `opener` says, and its card laid out.
    static func make(_ list: [LocalRequest], sessions: [String]? = nil, opener: Opener? = .click,
                     agents: [String: String] = [:]) async -> CardRig {
        let rig = CardRig(list, sessions: sessions, agents: agents)
        if let opener {
            rig.controller.set(.expanded, opener: opener)
            await rig.settle {
                rig.ui.targets.contains { $0.target == .approvalCard || $0.target == .approval(.claim) }
                    || (list.isEmpty && rig.ui.targets.contains { $0.target.inList })
            }
            await rig.settleStable()
        }
        return rig
    }

    private init(_ list: [LocalRequest], sessions: [String]?, agents: [String: String]) {
        _ = TestEnv.support
        Self.iconsOff
        requests = Box(list)
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let c = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks())
        controller = c
        let (pointer, clock, events, requests, accepts, timers) = (pointer, clock, events, requests, accepts, timers)
        c.pointerLocation = { pointer.value }
        c.uptime = { clock.value }
        c.scheduleClose = { _, _ in }
        c.scheduleArm = { _, work in timers.value.append(work) }
        c.runHooks = { _, _ in }
        c.runJump = { session, done in
            events.value.append("jump \(session.id)")
            done(nil)
        }
        c.approvals = LocalApprovals(
            requests: { requests.value },
            decide: { id, decision in
                events.value.append("decide \(id) \(decision == .allow ? "allow" : "deny")")
                guard accepts.value else { return false }
                requests.value.removeAll { $0.id == id }
                return true
            },
            handBack: { id in
                events.value.append("handBack \(id)")
                requests.value.removeAll { $0.sessionID == id }
            })
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
        let settings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"), legacySound: { true })
        c.soundStore = settings
        c.soundLibrary = library
        c.sounds = SoundPlayer(store: settings, library: library, output: RecordingOutput())
        c.buildWindow()
        c.islandPanel?.ordersFront = false
        c.islandPanel?.setFrame(NSRect(origin: c.islandPanel!.frame.origin, size: Metrics.panelSize(notch: c.ui.notch)), display: true)
        c.connectStore()
        let ids = sessions ?? Array(Set(list.map(\.sessionID))).sorted()
        for (i, id) in ids.enumerated() {
            var e = envelope("SessionStart", session: id, ts: Double(i + 1), cwd: "\(home)/Projects/site")
            if let agent = agents[id] { e["agent"] = agent }
            store.ingest(e)
        }
    }

    /// One main-queue turn after everything already queued: the controller's hops run in it.
    func turn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    /// Lets the view lay out and the controller's queued hops run until `until` holds. It waits on
    /// state; the short sleep only lets the run loop go idle so the view commits, and the deadline
    /// only stops a hung run. A nested `RunLoop.run` here would starve other suites' async tests.
    func settle(_ until: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !until(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
            await turn()
        }
    }

    /// Until the frames stop changing. It waits on state; the deadline only stops a hung run.
    func settleStable() async {
        var last = ui.targets, same = 0
        let deadline = Date().addingTimeInterval(5)
        while same < 6, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
            await turn()
            same = ui.targets == last ? same + 1 : 0
            last = ui.targets
        }
    }

    func frame(_ target: IslandTarget) -> CGRect? { ui.targets.first { $0.target == target }?.rect }

    /// A second goes by, and the timer the controller set for the end of it fires.
    func armTheCard(settleAfter: Bool = true) async {
        clock.value += ApprovalArming.delay + 0.01
        for work in timers.value where !work.isCancelled { work.perform() }
        timers.value = []
        if settleAfter { await settleStable() }
    }

    func advance(_ seconds: TimeInterval) { clock.value += seconds }

    /// Island coordinates, top-left origin.
    func point(_ x: CGFloat, _ y: CGFloat) {
        pointer.value = NSPoint(x: panel.frame.minX + x, y: panel.frame.maxY - y)
        controller.refreshPointer()
    }

    func pointOn(_ target: IslandTarget) {
        let r = frame(target)!
        point(r.midX, r.midY)
    }

    func click(_ target: IslandTarget, count: Int = 1) {
        let r = frame(target)!
        let v = panel.contentView!
        pointOn(target)
        controller.click(inWindow: v.convert(CGPoint(x: r.midX, y: v.isFlipped ? r.midY : v.bounds.height - r.midY), to: nil),
                         timestamp: clock.value, clickCount: count)
    }

    func chord(isRepeat: Bool = false) {
        controller.key(keyCode: 36, characters: "\r", modifiers: .command, isRepeat: isRepeat)
    }

    func denyChord() { controller.key(keyCode: 2, characters: "d", modifiers: .command) }

    /// The card ready for a chord: armed, a touch in this open, focus on the card.
    func readyForChord() async {
        await armTheCard()
        controller.key(keyCode: 125, characters: nil)
    }

    func reopen() async {
        controller.set(.collapsed)
        controller.set(.expanded, opener: .click)
        await settle { self.frame(.approvalCard) != nil }
        await settleStable()
    }
}

private func one() -> [LocalRequest] { [request("r1", session: "a")] }

// MARK: - The card's size and where it sits

@MainActor
@Suite struct ApprovalCardGeometryTests {
    private func shape(_ r: LocalRequest) -> CGFloat {
        ApprovalLayout.cardHeight(directoryRows: r.detail.directory.count, detailRows: r.detail.rows.count,
                                  complete: r.detail.complete)
    }

    @Test(arguments: [1, 3, 20])
    func theCardIsAsTallAsItsRowsSay(rows: Int) async {
        let r = request("r1", session: "a", input: ["command": lines(rows)])
        #expect(r.detail.rows.count == rows)
        #expect(r.canAllow)
        let rig = await CardRig.make([r])
        let card = rig.frame(.approvalCard)!
        #expect(abs(card.height - shape(r)) <= 0.5, "\(card.height) vs \(shape(r))")
        #expect(abs(card.minY - (rig.ui.notch.height + ApprovalLayout.blockTop)) <= 0.5)
        #expect(Metrics.frameSize(.expanded, rig.ui, rig.controller.store.ordered, []).height <= Metrics.panelSize(notch: rig.ui.notch).height)
    }

    @Test func aRequestTooLongToShowWholeHasItsNoticeLine() async {
        let r = request("r1", session: "a", tool: "Write", input: ["file_path": "f.txt", "content": lines(30)])
        #expect(!r.canAllow)
        let rig = await CardRig.make([r])
        let card = rig.frame(.approvalCard)!
        #expect(abs(card.height - shape(r)) <= 0.5)
        #expect(card.height > ApprovalLayout.cardHeight(directoryRows: 1, detailRows: ApprovalDetail.maxRows, complete: true))
        await rig.armTheCard()
        #expect(rig.frame(.approval(.deny("r1"))) != nil)
        #expect(rig.frame(.approval(.allow("r1"))) == nil, "an incomplete request has no Allow button")
        #expect(rig.frame(.approval(.terminal("a"))) != nil)
    }

    @Test(arguments: [0, 1, 3])
    func stubsStackUnderTheCardAtTheirOwnHeight(stubs: Int) async {
        let list = [request("r0", session: "s0", age: 100)] + (0..<stubs).map { request("r\($0 + 1)", session: "s\($0 + 1)", age: 50 - Double($0)) }
        let rig = await CardRig.make(list)
        let ui = rig.ui
        let size = Metrics.approvalBlock(ui)
        #expect(size.visibleStubs == stubs)
        let card = rig.frame(.approvalCard)!
        for i in 0..<stubs {
            let stub = rig.frame(.approval(.show("s\(i + 1)")))!
            #expect(abs(stub.height - ApprovalLayout.stubHeight) <= 0.5)
            #expect(abs(stub.minY - (card.maxY + ApprovalLayout.stubGap + CGFloat(i) * (ApprovalLayout.stubHeight + ApprovalLayout.stubGap))) <= 0.5)
        }
        let body = Metrics.frameSize(.expanded, ui, rig.controller.store.ordered, [])
        #expect(card.maxY <= body.height)
    }

    @Test func moreStubsThanThreeBecomeOneLine() async {
        let list = (0..<6).map { request("r\($0)", session: "s\($0)", age: 100 - Double($0)) }
        let rig = await CardRig.make(list)
        let size = Metrics.approvalBlock(rig.ui)
        #expect(size.visibleStubs == ApprovalLayout.maxStubs)
        #expect(size.hiddenStubs == 2)
        #expect(rig.frame(.approval(.show("s4"))) == nil)
    }

    @Test func theTallestBlockFitsTheListAndThePanel() async {
        let list = [request("r0", session: "s0", tool: "Write", input: ["file_path": "f", "content": lines(30)], age: 100)]
            + (1...4).map { request("r\($0)", session: "s\($0)", age: 50) }
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        let queues = ApprovalQueues(requests: list)
        ui.approval = ApprovalDisplay(open: queues.open, position: queues.position, stubs: queues.stubs, userOpened: true)
        ui.notices.raise(.restartAfterUpdate)
        let block = Metrics.approvalBlock(ui)
        #expect(block.height + Metrics.noticesHeight(ui) <= Metrics.maxList)
        let body = Metrics.bodySize(.expanded, ui, [], [])
        #expect(body.height <= Metrics.panelSize(notch: ui.notch).height - Metrics.shadowBelow)
    }

    @Test func noCardMeansNoBlock() async {
        let ui = IslandUI()
        #expect(Metrics.approvalHeight(ui) == 0)
        let rig = await CardRig.make([], sessions: ["a"])
        #expect(rig.ui.approval.open == nil)
        #expect(rig.frame(.approvalCard) == nil)
    }
}

// MARK: - Which keys reach the card

@MainActor
@Suite struct ApprovalCardKeyTests {
    @Test func noApprovalControlIsInTheKeyboardOrder() async {
        let rig = await CardRig.make([request("r1", session: "a"), request("r2", session: "b", age: 5)])
        await rig.armTheCard()
        let rows = rig.controller.keyRows()
        #expect(!rows.contains { if case .approval = $0 { true } else { false } })
        #expect(rows.filter { $0 == .approvalCard }.count == 1)
        #expect(rows.firstIndex(of: .approvalCard)! < rows.firstIndex(of: .jump("a"))!)
    }

    @Test func aNoticeComesBeforeTheCardInTheOrder() async {
        let rig = await CardRig.make(one())
        rig.ui.notices.raise(.restartAfterUpdate)
        let rows = rig.controller.keyRows()
        #expect(rows.first == .notice(.restart))
        #expect(rows.firstIndex(of: .approvalCard) == 1)
    }

    @Test func theCardIsNotAStopOnAHoverOpenedIsland() async {
        let rig = await CardRig.make(one(), opener: .hover)
        #expect(!rig.controller.keyRows().contains(.approvalCard))
    }

    @Test func theCardIsNotAStopWithoutARequest() async {
        let rig = await CardRig.make([], sessions: ["a"])
        #expect(!rig.controller.keyRows().contains(.approvalCard))
    }

    /// Return, the keypad's Enter, Space and the digits, with the highlight on every control the
    /// card has and the card armed.
    @Test(arguments: [
        IslandTarget.approval(.allow("r1")), .approval(.deny("r1")), .approval(.claim),
        .approval(.terminal("a")), .approval(.show("b")), .approvalCard,
    ])
    func plainKeysNeverPressACardControl(highlighted: IslandTarget) async {
        let rig = await CardRig.make([request("r1", session: "a"), request("r2", session: "b", age: 5)])
        await rig.readyForChord()
        rig.ui.hovered = highlighted
        for (code, characters) in [(36, "\r"), (76, "\u{3}"), (49, " "), (18, "1"), (19, "2"), (20, "3")] as [(Int, String)] {
            rig.controller.key(keyCode: code, characters: characters)
        }
        #expect(rig.decisions.isEmpty, "\(rig.events.value)")
    }

    @Test func theHighlightedCardDoesNothingOnReturnSpaceOrDelete() async {
        let rig = await CardRig.make(one())
        await rig.readyForChord()
        #expect(rig.ui.hovered == .approvalCard)
        for (code, characters) in [(36, "\r"), (76, "\u{3}"), (49, " "), (51, "\u{7F}"), (117, "")] as [(Int, String)] {
            rig.controller.key(keyCode: code, characters: characters)
        }
        #expect(rig.events.value.isEmpty)
        #expect(rig.controller.store.sessions["a"] != nil, "Delete removed nothing")
        #expect(rig.ui.approval.open?.id == "r1")
    }

    @Test func digitsStillCountSessionsOnly() async {
        let rig = await CardRig.make([request("r1", session: "a")], sessions: ["a", "b"])
        let first = rig.controller.keyRows().first { if case .jump = $0 { true } else { false } }!.sessionID!
        rig.controller.key(keyCode: 18, characters: "1")
        await rig.turn()
        #expect(rig.events.value.last == "jump \(first)")
        #expect(rig.decisions.isEmpty)
    }

    @Test func tabAndShiftTabWalkTheListLikeDownAndUp() async {
        let rig = await CardRig.make([request("r1", session: "a")], sessions: ["a", "b"])
        let rows = rig.controller.keyRows()
        rig.controller.key(keyCode: 48, characters: "\t")
        #expect(rig.ui.hovered == rows[0])
        rig.controller.key(keyCode: 48, characters: "\t")
        #expect(rig.ui.hovered == rows[1])
        rig.controller.key(keyCode: 48, characters: "\u{19}", modifiers: .shift)
        #expect(rig.ui.hovered == rows[0])
    }

    @Test func tabDoesNothingInSettingsTheFinderAndNewTask() async {
        let rig = await CardRig.make(one())
        for open in [\IslandUI.settingsOpen, \IslandUI.finderOpen, \IslandUI.newTaskOpen] {
            rig.ui[keyPath: open] = true
            rig.ui.hovered = nil
            rig.controller.key(keyCode: 48, characters: "\t")
            #expect(rig.ui.hovered == nil)
            rig.ui[keyPath: open] = false
        }
    }
}

// MARK: - The chords

@MainActor
@Suite struct ApprovalCardChordTests {
    @Test func commandReturnAllowsAndCommandDDeniesOnAnArmedFocusedCard() async {
        let rig = await CardRig.make(one())
        await rig.readyForChord()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])

        let other = await CardRig.make(one())
        await other.readyForChord()
        other.denyChord()
        #expect(other.events.value == ["decide r1 deny"])
    }

    @Test func theHotKeyThenAnImmediateChordDecidesNothing() async {
        let rig = await CardRig.make(one(), opener: nil)
        rig.controller.hotKeyPressed()
        await rig.settle { rig.frame(.approvalCard) != nil }
        rig.chord()
        #expect(rig.decisions.isEmpty, "inside the first second")
        await rig.armTheCard()
        rig.chord()
        #expect(rig.decisions.isEmpty, "armed, but no touch and no focus yet")
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aStillPointerUnderAnIslandThatOpensIsNotATouch() async {
        // Where the card will be, from an identical rig; the pointer rests there before the island opens.
        let probe = await CardRig.make(one())
        let spot = probe.frame(.approvalCard)!
        let rig = await CardRig.make(one(), opener: nil)
        rig.pointer.value = NSPoint(x: rig.panel.frame.minX + spot.midX, y: rig.panel.frame.maxY - spot.midY)
        rig.controller.hotKeyPressed()
        await rig.settle { rig.frame(.approvalCard) != nil }
        await rig.settleStable()
        #expect(rig.ui.hovered == .approvalCard, "the pointer is on the card, so focus is there")
        await rig.armTheCard()
        rig.chord()
        #expect(rig.decisions.isEmpty, "the island opened and grew under a pointer that did not move")
        // One unit inside the island is the user acting.
        rig.pointer.value.x += 1
        rig.controller.refreshPointer()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aPointerThatStartsOutsideAndMovesOntoTheCardIsATouch() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.chord()
        #expect(rig.decisions.isEmpty)
        rig.pointOn(.approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aPointerOutsideTheIslandIsNoTouch() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.ui.hovered = .approvalCard
        rig.pointer.value = NSPoint(x: -4000, y: -4000)
        rig.controller.refreshPointer()
        rig.ui.hovered = .approvalCard
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test(arguments: [(125, "Down"), (48, "Tab")])
    func keyboardOnlyReachesTheCardWithTheHighlightKeys(code: Int, name: String) async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.controller.key(keyCode: code, characters: code == 48 ? "\t" : nil)
        #expect(rig.ui.hovered == .approvalCard, Comment(rawValue: name))
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func withANoticeTheCardIsTheSecondStop() async {
        let rig = await CardRig.make(one())
        rig.ui.notices.raise(.restartAfterUpdate)
        await rig.settleStable()
        await rig.armTheCard()
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .notice(.restart))
        rig.chord()
        #expect(rig.decisions.isEmpty, "the highlight is on the notice, not the card")
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func focusOnASessionRowRefusesTheChord() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .jump("a"))
        rig.chord()
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aClickInTheIslandIsATouchButNeedsFocusToo() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.click(.approvalCard)
        #expect(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aUserMoveOfTheVoiceOverCursorOntoTheCardAllowsTheChord() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, true)
        await rig.turn()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aVoiceOverMoveOutsideTheCardRefusesTheChord() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, true)
        await rig.turn()
        rig.ui.onApprovalVoiceOver?(false, true)
        await rig.turn()
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aMoveBellhopMadeItselfIsNoTouch() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, false)
        await rig.turn()
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func reopeningClearsTheTouchAndTheFocus() async {
        let rig = await CardRig.make(one())
        await rig.readyForChord()
        await rig.reopen()
        await rig.armTheCard()
        rig.ui.hovered = nil
        rig.chord()
        #expect(rig.decisions.isEmpty)
        rig.ui.hovered = .approvalCard
        rig.chord()
        #expect(rig.decisions.isEmpty, "the focus is back but the touch is not")
    }

    @Test func aHeldChordAnswersAtMostOnce() async {
        let rig = await CardRig.make(one())
        await rig.readyForChord()
        rig.chord(isRepeat: true)
        rig.denyChord()
        #expect(rig.events.value == ["decide r1 deny"])
        let held = await CardRig.make(one())
        await held.readyForChord()
        held.chord(isRepeat: true)
        #expect(held.decisions.isEmpty)
    }

    @Test func theChordIsRefusedInsideTheFirstSecond() async {
        let rig = await CardRig.make(one())
        rig.controller.key(keyCode: 125, characters: nil)
        rig.advance(ApprovalArming.delay - 0.1)
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func theChordNeverActsWithoutTheKeyboard() async {
        let rig = await CardRig.make(one(), opener: .hover)
        await rig.armTheCard()
        rig.chord()
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
        #expect(!rig.panel.keyAllowed)
    }

    @Test func theChordDoesNothingInSettingsTheFinderOrNewTask() async {
        for open in [\IslandUI.settingsOpen, \IslandUI.finderOpen, \IslandUI.newTaskOpen] {
            let rig = await CardRig.make(one())
            await rig.readyForChord()
            rig.ui[keyPath: open] = true
            rig.chord()
            rig.denyChord()
            #expect(rig.decisions.isEmpty)
        }
    }

    @Test func aTextFieldKeepsTheChord() async {
        let rig = await CardRig.make(one())
        rig.ui.finderOpen = true
        #expect(rig.controller.keyGoesToField(keyCode: 36, action: .allow))
        #expect(rig.controller.keyGoesToField(keyCode: 2, action: .deny))
    }

    @Test func aChordForAnIncompleteRequestNeverAllows() async {
        let rig = await CardRig.make([request("r1", session: "a", tool: "Write", input: ["file_path": "f", "content": lines(30)])])
        await rig.readyForChord()
        rig.chord()
        #expect(rig.decisions.isEmpty)
        rig.denyChord()
        #expect(rig.events.value == ["decide r1 deny"])
    }
}

// MARK: - Buttons, stubs and the controller's other paths

@MainActor
@Suite struct ApprovalCardControllerTests {
    @Test func anArmedClickOnAllowDecidesOnceWithTheCardsID() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.click(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
        #expect(rig.ui.approval.open == nil, "the answered card is gone")
    }

    @Test func anArmedClickOnDenyDecidesDeny() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.click(.approval(.deny("r1")))
        #expect(rig.events.value == ["decide r1 deny"])
    }

    @Test func theButtonsAreTargetsOnlyOnceTheCardIsArmed() async {
        let rig = await CardRig.make(one())
        #expect(!rig.ui.approval.armed)
        #expect(rig.frame(.approval(.allow("r1"))) == nil)
        #expect(rig.frame(.approval(.deny("r1"))) == nil)
        await rig.armTheCard()
        #expect(rig.ui.approval.armed)
        #expect(rig.frame(.approval(.allow("r1"))) != nil)
        #expect(rig.frame(.approval(.deny("r1"))) != nil)
    }

    @Test func aClickInTheFirstSecondDecidesNothing() async {
        let rig = await CardRig.make(one())
        rig.advance(0.5)
        rig.click(.approvalCard)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
    }

    @Test func aSecondClickDecidesNothing() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.click(.approval(.allow("r1")), count: 2)
        #expect(rig.decisions.isEmpty)
    }

    @Test func aRefusedDecisionLeavesTheCardWhereItWas() async {
        let rig = await CardRig.make(one())
        rig.accepts.value = false
        await rig.armTheCard()
        rig.click(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
        #expect(rig.ui.approval.open?.id == "r1")
    }

    @Test func aDecisionForAnotherIDIsRefused() async {
        let rig = await CardRig.make([request("r1", session: "a"), request("r2", session: "b", age: 5)])
        await rig.armTheCard()
        rig.controller.performApproval(.allow("r2"), input: .buttonClick)
        rig.controller.performApproval(.deny("nope"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
    }

    @Test func aChangedRequestStartsTheSecondAgain() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        #expect(rig.ui.approval.armed)
        rig.requests.value = [request("r9", session: "a", input: ["command": "rm -rf build"])]
        rig.controller.approvalsChanged()
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.allow("r9"), input: .buttonClick)
        #expect(rig.decisions.isEmpty, "neither the old id nor the new one, inside the new second")
        await rig.settleStable()
        await rig.armTheCard()
        rig.controller.performApproval(.allow("r9"), input: .buttonClick)
        #expect(rig.events.value == ["decide r9 allow"])
    }

    @Test func aMovedCardStartsTheSecondAgain() async {
        let rig = await CardRig.make(one())
        await rig.armTheCard()
        rig.ui.notices.raise(.restartAfterUpdate)
        await rig.settle { !rig.ui.approval.armed }
        #expect(!rig.ui.approval.armed, "the card moved down by a notice")
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        await rig.settleStable()
        await rig.armTheCard()
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func openingAStubStartsTheSecondForItsCard() async {
        let rig = await CardRig.make([request("r1", session: "a", age: 20), request("r2", session: "b", age: 5)])
        await rig.armTheCard()
        rig.click(.approval(.show("b")))
        #expect(rig.ui.approval.open?.id == "r2")
        #expect(rig.ui.approval.stubs.map(\.id) == ["r1"])
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow("r2"), input: .buttonClick)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        await rig.settleStable()
        await rig.armTheCard()
        rig.controller.performApproval(.allow("r2"), input: .buttonClick)
        #expect(rig.events.value == ["decide r2 allow"])
    }

    @Test func aHoverOpenedIslandOffersClickToAnswerAndNothingElse() async {
        let rig = await CardRig.make(one(), opener: .hover)
        #expect(!rig.ui.approval.userOpened)
        #expect(rig.frame(.approval(.claim)) != nil)
        #expect(rig.frame(.approvalCard) == nil)
        await rig.armTheCard()
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .accessibilityPress)
        #expect(rig.decisions.isEmpty)
    }

    @Test func clickToAnswerClaimsTheIslandAndDoesNotDecide() async {
        let rig = await CardRig.make(one(), opener: .hover)
        rig.advance(1)
        rig.click(.approval(.claim))
        #expect(rig.events.value.isEmpty)
        #expect(rig.controller.userOpened)
        await rig.settle { rig.frame(.approvalCard) != nil }
        #expect(rig.ui.approval.userOpened)
        #expect(!rig.ui.approval.armed, "a claimed card arms afresh")
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        #expect(rig.panel.keyAllowed)
    }

    @Test func aClaimIsNotATouchForTheChord() async {
        let rig = await CardRig.make(one(), opener: .hover)
        rig.advance(1)
        rig.click(.approval(.claim))
        await rig.settle { rig.frame(.approvalCard) != nil }
        await rig.settleStable()
        await rig.armTheCard()
        rig.ui.hovered = .approvalCard
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aPeekNeverDecides() async {
        let rig = await CardRig.make(one(), opener: nil)
        rig.controller.set(.peek, opener: .peek)
        await rig.armTheCard(settleAfter: false)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .accessibilityPress)
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func theAccessibilityActionIsRefusedUnarmedAndAcceptedArmedWithNoTouch() async {
        let rig = await CardRig.make(one())
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.decisions.isEmpty, "unarmed")
        await rig.armTheCard()
        #expect(rig.ui.hovered != .approvalCard)
        rig.controller.perform(.approval(.deny("r1")))
        #expect(rig.events.value == ["decide r1 deny"], "no pointer move and no focus needed")
    }

    @Test func answerInTerminalHandsBackThenJumps() async {
        for agent in ["claude", "codex"] {
            let list = [request("r1", session: "a", agent: agent, tool: agent == "codex" ? "shell" : "Bash")]
            let rig = await CardRig.make(list, agents: ["a": agent])
            await rig.armTheCard()
            rig.click(.approval(.terminal("a")))
            await rig.turn()
            #expect(rig.events.value == ["handBack a", "jump a"], "\(agent): \(rig.events.value)")
            #expect(rig.ui.approval.open == nil)
        }
    }

    @Test func clickingTheRowOfAWaitingSessionHandsBackThenJumps() async {
        for agent in ["claude", "codex"] {
            let rig = await CardRig.make([request("r1", session: "a", agent: agent, tool: agent == "codex" ? "shell" : "Bash")],
                              agents: ["a": agent])
            await rig.armTheCard()
            rig.controller.perform(.jump("a"))
            await rig.turn()
            #expect(rig.events.value == ["handBack a", "jump a"], "\(agent): \(rig.events.value)")
            #expect(rig.decisions.isEmpty)
        }
    }

    @Test func aRowOfASessionWithNothingWaitingJumpsWithoutAHandBack() async {
        let rig = await CardRig.make([request("r1", session: "a")], sessions: ["a", "b"])
        rig.controller.perform(.jump("b"))
        await rig.turn()
        #expect(rig.events.value == ["jump b"])
    }

    @Test func theRowOfAWaitingSessionInAPeekOpensTheIslandInsteadOfJumping() async {
        let rig = await CardRig.make(one(), opener: nil)
        rig.controller.set(.peek, opener: .peek)
        rig.controller.perform(.jump("a"))
        #expect(rig.events.value.isEmpty)
        #expect(rig.ui.mode == .expanded)
    }

    @Test func anEmptyCoordinatorChangesNothing() async {
        let rig = await CardRig.make([], sessions: ["a"])
        rig.controller.approvals = .none
        rig.controller.approvalsChanged()
        #expect(rig.ui.approval.open == nil)
        #expect(rig.ui.approval.stubs.isEmpty)
        #expect(!rig.ui.approval.armed)
        #expect(rig.ui.approval.waiting.isEmpty)
        #expect(Metrics.approvalHeight(rig.ui) == 0)
        rig.controller.perform(.jump("a"))
        await rig.turn()
        #expect(rig.events.value == ["jump a"])
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aRowClickInsideTheGuardAfterTheCardChangedHeightDoesNothing() async {
        let rig = await CardRig.make([], sessions: ["a", "b"])
        rig.advance(5)
        let before = rig.frame(.jump("a"))!
        rig.requests.value = one()
        rig.controller.approvalsChanged()
        await rig.settleStable()
        #expect(rig.frame(.jump("a"))!.minY > before.minY, "the list moved down under the pointer")
        rig.advance(0.05)
        rig.click(.jump("a"))
        #expect(rig.events.value.isEmpty)
        rig.advance(Motion.rowClickGuard)
        rig.click(.jump("a"))
        await rig.turn()
        #expect(rig.events.value.contains { $0.hasSuffix(" a") })
    }
}

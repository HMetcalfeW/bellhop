import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import Bellhop

// MARK: - Pure policy

@Suite struct KeyPolicyTests {
    @Test func escapeUpDownReturnAndEnter() {
        #expect(KeyPolicy.action(keyCode: 53, characters: "\u{1B}") == .close)
        #expect(KeyPolicy.action(keyCode: 126, characters: nil) == .move(-1))
        #expect(KeyPolicy.action(keyCode: 125, characters: nil) == .move(1))
        #expect(KeyPolicy.action(keyCode: 36, characters: "\r") == .activate)
        #expect(KeyPolicy.action(keyCode: 76, characters: "\u{3}") == .activate)
    }

    @Test(arguments: 1...9)
    func digitsOneToNineJumpToTheNthRow(n: Int) {
        #expect(KeyPolicy.action(keyCode: 18, characters: String(n)) == .jumpIndex(n - 1))
    }

    @Test func zeroAndLettersDoNothing() {
        #expect(KeyPolicy.action(keyCode: 29, characters: "0") == .none)
        #expect(KeyPolicy.action(keyCode: 0, characters: "a") == .none)
        #expect(KeyPolicy.action(keyCode: 11, characters: "B") == .none)
        #expect(KeyPolicy.action(keyCode: 49, characters: " ") == .none)
        #expect(KeyPolicy.action(keyCode: 18, characters: nil) == .none)
        #expect(KeyPolicy.action(keyCode: 18, characters: "") == .none)
        #expect(KeyPolicy.action(keyCode: 18, characters: "12") == .none)
        #expect(KeyPolicy.action(keyCode: 18, characters: "\u{663}") == .none)  // an Arabic-Indic digit
    }

    private let rows: [IslandTarget] = [.jump("a"), .jump("b"), .resume("h")]

    @Test func nextMovesWithinBoundsAndDoesNotWrap() {
        #expect(KeyPolicy.next(current: .jump("a"), order: rows, delta: 1) == .jump("b"))
        #expect(KeyPolicy.next(current: .jump("b"), order: rows, delta: 1) == .resume("h"))
        #expect(KeyPolicy.next(current: .resume("h"), order: rows, delta: 1) == .resume("h"))
        #expect(KeyPolicy.next(current: .jump("b"), order: rows, delta: -1) == .jump("a"))
        #expect(KeyPolicy.next(current: .jump("a"), order: rows, delta: -1) == .jump("a"))
    }

    @Test func fromNoHighlightStartsAtTheFirstRow() {
        #expect(KeyPolicy.next(current: nil, order: rows, delta: 1) == .jump("a"))
        #expect(KeyPolicy.next(current: nil, order: rows, delta: -1) == .jump("a"))
        // A highlight that is no longer listed counts as none.
        #expect(KeyPolicy.next(current: .jump("gone"), order: rows, delta: 1) == .jump("a"))
    }

    @Test func nextOfAnEmptyOrderIsNil() {
        #expect(KeyPolicy.next(current: nil, order: [], delta: 1) == nil)
        #expect(KeyPolicy.next(current: .jump("a"), order: [], delta: -1) == nil)
    }

    @Test func jumpIndexBeyondTheRowCountIsIgnored() {
        let order: [IslandTarget] = [.resume("h"), .jump("a"), .installHooks, .jump("b")]
        #expect(KeyPolicy.jumpTarget(index: 0, order: order) == .jump("a"))  // live rows only
        #expect(KeyPolicy.jumpTarget(index: 1, order: order) == .jump("b"))
        #expect(KeyPolicy.jumpTarget(index: 2, order: order) == nil)
        #expect(KeyPolicy.jumpTarget(index: 8, order: order) == nil)
        #expect(KeyPolicy.jumpTarget(index: 0, order: []) == nil)
    }

    @Test func onlyRowsAreKeyboardReachable() {
        for t in [IslandTarget.jump("a"), .resume("h"), .installHooks, .showMore,
                  .retryJump, .resumeClosedSession, .automationSettings, .dismissJumpRecovery] { #expect(KeyPolicy.isRow(t)) }
        for t in [IslandTarget.open, .settings(.open)] { #expect(!KeyPolicy.isRow(t)) }
    }

    @Test(arguments: [
        (Opener.click, IslandMode.expanded, true),
        (.hotKey, .expanded, true),
        (.hover, .expanded, false),
        (.peek, .expanded, false),
        (.click, .collapsed, false),
        (.hotKey, .collapsed, false),
        (.hover, .collapsed, false),
        (.click, .peek, false),
        (.peek, .peek, false),
        (.hotKey, .peek, false),
        (.jumpRecovery, .expanded, false),
        (.jumpRecovery, .collapsed, false),
        (.jumpRecovery, .peek, false),
    ])
    func keyEligibility(opener: Opener, mode: IslandMode, expected: Bool) {
        #expect(KeyPolicy.canBeKey(opener: opener, mode: mode) == expected)
    }

    @Test func hotKeyToggles() {
        #expect(KeyPolicy.hotKeyTarget(from: .collapsed) == .expanded)
        #expect(KeyPolicy.hotKeyTarget(from: .peek) == .expanded)
        #expect(KeyPolicy.hotKeyTarget(from: .expanded) == .collapsed)
    }

    @Test func hotKeyIsControlOptionB() {
        #expect(HotKey.keyCode == UInt32(kVK_ANSI_B))
        #expect(HotKey.modifiers == UInt32(controlKey | optionKey))
        #expect(HotKey.modifiers & UInt32(cmdKey) == 0)
    }

    @MainActor @Test func panelTakesKeyOnlyWhenAllowed() {
        let panel = IslandPanel(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        #expect(!panel.canBecomeKey)
        panel.keyAllowed = true
        #expect(panel.canBecomeKey)
        panel.keyAllowed = false
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
    }
}

// MARK: - Controller wiring

/// A controller that never shows a panel: the mode logic, key handling and menu are all testable.
@MainActor
private struct Rig {
    let controller: IslandController
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    var codexRuns: Box<[[String]]>
    var jumps: Box<[String]>
    let jumpCompletions = Box<[(JumpIssue?) -> Void]>([])
    var resumes: Box<[String]>
    let closedResumes = Box<[String]>([])
    let closedResumeCompletions = Box<[(JumpIssue?) -> Void]>([])
    var hookRuns: Box<[String]>
    var pendingHookCompletions: Box<[() -> Void]>
    var menus: Box<[NSMenu]>

    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    init(codexInstalled: Bool = false, codexExit: Int32 = 0, history: [HistoryEntry] = []) {
        _ = TestEnv.support
        let codexRuns = Box<[[String]]>([])
        let hooksFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("bellhop-kb-\(UUID().uuidString).json")
        if codexInstalled { try? "{\"hooks\":\"'/x/bellhop-hook' codex\"}".write(to: hooksFile, atomically: true, encoding: .utf8) }
        let codex = CodexHooks(binary: "/x/bellhop-hook", hooksURL: { hooksFile }, runner: { _, args, completion in
            codexRuns.value.append(args)
            completion(codexExit, "")
        })
        let history = HistoryStore(preview: history)
        let controller = IslandController(store: store, history: history, codexHooks: codex)
        self.controller = controller
        self.codexRuns = codexRuns
        let (jumps, resumes, hookRuns, pending, menus) = (Box<[String]>([]), Box<[String]>([]), Box<[String]>([]),
                                                          Box<[() -> Void]>([]), Box<[NSMenu]>([]))
        self.jumps = jumps
        self.resumes = resumes
        self.hookRuns = hookRuns
        self.pendingHookCompletions = pending
        self.menus = menus
        let jumpCompletions = self.jumpCompletions
        controller.runJump = { session, completion in
            jumps.value.append(session.id)
            jumpCompletions.value.append(completion)
        }
        controller.runResume = { resumes.value.append($0.id) }
        let closedResumes = self.closedResumes
        let closedResumeCompletions = self.closedResumeCompletions
        controller.runResumeClosed = { session, completion in
            closedResumes.value.append(session.id)
            closedResumeCompletions.value.append(completion)
        }
        controller.codexAvailable = { true }
        controller.runHooks = { command, completion in
            hookRuns.value.append(command)
            pending.value.append(completion)
        }
        controller.presentSettingsMenu = { menus.value.append($0) }
        // Expanded, as a click would leave it.
        controller.set(.expanded, opener: .click)
    }

    func layout(_ targets: [IslandTarget]) {
        controller.ui.targets = targets.enumerated().map {
            TargetFrame(target: $0.element, rect: CGRect(x: 10, y: 40 + CGFloat($0.offset) * 60, width: 300, height: 56))
        }
        controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 400)
    }

    /// One main-queue turn after everything already queued.
    func turn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }
}

private func liveSession(_ id: String) -> AgentSession { session(id) }

@MainActor
@Suite struct ControllerKeyboardTests {
    @Test func hotKeyOpensAndCloses() {
        let rig = Rig()
        rig.controller.set(.collapsed)
        #expect(rig.controller.ui.mode == .collapsed)
        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func hotKeyFromAPeekExpandsAndFromHoverCloses() {
        let rig = Rig()
        rig.controller.set(.peek, opener: .peek)
        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .hover)
        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func escapeClosesAndOtherKeysAreSwallowed() {
        let rig = Rig()
        rig.layout([.jump("a")])
        rig.controller.key(keyCode: 0, characters: "a")
        rig.controller.key(keyCode: 29, characters: "0")
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.key(keyCode: 53, characters: "\u{1B}")
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func keysDoNothingUnlessExpanded() {
        let rig = Rig()
        rig.controller.set(.collapsed)
        rig.layout([.jump("a")])
        rig.store.ingest(envelope("SessionStart", session: "a"))
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.controller.ui.hovered == nil)
        rig.controller.key(keyCode: 36, characters: "\r")
        rig.controller.key(keyCode: 18, characters: "1")
        #expect(rig.jumps.value.isEmpty)
    }

    @Test func arrowsMoveTheHighlightTopToBottomWithoutWrapping() {
        let rig = Rig()
        // Registered out of layout order on purpose: the order comes from rect.minY.
        rig.controller.ui.targets = [
            TargetFrame(target: .jump("b"), rect: CGRect(x: 0, y: 100, width: 300, height: 56)),
            TargetFrame(target: .jump("a"), rect: CGRect(x: 0, y: 40, width: 300, height: 56)),
            TargetFrame(target: .open, rect: CGRect(x: 0, y: 0, width: 300, height: 20)),
            TargetFrame(target: .settings(.open), rect: CGRect(x: 280, y: 2, width: 28, height: 28)),
        ]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 400)
        let ui = rig.controller.ui
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(ui.hovered == .jump("a"))
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(ui.hovered == .jump("b"))
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(ui.hovered == .jump("b"))
        rig.controller.key(keyCode: 126, characters: nil)
        rig.controller.key(keyCode: 126, characters: nil)
        #expect(ui.hovered == .jump("a"))
    }

    @Test func rowsScrolledOutOfTheListAreSkipped() {
        let rig = Rig()
        rig.controller.ui.targets = [
            TargetFrame(target: .jump("a"), rect: CGRect(x: 0, y: -200, width: 300, height: 56)),
            TargetFrame(target: .jump("b"), rect: CGRect(x: 0, y: 40, width: 300, height: 56)),
        ]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 100)
        #expect(rig.controller.keyRows() == [.jump("b")])
    }

    @Test func returnPerformsTheHighlightedRowEvenInsideTheClickGuard() async {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        rig.layout([.jump("a")])
        // Just opened: a click would be ignored (guard), the keyboard is not.
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 36, characters: "\r")
        #expect(rig.controller.ui.mode == .collapsed)
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test func returnWithNothingHighlightedDoesNothing() async {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        rig.layout([.jump("a")])
        rig.controller.key(keyCode: 36, characters: "\r")
        await rig.turn()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.jumps.value.isEmpty)
    }

    @Test func digitsPerformTheNthLiveRowAndBeyondTheCountIsIgnored() async {
        let rig = Rig()
        for id in ["a", "b"] { rig.store.ingest(envelope("SessionStart", session: id)) }
        rig.layout([.jump("a"), .jump("b")])
        rig.controller.key(keyCode: 18, characters: "5")
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.key(keyCode: 19, characters: "2")
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func closingClearsTheHighlight() {
        let rig = Rig()
        rig.layout([.jump("a"), .jump("b")])
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.controller.ui.hovered == .jump("a"))
        rig.controller.set(.collapsed)
        #expect(rig.controller.ui.hovered == nil)
    }
}

// MARK: - Deferred actions

@MainActor
@Suite struct DeferredActionTests {
    @Test func jumpClosesFirstAndRunsOnTheNextTurn() async {
        let rig = Rig()
        rig.controller.jump(liveSession("s1"))
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.jumps.value.isEmpty, "the jump must not run inside the click")
        await rig.turn()
        #expect(rig.jumps.value == ["s1"])
    }

    @Test func failedJumpShowsRecoveryAndRetryUsesTheCurrentSession() async {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        rig.controller.perform(.jump("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "s1")
        #expect(rig.controller.ui.jumpRecovery?.issue == .tabUnavailable)

        rig.controller.perform(.retryJump)
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil)
        await rig.turn()
        #expect(rig.jumps.value == ["s1", "s1"])
        rig.jumpCompletions.value[1](nil)
        #expect(rig.controller.ui.jumpRecovery == nil)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func firstHotKeyAfterPassiveRecoveryKeepsItOpenForKeyboardUse() async {
        let rig = Rig()
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)

        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "s1", "the notice stays while the island stays open")

        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil, "closing ends the notice")
    }

    @Test func passiveRecoveryClosesAfterItsDwellAndTheNoticeDoesNotReturn() async {
        let rig = Rig()
        var scheduled: [(delay: TimeInterval, work: DispatchWorkItem)] = []
        rig.controller.scheduleClose = { scheduled.append(($0, $1)) }
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(scheduled.map(\.delay) == [Motion.jumpRecoveryDwell])

        scheduled[0].work.perform()
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil)

        rig.controller.hotKeyPressed()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery == nil, "the next open shows the list, not the old notice")
    }

    @Test func dismissClearsThePassiveNoticeAndCloses() async {
        let rig = Rig()
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        rig.controller.perform(.dismissJumpRecovery)
        #expect(rig.controller.ui.jumpRecovery == nil)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func resumeClearsTheNotice() async {
        let entry = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        #expect(rig.controller.ui.jumpRecovery != nil)
        rig.controller.perform(.resume("h1"))
        #expect(rig.controller.ui.jumpRecovery == nil)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func closedCodexTerminalNoticeResumesTheThreadInANewTab() async {
        let rig = Rig()
        rig.store.ingest(agentEnvelope("SessionStart", session: "01a24790-0000-7000-8000-000000000000", agent: "codex"))
        let id = "01a24790-0000-7000-8000-000000000000"
        rig.controller.perform(.jump(id))
        await rig.turn()
        rig.jumpCompletions.value[0](.codexTerminalClosed)
        #expect(rig.controller.ui.jumpRecovery?.issue == .codexTerminalClosed)
        #expect(rig.controller.ui.mode == .expanded)

        rig.controller.perform(.resumeClosedSession)
        #expect(rig.controller.ui.jumpRecovery == nil)
        #expect(rig.controller.ui.mode == .collapsed)
        await rig.turn()
        #expect(rig.closedResumes.value == [id])
        #expect(rig.resumes.value.isEmpty)
    }

    @Test func resumeThatFindsSeveralTUIsSwitchesTheNoticeToTabNotFound() async {
        let rig = Rig()
        let id = "01a24790-0000-7000-8000-000000000000"
        rig.store.ingest(agentEnvelope("SessionStart", session: id, agent: "codex"))
        rig.controller.perform(.jump(id))
        await rig.turn()
        rig.jumpCompletions.value[0](.codexTerminalClosed)
        rig.controller.perform(.resumeClosedSession)
        await rig.turn()
        rig.closedResumeCompletions.value[0](.codexTabNotFound)
        #expect(rig.controller.ui.jumpRecovery?.issue == .codexTabNotFound)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.resumes.value.isEmpty)
    }

    @Test func resumeWithNoCodexCommandKeepsTheNoticeAndSaysSo() async {
        let rig = Rig()
        rig.controller.codexAvailable = { false }
        let id = "01a24790-0000-7000-8000-000000000000"
        rig.store.ingest(agentEnvelope("SessionStart", session: id, agent: "codex"))
        rig.controller.perform(.jump(id))
        await rig.turn()
        rig.jumpCompletions.value[0](.codexTerminalClosed)

        rig.controller.perform(.resumeClosedSession)
        await rig.turn()
        #expect(rig.closedResumes.value.isEmpty)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery?.issue == .codexCommandMissing)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == id)

        rig.controller.perform(.resumeClosedSession)  // only the closed notice carries this action
        #expect(rig.closedResumes.value.isEmpty)
        rig.controller.perform(.dismissJumpRecovery)
        #expect(rig.controller.ui.jumpRecovery == nil)
    }

    @Test func closedCodexTerminalRetryRunsTheLookupAgain() async {
        let rig = Rig()
        let id = "01a24790-0000-7000-8000-000000000000"
        rig.store.ingest(agentEnvelope("SessionStart", session: id, agent: "codex"))
        rig.controller.perform(.jump(id))
        await rig.turn()
        rig.jumpCompletions.value[0](.codexTerminalClosed)
        rig.controller.perform(.retryJump)
        await rig.turn()
        #expect(rig.jumps.value == [id, id])
        #expect(rig.resumes.value.isEmpty)
    }

    @Test func resumeClosedSessionIsIgnoredForOtherIssues() async {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        rig.controller.perform(.jump("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        rig.controller.perform(.resumeClosedSession)
        await rig.turn()
        #expect(rig.resumes.value.isEmpty)
        #expect(rig.controller.ui.jumpRecovery?.issue == .tabUnavailable)
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func automationSettingsOpensThePaneAndClosesTheNotice() async throws {
        let rig = Rig()
        var opened: [URL] = []
        rig.controller.openAutomationSettings = { opened.append($0); return true }
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.automationDenied)
        rig.controller.perform(.automationSettings)
        #expect(opened.map(\.absoluteString).first?.contains("Privacy_Automation") == true)
        #expect(opened.count == 1)
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil)
    }

    @Test func automationSettingsStaysOpenWhenTheHandoffFails() async {
        let rig = Rig()
        rig.controller.openAutomationSettings = { _ in false }
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.automationDenied)
        rig.controller.perform(.automationSettings)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery?.issue == .automationDenied)
    }

    @Test func automationSettingsIsIgnoredForOtherIssues() async {
        let rig = Rig()
        var opened: [URL] = []
        rig.controller.openAutomationSettings = { opened.append($0); return true }
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        rig.controller.perform(.automationSettings)
        #expect(opened.isEmpty)
        #expect(rig.controller.ui.jumpRecovery?.issue == .tabUnavailable)
    }

    @Test func staleJumpFailureCannotReplaceANewerJump() async {
        let rig = Rig()
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.controller.jump(liveSession("s2"))
        await rig.turn()
        rig.jumpCompletions.value[0](.tabUnavailable)
        #expect(rig.controller.ui.jumpRecovery == nil)
        rig.jumpCompletions.value[1](.automationDenied)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "s2")
        #expect(rig.controller.ui.jumpRecovery?.issue == .automationDenied)
    }

    @Test func resumeClosesFirstAndRunsOnTheNextTurn() async {
        let entry = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.perform(.resume("h1"))
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.resumes.value.isEmpty)
        await rig.turn()
        #expect(rig.resumes.value == ["h1"])
    }

    @Test func resumeOfAnUnknownEntryDoesNothing() async {
        let rig = Rig()
        rig.controller.perform(.resume("nope"))
        await rig.turn()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.resumes.value.isEmpty)
    }

    @Test func installHooksReturnsBeforeTheRunEnds() {
        let rig = Rig()
        rig.controller.installHooks()
        #expect(rig.hookRuns.value == ["install"])
        #expect(rig.pendingHookCompletions.value.count == 1, "completion is the caller's later turn, not a wait")
        rig.pendingHookCompletions.value.forEach { $0() }
    }
}

// MARK: - Settings gear and menu

@MainActor
@Suite struct SettingsMenuTests {
    @Test func gearBuildsTheWholeMenuAndKeepsTheIslandOpen() throws {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        let menu = try #require(rig.menus.value.first)
        #expect(rig.menus.value.count == 1)
        #expect(rig.controller.ui.mode == .expanded)
        var titles = rig.titles(menu)
        // Install or Reinstall depends on this machine's Claude settings.
        #expect(["Install Claude Code Hooks", "Reinstall Claude Code Hooks"].contains(titles[1]))
        titles.remove(at: 1)
        #expect(titles == [
            "Bellhop",
            "Remove Claude Code Hooks",
            "Codex hooks: not installed",
            "Install Codex Hooks",
            "Remove Codex Hooks",
            "Play Sounds",
            "Open on Hover",
            "Open at Login",
            "Quit Bellhop",
        ])
    }

    @Test func rightClickAndGearUseTheSameBuilder() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        let fromGear = rig.titles(rig.menus.value[0])
        #expect(fromGear == rig.titles(rig.controller.makeMenu()))
    }

    @Test func codexNotInstalledDisablesStatusAndRemove() throws {
        let rig = Rig()
        let menu = rig.controller.makeMenu()
        #expect(try #require(menu.item(withTitle: "Codex hooks: not installed")).isEnabled == false)
        #expect(try #require(menu.item(withTitle: "Install Codex Hooks")).isEnabled)
        #expect(try #require(menu.item(withTitle: "Remove Codex Hooks")).isEnabled == false)
    }

    @Test func codexInstalledOffersReinstallAndRemove() throws {
        let rig = Rig(codexInstalled: true, codexExit: 0)
        _ = rig.controller.makeMenu()  // refresh() reports the cached state for the next open
        let menu = rig.controller.makeMenu()
        #expect(try #require(menu.item(withTitle: "Codex hooks: active")).isEnabled == false)
        #expect(menu.item(withTitle: "Install Codex Hooks") == nil)
        #expect(try #require(menu.item(withTitle: "Reinstall Codex Hooks")).isEnabled)
        #expect(try #require(menu.item(withTitle: "Remove Codex Hooks")).isEnabled)
        #expect(rig.codexRuns.value.contains(["codex-status"]))
    }

    @Test(arguments: [
        (Int32(2), "Codex hooks: untrusted - reinstall"),
        (3, "Codex hooks: restart Codex"),
        (4, "Codex hooks: trust unknown"),
    ])
    func codexStatesShowInTheMenu(exit: Int32, line: String) {
        let rig = Rig(codexInstalled: true, codexExit: exit)
        _ = rig.controller.makeMenu()
        #expect(rig.controller.makeMenu().item(withTitle: line) != nil)
    }

    @Test func codexItemsRunTheHookBinary() throws {
        let rig = Rig(codexInstalled: true, codexExit: 0)
        _ = rig.controller.makeMenu()
        let menu = rig.controller.makeMenu()
        let install = try #require(menu.item(withTitle: "Reinstall Codex Hooks"))
        _ = (install.target as AnyObject).perform(install.action!, with: install)
        #expect(rig.codexRuns.value.last == ["codex-install"])
        let remove = try #require(menu.item(withTitle: "Remove Codex Hooks"))
        _ = (remove.target as AnyObject).perform(remove.action!, with: remove)
        #expect(rig.codexRuns.value.contains(["codex-uninstall"]))
    }

    @Test func claudeItemsRunNonBlockingHooks() throws {
        let rig = Rig()
        let menu = rig.controller.makeMenu()
        let remove = try #require(menu.item(withTitle: "Remove Claude Code Hooks"))
        remove.isEnabled = true
        _ = (remove.target as AnyObject).perform(remove.action!, with: remove)
        #expect(rig.hookRuns.value == ["uninstall"])
    }

    @Test func settingsIsAnInertClickTargetNeverACloseOrToggle() {
        // Past the guard it performs; it never expands, and the controller never collapses for it.
        let input = ClickInput(shown: .expanded, target: .settings(.open), clickCount: 1, sinceOpen: 1)
        #expect(InteractionPolicy.click(input) == .perform(.settings(.open)))
    }

    @Test func gearClickThroughThePolicyLeavesTheIslandOpen() {
        let rig = Rig()
        let gear = CGRect(x: 450, y: 8, width: 24, height: 24)
        rig.controller.ui.listRegion = CGRect(x: 0, y: 48, width: 500, height: 200)
        rig.controller.ui.targets = [
            TargetFrame(target: .settings(.open), rect: gear),
            TargetFrame(target: .jump("scrolled"), rect: gear),
        ]
        let point = CGPoint(x: gear.midX, y: gear.midY)
        let target = rig.controller.hit(point)
        #expect(target == .settings(.open))
        let input = ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 1)
        if case .perform(let action) = InteractionPolicy.click(input) { rig.controller.perform(action) }
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.menus.value.count == 1)
        // A row scrolled out of the list is not hittable; the gear, outside the list, still is.
        rig.controller.ui.targets.removeFirst()
        #expect(rig.controller.hit(point) == nil)
    }

    @Test func gearClickedTwiceThroughThePolicyPopsTheMenuTwiceAndStaysOpen() {
        let rig = Rig()
        let gear = CGRect(x: 450, y: 8, width: 24, height: 24)
        rig.controller.ui.listRegion = CGRect(x: 0, y: 48, width: 500, height: 200)
        rig.controller.ui.targets = [TargetFrame(target: .settings(.open), rect: gear)]
        let point = CGPoint(x: gear.midX, y: gear.midY)
        for clickCount in 1...2 {  // a fast second click is a double click; the gear still answers
            let input = ClickInput(shown: .expanded, target: rig.controller.hit(point), clickCount: clickCount, sinceOpen: 1)
            guard case .perform(let action) = InteractionPolicy.click(input) else {
                Issue.record("click \(clickCount) was not performed")
                return
            }
            rig.controller.perform(action)
        }
        #expect(rig.menus.value.count == 2)
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func gearClickedTwiceWithASettingsActionReceiverDeliversTwoActionsAndStaysOpen() {
        let rig = Rig()
        var actions: [SettingsAction] = []
        rig.controller.settingsAction = { actions.append($0) }
        let gear = CGRect(x: 450, y: 8, width: 24, height: 24)
        rig.controller.ui.targets = [TargetFrame(target: .settings(.open), rect: gear)]
        let point = CGPoint(x: gear.midX, y: gear.midY)
        for clickCount in 1...2 {
            let input = ClickInput(shown: .expanded, target: rig.controller.hit(point), clickCount: clickCount, sinceOpen: 1)
            if case .perform(let action) = InteractionPolicy.click(input) { rig.controller.perform(action) }
        }
        #expect(actions == [.open, .open])
        #expect(rig.menus.value.isEmpty)
        #expect(rig.controller.ui.mode == .expanded)
    }
}

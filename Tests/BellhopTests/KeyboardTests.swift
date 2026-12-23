import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// MARK: - Pure policy

@Suite struct KeyPolicyTests {
    @Test func pageDirectionRecognizesOnlyThePageKeys() {
        #expect(KeyPolicy.pageDirection(keyCode: Int(kVK_PageUp)) == -1)
        #expect(KeyPolicy.pageDirection(keyCode: Int(kVK_PageDown)) == 1)
        #expect(KeyPolicy.pageDirection(keyCode: KeyPolicy.down) == nil)
    }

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
        #expect(KeyPolicy.action(keyCode: 49, characters: " ") == .space, "Space is settings' key; the list ignores it")
        #expect(KeyPolicy.action(keyCode: 123, characters: nil) == .left)
        #expect(KeyPolicy.action(keyCode: 124, characters: nil) == .right)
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
        let order: [IslandTarget] = [.resume("h"), .jump("a"), .settings(.openHooks), .jump("b")]
        #expect(KeyPolicy.jumpTarget(index: 0, order: order) == .jump("a"))  // live rows only
        #expect(KeyPolicy.jumpTarget(index: 1, order: order) == .jump("b"))
        #expect(KeyPolicy.jumpTarget(index: 2, order: order) == nil)
        #expect(KeyPolicy.jumpTarget(index: 8, order: order) == nil)
        #expect(KeyPolicy.jumpTarget(index: 0, order: []) == nil)
    }

    @Test func findUsesCommandFWhileModifiedEditingKeysStayWithTheField() {
        #expect(KeyPolicy.action(keyCode: 3, characters: "f", modifiers: .command) == .find)
        #expect(KeyPolicy.action(keyCode: 3, characters: "F", modifiers: [.command, .capsLock]) == .find)
        #expect(KeyPolicy.action(keyCode: 3, characters: "F", modifiers: [.command, .shift]) == .none)
        #expect(KeyPolicy.action(keyCode: 125, characters: nil, modifiers: .option) == .none)
        #expect(KeyPolicy.action(keyCode: 51, characters: nil, modifiers: .command) == .none)
    }

    @Test(arguments: [51, 117])
    func deleteAndForwardDeleteRemove(keyCode: Int) {
        #expect(KeyPolicy.action(keyCode: keyCode, characters: "\u{7F}") == .remove)
        #expect(KeyPolicy.action(keyCode: keyCode, characters: nil) == .remove)
    }

    @Test func otherEditingKeysDoNotRemove() {
        #expect(KeyPolicy.action(keyCode: 115, characters: "\u{1}") == .none)  // home
        #expect(KeyPolicy.action(keyCode: 71, characters: "\u{1B}") == .none)  // keypad clear
        #expect(KeyPolicy.action(keyCode: 48, characters: "\t", modifiers: .command) == .none)
        #expect(KeyPolicy.action(keyCode: 48, characters: "\t", modifiers: .option) == .none)
    }

    @Test func tabAndShiftTabMoveTheHighlightLikeDownAndUp() {
        #expect(KeyPolicy.action(keyCode: 48, characters: "\t") == .tab(1))
        #expect(KeyPolicy.action(keyCode: 48, characters: "\u{19}", modifiers: .shift) == .tab(-1))
        #expect(KeyPolicy.action(keyCode: 48, characters: "\t", modifiers: [.shift, .capsLock]) == .tab(-1))
    }

    @Test func commandReturnAllowsAndCommandDDenies() {
        #expect(KeyPolicy.action(keyCode: 36, characters: "\r", modifiers: .command) == .allow)
        #expect(KeyPolicy.action(keyCode: 36, characters: "\r", modifiers: [.command, .capsLock]) == .allow)
        #expect(KeyPolicy.action(keyCode: 2, characters: "d", modifiers: .command) == .deny)
        #expect(KeyPolicy.action(keyCode: 2, characters: "D", modifiers: [.command, .capsLock]) == .deny)
    }

    /// Plain Return, the keypad's Enter, Command-Delete (beside Return), every other modifier mix and
    /// the digits and letters never answer.
    @Test func nothingElseAllowsOrDenies() {
        let answers: [KeyAction] = [.allow, .deny]
        let attempts: [(Int, String?, NSEvent.ModifierFlags)] = [
            (36, "\r", []), (76, "\u{3}", []), (76, "\u{3}", .command), (51, "\u{7F}", .command),
            (117, nil, .command), (36, "\r", .option), (36, "\r", .control), (36, "\r", .shift),
            (36, "\r", [.command, .shift]), (36, "\r", [.command, .option]), (36, "\r", [.command, .control]),
            (2, "d", []), (2, "d", .option), (2, "d", .control), (2, "d", [.command, .shift]),
            (2, "d", [.command, .option]), (49, " ", .command), (18, "1", []), (0, "a", []), (0, "a", .command),
        ]
        for (code, characters, modifiers) in attempts {
            #expect(!answers.contains(KeyPolicy.action(keyCode: code, characters: characters, modifiers: modifiers)),
                    "key \(code) \(characters ?? "nil") \(modifiers)")
        }
        #expect(KeyPolicy.action(keyCode: 36, characters: "\r") == .activate)
    }

    @Test func theChordsAreNotRowsAndCommandFStillFinds() {
        #expect(KeyPolicy.action(keyCode: 3, characters: "f", modifiers: .command) == .find)
        #expect(KeyPolicy.action(keyCode: 53, characters: "\u{1B}", modifiers: .command) == .close)
    }

    @Test func theNumberKeysNeverTargetHistoryOrItsToggle() {
        let order: [IslandTarget] = [.jump("a"), .historyToggle, .resume("h1"), .resume("h2"), .showMore]
        #expect(KeyPolicy.jumpTarget(index: 0, order: order) == .jump("a"))
        for i in 1...8 { #expect(KeyPolicy.jumpTarget(index: i, order: order) == nil) }
        #expect(KeyPolicy.jumpTarget(index: 0, order: [.historyToggle, .resume("h1")]) == nil)
    }

    @Test func aTargetNamesItsSession() {
        #expect(IslandTarget.jump("a").sessionID == "a")
        #expect(IslandTarget.dismiss("b").sessionID == "b")
        for t in [IslandTarget.open, .resume("a"), .historyToggle, .showMore, .settings(.openHooks), .settings(.open)] {
            #expect(t.sessionID == nil)
        }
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
    let resumeCompletions = Box<[(JumpIssue?) -> Void]>([])
    let closedResumes = Box<[String]>([])
    let closedResumeCompletions = Box<[(JumpIssue?) -> Void]>([])
    var hookRuns: Box<[String]>
    var pendingHookCompletions: Box<[() -> Void]>
    var menus: Box<[NSMenu]>

    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    init(codexInstalled: Bool = false, codexExit: Int32 = 0, history: [HistoryEntry] = []) {
        _ = TestEnv.support
        let codexRuns = Box<[[String]]>([])
        let hooksFile = TestEnv.temporaryDirectory
            .appendingPathComponent("bellhop-kb-\(UUID().uuidString).json")
        if codexInstalled { try? "{\"hooks\":\"'/x/bellhop-hook' codex\"}".write(to: hooksFile, atomically: true, encoding: .utf8) }
        let codex = CodexHooks(binary: "/x/bellhop-hook", hooksURL: { hooksFile }, runner: { _, args, completion in
            codexRuns.value.append(args)
            completion(codexExit, "")
        })
        let history = HistoryStore(preview: history)
        let controller = IslandController(store: store, history: history, codexHooks: codex, taskUsage: tempTaskUsage())
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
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
        let resumeCompletions = self.resumeCompletions
        controller.runResume = { entry, completion in
            resumes.value.append(entry.id)
            resumeCompletions.value.append(completion)
        }
        let closedResumes = self.closedResumes
        let closedResumeCompletions = self.closedResumeCompletions
        controller.runResumeClosed = { session, completion in
            closedResumes.value.append(session.id)
            closedResumeCompletions.value.append(completion)
        }
        controller.codexAvailable = { true }
        // No wall-clock timer closes the island here (the passive notice's dwell is 6 s): on a slow
        // machine it would fire mid-test. A test that wants the close replaces this and fires it.
        controller.scheduleClose = { _, _ in }
        controller.runHooks = { command, completion in
            hookRuns.value.append(command)
            pending.value.append { completion(0, "") }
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
    @Test func tabReachesSessionDetailsAndClosingRestoresTheSessionRow() async {
        let rig = Rig()
        let controller = rig.controller
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 1))
        rig.store.ingest(envelope("SessionStart", session: "b", ts: 2))
        controller.handle(.move(1))
        #expect(controller.ui.hovered == .jump("a"))
        controller.handle(.tab(1))
        #expect(controller.ui.hovered == .sessionDetails("a"))
        controller.handle(.activate)
        #expect(controller.ui.sessionDetails["a"] != nil)
        #expect(controller.ui.scrollRequest?.target == .sessionDetails("a"))
        #expect(controller.ui.scrollRequest?.detailsHeight != nil)
        #expect(controller.ui.agentTree.openSessions.isEmpty && rig.jumps.value.isEmpty)
        controller.handle(.close)
        #expect(controller.ui.mode == .expanded)
        #expect(controller.ui.sessionDetails.isEmpty)
        #expect(controller.ui.hovered == .jump("a"))
        controller.handle(.move(1))
        #expect(controller.ui.hovered == .jump("b"))
        controller.handle(.jumpIndex(0))
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test func removingTheOwnerClearsDisclosureAndItsPendingFocus() {
        let rig = Rig()
        let controller = rig.controller
        rig.store.onRemove = { [weak controller] id in controller?.sessionRemoved(id) }
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 1))
        controller.handle(.tab(1))
        controller.handle(.tab(1))
        controller.handle(.space)
        #expect(controller.ui.sessionDetails["a"] != nil)
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 2))
        #expect(rig.store.sessions["a"] == nil)
        #expect(controller.ui.sessionDetails.isEmpty)
        #expect(controller.ui.hovered == nil && controller.ui.scrollRequest == nil)
        #expect(!controller.ui.keyHighlighted)
        controller.perform(.sessionDetails("a"))
        #expect(controller.ui.sessionDetails.isEmpty)
    }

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
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 1))
        rig.store.ingest(envelope("SessionStart", session: "b", ts: 2))
        // Geometry is independent of keyboard order, including during reorder animation.
        rig.controller.ui.targets = [
            TargetFrame(target: .jump("a"), rect: CGRect(x: 0, y: 100, width: 300, height: 56)),
            TargetFrame(target: .jump("b"), rect: CGRect(x: 0, y: 40, width: 300, height: 56)),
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

    @Test func arrowsReachRowsOutsideTheViewportAndRequestScrollInBothDirections() {
        let rig = Rig()
        for i in 1...12 { rig.store.ingest(envelope("SessionStart", session: "s\(i)", ts: Double(i))) }
        rig.controller.ui.targets = [
            TargetFrame(target: .jump("s6"), rect: CGRect(x: 0, y: 40, width: 300, height: 56)),
        ]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 100)
        #expect(rig.controller.keyRows() == (1...12).map { .jump("s\($0)") })
        for _ in 0..<12 { rig.controller.handle(.move(1)) }
        #expect(rig.controller.ui.hovered == .jump("s12"))
        #expect(rig.controller.ui.scrollRequest?.target == .jump("s12"))
        for _ in 0..<11 { rig.controller.handle(.move(-1)) }
        #expect(rig.controller.ui.hovered == .jump("s1"))
        #expect(rig.controller.ui.scrollRequest?.target == .jump("s1"))
    }

    @Test func frozenOrderDeterminesDigitsEvenWhenAVisibleRowMovesSections() async {
        let rig = Rig()
        for i in 1...12 { rig.store.ingest(envelope("SessionStart", session: "s\(i)", ts: Double(i))) }
        rig.controller.ui.frozen = FrozenOrder(Metrics.groups(rig.store.ordered))
        rig.store.ingest(envelope("UserPromptSubmit", session: "s9", ts: 20, extra: ["prompt": "go"]))
        rig.layout([.jump("s11"), .jump("s12")])
        rig.controller.key(keyCode: 25, characters: "9")
        await rig.turn()
        #expect(rig.jumps.value == ["s9"])
    }

    @Test func showMoreLetsKeyboardReachAndResumeTwentyFifthHistoryEntry() async {
        let entries = (1...35).map { HistoryEntry(id: "h\($0)", cwd: "/workspace", title: "Title \($0)", lastActive: t0) }
        let rig = Rig(history: entries)
        rig.store.ingest(envelope("SessionStart", session: "live"))
        #expect(rig.controller.keyRows() == [.jump("live"), .historyToggle])
        for _ in 0..<2 { rig.controller.handle(.move(1)) }
        rig.controller.handle(.activate)
        #expect(rig.controller.keyRows().last == .showMore)
        for _ in 0..<6 { rig.controller.handle(.move(1)) }
        #expect(rig.controller.ui.hovered == .showMore)
        rig.controller.handle(.activate)
        #expect(rig.controller.ui.hovered == .resume("h6"))
        for _ in 6..<25 { rig.controller.handle(.move(1)) }
        #expect(rig.controller.ui.scrollRequest?.target == .resume("h25"))
        rig.controller.handle(.activate)
        await rig.turn()
        #expect(rig.resumes.value == ["h25"])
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
        let heading = String(repeating: "Review the build logs ", count: 5)
        for id in ["a", "b"] {
            rig.store.ingest(envelope("SessionStart", session: id, cwd: "/work/shared",
                                      extra: ["session_title": heading + id]))
        }
        rig.layout([.jump("a"), .jump("b")])
        rig.controller.key(keyCode: 18, characters: "5")
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.key(keyCode: 19, characters: "2")
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func jumpHintsFollowKeyFocusAndNeverAppearForPassiveOpens() {
        let rig = Rig()
        let controller = rig.controller
        rig.store.ingest(envelope("SessionStart", session: "a"))

        #expect(!controller.ui.showsJumpHints, "requesting key is not taking key")
        controller.panelBecameKey()
        #expect(controller.ui.showsJumpHints)
        controller.panelResignedKey()
        #expect(controller.ui.mode == .expanded)
        #expect(!controller.ui.showsJumpHints)
        controller.panelBecameKey()
        #expect(controller.ui.showsJumpHints)
        controller.set(.collapsed)
        #expect(!controller.ui.showsJumpHints)
        controller.panelResignedKey()

        controller.set(.expanded, opener: .hover)
        #expect(!controller.ui.showsJumpHints)
        controller.set(.peek, opener: .peek)
        #expect(!controller.ui.showsJumpHints)
        controller.hotKeyPressed()
        controller.panelBecameKey()
        #expect(controller.ui.showsJumpHints)
    }

    @Test func jumpHintsLeaveWhileFinderSettingsOrTheTaskComposerIsOpen() {
        let rig = Rig()
        let controller = rig.controller
        rig.store.ingest(envelope("SessionStart", session: "a"))
        controller.panelBecameKey()
        #expect(controller.ui.showsJumpHints)

        controller.perform(.find)
        #expect(controller.ui.finderOpen && !controller.ui.showsJumpHints)
        controller.panelResignedKey()
        #expect(!controller.ui.finderOpen && !controller.ui.showsJumpHints)
        controller.panelBecameKey()
        #expect(controller.ui.showsJumpHints)

        controller.runSettingsEffect(.setOpen(true))
        #expect(controller.ui.settingsOpen && !controller.ui.showsJumpHints)
        controller.runSettingsEffect(.setOpen(false))
        #expect(controller.ui.showsJumpHints)

        controller.ui.taskUsage = controller.taskUsage
        controller.perform(.newTask(.open))
        controller.newTaskModel.focus(true)
        #expect(controller.ui.newTaskOpen && !controller.ui.showsJumpHints)
        controller.perform(.newTask(.back))
        #expect(controller.ui.showsJumpHints)
    }

    @Test func closingClearsTheHighlight() {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        rig.store.ingest(envelope("SessionStart", session: "b", ts: 2))
        rig.layout([.jump("a"), .jump("b")])
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.controller.ui.hovered == .jump("a"))
        rig.controller.set(.collapsed)
        #expect(rig.controller.ui.hovered == nil)
    }

    @Test func closingImmediatelyDisablesDepartingAccessibilityTargets() async {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        let action = rig.controller.actionForCurrentPresentation()

        rig.controller.set(.collapsed)
        action(.jump("a"))
        await rig.turn()
        #expect(rig.jumps.value.isEmpty)

        action(.open)
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.actionForCurrentPresentation()(.jump("a"))
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test func theSoundsAccessibilityToggleRequiresTheVisibleSoundsPage() throws {
        let rig = Rig()
        let controller = rig.controller
        let sounds = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sounds.json"), legacySound: { nil })
        controller.soundStore = sounds
        controller.wireSettings()
        let action = controller.actionForCurrentPresentation()
        action(.settings(.open))
        action(.settings(.openPage(.sounds)))
        try #require(controller.ui.settingsModel?.route == .main)
        let initial = sounds.settings.enabled
        action(.settings(.toggleEnabled))
        try #require(sounds.settings.enabled != initial)

        controller.set(.collapsed)
        action(.open)
        try #require(controller.ui.mode == .expanded && controller.ui.destination == .glance)
        action(.settings(.toggleEnabled))
        #expect(sounds.settings.enabled != initial)

        action(.settings(.open))
        try #require(controller.ui.settingsModel?.route == .root)
        action(.settings(.toggleEnabled))
        #expect(sounds.settings.enabled != initial)

        action(.settings(.openPage(.sounds)))
        try #require(controller.ui.settingsModel?.route == .main)
        action(.settings(.toggleEnabled))
        #expect(sounds.settings.enabled == initial)

        action(.settings(.back))
        action(.settings(.back))
        try #require(controller.ui.destination == .glance)
        action(.settings(.openHooks))
        #expect(controller.ui.settingsModel?.route == .hooks && controller.ui.settingsOpen)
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

    @Test func removingTheSessionTheNoticeIsForClearsTheNotice() async {
        let rig = Rig()
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        rig.store.ingest(envelope("SessionStart", session: "s2"))
        rig.controller.perform(.jump("s1"))
        await rig.turn()
        rig.jumpCompletions.value[0](.codexTerminalClosed)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "s1")

        rig.controller.dismissSession("s2")
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "s1", "another session's removal leaves it alone")
        rig.controller.dismissSession("s1")
        #expect(rig.controller.ui.jumpRecovery == nil)
        rig.controller.perform(.resumeClosedSession)
        await rig.turn()
        #expect(rig.closedResumes.value.isEmpty, "there is nothing left to resume")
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

    @Test func resumeClosesFirstAndRunsOnTheNextTurn() async throws {
        let entry = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.perform(.resume("h1"))
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.resumes.value.isEmpty)
        await rig.turn()
        #expect(rig.resumes.value == ["h1"])
        try #require(rig.resumeCompletions.value.count == 1)
        rig.resumeCompletions.value[0](nil)
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil)
    }

    @Test(arguments: [JumpIssue.codexCommandMissing, .terminalLaunchFailed])
    func failedRecentResumeReopensTheIslandAndCanBeRetried(_ issue: JumpIssue) async throws {
        let entry = HistoryEntry(id: "h1", agent: "codex", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.perform(.resume(entry.id))
        await rig.turn()
        try #require(rig.resumeCompletions.value.count == 1)
        rig.resumeCompletions.value[0](issue)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == entry.id)
        #expect(rig.controller.ui.jumpRecovery?.issue == issue)
        #expect(rig.controller.ui.jumpRecovery?.isRecent == true)
        rig.controller.sessionRemoved(entry.id)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == entry.id)
        #expect(Array(rig.controller.keyRows().suffix(2)) == [.retryJump, .dismissJumpRecovery])
        rig.controller.ui.hovered = .dismissJumpRecovery
        rig.controller.handle(.move(-1))
        #expect(rig.controller.ui.hovered == .retryJump)
        rig.controller.handle(.activate)
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil)
        await rig.turn()
        #expect(rig.resumes.value == [entry.id, entry.id])
    }

    @Test(arguments: [true, false])
    func recentRecoveryOmitsRetryForAnInvalidIDOrMissingEntry(entryExists: Bool) async {
        let entry = HistoryEntry(id: "h1", agent: "codex", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: entryExists ? [entry] : [])
        rig.controller.ui.jumpRecovery = JumpRecovery(sessionID: entry.id,
                                                       issue: entryExists ? .invalidSessionID : .terminalLaunchFailed,
                                                       isRecent: true)
        #expect(rig.controller.keyRows().last == .dismissJumpRecovery)
        #expect(!rig.controller.keyRows().contains(.retryJump))
        rig.controller.perform(.retryJump)
        await rig.turn()
        #expect(rig.resumes.value.isEmpty)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == entry.id)
    }

    @Test func recoveryLabelsDistinguishARetryFromALiveCodexResume() {
        let recent = JumpRecovery(sessionID: "h1", issue: .codexCommandMissing, isRecent: true)
        #expect(recent.message == "Install the Codex CLI, then try again.")
        #expect(recent.buttons(canRetry: true).map(\.label) == ["Try Again"])
        #expect(recent.buttons(canRetry: true).map(\.target) == [.retryJump])

        let live = JumpRecovery(sessionID: "s1", issue: .codexTerminalClosed)
        #expect(live.buttons(canRetry: true).map(\.label) == ["Resume in Terminal", "Retry jump"])
        #expect(live.buttons(canRetry: true).map(\.target) == [.resumeClosedSession, .retryJump])
        #expect(live.buttons(canRetry: false).isEmpty)
    }

    @Test func aNewerLiveJumpWinsOverAnOlderRecentResume() async throws {
        let entry = HistoryEntry(id: "h1", agent: "codex", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.perform(.resume(entry.id))
        await rig.turn()
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        try #require(rig.resumeCompletions.value.count == 1)
        #expect(rig.jumpCompletions.value.isEmpty)
        rig.resumeCompletions.value[0](.terminalLaunchFailed)
        #expect(rig.controller.ui.jumpRecovery == nil)
        try #require(rig.jumpCompletions.value.count == 1)
        rig.jumpCompletions.value[0](.tabUnavailable)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "s1")
        #expect(rig.controller.ui.jumpRecovery?.isRecent == false)
    }

    @Test func retryJumpsToARecentSessionThatBecameLive() async throws {
        let entry = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.perform(.resume(entry.id))
        await rig.turn()
        try #require(rig.resumeCompletions.value.count == 1)
        rig.resumeCompletions.value[0](.terminalLaunchFailed)
        rig.store.ingest(envelope("SessionStart", session: entry.id))
        rig.controller.perform(.retryJump)
        await rig.turn()
        #expect(rig.resumes.value == [entry.id])
        #expect(rig.jumps.value == [entry.id])
    }

    @Test func aNewerRecentResumeSupersedesAnOlderClosedCodexResume() async throws {
        let entry = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        let id = "01a24790-0000-7000-8000-000000000000"
        rig.store.ingest(agentEnvelope("SessionStart", session: id, agent: "codex"))
        rig.controller.perform(.jump(id))
        await rig.turn()
        try #require(rig.jumpCompletions.value.count == 1)
        rig.jumpCompletions.value[0](.codexTerminalClosed)
        rig.controller.perform(.resumeClosedSession)
        await rig.turn()
        try #require(rig.closedResumeCompletions.value.count == 1)
        rig.controller.perform(.resume(entry.id))
        await rig.turn()
        #expect(rig.resumeCompletions.value.isEmpty)
        rig.closedResumeCompletions.value[0](.terminalLaunchFailed)
        #expect(rig.controller.ui.jumpRecovery == nil)
        try #require(rig.resumeCompletions.value.count == 1)
        rig.resumeCompletions.value[0](.automationDenied)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == entry.id)
        #expect(rig.controller.ui.jumpRecovery?.issue == .automationDenied)
    }

    @Test func anOlderRecentResumeQueuedInTheSameTurnDoesNotLaunch() async {
        let first = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)
        let second = HistoryEntry(id: "h2", agent: "claude", cwd: "/tmp", title: "u", lastActive: t0)
        let rig = Rig(history: [first, second])
        rig.controller.perform(.resume(first.id))
        rig.controller.perform(.resume(second.id))
        await rig.turn()
        #expect(rig.resumes.value == [second.id])
    }

    @Test func aNewerRecentResumeWinsOverAnOlderLiveJump() async throws {
        let entry = HistoryEntry(id: "h1", agent: "codex", cwd: "/tmp", title: "t", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.jump(liveSession("s1"))
        await rig.turn()
        rig.controller.perform(.resume(entry.id))
        await rig.turn()
        #expect(rig.resumeCompletions.value.isEmpty)
        try #require(rig.jumpCompletions.value.count == 1)
        rig.jumpCompletions.value[0](.tabUnavailable)
        #expect(rig.controller.ui.jumpRecovery == nil)
        try #require(rig.resumeCompletions.value.count == 1)
        rig.resumeCompletions.value[0](.terminalLaunchFailed)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == entry.id)
        #expect(rig.controller.ui.jumpRecovery?.issue == .terminalLaunchFailed)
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
        rig.controller.runHook(.claude, .installing)
        #expect(rig.hookRuns.value == ["install"])
        #expect(rig.pendingHookCompletions.value.count == 1, "completion is the caller's later turn, not a wait")
        rig.pendingHookCompletions.value.forEach { $0() }
    }
}

// MARK: - Settings gear and menu

@MainActor
@Suite struct SettingsMenuTests {
    @Test(arguments: [false, true])
    func rightClickBuildsTheWholeMenuAndPreservesTheIslandMode(expanded: Bool) throws {
        let rig = Rig()
        let mode: IslandMode = expanded ? .expanded : .collapsed
        rig.controller.set(mode)
        rig.controller.showMenu(with: rightClickEvent(), in: NSView())
        let menu = try #require(rig.menus.value.first)
        #expect(rig.menus.value.count == 1)
        #expect(rig.controller.ui.mode == mode)
        #expect(rig.titles(menu) == [
            "Bellhop",
            "Share Counts Only",
            "Agent connections…",
            "Play Sounds",
            "Open on Hover",
            "Open at Login",
            "Quit Bellhop",
        ])
        #expect(rig.hookRuns.value.isEmpty && rig.codexRuns.value.isEmpty)
    }

    @Test func rightClickPopsTheMenuTheBuilderMakes() {
        let rig = Rig()
        rig.controller.showMenu(with: rightClickEvent(), in: NSView())
        #expect(rig.menus.value.count == 1)
        #expect(rig.titles(rig.menus.value[0]) == rig.titles(rig.controller.makeMenu()))
    }

    @Test func theGearNoLongerPopsTheMenu() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(rig.menus.value.isEmpty)
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func theAppMenuOpensConnectionsFromTheCollapsedIsland() throws {
        let rig = Rig(codexInstalled: true)
        rig.controller.set(.collapsed)
        let item = try #require(rig.controller.makeMenu().item(withTitle: "Agent connections…"))
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.controller.ui.mode == .expanded && rig.controller.ui.settingsOpen)
        #expect(rig.controller.settingsModel?.route == .hooks)
        #expect(rig.hookRuns.value == ["status", "agy-status"])
        #expect(rig.codexRuns.value == [["codex-status"]])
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
        #expect(rig.menus.value.isEmpty, "the gear opens settings, never the menu")
        // A row scrolled out of the list is not hittable; the gear, outside the list, still is.
        rig.controller.ui.targets.removeFirst()
        #expect(rig.controller.hit(point) == nil)
    }

    @Test func gearClickedTwiceThroughThePolicyStaysOpenAndPopsNoMenu() {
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
        #expect(rig.menus.value.isEmpty)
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

// MARK: - Removing sessions and the history toggle

@MainActor
@Suite struct SessionRemovalControllerTests {
    private func rig(_ ids: [String] = ["a", "b", "c"], history: [HistoryEntry] = []) -> Rig {
        let rig = Rig(history: history)
        for (i, id) in ids.enumerated() { rig.store.ingest(envelope("SessionStart", session: id, ts: Double(i + 1))) }
        return rig
    }

    private let entry = HistoryEntry(id: "h1", agent: "claude", cwd: "/tmp", title: "t", lastActive: t0)

    @Test func deleteRemovesTheHighlightedRowAndMovesTheHighlightToItsNeighbour() {
        let rig = rig()
        rig.layout([.jump("a"), .jump("b"), .jump("c")])
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.controller.ui.hovered == .jump("b"))
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(Set(rig.store.sessions.keys) == ["a", "c"])
        #expect(rig.controller.ui.hovered == .jump("c"))
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func deletingTheLastRowMovesTheHighlightUp() {
        let rig = rig()
        rig.layout([.jump("a"), .jump("b"), .jump("c")])
        for _ in 0..<3 { rig.controller.key(keyCode: 125, characters: nil) }
        rig.controller.key(keyCode: 117, characters: nil)  // forward delete
        #expect(Set(rig.store.sessions.keys) == ["a", "b"])
        #expect(rig.controller.ui.hovered == .jump("b"))
    }

    @Test func deletingTheOnlyRowLeavesNothingHighlighted() {
        let rig = rig(["a"])
        rig.layout([.jump("a")])
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions.isEmpty)
        #expect(rig.controller.ui.hovered == nil)
    }

    @Test func deleteIsNotHeldBackByTheClickGuard() {
        let rig = rig(["a"])  // just opened: a click would still be ignored
        rig.layout([.jump("a")])
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 51, characters: nil)
        #expect(rig.store.sessions["a"] == nil)
    }

    @Test func deleteWithNothingHighlightedRemovesNothing() {
        let rig = rig()
        rig.layout([.jump("a"), .jump("b"), .jump("c")])
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions.count == 3)
    }

    @Test func deleteOnAHistoryRowOrTheToggleRemovesNothing() {
        let rig = rig(["a"], history: [entry])
        rig.layout([.jump("a"), .historyToggle, .resume("h1")])
        for target in [IslandTarget.historyToggle, .resume("h1"), .showMore] {
            rig.controller.ui.hovered = target
            rig.controller.key(keyCode: 51, characters: "\u{7F}")
            #expect(rig.store.sessions["a"] != nil)
        }
    }

    @Test func deleteOnARecoveryButtonRemovesNothingAndLeavesTheNotice() {
        let rig = rig(["a"], history: [entry])
        rig.controller.ui.jumpRecovery = JumpRecovery(sessionID: "a", issue: .automationDenied)
        let buttons: [IslandTarget] = [.retryJump, .automationSettings, .dismissJumpRecovery]
        rig.layout([.jump("a"), .historyToggle] + buttons)
        for target in buttons {
            rig.controller.ui.hovered = target
            rig.controller.key(keyCode: 51, characters: "\u{7F}")
            rig.controller.key(keyCode: 117, characters: nil)
            #expect(rig.store.sessions["a"] != nil, "\(target)")
            #expect(rig.controller.ui.jumpRecovery?.sessionID == "a", "\(target)")
            #expect(rig.controller.ui.hovered == target, "\(target)")
        }
    }

    @Test func deleteNeverMovesTheHighlightToTheRetryButtonOfTheRowItRemoved() {
        let rig = rig(["a"])
        rig.controller.ui.jumpRecovery = JumpRecovery(sessionID: "a", issue: .tabUnavailable)
        rig.layout([.jump("a"), .retryJump, .dismissJumpRecovery])
        rig.controller.ui.hovered = .jump("a")
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions["a"] == nil)
        #expect(rig.controller.ui.hovered == .dismissJumpRecovery, "Retry goes with the session")
    }

    @Test func deleteNeverMovesTheHighlightToTheResumeButtonOfTheRowItRemoved() {
        let rig = rig(["a"])
        rig.controller.ui.jumpRecovery = JumpRecovery(sessionID: "a", issue: .codexTerminalClosed)
        rig.layout([.jump("a"), .resumeClosedSession, .retryJump, .dismissJumpRecovery])
        rig.controller.ui.hovered = .jump("a")
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions["a"] == nil)
        #expect(rig.controller.ui.hovered == .dismissJumpRecovery, "Resume and Retry go with the session")
    }

    @Test func deleteMayLandOnTheRetryButtonOfAnotherSession() {
        let rig = rig(["a", "b"])
        rig.controller.ui.jumpRecovery = JumpRecovery(sessionID: "a", issue: .tabUnavailable)
        rig.layout([.jump("a"), .jump("b"), .retryJump])
        rig.controller.ui.hovered = .jump("b")
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions["b"] == nil)
        #expect(rig.controller.ui.hovered == .retryJump)
    }

    @Test func deleteDoesNothingWhileCollapsed() {
        let rig = rig(["a"])
        rig.layout([.jump("a")])
        rig.controller.ui.hovered = .jump("a")
        rig.controller.set(.collapsed)
        rig.controller.ui.hovered = .jump("a")
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions["a"] != nil)
    }

    @Test func aRowScrolledOutOfTheListCannotBeDeletedByKey() {
        let rig = rig(["a"])
        rig.controller.ui.targets = [TargetFrame(target: .jump("a"), rect: CGRect(x: 0, y: -300, width: 300, height: 56))]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 100)
        rig.controller.ui.hovered = .jump("a")
        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        #expect(rig.store.sessions["a"] != nil)
    }

    @Test func theXButtonRemovesItsSessionOnly() {
        let rig = rig()
        rig.controller.perform(.dismiss("b"))
        #expect(Set(rig.store.sessions.keys) == ["a", "c"])
        rig.controller.perform(.dismiss("nope"))
        #expect(rig.store.sessions.count == 2)
    }

    @Test func aClickOnTheXWithinTheOpenGuardDoesNothingAndAfterItRemoves() {
        let rig = rig(["a"])
        let x = CGRect(x: 280, y: 60, width: 20, height: 22)
        rig.controller.ui.targets = [
            TargetFrame(target: .jump("a"), rect: CGRect(x: 10, y: 40, width: 300, height: 56)),
            TargetFrame(target: .dismiss("a"), rect: x),
        ]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 400)
        let point = CGPoint(x: x.midX, y: x.midY)
        #expect(rig.controller.hit(point) == .dismiss("a"), "the smaller target wins over its row")
        for (since, count, removed) in [(0.1, 1, false), (1.0, 2, false), (1.0, 1, true)] as [(TimeInterval, Int, Bool)] {
            let action = InteractionPolicy.click(ClickInput(shown: .expanded, target: rig.controller.hit(point),
                                                            clickCount: count, sinceOpen: since))
            if case .perform(let t) = action { rig.controller.perform(t) }
            #expect((rig.store.sessions["a"] == nil) == removed, "since \(since), count \(count)")
        }
    }

    @Test func removingKeepsTheIslandOpenAndStartsNoPeek() {
        let rig = rig(["a"])
        rig.controller.connectStore()
        rig.store.ingest(envelope("Stop", session: "a", ts: 5))
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.dismiss("a"))
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.peekID == nil)
    }

    // MARK: Menu

    @Test func theRowMenuOffersFollowUpAndRemoveBeforeAgentConnections() throws {
        let rig = rig(["a"])
        let menu = rig.controller.makeMenu(removing: "a")
        #expect(rig.titles(menu) == ["Mark for Follow-up", "Remove session", "Agent connections…", "Share Counts Only"])
        #expect(menu.items[2].isSeparatorItem)
        let item = try #require(menu.item(withTitle: "Remove session"))
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.store.sessions["a"] == nil)
        #expect(rig.hookRuns.value.isEmpty && rig.codexRuns.value.isEmpty)
    }

    @Test(arguments: [false, true])
    func theRowMenuNavigatesToConnectionsOnlyWhileThatSessionExists(removed: Bool) throws {
        let rig = rig(["a", "b"])
        let menu = rig.controller.makeMenu(removing: "a")
        let item = try #require(menu.item(withTitle: "Agent connections…"))
        if removed { rig.store.dismiss("a") }
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.controller.ui.settingsOpen == !removed)
        #expect(rig.controller.settingsModel?.route == (removed ? nil : .hooks))
        #expect(rig.controller.settingsModel?.confirmingHookOff == nil)
        #expect(rig.hookRuns.value == (removed ? [] : ["status", "agy-status"]))
        #expect(rig.codexRuns.value.isEmpty)
        #expect(Set(rig.store.sessions.keys) == (removed ? ["b"] : ["a", "b"]))
    }

    @Test func aRowMenuCannotOpenConnectionsForAReplacementSession() throws {
        let rig = rig(["a"])
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Agent connections…"))
        let original = try #require(rig.store.sessionContext(for: "a"))
        rig.store.remove("a")
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 3))
        #expect(try #require(rig.store.sessionContext(for: "a")) != original)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(!rig.controller.ui.settingsOpen)
        #expect(rig.hookRuns.value.isEmpty && rig.codexRuns.value.isEmpty)
    }

    @Test func theGearAndAnEmptyAreaOfferNoRemoval() {
        let rig = rig(["a"])
        #expect(rig.controller.makeMenu().item(withTitle: "Remove session") == nil)
        // The gear opens settings and no menu, so there is nothing there to remove from.
        var actions: [SettingsAction] = []
        rig.controller.settingsAction = { actions.append($0) }
        rig.controller.perform(.settings(.open))
        #expect(actions == [.open])
        #expect(rig.menus.value.isEmpty)
    }

    @Test func removeSessionOnAMenuForAGoneSessionDoesNothing() throws {
        let rig = rig(["a", "b"])
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Remove session"))
        rig.store.dismiss("a")
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(Set(rig.store.sessions.keys) == ["b"])
    }

    @Test func rightClickFindsTheRowOrItsXAndNothingElse() {
        let rig = rig(["a"], history: [entry])
        let row = CGRect(x: 10, y: 40, width: 300, height: 56)
        let x = CGRect(x: 280, y: 60, width: 20, height: 22)
        rig.controller.ui.targets = [
            TargetFrame(target: .jump("a"), rect: row),
            TargetFrame(target: .dismiss("a"), rect: x),
            TargetFrame(target: .resume("h1"), rect: CGRect(x: 10, y: 120, width: 300, height: 30)),
            TargetFrame(target: .settings(.open), rect: CGRect(x: 320, y: 2, width: 24, height: 24)),
        ]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 400)
        #expect(rig.controller.removableSession(at: CGPoint(x: 100, y: 60)) == "a")
        #expect(rig.controller.removableSession(at: CGPoint(x: x.midX, y: x.midY)) == "a")
        #expect(rig.controller.removableSession(at: CGPoint(x: 100, y: 130)) == nil)  // a history row
        #expect(rig.controller.removableSession(at: CGPoint(x: 330, y: 10)) == nil)  // the gear
        #expect(rig.controller.removableSession(at: CGPoint(x: 100, y: 300)) == nil)  // empty space
    }

    @Test func rightClickOnARowWhoseSessionHasEndedOffersNoRemoval() {
        let rig = rig(["a"])
        rig.controller.ui.targets = [TargetFrame(target: .jump("a"), rect: CGRect(x: 10, y: 40, width: 300, height: 56))]
        rig.controller.ui.listRegion = CGRect(x: 0, y: 36, width: 340, height: 400)
        rig.store.remove("a")
        #expect(rig.controller.removableSession(at: CGPoint(x: 100, y: 60)) == nil)
    }

    // MARK: History toggle

    @Test func historyIsHiddenByDefaultAndTheToggleShowsAndHidesIt() {
        let rig = rig(["a"], history: [entry])
        #expect(!rig.controller.ui.historyOpen)
        rig.controller.perform(.historyToggle)
        #expect(rig.controller.ui.historyOpen)
        rig.controller.perform(.historyToggle)
        #expect(!rig.controller.ui.historyOpen)
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func hidingHistoryAlsoFoldsShowMore() {
        let rig = rig(["a"], history: [entry])
        rig.controller.perform(.historyToggle)
        rig.controller.perform(.showMore)
        #expect(rig.controller.ui.historyExpanded)
        rig.controller.perform(.historyToggle)
        #expect(!rig.controller.ui.historyExpanded)
    }

    @Test func historyCollapsesWheneverTheIslandCloses() {
        let rig = rig(["a"], history: [entry])
        rig.controller.perform(.historyToggle)
        rig.controller.perform(.showMore)
        rig.controller.set(.collapsed)
        #expect(!rig.controller.ui.historyOpen)
        #expect(!rig.controller.ui.historyExpanded)
        rig.controller.set(.expanded, opener: .click)
        #expect(!rig.controller.ui.historyOpen, "reopening starts with history hidden")
    }

    @Test func aPeekDoesNotCarryHistoryOpenIntoTheNextOpen() {
        let rig = rig(["a"], history: [entry])
        rig.controller.perform(.historyToggle)
        rig.controller.set(.collapsed)
        rig.controller.set(.peek, opener: .peek)
        rig.controller.set(.expanded, opener: .click)
        #expect(!rig.controller.ui.historyOpen)
    }

    @Test func theDigitsStillJumpWhileHistoryIsHidden() async {
        let rig = rig(["a", "b"], history: [entry])
        rig.layout([.jump("a"), .jump("b"), .historyToggle])
        rig.controller.key(keyCode: 19, characters: "3")  // would be the toggle, were it numbered
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.key(keyCode: 19, characters: "2")
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
    }

    @Test func returnOnTheHighlightedToggleShowsHistory() {
        let rig = rig(["a"], history: [entry])
        rig.layout([.jump("a"), .historyToggle])
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.controller.ui.hovered == .historyToggle)
        rig.controller.key(keyCode: 36, characters: "\r")
        #expect(rig.controller.ui.historyOpen)
    }
}

@MainActor
@Suite struct SessionFinderKeyboardTests {
    @Test func aQuestionWithoutLocalApprovalHasATabAndArrowStop() {
        let rig = Rig()
        let controller = rig.controller
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 1))
        rig.store.ingest(envelope("PreToolUse", session: "a", ts: 2, extra: askQuestion))
        #expect(controller.ui.approval.open == nil && controller.ui.approval.waiting.isEmpty)
        #expect(controller.keyRows() == [.findQuestions, .jump("a")])

        controller.handle(.tab(1))
        #expect(controller.ui.hovered == .findQuestions)
        controller.handle(.move(1))
        #expect(controller.ui.hovered == .jump("a"))
        controller.handle(.move(-1))
        #expect(controller.ui.hovered == .findQuestions)
        controller.handle(.activate)
        #expect(controller.ui.destination == .questions)
    }

    @Test func theNeedsYouHeaderOpensQuestionsAndCommandFStillFiltersSessions() {
        let rig = Rig()
        let controller = rig.controller
        rig.layout([.findQuestions])
        #expect(controller.hit(CGPoint(x: 20, y: 50)) == .findQuestions)
        #expect(!controller.keyRows().contains(.findQuestions))
        controller.ui.listRegion = CGRect(x: 0, y: 80, width: 340, height: 400)
        #expect(controller.hit(CGPoint(x: 20, y: 50)) == nil)

        rig.store.ingest(envelope("PreToolUse", session: "a", extra: askQuestion))
        controller.perform(.findQuestions)
        #expect(controller.ui.destination == .questions && controller.ui.finderQuery.isEmpty)
        controller.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(controller.ui.destination == .glance && controller.ui.finderQuery.isEmpty)
        controller.key(keyCode: 3, characters: "f", modifiers: [.command])
        #expect(controller.ui.finderOpen && controller.ui.finderQuery.isEmpty)
        controller.ui.finderQuery = "is:question "
        #expect(controller.keyRows() == [.jump("a")])
    }

    @Test func commandFOpensFinderFromTheHotKeyAndReturnResumesTheExactDeepMatch() async {
        let entries = (1...35).map {
            HistoryEntry(id: "h\($0)", agent: $0 == 25 ? "codex" : "claude", cwd: "/old/project\($0)",
                         title: "Shared title", lastActive: t0)
        }
        let rig = Rig(history: entries)
        rig.controller.set(.collapsed)
        rig.controller.hotKeyPressed()
        rig.controller.key(keyCode: 3, characters: "f", modifiers: .command)
        #expect(rig.controller.ui.finderOpen)
        #expect(!rig.controller.ui.historyOpen)
        #expect(rig.controller.keyRows().count == 35)
        rig.controller.ui.finderQuery = "CODEX project25"
        rig.controller.key(keyCode: 36, characters: "\r")
        await rig.turn()
        #expect(rig.resumes.value == ["h25"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(!rig.controller.ui.finderOpen)
        #expect(rig.controller.ui.finderQuery.isEmpty)
    }

    @Test func finderArrowsAndReturnJumpToTheSecondExactLiveSession() async {
        let rig = Rig()
        for (index, folder) in ["first", "second"].enumerated() {
            rig.store.ingest(envelope("SessionStart", session: folder, ts: Double(index), cwd: "/work/\(folder)/site",
                                      extra: ["session_title": "Fix page"]))
        }
        rig.controller.perform(.find)
        rig.controller.ui.finderQuery = "fix page"
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.controller.ui.scrollRequest?.target == .jump("second"))
        rig.controller.key(keyCode: 36, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value == ["second"])
    }

    @Test(arguments: [true, false])
    func backFromSettingsScrollsTheRemountedFinderToTheSelectedResult(reuseHost: Bool) async throws {
        let entries = (1...24).map {
            HistoryEntry(id: "h\($0)", cwd: "/old/project\($0)", title: "Deep result", lastActive: t0)
        }
        let rig = Rig(history: entries)
        let controller = rig.controller
        let ui = controller.ui
        controller.wireSettings()
        let settingsModel = try #require(ui.settingsModel)
        try #require(controller.settingsModel === settingsModel)
        controller.perform(.find)
        let query = "deep result"
        ui.finderQuery = query
        let results = controller.keyRows()
        try #require(results.count == entries.count)
        let deepResult = try #require(results.last)
        guard case .resume(let id) = deepResult else {
            Issue.record("Expected a history result")
            return
        }

        let size = Metrics.panelSize(notch: ui.notch)
        let bounds = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }

        func mount() -> NSHostingView<some View> {
            // The hidden window cannot rely on display frames to settle a destination change.
            let root = IslandView(store: rig.store, history: controller.history, ui: ui, referenceDate: t0,
                                  destinationTransition: .identity)
                .frame(width: size.width, height: size.height)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            window.contentView = host
            host.frame = bounds
            return host
        }
        let originalHost = mount()
        var host = originalHost

        func frame(of target: IslandTarget) -> CGRect? {
            ui.targets.first { $0.target == target }?.rect
        }
        func finderScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.bounds.height > scroll.documentVisibleRect.height * 2 {
                return scroll
            }
            return view.subviews.lazy.compactMap { finderScroll(in: $0) }.first
        }

        let appearance = IslandTarget.settings(.openPage(.appearance))
        let back = IslandTarget.settings(.back)
        func settle(_ step: String, sourceLocation: SourceLocation = #_sourceLocation,
                    until ready: () -> Bool) async throws {
            for _ in 0..<60 {
                try Task.checkCancellation()
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                // Request a SwiftUI layout pass even though AppKit never displays this window.
                _ = host.fittingSize
                if ready() { return }
                await rig.turn()
            }
            let settled = ready()
            if !settled && ui.destination == .settings {
                // CI identifies failed assertions by source line.
                let viewport = ui.scrollRegions[.subMode]
                let row = frame(of: appearance)
                #expect(frame(of: deepResult) == nil)
                #expect(viewport != nil)
                #expect(row?.isEmpty == false)
                #expect(frame(of: back)?.isEmpty == false)
                if let viewport, let row, !row.isEmpty {
                    #expect(viewport.contains(row))
                }
            }
            try #require(settled, """
                         Waiting for \(step)
                         Finder \(String(describing: frame(of: deepResult))), Appearance \(String(describing: frame(of: appearance)))
                         Back \(String(describing: frame(of: back))), viewport \(String(describing: ui.scrollRegions[.subMode]))
                         Native Finder viewport \(String(describing: finderScroll(in: host)?.documentVisibleRect))
                         """, sourceLocation: sourceLocation)
        }

        try await settle("Finder to lay out the deep result and its viewport") {
            frame(of: deepResult)?.isEmpty == false && ui.scrollRegions[.subMode]?.isEmpty == false
                && finderScroll(in: host)?.documentVisibleRect.isEmpty == false
        }
        let originalFrame = try #require(frame(of: deepResult))
        let originalViewport = try #require(ui.scrollRegions[.subMode])
        let nativeScroll = try #require(finderScroll(in: host))
        let originalNativeViewport = nativeScroll.documentVisibleRect
        let originalScrollOrigin = nativeScroll.contentView.bounds.origin
        try #require(originalFrame.minY >= originalViewport.maxY)
        #expect(controller.hit(CGPoint(x: originalFrame.midX, y: originalFrame.midY)) != deepResult)

        func selectionIsVisible() -> Bool {
            guard let row = frame(of: deepResult), let viewport = ui.scrollRegions[.subMode],
                  let nativeViewport = finderScroll(in: host)?.documentVisibleRect else { return false }
            return row.size == originalFrame.size && viewport.size == originalViewport.size && viewport.contains(row)
                && abs(nativeViewport.minY - originalNativeViewport.minY) > 1
        }

        controller.handle(.move(results.count - 1))
        try #require(ui.hovered == deepResult && ui.keyHighlighted)
        let selectionRequest = try #require(ui.scrollRequest)
        try await settle("the keyboard selection to scroll into view", until: selectionIsVisible)

        // Scroll away while keeping the keyboard selection. A remembered scroll position cannot
        // make the row visible on its own when returning from Settings.
        nativeScroll.contentView.scroll(to: originalScrollOrigin)
        nativeScroll.reflectScrolledClipView(nativeScroll.contentView)
        try await settle("the Finder to scroll away from the selection") {
            guard let row = frame(of: deepResult), let viewport = ui.scrollRegions[.subMode] else { return false }
            return row.minY >= viewport.maxY && abs(nativeScroll.documentVisibleRect.minY - originalNativeViewport.minY) < 1
        }
        try #require(ui.hovered == deepResult && ui.keyHighlighted)

        controller.perform(.settings(.open))
        try #require(ui.destination == .settings)
        try #require(ui.settingsModel === settingsModel && controller.settingsModel === settingsModel)
        try #require(settingsModel.route == .root)
        try await settle("Settings to replace Finder and lay out Appearance and Back") {
            guard let viewport = ui.scrollRegions[.subMode], let row = frame(of: appearance),
                  !row.isEmpty else { return false }
            return frame(of: deepResult) == nil && viewport.contains(row) && frame(of: back)?.isEmpty == false
        }
        try #require(host.window === window && window.contentView === originalHost)

        // In the fresh case, Back issues its request before the Finder's new scroll view exists.
        if !reuseHost { window.contentView = nil }
        controller.perform(back)
        try #require(ui.destination == .finder)
        try #require(ui.finderQuery == query)
        #expect(ui.navigationFocus?.focus == .target(.settings(.open)))
        let restoredRequest = try #require(ui.scrollRequest)
        try #require(restoredRequest.target == deepResult)
        try #require(restoredRequest.id != selectionRequest.id)
        if !reuseHost { host = mount() }
        try #require(host.window === window)
        #expect((host === originalHost) == reuseHost)

        try await settle("the returned Finder to scroll the selected result fully into view") {
            frame(of: appearance) == nil && frame(of: back) == nil && selectionIsVisible()
        }
        let visibleFrame = try #require(frame(of: deepResult))
        #expect(controller.hit(CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)) == deepResult)
        try #require(ui.hovered == deepResult && ui.keyHighlighted)
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.resumes.value == [id])
    }

    @Test func returnDoesNotJumpToAnotherQuestionWhenTheSelectedOneResolves() async throws {
        let rig = Rig()
        let controller = rig.controller
        for (index, id) in ["a", "b"].enumerated() {
            let start = Double(index * 2 + 1)
            rig.store.ingest(envelope("SessionStart", session: id, ts: start))
            rig.store.ingest(envelope("PreToolUse", session: id, ts: start + 1, extra: askQuestion))
        }
        controller.perform(.find)
        controller.ui.finderQuery = "is:question "
        try #require(controller.keyRows() == [.jump("a"), .jump("b")])
        controller.key(keyCode: KeyPolicy.down, characters: nil)
        try #require(controller.ui.hovered == .jump("b"))

        controller.connectStore()
        rig.store.ingest(envelope("PostToolUse", session: "b", ts: 5, extra: askQuestion))
        try #require(controller.keyRows() == [.jump("a")])
        controller.perform(.jump("b"))
        try #require(controller.ui.finderOpen)
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        try #require(rig.jumps.value.isEmpty)
        #expect(controller.ui.finderOpen)

        controller.key(keyCode: KeyPolicy.down, characters: nil)
        #expect(controller.ui.hovered == .jump("a"))
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test(arguments: ["Clear Follow-up", "Remove session"])
    func returnKeepsItsTargetWhenASelectedFollowUpDisappears(_ title: String) async throws {
        let rig = Rig()
        let controller = rig.controller
        for id in ["a", "b"] {
            rig.store.ingest(envelope("SessionStart", session: id))
            let context = try #require(rig.store.sessionContext(for: id))
            rig.store.setFollowUp(true, for: id, context: context)
        }
        controller.perform(.find)
        controller.ui.finderQuery = "is:follow-up"
        try #require(controller.keyRows() == [.jump("a"), .jump("b")])
        controller.key(keyCode: KeyPolicy.down, characters: nil)
        try #require(controller.ui.hovered == .jump("b"))

        let item = try #require(controller.makeMenu(removing: "b").item(withTitle: title))
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        try #require(controller.keyRows() == [.jump("a")])
        controller.perform(.jump("b"))
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value.isEmpty)
        #expect(controller.ui.finderOpen)

        controller.key(keyCode: KeyPolicy.down, characters: nil)
        #expect(controller.ui.hovered == .jump("a"))
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test(arguments: [true, false])
    func returnKeepsTheInitialTargetWhenAFollowUpDisappears(_ useMenu: Bool) async throws {
        let rig = Rig()
        let controller = rig.controller
        for id in ["a", "b"] {
            rig.store.ingest(envelope("SessionStart", session: id))
            let context = try #require(rig.store.sessionContext(for: id))
            rig.store.setFollowUp(true, for: id, context: context)
        }
        if useMenu {
            let show = try #require(controller.makeMenu().item(withTitle: "Show Follow-ups (2)"))
            _ = (show.target as AnyObject).perform(show.action!, with: show)
        } else {
            controller.perform(.find)
            controller.ui.finderQuery = "is:follow-up"
        }
        try #require(controller.ui.finderInitialSelection == .jump("a"))
        #expect(controller.ui.hovered == nil)
        rig.store.ingest(envelope("SessionEnd", session: "a", ts: 2))
        try #require(controller.keyRows() == [.jump("b")])

        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value.isEmpty)
        #expect(controller.ui.finderOpen)

        if useMenu {
            let show = try #require(controller.makeMenu().item(withTitle: "Show Follow-ups (1)"))
            _ = (show.target as AnyObject).perform(show.action!, with: show)
        } else {
            controller.ui.finderQuery += " claude"
        }
        #expect(controller.ui.finderInitialSelection == .jump("b"))
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value == ["b"])
    }

    @Test(arguments: [true, false], [true, false])
    func changingTheFinderQueryAllowsReturnAfterARestoredResultDisappears(useMenu: Bool, removeAfterBack: Bool) async throws {
        let rig = Rig()
        let controller = rig.controller
        controller.wireSettings()
        for id in ["original", "replacement"] {
            rig.store.ingest(envelope("SessionStart", session: id, extra: ["session_title": id]))
            let context = try #require(rig.store.sessionContext(for: id))
            rig.store.setFollowUp(true, for: id, context: context)
        }
        controller.perform(.find)
        controller.ui.finderQuery = "is:follow-up "
        let original = IslandTarget.jump("original")
        let index = try #require(controller.keyRows().firstIndex(of: original))
        controller.handle(.move(index))
        try #require(controller.ui.hovered == original)
        controller.perform(.settings(.open))
        try #require(controller.ui.destination == .settings)
        if !removeAfterBack { rig.store.ingest(envelope("SessionEnd", session: "original", ts: 2)) }
        controller.perform(.navigationBack(.settings))
        try #require(controller.ui.destination == .finder)
        if removeAfterBack {
            try #require(controller.ui.hovered == original)
            rig.store.ingest(envelope("SessionEnd", session: "original", ts: 2))
        }

        try #require(controller.keyRows() == [.jump("replacement")])
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        try #require(controller.ui.finderNeedsSelection)
        #expect(rig.jumps.value.isEmpty)
        #expect(controller.ui.finderOpen)

        if useMenu {
            let show = try #require(controller.makeMenu().item(withTitle: "Show Follow-ups (1)"))
            _ = (show.target as AnyObject).perform(show.action!, with: show)
        } else {
            controller.ui.finderQuery = "is:follow-up replacement"
        }
        try #require(controller.keyRows() == [.jump("replacement")])
        controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value == ["replacement"])
    }

    @Test func returnJumpsToTheFirstQuestionBeforeAnyExplicitSelection() async {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        rig.store.ingest(envelope("PreToolUse", session: "a", ts: 2, extra: askQuestion))
        rig.controller.perform(.find)
        rig.controller.ui.finderQuery = "is:question "
        rig.controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await rig.turn()
        #expect(rig.jumps.value == ["a"])
    }

    @Test func noMatchDoesNothingAndEscapeReturnsToThePreviousDisclosure() async {
        let entry = HistoryEntry(id: "h1", cwd: "", title: "Past", lastActive: t0)
        let rig = Rig(history: [entry])
        rig.controller.perform(.historyToggle)
        rig.controller.perform(.find)
        rig.controller.ui.finderQuery = "no match"
        rig.controller.perform(.resume("h1"))
        rig.controller.key(keyCode: 36, characters: "\r")
        await rig.turn()
        #expect(rig.resumes.value.isEmpty)
        #expect(rig.controller.ui.finderOpen)
        rig.controller.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(!rig.controller.ui.finderOpen)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.historyOpen)
    }

    @Test func finderKeepsEditingKeysAndCompositionInTheNativeField() {
        let rig = Rig()
        rig.controller.perform(.find)
        for (code, action) in [(0, KeyAction.none), (18, .jumpIndex(0)), (51, .remove), (125, .none)] {
            #expect(rig.controller.keyGoesToField(keyCode: code, action: action))
        }
        for (code, action) in [(36, KeyAction.activate), (126, .move(-1)), (53, .close)] {
            #expect(!rig.controller.keyGoesToField(keyCode: code, action: action))
            #expect(rig.controller.keyGoesToField(keyCode: code, action: action, composing: true))
        }
        #expect(!rig.controller.keyGoesToField(keyCode: 3, action: .find))
    }
}

import Carbon.HIToolbox
import Foundation
import Testing
@testable import Bellhop

@Suite struct GlobalShortcutRegistrationTests {
    private final class Registry {
        var held: [UInt32: HotKeyCombination] = [:]
        var unavailable: HotKeyCombination?

        func register(_ combination: HotKeyCombination, id: EventHotKeyID) -> (() -> Void)? {
            guard combination != unavailable, !held.values.contains(combination) else { return nil }
            held[id.id] = combination
            return { [weak self] in self?.held[id.id] = nil }
        }

        func id(for combination: HotKeyCombination) -> EventHotKeyID? {
            held.first { $0.value == combination }.map { EventHotKeyID(signature: HotKey.signature, id: $0.key) }
        }
    }

    @Test func carbonIDsRouteOnlyTheActiveBindingsWithBellhopsSignature() throws {
        let suite = "dev.bellhop.shortcuts.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = Registry()
        var actions: [String] = []
        let hotKey = HotKey(defaults: defaults, register: registry.register,
                            open: { actions.append("open") }, jump: { actions.append("jump") })
        hotKey.registerSavedShortcuts()

        let open = HotKeyCombination(keyCode: HotKey.keyCode, modifiers: HotKey.modifiers)
        let openID = try #require(registry.id(for: open))
        let standard = try #require(WaitingShortcut.standard.combination)
        let standardID = try #require(registry.id(for: standard))
        #expect(standard != open)
        #expect(hotKey.dispatch(openID))
        #expect(hotKey.dispatch(standardID))
        #expect(!hotKey.dispatch(EventHotKeyID(signature: HotKey.signature, id: 0)))
        var foreign = openID
        foreign.signature = 0
        #expect(!hotKey.dispatch(foreign))

        let changed = hotKey.setWaiting(.controlOptionShiftJ)
        #expect(changed.waiting == .controlOptionShiftJ)
        let alternative = try #require(WaitingShortcut.controlOptionShiftJ.combination)
        let alternativeID = try #require(registry.id(for: alternative))
        #expect(!hotKey.dispatch(standardID))
        #expect(hotKey.dispatch(alternativeID))
        hotKey.setWaiting(.off)
        #expect(!hotKey.dispatch(alternativeID))
        #expect(hotKey.dispatch(openID))
        #expect(actions == ["open", "jump", "jump", "open"])
    }

    @Test func unavailableCombinationKeepsExistingRegistrationAndSavedPreference() throws {
        let suite = "dev.bellhop.shortcuts.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = Registry()
        let alternative = try #require(WaitingShortcut.controlOptionShiftJ.combination)
        registry.unavailable = alternative
        let hotKey = HotKey(defaults: defaults, register: registry.register, open: {}, jump: {})
        hotKey.registerSavedShortcuts()
        let standard = try #require(WaitingShortcut.standard.combination)
        let originalID = try #require(registry.id(for: standard))

        let failed = hotKey.setWaiting(.controlOptionShiftJ)
        #expect(failed == ShortcutSettings(waiting: .standard, unavailable: .controlOptionShiftJ))
        #expect(hotKey.dispatch(originalID))
        #expect(WaitingShortcut.preference(in: defaults) == .standard)
        registry.unavailable = nil
        #expect(hotKey.setWaiting(.controlOptionShiftJ) == ShortcutSettings(waiting: .controlOptionShiftJ))
        #expect(WaitingShortcut.preference(in: defaults) == .controlOptionShiftJ)
        #expect(!hotKey.dispatch(originalID))
    }

    @Test func savedBindingReopensAndStartupCollisionLeavesEitherWorkingBindingAvailable() throws {
        let suite = "dev.bellhop.shortcuts.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(WaitingShortcut.preference(in: defaults) == .standard)
        defaults.set("unknown", forKey: WaitingShortcut.preferenceKey)
        #expect(WaitingShortcut.preference(in: defaults) == .standard)
        WaitingShortcut.controlOptionShiftJ.save(in: defaults)

        let alternative = try #require(WaitingShortcut.controlOptionShiftJ.combination)
        let registry = Registry()
        registry.unavailable = alternative
        let hotKey = HotKey(defaults: defaults, register: registry.register, open: {}, jump: {})
        hotKey.registerSavedShortcuts()
        #expect(hotKey.settings == ShortcutSettings(waiting: .off, unavailable: .controlOptionShiftJ))
        #expect(WaitingShortcut.preference(in: defaults) == .controlOptionShiftJ)

        let reopened = Registry()
        reopened.unavailable = HotKeyCombination(keyCode: HotKey.keyCode, modifiers: HotKey.modifiers)
        let fresh = HotKey(defaults: defaults, register: reopened.register, open: {}, jump: {})
        fresh.registerSavedShortcuts()
        #expect(fresh.settings == ShortcutSettings(openIslandAvailable: false, waiting: .controlOptionShiftJ))
        #expect(reopened.id(for: alternative) != nil)
        fresh.setWaiting(.off)
        let afterOff = Registry()
        let disabled = HotKey(defaults: defaults, register: afterOff.register, open: {}, jump: {})
        disabled.registerSavedShortcuts()
        #expect(disabled.settings == ShortcutSettings(waiting: .off))
        #expect(afterOff.held.count == 1)
    }
}

@MainActor
@Suite struct WaitingShortcutControllerTests {
    private final class Rig {
        let controller: IslandController
        let store: SessionStore
        var requests: [String] = []
        var completions: [(JumpIssue?) -> Void] = []
        var metadata: [() -> Void] = []
        var holdJump = false

        init(delayMetadata: Bool = false) {
            _ = TestEnv.support
            var holdMetadata: ((@escaping () -> Void) -> Void)?
            store = SessionStore(metadataWork: { work in
                if let holdMetadata { holdMetadata(work) } else { work() }
            }, metadataDelivery: { $0() })
            controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage())
            if delayMetadata {
                holdMetadata = { [weak self] in self?.metadata.append($0) }
                store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
                // The held metadata is released by hand. The store's wall-clock fallback (1 s) would
                // let a deferred jump go ahead by itself on a loaded runner, between two presses.
                store.jumpDeferralLimit = 3600
            }
            controller.approvalHooks = fakeApprovalHooks()
            controller.localApproval = fakeLocalApproval()
            controller.general = fakeGeneralControls()
            controller.scheduleClose = { _, _ in }
            controller.runJump = { [weak self] session, completion in
                guard let self else { return }
                self.requests.append(session.id)
                if self.holdJump { self.completions.append(completion) } else { completion(nil) }
            }
        }

        func add(_ id: String, ts: Double, waiting: Bool = true, agent: String = "claude") {
            store.ingest(agentEnvelope("SessionStart", session: id, agent: agent, ts: ts))
            if waiting {
                store.ingest(agentEnvelope("PermissionRequest", session: id, agent: agent, ts: ts + 1,
                                           extra: ["tool_name": "Bash"]))
            }
        }

        func press() { controller.jumpToNextWaitingSession() }

        func turn() async {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }

        func openSettings() {
            controller.runHooks = { _, completion in completion(0, "") }
            let sound = SoundSettingsStore(file: soundTempDir().appendingPathComponent("settings.json"),
                                           legacySound: { true })
            let tones = SoundLibrary(roots: [])
            controller.soundStore = sound
            controller.soundLibrary = tones
            controller.sounds = SoundPlayer(store: sound, library: tones, output: RecordingOutput())
            controller.wireSettings()
            controller.hotKeyPressed()
            controller.perform(.settings(.open))
        }
    }

    @Test func emptyDoesNothingAndASingleWaitingSessionWraps() async {
        let rig = Rig()
        rig.add("idle", ts: 1, waiting: false)
        rig.controller.hotKeyPressed()
        rig.press()
        await rig.turn()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.requests.isEmpty)

        rig.add("waiting", ts: 2)
        rig.press()
        #expect(rig.controller.ui.mode == .collapsed)
        await rig.turn()
        rig.press()
        await rig.turn()
        #expect(rig.requests == ["waiting", "waiting"])
    }

    @Test func cyclesThroughWaitingRowsInStoreOrderRegardlessOfActivityTitleAndHighlight() async {
        let rig = Rig()
        rig.add("e", ts: 5)
        rig.add("a", ts: 1)
        rig.add("b", ts: 2, waiting: false)
        rig.add("d", ts: 4, waiting: false)
        rig.add("c", ts: 3)
        rig.controller.hotKeyPressed()
        rig.controller.ui.hovered = .jump("e")
        rig.press()
        await rig.turn()
        rig.store.ingest(envelope("SessionStart", session: "a", ts: 100,
                                  extra: ["source": "compact", "session_title": "Changed title"]))
        for _ in 0..<3 {
            rig.press()
            await rig.turn()
        }
        #expect(rig.requests == ["a", "c", "e", "a"])
    }

    @Test(arguments: ["UserPromptSubmit", "SessionEnd"])
    func advancesFromPriorPositionAfterResolutionOrRemoval(event: String) async {
        let rig = Rig()
        rig.add("a", ts: 1)
        rig.add("b", ts: 2)
        rig.add("d", ts: 4)
        rig.press()
        await rig.turn()
        rig.press()
        await rig.turn()
        rig.store.ingest(envelope(event, session: "b", ts: 8))
        rig.add("c", ts: 3)
        rig.press()
        await rig.turn()
        #expect(rig.requests == ["a", "b", "c"])
    }

    @Test func metadataFromTheEarlierPressCannotJumpOrCloseAnIslandReopenedAfterTheLatestPress() async {
        let rig = Rig(delayMetadata: true)
        rig.add("first", ts: 1, agent: "codex")
        rig.add("second", ts: 2)
        rig.controller.hotKeyPressed()
        rig.press()
        #expect(rig.controller.ui.mode == .collapsed)
        await rig.turn()
        #expect(rig.requests.isEmpty)
        rig.press()
        await rig.turn()
        #expect(rig.requests == ["second"])
        rig.controller.hotKeyPressed()
        for work in rig.metadata { work() }
        #expect(rig.requests == ["second"])
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery == nil)
    }

    @Test func timeoutPreservesThePendingRoutingMetadataFlagAtShortcutDispatch() async {
        let rig = Rig(delayMetadata: true)
        rig.add("waiting", ts: 1, agent: "codex")
        rig.store.jumpDeferralLimit = 0
        let jumped: AgentSession = await withCheckedContinuation { continuation in
            rig.controller.runJump = { session, done in
                done(nil)
                continuation.resume(returning: session)
            }
            rig.press()
        }
        #expect(jumped.jumpMetadataPending)
        #expect(jumped.originator == nil)
    }

    @Test func runningFocusSettlesBeforeTheLatestPressAndOnlyTheLatestFailureIsPresented() async throws {
        let rig = Rig()
        rig.holdJump = true
        rig.add("first", ts: 1)
        rig.add("second", ts: 2)
        rig.add("third", ts: 3)
        rig.press()
        await rig.turn()
        rig.press()
        await rig.turn()
        rig.press()
        await rig.turn()
        #expect(rig.requests == ["first"])
        try #require(rig.completions.count == 1)
        rig.completions[0](.tabUnavailable)
        #expect(rig.requests == ["first", "third"])
        #expect(rig.controller.ui.jumpRecovery == nil)
        #expect(rig.controller.ui.mode == .collapsed)
        try #require(rig.completions.count == 2)
        rig.completions[1](.automationDenied)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "third")
        #expect(rig.controller.ui.jumpRecovery?.issue == .automationDenied)
        rig.completions[0](.tabUnavailable)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "third")
    }

    @Test func aWaitingRowThatResolvesBeforeDispatchIsSkipped() async {
        let rig = Rig()
        rig.add("first", ts: 1)
        rig.add("second", ts: 2)
        rig.press()
        rig.store.ingest(envelope("UserPromptSubmit", session: "first", ts: 8))
        await rig.turn()
        #expect(rig.requests.isEmpty)
        rig.press()
        await rig.turn()
        #expect(rig.requests == ["second"])
    }

    @Test func shortcutPreservesFinderQueryAndNewTaskDraft() async throws {
        let rig = Rig()
        rig.holdJump = true
        rig.add("waiting", ts: 1)
        rig.controller.hotKeyPressed()
        rig.controller.handle(.find)
        rig.controller.ui.finderQuery = "working tree"
        rig.press()
        await rig.turn()
        let completion = try #require(rig.completions.first)
        completion(.tabUnavailable)
        rig.controller.panelResignedKey()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.finderOpen)
        #expect(rig.controller.ui.finderQuery == "working tree")

        rig.controller.hotKeyPressed()
        rig.controller.hotKeyPressed()
        rig.holdJump = false
        rig.controller.ui.newTaskOpen = true
        rig.controller.newTaskModel.prompt = "Preserve this draft"
        rig.press()
        await rig.turn()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.newTaskOpen)
        #expect(rig.controller.newTaskModel.prompt == "Preserve this draft")
        #expect(rig.requests == ["waiting", "waiting"])
    }

    @Test func finderKeepsAnUnmatchedQueryAndLetsTheKeyboardRetryOrOpenAutomationSettings() async throws {
        let rig = Rig()
        rig.holdJump = true
        rig.add("waiting", ts: 1)
        let controller = rig.controller
        controller.hotKeyPressed()
        controller.handle(.find)
        controller.ui.finderQuery = "unmatched search"
        let before = Metrics.bodySize(.expanded, controller.ui, rig.store.ordered, [])
        rig.press()
        await rig.turn()
        try #require(rig.completions.count == 1)
        rig.completions[0](.tabUnavailable)
        #expect(controller.keyRows() == [.retryJump, .dismissJumpRecovery])
        #expect(Metrics.bodySize(.expanded, controller.ui, rig.store.ordered, []).height
                == before.height + Metrics.jumpRecoveryHeight)
        controller.handle(.activate)
        await rig.turn()
        #expect(rig.requests == ["waiting"], "Return with no search result must not implicitly retry")
        controller.handle(.move(1))
        #expect(controller.ui.hovered == .retryJump)
        controller.handle(.activate)
        await rig.turn()
        #expect(rig.requests == ["waiting", "waiting"])
        #expect(controller.ui.finderQuery == "unmatched search")
        try #require(rig.completions.count == 2)
        rig.completions[1](.automationDenied)
        var openedSettings = false
        controller.openAutomationSettings = { _ in
            openedSettings = true
            controller.panelResignedKey()
            return true
        }
        controller.perform(.automationSettings)
        #expect(openedSettings)
        #expect(controller.ui.finderOpen && controller.ui.finderQuery == "unmatched search")
        #expect(controller.ui.jumpRecovery == nil)
        #expect(Metrics.bodySize(.expanded, controller.ui, rig.store.ordered, []) == before)
    }

    @Test func newTaskTabReachesRetryAndDismissWithoutChangingThePrompt() async throws {
        let rig = Rig()
        rig.holdJump = true
        rig.add("waiting", ts: 1)
        let controller = rig.controller
        controller.hotKeyPressed()
        controller.ui.taskUsage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support)
        controller.ui.newTaskModel = controller.newTaskModel
        controller.perform(.newTask(.open))
        let model = controller.newTaskModel
        let draft = "Draft task\nKeep this line"
        model.prompt = draft
        model.focus(true, in: .prompt)
        #expect(controller.keyGoesToField(keyCode: KeyPolicy.down, action: .move(1)))
        rig.press()
        await rig.turn()
        try #require(rig.completions.count == 1)
        rig.completions[0](.tabUnavailable)

        for (code, delta) in [(KeyPolicy.up, -1), (KeyPolicy.down, 1)] {
            #expect(controller.keyGoesToField(keyCode: code, action: .move(delta), composing: true))
            #expect(controller.keyGoesToField(keyCode: code, action: .move(delta)))
            controller.key(keyCode: code, characters: nil)
            #expect(model.focusedField == .prompt && !controller.ui.keyHighlighted)
        }
        #expect(controller.keyGoesToField(keyCode: KeyPolicy.tab, action: .tab(-1), composing: true))
        #expect(!controller.keyGoesToField(keyCode: KeyPolicy.tab, action: .tab(-1)))

        func shiftTab() { controller.key(keyCode: KeyPolicy.tab, characters: nil, modifiers: .shift) }
        shiftTab()
        #expect(!model.textFocused && controller.ui.hovered == .newTask(.folderList))
        shiftTab()
        shiftTab()
        #expect(controller.ui.hovered == .retryJump)
        controller.key(keyCode: KeyPolicy.tab, characters: nil)
        #expect(controller.ui.hovered == .dismissJumpRecovery)
        controller.key(keyCode: KeyPolicy.returnKey, characters: nil)
        #expect(controller.ui.jumpRecovery == nil)
        #expect(controller.ui.newTaskOpen && model.prompt == draft)
        #expect(rig.requests == ["waiting"])
    }

    @Test func settingsKeyboardCanResumeTheClosedSessionAndKeepsThePickerAndFilter() async throws {
        let rig = Rig()
        rig.holdJump = true
        rig.add("waiting", ts: 1, agent: "codex")
        let controller = rig.controller
        rig.openSettings()
        controller.perform(.settings(.openPage(.sounds)))
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        controller.perform(.settings(.editSlot(slot)))
        let model = try #require(controller.settingsModel)
        model.setQuery("glass")
        let before = Metrics.bodySize(.expanded, controller.ui, rig.store.ordered, [])
        rig.press()
        await rig.turn()
        try #require(rig.completions.count == 1)
        rig.completions[0](.codexTerminalClosed)
        #expect(Metrics.bodySize(.expanded, controller.ui, rig.store.ordered, []).height
                == before.height + Metrics.jumpRecoveryHeight)
        var resumed: String?
        controller.codexAvailable = { true }
        controller.runResumeClosed = { session, completion in
            resumed = session.id
            completion(nil)
        }
        for _ in 0...model.keyRows.count { controller.handle(.move(1)) }
        #expect(controller.ui.hovered == .resumeClosedSession)
        controller.handle(.space)
        await rig.turn()
        #expect(resumed == "waiting")
        #expect(controller.ui.settingsOpen && model.route == .picker(slot) && model.query == "glass")
        #expect(controller.ui.jumpRecovery == nil)
        #expect(Metrics.bodySize(.expanded, controller.ui, rig.store.ordered, []) == before)
    }

    @Test func settingsRoutesAndAppliesTheKeyboardChoiceAndReportsACollision() throws {
        let rig = Rig()
        var shortcuts = ShortcutSettings()
        var attempted: [WaitingShortcut] = []
        let controller = rig.controller
        controller.general.shortcuts = { shortcuts }
        controller.general.setWaitingShortcut = { option in
            attempted.append(option)
            if option == .controlOptionShiftJ { shortcuts.unavailable = option }
            else { shortcuts = ShortcutSettings(waiting: option) }
            return shortcuts
        }
        rig.openSettings()
        controller.perform(.settings(.openPage(.general)))
        let model = try #require(controller.settingsModel)
        #expect(model.keyRows.last == .openWaitingShortcut)
        controller.perform(.settings(.setWaitingShortcut(.off)))
        #expect(attempted.isEmpty)
        for _ in model.keyRows { controller.handle(.move(1)) }
        #expect(controller.ui.hovered == .settings(.openWaitingShortcut))
        controller.handle(.right)
        #expect(model.route == .waitingShortcut)
        #expect(model.keyRows == [.setWaitingShortcut(.controlOptionJ), .setWaitingShortcut(.controlOptionShiftJ),
                                  .setWaitingShortcut(.off)])
        controller.handle(.move(1))
        controller.handle(.move(1))
        controller.handle(.activate)
        #expect(model.systemState.shortcuts == ShortcutSettings(waiting: .standard, unavailable: .controlOptionShiftJ))
        controller.handle(.move(1))
        controller.handle(.space)
        #expect(attempted == [.controlOptionShiftJ, .off])
        #expect(model.systemState.shortcuts == ShortcutSettings(waiting: .off))
        controller.handle(.left)
        #expect(model.route == .general)
    }
}

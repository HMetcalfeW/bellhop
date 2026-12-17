import AppKit
import Observation
import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite(.serialized) struct SettingsClickGuardTests {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    struct Rig {
        let c: IslandController
        let runs = Box<[String]>([])
        let completions = Box<[(Int32, String) -> Void]>([])
        let quits = Box(0)
        let codexRuns = Box<[String]>([])
        let codexDone = Box<((Int32, String) -> Void)?>(nil)
        var host: AnyObject?
        var window: NSWindow?

        init(codexExit: Int32 = 1, hosted: Bool = false, holdCodex: Bool = false,
             phonePairing: PhonePairing? = nil, phoneNotifications: PhoneNotifications? = nil) {
            _ = TestEnv.support
            let codexRuns = codexRuns, codexDone = codexDone
            let codex = CodexHooks(binary: "/x/bellhop-hook",
                                   hooksURL: { TestEnv.temporaryDirectory.appendingPathComponent("bellhop-none-\(UUID().uuidString).json") },
                                   runner: { _, args, completion in codexRuns.value.append(args.joined(separator: " "))
                                       if holdCodex { codexDone.value = completion } else { completion(codexExit, "") } })
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: codex,
                                     taskUsage: tempTaskUsage(), phoneNotifications: phoneNotifications)
            self.c = c
            let (runs, completions, quits) = (runs, completions, quits)
            c.runHooks = { cmd, done in runs.value.append(cmd); completions.value.append(done) }
            c.general = fakeGeneralControls()
            c.quitApp = { quits.value += 1 }
            c.openExternal = { _ in }
            c.scheduleClose = { _, _ in }
            c.set(.expanded, opener: .click)
            c.wireSettings(phonePairing: phonePairing)
            let ui = c.ui
            ui.notch = CGSize(width: 200, height: 37)
            guard hosted else { return }  // only the click-geometry tests need a laid-out island
            let size = Metrics.panelSize(notch: ui.notch)
            let root = IslandView(store: c.store, history: c.history, ui: ui).frame(width: size.width, height: size.height)
            let h = NSHostingView(rootView: root)
            h.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: h.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = h
            h.layoutSubtreeIfNeeded()
            host = h
            self.window = window
        }

        func settle(_ until: () -> Bool) async throws { try await mainActorWait(until: until) }
        func rect(_ a: SettingsAction) -> CGRect? { c.ui.targets.first { $0.target == .settings(a) }?.rect }
        /// What `click(inWindow:)` does for a point already in island coordinates.
        func click(_ p: CGPoint, count: Int) {
            let action = InteractionPolicy.click(ClickInput(shown: .expanded, target: c.hit(p), clickCount: count, sinceOpen: 5))
            if case .perform(let t) = action { c.perform(t) }
        }
    }

    @Test(arguments: [false, true])
    func theEmptyHooksRowOpensHooksFromItsFullHitAreaAndKeyboard(useKeyboard: Bool) async throws {
        let rig = Rig(hosted: true)
        let model = try #require(rig.c.settingsModel)
        model.updateSystem {
            $0.claude = .installed(count: useKeyboard ? 0 : 13, total: 13)
            $0.codex = useKeyboard ? .active : .notInstalled
        }
        let target = IslandTarget.settings(.openHooks)
        #expect(rig.c.keyRows() == [target], "the other harness can still be set up")
        try await rig.settle { rig.rect(.openHooks) != nil }
        let row = try #require(rig.rect(.openHooks))
        #expect(row.height == Metrics.hooksRow)
        let point = CGPoint(x: row.maxX - 2, y: row.midY)
        #expect(rig.c.hit(point) == target)
        if useKeyboard {
            rig.c.handle(.move(1))
            #expect(rig.c.ui.hovered == target)
            rig.c.handle(.activate)
        } else {
            rig.click(point, count: 1)
        }
        #expect(model.route == .hooks && rig.c.ui.settingsOpen)
        #expect(rig.runs.value == ["status"])
        #expect(!rig.codexRuns.value.contains("codex-install"))

        let agent: HookAgent = useKeyboard ? .codex : .claude
        rig.completions.value.removeFirst()(useKeyboard ? 1 : 0,
                                             "Bellhop hooks: \(useKeyboard ? 0 : 13)/13 events installed")
        if useKeyboard { model.updateSystem { $0.codex = .active } }
        let session: [String: Any] = [
            "agent": agent.rawValue,
            "event": ["session_id": "first", "hook_event_name": "SessionStart"],
        ]
        rig.c.store.ingest(session, replay: true)
        #expect(model.liveHookAgents().isEmpty)
        rig.c.store.ingest(session)
        #expect(model.liveHookAgents() == [agent])
        #expect(SystemRows.hookActivity(agent: agent, model.systemState,
                                        received: model.liveHookAgents().contains(agent)) == "Receiving events")
    }

    enum HookConfigurationOutcome: CaseIterable {
        case success, eventDuringUpdate, failure
    }

    @Test(arguments: HookAgent.allCases, [HookCommand.installing, .removing])
    func changingHooksResetsOnlyItsHarnessUnlessAnEventArrivedOrTheCommandFailed(
        agent: HookAgent, command: HookCommand
    ) throws {
        let sibling: HookAgent = agent == .claude ? .codex : .claude
        for outcome in HookConfigurationOutcome.allCases {
            let rig = Rig(holdCodex: true)
            func deliver(_ harness: HookAgent, at ts: Double) {
                var value = envelope("SessionStart", session: harness.rawValue, ts: ts)
                value["agent"] = harness.rawValue
                rig.c.store.ingest(value)
            }
            for harness in HookAgent.allCases { deliver(harness, at: 1) }
            rig.c.runSettingsEffect(.runHook(agent, command))
            if outcome == .eventDuringUpdate { deliver(agent, at: 2) }

            switch agent {
            case .claude:
                let finish = try #require(rig.completions.value.first)
                finish(outcome == .failure ? 1 : 0, "")
            case .codex:
                let finish = try #require(rig.codexDone.value)
                finish(outcome == .failure ? 5 : 0, "")
            }

            let expected: Set<HookAgent> = outcome == .success ? [sibling] : [agent, sibling]
            #expect(rig.c.store.liveHookAgents == expected, "\(outcome)")
        }
    }

    enum PairingConfirmation: CaseIterable {
        case pointer, keyboard, manual
    }

    @Test(arguments: PairingConfirmation.allCases)
    func phoneComparisonArrivingOnAnOpenPageGuardsOnlyItsPointerConfirmation(
        confirmation: PairingConfirmation
    ) async throws {
        let transport = ComparisonTransport()
        let secrets = ComparisonSecrets()
        var random = [RelayVectors.secret, RelayVectors.nMac, RelayVectors.secret].makeIterator()
        // The pairing's 120 s expiry must not run on wall time while this test queues for the main actor.
        let scheduler = ManualScheduler()
        let pairing = PhonePairing(clock: scheduler, randomBytes: { random.next() ?? Data() },
                                   sleep: { try await scheduler.sleep($0) }, makeTransport: { _, _ in transport })
        defer { pairing.cancel() }
        let notifications = PhoneNotifications(secrets: secrets, presence: SystemPresence(),
                                               clock: SystemRelayClock(), makeTransport: { _, _ in transport })
        let rig = Rig(phonePairing: pairing, phoneNotifications: notifications)
        let clock = Box<TimeInterval>(1000)
        rig.c.uptime = { clock.value }
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.phone)))
        rig.c.perform(.settings(.phone(.setup)))
        let settings = try #require(rig.c.settingsModel)
        #expect(settings.route == .phonePairing)
        transport.yield(Data(#"{"event":"open"}"#.utf8))
        try await waitForPairing { if case .scan = pairing.state { true } else { false } }
        clock.value += 5
        let hello = try Hello(p: RelayVectors.pid, box: RelayVectors.helloBox).encoded()
        transport.yield(try JSONSerialization.data(withJSONObject: [
            "event": "message", "message": String(decoding: hello, as: UTF8.self)
        ]))
        try await waitForPairing { pairing.state == .compare(code: RelayVectors.code) }
        #expect(settings.route == .phonePairing)

        let confirm = IslandTarget.settings(.phone(.confirmPairing))
        func click(_ timestamp: TimeInterval, target: IslandTarget = .settings(.phone(.confirmPairing))) -> ClickAction {
            InteractionPolicy.click(ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 5,
                                               sinceSettingsChange: rig.c.settingsChangeSince(timestamp, for: target)))
        }
        #expect(click(clock.value - 0.01) == .none)
        #expect(click(clock.value + Motion.rowClickGuard / 2) == .none)
        let cancel = IslandTarget.settings(.phone(.cancelPairing))
        #expect(click(clock.value, target: cancel) == .perform(cancel))
        #expect(secrets.saved == nil)

        switch confirmation {
        case .pointer:
            clock.value += Motion.rowClickGuard + 0.01
            guard case .perform(let target) = click(clock.value) else {
                Issue.record("A fresh click on Confirm should run")
                return
            }
            rig.c.perform(target)
        case .keyboard:
            rig.c.ui.hovered = nil
            rig.c.handle(.move(1))
            #expect(settings.keyFocus == .phone(.confirmPairing))
            rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        case .manual:
            rig.c.perform(.settings(.phone(.manual)))
            guard case .manual = pairing.state else {
                Issue.record("Manual setup should replace the code comparison")
                return
            }
            #expect(click(clock.value) == .perform(confirm))
            rig.c.perform(confirm)
        }
        #expect(secrets.saved != nil)
        #expect(settings.route == .phone)
    }

    private func waitForPairing(_ condition: () -> Bool) async throws {
        let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { changes.continuation.finish() }

        var observed = changes.stream.makeAsyncIterator()
        while !withObservationTracking(condition, onChange: { changes.continuation.yield(()) }) {
            guard await observed.next() != nil else { throw CancellationError() }
        }
    }

    private final class ComparisonTransport: AlertTransport {
        private let lines = AsyncThrowingStream<Data, Error>.makeStream()

        func publish(topic: String, json: [String: Any]) async throws {}
        func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> { lines.stream }
        func yield(_ line: Data) { lines.continuation.yield(line) }
    }

    private final class ComparisonSecrets: SecretStore {
        private(set) var saved: Data?

        func load() throws -> Data? { saved }
        func save(_ data: Data) throws { saved = data }
        func delete() throws { saved = nil }
    }

    @Test func doubleClickOnTheRootsAboutRowQuits() async throws {
        let rig = Rig(hosted: true)
        rig.c.perform(.settings(.open))
        try await rig.settle { rig.rect(.openPage(.about)) != nil }
        let about = try #require(rig.rect(.openPage(.about)))
        let p = CGPoint(x: about.midX, y: about.minY + 6)
        rig.click(p, count: 1)
        #expect(rig.c.settingsModel?.route == .about)
        try await rig.settle { rig.rect(.quit) != nil }
        rig.click(p, count: 2)
        #expect(rig.quits.value == 0, "a double-click on About must not quit")
    }

    @Test func doubleClickOnCodexSwitchWhileClaudeAsksUninstallsCodex() async throws {
        let rig = Rig(hosted: true)
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        rig.c.settingsModel?.updateSystem { $0.codex = .active }
        rig.c.perform(.settings(.openPage(.hooks)))
        try await rig.settle { rig.rect(.toggleHook(.claude)) != nil }
        let claude = try #require(rig.rect(.toggleHook(.claude)))
        rig.click(CGPoint(x: claude.midX, y: claude.midY), count: 1)
        #expect(rig.c.settingsModel?.confirmingHookOff == .claude)
        try await rig.settle { rig.rect(.confirmHookOff(.claude)) != nil }
        let codex = try #require(rig.rect(.toggleHook(.codex)))
        let p = CGPoint(x: codex.midX, y: codex.midY)
        rig.click(p, count: 1)
        #expect(rig.c.settingsModel?.confirmingHookOff == .codex)
        try await rig.settle { rig.rect(.confirmHookOff(.codex)) != nil }
        rig.click(p, count: 2)
        #expect(!rig.runs.value.contains("codex-uninstall") && !rig.codexRuns.value.contains("codex-uninstall"), "a double-click on a switch must not confirm Turn Off")
    }

    @Test func doubleClickOnTheRootsHooksChevronInstallsCodex() async throws {
        let rig = Rig(hosted: true)
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        rig.c.settingsModel?.updateSystem { $0.codex = .notInstalled }
        try await rig.settle { rig.rect(.openPage(.hooks)) != nil }
        let row = try #require(rig.rect(.openPage(.hooks)))
        let p = CGPoint(x: row.maxX - 12, y: row.midY - 4)
        rig.click(p, count: 1)
        try await rig.settle { rig.rect(.toggleHook(.codex)) != nil }
        rig.click(p, count: 2)
        #expect(!rig.runs.value.contains("codex-install") && !rig.codexRuns.value.contains("codex-install"), "a double-click on the root row must not install")
    }

    @Test func installFinishingAsSettingsReopenLeavesTheRowStuck() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.claude)))
        rig.completions.value.removeFirst()(0, "")       // install exits 0 -> status (thenEnd) asked
        rig.c.set(.collapsed)                            // user closes the island
        rig.c.set(.expanded, opener: .click)
        rig.c.perform(.settings(.open))                  // and reopens settings: a second status
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")  // stale, dropped
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        #expect(rig.c.settingsModel!.system.running[.claude] == nil, "the Installing row must end")
    }

    @Test func aPointerRestingOnAnOffSwitchWithReturnOrSpaceInstallsNothing() throws {
        for action in [KeyAction.activate, .space] {
            let rig = Rig()
            rig.c.perform(.settings(.open))
            rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
            rig.c.perform(.settings(.openPage(.hooks)))
            rig.c.ui.hovered = .settings(.toggleHook(.claude))  // what a resting pointer sets
            rig.c.handle(action)
            #expect(!rig.runs.value.contains("install"), "\(action)")
        }
    }

    @Test func returnOnAKeyHighlightedSwitchStillWorksAndAHeldKeyDoesNot() throws {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.handle(.move(1))
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", isRepeat: true)
        #expect(rig.c.settingsModel?.confirmingHookOff == nil, "auto-repeat is ignored")
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(rig.c.settingsModel?.confirmingHookOff == .claude)
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", isRepeat: true)
        #expect(!rig.runs.value.contains("uninstall"), "holding Return cannot open and then confirm")
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(rig.runs.value.contains("uninstall"), "a deliberate press confirms")
    }

    @Test func repeatedArrowsStillMove() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        for kind in [RootRowKind.sounds, .phone, .agents, .hooks] {
            rig.c.key(keyCode: KeyPolicy.down, characters: nil, isRepeat: true)
            #expect(rig.c.ui.hovered == .settings(.openPage(kind)))
            #expect(rig.c.settingsModel?.keyFocus == .openPage(kind))
        }
        #expect(rig.c.settingsModel?.route == .root)
    }

    @Test func aDeliberateLaterClickOnTurnOffConfirms() async throws {
        let rig = Rig(hosted: true)
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        rig.c.perform(.settings(.openPage(.hooks)))
        try await rig.settle { rig.rect(.toggleHook(.claude)) != nil }
        let claude = try #require(rig.rect(.toggleHook(.claude)))
        rig.click(CGPoint(x: claude.midX, y: claude.midY), count: 1)
        try await rig.settle { rig.rect(.confirmHookOff(.claude)) != nil }
        let turnOff = try #require(rig.rect(.confirmHookOff(.claude)))
        rig.click(CGPoint(x: turnOff.midX, y: turnOff.midY), count: 1)
        #expect(rig.runs.value.contains("uninstall"))
    }

    @Test func installFinishingWhileTheStatusIsStaleStillEndsTheRow() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.claude)))
        rig.completions.value.removeFirst()(0, "")
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .click)
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")  // stale, dropped
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        #expect(rig.c.settingsModel!.system.running[.claude] == nil)
        #expect(rig.c.settingsModel!.system.claude == .installed(count: 13, total: 13))
    }

    @Test func aStatusAnswerWhileAnInstallIsStillRunningKeepsTheRow() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.claude)))
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .click)
        rig.c.perform(.settings(.open))  // a status while the install itself has not returned
        rig.completions.value.removeLast()(0, "Bellhop hooks: 0/13 events installed")
        #expect(rig.c.settingsModel!.system.running[.claude] != nil)
    }

    @Test func codexFromThePageGoesThroughTheSharedCodexOperations() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        rig.c.settingsModel?.updateSystem { $0.codex = .notInstalled }
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.codex)))
        #expect(rig.codexRuns.value.contains("codex-install"), "through CodexHooks, like the right-click menu")
        #expect(!rig.runs.value.contains("codex-install"))
        #expect(rig.c.settingsModel?.system.running[.codex] == nil, "a run that ends where it began still ends the row")
        rig.c.settingsModel?.updateSystem { $0.codex = .active }
        rig.c.perform(.settings(.toggleHook(.codex)))
        rig.c.perform(.settings(.confirmHookOff(.codex)))
        #expect(rig.codexRuns.value.contains("codex-uninstall"))
    }

    @Test func aRepairThatEndsWhereItBeganStillEndsInstalling() {
        let rig = Rig(codexExit: 2)  // codex-install exits 2: still untrusted
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.codexHooks.refresh(force: true)  // no hooks file: not installed
        rig.c.settingsModel?.updateSystem { $0.codex = .untrusted }
        rig.c.perform(.settings(.repairHook(.codex)))
        rig.c.perform(.settings(.repairHook(.codex)))
        #expect(rig.codexRuns.value.filter { $0 == "codex-install" }.count == 2, "the first ended, so a second may start")
        #expect(rig.c.settingsModel?.system.running[.codex] == nil)
    }

    @Test func aFailingUninstallClearsRemoving() {
        let rig = Rig(codexExit: 5)
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.settingsModel?.updateSystem { $0.codex = .active }
        rig.c.perform(.settings(.toggleHook(.codex)))
        rig.c.perform(.settings(.confirmHookOff(.codex)))
        #expect(rig.codexRuns.value.contains("codex-uninstall"))
        #expect(rig.c.settingsModel?.system.running[.codex] == nil)
        #expect(rig.c.settingsModel?.system.codex == .error)
    }

    @Test func theTurnOffGuardRestartsWhenTheQuestionOpens() {
        let rig = Rig()
        let clock = Box<TimeInterval>(1000)
        rig.c.uptime = { clock.value }
        rig.c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        rig.c.perform(.settings(.openPage(.hooks)))
        clock.value += 5  // the page change is old
        let turnOff = IslandTarget.settings(.confirmHookOff(.claude))
        #expect(rig.c.settingsChangeSince(clock.value, for: turnOff)! == 5, "only the page change so far")
        rig.c.perform(.settings(.toggleHook(.claude)))
        clock.value += 0.1
        #expect(rig.c.settingsChangeSince(clock.value, for: turnOff)! < Motion.rowClickGuard,
                "the question just opened: Turn Off ignores clicks for a moment")
        #expect(rig.c.settingsChangeSince(clock.value, for: .settings(.cancelHookOff))! > Motion.rowClickGuard,
                "only Turn Off carries the question's clock")
    }

    @Test func reopeningSettingsOntoARememberedPageRestartsThePageChangeGuard() {
        let rig = Rig()
        let clock = Box<TimeInterval>(1000)
        rig.c.uptime = { clock.value }
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.about)))
        clock.value += 5
        let quit = IslandTarget.settings(.quit)
        #expect(rig.c.settingsChangeSince(clock.value, for: quit)! == 5)
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .click)
        clock.value += 1
        rig.c.perform(.settings(.open))  // the kept page comes back with the route unchanged
        #expect(rig.c.settingsModel?.route == .about)
        clock.value += 0.1
        #expect(rig.c.settingsChangeSince(clock.value, for: quit)! < Motion.rowClickGuard)
    }

    @Test func reopeningSettingsDuringAHeldCodexRunKeepsTheRowAndStartsNothingNew() {
        let rig = Rig(holdCodex: true)
        rig.c.perform(.settings(.open))
        rig.c.settingsModel?.updateSystem { $0.codex = .notInstalled }
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.codex)))
        #expect(rig.codexRuns.value == ["codex-install"])
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .click)
        rig.c.perform(.settings(.open))  // reopening reads the statuses again
        #expect(rig.c.settingsModel?.system.running[.codex] == .installing)
        rig.c.perform(.settings(.toggleHook(.codex)))
        rig.c.perform(.settings(.repairHook(.codex)))
        #expect(rig.codexRuns.value == ["codex-install"], "no second install while the first runs")
        rig.codexDone.value?(0, "")
        #expect(rig.c.settingsModel?.system.running[.codex] == nil, "the callback ends it")
    }

    @Test func theGuardIsFreshAfterAPageChangeAndForTurnOffAfterTheQuestionMoves() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        let now = ProcessInfo.processInfo.systemUptime
        #expect(rig.c.settingsChangeSince(now + 5, for: .settings(.openPage(.about)))! > Motion.rowClickGuard)
        #expect(rig.c.settingsChangeSince(now, for: .settings(.openPage(.about)))! < Motion.rowClickGuard)
        #expect(rig.c.settingsChangeSince(now, for: nil)! < Motion.rowClickGuard)
    }
}

@Suite struct SettingsClickPolicyTests {
    private func input(_ target: IslandTarget, count: Int = 1, since: TimeInterval? = 5,
                       change: TimeInterval? = nil) -> ClickInput {
        ClickInput(shown: .expanded, target: target, clickCount: count, sinceOpen: since, sinceSettingsChange: change)
    }

    @Test(arguments: [SettingsAction.quit, .openPage(.about), .openPage(.phone), .toggleHook(.codex),
                      .confirmHookOff(.codex), .phone(.setup), .phone(.confirmPairing), .phone(.confirmDisconnect),
                      .back, .toggleEnabled])
    func aSecondClickOfADoubleClickNeverActs(action: SettingsAction) {
        #expect(InteractionPolicy.click(input(.settings(action), count: 2)) == .none)
        #expect(InteractionPolicy.click(input(.settings(action), count: 3)) == .none)
        #expect(InteractionPolicy.click(input(.settings(action))) == .perform(.settings(action)))
    }

    @Test(arguments: [SettingsAction.playSlot(SoundSlot(bucket: "claude", moment: .attention)), .playDraft, .open])
    func aPlayOrTheGearRepeatsOnAFastDoubleClick(action: SettingsAction) {
        #expect(InteractionPolicy.click(input(.settings(action), count: 2)) == .perform(.settings(action)))
    }

    @Test(arguments: [SettingsAction.quit, .phone(.setup)])
    func aClickRightAfterAPageChangeIsDropped(action: SettingsAction) {
        let t = IslandTarget.settings(action)
        #expect(InteractionPolicy.click(input(t, change: 0.1)) == .none)
        #expect(InteractionPolicy.click(input(t, change: Motion.rowClickGuard + 0.01)) == .perform(t))
        #expect(InteractionPolicy.click(input(t, change: nil)) == .perform(t))
    }
}

@Suite struct CodexHooksFinishTests {
    private func hooks(exit: Int32, file: URL) -> CodexHooks {
        CodexHooks(binary: "/x/bellhop-hook", hooksURL: { file }, runner: { _, _, done in done(exit, "") })
    }

    @Test(arguments: [(0 as Int32, true), (1, true), (2, true), (0, false), (5, false)])
    func installAndUninstallEachFinishOnceWhateverTheOutcome(code: Int32, install: Bool) {
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-none-\(UUID().uuidString).json")
        let h = hooks(exit: code, file: file)
        var finished = 0
        h.onFinish = { finished += 1 }
        if install { h.install() } else { h.uninstall() }
        #expect(finished == 1)
    }

    @Test func aStatusRefreshDoesNotFinishAnything() {
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-none-\(UUID().uuidString).json")
        let h = hooks(exit: 0, file: file)
        var finished = 0
        h.onFinish = { finished += 1 }
        h.refresh(force: true)
        #expect(finished == 0)
    }

    @Test func theMenuPathIsUnchangedWithNoCallbackSet() {
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-none-\(UUID().uuidString).json")
        let h = hooks(exit: 0, file: file)
        var changes = 0
        h.onChange = { changes += 1 }
        h.install()
        #expect(h.state == .active && changes == 1)
    }
}

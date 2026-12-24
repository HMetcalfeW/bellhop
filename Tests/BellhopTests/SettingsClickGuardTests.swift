import AppKit
import BellhopSupport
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
            // Antigravity's status is answered at once, so Claude's runs and completions keep their order.
            c.runHooks = { cmd, done in
                if cmd == "agy-status" { done(1, ""); return }
                runs.value.append(cmd)
                completions.value.append(done)
            }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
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
            $0.hooks[.claude] = .counted(useKeyboard ? 0 : 13, of: 13)
            $0.hooks[.codex] = useKeyboard ? .installed : .notInstalled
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

        let agent: AgentID = useKeyboard ? .codex : .claude
        rig.completions.value.removeFirst()(useKeyboard ? 1 : 0,
                                             "Bellhop hooks: \(useKeyboard ? 0 : 13)/13 events installed")
        if useKeyboard { model.updateSystem { $0.hooks[.codex] = .installed } }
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

    @Test(arguments: AgentID.shipped, [HookCommand.installing, .removing])
    func changingHooksResetsOnlyItsHarnessUnlessAnEventArrivedOrTheCommandFailed(
        agent: AgentID, command: HookCommand
    ) throws {
        let siblings = Set(AgentID.shipped).subtracting([agent])
        for outcome in HookConfigurationOutcome.allCases {
            let rig = Rig(holdCodex: true)
            func deliver(_ harness: AgentID, at ts: Double) {
                var value = envelope("SessionStart", session: harness.rawValue, ts: ts)
                value["agent"] = harness.rawValue
                rig.c.store.ingest(value)
            }
            for harness in AgentID.shipped { deliver(harness, at: 1) }
            rig.c.runSettingsEffect(.runHook(agent, command))
            if outcome == .eventDuringUpdate { deliver(agent, at: 2) }

            switch agent {
            case .codex:
                let finish = try #require(rig.codexDone.value)
                finish(outcome == .failure ? 5 : 0, "")
            default:
                let finish = try #require(rig.completions.value.first)
                finish(outcome == .failure ? 1 : 0, "")
            }

            let expected: Set<AgentID> = outcome == .success ? siblings : siblings.union([agent])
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

    @Test(arguments: AgentID.shipped)
    func theTurnOffQuestionIgnoresAClickAimedAtWhatWasThereBefore(agent: AgentID) throws {
        let rig = Rig()
        let clock = Box<TimeInterval>(1000)
        rig.c.uptime = { clock.value }
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
        let model = try #require(rig.c.settingsModel)
        model.updateSystem {
            $0.hooks[.claude] = .counted(13, of: 13)
            $0.hooks[.codex] = .installed
            $0.hooks[.agy] = .installed
        }
        clock.value += Motion.rowClickGuard * 4  // the page itself is old enough, only the question is new
        rig.c.perform(.settings(.toggleHook(agent)))
        #expect(model.confirmingHookOff == agent)

        let confirm = IslandTarget.settings(.confirmHookOff(agent))
        func click(_ timestamp: TimeInterval) -> ClickAction {
            InteractionPolicy.click(ClickInput(shown: .expanded, target: confirm, clickCount: 1, sinceOpen: 5,
                                               sinceSettingsChange: rig.c.settingsChangeSince(timestamp, for: confirm)))
        }
        #expect(click(clock.value - 0.01) == .none)
        #expect(click(clock.value + Motion.rowClickGuard / 2) == .none)
        #expect(click(clock.value + Motion.rowClickGuard + 0.01) == .perform(confirm))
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
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .installed }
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
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .notInstalled }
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
        for kind in [RootRowKind.appearance, .sounds, .phone, .hooks, .agents] {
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
        #expect(rig.c.settingsModel!.system.hook(.claude) == .counted(13, of: 13))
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
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .notInstalled }
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.codex)))
        #expect(rig.codexRuns.value.contains("codex-install"), "through CodexHooks, like the right-click menu")
        #expect(!rig.runs.value.contains("codex-install"))
        #expect(rig.c.settingsModel?.system.running[.codex] == nil, "a run that ends where it began still ends the row")
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .installed }
        rig.c.perform(.settings(.toggleHook(.codex)))
        rig.c.perform(.settings(.confirmHookOff(.codex)))
        #expect(rig.codexRuns.value.contains("codex-uninstall"))
    }

    @Test func aRepairThatEndsWhereItBeganStillEndsInstalling() {
        let rig = Rig(codexExit: 2)  // codex-install exits 2: still untrusted
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.codexHooks.refresh(force: true)  // no hooks file: not installed
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .untrusted }
        rig.c.perform(.settings(.repairHook(.codex)))
        rig.c.perform(.settings(.repairHook(.codex)))
        #expect(rig.codexRuns.value.filter { $0 == "codex-install" }.count == 2, "the first ended, so a second may start")
        #expect(rig.c.settingsModel?.system.running[.codex] == nil)
    }

    @Test func aFailingUninstallClearsRemoving() {
        let rig = Rig(codexExit: 5)
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .installed }
        rig.c.perform(.settings(.toggleHook(.codex)))
        rig.c.perform(.settings(.confirmHookOff(.codex)))
        #expect(rig.codexRuns.value.contains("codex-uninstall"))
        #expect(rig.c.settingsModel?.system.running[.codex] == nil)
        #expect(rig.c.settingsModel?.system.hook(.codex) == .readFailed)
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

    @Test func reopeningTheSettingsMenuRestartsThePageChangeGuard() {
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
        rig.c.perform(.settings(.open))
        #expect(rig.c.settingsModel?.route == .root)
        clock.value += 0.1
        #expect(rig.c.settingsChangeSince(clock.value, for: .settings(.openPage(.about)))! < Motion.rowClickGuard)
    }

    @Test func reopeningSettingsDuringAHeldCodexRunKeepsTheRowAndStartsNothingNew() {
        let rig = Rig(holdCodex: true)
        rig.c.perform(.settings(.open))
        rig.c.settingsModel?.updateSystem { $0.hooks[.codex] = .notInstalled }
        rig.c.perform(.settings(.openPage(.hooks)))
        rig.c.perform(.settings(.toggleHook(.codex)))
        #expect(rig.codexRuns.value == ["codex-install"])
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .click)
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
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
        #expect(h.state == .installed && changes == 1)
    }
}

/// The Agents question's button writes a setting, so these run the controller's own path: a click on a
/// laid-out row, the question under it, and the store's write through a fake hook runner.
@MainActor @Suite(.serialized) struct SettingsClickGuardAgentsTests {
    private let modelRow = HarnessRowID("claude.model")
    private let fast = HarnessRowID("claude.fast")

    private struct Setup {
        let rig: SettingsClickGuardTests.Rig
        let fake: FakeHarnessRunner
        let clock: SettingsClickGuardTests.Box<TimeInterval>
        var agents: AgentsSettingsModel { rig.c.settingsModel!.agents }

        func writes() -> [[String]] { fake.calls.map(\.args).filter { $0.count > 1 && $0[1] == "write" } }

        /// What `settle` gives up after. A count of turns, not a clock: the state a wait needs comes from
        /// main-actor work already queued, so a few turns bring it, and the count only ends a wait whose
        /// state can never come, so a test that cannot proceed fails with the name of what it waited for.
        private static let turns = 2000

        private struct NeverCame: Error, CustomStringConvertible {
            let what: String
            var description: String { "gave up waiting for \(what)" }
        }

        /// Waits for `done`, forcing the hosted window's layout on every turn: the island lays out once when
        /// it is built, and a row that appears later is only found by a layout pass.
        func settle(_ what: String, _ done: () -> Bool) async throws {
            let host = rig.host as? NSView
            for _ in 0..<Self.turns {
                if done() { return }
                host?.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            if !done() { throw NeverCame(what: what) }
        }

        func click(_ action: AgentsAction) async throws {
            if case .pick(let index) = action { try #require(index >= 0, "\(action) names a choice the page lacks") }
            try await settle("\(action) to be laid out") { rig.rect(.agents(action)) != nil }
            let rect = try #require(rig.rect(.agents(action)), "\(action) is not laid out")
            rig.click(CGPoint(x: rect.midX, y: rect.midY), count: 1)
        }

        private func readIndex(_ harness: AgentHarness, from: Int) -> Int? {
            fake.calls.indices.last {
                $0 >= from && fake.calls[$0].args.prefix(3) == ["harness-config", "read", harness.rawValue]
            }
        }

        /// Answers the newest `harness` read the store started at or after call `from`, once there is one,
        /// then waits until the shown snapshot holds the reading `id` that the test goes on to use.
        func answerRead(_ snapshot: HarnessSnapshot, from: Int, holding id: String) async throws {
            let harness = snapshot.harness
            try await settle("the \(harness.rawValue) read to start") { readIndex(harness, from: from) != nil }
            let index = try #require(readIndex(harness, from: from))
            fake.answer(index, 0, harnessJSON(snapshot))
            try await settle("the \(harness.rawValue) snapshot to hold \(id)") {
                agents.tab == harness && agents.snapshot?.readings.contains { $0.id == id } == true
            }
        }

        /// Fast mode's switch: under the Model page's disclosure, scrolled into view.
        func showFast() async throws {
            perform(.openTopic(.model))
            perform(.fold(.model))
            _ = try await scroll(to: .toggle(HarnessRowID("claude.fast")))
        }

        /// For a test of a key, which needs no layout: the controller performs the action a click on the row
        /// would.
        func perform(_ action: AgentsAction) { rig.c.perform(.settings(.agents(action))) }

        /// A click as the controller treats it: the click policy with the controller's own settings-change
        /// age for the target, so a click inside the guard window is dropped. Returns what the policy decided.
        @discardableResult
        func guardedClick(_ action: AgentsAction) throws -> ClickAction {
            let rect = try #require(rig.rect(.agents(action)), "\(action) is not laid out")
            let point = CGPoint(x: rect.midX, y: rect.midY)
            let target = rig.c.hit(point)
            let decision = InteractionPolicy.click(ClickInput(
                shown: .expanded, target: target, clickCount: 1, sinceOpen: 5,
                sinceSettingsChange: rig.c.settingsChangeSince(clock.value, for: target)))
            if case .perform(let performed) = decision { rig.c.perform(performed) }
            return decision
        }

        /// Scrolls the hosted page down through its scroll view, as a wheel would, until the row is laid
        /// out and inside the list's visible region, so it can be hit-tested. False when it never gets there.
        func scroll(to action: AgentsAction) async throws -> Bool {
            guard let host = rig.host as? NSView, let scroller = Self.scrollView(in: host) else { return false }
            for _ in 0..<60 {
                try await Task.sleep(nanoseconds: 10_000_000)
                if let rect = rig.rect(.agents(action)), let region = rig.c.ui.listRegion,
                   region.contains(CGPoint(x: rect.midX, y: rect.midY)) { return true }
                let clip = scroller.contentView
                clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y + 60))
                scroller.reflectScrolledClipView(clip)
                host.layoutSubtreeIfNeeded()
            }
            return false
        }

        /// The tallest scroll view: the page's list, not the short strip above it.
        private static func scrollView(in view: NSView) -> NSScrollView? {
            var best: NSScrollView?
            func visit(_ v: NSView) {
                if let found = v as? NSScrollView,
                   (found.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = found }
                v.subviews.forEach(visit)
            }
            visit(view)
            return best
        }
    }

    /// An island with the Agents page open on a loaded Claude snapshot.
    private func setup() async throws -> Setup {
        let fake = FakeHarnessRunner()
        let clock = SettingsClickGuardTests.Box<TimeInterval>(1000)
        let rig = SettingsClickGuardTests.Rig(hosted: true)
        rig.c.harnessStore = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
        rig.c.wireSettings()
        rig.c.uptime = { clock.value }
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.agents)))
        let s = Setup(rig: rig, fake: fake, clock: clock)
        // Opening settings reads both harnesses and the page reads Claude again: only the newest read counts.
        try await s.answerRead(HarnessSnapshot(
            harness: AgentHarness.claude, version: "sha256:t",
            files: [HarnessFile(layer: .user, path: "/Users/you/.claude/settings.json", state: "ok")],
            readings: [HarnessReading(id: "claude.model", value: .string("fable"), origin: .user,
                                      layers: [HarnessLayerValue(layer: .user, value: .string("fable"))])]),
            from: 0, holding: "claude.model")
        return s
    }

    private func opus(_ agents: AgentsSettingsModel) -> Int {
        guard let snapshot = agents.snapshot, let setting = HarnessCatalog.setting("claude.model") else { return -1 }
        return HarnessCatalog.options(for: setting, instance: nil, in: snapshot)
            .firstIndex { $0.value == .string("opus") } ?? -1
    }

    @Test func aClickOnAChoiceThenItsConfirmButtonReachesTheStoresWrite() async throws {
        let s = try await setup()
        try await s.click(.openTopic(.model))
        try await s.click(.open(modelRow))
        #expect(s.rig.c.settingsModel?.route == .agents(.list(modelRow)))
        try await s.click(.pick(opus(s.agents)))
        #expect(s.agents.question != nil)
        #expect(s.writes().isEmpty, "the pick asked and wrote nothing")
        try await s.click(.confirm)
        let sent = try #require(s.writes().last)
        let request = try #require(HarnessWriteRequest.decode(sent[2]))
        #expect(request.id == "claude.model" && request.value == .string("opus"))
        #expect(s.agents.saving != nil)
    }

    @Test func aClickOnASwitchAsksUnderItsRowAndTheConfirmButtonWrites() async throws {
        let s = try await setup()
        try await s.showFast()
        try await s.click(.toggle(fast))
        #expect(s.agents.question?.row == fast)
        #expect(s.writes().isEmpty)
        try await s.click(.confirm)
        let request = try #require(s.writes().last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "claude.fast" && request.value == .bool(true))
    }

    /// The same island on the Codex tab, with a web search value and one MCP server in the user's file.
    private func setupCodex(web: String, server on: Bool) async throws -> Setup {
        let s = try await setup()
        let before = s.fake.calls.count
        try await s.click(.tab(.codex))
        s.clock.value += Motion.rowClickGuard + 0.05  // a tab change restarts the click guard
        var github = HarnessReading(id: "codex.mcp", instance: "github", value: .bool(on), origin: .user,
                                    layers: [HarnessLayerValue(layer: .user, value: .bool(on))])
        github.inUserFile = true
        try await s.answerRead(HarnessSnapshot(
            harness: AgentHarness.codex, version: "sha256:t",
            files: [HarnessFile(layer: .user, path: "/Users/you/.codex/config.toml", state: "ok")],
            readings: [github, HarnessReading(id: "codex.web", value: .string(web), origin: .user,
                                              layers: [HarnessLayerValue(layer: .user, value: .string(web))])]),
            from: before, holding: "codex.web")
        return s
    }

    private func webIndex(_ s: Setup, _ value: String) -> Int {
        guard let snapshot = s.agents.snapshot, let setting = HarnessCatalog.setting("codex.web") else { return -1 }
        return HarnessCatalog.options(for: setting, instance: nil, in: snapshot)
            .firstIndex { $0.value == .string(value) } ?? -1
    }

    @Test func aClickConfirmsWebSearchToLiveAndReturnAndSpaceDoNot() async throws {
        let s = try await setupCodex(web: "cached", server: false)
        let web = HarnessRowID("codex.web")
        s.perform(.openTopic(.tools))
        s.perform(.open(web))
        let live = webIndex(s, "live")
        try await s.click(.pick(live))
        #expect(s.agents.question?.pointerOnly == true)
        s.rig.c.settingsModel?.highlight(.agents(.pick(live)))
        s.rig.c.handle(.activate)
        s.rig.c.handle(.space)
        #expect(s.agents.question != nil && s.agents.saving == nil, "no key confirmed it")
        #expect(s.writes().isEmpty)
        s.clock.value += Motion.rowClickGuard + 0.05
        try await s.click(.confirm)
        let request = try #require(s.writes().last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "codex.web" && request.value == .string("live"))
    }

    @Test func aClickConfirmsTurningAServerOnAndReturnAndSpaceDoNot() async throws {
        let s = try await setupCodex(web: "cached", server: false)
        let server = HarnessRowID("codex.mcp", "github")
        s.perform(.openTopic(.tools))
        s.clock.value += Motion.rowClickGuard + 0.05  // a new page restarts the click guard
        #expect(try await s.scroll(to: .toggle(server)), "the MCP row scrolls into view")
        try s.guardedClick(.toggle(server))
        #expect(s.agents.question?.pointerOnly == true)
        s.rig.c.settingsModel?.highlight(.agents(.toggle(server)))
        for key in [KeyAction.activate, .space] {
            s.rig.c.handle(key)
            #expect(s.agents.question?.pointerOnly == true, "\(key) leaves the question open")
            #expect(s.agents.saving == nil)
            #expect(s.writes().isEmpty)
        }
        #expect(try await s.scroll(to: .confirm), "the question's button scrolls into view")
        #expect(try s.guardedClick(.confirm) == .none, "a click inside the guard window is dropped")
        #expect(s.writes().isEmpty)
        s.clock.value += Motion.rowClickGuard + 0.05
        try s.guardedClick(.confirm)
        let request = try #require(s.writes().last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "codex.mcp" && request.instance == "github" && request.value == .bool(true))
    }

    /// An accessibility press is the one non-pointer way to confirm a loosening change: the modifier calls the
    /// controller's perform directly, so the click guard (which only the pointer path applies) never sees it.
    /// The guard window has not passed here, and a guarded click would be dropped.
    @Test func anAccessibilityPressOnConfirmWritesALooseningChange() async throws {
        let s = try await setupCodex(web: "cached", server: false)
        let web = HarnessRowID("codex.web")
        s.perform(.openTopic(.tools))
        s.perform(.open(web))
        let live = webIndex(s, "live")
        try await s.click(.pick(live))
        #expect(s.agents.question?.pointerOnly == true)
        #expect(s.writes().isEmpty)
        s.perform(.confirm)
        let request = try #require(s.writes().last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "codex.web" && request.value == .string("live"))
        #expect(s.agents.saving != nil)
    }

    @Test func spaceConfirmsMovingWebSearchAwayFromLive() async throws {
        let s = try await setupCodex(web: "live", server: false)
        let web = HarnessRowID("codex.web")
        s.perform(.openTopic(.tools))
        s.perform(.open(web))
        let cached = webIndex(s, "cached")
        try await s.click(.pick(cached))
        #expect(s.agents.question?.pointerOnly == false)
        s.rig.c.settingsModel?.highlight(.agents(.pick(cached)))
        s.rig.c.handle(.space)
        let request = try #require(s.writes().last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "codex.web" && request.value == .string("cached"))
    }

    @Test func returnConfirmsTurningAServerOff() async throws {
        let s = try await setupCodex(web: "cached", server: true)
        let server = HarnessRowID("codex.mcp", "github")
        s.perform(.openTopic(.tools))
        s.perform(.toggle(server))
        #expect(s.agents.question?.pointerOnly == false)
        s.rig.c.settingsModel?.highlight(.agents(.toggle(server)))
        s.rig.c.handle(.activate)
        let request = try #require(s.writes().last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "codex.mcp" && request.value == .bool(false))
    }

    @Test func aSecondClickOnTheSwitchClosesTheQuestionAndWritesNothing() async throws {
        let s = try await setup()
        try await s.showFast()
        try await s.click(.toggle(fast))
        try await s.click(.toggle(fast))
        #expect(s.agents.question == nil)
        #expect(s.writes().isEmpty)
    }

    @Test func aQuestionOpeningStartsTheGuardForTheConfirmButtonOnly() async throws {
        let s = try await setup()
        try await s.showFast()
        try await s.click(.toggle(fast))
        let confirm = IslandTarget.settings(.agents(.confirm)), quit = IslandTarget.settings(.quit)
        #expect(s.rig.c.settingsChangeSince(s.clock.value, for: confirm)! < Motion.rowClickGuard)
        s.clock.value += Motion.rowClickGuard + 0.05
        #expect(s.rig.c.settingsChangeSince(s.clock.value, for: confirm)! > Motion.rowClickGuard)
        #expect(s.rig.c.settingsChangeSince(s.clock.value, for: quit)! >= 0)
    }

    @Test func aQuestionThatClosesRestartsTheGuardAndAStepThatLeavesItAloneDoesNot() async throws {
        let s = try await setup()
        try await s.showFast()
        try await s.click(.toggle(fast))
        s.clock.value += 5
        let confirm = IslandTarget.settings(.agents(.confirm))
        s.rig.c.perform(.settings(.agents(.tab(.claude))))  // the shown tab again: a no-op
        #expect(s.agents.question != nil)
        #expect(s.rig.c.settingsChangeSince(s.clock.value, for: confirm)! >= 5)
        s.rig.c.perform(.settings(.agents(.cancel)))
        #expect(s.agents.question == nil)
        #expect(s.rig.c.settingsChangeSince(s.clock.value, for: confirm)! < Motion.rowClickGuard)
    }

    @Test func aDroppedActionIsStillDroppedForReadOnlyRowsAndOffPageChoices() async throws {
        let s = try await setup()
        for action in [AgentsAction.toggle(HarnessRowID("claude.mode")), .toggle(HarnessRowID("claude.hooks")),
                       .open(HarnessRowID("claude.hooks")), .pick(0), .confirm, .cancel] {
            s.rig.c.perform(.settings(.agents(action)))
        }
        #expect(s.agents.question == nil && s.agents.saving == nil)
        #expect(s.writes().isEmpty)
        #expect(s.rig.c.settingsModel?.route == .agents(.home))
    }

    @Test func aGuardedClickOnConfirmIsDroppedByThePolicy() {
        let target = IslandTarget.settings(.agents(.confirm))
        let input = ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 5, sinceSettingsChange: 0.1)
        #expect(InteractionPolicy.click(input) == .none)
        let later = ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 5,
                               sinceSettingsChange: Motion.rowClickGuard + 0.01)
        #expect(InteractionPolicy.click(later) == .perform(target))
        let second = ClickInput(shown: .expanded, target: target, clickCount: 2, sinceOpen: 5, sinceSettingsChange: 5)
        #expect(InteractionPolicy.click(second) == .none, "a double click never confirms")
    }
}

// MARK: - Allow and Deny in Bellhop, through the controller

/// The controller with the switch on a private defaults suite and the installer faked, Claude's and
/// Codex's hooks installed, and the Hooks page open.
@MainActor private struct ApprovalSwitchRig {
    let rig: SettingsClickGuardTests.Rig
    let suite = PrivateDefaults()
    let fake = FakeApprovalHooks()  // holds each answer until the test gives it
    let clock = SettingsClickGuardTests.Box<TimeInterval>(1000)
    var c: IslandController { rig.c }
    var model: SettingsModel { rig.c.settingsModel! }

    init(hosted: Bool = false, claudeEvents: Int = 13, codex: HookState = .installed) {
        rig = SettingsClickGuardTests.Rig(hosted: hosted)
        rig.c.localApproval = LocalApprovalControls(defaults: suite.defaults)
        fake.answers = nil
        rig.c.approvalHooks = fake
        rig.c.uptime = { [clock] in clock.value }
        let (c, fake, suite) = (rig.c, fake, suite)
        fake.onCall = { agent in fake.savedWhenCalled.append(LocalApprovalSetting.isOn(agent, in: suite.defaults)) }
        c.perform(.settings(.open))
        rig.completions.value.removeFirst()(0, "Bellhop hooks: \(claudeEvents)/13 events installed")
        c.settingsModel?.updateSystem {
            $0.hooks[.codex] = codex
            $0.localApproval = LocalApprovalState()
        }
        c.perform(.settings(.openPage(.hooks)))
        clock.value += Motion.rowClickGuard * 4  // the page itself is old enough
    }

    func saved(_ agent: AgentID) -> Bool { LocalApprovalSetting.isOn(agent, in: suite.defaults) }
    func row(_ agent: AgentID) -> HookRowModel { SystemRows.approvalRow(agent: agent, model.systemState) }

    /// Asks and confirms, as the keyboard or a click after the guard does.
    func turnOn(_ agent: AgentID) {
        c.perform(.settings(.toggleApproval(agent)))
        c.perform(.settings(.confirmApprovalOn(agent)))
    }
}

@MainActor @Suite(.serialized) struct SettingsClickGuardApprovalTests {
    @Test func theSwitchesStartOffAndTheControllerReadsThemOff() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        #expect(LocalApprovalSetting.agents.allSatisfy { !r.saved($0) })
        #expect(r.model.systemState.localApproval.on.isEmpty)
        #expect(r.fake.calls.isEmpty, "opening the page changes no config")
    }

    @Test func theControllerReadsWhatWasSavedWhenSettingsOpen() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        LocalApprovalSetting.set(true, agent: .codex, in: r.suite.defaults)
        r.c.perform(.settings(.back))
        r.c.perform(.settings(.back))
        r.c.perform(.settings(.open))
        #expect(r.model.systemState.localApproval.on == [.codex])
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func onConfirmsThenSavesThenSyncsAndTheRowReadsOnWhenTheEntryIsIn(agent: AgentID) {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleApproval(agent)))
        #expect(!r.saved(agent) && r.fake.calls.isEmpty, "the question is open and nothing is written")
        r.c.perform(.settings(.confirmApprovalOn(agent)))
        #expect(r.saved(agent), "saved")
        #expect(r.fake.calls == [agent] && r.fake.savedWhenCalled == [true], "the entry changes after the save")
        #expect(r.row(agent).status == "Turning on…" && r.row(agent).switchEnabled)
        r.fake.finish(.installed)
        #expect(r.row(agent) == HookRowModel(status: "On", dot: nil, level: .tertiary,
                                             switchOn: true, switchEnabled: true, offersRepair: false))
        #expect(r.saved(agent))
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func aNonZeroExitWritesItBackOffAndShowsTheFailedRow(agent: AgentID) {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(agent)
        #expect(r.saved(agent))
        r.fake.finish(.failed(1, installing: true))
        #expect(!r.saved(agent), "written back off")
        let row = r.row(agent)
        #expect(row.status == "Couldn’t update \(SystemRows.name(agent))’s settings" && row.dot == .red)
        #expect(!row.switchOn && row.switchEnabled)
        r.turnOn(agent)
        #expect(r.row(agent).status == "Turning on…", "the next try clears the failure")
        r.fake.finish(.installed)
        #expect(r.saved(agent) && r.row(agent).status == "On")
    }

    @Test(arguments: [Int32(2), Int32(4)])
    func codexsUnconfirmedTrustExitsKeepItOnAndShowRepair(exitCode: Int32) {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.codex)
        r.fake.finish(ApprovalHooks.result(exitCode: exitCode, agent: .codex, installing: true))
        #expect(r.saved(.codex), "the entry is written: the switch stays on")
        let row = r.row(.codex)
        #expect(row.status == "Approval hook trust is unconfirmed" && row.dot == .amber && row.offersRepair && row.switchOn)
        let answer = SystemRows.approvalAnswer(agent: .codex, r.model.systemState, row: row)
        #expect(answer?.destination == "Bellhop availability unknown")
        #expect(answer?.reason == "Approval hook trust is unconfirmed. Choose Repair.")
        r.c.perform(.settings(.repairApproval(.codex)))
        #expect(r.fake.calls == [.codex, .codex] && r.row(.codex).status == "Turning on…")
        r.fake.finish(.installed)
        #expect(r.row(.codex).status == "On" && !r.row(.codex).offersRepair)
    }

    @Test(arguments: [Int32(0), Int32(3)])
    func codexsSuccessfulExitsDescribeWhereTheHooksHaveLoaded(exitCode: Int32) throws {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.codex)
        r.fake.finish(ApprovalHooks.result(exitCode: exitCode, agent: .codex, installing: true))
        let row = r.row(.codex)
        #expect(r.saved(.codex) && row.switchOn && !row.offersRepair)
        let answer = try #require(SystemRows.approvalAnswer(agent: .codex, r.model.systemState, row: row))
        #expect(answer.destination == "Answer in Bellhop if the approval hook has loaded" && answer.reason == nil)
        #expect(answer.spoken(switchOn: row.switchOn, switchEnabled: row.switchEnabled) ==
                "Saved on, Answer in Bellhop if the approval hook has loaded")
        #expect(SystemRows.approvalFooters(r.model.systemState).map(\.text) == [
            SystemRows.approvalFooter, SystemRows.approvalCodexRestartFooter, SystemRows.approvalCodexFooter,
        ])
    }

    @Test func cancelNeverWritesItOnAndRunsNothing() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleApproval(.claude)))
        r.c.perform(.settings(.cancelApprovalOn))
        r.c.perform(.settings(.confirmApprovalOn(.claude)))
        #expect(!r.saved(.claude) && r.fake.calls.isEmpty)
        #expect(r.model.confirmingApprovalOn == nil)
    }

    @Test func aClickAimedAtWhatWasThereBeforeTheQuestionOpenedNeverTurnsItOn() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        let confirm = IslandTarget.settings(.confirmApprovalOn(.claude))
        func click(_ timestamp: TimeInterval) -> ClickAction {
            InteractionPolicy.click(ClickInput(shown: .expanded, target: confirm, clickCount: 1, sinceOpen: 5,
                                               sinceSettingsChange: r.c.settingsChangeSince(timestamp, for: confirm)))
        }
        r.c.perform(.settings(.toggleApproval(.claude)))
        let opened = r.clock.value
        for decision in [click(opened - 0.01), click(opened + Motion.rowClickGuard / 2)] {
            #expect(decision == .none)
            if case .perform(let target) = decision { r.c.perform(target) }
        }
        #expect(!r.saved(.claude) && r.fake.calls.isEmpty, "a click inside the guard never writes it on")
        #expect(click(opened + Motion.rowClickGuard + 0.01) == .perform(confirm))
    }

    @Test func aDoubleClickNeverConfirms() {
        let confirm = IslandTarget.settings(.confirmApprovalOn(.claude))
        let toggle = IslandTarget.settings(.toggleApproval(.claude))
        for target in [confirm, toggle, IslandTarget.settings(.repairApproval(.codex))] {
            let second = ClickInput(shown: .expanded, target: target, clickCount: 2, sinceOpen: 5)
            #expect(InteractionPolicy.click(second) == .none, "\(target)")
        }
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func offIsSavedBeforeTheEntryChanges(agent: AgentID) {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(agent)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleApproval(agent)))
        #expect(!r.saved(agent))
        #expect(r.fake.calls == [agent, agent])
        #expect(r.fake.savedWhenCalled == [true, false], "off was already saved when the removal started")
        #expect(r.row(agent).status == "Turning off…")
        r.fake.finish(.removed)
        #expect(r.row(agent).status == "Off" && !r.saved(agent))
    }

    @Test func aFailedRemovalAlsoShowsTheFailedRowAndStaysOff() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleApproval(.claude)))
        r.fake.finish(.failed(1, installing: false))
        #expect(!r.saved(.claude))
        #expect(r.row(.claude).status == "Couldn’t update Claude Code’s settings" && !r.row(.claude).switchOn)
    }

    @Test func aDimmedRowStartsNothingWhileAChangeRuns() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleApproval(.claude)))
        r.c.perform(.settings(.toggleApproval(.claude)))
        r.c.perform(.settings(.repairApproval(.claude)))
        #expect(r.fake.calls.count == 2 && !r.saved(.claude), "the row is dimmed, so the clicks do nothing")
        #expect(r.model.confirmingApprovalOn == nil)
        r.fake.finish(.removed)
        #expect(r.fake.calls.count == 2 && r.row(.claude).status == "Off")
    }

    @Test func aHooksClickWhileTheEntryChangesRunsNothingSoTheEntryIsNeverSyncedTwiceAtOnce() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        #expect(r.fake.calls == [.claude])
        let before = r.rig.runs.value
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        #expect(r.rig.runs.value == before && r.fake.calls == [.claude], "no uninstall and no second change")
        r.fake.finish(.installed)
        #expect(r.row(.claude).status == "On")
    }

    @Test func turningHooksOffKeepsTheChoiceAndTheRowSaysNeedsHooks() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        #expect(r.fake.calls == [.claude, .claude])
        r.fake.finish(.removed)
        #expect(!r.saved(.claude), "turning the hooks off turns this agent's switch off with them")
        #expect(r.row(.claude).status == "Needs Claude Code hooks" && !r.row(.claude).switchOn)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func turningAnAgentsHooksBackOnNeverBringsTheSwitchBack(agent: AgentID) {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        let other = LocalApprovalSetting.agents.first { $0 != agent }!
        r.turnOn(agent)
        r.fake.finish(.installed)
        r.turnOn(other)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleHook(agent)))
        r.c.perform(.settings(.confirmHookOff(agent)))
        #expect(!r.saved(agent), "off as soon as the removal starts, so nothing is offered meanwhile")
        #expect(r.saved(other), "the other agent's switch is left alone")
        #expect(!r.model.systemState.localApproval.on.contains(agent))
        #expect(!r.c.localApproval.isOn(agent) && r.c.localApproval.isOn(other))
    }

    @Test func aHooksRemovalLeavesThePhoneSettingAlone() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        r.fake.finish(.removed)
        r.c.perform(.settings(.toggleHook(.claude)))  // hooks on again
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        r.fake.finish(.removed)
        #expect(!r.saved(.claude), "hooks on again does not turn Allow and Deny on")
        #expect(r.row(.claude).status == "Off" && !r.row(.claude).switchOn)
    }

    @Test func aFailedRemovalAfterAHooksChangeWritesTheSwitchOffAndSaysSo() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        r.fake.finish(.failed(1, installing: false))
        #expect(!r.saved(.claude))
        #expect(r.model.systemState.localApproval.failed == [.claude])
    }

    @Test func antigravitysHooksChangeSyncsNothingBecauseItHasNoApprovalEntry() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleHook(.agy)))
        #expect(r.rig.runs.value.last == "agy-install")
        r.rig.completions.value.removeFirst()(0, "")
        #expect(r.model.systemState.running[.agy] == nil, "the install ended")
        #expect(r.fake.calls.isEmpty)
    }

    // MARK: Hooks and approval changes never run on one agent's file together

    @Test func aHooksCommandStartedFromElsewhereWhileAnApprovalChangeRunsStartsNothing() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        let before = r.rig.runs.value
        r.c.runHook(.claude, .installing)  // the right-click menu and the guide's Connect come here
        #expect(r.rig.runs.value == before && r.c.sharedHooks.running[.claude] == nil)
        r.fake.finish(.installed)
        r.c.runHook(.claude, .installing)
        #expect(r.rig.runs.value.last == "install", "once the change ends the command may run")
    }

    @Test func theHookRowWaitsWhileAnApprovalChangeRunsEvenForAChangeThatShowsNothing() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        #expect(r.fake.calls == [.claude])
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing == [.claude])
        #expect(!SystemRows.hookRow(agent: .claude, r.model.systemState).switchEnabled, "dimmed while the entry is checked")
        let before = r.rig.runs.value
        r.c.perform(.settings(.toggleHook(.claude)))
        #expect(r.rig.runs.value == before, "a click on the dimmed row starts no install")
        r.fake.finish(.removed)
        #expect(r.model.systemState.localApproval.syncing.isEmpty)
        #expect(SystemRows.hookRow(agent: .claude, r.model.systemState).switchEnabled)
    }

    @Test func anApprovalClickWhileAHooksCommandRunsDoesNothing() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        #expect(r.rig.runs.value.last == "uninstall")
        r.turnOn(.claude)
        r.c.perform(.settings(.repairApproval(.claude)))
        #expect(r.fake.calls.isEmpty && !r.saved(.claude) && r.model.confirmingApprovalOn == nil)
        #expect(r.row(.claude).status == "Waiting for Claude Code hooks…" && !r.row(.claude).switchEnabled)
    }

    @Test func offWhileAHooksCommandRunsIsSavedAtOnceAndTheEntryFollowsWhenTheCommandEnds() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        #expect(r.rig.runs.value.last == "uninstall")
        let before = r.fake.calls.count

        r.c.perform(.settings(.toggleApproval(.claude)))
        #expect(!r.saved(.claude), "saved off while the hooks command is still running")
        #expect(!r.model.systemState.localApproval.on.contains(.claude))
        #expect(r.fake.calls.count == before, "the entry is not changed beside the hooks command")
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing.isEmpty)

        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        #expect(r.fake.calls.count == before + 1, "one change of the entry once the command is done")
        #expect(r.fake.savedWhenCalled.last == false, "and it reads the switch as saved off")
        r.fake.finish(.removed)
        #expect(!r.saved(.claude) && r.model.systemState.localApproval.failed.isEmpty)
    }

    @Test(arguments: [ApprovalSyncResult.installed, .untrusted, .removed, .skipped, .failed(1, installing: false)])
    func aCompletionThatArrivesAfterOffNeverWritesTheSwitchBackOn(result: ApprovalSyncResult) {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        r.c.perform(.settings(.toggleApproval(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
        r.fake.finish(result)
        #expect(!r.saved(.claude) && !r.model.systemState.localApproval.on.contains(.claude))
        #expect(r.model.systemState.localApproval.untrusted.isEmpty, "an off switch has nothing to repair")
    }

    @Test func aKeyAimedAtADimmedRowDoesNothing() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.turnOn(.claude)
        r.fake.finish(.installed)
        r.c.perform(.settings(.toggleApproval(.claude)))  // the removal is in flight: both of Claude's rows are dimmed
        let keys = r.model.keyRows
        #expect(!keys.contains(.toggleHook(.claude)) && !keys.contains(.toggleApproval(.claude)))
        r.c.handle(.move(1))
        #expect(r.c.ui.hovered != .settings(.toggleHook(.claude)) && r.c.ui.hovered != .settings(.toggleApproval(.claude)))
        r.model.highlight(.toggleHook(.claude))  // a highlight left on the row from before
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(r.model.confirmingHookOff == nil && r.rig.runs.value.allSatisfy { $0 != "uninstall" })
        r.model.highlight(.toggleApproval(.claude))
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(r.model.confirmingApprovalOn == nil && r.fake.calls == [.claude, .claude])
    }

    @Test func aChangeStartedBeforeTheSettingsModelExistedStillDimsTheHookRowSoNothingStrands() {
        let r = ApprovalSwitchRig(claudeEvents: 0)
        defer { r.suite.remove() }
        LocalApprovalSetting.set(true, agent: .claude, in: r.suite.defaults)
        r.c.runHook(.claude, .installing)  // as a menu install or the guide's Connect does
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        #expect(r.fake.calls == [.claude], "the entry change is in flight")
        r.c.wireSettings()  // a model built while it runs
        #expect(r.model.systemState.localApproval.syncing == [.claude])
        r.c.perform(.settings(.open))
        r.c.perform(.settings(.openPage(.hooks)))
        let before = r.rig.runs.value
        r.c.perform(.settings(.toggleHook(.claude)))
        #expect(r.rig.runs.value == before && r.model.systemState.running[.claude] == nil,
                "the dimmed row starts nothing, so no row waits for a command that never ran")
        r.fake.finish(.installed)
        #expect(SystemRows.hookRow(agent: .claude, r.model.systemState).switchEnabled)
    }

    // MARK: The keyboard on the approval switch

    /// Moves the keyboard highlight onto Claude's approval switch: after the three hook rows.
    private func highlightApprovalSwitch(_ r: ApprovalSwitchRig) {
        for _ in 0..<4 { r.c.handle(.move(1)) }
        #expect(r.c.ui.hovered == .settings(.toggleApproval(.claude)))
    }

    @Test func returnOnAKeyHighlightedApprovalSwitchAsksButNeverTurnsItOn() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        highlightApprovalSwitch(r)
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", isRepeat: true)
        #expect(r.model.confirmingApprovalOn == nil, "auto-repeat is ignored")
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(r.model.confirmingApprovalOn == .claude && !r.saved(.claude), "a deliberate press asks")
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", isRepeat: true)
        #expect(r.fake.calls.isEmpty && !r.saved(.claude), "holding Return cannot open and then confirm")
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(!r.saved(.claude) && r.fake.calls.isEmpty, "a second press, however quick, is not a confirm")
        #expect(r.model.confirmingApprovalOn == nil, "it closes the question, as a second click on the switch does")
        for _ in 0..<4 { r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r") }
        #expect(!r.saved(.claude) && r.fake.calls.isEmpty, "no number of presses turns it on")
    }

    @Test func spaceOnAKeyHighlightedApprovalSwitchAsksButNeverTurnsItOn() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        highlightApprovalSwitch(r)
        r.c.key(keyCode: KeyPolicy.space, characters: " ", isRepeat: true)
        #expect(r.model.confirmingApprovalOn == nil)
        r.c.key(keyCode: KeyPolicy.space, characters: " ")
        #expect(r.model.confirmingApprovalOn == .claude && !r.saved(.claude))
        r.c.key(keyCode: KeyPolicy.space, characters: " ", isRepeat: true)
        #expect(r.fake.calls.isEmpty && !r.saved(.claude))
        r.c.key(keyCode: KeyPolicy.space, characters: " ")
        #expect(!r.saved(.claude) && r.fake.calls.isEmpty && r.model.confirmingApprovalOn == nil)
        for _ in 0..<4 { r.c.key(keyCode: KeyPolicy.space, characters: " ") }
        #expect(!r.saved(.claude) && r.fake.calls.isEmpty)
    }

    @Test func aPointerRestingOnAnOffApprovalSwitchWithReturnOrSpaceChangesNothing() {
        for action in [KeyAction.activate, .space] {
            let r = ApprovalSwitchRig()
            defer { r.suite.remove() }
            r.c.ui.hovered = .settings(.toggleApproval(.claude))  // what a resting pointer sets
            r.c.handle(action)
            #expect(r.model.confirmingApprovalOn == nil && r.fake.calls.isEmpty && !r.saved(.claude), "\(action)")
        }
    }

    // MARK: A failed install that was not the switch's

    @Test func aFailedInstallWithTheSwitchOffIsNeitherReportedNorWritten() {
        let r = ApprovalSwitchRig(claudeEvents: 0)
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleHook(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        #expect(r.fake.calls == [.claude])
        r.fake.finish(.failed(1, installing: true))  // the phone wanted the entry; this switch is off
        #expect(r.model.systemState.localApproval.failed.isEmpty, "not this switch's failure to report")
        #expect(r.suite.defaults.object(forKey: "localApproval.claude") == nil, "nothing was written")
        #expect(r.row(.claude).status == "Off" && r.model.systemState.localApproval.syncing.isEmpty)
    }

    @Test func aFailedRemovalIsReportedEvenWithTheSwitchOff() {
        let r = ApprovalSwitchRig()
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleHook(.claude)))
        r.c.perform(.settings(.confirmHookOff(.claude)))
        r.rig.completions.value.removeFirst()(0, "")
        r.rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")  // the hooks are still on
        r.fake.finish(.failed(1, installing: false))
        #expect(r.model.systemState.localApproval.failed == [.claude])
        #expect(r.row(.claude).status == "Couldn’t update Claude Code’s settings")
    }

    // MARK: Layout

    @Test func theSwitchIsATargetOnlyWhileTheAgentsHooksAreOn() async throws {
        let r = ApprovalSwitchRig(hosted: true, claudeEvents: 0, codex: .installed)
        defer { r.suite.remove() }
        try await r.rig.settle { r.rig.rect(.toggleApproval(.codex)) != nil }
        #expect(r.rig.rect(.toggleApproval(.claude)) == nil, "Claude's hooks are off: the switch is dimmed and not a target")
        #expect(r.row(.claude).status == "Needs Claude Code hooks")
        r.c.settingsModel?.updateSystem { $0.hooks[.claude] = .counted(13, of: 13) }
        try await r.rig.settle { r.rig.rect(.toggleApproval(.claude)) != nil }
        #expect(r.rig.rect(.repairApproval(.codex)) == nil)
    }

    @Test func aSwitchTurningOnIsATargetAndOneTurningOffIsNot() async throws {
        let r = ApprovalSwitchRig(hosted: true)
        defer { r.suite.remove() }
        r.turnOn(.claude)
        try #require(r.row(.claude).status == "Turning on…" && r.row(.claude).switchEnabled)
        try await r.rig.settle { r.rig.rect(.toggleApproval(.claude)) != nil }
        r.c.perform(.settings(.toggleApproval(.claude)))
        #expect(r.row(.claude).status == "Turning off…")
        try await r.rig.settle { r.rig.rect(.toggleApproval(.claude)) == nil }
        #expect(r.rig.rect(.toggleApproval(.codex)) != nil, "only that agent")
    }

    @Test func repairIsATargetOnlyForCodexThatHasNotTrustedTheHook() async throws {
        let r = ApprovalSwitchRig(hosted: true)
        defer { r.suite.remove() }
        r.turnOn(.codex)
        r.fake.finish(.untrusted)
        try await r.rig.settle { r.rig.rect(.repairApproval(.codex)) != nil }
        #expect(r.rig.rect(.repairApproval(.claude)) == nil)
    }

    @Test func theQuestionsButtonsAreTargetsAndTheFooterFitsInsideTheIsland() async throws {
        let r = ApprovalSwitchRig(hosted: true)
        defer { r.suite.remove() }
        r.c.perform(.settings(.toggleApproval(.claude)))
        try await r.rig.settle { r.rig.rect(.confirmApprovalOn(.claude)) != nil && r.rig.rect(.cancelApprovalOn) != nil }
        let toggle = try #require(r.rig.rect(.toggleApproval(.codex)))
        let confirm = try #require(r.rig.rect(.confirmApprovalOn(.claude)))
        #expect(confirm.maxY <= toggle.minY, "the question sits above the second row")
        #expect(toggle.maxY <= r.c.ui.notch.height + r.model.pageHeight, "the group ends inside the island")
    }

    // MARK: A dimmed row and a row out of view

    private func targets(_ r: ApprovalSwitchRig, _ matches: (SettingsAction) -> Bool) -> [TargetFrame] {
        r.c.ui.targets.filter { if case .settings(let a) = $0.target { matches(a) } else { false } }
    }

    @Test func theDimmedAgentHasNoTargetAndEachLiveSwitchHasExactlyOne() async throws {
        let r = ApprovalSwitchRig(hosted: true)
        defer { r.suite.remove() }
        try await r.rig.settle { r.rig.rect(.toggleApproval(.codex)) != nil && r.rig.rect(.toggleHook(.codex)) != nil }
        func count(_ action: SettingsAction) -> Int { targets(r) { $0 == action }.count }
        #expect(count(.toggleApproval(.claude)) == 1 && count(.toggleApproval(.codex)) == 1)
        #expect(count(.toggleHook(.claude)) == 1 && count(.toggleHook(.codex)) == 1)
        #expect(targets(r) { if case .toggleApproval = $0 { true } else { false } }.count == 2, "none for Antigravity")
        #expect(targets(r) { if case .repairApproval = $0 { true } else { false } }.isEmpty)
        #expect(targets(r) { if case .confirmApprovalOn = $0 { true } else { false } }.isEmpty)
        #expect(!r.model.keyRows.contains(.toggleApproval(.agy)))
        r.c.perform(.settings(.toggleApproval(.agy)))
        r.c.perform(.settings(.confirmApprovalOn(.agy)))
        r.c.perform(.settings(.repairApproval(.agy)))
        #expect(r.model.confirmingApprovalOn == nil && r.fake.calls.isEmpty && !r.saved(.agy), "no click does anything")
    }

    @Test func aHooksSwitchOutsideTheListRegionIsNotHit() async throws {
        let r = ApprovalSwitchRig(hosted: true)
        defer { r.suite.remove() }
        try await r.rig.settle { r.rig.rect(.toggleApproval(.codex)) != nil && r.c.ui.listRegion?.height == r.model.pageHeight }
        let region = try #require(r.c.ui.listRegion)
        #expect(region.height == r.model.pageHeight, "the list is the whole page")
        let hook = try #require(r.rig.rect(.toggleHook(.claude)))
        let approval = try #require(r.rig.rect(.toggleApproval(.codex)))
        let centre = { (rect: CGRect) in CGPoint(x: rect.midX, y: rect.midY) }
        #expect(region.contains(centre(hook)) && region.contains(centre(approval)), "at rest everything is in view")
        #expect(r.c.hit(centre(approval)) == .settings(.toggleApproval(.codex)))
        // The list scrolled so that the Allow and Deny rows are below its bottom edge.
        r.c.ui.listRegion = CGRect(x: region.minX, y: region.minY, width: region.width, height: approval.minY - region.minY - 1)
        #expect(r.c.hit(centre(approval)) == nil, "a row scrolled out of view is not a target")
        #expect(r.c.hit(centre(hook)) == .settings(.toggleHook(.claude)), "a row still in view is")
        let click = ClickInput(shown: .expanded, target: r.c.hit(centre(approval)), clickCount: 1, sinceOpen: 5)
        #expect(InteractionPolicy.click(click) == .none)
    }

    @Test func aQuestionThatOpensIsTheListsRevealSoItScrollsIntoView() async throws {
        let r = ApprovalSwitchRig(hosted: true)
        defer { r.suite.remove() }
        try await r.rig.settle { r.rig.rect(.toggleApproval(.codex)) != nil }
        r.c.perform(.settings(.toggleApproval(.codex)))
        #expect(r.model.hooksReveal == .confirmApprovalOn(.codex))
        try await r.rig.settle { r.rig.rect(.confirmApprovalOn(.codex)) != nil }
        let confirm = try #require(r.rig.rect(.confirmApprovalOn(.codex)))
        let region = try #require(r.c.ui.listRegion)
        #expect(region.contains(CGPoint(x: confirm.midX, y: confirm.midY)), "the confirm button is a target in view")
    }
}

// MARK: - The phone's side of the entry, through the controller

private final class PairingSecrets: SecretStore {
    var data: Data?
    var failLoad = false
    func load() throws -> Data? {
        if failLoad { throw PairingSecretsError.locked }
        return data
    }
    func save(_ data: Data) throws { self.data = data }
    func delete() throws { data = nil }
}

private enum PairingSecretsError: Error { case locked }

private struct AwayPresence: PresenceSource {
    func isAway(threshold: TimeInterval) -> Bool { false }
}

private struct StillClock: RelayClock {
    var now: Date { Date(timeIntervalSince1970: 0) }
    var uptime: TimeInterval { 0 }
}

private struct SilentTransport: AlertTransport {
    func publish(topic: String, json: [String: Any]) async throws {}
    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
}

/// The controller with a real `PhoneNotifications` over a fake secret store, and the controller's own
/// installer wiring over a runner that records the commands instead of launching anything.
@MainActor @Suite(.serialized) struct SettingsClickGuardPhoneApprovalTests {
    private enum Pairing { case none, unreadable, manual, qr(approval: [String: Bool]) }

    @MainActor private struct Setup {
        let rig: SettingsClickGuardTests.Rig
        let service: PhoneNotifications
        let commands = SettingsClickGuardTests.Box<[[String]]>([])
        var c: IslandController { rig.c }

        init(_ pairing: Pairing) throws {
            _ = TestEnv.support
            let secrets = PairingSecrets()
            let secret = Data(repeating: 0x42, count: 32)
            switch pairing {
            case .none: break
            case .unreadable: secrets.failLoad = true
            case .manual: secrets.data = try StrictJSON.encode(RelayConfig(secret: secret))
            case .qr(let approval):
                var config = RelayConfig(secret: secret, phoneKey: Data(repeating: 0x04, count: 65))
                config.approval = approval
                secrets.data = try StrictJSON.encode(config)
            }
            service = PhoneNotifications(secrets: secrets, presence: AwayPresence(), clock: StillClock(),
                                         makeTransport: { _, _ in SilentTransport() })
            rig = SettingsClickGuardTests.Rig(phoneNotifications: service)
            let commands = commands
            rig.c.approvalHooks = rig.c.makeApprovalHooks(run: { arguments, completion in
                commands.value.append(arguments)
                completion(0, "")
            })
            rig.c.perform(.settings(.open))
            rig.completions.value.removeFirst()(0, "Bellhop hooks: 0/13 events installed")
            rig.c.perform(.settings(.openPage(.hooks)))
        }

        /// Installs Claude's hooks from the page, which ends in the entry being brought in line.
        func installClaudeHooks() {
            c.perform(.settings(.toggleHook(.claude)))
            rig.completions.value.removeFirst()(0, "")
            rig.completions.value.removeFirst()(0, "Bellhop hooks: 13/13 events installed")
        }
    }

    @Test func pairedWithApprovalOnForTheAgentKeepsTheEntryWithTheLocalSwitchOff() throws {
        let setup = try Setup(.qr(approval: ["claude": true]))
        #expect(setup.c.phoneApprovalIsOn(.claude) == true)
        setup.installClaudeHooks()
        #expect(setup.commands.value == [["approve-install", "claude"]])
    }

    @Test(arguments: [("another agent", ["codex": true]), ("off", ["claude": false]), ("never set", [:])])
    func pairedWithApprovalOffForTheAgentRemovesTheEntry(_: String, approval: [String: Bool]) throws {
        let setup = try Setup(.qr(approval: approval))
        #expect(setup.c.phoneApprovalIsOn(.claude) == false)
        setup.installClaudeHooks()
        #expect(setup.commands.value == [["approve-uninstall", "claude"]])
    }

    @Test func unpairedRemovesTheEntry() throws {
        let setup = try Setup(.none)
        #expect(setup.service.state == .unpaired && setup.c.phoneApprovalIsOn(.claude) == false)
        setup.installClaudeHooks()
        #expect(setup.commands.value == [["approve-uninstall", "claude"]])
    }

    @Test func aManualPairingCannotApproveSoItRemovesTheEntry() throws {
        let setup = try Setup(.manual)
        #expect(setup.c.phoneApprovalIsOn(.claude) == false)
        setup.installClaudeHooks()
        #expect(setup.commands.value == [["approve-uninstall", "claude"]])
    }

    @Test func aPairingThatCannotBeReadIsUnknownAndTheEntryIsLeftAlone() throws {
        let setup = try Setup(.unreadable)
        #expect(setup.service.state == .unavailable)
        #expect(setup.c.phoneApprovalIsOn(.claude) == nil)
        setup.installClaudeHooks()
        #expect(setup.commands.value.isEmpty, "nothing is removed on a guess")
        #expect(setup.c.settingsModel?.systemState.localApproval.syncing.isEmpty == true, "the skipped change ended")
        #expect(setup.c.settingsModel?.systemState.localApproval.failed.isEmpty == true)
    }

    @Test func noPhoneServiceMeansNoPhoneApproval() throws {
        let rig = SettingsClickGuardTests.Rig()
        #expect(rig.c.phoneApprovalIsOn(.claude) == false)
    }
}

// MARK: - A saved switch without the hooks, or before their status arrives

/// A hook driver whose status arrives, and whose command ends, only when the test says so.
private final class HeldHookDriver: HookDriving {
    private(set) var state = HookState()
    var onChange: (() -> Void)?
    var onFinish: (() -> Void)?

    func refresh(force: Bool) {}
    func run(_ command: HookCommand, onConfigured: @escaping () -> Void) {}
    func arrive(_ new: HookState) {
        state = new
        onChange?()
    }
    func finish() { onFinish?() }
}

/// The controller with each approval agent's hook status held, the switches on a private defaults
/// suite, and its own installer wiring over a runner that records and holds each command.
@MainActor private struct HeldHooksRig {
    let rig: SettingsClickGuardTests.Rig
    let suite = PrivateDefaults()
    private let drivers: [AgentID: HeldHookDriver]
    let commands = SettingsClickGuardTests.Box<[[String]]>([])
    let completions = SettingsClickGuardTests.Box<[(Int32, String) -> Void]>([])
    var c: IslandController { rig.c }
    var model: SettingsModel { rig.c.settingsModel! }

    init(saved: Set<AgentID>, status: HookState? = nil, phoneNotifications: PhoneNotifications? = nil) {
        rig = SettingsClickGuardTests.Rig(phoneNotifications: phoneNotifications)
        rig.c.localApproval = LocalApprovalControls(defaults: suite.defaults)
        for agent in saved { LocalApprovalSetting.set(true, agent: agent, in: suite.defaults) }
        var drivers: [AgentID: HeldHookDriver] = [:]
        for agent in LocalApprovalSetting.agents {
            let driver = HeldHookDriver()
            drivers[agent] = driver
            rig.c.setHookDriver(driver, for: agent)
        }
        self.drivers = drivers
        let (commands, completions) = (commands, completions)
        rig.c.approvalHooks = rig.c.makeApprovalHooks(run: { arguments, completion in
            commands.value.append(arguments)
            completions.value.append(completion)
        })
        rig.c.perform(.settings(.open))
        if let status { for driver in drivers.values { driver.arrive(status) } }
        rig.c.perform(.settings(.openPage(.hooks)))
    }

    func driver(_ agent: AgentID) -> HeldHookDriver { drivers[agent]! }
    func saved(_ agent: AgentID) -> Bool { LocalApprovalSetting.isOn(agent, in: suite.defaults) }
    func row(_ agent: AgentID) -> HookRowModel { SystemRows.approvalRow(agent: agent, model.systemState) }
    func toggle(_ agent: AgentID) { c.perform(.settings(.toggleApproval(agent))) }

    /// Ends the oldest running change of the hook entry.
    func finishChange(exitCode: Int32 = 0) {
        guard !completions.value.isEmpty else {
            Issue.record("no change to the hook entry is running")
            return
        }
        completions.value.removeFirst()(exitCode, "")
    }

    /// Every route that could turn the switch on.
    func tryToTurnOn(_ agent: AgentID) {
        toggle(agent)
        c.perform(.settings(.confirmApprovalOn(agent)))
        c.perform(.settings(.repairApproval(agent)))
    }
}

@MainActor @Suite(.serialized) struct SettingsClickGuardSavedApprovalTests {
    private static let missing = HookState(condition: .notInstalled)
    private static let installed = HookState(condition: .installed)

    private func needsHooks(_ agent: AgentID, on: Bool) -> HookRowModel {
        HookRowModel(status: "Needs \(SystemRows.name(agent)) hooks", dot: nil, level: .tertiary,
                     switchOn: on, switchEnabled: on, offersRepair: false)
    }

    private func checking(on: Bool) -> HookRowModel {
        HookRowModel(status: "Checking…", dot: nil, level: .tertiary, switchOn: on, switchEnabled: on, offersRepair: false)
    }

    @Test(arguments: LocalApprovalSetting.agents, [false, true])
    func savedOnWithoutTheHooksTurnsOffAndRunsOneRemoval(agent: AgentID, byKey: Bool) {
        let r = HeldHooksRig(saved: [agent], status: Self.missing)
        defer { r.suite.remove() }
        #expect(r.row(agent) == needsHooks(agent, on: true))
        #expect(r.commands.value.isEmpty, "opening the page changes no config")
        if byKey {
            r.model.highlight(.toggleApproval(agent))
            r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        } else {
            r.toggle(agent)
        }
        #expect(!r.saved(agent), "saved at once")
        #expect(r.commands.value == [["approve-uninstall", agent.rawValue]])
        #expect(r.row(agent).status == "Turning off…")
        r.finishChange()
        #expect(r.row(agent) == needsHooks(agent, on: false))
        #expect(!r.model.keyRows.contains(.toggleApproval(agent)))
        r.tryToTurnOn(agent)
        #expect(!r.saved(agent) && r.commands.value.count == 1 && r.model.confirmingApprovalOn == nil)
    }

    @Test(arguments: LocalApprovalSetting.agents, [true, false])
    func savedOffWithoutTheHooksOrTheirStatusIsNotATargetAndNothingTurnsItOn(agent: AgentID, statusArrived: Bool) {
        let r = HeldHooksRig(saved: [], status: statusArrived ? Self.missing : nil)
        defer { r.suite.remove() }
        #expect(r.row(agent) == (statusArrived ? needsHooks(agent, on: false) : checking(on: false)))
        #expect(!r.model.keyRows.contains(.toggleApproval(agent)))
        r.tryToTurnOn(agent)
        r.model.highlight(.toggleApproval(agent))
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(!r.saved(agent) && r.commands.value.isEmpty && r.model.confirmingApprovalOn == nil)
    }

    @Test(arguments: LocalApprovalSetting.agents, [true, false])
    func offBeforeTheStatusArrivesIsSavedAtOnceAndTheEntryFollowsOnce(agent: AgentID, hooksFound: Bool) {
        let r = HeldHooksRig(saved: [agent])
        defer { r.suite.remove() }
        #expect(r.row(agent) == checking(on: true))
        r.toggle(agent)
        #expect(!r.saved(agent))
        #expect(r.commands.value.isEmpty, "the change waits for the status, since a skipped one is not tried again")
        #expect(r.row(agent) == checking(on: false), "not Turning off…")
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing.isEmpty)
        r.tryToTurnOn(agent)

        let other = LocalApprovalSetting.agents.first { $0 != agent }!
        r.driver(other).arrive(Self.installed)
        #expect(r.commands.value.isEmpty, "another agent's status syncs nothing")

        r.driver(agent).arrive(hooksFound ? Self.installed : Self.missing)
        #expect(r.commands.value == [["approve-uninstall", agent.rawValue]])
        #expect(r.row(agent).status != "Turning off…" && !r.saved(agent))
        r.finishChange()
        r.driver(agent).arrive(HookState(condition: .partial))
        #expect(r.commands.value.count == 1, "once")
        #expect(r.model.systemState.localApproval.syncing.isEmpty)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func offBeforeTheStatusArrivesLeavesThePhonesEntryInPlace(agent: AgentID) throws {
        _ = TestEnv.support
        let secrets = PairingSecrets()
        var config = RelayConfig(secret: Data(repeating: 0x42, count: 32), phoneKey: Data(repeating: 0x04, count: 65))
        config.approval = [agent.rawValue: true]
        secrets.data = try StrictJSON.encode(config)
        let phone = PhoneNotifications(secrets: secrets, presence: AwayPresence(), clock: StillClock(),
                                       makeTransport: { _, _ in SilentTransport() })
        let r = HeldHooksRig(saved: [agent], phoneNotifications: phone)
        defer { r.suite.remove() }
        r.toggle(agent)
        #expect(!r.saved(agent) && r.commands.value.isEmpty)
        r.driver(agent).arrive(Self.installed)
        #expect(r.commands.value == [["approve-install", agent.rawValue]], "never removed")
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func aStatusArrivingWithNothingClickedSyncsNothing(agent: AgentID) {
        let r = HeldHooksRig(saved: [agent])
        defer { r.suite.remove() }
        r.driver(agent).arrive(Self.installed)
        #expect(r.commands.value.isEmpty && r.saved(agent))
        #expect(r.row(agent).status == "On")
    }

    @Test(arguments: LocalApprovalSetting.agents,
          [(offFirst: true, statusDuringCommand: true), (true, false), (false, true), (false, false)])
    func aHooksCommandStartedBeforeTheStatusArrivesStillEndsInOneSync(
        agent: AgentID, order: (offFirst: Bool, statusDuringCommand: Bool)
    ) {
        let r = HeldHooksRig(saved: [agent])
        defer { r.suite.remove() }
        if order.offFirst { r.toggle(agent) }
        r.c.runHook(agent, .installing)
        if !order.offFirst {
            #expect(r.row(agent).status == "Waiting for \(SystemRows.name(agent)) hooks…" && r.row(agent).switchEnabled)
            r.toggle(agent)
        }
        #expect(!r.saved(agent) && r.commands.value.isEmpty)
        #expect(r.model.systemState.localApproval.running.isEmpty)
        if order.statusDuringCommand {
            r.driver(agent).arrive(Self.installed)
            #expect(r.commands.value.isEmpty, "the command is still rewriting the file")
            r.driver(agent).finish()
        } else {
            r.driver(agent).finish()
            #expect(r.commands.value.isEmpty, "the status is still unread")
            r.driver(agent).arrive(Self.installed)
        }
        #expect(r.commands.value == [["approve-uninstall", agent.rawValue]])
        r.finishChange()
        #expect(r.commands.value.count == 1 && r.row(agent).status == "Off")
    }

    // MARK: A status that could not be read

    enum Phone: CaseIterable { case on, off, unreadable }

    private func phone(_ setting: Phone, for agent: AgentID) throws -> PhoneNotifications {
        _ = TestEnv.support
        let secrets = PairingSecrets()
        var config = RelayConfig(secret: Data(repeating: 0x42, count: 32), phoneKey: Data(repeating: 0x04, count: 65))
        config.approval = [agent.rawValue: setting == .on]
        secrets.data = try StrictJSON.encode(config)
        secrets.failLoad = setting == .unreadable
        return PhoneNotifications(secrets: secrets, presence: AwayPresence(), clock: StillClock(),
                                  makeTransport: { _, _ in SilentTransport() })
    }

    private func removal(_ agent: AgentID) -> [[String]] { [["approve-uninstall", agent.rawValue]] }

    /// The switch is saved off, the row is not left waiting, and only `commands` ran.
    private func expectSettledOff(_ r: HeldHooksRig, _ agent: AgentID, commands: [[String]]) {
        #expect(!r.saved(agent), "saved at once")
        #expect(r.commands.value == commands)
        if !commands.isEmpty { r.finishChange() }
        #expect(!r.row(agent).switchOn && r.row(agent).status != "Turning off…")
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing.isEmpty)
        #expect(r.commands.value == commands, "nothing follows")
    }

    @Test(arguments: LocalApprovalSetting.agents, Phone.allCases)
    func aStatusThatFailsAfterAnOffClickKeepsAnEntryThePhoneMayNeed(agent: AgentID, setting: Phone) throws {
        let r = HeldHooksRig(saved: [agent], phoneNotifications: try phone(setting, for: agent))
        defer { r.suite.remove() }
        r.toggle(agent)
        r.driver(agent).arrive(HookState(condition: .failed(.read)))
        expectSettledOff(r, agent, commands: setting == .off ? removal(agent) : [])
    }

    @Test(arguments: LocalApprovalSetting.agents, Phone.allCases)
    func offOnAFailedStatusKeepsAnEntryThePhoneMayNeed(agent: AgentID, setting: Phone) throws {
        let r = HeldHooksRig(saved: [agent], status: HookState(condition: .failed(.read)),
                             phoneNotifications: try phone(setting, for: agent))
        defer { r.suite.remove() }
        r.toggle(agent)
        expectSettledOff(r, agent, commands: setting == .off ? removal(agent) : [])
    }

    @Test(arguments: LocalApprovalSetting.agents, [0, 13])
    func aFailedStatusThatKeptItsCountStillSaysWhetherTheHooksAreThere(agent: AgentID, count: Int) throws {
        let r = HeldHooksRig(saved: [agent], status: HookState(condition: .failed(.update), lastCount: count),
                             phoneNotifications: try phone(.on, for: agent))
        defer { r.suite.remove() }
        r.toggle(agent)
        expectSettledOff(r, agent,
                         commands: count == 0 ? removal(agent) : [["approve-install", agent.rawValue]])
    }

    /// Codex says "not installed" for one missing event hook too, with the approval entry still in the file.
    @Test(arguments: LocalApprovalSetting.agents, Phone.allCases)
    func onlyCodexsNotInstalledNeedsTheFileToProveIt(agent: AgentID, setting: Phone) throws {
        let r = HeldHooksRig(saved: [agent], status: Self.missing, phoneNotifications: try phone(setting, for: agent))
        defer { r.suite.remove() }
        r.toggle(agent)
        expectSettledOff(r, agent, commands: agent == .codex && setting != .off ? [] : removal(agent))
    }

    @Test(arguments: Phone.allCases)
    func aCodexFileThatNamesNoHookLosesTheEntryWhateverThePhoneSays(setting: Phone) throws {
        let r = HeldHooksRig(saved: [.codex], status: HookState(condition: .notInstalled, absentFromFile: true),
                             phoneNotifications: try phone(setting, for: .codex))
        defer { r.suite.remove() }
        r.toggle(.codex)
        expectSettledOff(r, .codex, commands: removal(.codex))
    }

    @Test(arguments: LocalApprovalSetting.agents, Phone.allCases)
    func hooksRemovedThroughBellhopStillRemoveTheEntry(agent: AgentID, setting: Phone) throws {
        let r = HeldHooksRig(saved: [agent], status: Self.installed, phoneNotifications: try phone(setting, for: agent))
        defer { r.suite.remove() }
        r.c.runHook(agent, .removing)
        r.driver(agent).arrive(HookState(condition: .notInstalled, absentFromFile: agent == .codex))
        #expect(r.commands.value.isEmpty, "the command is still rewriting the file")
        r.driver(agent).finish()
        expectSettledOff(r, agent, commands: removal(agent))
    }

    /// Through the real Codex driver: its removal proves the file has no hook before the entry is synced.
    @Test func codexsOwnRemovalProvesTheFileBeforeTheEntryFollows() throws {
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-removal-\(UUID().uuidString).json")
        try Data("bellhop-hook".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let r = HeldHooksRig(saved: [.codex], phoneNotifications: try phone(.on, for: .codex))
        defer { r.suite.remove() }
        let fake = FakeHookRunner()
        let codex = CodexHooks(binary: "/fake/bellhop-hook", hooksURL: { file }, runner: fake.runner)
        r.c.setHookDriver(codex, for: .codex)
        codex.refresh()
        fake.answer(0, 0)

        r.c.runHook(.codex, .removing)
        try Data(#"{"hooks":{}}"#.utf8).write(to: file)
        fake.answer(1, 0)
        #expect(fake.calls == [["codex-status"], ["codex-uninstall"]])
        expectSettledOff(r, .codex, commands: removal(.codex))
    }

    @Test(arguments: LocalApprovalSetting.agents, Phone.allCases)
    func aHooksCommandThatEndsFailedChangesNothingWithTheSwitchOn(agent: AgentID, setting: Phone) throws {
        let r = HeldHooksRig(saved: [agent], status: Self.installed, phoneNotifications: try phone(setting, for: agent))
        defer { r.suite.remove() }
        r.c.runHook(agent, .installing)
        r.driver(agent).arrive(HookState(condition: .failed(.update)))
        r.driver(agent).finish()
        #expect(r.commands.value.isEmpty && r.saved(agent))
        #expect(r.row(agent) == needsHooks(agent, on: true))
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing.isEmpty)
    }

    // MARK: A change of the entry that the row does not show

    /// A hooks command that leaves no hooks, known for certain.
    private func leftWithoutHooks(_ agent: AgentID) -> HookState {
        agent == .codex ? HookState(condition: .notInstalled, absentFromFile: true)
            : HookState(condition: .failed(.update), lastCount: 0)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func offDuringASilentChangeIsSavedAtOnceAndTheEntryFollowsOnce(agent: AgentID) {
        let r = HeldHooksRig(saved: [agent], status: Self.installed)
        defer { r.suite.remove() }
        var writes: [Bool] = []
        let controls = r.c.localApproval
        r.c.localApproval = LocalApprovalControls(isOn: controls.isOn, set: { on, agent in
            writes.append(on)
            controls.set(on, agent)
        })
        r.c.runHook(agent, .installing)
        r.driver(agent).arrive(leftWithoutHooks(agent))
        r.driver(agent).finish()
        #expect(r.commands.value == removal(agent))
        #expect(r.model.systemState.localApproval.syncing == [agent] && r.model.systemState.localApproval.running.isEmpty)
        #expect(r.row(agent) == needsHooks(agent, on: true))

        r.toggle(agent)
        #expect(!r.saved(agent) && writes == [false], "the island stops offering with the click")
        #expect(r.commands.value.count == 1, "one change at a time")
        #expect(r.row(agent).status == "Turning off…")
        r.tryToTurnOn(agent)

        r.finishChange()
        #expect(r.commands.value == removal(agent) + removal(agent), "the follow-up")
        #expect(r.row(agent).status == "Turning off…")
        r.tryToTurnOn(agent)

        r.finishChange()
        #expect(r.commands.value.count == 2 && writes == [false] && !r.saved(agent))
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing.isEmpty)
        #expect(r.row(agent) == needsHooks(agent, on: false))
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func turningOnDuringASilentChangeDoesNothing(agent: AgentID) {
        let r = HeldHooksRig(saved: [], status: Self.installed)
        defer { r.suite.remove() }
        r.c.runHook(agent, .installing)
        r.driver(agent).finish()
        #expect(r.model.systemState.localApproval.syncing == [agent] && r.model.systemState.localApproval.running.isEmpty)
        r.tryToTurnOn(agent)
        #expect(!r.saved(agent) && r.commands.value.count == 1)
        r.finishChange()
        #expect(r.commands.value.count == 1 && r.row(agent).status == "Off")
    }

    // MARK: Off while the row says Turning on

    private func install(_ agent: AgentID) -> [[String]] { [["approve-install", agent.rawValue]] }

    private func settledOff() -> HookRowModel {
        HookRowModel(status: "Off", dot: nil, level: .tertiary, switchOn: false, switchEnabled: true, offersRepair: false)
    }

    /// The switch confirmed on, with its install still running.
    private func turningOn(_ agent: AgentID) -> HeldHooksRig {
        let r = HeldHooksRig(saved: [], status: Self.installed)
        r.toggle(agent)
        r.c.perform(.settings(.confirmApprovalOn(agent)))
        #expect(r.row(agent).status == "Turning on…" && r.row(agent).switchOn && r.row(agent).switchEnabled)
        #expect(r.model.keyRows.contains(.toggleApproval(agent)))
        #expect(r.commands.value == install(agent))
        return r
    }

    private func pressReturn(_ r: HeldHooksRig, _ agent: AgentID) {
        r.model.highlight(.toggleApproval(agent))
        r.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
    }

    @Test(arguments: LocalApprovalSetting.agents, [false, true])
    func offWhileTurningOnShowsIsSavedAtOnceAndOneRemovalFollows(agent: AgentID, byKey: Bool) {
        let r = turningOn(agent)
        defer { r.suite.remove() }
        if byKey { pressReturn(r, agent) } else { r.toggle(agent) }
        #expect(!r.saved(agent), "saved at once")
        func expectTurningOff() {
            let row = r.row(agent)
            #expect(row.status == "Turning off…" && !row.switchOn && !row.switchEnabled)
            #expect(!r.model.keyRows.contains(.toggleApproval(agent)))
        }
        expectTurningOff()
        #expect(r.commands.value == install(agent), "one change at a time")
        // A further click, a key and a direct Turn On: none turns it back on or queues anything.
        r.tryToTurnOn(agent)
        pressReturn(r, agent)
        #expect(!r.saved(agent) && r.model.confirmingApprovalOn == nil)
        expectTurningOff()

        r.finishChange()
        #expect(r.commands.value == install(agent) + removal(agent))
        expectTurningOff()
        r.tryToTurnOn(agent)

        r.finishChange()
        #expect(r.commands.value == install(agent) + removal(agent), "exactly one removal")
        #expect(r.row(agent) == settledOff() && !r.saved(agent))
        #expect(r.model.systemState.localApproval.running.isEmpty && r.model.systemState.localApproval.syncing.isEmpty)
    }

    /// Exit 1 is a failed install; Codex's 2 and 4 leave the entry written and untrusted.
    @Test(arguments: [(AgentID.claude, Int32(1)), (.codex, 1), (.codex, 2), (.codex, 4)])
    func anInstallEndingBadlyAfterOffLeavesTheRowPlainlyOff(agent: AgentID, exitCode: Int32) {
        let r = turningOn(agent)
        defer { r.suite.remove() }
        r.toggle(agent)
        r.finishChange(exitCode: exitCode)
        #expect(r.commands.value == install(agent) + removal(agent))
        #expect(r.row(agent).status == "Turning off…" && r.row(agent).dot == nil)
        #expect(r.model.systemState.localApproval.failed.isEmpty && r.model.systemState.localApproval.untrusted.isEmpty)
        r.finishChange()
        #expect(r.row(agent) == settledOff() && !r.saved(agent))
        #expect(r.model.systemState.localApproval.on.isEmpty)
        #expect(r.model.systemState.localApproval.failed.isEmpty && r.model.systemState.localApproval.untrusted.isEmpty)
        #expect(r.commands.value.count == 2)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func offIsTakenWhileTheEntryFollowsAHooksInstall(agent: AgentID) {
        let r = HeldHooksRig(saved: [agent], status: Self.installed)
        defer { r.suite.remove() }
        r.c.runHook(agent, .installing)
        r.driver(agent).finish()
        #expect(r.row(agent).status == "Turning on…" && r.row(agent).switchEnabled)
        r.toggle(agent)
        #expect(!r.saved(agent))
        #expect(r.row(agent).status == "Turning off…" && !r.row(agent).switchEnabled)
        #expect(r.commands.value == install(agent))
        r.finishChange()
        r.finishChange()
        #expect(r.commands.value == install(agent) + removal(agent))
        #expect(r.row(agent) == settledOff() && !r.saved(agent))
    }
}

// MARK: - The configured Phone page scrolls like the Hooks page

@MainActor @Suite(.serialized) struct SettingsClickGuardPhoneListTests {
    @MainActor private struct Setup {
        let rig: SettingsClickGuardTests.Rig
        var c: IslandController { rig.c }
        var model: SettingsModel { rig.c.settingsModel! }

        init() throws {
            _ = TestEnv.support
            let secrets = PairingSecrets()
            secrets.data = try StrictJSON.encode(RelayConfig(secret: Data(repeating: 0x42, count: 32)))
            let service = PhoneNotifications(secrets: secrets, presence: AwayPresence(), clock: StillClock(),
                                             makeTransport: { _, _ in SilentTransport() })
            rig = SettingsClickGuardTests.Rig(hosted: true, phoneNotifications: service)
            let clock = clock
            rig.c.uptime = { clock.value }
            rig.c.perform(.settings(.open))
            rig.c.perform(.settings(.openPage(.phone)))
        }

        let clock = SettingsClickGuardTests.Box<TimeInterval>(1000)

        /// A test alert that was sent and came back, with no click or key at the moment it arrived.
        func resultArrives(_ result: Result<Void, PhoneNotifications.Failure> = .success(())) async {
            let attempt = model.phone.beginTest()
            await model.phone.finishPairingTest(attempt, delivery: Task { result })
        }

        func click(_ target: IslandTarget, at timestamp: TimeInterval) -> ClickAction {
            InteractionPolicy.click(ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 5,
                                               sinceSettingsChange: c.settingsChangeSince(timestamp, for: target)))
        }

        func ready() async throws {
            try await rig.settle {
                rig.rect(.phone(.askDisconnect)) != nil && c.ui.listRegion?.height == model.pageHeight
            }
        }
    }

    @Test func aPhoneControlOutsideTheListRegionIsNotHit() async throws {
        let s = try Setup()
        try await s.ready()
        let region = try #require(s.c.ui.listRegion)
        #expect(region.height == SettingsLayout.full, "the list is the whole clamped page")
        let pause = try #require(s.rig.rect(.phone(.togglePaused)))
        let disconnect = try #require(s.rig.rect(.phone(.askDisconnect)))
        let centre = { (rect: CGRect) in CGPoint(x: rect.midX, y: rect.midY) }
        #expect(s.c.hit(centre(disconnect)) == .settings(.phone(.askDisconnect)))
        // The list scrolled so that Disconnect is below its bottom edge.
        s.c.ui.listRegion = CGRect(x: region.minX, y: region.minY, width: region.width,
                                   height: disconnect.minY - region.minY - 1)
        #expect(s.c.hit(centre(disconnect)) == nil, "a row scrolled out of view is not a target")
        #expect(s.c.hit(centre(pause)) == .settings(.phone(.togglePaused)), "a row still in view is")
        let click = ClickInput(shown: .expanded, target: s.c.hit(centre(disconnect)), clickCount: 1, sinceOpen: 5)
        #expect(InteractionPolicy.click(click) == .none)
    }

    @Test func everyControlTheListDrawsIsARowOfTheList() async throws {
        let s = try Setup()
        try await s.ready()
        let phone = s.c.ui.targets.compactMap { frame -> (PhoneSettingsAction, TargetFrame)? in
            if case .settings(.phone(let action)) = frame.target { (action, frame) } else { nil }
        }
        #expect(phone.count >= 8, "the page's rows registered")
        for (action, frame) in phone {
            #expect(action.inList, "\(action) is drawn in the scrolling list")
            #expect(frame.scrollRegion == .subMode, "\(action) clips to the list's viewport")
        }
    }

    @Test func theControlsOfPagesThatDoNotScrollAreNotListRows() {
        for action: PhoneSettingsAction in [.setup, .restart, .manual, .copyTopic, .confirmPairing, .cancelPairing,
                                            .reload, .toggleMoment(.claude, .finished)] {
            #expect(!action.inList, "\(action)")
        }
    }

    @Test(arguments: [Result<Void, PhoneNotifications.Failure>.success(()), .failure(.deliveryFailed)])
    func aClickRightAfterTheListScrollsToATestResultIsDropped(result: Result<Void, PhoneNotifications.Failure>) async throws {
        let s = try Setup()
        try await s.ready()
        s.clock.value += Motion.rowClickGuard * 4  // the page itself is old enough, only the scroll is new
        let rows: [PhoneSettingsAction] = [.togglePaused, .toggleExternalAlerts, .sendTest, .subscription, .askDisconnect]
        for action in rows {
            let target = IslandTarget.settings(.phone(action))
            #expect(s.click(target, at: s.clock.value) == .perform(target), "\(action) before any result")
        }

        await s.resultArrives(result)
        #expect(s.model.phoneReveal == .phone(.askDisconnect), "the list scrolls by itself")
        for action in rows {
            let target = IslandTarget.settings(.phone(action))
            #expect(s.click(target, at: s.clock.value) == .none, "\(action) is aimed at what was there before")
            #expect(s.click(target, at: s.clock.value + Motion.rowClickGuard / 2) == .none)
            #expect(s.click(target, at: s.clock.value + Motion.rowClickGuard + 0.01) == .perform(target),
                    "\(action) after the guard")
        }
    }

    @Test func aClickRightAfterTheQuestionClosesOverAResultIsDroppedAndThenPerforms() async throws {
        let s = try Setup()
        try await s.ready()
        s.clock.value += Motion.rowClickGuard * 4
        s.c.perform(.settings(.phone(.askDisconnect)))
        s.clock.value += Motion.rowClickGuard * 4  // the question's own guard is over
        await s.resultArrives()
        let row = IslandTarget.settings(.phone(.togglePaused))
        #expect(s.click(row, at: s.clock.value) == .perform(row), "the open question moved nothing")

        s.c.perform(.settings(.phone(.cancelDisconnect)))
        #expect(s.model.phoneReveal == .phone(.askDisconnect), "closing the question scrolls to the result")
        #expect(s.click(row, at: s.clock.value) == .none, "aimed at what was there before the scroll")
        #expect(s.click(row, at: s.clock.value + Motion.rowClickGuard + 0.01) == .perform(row))
    }

    @Test func aClickAfterTheQuestionClosesWithNoResultIsNotHeld() async throws {
        let s = try Setup()
        try await s.ready()
        s.clock.value += Motion.rowClickGuard * 4
        s.c.perform(.settings(.phone(.askDisconnect)))
        s.c.perform(.settings(.phone(.cancelDisconnect)))
        s.clock.value += Motion.rowClickGuard * 4
        let row = IslandTarget.settings(.phone(.togglePaused))
        #expect(s.click(row, at: s.clock.value) == .perform(row))
    }

    @Test func theScrollGuardIsScopedToTheListsRowsAndNotOtherPages() async throws {
        let s = try Setup()
        try await s.ready()
        s.clock.value += Motion.rowClickGuard * 4
        await s.resultArrives()
        for target in [IslandTarget.settings(.quit), .settings(.openPage(.about)), .settings(.phone(.confirmPairing)),
                       .settings(.phone(.setup)), .jump("a"), .open] {
            let age = try #require(s.c.settingsChangeSince(s.clock.value, for: target))
            #expect(age > Motion.rowClickGuard, "\(target) is not held for the list's scroll")
        }
    }

    @Test func aKeyMoveOrAPointerClickDoesNotStartTheScrollGuard() async throws {
        let s = try Setup()
        try await s.ready()
        s.clock.value += Motion.rowClickGuard * 4
        let target = IslandTarget.settings(.phone(.togglePaused))
        s.c.handle(.move(1))
        s.model.highlight(.phone(.toggleAway))
        #expect(try #require(s.c.settingsChangeSince(s.clock.value, for: target)) > Motion.rowClickGuard)
        s.c.perform(.settings(.phone(.askDisconnect)))
        s.c.perform(.settings(.phone(.cancelDisconnect)))
        #expect(try #require(s.c.settingsChangeSince(s.clock.value, for: target)) > Motion.rowClickGuard,
                "a question opening and closing has its own guard, on its own button")
    }

    @Test func aKeyMoveWhileATestSendsLeavesTheListAndItsGuardAlone() async throws {
        let s = try Setup()
        try await s.ready()
        s.clock.value += Motion.rowClickGuard * 4
        let target = IslandTarget.settings(.phone(.togglePaused))
        let attempt = s.model.phone.beginTest()
        s.model.highlight(.phone(.toggleAway))
        await s.model.phone.finishPairingTest(attempt, delivery: Task { .success(()) })
        #expect(s.model.phoneReveal == .phone(.toggleAway), "the focused row stays in view")
        #expect(try #require(s.c.settingsChangeSince(s.clock.value, for: target)) > Motion.rowClickGuard)
    }

    @Test func aKeyMoveToARowBelowTheFoldRevealsIt() async throws {
        let s = try Setup()
        try await s.ready()
        let rows = s.model.keyRows
        #expect(rows.last == .phone(.askDisconnect))
        for _ in rows { s.c.handle(.move(1)) }
        #expect(s.model.keyFocus == .phone(.askDisconnect))
        #expect(s.model.phoneReveal == .phone(.askDisconnect), "the list scrolls to the last row")
    }

    @Test func theDisconnectQuestionIsTheListsRevealSoItScrollsIntoView() async throws {
        let s = try Setup()
        try await s.ready()
        s.c.perform(.settings(.phone(.askDisconnect)))
        #expect(s.model.phone.confirmingDisconnect)
        #expect(s.model.phoneReveal == .phone(.confirmDisconnect))
        try await s.rig.settle { s.rig.rect(.phone(.confirmDisconnect)) != nil }
        let confirm = try #require(s.rig.rect(.phone(.confirmDisconnect)))
        let region = try #require(s.c.ui.listRegion)
        #expect(region.contains(CGPoint(x: confirm.midX, y: confirm.midY)), "the confirm button is a target in view")
    }
}

// MARK: - The Sounds sections scroll under the two master rows

@MainActor @Suite(.serialized) struct SettingsClickGuardSoundsTests {
    @MainActor private struct Setup {
        let rig = SettingsClickGuardTests.Rig(hosted: true)
        var c: IslandController { rig.c }
        var model: SettingsModel { rig.c.settingsModel! }
        static let masterRows = SettingsMetrics.pageInset + 2 * SettingsMetrics.playRowHeight

        init() {
            rig.c.perform(.settings(.open))
            rig.c.perform(.settings(.openPage(.sounds)))
        }

        func ready() async throws {
            // The page settles when the transition into it has finished and the list fills what the master rows leave.
            try await rig.settle {
                rig.rect(.editSlot(SoundSlot(bucket: "claude", moment: .attention))) != nil
                    && c.ui.listRegion?.height == SettingsLayout.full - Setup.masterRows
            }
        }

        func edit(_ bucket: String, _ moment: SoundMoment) -> SettingsAction {
            .editSlot(SoundSlot(bucket: bucket, moment: moment))
        }
    }

    private func centre(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    @Test func aSlotRowOutsideTheListRegionIsNotHit() async throws {
        let s = Setup()
        try await s.ready()
        let region = try #require(s.c.ui.listRegion)
        #expect(region.height == SettingsLayout.full - Setup.masterRows, "the list is what is left under the two master rows")
        let toggle = try #require(s.rig.rect(.toggleEnabled))
        #expect(toggle.maxY <= region.minY, "Play sounds sits above the list")
        #expect(s.c.hit(centre(toggle)) == .settings(.toggleEnabled), "and is still a target")

        let claude = try #require(s.rig.rect(s.edit("claude", .attention)))
        let antigravity = try #require(s.rig.rect(s.edit("agy", .error)))
        let other = try #require(s.rig.rect(s.edit("other", .error)))
        #expect(region.contains(centre(claude)) && region.contains(centre(antigravity)), "three sections show at rest")
        #expect(!region.contains(centre(other)), "Other agents is below the fold")
        #expect(s.c.hit(centre(claude)) == .settings(s.edit("claude", .attention)))
        #expect(s.c.hit(centre(other)) == nil, "a slot scrolled out of view is not a target")
        let click = ClickInput(shown: .expanded, target: s.c.hit(centre(other)), clickCount: 1, sinceOpen: 5)
        #expect(InteractionPolicy.click(click) == .none)

        // The list scrolled so that Antigravity's rows are below its bottom edge.
        let cut = try #require(s.rig.rect(s.edit("agy", .attention)))
        s.c.ui.listRegion = CGRect(x: region.minX, y: region.minY, width: region.width, height: cut.minY - region.minY - 1)
        #expect(s.c.hit(centre(cut)) == nil)
        #expect(s.c.hit(centre(claude)) == .settings(s.edit("claude", .attention)), "a row still in view is")
    }

    @Test func thePlayColumnOfASlotScrolledOutOfViewIsNotHitEither() async throws {
        let s = Setup()
        try await s.ready()
        let region = try #require(s.c.ui.listRegion)
        let slot = SoundSlot(bucket: "other", moment: .error)
        let play = try #require(s.rig.rect(.playSlot(slot)))
        #expect(!region.contains(centre(play)))
        #expect(s.c.hit(centre(play)) == nil)
        let visible = try #require(s.rig.rect(.playSlot(SoundSlot(bucket: "codex", moment: .finished))))
        #expect(s.c.hit(centre(visible)) == .settings(.playSlot(SoundSlot(bucket: "codex", moment: .finished))))
    }

    @Test func everySlotControlTheListDrawsIsARowOfTheList() async throws {
        let s = Setup()
        try await s.ready()
        let slots = s.c.ui.targets.compactMap { frame -> (SettingsAction, TargetFrame)? in
            switch frame.target {
            case .settings(let action):
                switch action {
                case .editSlot, .playSlot: (action, frame)
                default: nil
                }
            default: nil
            }
        }
        #expect(slots.filter { if case .editSlot = $0.0 { true } else { false } }.count == 4 * SoundMoment.allCases.count,
                "a row for every moment of every section, below the fold included")
        for (action, frame) in slots {
            #expect(action.inList, "\(action)")
            #expect(frame.scrollRegion == .subMode, "\(action) clips to the list's viewport")
        }
        let toggle = try #require(s.c.ui.targets.first { $0.target == .settings(.toggleEnabled) })
        #expect(toggle.scrollRegion == nil, "the master switch is not part of the list")
    }

    @Test func aKeyMoveToTheLastSlotRevealsIt() async throws {
        let s = Setup()
        try await s.ready()
        let rows = s.model.keyRows
        let last = SettingsAction.editSlot(SoundSlot(bucket: "other", moment: .error))
        #expect(rows.last == last)
        for _ in rows { s.c.handle(.move(1)) }
        #expect(s.model.keyFocus == last)
        #expect(s.model.reveal == last, "the list scrolls to the end")
        #expect(s.model.slotKeyRows.last == last && s.model.slotKeyRows.first == s.edit("claude", .attention))
    }
}

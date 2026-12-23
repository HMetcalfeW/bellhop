import AppKit
import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// How the app handles Antigravity: the controller turns the hook binary's `agy-status`,
// `agy-install` and `agy-uninstall` answers into the shared hook state that Settings → Hooks reads.
// The hook binary is a fake that answers when the test says so; nothing reads or writes ~/.gemini.

private final class LaunchStatusItem: StatusItemPresenting {
    var anchorFrame: CGRect?
    func update(_ content: StatusItemContent) {}
    func setHighlighted(_ on: Bool) {}
    func popUp(_ menu: NSMenu) {}
    func remove() {}
}

@MainActor @Suite(.serialized) struct AgyAppTests {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    struct Rig {
        let c: IslandController
        /// Every `bellhop-hook` command asked of the runner, in order.
        let runs = Box<[String]>([])
        private let pending = Box<[(String, (Int32, String) -> Void)]>([])

        init(startExpanded: Bool = true) {
            _ = TestEnv.support
            let codex = CodexHooks(binary: "/x/bellhop-hook",
                                   hooksURL: { TestEnv.temporaryDirectory.appendingPathComponent("bellhop-none-\(UUID().uuidString).json") },
                                   runner: { _, _, completion in completion(1, "") })
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: codex,
                                     taskUsage: tempTaskUsage())
            self.c = c
            let (runs, pending) = (runs, pending)
            c.runHooks = { command, completion in
                runs.value.append(command)
                pending.value.append((command, completion))
            }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            c.openExternal = { _ in }
            c.scheduleClose = { _, _ in }
            if startExpanded { c.set(.expanded, opener: .click) }
            c.wireSettings()
        }

        var hooks: SharedHooks { c.sharedHooks }
        var agy: HookState { c.sharedHooks.states[.agy] ?? HookState() }
        var settings: SystemSettingsState { c.settingsModel!.systemState }

        func count(_ command: String) -> Int { runs.value.filter { $0 == command }.count }

        /// Answers the oldest pending run of `command`.
        func answer(_ command: String, code: Int32 = 0) {
            guard let index = pending.value.firstIndex(where: { $0.0 == command }) else {
                Issue.record("no pending \(command)")
                return
            }
            pending.value.remove(at: index).1(code, "")
        }
    }

    // MARK: Reading the status

    @Test func openingSettingsAsksForAgyStatusBesideClaudes() {
        let rig = Rig()
        rig.c.runSettingsEffect(.refreshHookStatus)
        #expect(rig.runs.value.sorted() == ["agy-status", "status"])
        #expect(rig.agy == .unknown)
    }

    /// The real `show()` on a display without a notch, so the panel is never ordered on screen
    /// and the menu bar item is a fake. Setup reads its stores through fakes, never the real homes.
    private func launchedRig() throws -> Rig {
        let rig = Rig(startExpanded: false)
        let c = rig.c
        c.layoutScreens = { [weak c] in
            // show() builds the panel before the first layout. Record ordering without showing it.
            c?.islandPanel?.ordersFront = false
            return [DisplayGeometryTests.plainLaptop]
        }
        c.makeStatusItem = { _ in LaunchStatusItem() }
        c.hookPresence = { HookPresence() }
        c.detectAgents = { [] }
        c.setupStore = SetupStore(load: { true }, save: { _ in })
        c.codexHooksPath = { SetupInputs.defaultCodexPath }
        rig.runs.value = []
        try #require(c.ui.mode == .collapsed, "an expanded fixture would order the panel to the front during launch")
        c.show()
        let panel = try #require(c.islandPanel)
        #expect(c.ui.mode == .collapsed)
        #expect(panel.lastOrdering != .front)
        #expect(!panel.isVisible)
        return rig
    }

    @Test func launchingReadsAgyStatusBeforeSettingsIsEverOpened() throws {
        let rig = try launchedRig()
        #expect(rig.count("agy-status") == 1)
        #expect(rig.count("status") == 1)
        #expect(rig.agy == .unknown)
        rig.answer("agy-status", code: 0)
        #expect(rig.agy == .installed, "the root Hooks row has its value with no Settings visit")
    }

    /// The first-run guide the controller shows while no Claude or Codex hook is present, with the
    /// Antigravity state it holds after each answer to `agy-status`.
    @Test func installedAntigravityDoesNotConnectTheGuide() throws {
        let rig = try launchedRig()
        rig.answer("agy-status", code: 1)
        #expect(rig.agy == .notInstalled)
        let baseline = try #require(rig.c.ui.setup, "no Claude or Codex hook, so the guide is up")
        #expect(baseline.state == .notConnected)

        for (code, expected) in [(Int32(0), HookState.installed), (2, .partial), (5, .readFailed)] {
            rig.c.runSettingsEffect(.refreshHookStatus)
            rig.answer("agy-status", code: code)
            #expect(rig.agy == expected)
            #expect(rig.c.ui.setup == baseline, "Antigravity \(expected) must not connect or change the guide")
        }
    }

    @Test func launchingStartsNoInstallOrRemoval() throws {
        let rig = try launchedRig()
        #expect(!rig.runs.value.contains { $0 == "agy-install" || $0 == "agy-uninstall" })
        #expect(rig.hooks.running.isEmpty)
    }

    @Test(arguments: [(Int32(0), HookState.installed), (1, .notInstalled), (2, .partial), (5, .readFailed), (127, .readFailed)])
    func eachExitCodeReachesTheSharedStateAndTheSettingsModel(_ code: Int32, _ expected: HookState) {
        let rig = Rig()
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.answer("agy-status", code: code)
        #expect(rig.agy == expected)
        #expect(rig.settings.hook(.agy) == expected)
    }

    @Test func onlyTheLatestStatusAnswerCounts() {
        let rig = Rig()
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.answer("agy-status", code: 0)  // the older request answers first, and is ignored
        #expect(rig.agy == .unknown)
        rig.answer("agy-status", code: 1)
        #expect(rig.agy == .notInstalled)
    }

    // MARK: Install and uninstall

    @Test func turningOnRunsAgyInstallThenReadsTheStatusBeforeItEnds() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        #expect(rig.runs.value == ["agy-install"])
        #expect(rig.hooks.running[.agy] == .installing)
        #expect(rig.settings.running[.agy] == .installing)

        rig.answer("agy-install", code: 0)
        #expect(rig.count("agy-status") == 1)
        #expect(rig.hooks.running[.agy] == .installing, "the row says Installing until the status is read")

        rig.answer("agy-status", code: 0)
        #expect(rig.agy == .installed)
        #expect(rig.hooks.running[.agy] == nil)
        #expect(rig.settings.hook(.agy) == .installed && rig.settings.running[.agy] == nil)
    }

    @Test func reopeningSettingsBeforeTheStatusAnswersStillEndsTheCommand() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 0)
        rig.c.runSettingsEffect(.refreshHookStatus)  // asked after the install, so it supersedes the first read
        #expect(rig.count("agy-status") == 2)

        rig.answer("agy-status", code: 0)  // the superseded read: its answer is dropped
        #expect(rig.agy == .unknown)
        rig.answer("agy-status", code: 0)
        #expect(rig.agy == .installed)
        #expect(rig.hooks.running[.agy] == nil, "the row leaves Installing even though the read that ends it was superseded")
        #expect(rig.settings.running[.agy] == nil)

        rig.c.runHook(.agy, .removing)
        #expect(rig.runs.value.last == "agy-uninstall", "a new command is accepted afterwards")
    }

    @Test func aPlainRefreshAfterTheCommandEndedDoesNotEndTheNextOne() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 0)
        rig.answer("agy-status", code: 0)
        rig.c.runHook(.agy, .removing)
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.answer("agy-status", code: 0)
        #expect(rig.hooks.running[.agy] == .removing, "only the read that follows a finished command ends the row")
    }

    @Test func turningOffRunsAgyUninstall() {
        let rig = Rig()
        rig.c.runHook(.agy, .removing)
        #expect(rig.runs.value == ["agy-uninstall"])
        rig.answer("agy-uninstall", code: 0)
        rig.answer("agy-status", code: 1)
        #expect(rig.agy == .notInstalled)
        #expect(rig.hooks.running[.agy] == nil)
    }

    @Test func aFailedInstallIsAnErrorAndReadsNoStatus() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 5)
        #expect(rig.agy == .readFailed)
        #expect(rig.hooks.running[.agy] == nil)
        #expect(rig.count("agy-status") == 0)
        #expect(SystemRows.hookRow(agent: .agy, rig.settings).status == "Couldn’t read hooks.json")
    }

    @Test func aTakenNameIsItsOwnErrorWithNoRepairAndReadsNoStatus() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 6)
        #expect(rig.agy == .nameTaken)
        #expect(rig.settings.hook(.agy) == .nameTaken)
        #expect(rig.hooks.running[.agy] == nil)
        #expect(rig.count("agy-status") == 0)
        let row = SystemRows.hookRow(agent: .agy, rig.settings)
        #expect(row.status == "Another hook is already named bellhop")
        #expect(!row.offersRepair && !row.switchOn)
    }

    @Test func aTakenNameDropsAStatusThatWasStillOnItsWay() {
        let rig = Rig()
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 6)
        rig.answer("agy-status", code: 1)
        #expect(rig.agy == .nameTaken)
    }

    @Test func aFailedUninstallIsAnError() {
        let rig = Rig()
        rig.c.runHook(.agy, .removing)
        rig.answer("agy-uninstall", code: 5)
        #expect(rig.agy == .readFailed)
        #expect(rig.hooks.running[.agy] == nil)
    }

    @Test func aFailedInstallDropsAStatusThatWasStillOnItsWay() {
        let rig = Rig()
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 5)
        rig.answer("agy-status", code: 1)  // asked before the install; it must not hide the failure
        #expect(rig.agy == .readFailed)
    }

    @Test func aSecondCommandWhileOneRunsStartsNothing() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        rig.c.runHook(.agy, .removing)
        #expect(rig.runs.value == ["agy-install"])
        #expect(rig.hooks.running[.agy] == .installing)
    }

    @Test func anAntigravityCommandLeavesClaudeAndCodexAlone() {
        let rig = Rig()
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 0)
        rig.answer("agy-status", code: 0)
        #expect(!rig.runs.value.contains("install") && !rig.runs.value.contains("uninstall"))
        #expect(rig.hooks.running.isEmpty)
        #expect(rig.hooks.states[.claude] == .unknown && rig.hooks.states[.codex] != .installed)
    }

    @Test func aFreshInstallForgetsTheEventsTheOldOneSent() {
        let rig = Rig()
        var event = envelope("SessionStart", session: "a1")
        event["agent"] = "agy"
        rig.c.store.ingest(event)
        #expect(rig.c.store.liveHookAgents.contains(.agy))
        rig.c.runHook(.agy, .installing)
        rig.answer("agy-install", code: 0)
        #expect(!rig.c.store.liveHookAgents.contains(.agy), "the row waits for the first event again")
    }

    // MARK: Settings

    @Test func theHooksPageListsAntigravityLastAndTheKeyboardReachesIt() {
        let rig = Rig()
        #expect(AgentID.shipped == [.claude, .codex, .agy])
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.hooks)))
        #expect(rig.c.settingsModel?.keyRows == [.toggleHook(.claude), .toggleHook(.codex), .toggleHook(.agy)])
    }

    @Test func theSettingsModelStartsWithTheSharedStateItAlreadyHas() {
        let rig = Rig()
        rig.c.runSettingsEffect(.refreshHookStatus)
        rig.answer("agy-status", code: 2)
        #expect(rig.agy == .partial)
        rig.c.wireSettings()  // a model made after the state was read starts from it
        #expect(rig.settings.hook(.agy) == .partial)
    }

    // MARK: Logging

    @Test func theStatusReadsAnswersAreNotLoggedAsFailuresButUnexpectedCodesAre() {
        for code: Int32 in [0, 1, 2] { #expect(!Hooks.logsFailure("agy-status", code: code), "\(code)") }
        for code: Int32 in [5, 127, 134] { #expect(Hooks.logsFailure("agy-status", code: code), "\(code)") }
        #expect(!Hooks.logsFailure("status", code: 1))
        #expect(!Hooks.logsFailure("agy-install", code: 0))
        #expect(Hooks.logsFailure("agy-install", code: 5))
        #expect(Hooks.logsFailure("agy-install", code: 6))
        #expect(Hooks.logsFailure("install", code: 1))
    }
}

// MARK: - Nothing else changes for the first-run guide, the sounds or the island

@Suite struct AgyGuideAndIslandTests {
    @Test func theGuideOffersClaudeAndCodexInEveryDemoAndNeverAntigravity() {
        #expect(SetupGuide.guided == [.claude, .codex])
        for demo in SetupDemo.allCases {
            let guide = SetupGuide(demo.inputs)
            #expect(guide.rows.map(\.agent) == [.claude, .codex], "\(demo)")
            #expect(guide.height == SetupLayout.height(rows: 2 + (guide.login == nil ? 0 : 1)), "\(demo)")
        }
    }

    @Test func anAntigravityCommandDoesNotMakeTheGuideConnecting() {
        var inputs = SetupDemo.notConnected.inputs
        inputs.running = [.agy: .installing]
        #expect(SetupGuide(inputs).state == .notConnected)
        inputs.running = [.agy: .installing, .claude: .installing]
        #expect(SetupGuide(inputs).state == .connecting)
    }

    @Test func anAntigravityRowIsNamedAndDrawnLikeAnyHarness() {
        var session = AgentSession(id: "a1", at: Date(timeIntervalSince1970: 1))
        session.agent = "agy"
        #expect(session.harnessLabel == "Antigravity CLI")
        #expect(Harness.label(agent: "agy", origin: .unknown) == "Antigravity CLI")
        #expect(AgentIcon.fallbackSymbol(agent: "agy") == "atom")
        #expect(AgentIcon.fallbackSymbol(agent: "claude") == "asterisk")
        #expect(AgentIcon.fallbackSymbol(agent: "future") == "terminal")
    }

    @Test func antigravitySoundsHaveTheirOwnBucketAndStartFromOtherAgents() {
        #expect(SoundAgent.bucket("agy") == "agy")
        #expect(SoundAgent.buckets() == ["claude", "codex", "agy", "other"])
        #expect(SoundDefaults.choice(bucket: "agy", moment: .finished) == SoundDefaults.choice(bucket: "other", moment: .finished))
    }

    @Test func antigravityAlertsStartOffAndItHasNoLaunchResumeOrApprovals() {
        #expect(PhoneSettingsModel().alertRows.filter(\.isAvailable).map(\.id.rawValue) == ["claude", "codex", "agy"])
        #expect(!RelayConfig.alertsOnUnlessSaved.contains("agy"))
        for moment in SoundMoment.allCases {
            #expect(!RelayConfig.alertEnabled([:], bucket: "agy", moment: moment.rawValue), "\(moment)")
        }
        #expect(TaskHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(AgentHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(DecisionWire.timing(for: .agy) == nil)
        for feature in [AgentDescriptor.Feature.phoneApprovals, .launch, .resume, .harnessSettings] {
            #expect(!AgentID.agy.support(feature).isAvailable, "\(feature)")
        }
    }
}

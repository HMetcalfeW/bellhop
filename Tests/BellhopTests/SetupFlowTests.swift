import AppKit
import BellhopSupport
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// The controller's first-run flow: the launch rule, Connect through the shared hook state, the first
// session, the links and the keyboard. Every controller gets the setup seams and the stubbed hook
// runner, so no test reads or writes a real ~/.claude, ~/.codex or UserDefaults.standard.

@MainActor
private final class Rig {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    let c: IslandController
    let presence: Box<HookPresence>
    let stored: Box<Bool?>
    let found = Box<Set<AgentID>>([.claude, .codex])
    /// Every `bellhop-hook` command asked of the runner, in order, and the answers still owed.
    let runs = Box<[String]>([])
    private let pending = Box<[(String, (Int32, String) -> Void)]>([])
    let codexRuns = Box<[String]>([])
    private let codexPending = Box<[(String, (Int32, String) -> Void)]>([])
    let opened = Box<[URL]>([])
    /// The login item: what the system holds, every change asked of it, and whether the next one fails.
    let loginOn = Box(false)
    let loginCalls = Box<[Bool]>([])
    let loginFails = Box(false)
    /// The system accepts the request but wants approval, so the item stays off.
    let loginNeedsApproval = Box(false)
    let loginOffered: Box<Bool>
    private let claudeAtStart: (Int32, String)
    private let codexFile: URL
    let saves = Box<[Bool]>([])
    let clock = Box<TimeInterval>(1_000)

    var ui: IslandUI { c.ui }
    var panel: IslandPanel { c.islandPanel! }

    /// `startStatus` is what `bellhop-hook status` answers at launch: by default 13 of 13 when the
    /// presence says Claude has the hook, none otherwise. A presence with no matching status is a stale entry.
    init(stored: Bool? = nil, presence: HookPresence = HookPresence(), history: [HistoryEntry] = [],
         restoredSession: Bool = false, startStatus: Int? = nil, loginOffered: Bool = false, loginOn: Bool = false,
         phoneNotifications: PhoneNotifications? = nil) {
        _ = TestEnv.support
        let status = startStatus ?? (presence.claude ? 13 : 0)
        claudeAtStart = (status == 13 ? 0 : 1, Rig.status(status))
        self.loginOffered = Box(loginOffered)
        self.loginOn.value = loginOn
        let codexFile = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-codex-\(UUID().uuidString).json")
        if presence.codex { try? "bellhop-hook".write(to: codexFile, atomically: true, encoding: .utf8) }
        self.codexFile = codexFile
        let codexRuns = codexRuns, codexPending = codexPending
        let codex = CodexHooks(
            binary: "/x/bellhop-hook",
            hooksURL: { codexFile },
            runner: { _, args, completion in
                codexRuns.value.append(args.joined(separator: " "))
                codexPending.value.append((args.joined(separator: " "), completion))
            })
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        c = IslandController(store: store, history: HistoryStore(preview: history), codexHooks: codex,
                             taskUsage: tempTaskUsage(), phoneNotifications: phoneNotifications)
        self.presence = Box(presence)
        self.stored = Box(stored)
        let (runs, pending) = (runs, pending)
        c.runHooks = { command, completion in
            runs.value.append(command)
            pending.value.append((command, completion))
        }
        let (presenceBox, storedBox, foundBox, saves, opened, clock) = (self.presence, self.stored, found, saves, opened, clock)
        c.hookPresence = { presenceBox.value }
        c.detectAgents = { foundBox.value }
        let offered = self.loginOffered
        c.setupStore = SetupStore(load: { storedBox.value }, save: { storedBox.value = $0; saves.value.append($0) },
                                  loginOffered: { offered.value }, markLoginOffered: { offered.value = true })
        c.codexHooksPath = { SetupInputs.defaultCodexPath }
        var general = fakeGeneralControls()
        let (loginOnBox, loginCalls, loginFails, loginApproval) = (self.loginOn, self.loginCalls, loginFails, loginNeedsApproval)
        general.loginEnabled = { loginOnBox.value }
        general.setLogin = { on in
            loginCalls.value.append(on)
            if loginFails.value { throw LoginFailure.refused }
            if on, loginApproval.value { return }
            loginOnBox.value = on
        }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = general
        c.openExternal = { opened.value.append($0) }
        c.scheduleClose = { _, _ in }
        c.uptime = { clock.value }
        c.buildWindow()
        c.islandPanel?.ordersFront = false
        c.connectStore()
        if restoredSession {
            store.ingest(envelope("SessionStart", session: "restored"), replay: true)
        }
    }

    /// Starts setup, then answers what the launch asked for (the status reads), so a test begins quiet.
    func start() {
        launch()
        settleLaunch()
    }

    /// What `show()` does, in its order: both status reads, then `startSetup`.
    func launch() {
        c.runSettingsEffect(.refreshHookStatus)
        c.startSetup()
    }

    func settleLaunch() {
        while pending.value.contains(where: { $0.0 == "status" }) { answer("status", code: claudeAtStart.0, output: claudeAtStart.1) }
        while let index = codexPending.value.firstIndex(where: { $0.0 == "codex-status" }) {
            codexPending.value.remove(at: index).1(0, "")
        }
        runs.value = []
        codexRuns.value = []
    }

    var guide: SetupGuide? { ui.setup }

    func row(_ agent: AgentID) -> SetupRow? { guide?.rows.first { $0.agent == agent } }

    func count(_ command: String) -> Int { runs.value.filter { $0 == command }.count }

    /// Answers the oldest pending `bellhop-hook` run of `command`.
    func answer(_ command: String, code: Int32 = 0, output: String = "") {
        guard let index = pending.value.firstIndex(where: { $0.0 == command }) else {
            Issue.record("no pending \(command)")
            return
        }
        let completion = pending.value.remove(at: index).1
        completion(code, output)
    }

    func answerCodex(_ code: Int32) {
        guard !codexPending.value.isEmpty else {
            Issue.record("no pending codex command")
            return
        }
        codexPending.value.removeFirst().1(code, "")
    }

    enum LoginFailure: Error { case refused }

    static func status(_ n: Int) -> String { "Bellhop hooks: \(n)/13 events installed" }

    func connect(_ agent: AgentID) { c.perform(.setup(.connect(agent))) }

    /// A live SessionStart, as the hook binary delivers it.
    func liveSession(_ id: String, ts: Double = 1, agent: String = "claude") {
        var value = envelope("SessionStart", session: id, ts: ts)
        value["agent"] = agent
        c.store.ingest(value)
    }

    /// A click-opened island: the one that takes the keyboard.
    func openByClick() {
        c.set(.collapsed)
        c.set(.expanded, opener: .click)
    }
}

// MARK: - Launch

@MainActor
@Suite struct SetupLaunchTests {
    @Test func nothingSetUpStoresFalseAndOpensTheIslandWithoutTakingTheKeyboard() {
        let rig = Rig()
        rig.start()
        #expect(rig.stored.value == false)
        #expect(rig.saves.value == [false])
        #expect(rig.ui.mode == .expanded)
        #expect(!rig.panel.keyAllowed && rig.panel.keyRequests == 0, "an island that opened itself never takes key")
        #expect(rig.guide?.header == "Welcome to Bellhop")
        #expect(rig.guide?.state == .notConnected)
    }

    @Test func theLaunchOpenIsLoggedAsItsOwnOpener() {
        #expect(Opener.launch.rawValue == "launch")
        #expect(!KeyPolicy.canBeKey(opener: .launch, mode: .expanded))
    }

    @Test func anUpgradeWithAHookStoresTrueShowsNoGuideAndDoesNotOpen() {
        let rig = Rig(presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.stored.value == true)
        #expect(rig.guide == nil)
        #expect(rig.ui.mode == .collapsed)
    }

    @Test func anUpgradeWithACodexHookIsTheSame() {
        let rig = Rig(presence: HookPresence(codex: true))
        rig.start()
        #expect(rig.stored.value == true && rig.guide == nil && rig.ui.mode == .collapsed)
    }

    @Test func aRestoredSessionStoresTrueAndNeitherOpensNorPeeks() {
        let rig = Rig(restoredSession: true)
        rig.start()
        #expect(rig.stored.value == true)
        #expect(rig.ui.mode == .collapsed, "no open and no peek")
        #expect(!rig.c.peekFuseArmed)
    }

    @Test func setupNotDoneWithAHookShowsTheWaitingGuideAndDoesNotOpen() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.guide?.header == "Welcome to Bellhop")
        #expect(rig.ui.mode == .collapsed)
        #expect(rig.saves.value.isEmpty, "a stored value is not written again")
    }

    @Test func aStoredValueIsNeverOverwrittenAtLaunch() {
        let rig = Rig(stored: true, presence: HookPresence())
        rig.start()
        #expect(rig.stored.value == true && rig.saves.value.isEmpty)
    }

    @Test func aDoneUserWithNoHookSeesTheReturningCardAndNoWelcome() {
        let rig = Rig(stored: true)
        rig.start()
        let guide = try? #require(rig.guide)
        #expect(guide?.header == nil)
        #expect(guide?.leadText == "No agent is connected. Connect one to see its sessions here.")
        #expect(rig.ui.mode == .collapsed, "the returning card never opens the island by itself")
    }

    @Test func aDoneUserWithAHookNeverSeesTheGuide() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.guide == nil)
        #expect(Metrics.contentHeight([], [], setup: rig.guide) == Metrics.contentHeight([], []))
        #expect(rig.loginCalls.value.isEmpty, "no guide, so Open at Login is not offered")
    }

    @Test func aHookEntryThatIsNotBellhopsCurrentCommandDoesNotCountAsConnected() {
        // The text check sees `bellhop-hook`; the exact status says 0 of 13 (a moved app, an old uninstall).
        let rig = Rig(stored: true, presence: HookPresence(claude: true), startStatus: 0)
        rig.start()
        #expect(rig.guide?.leadText == "No agent is connected. Connect one to see its sessions here.")
        #expect(rig.row(.claude)?.control == .button(.connect, .primary, live: true))
        #expect(rig.ui.mode == .collapsed, "an upgrade never opens by itself")
    }

    @Test func theLaunchReadsEachStatusOnceEvenWhenItOpensTheIsland() {
        // show() asks for the statuses; startSetup and the launch auto-open do not ask again.
        let open = Rig()
        open.launch()
        #expect(open.ui.mode == .expanded)
        #expect(open.count("status") == 1)
        let quiet = Rig(stored: true, presence: HookPresence(claude: true))
        quiet.launch()
        #expect(quiet.count("status") == 1)
        #expect(quiet.ui.mode == .collapsed)
    }

    @Test func startSetupAloneStartsNoProcess() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true))
        rig.c.startSetup()
        #expect(rig.runs.value.isEmpty && rig.codexRuns.value.isEmpty)
    }

    @Test func aLaterOpenOfALiveGuideReadsAgain() {
        let rig = Rig()
        rig.start()
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .hover)
        #expect(rig.count("status") == 1)
    }

    @Test func aPartialInstallLeavesTheGuideUpOfferingRepair() {
        // Not Connected (the guide would offer Repair), but an upgrader with some hooks is not nagged either.
        let rig = Rig(stored: true, presence: HookPresence(claude: true), startStatus: 9)
        rig.start()
        #expect(rig.c.sharedHooks.states[.claude] == .counted(9, of: 13))
        #expect(rig.guide == nil)
        #expect(!SetupInputs(hooks: [.claude: rig.c.sharedHooks.states[.claude] ?? HookState()]).claudeConnected)
    }

    @Test func aControllerThatNeverStartedSetupDoesNoFirstRunWork() {
        let rig = Rig()
        rig.openByClick()
        #expect(rig.guide == nil)
        #expect(rig.runs.value.isEmpty)
        #expect(rig.saves.value.isEmpty)
    }

    @Test func detectionFeedsTheLead() {
        let rig = Rig()
        rig.found.value = [.claude]
        rig.start()
        #expect(rig.guide?.leadText == "Found Claude Code on this Mac. Connect it to see its sessions here.")
        #expect(rig.row(.codex)?.status == "Not found on this Mac")
        #expect(rig.row(.codex)?.action == .connect(.codex), "a missed agent still has a button")
    }
}

// MARK: - Connect

@MainActor
@Suite struct SetupConnectTests {
    @Test func connectRunsInstallOnceAndTheRowSaysConnectingUntilTheAnswer() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        #expect(rig.runs.value == ["install"])
        #expect(rig.row(.claude)?.status == "Connecting…")
        #expect(rig.row(.claude)?.action == nil)
        #expect(rig.row(.codex)?.action == .connect(.codex), "only the running agent's row changes")
        #expect(rig.guide?.state == .connecting)
    }

    @Test func aSecondConnectWhileOneRunsStartsNothing() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.connect(.claude)
        rig.c.runHook(.claude, .installing)
        #expect(rig.count("install") == 1)
    }

    @Test func aFullInstallGivesTheConnectedLeadAndTheRestartFooterWithoutBuildingSettings() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install")
        #expect(rig.count("status") == 1, "the install ends in a status read")
        #expect(rig.row(.claude)?.status == "Connecting…", "still running until the read answers")
        rig.answer("status", output: Rig.status(13))
        let guide = rig.guide
        #expect(guide?.leadText == "Connected. Start a new claude session in a terminal and it appears here.")
        #expect(guide?.footer == "Sessions that were already open won’t show until you restart them.")
        #expect(guide?.rows.first?.control == .connected)
        #expect(guide?.rows.first?.status == "Waiting for the first event…")
        #expect(guide?.state == .connectedWaiting)
        #expect(rig.c.settingsModel == nil, "the settings model is never built for the guide")
    }

    @Test func theSameClickWithSettingsBuiltAlsoTurnsTheHooksPagesSwitchOn() throws {
        let rig = Rig()
        rig.start()
        rig.c.wireSettings()
        let model = try #require(rig.c.settingsModel)
        #expect(!SystemRows.hookRow(agent: .claude, model.systemState).switchOn)
        rig.connect(.claude)
        #expect(model.systemState.running[.claude] == .installing)
        #expect(SystemRows.hookRow(agent: .claude, model.systemState).switchOn, "installing reads as on")
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(model.systemState.running[.claude] == nil)
        #expect(model.systemState.hook(.claude).condition == .installed)
        #expect(SystemRows.hookRow(agent: .claude, model.systemState).switchOn)
    }

    @Test func aStatusNotInTheModelIsNotClobberedByAnUnrelatedChange() throws {
        let rig = Rig()
        rig.start()
        rig.c.wireSettings()
        let model = try #require(rig.c.settingsModel)
        model.updateSystem { $0.hooks[.claude] = .counted(5, of: 13) }
        rig.connect(.codex)  // changes `running` only
        #expect(model.systemState.hook(.claude) == .counted(5, of: 13))
    }

    @Test(arguments: [
        (Int32(0), HookState.installed, "Waiting for the first event…"),
        (Int32(3), .needsReload, "Restart Codex to load the hooks"),
    ])
    func codexConnectRunsCodexInstallAndShowsItsRow(exit: Int32, state: HookState, status: String) {
        let rig = Rig()
        rig.start()
        rig.connect(.codex)
        #expect(rig.codexRuns.value == ["codex-install"])
        #expect(rig.row(.codex)?.status == "Connecting…")
        rig.answerCodex(exit)
        #expect(rig.c.sharedHooks.states[.codex] == state)
        #expect(rig.row(.codex)?.status == status)
        #expect(rig.row(.codex)?.control == .connected)
        #expect(rig.c.sharedHooks.running.isEmpty)
        #expect(rig.runs.value.isEmpty, "Codex never starts a Claude command")
    }

    @Test func codexExit4IsNeverConnectedEvenThoughTheFileIsWritten() {
        // Codex not found (nvm, volta, mise) or no answer: the hooks are in the file and Codex has not trusted them.
        let rig = Rig()
        rig.start()
        rig.connect(.codex)
        rig.answerCodex(4)
        #expect(rig.c.sharedHooks.states[.codex] == .trustUnknown)
        #expect(rig.row(.codex)?.status == "Couldn’t confirm Codex trusts the hooks")
        #expect(rig.row(.codex)?.control == .button(.tryAgain, .primary, live: true))
        #expect(rig.row(.codex)?.dot == .amber)
        #expect(rig.guide?.state == .failed)
        #expect(rig.guide?.footer == "Bellhop couldn’t reach Codex to confirm trust. Try again, or see")
        #expect(rig.guide?.link.action == .openTroubleshooting)
        #expect(rig.guide?.leadText.hasPrefix("Connected.") == false)
        #expect(rig.guide?.login == nil, "nothing is connected, so no login switch")
        #expect(rig.loginCalls.value.isEmpty)
        rig.connect(.codex)  // Try Again is the same action
        #expect(rig.codexRuns.value == ["codex-install", "codex-install"])
    }

    @Test func codexExit2IsUntrustedWithTryAgain() {
        let rig = Rig()
        rig.start()
        rig.connect(.codex)
        rig.answerCodex(2)
        #expect(rig.row(.codex)?.control == .button(.tryAgain, .primary, live: true))
        #expect(rig.guide?.footer == "Try again. If it stays untrusted, see")
        #expect(!(rig.guide?.leadText.hasPrefix("Connected.") ?? true))
    }

    @Test func codexExit5GivesItsRedRowWhileAConnectedClaudeRowIsUnchanged() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        let claudeBefore = rig.row(.claude)
        rig.connect(.codex)
        rig.answerCodex(5)
        #expect(rig.row(.codex)?.dot == .red)
        #expect(rig.row(.codex)?.control == .button(.tryAgain, .primary, live: true))
        #expect(rig.row(.claude) == claudeBefore)
        #expect(rig.guide?.footer == "Check that ~/.codex/hooks.json is valid JSON and writable, then try again.")
    }

    @Test func aParseFailureGivesTheRedRowTheJSONFooterAndTryAgainAndSetupStaysNotDone() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install", code: 1, output: "Could not parse /Users/x/.claude/settings.json; not touching it.")
        #expect(rig.row(.claude)?.dot == .red)
        #expect(rig.row(.claude)?.status == "Couldn’t update ~/.claude/settings.json")
        #expect(rig.row(.claude)?.control == .button(.tryAgain, .primary, live: true))
        #expect(rig.guide?.footer == "The file isn’t valid JSON, so Bellhop left it untouched. Fix it, then try again.")
        #expect(rig.guide?.link.action == .openTroubleshooting)
        #expect(rig.c.setupDone == false)
        #expect(rig.stored.value == false)
        #expect(rig.c.sharedHooks.running.isEmpty)
    }

    @Test func aWriteFailureHasItsOwnFooterAndTryAgainRunsInstallAgain() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install", code: 1, output: "Could not write /Users/x/.claude/settings.json: Permission denied")
        #expect(rig.guide?.footer == "Bellhop couldn’t write the file. Check its permissions, then try again.")
        rig.connect(.claude)  // Try Again is the same action
        #expect(rig.count("install") == 2)
        #expect(rig.guide?.footerIsProblem == false, "a retry in flight shows no stale failure")
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.row(.claude)?.control == .connected)
        #expect(rig.c.sharedHooks.states[.claude]?.connectFailure == nil)
    }

    @Test func aCrashWithNoOutputIsTheGeneralFailureLine() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install", code: 139, output: "")
        #expect(rig.guide?.footer == "Try again. If it keeps failing, see")
    }

    @Test func aStatusThatCannotBeReadIsAFailureTooWithTheInstallersWords() {
        let rig = Rig()
        rig.start()
        rig.c.runHook(.claude, .installing)
        rig.answer("install")
        rig.answer("status", code: 1, output: "Could not parse /Users/x/.claude/settings.json; not touching it.")
        #expect(rig.row(.claude)?.status == "Couldn’t read ~/.claude/settings.json")
        #expect(rig.guide?.footer.hasPrefix("The file isn’t valid JSON") == true)
    }

    @Test func aPartialInstallOffersRepairThatRunsInstall() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install")
        rig.answer("status", code: 1, output: Rig.status(9))
        #expect(rig.row(.claude)?.control == .button(.repair, .group, live: true))
        rig.connect(.claude)
        #expect(rig.count("install") == 2)
    }

    // The entry points: Agent connections and opening the island.

    @Test func theHooksPagesSwitchAndTheGuideShareOneState() throws {
        let rig = Rig()
        rig.start()
        rig.c.wireSettings()
        rig.c.runSettingsEffect(.runHook(.claude, .installing))  // what the Hooks page's switch asks
        #expect(rig.row(.claude)?.status == "Connecting…")
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.row(.claude)?.control == .connected)
        #expect(rig.c.settingsModel?.systemState.hook(.claude).condition == .installed)
    }

    @Test func installingInAgentConnectionsChangesTheGuide() throws {
        let rig = Rig()
        rig.start()
        let item = try #require(rig.c.makeMenu().item(withTitle: "Agent connections…"))
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.c.settingsModel?.route == .hooks)
        #expect(rig.count("install") == 0)
        rig.answer("status", code: 1, output: Rig.status(0))
        rig.c.perform(.settings(.toggleHook(.claude)))
        #expect(rig.row(.claude)?.status == "Connecting…")
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.row(.claude)?.control == .connected)
    }

    @Test func installingCodexInAgentConnectionsChangesTheGuide() {
        let rig = Rig()
        rig.start()
        rig.c.perform(.settings(.openHooks))
        rig.c.perform(.settings(.toggleHook(.codex)))
        #expect(rig.row(.codex)?.status == "Connecting…")
        rig.answerCodex(0)
        #expect(rig.row(.codex)?.control == .connected)
    }

    @Test func anInstallDoneOutsideTheAppIsSeenOnTheNextOpen() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.count("status") == 0)
        rig.openByClick()
        #expect(rig.count("status") == 1, "the guide is live, so opening reads the agents again")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.guide?.leadText.hasPrefix("Connected.") == true)
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .click)
        #expect(rig.count("status") == 2)
    }

    @Test func detectionIsReadAgainOnOpenWhileTheGuideIsLive() {
        let rig = Rig(stored: false, presence: HookPresence())
        rig.found.value = []
        rig.start()
        #expect(rig.guide?.leadText.hasPrefix("No agent found") == true)
        rig.found.value = [.claude]
        rig.openByClick()
        #expect(rig.guide?.leadText.hasPrefix("Found Claude Code") == true)
    }

    @Test func withTheGuideNotLiveOpeningTheIslandStartsNoStatusProcess() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true))
        rig.start()
        rig.openByClick()
        rig.c.set(.collapsed)
        rig.c.set(.expanded, opener: .hover)
        #expect(rig.runs.value.isEmpty)
        #expect(rig.codexRuns.value.isEmpty)
    }

    // The card returns.

    @Test func disconnectingEveryAgentBringsTheConnectCardBack() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.guide == nil)
        rig.c.runHook(.claude, .removing)
        rig.presence.value = HookPresence()  // the uninstall emptied the file
        rig.answer("uninstall")
        rig.answer("status", code: 1, output: Rig.status(0))
        #expect(rig.guide?.leadText == "No agent is connected. Connect one to see its sessions here.")
        #expect(rig.guide?.header == nil, "the welcome never returns")
        #expect(rig.row(.claude)?.control == .button(.connect, .primary, live: true))
    }

    @Test func oneAgentStillConnectedKeepsTheCardAway() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true, codex: true))
        rig.start()
        rig.c.runHook(.claude, .removing)
        rig.presence.value = HookPresence(claude: false, codex: true)
        rig.answer("uninstall")
        rig.answer("status", code: 1, output: Rig.status(0))
        #expect(rig.guide == nil)
    }

    @Test func noStateOfADoneUserShowsTheWelcomeHeader() {
        let rig = Rig(stored: true)
        rig.start()
        #expect(rig.guide?.header == nil)
        rig.connect(.claude)
        #expect(rig.guide?.header == nil)
        rig.answer("install", code: 1, output: "Could not parse x")
        #expect(rig.guide?.header == nil)
        rig.connect(.claude)
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.guide?.header == nil)
    }

    @Test func theConnectedStateAfterAnInstallWaitsForTheFirstEventAndSaysReceivingOnceOneCame() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.row(.claude)?.status == "Waiting for the first event…")
        // A live Codex event is not Claude's: the other row's text stays.
        rig.c.store.ingest({ var v = envelope("SessionStart", session: "x"); v["agent"] = "codex"; return v }(), replay: true)
        #expect(rig.row(.claude)?.status == "Waiting for the first event…")
    }
}

// MARK: - Open at Login

@MainActor
@Suite struct SetupLoginFlowTests {
    private func connectClaude(_ rig: Rig) {
        rig.connect(.claude)
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
    }

    @Test func connectingAnAgentSwitchesOpenAtLoginOnOnceAndTheRowShowsIt() {
        let rig = Rig()
        rig.start()
        #expect(rig.loginCalls.value.isEmpty, "nothing connected: nothing asked of the login item")
        #expect(rig.guide?.login == nil)
        connectClaude(rig)
        #expect(rig.loginCalls.value == [true])
        #expect(rig.loginOffered.value)
        #expect(rig.guide?.login == SetupLoginRow(on: true, status: "Bellhop opens when you log in", dot: nil))
        #expect(rig.guide?.height == 196)
    }

    @Test func turningItOffSticksThroughTheNextRebuildAndTheNextConnect() {
        let rig = Rig()
        rig.start()
        connectClaude(rig)
        rig.c.perform(.setup(.toggleLogin))
        #expect(rig.loginCalls.value == [true, false])
        #expect(rig.guide?.login?.on == false)
        rig.connect(.codex)
        rig.answerCodex(0)
        #expect(rig.loginCalls.value == [true, false], "offered once: the second agent does not switch it back on")
        #expect(rig.guide?.login?.on == false)
        rig.c.perform(.setup(.toggleLogin))
        #expect(rig.loginCalls.value == [true, false, true])
        #expect(rig.guide?.login?.on == true)
    }

    @Test func anItemThatIsAlreadyOnIsLeftAloneAndStillMarkedOffered() {
        let rig = Rig(loginOn: true)
        rig.start()
        connectClaude(rig)
        #expect(rig.loginCalls.value.isEmpty)
        #expect(rig.loginOffered.value)
        #expect(rig.guide?.login?.on == true)
    }

    @Test func aLaterLaunchNeverSwitchesItBackOn() {
        let rig = Rig(loginOffered: true)
        rig.start()
        connectClaude(rig)
        #expect(rig.loginCalls.value.isEmpty)
        #expect(rig.guide?.login?.on == false)
    }

    @Test func anExplicitLoginOptOutBeforeConnectionSurvivesTheSuccessScreen() {
        let rig = Rig(loginOn: true)
        rig.start()
        rig.c.runSettingsEffect(.setLogin(false))
        connectClaude(rig)
        rig.liveSession("first")
        #expect(rig.loginCalls.value == [false])
        #expect(rig.guide?.state == .receiving && rig.guide?.login?.on == false)
    }

    @Test func aRefusalShowsInTheRowNotOnlyInTheLog() {
        let rig = Rig()
        rig.loginFails.value = true
        rig.start()
        connectClaude(rig)
        #expect(rig.loginCalls.value == [true])
        #expect(rig.guide?.login == SetupLoginRow(on: false, status: "Couldn’t add Bellhop to Login Items", dot: .red))
        rig.loginFails.value = false
        rig.c.perform(.setup(.toggleLogin))
        #expect(rig.guide?.login == SetupLoginRow(on: true, status: "Bellhop opens when you log in", dot: nil), "a retry clears it")
    }

    @Test func aRequestTheSystemHoldsForApprovalSaysWhereToAllowIt() {
        let rig = Rig()
        rig.loginNeedsApproval.value = true
        rig.start()
        connectClaude(rig)
        #expect(rig.guide?.login?.on == false)
        #expect(rig.guide?.login?.status == "Allow Bellhop in System Settings → Login Items")
        #expect(rig.guide?.login?.dot == .red)
    }

    @Test func theGeneralPageAndTheGuideShowOneItem() throws {
        let rig = Rig()
        rig.start()
        rig.c.wireSettings()
        let model = try #require(rig.c.settingsModel)
        connectClaude(rig)
        #expect(model.systemState.openAtLogin, "the guide's default shows on the General page")
        rig.c.perform(.setup(.toggleLogin))
        #expect(!model.systemState.openAtLogin)
        // The General page's own switch: the guide follows.
        rig.c.runSettingsEffect(.setLogin(true))
        #expect(rig.guide?.login?.on == true)
        #expect(rig.loginOn.value)
    }

    @Test func aRefusalShowsOnTheGeneralPageTooAndMakesItTallerUntilARetryClearsIt() throws {
        let rig = Rig()
        rig.loginFails.value = true
        rig.start()
        rig.openByClick()
        rig.settleLaunch()
        rig.c.wireSettings()
        let model = try #require(rig.c.settingsModel)
        connectClaude(rig)
        #expect(model.systemState.loginError == "Couldn’t add Bellhop to Login Items")
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.general)))
        #expect(model.route == .general)
        #expect(model.pageHeight == SettingsLayout.general + SettingsLayout.loginError)
        rig.loginFails.value = false
        rig.c.runSettingsEffect(.setLogin(true))
        #expect(model.systemState.loginError == nil)
        #expect(model.pageHeight == SettingsLayout.general)
    }

    @Test func theLabelIsOpenAtLoginEverywhere() {
        #expect(SetupLoginRow.name == "Open at Login")
    }

    @Test func theSwitchIsInTheArrowOrderAfterTheButtons() {
        let rig = Rig(history: [HistoryEntry(id: "h", cwd: "/tmp/p", title: "S", lastActive: at(1))])
        rig.start()
        rig.openByClick()
        rig.settleLaunch()
        connectClaude(rig)
        #expect(rig.c.keyRows() == [.setup(.connect(.codex)), .setup(.toggleLogin), .historyToggle])
    }

    @Test func theSwitchDoesNothingWhileNoGuideShowsTheRow() {
        let rig = Rig()
        rig.start()
        rig.c.perform(.setup(.toggleLogin))  // nothing connected: no switch on screen
        #expect(rig.loginCalls.value.isEmpty)
    }

    @Test func aCodexFailureNextToAConnectedClaudeKeepsTheSwitch() {
        let rig = Rig()
        rig.start()
        connectClaude(rig)
        rig.connect(.codex)
        rig.answerCodex(2)
        #expect(rig.guide?.state == .failed)
        #expect(rig.guide?.login?.on == true)
    }
}

// MARK: - Reopen

@MainActor
@Suite struct SetupReopenTests {
    @Test func openingBellhopAgainShowsTheIslandWithoutTakingTheKeyboard() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.ui.mode == .collapsed)
        rig.c.reopened()
        #expect(rig.ui.mode == .expanded)
        #expect(!rig.panel.keyAllowed)
        #expect(!KeyPolicy.canBeKey(opener: .reopen, mode: .expanded))
    }

    @Test func aReopenOfAnOpenIslandChangesNothing() {
        let rig = Rig()
        rig.start()
        rig.openByClick()
        let allowed = rig.panel.keyAllowed
        rig.c.reopened()
        #expect(rig.ui.mode == .expanded && rig.panel.keyAllowed == allowed, "a click-opened island keeps its keyboard")
    }

    @Test func theAppDelegateHandlesTheReopenEvent() {
        let selector = #selector(NSApplicationDelegate.applicationShouldHandleReopen(_:hasVisibleWindows:))
        #expect(AppDelegate.instancesRespond(to: selector))
    }
}

// MARK: - First session

@MainActor
@Suite struct SetupFirstSessionTests {
    @Test func theFirstLiveSessionShowsSuccessAndPeeksOnceWithItsFuseArmed() {
        let rig = Rig()
        rig.start()
        rig.c.set(.collapsed)
        rig.liveSession("first")
        #expect(!rig.c.setupDone && rig.stored.value == false)
        #expect(rig.guide?.receipt == SetupReceipt(agent: .claude, sessionID: "first", time: at(1)))
        #expect(rig.ui.mode == .peek)
        #expect(rig.ui.peekID == "first")
        #expect(rig.c.peekFuseArmed)
    }

    @Test func aWorkerHookBeforeTheFirstSessionConfirmsHooksAndLeavesThePeekArmed() {
        let rig = Rig()
        rig.start()
        rig.c.set(.collapsed)
        rig.c.store.ingest(agentEnvelope("SubagentStart", session: "first-codex", agent: "codex", ts: 1,
                                       extra: ["agent_id": "worker"]))
        #expect(rig.c.store.liveHookAgents == [.codex])
        #expect(rig.c.store.sessions.isEmpty)
        #expect(!rig.c.setupDone && rig.stored.value == false)
        #expect(rig.ui.mode == .collapsed)

        rig.liveSession("first-codex", ts: 2, agent: "codex")
        #expect(rig.guide?.receipt == SetupReceipt(agent: .codex, sessionID: "first-codex", time: at(2)))
        #expect(rig.ui.mode == .peek && rig.ui.peekID == "first-codex")
        #expect(rig.c.peekFuseArmed)
    }

    @Test func aRestoredSessionCanCompleteSetupAfterAWorkerConfirmedTheSameHook() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true))
        let store = rig.c.store
        store.ingest(agentEnvelope("SessionStart", session: "restored-codex", agent: "codex"), replay: true)
        rig.start()
        rig.c.set(.collapsed)
        store.ingest(agentEnvelope("SubagentStart", session: "unseen-codex", agent: "codex", ts: 2,
                                   extra: ["agent_id": "worker"]))
        #expect(store.liveHookAgents == [.codex])
        #expect(!rig.c.setupDone)

        store.ingest(agentEnvelope("UserPromptSubmit", session: "restored-codex", agent: "codex", ts: 3))
        #expect(rig.guide?.receipt == SetupReceipt(agent: .codex, sessionID: "restored-codex", time: at(3)))
        #expect(rig.ui.mode == .collapsed && !rig.c.peekFuseArmed)
    }

    @Test func theFirstActionableSessionPeeksOnce() {
        let rig = Rig()
        let soundFile = TestEnv.support.appendingPathComponent("setup-muted-\(UUID()).json")
        rig.c.soundStore = SoundSettingsStore(file: soundFile, legacySound: { false })
        rig.start()
        rig.c.set(.collapsed)
        let generation = rig.ui.peekGeneration

        rig.c.store.ingest(agentEnvelope("PermissionRequest", session: "first-action", agent: "codex",
                                       extra: ["tool_name": "Read", "tool_use_id": "first-read"]))
        #expect(rig.guide?.state == .receiving)
        #expect(rig.c.store.sessions["first-action"]?.phase == .attention)
        #expect(rig.ui.mode == .peek && rig.ui.peekID == "first-action")
        #expect(rig.ui.peekGeneration == generation + 1)
        #expect(rig.c.peekFuseArmed)
    }

    @Test(arguments: [CGSize(width: 200, height: 37), CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight)])
    func successAndTheFirstSessionFitOnNotchedAndNonNotchedDisplays(notch: CGSize) throws {
        let rig = Rig()
        rig.ui.notch = notch
        rig.ui.hasNotch = notch.width > 0
        rig.start()
        #expect(rig.ui.mode == .expanded)
        rig.liveSession("first")
        #expect(rig.guide?.state == .receiving)
        #expect(rig.ui.mode == .expanded)
        #expect(!rig.c.peekFuseArmed)
        let sessions = rig.c.store.ordered
        try #require(sessions.count == 1)
        let guide = try #require(rig.guide)
        #expect(Metrics.contentHeight(sessions, [], setup: guide) ==
                Metrics.contentHeight(sessions, []) + guide.height + Metrics.sectionGap)
        #expect(Metrics.frameSize(.expanded, rig.ui, sessions, []).height <= Metrics.panelSize(notch: notch).height)
        #expect(rig.c.keyRows() == [.setup(.connectPhone), .setup(.done), .setup(.toggleLogin), .jump("first")])
    }

    @Test func theFirstEventOffersSeparatePhoneAndDoneTargets() async throws {
        let rig = Rig()
        rig.start()
        rig.liveSession("first")
        let guide = try #require(rig.guide)
        let frames = Rig.Box<[TargetFrame]>([])
        let view = SetupGuideView(guide: guide, ui: rig.ui)
            .frame(width: Metrics.expandedWidth, height: guide.height)
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(TargetFramesKey.self) { frames.value = $0 }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: Metrics.expandedWidth, height: guide.height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { frames.value.contains { $0.target == .setup(.done) } }
        let phone = try #require(frames.value.first { $0.target == .setup(.connectPhone) }?.rect)
        let done = try #require(frames.value.first { $0.target == .setup(.done) }?.rect)
        #expect(phone.maxX + 8 <= done.minX)
        #expect(done.maxX <= host.bounds.width)
        withExtendedLifetime(window) {}
    }

    @Test func aSecondSessionNeverPeeksForBeingNew() {
        let rig = Rig()
        rig.start()
        rig.c.set(.collapsed)
        rig.liveSession("first", ts: 1)
        rig.c.set(.collapsed)
        #expect(rig.ui.mode == .collapsed)
        rig.liveSession("second", ts: 2)
        #expect(rig.guide?.receipt?.sessionID == "first")
        #expect(rig.ui.mode == .collapsed)
        #expect(!rig.c.peekFuseArmed)
    }

    @Test func aReplayedEventNeverTriggersTheFirstSessionRule() {
        let rig = Rig()
        rig.start()
        rig.c.set(.collapsed)
        rig.c.store.ingest(envelope("SessionStart", session: "old"), replay: true)
        #expect(!rig.c.setupDone)
        #expect(rig.stored.value == false)
        #expect(rig.ui.mode == .collapsed)
        #expect(!rig.c.peekFuseArmed)
    }

    @Test func aLiveUpdateOnARestoredRowShowsSuccessWithoutAPeek() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true))
        rig.c.store.ingest(envelope("SessionStart", session: "known"), replay: true)
        rig.start()
        rig.c.set(.collapsed)
        rig.c.store.ingest(agentEnvelope("UserPromptSubmit", session: "known", agent: "claude", ts: 5))
        #expect(rig.guide?.receipt?.sessionID == "known")
        #expect(rig.ui.mode == .collapsed)
    }

    @Test func donePersistsSetupAndRestoresTheOrdinaryHeader() {
        let rig = Rig()
        rig.start()
        #expect(rig.guide?.header == "Welcome to Bellhop")
        rig.c.perform(.setup(.done))
        #expect(rig.stored.value == false)
        rig.liveSession("first")
        rig.c.dismissSession("first")
        #expect(rig.guide?.state == .receiving)
        rig.c.perform(.setup(.done))
        #expect(rig.c.setupDone && rig.stored.value == true)
        #expect(rig.saves.value == [false, true])
        #expect(rig.c.store.sessions.isEmpty)
        #expect(rig.guide?.header == nil, "the header is the ordinary one again")
        #expect(RowText.headerLeft(sessionCount: 0, agents: 0) == "No sessions")
    }

    @Test func aFirstLiveSessionFromAnotherAgentIdentifiesThatAgent() {
        let rig = Rig()
        rig.start()
        var value = envelope("SessionStart", session: "late", ts: 1)
        value["agent"] = "codex"
        rig.c.store.ingest(value)
        #expect(rig.c.store.liveHookAgents == [.codex])
        #expect(rig.guide?.receipt?.agent == .codex)
    }

    @Test func removingHooksBeforeDoneRestoresConnectUntilAReinstalledHookSendsAnEvent() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true))
        rig.start()
        rig.liveSession("before-removal")
        #expect(rig.guide?.receipt?.sessionID == "before-removal")

        rig.c.perform(.settings(.openHooks))
        rig.answer("status", output: Rig.status(13))
        rig.c.perform(.settings(.toggleHook(.claude)))
        rig.c.perform(.settings(.confirmHookOff(.claude)))
        rig.presence.value = HookPresence()
        rig.answer("uninstall")
        rig.answer("status", code: 1, output: Rig.status(0))
        rig.c.runSettingsEffect(.setOpen(false))
        #expect(rig.guide?.receipt == nil)
        #expect(rig.row(.claude)?.control == .button(.connect, .primary, live: true))
        rig.c.perform(.setup(.done))
        #expect(!rig.c.setupDone)

        rig.connect(.claude)
        rig.presence.value = HookPresence(claude: true)
        rig.answer("install")
        rig.answer("status", output: Rig.status(13))
        #expect(rig.guide?.receipt == nil)
        #expect(rig.row(.claude)?.status == "Waiting for the first event…")

        rig.liveSession("after-reinstall", ts: 2)
        #expect(rig.guide?.receipt?.sessionID == "after-reinstall")
    }

    @Test func aFirstLiveEventOnARestoredSessionShowsSuccessWithoutAnAddedSession() {
        // The spool restored the session while setupDone was stored false: the event adds no session,
        // so only the receipt can tell the guide it is stale.
        let rig = Rig(stored: false, presence: HookPresence(claude: true), restoredSession: true)
        rig.start()
        #expect(rig.guide != nil && !rig.c.setupDone)
        #expect(rig.c.store.liveHookAgents.isEmpty)
        var value = envelope("UserPromptSubmit", session: "restored", ts: 50)
        value["agent"] = "claude"
        rig.c.store.ingest(value)
        #expect(rig.c.store.liveHookAgents == [.claude])
        #expect(!rig.c.setupDone && rig.stored.value == false)
        #expect(rig.guide?.receipt == SetupReceipt(agent: .claude, sessionID: "restored", time: at(50)))
    }

    @Test func aReplayedEventLeavesTheGuideAlone() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true), restoredSession: true)
        rig.start()
        var value = envelope("UserPromptSubmit", session: "restored", ts: 50)
        value["agent"] = "claude"
        rig.c.store.ingest(value, replay: true)
        #expect(!rig.c.setupDone && rig.guide?.receipt == nil)
        #expect(rig.guide?.showsWithSessions == true)
    }

    @Test func aSyntheticRowOrTerminalOnlyEventDoesNotConfirmSetup() {
        let rig = Rig()
        rig.start()
        rig.c.set(.collapsed)
        var synthetic = agentEnvelope("SessionStart", session: "demo", agent: "claude")
        synthetic["synthetic"] = true
        rig.c.store.ingest(synthetic)
        rig.c.store.ingest(agentEnvelope("SessionEnd", session: "gone", agent: "codex", ts: 2))
        #expect(rig.c.store.sessions["demo"] != nil)
        #expect(rig.c.store.liveHookAgents == [.codex])
        #expect(rig.guide?.receipt == nil)
        #expect(rig.ui.mode == .collapsed && !rig.c.peekFuseArmed)
        rig.liveSession("first", ts: 3)
        #expect(rig.guide?.receipt?.sessionID == "first")
    }

    @Test func aWaitingGuideStaysUntilAFirstSessionArrives() {
        let rig = Rig(stored: false, presence: HookPresence(claude: true))
        rig.start()
        #expect(rig.guide != nil)
        #expect(!rig.c.setupDone)
        rig.liveSession("first")
        #expect(rig.guide?.state == .receiving)
        #expect(rig.stored.value == false)
    }

    @Test func connectPhoneOpensTheOptionalInstallPageAndReturnsToTheSameReceipt() throws {
        let notifications = PhoneNotifications(secrets: MemorySecretStore(), presence: SettablePresence(),
                                               clock: RelayTestClock(), makeTransport: { _, _ in throw FixtureFailure.refused })
        let rig = Rig(phoneNotifications: notifications)
        rig.start()
        rig.c.perform(.setup(.connectPhone))
        #expect(!rig.ui.settingsOpen)
        rig.liveSession("first")
        #expect(!rig.ui.settingsOpen)
        rig.c.isApprovalBlockingExternalNavigation = { _ in true }
        rig.c.perform(.setup(.connectPhone))
        #expect(!rig.ui.settingsOpen)
        rig.c.isApprovalBlockingExternalNavigation = { _ in false }
        rig.c.perform(.setup(.connectPhone))
        let model = try #require(rig.c.settingsModel)
        #expect(rig.ui.settingsOpen && model.route == .phoneInstall)
        #expect(model.phone.setupState == .idle)
        #expect(rig.stored.value == false)
        rig.c.runSettingsEffect(.setOpen(false))
        #expect(rig.guide?.receipt?.sessionID == "first")
        rig.c.perform(.setup(.done))
        #expect(rig.stored.value == true)
        rig.c.perform(.setup(.connectPhone))
        #expect(!rig.ui.settingsOpen)
    }
}

// MARK: - Links, keyboard and clicks

@MainActor
@Suite struct SetupInteractionTests {
    private func history(_ n: Int = 2) -> [HistoryEntry] {
        (0..<n).map { HistoryEntry(id: "h\($0)", cwd: "/tmp/p\($0)", title: "Session \($0)", lastActive: at(Double($0))) }
    }

    @Test func detailsAndTroubleshootingOpenTheirConstantsThroughOpenExternal() {
        let rig = Rig()
        rig.start()
        rig.c.perform(.setup(.openDetails))
        rig.c.perform(.setup(.openTroubleshooting))
        #expect(rig.opened.value == [SetupLinks.details, SetupLinks.troubleshooting])
        #expect(rig.runs.value.isEmpty && rig.codexRuns.value.isEmpty, "a link runs no command")
    }

    @Test func rescanUpdatesAgentDetectionWithoutInstallingAnything() {
        let rig = Rig()
        rig.found.value = []
        rig.start()
        #expect(rig.guide?.canRescan == true)
        #expect(rig.guide?.link == SetupLink(label: "Setup help", action: .openTroubleshooting))
        #expect(rig.c.keyRows().contains(.setup(.rescan)))
        rig.found.value = [.claude]
        rig.c.perform(.setup(.rescan))
        #expect(rig.guide?.leadText.hasPrefix("Found Claude Code") == true)
        #expect(rig.guide?.canRescan == false)
        #expect(rig.runs.value == ["status"] && rig.codexRuns.value.isEmpty)
        rig.c.perform(.setup(.rescan))
        #expect(rig.runs.value == ["status"])
    }

    @Test func theSettingsAllowListStillRefusesGitHubLinks() {
        var opened: [URL] = []
        #expect(!SettingsServices.open(SetupLinks.details, using: { opened.append($0) }))
        #expect(!SettingsServices.open(URL(string: "https://github.com/HMetcalfeW/bellhop")!, using: { opened.append($0) }))
        #expect(opened.isEmpty)
    }

    @Test func aConnectWhileNoGuideIsLiveDoesNothing() {
        let rig = Rig(stored: true, presence: HookPresence(claude: true))
        rig.start()
        rig.connect(.claude)
        #expect(rig.runs.value.isEmpty)
    }

    @Test func theArrowsVisitConnectClaudeThenConnectCodexThenTheHistoryToggleAndReturnInstalls() {
        let rig = Rig(history: history())
        rig.start()
        rig.openByClick()
        rig.settleLaunch()
        #expect(rig.c.keyRows() == [.setup(.connect(.claude)), .setup(.connect(.codex)), .historyToggle])
        rig.c.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .setup(.connect(.claude)))
        rig.c.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .setup(.connect(.codex)))
        rig.c.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .historyToggle)
        rig.c.key(keyCode: 126, characters: nil)
        rig.c.key(keyCode: 126, characters: nil)
        #expect(rig.ui.hovered == .setup(.connect(.claude)))
        rig.c.key(keyCode: 36, characters: "\r")
        #expect(rig.runs.value == ["install"])
    }

    @Test func aConnectingRowLeavesTheKeyboardOrder() {
        let rig = Rig()
        rig.start()
        rig.connect(.claude)
        #expect(rig.c.keyRows() == [.setup(.connect(.codex))])
    }

    @Test func anIslandOpenedAtLaunchIgnoresTheArrowsAndReturn() {
        let rig = Rig(history: history())
        rig.start()
        #expect(rig.ui.mode == .expanded && !rig.panel.keyAllowed)
        rig.c.key(keyCode: 125, characters: nil)
        rig.c.key(keyCode: 36, characters: "\r")
        #expect(rig.ui.hovered == nil)
        #expect(rig.runs.value.isEmpty)
    }

    @Test func aClickInsideTheGuardIntervalAfterTheLaunchOpenDoesNotRunConnect() {
        let rig = Rig()
        rig.start()
        let target = IslandTarget.setup(.connect(.claude))
        rig.ui.targets = [TargetFrame(target: target, rect: CGRect(x: 100, y: 100, width: 80, height: 24))]
        rig.ui.listRegion = CGRect(x: 0, y: 60, width: 600, height: 300)
        let point = CGPoint(x: 140, y: 112)
        let view = rig.panel.contentView!
        let window = view.convert(CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y), to: nil)
        rig.c.click(inWindow: window, timestamp: rig.clock.value + Motion.rowClickGuard / 2, clickCount: 1)
        #expect(rig.runs.value.isEmpty, "inside the guard")
        rig.c.click(inWindow: window, timestamp: rig.clock.value + Motion.rowClickGuard * 2, clickCount: 1)
        #expect(rig.runs.value == ["install"], "after it the same click connects")
    }

    @Test func aDoubleClickOnConnectRunsNothing() {
        #expect(InteractionPolicy.click(ClickInput(shown: .expanded, target: .setup(.connect(.claude)), clickCount: 2,
                                                   sinceOpen: 5)) == .none)
        #expect(InteractionPolicy.click(ClickInput(shown: .expanded, target: .setup(.connect(.claude)), clickCount: 1,
                                                   sinceOpen: 5)) == .perform(.setup(.connect(.claude))))
    }

    @Test func aClickAwayFromTheButtonRunsNothingAndSetsNoHighlight() {
        let rig = Rig()
        rig.start()
        rig.ui.targets = [TargetFrame(target: .setup(.connect(.claude)), rect: CGRect(x: 400, y: 100, width: 80, height: 24))]
        rig.ui.listRegion = CGRect(x: 0, y: 60, width: 600, height: 300)
        let view = rig.panel.contentView!
        let far = CGPoint(x: 150, y: 110)  // on the row, not on its button
        let window = view.convert(CGPoint(x: far.x, y: view.isFlipped ? far.y : view.bounds.height - far.y), to: nil)
        rig.c.click(inWindow: window, timestamp: rig.clock.value + 5, clickCount: 1)
        #expect(rig.runs.value.isEmpty && rig.codexRuns.value.isEmpty)
        #expect(rig.ui.hovered == nil)
    }

    @Test func theLinksAreNotInTheArrowOrder() {
        let rig = Rig()
        rig.start()
        rig.openByClick()
        let rows = rig.c.keyRows()
        #expect(!rows.contains(.setup(.openDetails)) && !rows.contains(.setup(.openTroubleshooting)))
    }
}

// MARK: - README anchors

@Suite struct SetupReadmeTests {
    private static var readme: String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return (try? String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)) ?? ""
    }

    @Test func theReadmeHasTheTwoHeadingsTheGuidesLinksPointAt() {
        let lines = Self.readme.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // GitHub's anchor for "Nothing showing?" is `nothing-showing`; for "What Connect changes", `what-connect-changes`.
        #expect(lines.contains("## Nothing showing?"))
        #expect(lines.contains("### What Connect changes"))
        #expect(SetupLinks.troubleshooting.fragment == "nothing-showing")
        #expect(SetupLinks.details.fragment == "what-connect-changes")
    }

    @Test func theReadmeHasOneInstallCommandAndFinderRecovery() {
        #expect(!Self.readme.isEmpty)
        #expect(Self.readme.components(separatedBy: "brew install --cask hmetcalfew/bellhop/bellhop").count == 2)
        #expect(Self.readme.contains("open **Bellhop.app** in Finder"))
        #expect(!Self.readme.contains("open -a Bellhop"))
        #expect(!Self.readme.contains("reload VS Code, 4"))
    }

    @Test func theReadmeCoversWhatTheGuideCannotSee() {
        // Remote and editor sessions, the folder prompt, the login item and a Mac without a notch.
        for phrase in ["SSH", "dev container", "cloud", "Developer: Reload Window", ".git/HEAD", "Open at Login",
                       "without a notch", "Waiting for the first event", "**Rescan**", "BELLHOP_CODEX"] {
            #expect(Self.readme.contains(phrase), "the README should say: \(phrase)")
        }
    }
}

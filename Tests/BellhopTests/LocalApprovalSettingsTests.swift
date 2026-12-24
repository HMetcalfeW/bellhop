import AppKit
import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The Allow and Deny switch: where it is kept, how it keeps the agent's hook entry in step, and what
// the rows say. Nothing here runs a hook binary or reads ~/.claude, ~/.codex or the real defaults:
// the setting lives in a private defaults suite and the installer is a fake.

/// A private defaults domain that goes away with the test.
struct PrivateDefaults {
    let name = "bellhop-local-approval-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }

    func remove() { defaults.removePersistentDomain(forName: name) }
}

/// A hook installer for fixtures: it records what it was asked and answers at once with `answers`, or
/// holds each answer for `finish` when `answers` is nil. A fixture that builds a controller hands it
/// one, so nothing reaches the real installer.
final class FakeApprovalHooks: ApprovalHooking {
    var answers: ApprovalSyncResult? = .removed
    var calls: [AgentID] = []
    /// What the saved setting read at the moment each change started.
    var savedWhenCalled: [Bool] = []
    var pending: [(ApprovalSyncResult) -> Void] = []
    var onCall: (AgentID) -> Void = { _ in }

    func sync(_ agent: AgentID, completion: @escaping (ApprovalSyncResult) -> Void) {
        calls.append(agent)
        onCall(agent)
        if let answers { completion(answers) } else { pending.append(completion) }
    }

    func finish(_ result: ApprovalSyncResult) {
        guard !pending.isEmpty else {
            Issue.record("no change to the hook entry is running")
            return
        }
        pending.removeFirst()(result)
    }
}

func fakeApprovalHooks() -> FakeApprovalHooks { FakeApprovalHooks() }

/// The switch kept in memory: no defaults domain is read or written.
func fakeLocalApproval() -> LocalApprovalControls {
    final class Store { var on: Set<AgentID> = [] }
    let store = Store()
    return LocalApprovalControls(
        isOn: { store.on.contains($0) },
        set: { on, agent in if on { store.on.insert(agent) } else { store.on.remove(agent) } })
}

// MARK: - The setting

@Suite struct LocalApprovalSettingsStoreTests {
    @Test(arguments: AgentID.shipped)
    func everyAgentIsOffWhenNothingWasEverStored(agent: AgentID) {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        #expect(!LocalApprovalSetting.isOn(agent, in: suite.defaults), "an upgrade with no stored value stays off")
        #expect(!LocalApprovalControls(defaults: suite.defaults).isOn(agent))
    }

    @Test func aValueThatIsNotABooleanReadsAsOff() {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        // A stored number is not a Boolean, whatever Foundation bridges it to.
        for stray: Any in ["yes", "true", "1", [1], Data(), 1, 0, 1.0, 0.0, NSNumber(value: 1)] {
            suite.defaults.set(stray, forKey: "localApproval.claude")
            #expect(!LocalApprovalSetting.isOn(.claude, in: suite.defaults), "\(stray)")
        }
    }

    @Test func aRealBooleanStillReadsOnAfterAStrayNumberWasSeen() {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        suite.defaults.set(1, forKey: "localApproval.codex")
        #expect(!LocalApprovalSetting.isOn(.codex, in: suite.defaults))
        suite.defaults.removeObject(forKey: "localApproval.codex")  // Foundation keeps an equal 1 as a 1
        LocalApprovalSetting.set(true, agent: .codex, in: suite.defaults)
        #expect(LocalApprovalSetting.isOn(.codex, in: suite.defaults))
    }

    @Test func eachAgentKeepsItsOwnValueAndOffIsStoredAsOff() {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        LocalApprovalSetting.set(true, agent: .codex, in: suite.defaults)
        #expect(LocalApprovalSetting.isOn(.codex, in: suite.defaults))
        #expect(!LocalApprovalSetting.isOn(.claude, in: suite.defaults), "the other agent is untouched")
        LocalApprovalSetting.set(true, agent: .claude, in: suite.defaults)
        LocalApprovalSetting.set(false, agent: .codex, in: suite.defaults)
        #expect(LocalApprovalSetting.isOn(.claude, in: suite.defaults) && !LocalApprovalSetting.isOn(.codex, in: suite.defaults))
        #expect(suite.defaults.object(forKey: "localApproval.codex") as? Bool == false)
    }

    @Test func antigravityHasNoSwitchAndWritingItStoresNothing() {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        LocalApprovalSetting.set(true, agent: .agy, in: suite.defaults)
        #expect(!LocalApprovalSetting.isOn(.agy, in: suite.defaults))
        #expect(LocalApprovalSetting.key(for: .agy) == nil)
        #expect(suite.defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("localApproval.") })
    }

    @Test func onlyClaudeAndCodexCanBeAnsweredInTheIsland() {
        #expect(LocalApprovalSetting.agents == [.claude, .codex],
                "Answering an agent's permission requests in the island needs a security review (AGENTS.md, Safety); adding an agent to localApproval is a change to that list")
        #expect(AgentDescriptor.all.filter { $0.support[.localApproval]?.isAvailable == true }.map(\.id) == LocalApprovalSetting.agents)
    }

    @Test func aSavedTrueForAnAgentWithoutTheFeatureStillReadsOff() {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        suite.defaults.set(true, forKey: "localApproval.agy")
        #expect(suite.defaults.object(forKey: "localApproval.agy") as? Bool == true, "the stored value is a real Boolean")
        #expect(!LocalApprovalSetting.isOn(.agy, in: suite.defaults))
        #expect(!LocalApprovalControls(defaults: suite.defaults).isOn(.agy))
        let future = AgentID(rawValue: "future")
        suite.defaults.set(true, forKey: "localApproval.future")
        #expect(!LocalApprovalSetting.isOn(future, in: suite.defaults))
        #expect(LocalApprovalSetting.key(for: future) == nil)
    }

    @Test func theKeysAreNamedForTheAgentUnderLocalApproval() {
        #expect(LocalApprovalSetting.key(for: .claude) == "localApproval.claude")
        #expect(LocalApprovalSetting.key(for: .codex) == "localApproval.codex")
    }
}

// MARK: - Keeping the hook entry in step

@Suite struct LocalApprovalSettingsHooksTests {
    private final class Runs {
        var list: [[String]] = []
        var exit: Int32 = 0
    }

    private func hooks(_ runs: Runs, hooks: Bool, local: Bool, phone: Bool) -> ApprovalHooks {
        ApprovalHooks(hooksOn: { _ in hooks }, localOn: { _ in local }, phoneOn: { _ in phone },
                      run: { arguments, completion in
                          runs.list.append(arguments)
                          completion(runs.exit, "")
                      })
    }

    static let combinations: [(hooks: Bool, local: Bool, phone: Bool)] = (0..<8).map {
        ($0 & 4 != 0, $0 & 2 != 0, $0 & 1 != 0)
    }

    @Test(arguments: LocalApprovalSetting.agents, LocalApprovalSettingsHooksTests.combinations)
    func allEightCombinationsInstallOnlyWhenHooksAreOnAndEitherApprovalIs(
        agent: AgentID, combination: (hooks: Bool, local: Bool, phone: Bool)
    ) {
        let runs = Runs()
        var result: ApprovalSyncResult?
        hooks(runs, hooks: combination.hooks, local: combination.local, phone: combination.phone)
            .sync(agent) { result = $0 }
        let installs = combination.hooks && (combination.local || combination.phone)
        #expect(runs.list == [[installs ? "approve-install" : "approve-uninstall", agent.rawValue]],
                "hooks \(combination.hooks), local \(combination.local), phone \(combination.phone)")
        #expect(result == (installs ? .installed : .removed))
    }

    @Test func antigravityIsNeverTouched() {
        let runs = Runs()
        var result: ApprovalSyncResult?
        hooks(runs, hooks: true, local: true, phone: true).sync(.agy) { result = $0 }
        #expect(runs.list.isEmpty, "no approval entry exists for it")
        #expect(result == .removed)
    }

    @Test func aCommandNeverCarriesAPermissionSkippingFlag() {
        let runs = Runs()
        for combination in Self.combinations {
            hooks(runs, hooks: combination.hooks, local: combination.local, phone: combination.phone)
                .sync(.claude) { _ in }
        }
        let banned = ["--dangerously-skip-permissions", "--permission-mode", "--dangerously-bypass-approvals-and-sandbox", "-a"]
        #expect(runs.list.allSatisfy { $0.count == 2 && $0.allSatisfy { !banned.contains($0) } })
    }

    @Test(arguments: [
        (AgentID.claude, true, Int32(0), ApprovalSyncResult.installed),
        (.claude, true, 1, .failed(1, installing: true)),
        (.claude, true, 2, .failed(2, installing: true)),
        (.claude, true, 3, .failed(3, installing: true)),
        (.codex, true, 0, .installed),
        (.codex, true, 3, .installed),
        (.codex, true, 2, .untrusted),
        (.codex, true, 4, .untrusted),
        (.codex, true, 1, .failed(1, installing: true)),
        (.codex, true, 5, .failed(5, installing: true)),
        (.codex, true, -1, .failed(-1, installing: true)),
        (.claude, false, 0, .removed),
        (.claude, false, 1, .failed(1, installing: false)),
        (.codex, false, 0, .removed),
        (.codex, false, 2, .failed(2, installing: false)),
        (.codex, false, 5, .failed(5, installing: false)),
    ])
    func theExitCodeDecidesTheResult(agent: AgentID, installing: Bool, code: Int32, expected: ApprovalSyncResult) {
        #expect(ApprovalHooks.result(exitCode: code, agent: agent, installing: installing) == expected)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func anUnreadablePhoneSettingSkipsTheChangeUnlessHooksOrLocalSettleIt(agent: AgentID) {
        func sync(hooks: Bool, local: Bool, phone: Bool?) -> (ApprovalSyncResult?, [[String]]) {
            let runs = Runs()
            var result: ApprovalSyncResult?
            ApprovalHooks(hooksOn: { _ in hooks }, localOn: { _ in local }, phoneOn: { _ in phone },
                          run: { arguments, completion in runs.list.append(arguments); completion(0, "") })
                .sync(agent) { result = $0 }
            return (result, runs.list)
        }
        let unknown = sync(hooks: true, local: false, phone: nil)
        #expect(unknown.0 == .skipped && unknown.1.isEmpty, "the entry may still be the phone's: nothing runs")
        #expect(sync(hooks: true, local: true, phone: nil).1 == [["approve-install", agent.rawValue]], "local settles it")
        #expect(sync(hooks: false, local: false, phone: nil).1 == [["approve-uninstall", agent.rawValue]], "no hooks settles it")
    }

    static let approvals: [(local: Bool, phone: Bool?)] = [true, false].flatMap { local in
        [true, false, nil].map { (local, $0) }
    }

    @Test(arguments: LocalApprovalSetting.agents, LocalApprovalSettingsHooksTests.approvals)
    func anUnreadHookStatusRemovesTheEntryOnlyWhenNeitherApprovalCouldUseIt(
        agent: AgentID, approval: (local: Bool, phone: Bool?)
    ) {
        let runs = Runs()
        var result: ApprovalSyncResult?
        ApprovalHooks(hooksOn: { _ in nil }, localOn: { _ in approval.local }, phoneOn: { _ in approval.phone },
                      run: { arguments, completion in runs.list.append(arguments); completion(0, "") })
            .sync(agent) { result = $0 }
        let removes = !approval.local && approval.phone == false
        #expect(runs.list == (removes ? [["approve-uninstall", agent.rawValue]] : []),
                "local \(approval.local), phone \(String(describing: approval.phone))")
        #expect(result == (removes ? .removed : .skipped))
    }

    @Test func codexsUntrustedExitReachesTheCaller() {
        let runs = Runs()
        runs.exit = 2
        var result: ApprovalSyncResult?
        hooks(runs, hooks: true, local: true, phone: false).sync(.codex) { result = $0 }
        #expect(result == .untrusted)
    }

    @Test func aNonZeroExitFromAnInstallIsAFailureNotASuccess() {
        let runs = Runs()
        runs.exit = 1
        var result: ApprovalSyncResult?
        hooks(runs, hooks: true, local: true, phone: false).sync(.claude) { result = $0 }
        #expect(result == .failed(1, installing: true))
    }
}

// MARK: - What the rows say

@Suite struct LocalApprovalSettingsRowTests {
    private func row(_ agent: AgentID, _ state: SystemSettingsState) -> HookRowModel {
        SystemRows.approvalRow(agent: agent, state)
    }

    @Test func offReadsOffAndIsATarget() {
        #expect(row(.claude, .approval()) == HookRowModel(
            status: "Off", dot: nil, level: .tertiary, switchOn: false, switchEnabled: true, offersRepair: false))
        #expect(row(.codex, .approval()).status == "Off")
    }

    @Test func onReadsOn() {
        #expect(row(.claude, .approval(on: [.claude])) == HookRowModel(
            status: "On", dot: nil, level: .tertiary, switchOn: true, switchEnabled: true, offersRepair: false))
        #expect(row(.codex, .approval(on: [.claude])).status == "Off", "the other agent is not on")
    }

    @Test func aRunningChangeSaysWhichWayAndOnlyTurningOnCanBeCalledOff() {
        let turningOn = row(.claude, .approval(on: [.claude], running: [.claude]))
        #expect(turningOn.status == "Turning on…" && turningOn.switchOn && turningOn.switchEnabled)
        let turningOff = row(.claude, .approval(running: [.claude]))
        #expect(turningOff.status == "Turning off…" && !turningOff.switchOn && !turningOff.switchEnabled)
    }

    @Test func aFailedChangeIsARedDotAndTheSwitchIsBackOff() {
        let failed = row(.claude, .approval(failed: [.claude]))
        #expect(failed == HookRowModel(
            status: "Couldn’t update Claude Code’s settings", dot: .red, level: .secondary,
            switchOn: false, switchEnabled: true, offersRepair: false))
    }

    @Test func codexThatHasNotTrustedTheHookIsAmberWithRepairAndStaysOn() {
        let untrusted = row(.codex, .approval(on: [.codex], untrusted: [.codex]))
        #expect(untrusted == HookRowModel(
            status: "Approval hook trust is unconfirmed", dot: .amber, level: .secondary,
            switchOn: true, switchEnabled: true, offersRepair: true))
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func withTheAgentsHooksOffASwitchSavedOffIsDimmedAndOneSavedOnCanStillBeTurnedOff(agent: AgentID) {
        let needs = "Needs \(SystemRows.name(agent)) hooks"
        #expect(row(agent, .approval(base: .nothingInstalled)) == HookRowModel(
            status: needs, dot: nil, level: .tertiary, switchOn: false, switchEnabled: false, offersRepair: false))
        #expect(row(agent, .approval(base: .nothingInstalled, on: [agent])) == HookRowModel(
            status: needs, dot: nil, level: .tertiary, switchOn: true, switchEnabled: true, offersRepair: false))
    }

    @Test func aPartialClaudeInstallStillHasHooksOn() {
        let state = SystemSettingsState.approval(base: .claudePartial)
        #expect(row(.claude, state).switchEnabled)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func beforeTheStatusArrivesTheRowChecksAndOnlyASwitchSavedOnIsATarget(agent: AgentID) {
        #expect(row(agent, .approval(base: .checking)) == HookRowModel(
            status: "Checking…", dot: nil, level: .tertiary, switchOn: false, switchEnabled: false, offersRepair: false))
        #expect(row(agent, .approval(base: .checking, on: [agent])) == HookRowModel(
            status: "Checking…", dot: nil, level: .tertiary, switchOn: true, switchEnabled: true, offersRepair: false))
        #expect(SystemRows.hooksAreOn(agent: agent, .checking) == nil)
    }

    @Test func aFailedHookUpdateThatKeptEventsStillCountsAsHooksOn() {
        var state = SystemSettingsState.healthy
        state.hooks[.claude] = HookState(condition: .failed(.update), lastCount: 13)
        #expect(SystemRows.hooksAreOn(agent: .claude, state) == true)
        state.hooks[.claude] = HookState(condition: .failed(.read))
        #expect(SystemRows.hooksAreOn(agent: .claude, state) == false)
    }

    @Test func theConfirmLineNamesTheAgentAndSaysNothingIsAllowedForYou() {
        let claude = SystemRows.turnOnPrompt(agent: .claude)
        #expect(claude.question == "Answer Claude Code’s permission requests in Bellhop?")
        #expect(claude.consequence == "Adds a hook to Claude Code’s settings. Nothing is ever allowed for you.")
        #expect(claude.cancel == "Cancel" && claude.confirm == "Turn On")
        #expect(SystemRows.turnOnPrompt(agent: .codex).question == "Answer Codex’s permission requests in Bellhop?")
    }

    @Test func theFootersGrowWithWhatIsOn() {
        func texts(_ state: SystemSettingsState) -> [String] { SystemRows.approvalFooters(state).map(\.text) }
        #expect(texts(.approval()) == [SystemRows.approvalFooter])
        #expect(texts(.approval(on: [.claude])) == [SystemRows.approvalFooter, SystemRows.approvalAppliesFooter])
        #expect(texts(.approval(on: [.codex])) ==
                [SystemRows.approvalFooter, SystemRows.approvalCodexRestartFooter, SystemRows.approvalCodexFooter])
        #expect(texts(.approval(on: [.claude, .codex])).count == 3)
        #expect(SystemRows.approvalFooter.hasPrefix("Bellhop shows the whole request and waits for your click."))
        #expect(SystemRows.approvalAppliesFooter == "Applies to sessions started from now on. Restart the ones already open.")
        #expect(SystemRows.approvalCodexFooter.hasPrefix("While a request waits here, Codex hides its own prompt for up to 2 minutes."))
    }

    @Test func aSwitchThatNeedsHooksAddsNoFooter() {
        func texts(_ state: SystemSettingsState) -> [String] { SystemRows.approvalFooters(state).map(\.text) }
        let none = SystemSettingsState.approval(base: .nothingInstalled, on: [.claude, .codex])
        #expect(texts(none) == [SystemRows.approvalFooter], "both read Needs hooks: only the standing promise")
        var codexOnly = SystemSettingsState.approval(on: [.claude, .codex])
        codexOnly.hooks[.claude] = .counted(0, of: 13)
        #expect(texts(codexOnly) == [SystemRows.approvalFooter, SystemRows.approvalCodexRestartFooter, SystemRows.approvalCodexFooter])
        var claudeOnly = SystemSettingsState.approval(on: [.claude, .codex])
        claudeOnly.hooks[.codex] = .notInstalled
        #expect(texts(claudeOnly) == [SystemRows.approvalFooter, SystemRows.approvalAppliesFooter],
                "Codex needs hooks, so its line is gone")
        #expect(texts(.approval(base: .checking, on: [.claude])) == [SystemRows.approvalFooter], "not known yet")
    }

    @Test(arguments: [HookState.Condition.installed, .needsReload])
    func codexFooterScopesRestartToTheAffectedInstances(condition: HookState.Condition) {
        var state = SystemSettingsState.approval(on: [.codex])
        state.hooks[.codex] = HookState(condition: condition)
        #expect(SystemRows.approvalFooters(state).map(\.text) == [
            SystemRows.approvalFooter, "Restart Codex in VS Code or Terminal if it was open when you turned this on.",
            SystemRows.approvalCodexFooter,
        ])
        state.localApproval.on.insert(.claude)
        #expect(SystemRows.approvalFooters(state).map(\.text) == [
            SystemRows.approvalFooter, "Restart any Claude sessions and Codex hosts open when you turned this on.",
            SystemRows.approvalCodexFooter,
        ])
    }

    @Test func anApprovalChangeInFlightDimsTheHookRowButKeepsItsWords() {
        let settled = SystemRows.hookRow(agent: .claude, .healthy)
        for state in [SystemSettingsState.approval(running: [.claude]), .approval(syncing: [.claude])] {
            let dimmed = SystemRows.hookRow(agent: .claude, state)
            #expect(dimmed.status == settled.status && dimmed.switchOn == settled.switchOn)
            #expect(!dimmed.switchEnabled && !dimmed.offersRepair && !dimmed.offersUpdate)
            #expect(SystemRows.hookRow(agent: .codex, state) == SystemRows.hookRow(agent: .codex, .healthy), "only that agent")
        }
        var outdated = SystemSettingsState.outdated
        outdated.localApproval.syncing = [.claude]
        #expect(!SystemRows.hookRow(agent: .claude, outdated).offersUpdate && !SystemRows.hookRow(agent: .claude, outdated).switchEnabled)
        var partial = SystemSettingsState.claudePartial
        partial.localApproval.syncing = [.claude]
        #expect(!SystemRows.hookRow(agent: .claude, partial).offersRepair)
    }

    @Test func aHooksCommandInFlightLeavesAnOnSwitchFreeToTurnOffAndNothingElse() {
        var state = SystemSettingsState.approval(on: [.claude])
        state.running[.claude] = .removing
        let waiting = SystemRows.approvalRow(agent: .claude, state)
        #expect(waiting.status == "Waiting for Claude Code hooks…" && waiting.switchOn)
        #expect(waiting.switchEnabled && !waiting.offersRepair, "off saves at once; the entry catches up")
        #expect(SystemRows.approvalRow(agent: .codex, state).switchEnabled, "only that agent")
        state.localApproval.untrusted = [.claude]
        #expect(!SystemRows.approvalRow(agent: .claude, state).offersRepair, "no Repair while the hooks change")

        var off = SystemSettingsState.approval()
        off.running[.claude] = .removing
        let blocked = SystemRows.approvalRow(agent: .claude, off)
        #expect(blocked.status == "Waiting for Claude Code hooks…" && !blocked.switchOn)
        #expect(!blocked.switchEnabled, "turning on still waits for the hooks command")
    }

    private func answer(_ agent: AgentID, _ state: SystemSettingsState) -> ApprovalAnswer? {
        SystemRows.approvalAnswer(agent: agent, state, row: row(agent, state))
    }

    @Test func aSocketFailureChangesWhereToAnswerForEachOptedInAgent() throws {
        var state = SystemSettingsState.approval(on: [.claude])
        let available = try #require(answer(.claude, state))
        #expect(available.savedLabel == "Saved · On")
        #expect(available.spoken(switchOn: true, switchEnabled: true) == "Saved on, Set to answer in Bellhop for new sessions")
        let off = try #require(answer(.codex, state))
        #expect(off.savedLabel == "Saved · Off")
        #expect(off.spoken(switchOn: false, switchEnabled: true) == "Saved off, Answer in Terminal")
        state.approvalUnreachable = true
        let unavailable = try #require(answer(.claude, state))
        #expect(unavailable.savedLabel == available.savedLabel)
        #expect(unavailable.destination == "Answer in Terminal")
        #expect(unavailable.reason == SystemRows.approvalUnreachableReason)
        #expect(unavailable.spoken(switchOn: true, switchEnabled: true)
                == "Saved on, Answer in Terminal, \(SystemRows.approvalUnreachableReason)")
        #expect(row(.claude, state).switchOn && row(.claude, state).switchEnabled)
        #expect(answer(.codex, state) == off)
        #expect(answer(.agy, state) == nil)
        state.localApproval.on.insert(.codex)
        #expect(answer(.codex, state) == unavailable)
    }

    @Test(arguments: LocalApprovalSetting.agents, [false, true])
    func aRowKeepsItsOwnReasonWhenTheAgentCannotUseBellhop(agent: AgentID, unreachable: Bool) throws {
        let needs = "Needs \(SystemRows.name(agent)) hooks"
        // Codex's approval hook is an entry of its own, so with the listener up it may still run.
        let savedOnDestination = agent == .codex && !unreachable ? "Bellhop availability unknown" : "Answer in Terminal"
        func spoken(savedOn: Bool) throws -> String {
            var state = SystemSettingsState.approval(base: .nothingInstalled, on: savedOn ? [agent] : [])
            state.approvalUnreachable = unreachable
            let presentation = try #require(answer(agent, state))
            #expect(presentation.destination == (savedOn ? savedOnDestination : "Answer in Terminal"))
            #expect(presentation.reason == needs)
            let drawn = row(agent, state)
            return presentation.spoken(switchOn: drawn.switchOn, switchEnabled: drawn.switchEnabled)
        }
        #expect(try spoken(savedOn: true) == "Saved on, \(savedOnDestination), \(needs)")
        #expect(try spoken(savedOn: false)
                == "Saved off, Switch off, Unavailable, Answer in Terminal, \(needs)")
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func beforeTheStatusArrivesTheSpokenLabelPromisesNoDestinationAndNoRetry(agent: AgentID) throws {
        var state = SystemSettingsState.approval(base: .checking, on: [agent])
        let pending = try #require(answer(agent, state))
        let drawn = row(agent, state)
        #expect(pending.spoken(switchOn: drawn.switchOn, switchEnabled: drawn.switchEnabled)
                == "Saved on, Checking where to answer")
        state.approvalUnreachable = true
        let down = try #require(answer(agent, state))
        #expect(down.spoken(switchOn: drawn.switchOn, switchEnabled: drawn.switchEnabled)
                == "Saved on, Answer in Terminal, Bellhop can’t receive requests. After the hook check, turn this off and on.")
    }

    @Test(arguments: [HookState.Condition.installed, .untrusted, .trustUnknown, .needsReload])
    func theApprovalRowsOwnRepairTakesPriorityOverHookStatus(condition: HookState.Condition) throws {
        var state = SystemSettingsState.approval(on: [.codex], untrusted: [.codex])
        state.hooks[.codex] = HookState(condition: condition)
        #expect(row(.codex, state).offersRepair)
        let codex = try #require(answer(.codex, state))
        #expect(codex.destination == "Bellhop availability unknown")
        #expect(codex.reason == "Approval hook trust is unconfirmed. Choose Repair.")
    }

    @Test func savedCodexApprovalUsesHookStatusAfterRelaunch() throws {
        let cases: [(HookState.Condition, String, String)] = [
            (.untrusted, "Bellhop availability unknown", "Codex hasn’t trusted Bellhop’s hooks. Use Repair above."),
            (.trustUnknown, "Bellhop availability unknown", "Couldn’t confirm hook trust. Use Repair above."),
            (.needsReload, "Answer in Bellhop if the approval hook has loaded", "Use Codex’s prompt where it still needs a restart."),
        ]
        for (condition, destination, reason) in cases {
            var state = SystemSettingsState.approval(on: [.claude, .codex])
            state.hooks[.codex] = HookState(condition: condition)
            #expect(state.localApproval.untrusted.isEmpty)
            let codex = try #require(answer(.codex, state))
            #expect(codex.destination == destination)
            #expect(codex.savedLabel == "Saved · On" && codex.reason == reason)
            #expect(row(.codex, state).switchOn && row(.codex, state).switchEnabled)
            #expect(!row(.codex, state).offersRepair, "the lower row does not gain a new control")
            #expect(SystemRows.hookRow(agent: .codex, state).offersRepair == (condition != .needsReload))
            #expect(codex.level == .secondary)
            #expect(answer(.claude, state)?.destination == "Set to answer in Bellhop for new sessions")
            state.hooks[.codex] = HookState(condition: .installed)
            let installed = try #require(answer(.codex, state))
            #expect(installed.destination == "Answer in Bellhop if the approval hook has loaded" && installed.reason == nil)
        }
    }

    @Test(arguments: [
        (Int32(2), "Codex hooks: 10/10 events installed, untrusted; run bellhop-hook codex-install",
         "Codex hasn’t trusted Bellhop’s hooks. Use Repair above."),
        (Int32(1), "Codex hooks: 9/10 events installed", "Needs Codex hooks"),
    ])
    func aCodexStatusThatCoversEveryHookDoesNotSendASavedApprovalToTheTerminal(
        exitCode: Int32, output: String, reason: String) throws {
        var state = SystemSettingsState.approval(on: [.codex])
        state.hooks[.codex] = HookState.codex(exitCode: exitCode, output: output)
        let on = try #require(answer(.codex, state))
        let onSwitch = row(.codex, state)
        #expect(on.destination == "Bellhop availability unknown")
        #expect(on.reason == reason && on.savedLabel == "Saved · On" && on.level == .secondary)
        let spoken = on.spoken(switchOn: onSwitch.switchOn, switchEnabled: onSwitch.switchEnabled)
        #expect(spoken.contains("Bellhop availability unknown, \(reason)"))
        #expect(!spoken.contains("Answer in Terminal"))

        state.localApproval.on = []
        let off = try #require(answer(.codex, state))
        #expect(off.destination == "Answer in Terminal" && off.savedLabel == "Saved · Off")
        let offSwitch = row(.codex, state)
        #expect(off.spoken(switchOn: offSwitch.switchOn, switchEnabled: offSwitch.switchEnabled)
                .contains("Answer in Terminal"))

        state.localApproval.on = [.codex]
        state.hooks[.codex] = HookState.codex(exitCode: 0, output: "Codex hooks: 10/10 events installed, trusted")
        let trusted = try #require(answer(.codex, state))
        #expect(trusted.destination == "Answer in Bellhop if the approval hook has loaded" && trusted.reason == nil)
    }

    enum CodexHooksFile: CaseIterable {
        case missing, otherHooksOnly, unreadable, mentionsBellhop

        var provesNoHook: Bool { self == .missing || self == .otherHooksOnly }

        func make() throws -> URL {
            let url = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-approval-\(UUID().uuidString).json")
            switch self {
            case .missing: break
            case .otherHooksOnly: try Data(#"{"hooks":{}}"#.utf8).write(to: url)
            case .unreadable: try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            case .mentionsBellhop: try Data("bellhop-hook".utf8).write(to: url)
            }
            return url
        }
    }

    @Test(arguments: CodexHooksFile.allCases)
    func onlyAFileProvenToHaveNoHookSendsASavedCodexApprovalToTheTerminal(file: CodexHooksFile) throws {
        let fake = FakeHookRunner()
        let url = try file.make()
        let hooks = CodexHooks(binary: "/fake/bellhop-hook", hooksURL: { url }, runner: fake.runner)
        hooks.refresh()
        if file == .mentionsBellhop { fake.answer(0, 1, "Codex hooks: 9/10 events installed") }

        var state = SystemSettingsState.approval(on: [.codex])
        state.hooks[.codex] = hooks.state
        #expect(hooks.state.condition == .notInstalled && hooks.state.absentFromFile == file.provesNoHook)
        let on = try #require(answer(.codex, state))
        #expect(on.destination == (file.provesNoHook ? "Answer in Terminal" : "Bellhop availability unknown"))
        #expect(on.reason == "Needs Codex hooks" && on.savedLabel == "Saved · On" && on.level == .secondary)

        state.localApproval.on = []
        let off = try #require(answer(.codex, state))
        #expect(off.destination == "Answer in Terminal" && off.reason == "Needs Codex hooks")
        #expect(off.savedLabel == "Saved · Off")
    }

    @Test func aDownListenerOrAnotherAgentsMissingHooksStillAnswerInTheTerminal() throws {
        var codex = SystemSettingsState.approval(on: [.codex])
        codex.hooks[.codex] = HookState.codex(exitCode: 1, output: "Codex hooks: 9/10 events installed")
        codex.approvalUnreachable = true
        let unreachable = try #require(answer(.codex, codex))
        #expect(unreachable.destination == "Answer in Terminal" && unreachable.reason == "Needs Codex hooks")

        let claude = try #require(answer(.claude, .approval(base: .nothingInstalled, on: [.claude])))
        #expect(claude.destination == "Answer in Terminal" && claude.reason == "Needs Claude Code hooks")
    }

    @Test func listenerFailureTakesPriorityWithoutRemovingRepair() throws {
        for condition in [HookState.Condition.installed, .untrusted, .trustUnknown, .needsReload] {
            var state = SystemSettingsState.approval(on: [.codex])
            state.hooks[.codex] = HookState(condition: condition)
            let connection = SystemRows.hookRow(agent: .codex, state)
            let approval = row(.codex, state)
            state.approvalUnreachable = true
            let result = try #require(answer(.codex, state))
            #expect(result.destination == "Answer in Terminal")
            #expect(result.reason == SystemRows.approvalUnreachableReason)
            #expect(result.level == .secondary)
            #expect(SystemRows.hookRow(agent: .codex, state) == connection)
            #expect(row(.codex, state) == approval)
        }

        var state = SystemSettingsState.approval(base: .codexUntrusted, on: [.codex], untrusted: [.codex])
        state.approvalUnreachable = true
        #expect(row(.codex, state).offersRepair)
        #expect(answer(.codex, state)?.reason == SystemRows.approvalUnreachableReason)
    }

    @Test func listenerFailureAdvisesWaitingUntilTheApprovalHookSyncFinishes() throws {
        var state = SystemSettingsState.approval(on: [.claude], syncing: [.claude])
        let availableSwitch = row(.claude, state)
        #expect(availableSwitch.switchOn && availableSwitch.switchEnabled)
        state.approvalUnreachable = true
        let waiting = try #require(answer(.claude, state))
        #expect(waiting.destination == "Answer in Terminal" && waiting.level == .secondary)
        #expect(waiting.reason == "Bellhop can’t receive requests. Wait for the hook change to finish.")
        #expect(row(.claude, state) == availableSwitch)
        state.localApproval.syncing.remove(.claude)
        #expect(answer(.claude, state)?.reason == SystemRows.approvalUnreachableReason)
        state.approvalUnreachable = false
        #expect(answer(.claude, state)?.destination == "Set to answer in Bellhop for new sessions")
        #expect(answer(.claude, state)?.level == .tertiary)
    }

    @Test func listenerFailureNamesRepairWhenTheApprovalSwitchCannotBeRetried() {
        var state = SystemSettingsState.approval(on: [.claude])
        state.hooks[.claude] = HookState(condition: .failed(.read))
        state.approvalUnreachable = true
        #expect(row(.claude, state).switchOn && row(.claude, state).switchEnabled, "it can still be turned off")
        #expect(SystemRows.hookRow(agent: .claude, state).offersRepair)
        #expect(answer(.claude, state)?.destination == "Answer in Terminal")
        #expect(answer(.claude, state)?.reason == "Bellhop can’t receive requests. Repair the hooks above first.")

        // Hooks that can be read and are on leave the switch to retry with, not Repair.
        state.hooks[.claude] = HookState(condition: .failed(.read), lastCount: 13)
        #expect(answer(.claude, state)?.reason == SystemRows.approvalUnreachableReason)
    }

    @Test func aPartialInstallOrFailedUpdateLeavesAvailabilityUnknown() throws {
        let cases: [(HookState, String)] = [
            (.counted(9, of: 13), "Some hooks are missing or changed. Use Repair above."),
            (HookState(condition: .failed(.update), lastCount: 13), "Couldn’t update Claude Code’s hooks. Use Repair above."),
            (HookState(condition: .failed(.read)), "Couldn’t read Claude Code’s hooks. Use Repair above."),
        ]
        for (hook, reason) in cases {
            var state = SystemSettingsState.approval(on: [.claude])
            state.hooks[.claude] = hook
            let claude = try #require(answer(.claude, state))
            #expect(claude.destination == "Bellhop availability unknown")
            #expect(claude.reason == reason && claude.savedLabel == "Saved · On")
            #expect(SystemRows.hookRow(agent: .claude, state).offersRepair)
        }
    }

    @Test func pendingChecksAndHookChangesDoNotPromiseADestination() throws {
        let checking = SystemSettingsState.approval(base: .checking, on: [.claude])
        var installing = SystemSettingsState.approval(on: [.claude])
        installing.running[.claude] = .installing
        let starting = SystemSettingsState.approval(on: [.claude], running: [.claude])
        let syncing = SystemSettingsState.approval(on: [.claude], syncing: [.claude])
        let cases: [(SystemSettingsState, String?)] = [
            (checking, nil), (installing, "Waiting for Claude Code hooks…"),
            (starting, "Turning on…"), (syncing, "Updating the approval hook…"),
        ]
        for (state, reason) in cases {
            let pending = try #require(answer(.claude, state))
            #expect(pending.destination == "Checking where to answer")
            #expect(pending.savedLabel == "Saved · On" && pending.reason == reason && pending.level == .tertiary)
            #expect(answer(.codex, state)?.destination == "Answer in Terminal")
        }
        let startingAnswer = try #require(answer(.claude, starting))
        let startingSwitch = row(.claude, starting)
        #expect(startingAnswer.spoken(switchOn: startingSwitch.switchOn, switchEnabled: startingSwitch.switchEnabled)
                == "Saved on, Checking where to answer, Turning on…")
        let stopping = SystemSettingsState.approval(running: [.claude])
        let stoppingAnswer = try #require(answer(.claude, stopping))
        let stoppingSwitch = row(.claude, stopping)
        #expect(stoppingAnswer.spoken(switchOn: stoppingSwitch.switchOn, switchEnabled: stoppingSwitch.switchEnabled)
                == "Saved off, Switch off, Unavailable, Answer in Terminal, Turning off…")
        installing.approvalUnreachable = true
        #expect(answer(.claude, installing)?.reason == "Bellhop can’t receive requests. Wait for the hook change to finish.")
        #expect(answer(.claude, installing)?.destination == "Answer in Terminal")
        var disabled = checking
        disabled.approvalUnreachable = true
        #expect(answer(.claude, disabled)?.destination == "Answer in Terminal")
        #expect(answer(.claude, disabled)?.reason
                == "Bellhop can’t receive requests. After the hook check, turn this off and on.")
    }

    @Test func reasonTextFitsBesideTheSavedLabelAndControls() throws {
        let font = NSFont.systemFont(ofSize: 10)
        // The switch and its trailing inset use 38 pt. Count the spacer and saved-label padding too.
        let content = Metrics.expandedWidth - 2 * SettingsGrid.marginEdge - 38 - 12 - 6
        var unreachable = SystemSettingsState.approval(on: [.claude])
        unreachable.approvalUnreachable = true
        var disabled = SystemSettingsState.approval(base: .checking, on: [.claude])
        disabled.approvalUnreachable = true
        var unreachableWithRepair = SystemSettingsState.approval(on: [.codex], untrusted: [.codex])
        unreachableWithRepair.approvalUnreachable = true
        var waiting = unreachable
        waiting.running[.claude] = .installing
        var failedRead = unreachable
        failedRead.hooks[.claude] = HookState(condition: .failed(.read))
        let cases: [(AgentID, SystemSettingsState)] = [
            (.claude, unreachable), (.claude, disabled), (.codex, unreachableWithRepair),
            (.claude, waiting), (.claude, failedRead),
            (.codex, .approval(base: .codexUntrusted, on: [.codex])),
            (.codex, .approval(base: .nothingInstalled, on: [.codex])),
            (.codex, .approval(on: [.codex], untrusted: [.codex])),
            (.codex, SettingsMenuDemoState.hooksApprovalReload.system),
            (.codex, SettingsMenuDemoState.hooksApprovalTrustUnknown.system),
            (.claude, .approval(base: .claudePartial, on: [.claude])),
            (.claude, .approval(base: .failed, on: [.claude])),
        ]
        for (agent, state) in cases {
            let presentation = try #require(answer(agent, state))
            let reason = try #require(presentation.reason)
            let switchRow = row(agent, state)
            let repair = switchRow.offersRepair
                ? ("Repair" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]).width + 30
                : 0
            let dot: CGFloat = switchRow.dot == nil ? 0 : 12
            let saved = (presentation.savedLabel as NSString).size(withAttributes: [.font: font]).width
            let reasonWidth = (reason as NSString).size(withAttributes: [.font: font]).width
            #expect(reasonWidth.rounded(.up) <= content - saved - repair - dot, "\(reason) fits on one line")
            let destinationFont = NSFont.systemFont(ofSize: 11, weight: .medium)
            let destinationWidth = (presentation.destination as NSString).size(withAttributes: [.font: destinationFont]).width
            #expect(destinationWidth.rounded(.up) <= content - saved - repair, "\(presentation.destination) fits on one line")
        }
    }

    /// The page's height is built from line counts. This is the same text in the same font at the
    /// footer's width, so a longer paragraph or a narrower page cannot clip one unnoticed.
    @Test func everyFooterTakesNoMoreLinesThanTheHeightAllowsFor() {
        let width = 560 - 2 * (SettingsGrid.inset + SettingsGrid.pad)
        let font = NSFont.systemFont(ofSize: 11)
        var bothOnWithReload = SettingsMenuDemoState.hooksApprovalReload.system
        bothOnWithReload.localApproval.on.insert(.claude)
        let states: [SystemSettingsState] = [
            .approval(on: [.claude, .codex]), SettingsMenuDemoState.hooksApprovalReload.system, bothOnWithReload,
        ]
        for footer in states.flatMap(SystemRows.approvalFooters) {
            let bounds = (footer.text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                attributes: [.font: font])
            let lines = Int((bounds.height / (font.ascender - font.descender + font.leading)).rounded())
            #expect(lines <= footer.lines, "\(footer.text) wraps to \(lines) lines")
        }
    }

    @Test func theHooksPageGrowsForEachFooterAndEachQuestionAndFitsTheTallestPage() {
        func hooks(question: CGFloat, footerLines: [Int]) -> CGFloat {
            SettingsLayout.hooks(question: question, footerLines: footerLines, hookRows: 3, approvalRows: 3)
        }
        let off = hooks(question: 0, footerLines: [2])
        #expect(SettingsLayout.height(for: .hooks) == off)
        #expect(hooks(question: 0, footerLines: [2, 1]) > off)
        #expect(hooks(question: SettingsLayout.approvalQuestion, footerLines: [2]) > off)
        let tallest = hooks(question: SettingsLayout.approvalQuestion, footerLines: [2, 1, 2])
        #expect(tallest > SettingsLayout.full, "the content outgrows the panel, which is made as tall as the tallest page")
        #expect(SettingsLayout.height(for: .hooks) <= SettingsLayout.full)
    }
}

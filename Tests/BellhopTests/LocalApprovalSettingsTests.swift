import AppKit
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

// MARK: - The setting

@Suite struct LocalApprovalSettingTests {
    @Test(arguments: HookAgent.allCases)
    func everyAgentIsOffWhenNothingWasEverStored(agent: HookAgent) {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        #expect(!LocalApprovalSetting.isOn(agent, in: suite.defaults), "an upgrade with no stored value stays off")
        #expect(!LocalApprovalControls(defaults: suite.defaults).isOn(agent))
    }

    @Test func aValueThatIsNotABooleanReadsAsOff() {
        let suite = PrivateDefaults()
        defer { suite.remove() }
        for stray: Any in ["yes", "true", "1", [1], Data()] {
            suite.defaults.set(stray, forKey: "localApproval.claude")
            #expect(!LocalApprovalSetting.isOn(.claude, in: suite.defaults), "\(stray)")
        }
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

    @Test func theKeysAreTheOnesThePlanNames() {
        #expect(LocalApprovalSetting.key(for: .claude) == "localApproval.claude")
        #expect(LocalApprovalSetting.key(for: .codex) == "localApproval.codex")
    }
}

// MARK: - Keeping the hook entry in step

@Suite struct ApprovalHooksTests {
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

    @Test(arguments: LocalApprovalSetting.agents, ApprovalHooksTests.combinations)
    func allEightCombinationsInstallOnlyWhenHooksAreOnAndEitherApprovalIs(
        agent: HookAgent, combination: (hooks: Bool, local: Bool, phone: Bool)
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
        (HookAgent.claude, true, Int32(0), ApprovalSyncResult.installed),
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
    func theExitCodeDecidesTheResult(agent: HookAgent, installing: Bool, code: Int32, expected: ApprovalSyncResult) {
        #expect(ApprovalHooks.result(exitCode: code, agent: agent, installing: installing) == expected)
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

@Suite struct ApprovalRowTests {
    private func row(_ agent: HookAgent, _ state: SystemSettingsState) -> HookRowModel {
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

    @Test func aRunningChangeDimsTheSwitchAndSaysWhichWay() {
        let turningOn = row(.claude, .approval(on: [.claude], running: [.claude]))
        #expect(turningOn.status == "Turning on…" && turningOn.switchOn && !turningOn.switchEnabled)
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
            status: "Codex hasn’t trusted the hook yet", dot: .amber, level: .secondary,
            switchOn: true, switchEnabled: true, offersRepair: true))
    }

    @Test func withTheAgentsHooksOffTheSwitchIsDimmedReadsNeedsHooksAndIsOff() {
        let state = SystemSettingsState.approval(base: .nothingInstalled, on: [.claude, .codex])
        for agent in LocalApprovalSetting.agents {
            let dimmed = row(agent, state)
            #expect(dimmed.status == "Needs \(agent.name) hooks")
            #expect(!dimmed.switchOn && !dimmed.switchEnabled && !dimmed.offersRepair, "\(agent)")
        }
    }

    @Test func aPartialClaudeInstallStillHasHooksOn() {
        let state = SystemSettingsState.approval(base: .claudePartial)
        #expect(row(.claude, state).switchEnabled)
    }

    @Test func beforeTheStatusArrivesTheRowChecksAndIsNotATarget() {
        let state = SystemSettingsState.approval(base: .checking, on: [.claude])
        #expect(row(.claude, state).status == "Checking…" && !row(.claude, state).switchEnabled)
        #expect(SystemRows.hooksAreOn(agent: .claude, .checking) == nil)
    }

    @Test func aFailedHookUpdateThatKeptEventsStillCountsAsHooksOn() {
        var state = SystemSettingsState.healthy
        state.claude = .failed(.update, last: 13)
        #expect(SystemRows.hooksAreOn(agent: .claude, state) == true)
        state.claude = .failed(.read, last: nil)
        #expect(SystemRows.hooksAreOn(agent: .claude, state) == false)
    }

    @Test func theConfirmLineIsTheOneInThePlan() {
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
                [SystemRows.approvalFooter, SystemRows.approvalAppliesFooter, SystemRows.approvalCodexFooter])
        #expect(texts(.approval(on: [.claude, .codex])).count == 3)
        #expect(SystemRows.approvalFooter.hasPrefix("Bellhop shows the whole request and waits for your click."))
        #expect(SystemRows.approvalAppliesFooter == "Applies to sessions started from now on. Restart the ones already open.")
        #expect(SystemRows.approvalCodexFooter.hasPrefix("While a request waits here, Codex hides its own prompt for up to 2 minutes."))
    }

    /// The page's height is built from line counts. This is the same text in the same font at the
    /// footer's width, so a longer paragraph or a narrower page cannot clip one unnoticed.
    @Test func everyFooterTakesNoMoreLinesThanTheHeightAllowsFor() {
        let width = 560 - 2 * (SettingsGrid.inset + SettingsGrid.pad)
        let font = NSFont.systemFont(ofSize: 11)
        let all = SystemRows.approvalFooters(.approval(on: [.claude, .codex]))
        for footer in all {
            let bounds = (footer.text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                attributes: [.font: font])
            let lines = Int((bounds.height / (font.ascender - font.descender + font.leading)).rounded())
            #expect(lines <= footer.lines, "\(footer.text) wraps to \(lines) lines")
        }
    }

    @Test func theHooksPageGrowsForEachFooterAndEachQuestionAndFitsTheTallestPage() {
        let off = SettingsLayout.hooks(question: 0, footerLines: [2])
        #expect(SettingsLayout.height(for: .hooks) == off)
        #expect(SettingsLayout.hooks(question: 0, footerLines: [2, 1]) > off)
        #expect(SettingsLayout.hooks(question: SettingsLayout.approvalQuestion, footerLines: [2]) > off)
        let tallest = SettingsLayout.hooks(question: SettingsLayout.approvalQuestion, footerLines: [2, 1, 2])
        #expect(tallest <= SettingsLayout.full, "the panel is made as tall as the tallest page")
    }
}

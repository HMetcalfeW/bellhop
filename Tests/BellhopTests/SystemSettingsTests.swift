import Carbon.HIToolbox
import Foundation
import Testing
@testable import Bellhop

// Every string fed to the parsers below is the real output of `bellhop-hook`: Installer.swift:84
// prints `Bellhop hooks: n/13 events installed`, and CodexInstaller maps its statuses to exit codes
// 0 to 5 that `CodexHookState(exitCode:)` reads.

private let claudeOutput: (Int) -> String = { "Bellhop hooks: \($0)/13 events installed\n" }

/// Antigravity is off unless a test says otherwise, as it is on a Mac that never switched it on.
private func state(_ claude: ClaudeHookStatus, _ codex: CodexHookState, agy: AgyHookState = .notInstalled,
                   running: [HookAgent: HookCommand] = [:]) -> SystemSettingsState {
    SystemSettingsState(claude: claude, codex: codex, agy: agy, running: running)
}

private let claudeAll = ClaudeHookStatus.installed(count: 13, total: 13)
private let claudeNine = ClaudeHookStatus.installed(count: 9, total: 13)
private let claudeNone = ClaudeHookStatus.installed(count: 0, total: 13)
private let readFailed = ClaudeHookStatus.failed(.read, last: nil)
private let updateFailed = ClaudeHookStatus.failed(.update, last: nil)

@Suite struct ClaudeHookStatusTests {
    @Test func thirteenOfThirteenParses() {
        #expect(ClaudeHookStatus(output: claudeOutput(13), exitCode: 0) == claudeAll)
    }

    @Test func nineOfThirteenParses() {
        #expect(ClaudeHookStatus(output: claudeOutput(9), exitCode: 1) == claudeNine)
    }

    @Test func zeroOfThirteenParsesAsNone() {
        #expect(ClaudeHookStatus(output: claudeOutput(0), exitCode: 1) == claudeNone)
    }

    @Test func aNonZeroExitWithAParsableCountIsAnInstalledCountNotAFailure() {
        for code: Int32 in [1, 2, 127] {
            #expect(ClaudeHookStatus(output: claudeOutput(9), exitCode: code) == claudeNine)
        }
    }

    @Test func theCountIsFoundAmongOtherLines() {
        let out = "noise\r\n  Bellhop hooks: 4/13 events installed  \nmore"
        #expect(ClaudeHookStatus(output: out, exitCode: 1) == .installed(count: 4, total: 13))
    }

    @Test(arguments: [
        "",
        "   \n",
        "garbled",
        "Bellhop hooks: 14/13 events installed\n",
        "Bellhop hooks: 13/12 events installed\n",
        "Bellhop hooks: 0/0 events installed\n",
        "Bellhop hooks: -1/13 events installed\n",
        "Bellhop hooks: +9/13 events installed\n",
        "Bellhop hooks: x/13 events installed\n",
        "Bellhop hooks: /13 events installed\n",
        "Bellhop hooks: 9/ events installed\n",
        "Bellhop hooks: 9/13/13 events installed\n",
        "Bellhop hooks: 9 of 13 events installed\n",
        "Bellhop hooks: 9/13\n",
        "bellhop hooks: 9/13 events installed\n",
        "Codex hooks: 13/13 events installed, trusted\n",
        "Could not parse /Users/someone/.claude/settings.json\n",
    ])
    func emptyGarbledAndOutOfRangeOutputIsFailed(output: String) {
        #expect(ClaudeHookStatus(output: output, exitCode: 0) == readFailed)
        #expect(ClaudeHookStatus(output: output, exitCode: 1) == readFailed)
    }

    @Test func theHelpersAgreeWithTheCount() {
        #expect(claudeAll.isComplete && !claudeAll.isPartial && claudeAll.hasAny)
        #expect(!claudeNine.isComplete && claudeNine.isPartial && claudeNine.hasAny)
        #expect(!claudeNone.isComplete && !claudeNone.isPartial && !claudeNone.hasAny)
        for status in [ClaudeHookStatus.unknown, readFailed, updateFailed] {
            #expect(!status.isComplete && !status.isPartial && !status.hasAny)
        }
    }

    @Test func theTotalIsWhateverTheOutputSays() {
        #expect(ClaudeHookStatus(output: "Bellhop hooks: 5/12 events installed\n", exitCode: 1)
                == .installed(count: 5, total: 12))
        #expect(ClaudeHookStatus(output: "Bellhop hooks: 14/14 events installed\n", exitCode: 0)
                == .installed(count: 14, total: 14))
        #expect(ClaudeHookStatus(output: "Bellhop hooks: 14/14 events installed\n", exitCode: 0).isComplete)
    }

    @Test func aReadFailureKeepsTheLastCount() {
        let garbled = "Could not parse /Users/someone/.claude/settings.json\n"
        #expect(ClaudeHookStatus(output: garbled, exitCode: 1, previous: claudeAll) == .failed(.read, last: 13))
        #expect(ClaudeHookStatus(output: garbled, exitCode: 1, previous: .failed(.update, last: 9))
                == .failed(.read, last: 9))
        #expect(ClaudeHookStatus(output: garbled, exitCode: 1, previous: .unknown) == readFailed)
    }

    @Test func anUpdateFailureKeepsTheLastRead() {
        #expect(claudeAll.afterUpdateFailure() == .failed(.update, last: 13))
        #expect(claudeNone.afterUpdateFailure() == .failed(.update, last: 0))
        #expect(ClaudeHookStatus.unknown.afterUpdateFailure() == updateFailed)
        #expect(readFailed.afterUpdateFailure() == updateFailed)
        #expect(ClaudeHookStatus.failed(.read, last: 9).afterUpdateFailure() == .failed(.update, last: 9))
    }
}

@Suite struct HooksSummaryTests {
    private func summary(_ claude: ClaudeHookStatus, _ codex: CodexHookState) -> HooksSummary {
        SystemRows.hooksSummary(state(claude, codex))
    }

    // One case per row of the Hooks summary table, in the table's order.

    @Test func checkingWhileEitherAgentIsUnknown() {
        let expected = HooksSummary(text: "Checking…", dot: nil)
        #expect(summary(.unknown, .active) == expected)
        #expect(summary(claudeAll, .unknown) == expected)
        #expect(summary(.unknown, .unknown) == expected)
    }

    @Test func aFailedClaudeCommandIsRed() {
        #expect(summary(updateFailed, .active) == HooksSummary(text: "Claude Code failed", dot: .red))
    }

    @Test func aCodexErrorIsRed() {
        #expect(summary(claudeAll, .error) == HooksSummary(text: "Codex failed", dot: .red))
    }

    @Test func bothFailedIsOneRedLine() {
        #expect(summary(updateFailed, .error) == HooksSummary(text: "2 failed", dot: .red))
    }

    @Test func codexNeedsReloadSaysRestartCodex() {
        #expect(summary(claudeAll, .needsReload) == HooksSummary(text: "Restart Codex", dot: .amber))
    }

    @Test func codexUntrustedNeedsRepair() {
        #expect(summary(claudeAll, .untrusted) == HooksSummary(text: "Codex needs repair", dot: .amber))
    }

    @Test func claudeWithSomeEventsNeedsRepair() {
        #expect(summary(claudeNine, .active) == HooksSummary(text: "Claude Code needs repair", dot: .amber))
    }

    @Test func bothNeedingRepairIsCounted() {
        #expect(summary(claudeNine, .untrusted) == HooksSummary(text: "2 need repair", dot: .amber))
    }

    @Test func nothingInstalledIsAmber() {
        #expect(summary(claudeNone, .notInstalled) == HooksSummary(text: "Not installed", dot: .amber))
    }

    @Test func theInstalledAgentsAreNamed() {
        #expect(summary(claudeAll, .active) == HooksSummary(text: "Claude Code, Codex", dot: nil))
        #expect(summary(claudeAll, .notInstalled) == HooksSummary(text: "Claude Code", dot: nil))
        #expect(summary(claudeNone, .active) == HooksSummary(text: "Codex", dot: nil))
    }

    // First match wins.

    @Test func aKnownProblemTakesPriorityOverAnotherAgentsPendingRead() {
        #expect(summary(.unknown, .error).text == "Codex failed")
        #expect(summary(updateFailed, .unknown).text == "Claude Code failed")
        #expect(summary(.unknown, .untrusted).text == "Codex needs repair")
    }

    @Test func failedBeatsRestartAndRepair() {
        #expect(summary(updateFailed, .untrusted).text == "Claude Code failed")
        #expect(summary(claudeNine, .error).text == "Codex failed")
        #expect(summary(updateFailed, .needsReload).text == "Claude Code failed")
    }

    @Test func restartBeatsRepair() {
        #expect(summary(claudeNine, .needsReload).text == "Restart Codex")
    }

    @Test func repairBeatsNotInstalled() {
        // Claude has some events and Codex has none: only Claude needs repair.
        #expect(summary(claudeNine, .notInstalled).text == "Claude Code needs repair")
        #expect(summary(claudeNone, .untrusted).text == "Codex needs repair")
    }

    // trustUnknown counts as installed and fine on the root.

    @Test func trustUnknownIsNotAProblemOnTheRoot() {
        #expect(summary(claudeAll, .trustUnknown) == HooksSummary(text: "Claude Code, Codex", dot: nil))
        #expect(summary(claudeNone, .trustUnknown) == HooksSummary(text: "Codex", dot: nil))
    }

    @Test func aRunningCommandDoesNotChangeTheRootsValue() {
        let s = state(claudeAll, .active, running: [.claude: .removing])
        #expect(SystemRows.hooksSummary(s).text == "Claude Code, Codex")
    }

    // Antigravity.

    private func summary(_ claude: ClaudeHookStatus, _ codex: CodexHookState, agy: AgyHookState) -> HooksSummary {
        SystemRows.hooksSummary(state(claude, codex, agy: agy))
    }

    @Test func checkingAlsoWaitsOnAntigravity() {
        let expected = HooksSummary(text: "Checking…", dot: nil)
        #expect(summary(claudeAll, .active, agy: .unknown) == expected)
        #expect(summary(claudeNone, .notInstalled, agy: .unknown) == expected)
        #expect(summary(updateFailed, .error, agy: .unknown) == HooksSummary(text: "2 failed", dot: .red))
        #expect(SystemRows.hooksSummary(state(claudeAll, .active, agy: .notInstalled)).text != "Checking…")
    }

    @Test func aNotInstalledAntigravityAddsNoWarningAndNoName() {
        #expect(summary(claudeAll, .active, agy: .notInstalled) == HooksSummary(text: "Claude Code, Codex", dot: nil))
        #expect(summary(claudeNone, .notInstalled, agy: .notInstalled) == HooksSummary(text: "Not installed", dot: .amber))
    }

    @Test func antigravityAloneIsNamedWithoutAWarning() {
        #expect(summary(claudeNone, .notInstalled, agy: .installed) == HooksSummary(text: "Antigravity CLI", dot: nil))
        #expect(summary(claudeAll, .notInstalled, agy: .installed) == HooksSummary(text: "Claude Code, Antigravity CLI", dot: nil))
    }

    @Test func threeInstalledAgentsReadAsACount() {
        #expect(summary(claudeAll, .active, agy: .installed) == HooksSummary(text: "3 agents", dot: nil))
        #expect(summary(claudeAll, .trustUnknown, agy: .installed) == HooksSummary(text: "3 agents", dot: nil))
    }

    @Test func antigravityProblemsAreCountedLikeTheOthers() {
        #expect(summary(claudeAll, .active, agy: .error) == HooksSummary(text: "Antigravity CLI failed", dot: .red))
        #expect(summary(claudeAll, .error, agy: .error) == HooksSummary(text: "2 failed", dot: .red))
        #expect(summary(updateFailed, .error, agy: .error) == HooksSummary(text: "3 failed", dot: .red))
        #expect(summary(claudeAll, .active, agy: .partial) == HooksSummary(text: "Antigravity CLI needs repair", dot: .amber))
        #expect(summary(claudeNine, .untrusted, agy: .partial) == HooksSummary(text: "3 need repair", dot: .amber))
        #expect(summary(claudeNine, .active, agy: .partial) == HooksSummary(text: "2 need repair", dot: .amber))
    }

    @Test func aTakenNameCountsAsFailedLikeAnyOtherAntigravityError() {
        #expect(summary(claudeAll, .active, agy: .nameTaken) == HooksSummary(text: "Antigravity CLI failed", dot: .red))
        #expect(summary(claudeAll, .error, agy: .nameTaken) == HooksSummary(text: "2 failed", dot: .red))
        #expect(summary(claudeNine, .needsReload, agy: .nameTaken).text == "Antigravity CLI failed")
    }

    @Test func aFailedAntigravityBeatsRepairAndRestart() {
        #expect(summary(claudeNine, .needsReload, agy: .error).text == "Antigravity CLI failed")
        #expect(summary(claudeAll, .needsReload, agy: .partial).text == "Restart Codex")
    }
}

@Suite struct AgyHookStateTests {
    @Test func theExitCodesOfAgyStatusMapToTheStates() {
        #expect(AgyHookState(exitCode: 0) == .installed)
        #expect(AgyHookState(exitCode: 1) == .notInstalled)
        #expect(AgyHookState(exitCode: 2) == .partial)
        #expect(AgyHookState(exitCode: 5) == .error)
    }

    @Test(arguments: [Int32(3), 4, 6, 127, 134, -1, 255])
    func anyOtherExitCodeIsAnError(_ code: Int32) {
        #expect(AgyHookState(exitCode: code) == .error)
    }

    @Test func aFailedInstallOrUninstallIsATakenNameOnlyForExitSix() {
        #expect(AgyHookState(failedCommandExitCode: 6) == .nameTaken)
        for code in [Int32(1), 2, 5, 7, 127, 134, -1] { #expect(AgyHookState(failedCommandExitCode: code) == .error, "\(code)") }
    }

    @Test func onlyInstalledAndNeedsRepairCountAsInstalled() {
        #expect(AgyHookState.installed.isInstalled && AgyHookState.partial.isInstalled)
        for state in [AgyHookState.unknown, .notInstalled, .error, .nameTaken] { #expect(!state.isInstalled) }
    }

    private func row(_ agy: AgyHookState, running: [HookAgent: HookCommand] = [:]) -> HookRowModel {
        SystemRows.hookRow(agent: .agy, state(claudeAll, .active, agy: agy, running: running))
    }

    @Test func eachStateHasItsRow() {
        #expect(row(.notInstalled) == HookRowModel(status: "Not installed", dot: nil, level: .tertiary,
                                                   switchOn: false, switchEnabled: true, offersRepair: false))
        #expect(row(.installed) == HookRowModel(status: "Installed", dot: nil, level: .tertiary,
                                                switchOn: true, switchEnabled: true, offersRepair: false))
        #expect(row(.partial) == HookRowModel(status: "Needs repair", dot: .amber, level: .secondary,
                                              switchOn: true, switchEnabled: true, offersRepair: true))
        #expect(row(.error) == HookRowModel(status: "Couldn’t read hooks.json", dot: .red, level: .secondary,
                                            switchOn: false, switchEnabled: true, offersRepair: true))
        #expect(row(.unknown) == HookRowModel(status: "Checking…", dot: nil, level: .tertiary,
                                              switchOn: false, switchEnabled: false, offersRepair: false))
    }

    @Test func aTakenNameHasItsOwnRowWithNoRepair() {
        #expect(row(.nameTaken) == HookRowModel(status: "Another hook is already named bellhop", dot: .red, level: .secondary,
                                                switchOn: false, switchEnabled: true, offersRepair: false))
        #expect(row(.nameTaken).status != row(.error).status)
    }

    @Test func aRunningCommandWinsOverTheStatus() {
        #expect(row(.partial, running: [.agy: .installing]).status == "Installing…")
        #expect(row(.installed, running: [.agy: .removing]).status == "Removing…")
        #expect(!row(.partial, running: [.agy: .installing]).offersRepair)
    }

    @Test func theAntigravityRowIsNeverOutdated() {
        var s = state(claudeAll, .active, agy: .installed)
        s.claudeOutdated = true
        s.codexOutdated = true
        #expect(!SystemRows.hookRow(agent: .agy, s).offersUpdate)
    }

    @Test func theTurnOffQuestionNamesAntigravity() {
        let prompt = SystemRows.turnOffPrompt(agent: .agy)
        #expect(prompt.question == "Turn off Antigravity CLI hooks?")
        #expect(prompt.consequence == "Bellhop will stop seeing Antigravity sessions.")
    }

    @Test func theActivityLineWaitsOnlyForAnInstalledHook() {
        func activity(_ agy: AgyHookState, received: Bool, running: [HookAgent: HookCommand] = [:]) -> String? {
            SystemRows.hookActivity(agent: .agy, state(claudeAll, .active, agy: agy, running: running), received: received)
        }
        #expect(activity(.installed, received: false) == "Start or restart Antigravity CLI to send the first event.")
        #expect(activity(.installed, received: true) == "Receiving events")
        for state in [AgyHookState.unknown, .notInstalled, .partial, .error, .nameTaken] {
            #expect(activity(state, received: true) == nil, "\(state)")
        }
        #expect(activity(.installed, received: false, running: [.agy: .removing]) == nil)
    }

    @Test func everyAntigravityStateHasACoherentRow() {
        for agy in [AgyHookState.unknown, .notInstalled, .partial, .installed, .error, .nameTaken] {
            let r = row(agy)
            if r.offersRepair { #expect(r.switchEnabled) }
            if r.dot != nil { #expect(r.level == .secondary) }
            if !r.switchEnabled { #expect(r.status == "Checking…") }
        }
    }

    @Test func theAllInstalledDemoReadsAsThreeAgents() {
        #expect(SystemRows.hooksSummary(.allInstalled).text == "3 agents")
        #expect(SystemRows.hooksSummary(.healthy).text == "Claude Code, Codex")
        #expect(SystemRows.hooksSummary(.checking).text == "Checking…")
    }
}

@Suite struct HookRowTests {
    private func row(_ agent: HookAgent, _ claude: ClaudeHookStatus, _ codex: CodexHookState,
                     running: [HookAgent: HookCommand] = [:]) -> HookRowModel {
        SystemRows.hookRow(agent: agent, state(claude, codex, running: running))
    }

    // One case per row of the Hooks status table.

    @Test func claudeAllEvents() {
        #expect(row(.claude, claudeAll, .active) == HookRowModel(
            status: "13 of 13 events", dot: nil, level: .tertiary,
            switchOn: true, switchEnabled: true, offersRepair: false))
    }

    @Test func claudeSomeEvents() {
        #expect(row(.claude, claudeNine, .active) == HookRowModel(
            status: "9 of 13 events", dot: .amber, level: .secondary,
            switchOn: true, switchEnabled: true, offersRepair: true))
    }

    @Test func claudeNoEvents() {
        #expect(row(.claude, claudeNone, .active) == HookRowModel(
            status: "Not installed", dot: nil, level: .tertiary,
            switchOn: false, switchEnabled: true, offersRepair: false))
    }

    @Test func codexActive() {
        #expect(row(.codex, claudeAll, .active) == HookRowModel(
            status: "Trusted", dot: nil, level: .tertiary,
            switchOn: true, switchEnabled: true, offersRepair: false))
    }

    @Test func codexUntrusted() {
        #expect(row(.codex, claudeAll, .untrusted) == HookRowModel(
            status: "Not trusted", dot: .amber, level: .secondary,
            switchOn: true, switchEnabled: true, offersRepair: true))
    }

    @Test func codexNeedsReload() {
        #expect(row(.codex, claudeAll, .needsReload) == HookRowModel(
            status: "Restart Codex to load hooks", dot: .amber, level: .secondary,
            switchOn: true, switchEnabled: true, offersRepair: false))
    }

    @Test func codexTrustUnknownOffersRepairOnThePage() {
        #expect(row(.codex, claudeAll, .trustUnknown) == HookRowModel(
            status: "Installed · trust not confirmed", dot: nil, level: .tertiary,
            switchOn: true, switchEnabled: true, offersRepair: true))
    }

    @Test func codexNotInstalled() {
        #expect(row(.codex, claudeAll, .notInstalled) == HookRowModel(
            status: "Not installed", dot: nil, level: .tertiary,
            switchOn: false, switchEnabled: true, offersRepair: false))
    }

    @Test func codexError() {
        #expect(row(.codex, claudeAll, .error) == HookRowModel(
            status: "Couldn’t read hooks.json", dot: .red, level: .secondary,
            switchOn: false, switchEnabled: true, offersRepair: true))
    }

    @Test func eitherAgentUnknownIsCheckingAndDimmed() {
        let expected = HookRowModel(status: "Checking…", dot: nil, level: .tertiary,
                                    switchOn: false, switchEnabled: false, offersRepair: false)
        #expect(row(.claude, .unknown, .active) == expected)
        #expect(row(.codex, claudeAll, .unknown) == expected)
    }

    @Test func aCommandRunningShowsInstallingOrRemoving() {
        for agent in HookAgent.allCases {
            let installing = row(agent, claudeNine, .untrusted, running: [agent: .installing])
            #expect(installing == HookRowModel(status: "Installing…", dot: nil, level: .tertiary,
                                               switchOn: true, switchEnabled: false, offersRepair: false))
            let removing = row(agent, claudeAll, .active, running: [agent: .removing])
            #expect(removing == HookRowModel(status: "Removing…", dot: nil, level: .tertiary,
                                             switchOn: false, switchEnabled: false, offersRepair: false))
        }
    }

    @Test func aFailedClaudeCommandIsRedWithRepair() {
        #expect(row(.claude, updateFailed, .active) == HookRowModel(
            status: "Couldn’t update settings.json", dot: .red, level: .secondary,
            switchOn: false, switchEnabled: true, offersRepair: true))
    }

    @Test func aFailedUpdateOfAFullInstallKeepsTheSwitchOn() {
        let r = row(.claude, claudeAll.afterUpdateFailure(), .active)
        #expect(r.status == "Couldn’t update settings.json")
        #expect(r.switchOn && r.switchEnabled && r.offersRepair && r.dot == .red)
    }

    @Test func aFailedUpdateOfAPartialInstallKeepsTheSwitchOn() {
        #expect(row(.claude, claudeNine.afterUpdateFailure(), .active).switchOn)
    }

    @Test func aFailedUpdateWithNothingInstalledOrNoPriorReadIsOff() {
        #expect(!row(.claude, claudeNone.afterUpdateFailure(), .active).switchOn)
        #expect(!row(.claude, updateFailed, .active).switchOn)
    }

    @Test func aReadFailureSaysCouldntRead() {
        let r = row(.claude, readFailed, .active)
        #expect(r == HookRowModel(status: "Couldn’t read settings.json", dot: .red, level: .secondary,
                                  switchOn: false, switchEnabled: true, offersRepair: true))
        #expect(row(.claude, .failed(.read, last: 13), .active).switchOn)
    }

    @Test func readAndUpdateFailuresHaveDifferentWords() {
        #expect(row(.claude, readFailed, .active).status != row(.claude, updateFailed, .active).status)
    }

    // Negatives.

    @Test func aRunningCommandDisablesTheSwitchAndHidesRepair() {
        // Rows that would otherwise offer Repair.
        let repairable: [(HookAgent, ClaudeHookStatus, CodexHookState)] = [
            (.claude, claudeNine, .active), (.claude, updateFailed, .active), (.claude, readFailed, .active),
            (.codex, claudeAll, .untrusted), (.codex, claudeAll, .trustUnknown), (.codex, claudeAll, .error),
        ]
        for (agent, claude, codex) in repairable {
            #expect(row(agent, claude, codex).offersRepair)
            let busy = row(agent, claude, codex, running: [agent: .installing])
            #expect(!busy.switchEnabled)
            #expect(!busy.offersRepair)
        }
    }

    @Test func aCommandOnOneAgentLeavesTheOtherRowAlone() {
        let s = state(claudeNine, .untrusted, running: [.claude: .installing])
        #expect(SystemRows.hookRow(agent: .codex, s).offersRepair)
        #expect(SystemRows.hookRow(agent: .codex, s).switchEnabled)
        #expect(SystemRows.hookRow(agent: .claude, s).status == "Installing…")
    }

    @Test func trustUnknownIsNotAProblemOnTheRootButOffersRepairOnThePage() {
        let s = state(claudeAll, .trustUnknown)
        #expect(SystemRows.hooksSummary(s).dot == nil)
        #expect(SystemRows.hookRow(agent: .codex, s).offersRepair)
        #expect(SystemRows.hookRow(agent: .codex, s).dot == nil)
    }

    // Output paths: both agents by every state.

    static let claudeStates: [ClaudeHookStatus] = [
        .unknown, readFailed, updateFailed, .failed(.update, last: 13), .failed(.read, last: 9), claudeNone, .installed(count: 1, total: 13), claudeNine,
        .installed(count: 12, total: 13), claudeAll,
    ]
    static let codexStates: [CodexHookState] = [
        .unknown, .notInstalled, .active, .untrusted, .needsReload, .trustUnknown, .error,
    ]

    @Test func everyStateOfEveryAgentHasACoherentRow() {
        for claude in Self.claudeStates {
            for codex in Self.codexStates {
                let s = state(claude, codex)
                for agent in HookAgent.allCases {
                    let r = SystemRows.hookRow(agent: agent, s)
                    #expect(!r.status.isEmpty)
                    // Repair needs a live switch, a dot is a problem and so is drawn in secondary,
                    // and a settled "all fine" line is tertiary.
                    if r.offersRepair { #expect(r.switchEnabled) }
                    if r.dot != nil { #expect(r.level == .secondary) }
                    if !r.switchEnabled { #expect(r.status == "Checking…") }
                }
                let summary = SystemRows.hooksSummary(s)
                #expect(!summary.text.isEmpty)
                if summary.text == "Checking…" { #expect(summary.dot == nil) }
            }
        }
    }

    @Test func everyAgentTimesEveryCommandIsDisabled() {
        for claude in Self.claudeStates {
            for codex in Self.codexStates {
                for agent in HookAgent.allCases {
                    for command in [HookCommand.installing, .removing] {
                        let r = SystemRows.hookRow(agent: agent, state(claude, codex, running: [agent: command]))
                        #expect(!r.switchEnabled && !r.offersRepair && r.dot == nil)
                        #expect(r.status == command.statusText)
                    }
                }
            }
        }
    }

    @Test func theCodexStatesMatchTheirExitCodes() {
        // CodexHookState(exitCode:) is the only way the app builds the state; pin the pairing the
        // rows rely on (CodexInstaller.swift:196-208 for the codes).
        let byCode: [(Int32, String)] = [
            (0, "Trusted"), (1, "Not installed"), (2, "Not trusted"), (3, "Restart Codex to load hooks"),
            (4, "Installed · trust not confirmed"), (5, "Couldn’t read hooks.json"), (99, "Couldn’t read hooks.json"),
        ]
        for (code, text) in byCode {
            let s = state(claudeAll, CodexHookState(exitCode: code))
            #expect(SystemRows.hookRow(agent: .codex, s).status == text)
        }
    }
}

@Suite struct TurnOffPromptTests {
    @Test func claudeWords() {
        let p = SystemRows.turnOffPrompt(agent: .claude)
        #expect(p.question == "Turn off Claude Code hooks?")
        #expect(p.consequence == "Bellhop will stop seeing Claude sessions.")
        #expect(p.cancel == "Cancel")
        #expect(p.confirm == "Turn Off")
    }

    @Test func codexWords() {
        let p = SystemRows.turnOffPrompt(agent: .codex)
        #expect(p.question == "Turn off Codex hooks?")
        #expect(p.consequence == "Bellhop will stop seeing Codex sessions.")
        #expect(p.cancel == "Cancel")
        #expect(p.confirm == "Turn Off")
    }

    @Test func theTwoAgentsDoNotShareWords() {
        #expect(SystemRows.turnOffPrompt(agent: .claude) != SystemRows.turnOffPrompt(agent: .codex))
    }
}

@Suite struct RootRowTests {
    @Test func theRowsPutConnectionsBeforeDefaultsInLayoutOrder() {
        let rows = SystemRows.rootRows(.healthy)
        #expect(rows.map(\.title) == ["Sounds", "Phone", "Agent connections", "Agent defaults", "Smart Titles", "General", "Appearance", "About"])
        #expect(rows.map(\.kind) == RootRowKind.allCases)
        #expect(rows.map(\.symbol) == ["speaker.wave.2.fill", "iphone", "link", "slider.horizontal.3", "textformat",
                                       "gearshape.fill", "circle.lefthalf.filled", "info"])
    }

    @Test func theTilesKeepTheirCategoryColors() {
        #expect(SystemRows.rootRows(.healthy).map(\.tile) == [.sounds, .phone, .hooks, .agents, .smart, .neutral, .neutral, .neutral])
    }

    @Test func theAgentsTileEqualsNoStateColourAndNoOtherTile() {
        let others = [Theme.tileSoundsHex, Theme.tilePhoneHex, Theme.tileHooksHex, Theme.tileSmartHex, Theme.tileNeutralHex]
        let states = [Theme.workingHex, Theme.needsYouHex, Theme.yourTurnHex, Theme.errorHex]
        #expect(Theme.tileAgentsHex == "A2845E")
        #expect(!others.contains(Theme.tileAgentsHex))
        #expect(!states.contains(Theme.tileAgentsHex))
        #expect(SettingsTint.tile(.agents) == Theme.tileAgents)
    }

    @Test func theSmartTitlesTileEqualsNoStateColourAndNoOtherTile() {
        let others = [Theme.tileSoundsHex, Theme.tilePhoneHex, Theme.tileAgentsHex, Theme.tileHooksHex, Theme.tileNeutralHex]
        let states = [Theme.workingHex, Theme.needsYouHex, Theme.yourTurnHex, Theme.errorHex, Theme.readyHex]
        #expect(!others.contains(Theme.tileSmartHex))
        #expect(!states.contains(Theme.tileSmartHex))
        #expect(SettingsTint.tile(.smart) == Theme.tileSmart)
    }

    @Test func agentDefaultsShowsWhatItEditsUntilItHasSomethingToWarnAbout() throws {
        let quiet = try #require(SystemRows.rootRows(.healthy).first { $0.kind == .agents })
        #expect(quiet.value == "Models & permissions" && quiet.dot == nil)
        let warned = try #require(SystemRows.rootRows(.healthy, agentsValue: "Prompts off in Codex").first { $0.kind == .agents })
        #expect(warned.value == "Prompts off in Codex" && warned.dot == .amber)
    }

    @Test func soundsShowsOnMutedOrOff() {
        var s = SystemSettingsState.healthy
        s.soundsOn = true
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "On")
        s.soundsOn = false
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "Off")
        s.soundsAtZero = true
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "Off")
        s.soundsOn = true
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "Muted")
    }

    @Test func hooksCarriesTheSummaryAndItsDot() throws {
        let healthy = try #require(SystemRows.rootRows(.healthy).first { $0.kind == .hooks })
        #expect(healthy.value == "Claude Code, Codex" && healthy.dot == nil)
        let problem = try #require(SystemRows.rootRows(.codexUntrusted).first { $0.kind == .hooks })
        #expect(problem.value == "Codex needs repair" && problem.dot == .amber)
    }

    @Test func generalHasNoValueAndAboutShowsTheShortVersion() throws {
        var s = SystemSettingsState.healthy
        s.version = "1.2.3"
        s.build = "45"
        let rows = SystemRows.rootRows(s)
        let general = try #require(rows.first { $0.kind == .general })
        #expect(general.value == nil)
        #expect(rows.first { $0.kind == .about }?.value == "1.2.3")
    }

    @Test func appearanceShowsTheSavedPalette() {
        for palette in AppearancePreferences.Palette.allCases {
            let row = SystemRows.rootRows(.healthy, palette: palette).first { $0.kind == .appearance }
            #expect(row?.value == palette.title && row?.dot == nil)
        }
    }

    @Test func onlyTheHooksRowEverHasADotUnlessAgentsWarns() {
        for s in [SystemSettingsState.healthy, .codexUntrusted, .claudePartial, .nothingInstalled,
                  .checking, .running, .failed] {
            let rows = SystemRows.rootRows(s)
            #expect(rows.filter { $0.kind != .hooks }.allSatisfy { $0.dot == nil })
            let warned = SystemRows.rootRows(s, agentsValue: "Prompts off in both")
            #expect(warned.filter { $0.kind != .hooks && $0.kind != .agents }.allSatisfy { $0.dot == nil })
        }
    }

    @Test func thePhoneSummaryIsIndependentOfHookStatus() throws {
        for s in [SystemSettingsState.healthy, .failed, .checking] {
            let initial = try #require(SystemRows.rootRows(s).first { $0.kind == .phone })
            #expect(initial.value == "Set up")
            for summary in ["On", "Paused", "Paused for now", "Unavailable"] {
                let row = try #require(SystemRows.rootRows(s, phoneValue: summary).first { $0.kind == .phone })
                #expect(row.value == summary)
                #expect(row.dot == nil)
            }
        }
    }
}

@Suite struct AboutAndGeneralTests {
    @Test func theVersionLine() {
        #expect(SystemRows.versionLine(.healthy) == "Version 0.1.0 (1)")
        var s = SystemSettingsState.healthy
        s.version = "2.0"
        s.build = "17"
        #expect(SystemRows.versionLine(s) == "Version 2.0 (17)")
    }

    @Test func aMissingBuildDropsTheParentheses() {
        var s = SystemSettingsState.healthy
        s.build = ""
        #expect(SystemRows.versionLine(s) == "Version 0.1.0")
    }

    @Test func theHotKeyCapsAreControlOptionB() {
        #expect(SystemRows.hotKeyCaps() == ["⌃", "⌥", "B"])
        #expect(SystemRows.hotKeyAccessibilityLabel() == "Control Option B")
    }

    @Test func capsFollowTheCombinationItIsGiven() {
        let all = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        #expect(SystemRows.hotKeyCaps(keyCode: UInt32(kVK_ANSI_K), modifiers: all) == ["⌃", "⌥", "⇧", "⌘", "K"])
        #expect(SystemRows.hotKeyCaps(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(cmdKey)) == ["⌘", "A"])
        #expect(SystemRows.hotKeyAccessibilityLabel(keyCode: UInt32(kVK_ANSI_K), modifiers: all)
                == "Control Option Shift Command K")
    }

    @Test func anUnknownKeyReadsAsAQuestionMarkAndNoModifierAddsNoCap() {
        #expect(SystemRows.hotKeyCaps(keyCode: UInt32(kVK_F5), modifiers: 0) == ["?"])
    }

    @Test func theRepositoryIsHttpsOnGithub() throws {
        let url = AboutInfo.repositoryURL
        #expect(url.scheme == "https")
        #expect(url.host == "github.com")
        #expect(url.path == "/HMetcalfeW/bellhop")
        #expect(url.query == nil && url.fragment == nil)
    }

    @Test func theRepositoryIsNotSomethingTheMusicAllowListWouldPass() {
        #expect(AboutInfo.repositoryURL.host != "music.apple.com")
    }

    @Test func theLicenseIsMIT() {
        #expect(AboutInfo.license == "MIT")
    }

    @Test func theReleasesPageIsTheRepositoryPlusReleases() {
        let url = AboutInfo.releasesURL
        #expect(url.absoluteString == "https://github.com/HMetcalfeW/bellhop/releases")
        #expect(url.scheme == "https" && url.host == "github.com" && url.query == nil && url.fragment == nil)
        #expect(url != AboutInfo.repositoryURL)
    }

    @Test func aStateHasNoUpdaterUntilOneIsGiven() {
        #expect(SystemSettingsState().update == nil, "a source build")
        #expect(SystemSettingsState.healthy.update == nil)
        #expect(SystemSettingsState().updateChecksAutomatically)
    }

    // MARK: The Updates group's first row and its footnote, for every phase

    private typealias Expected = (title: String, value: String?, target: Bool, footnote: String)
    private static let quiet = "Bellhop checks GitHub once a day."
    private static let restart = "Bellhop closes for a moment and your sessions keep running. If you quit instead, the update installs then."

    private static let phaseRows: [(UpdatePhase, Expected)] = [
        (.idle, ("Check for Updates", nil, true, quiet)),
        (.checking, ("Checking…", nil, false, quiet)),
        (.upToDate, ("Check for Updates", "Up to date", true, quiet)),
        (.available("0.3.1"), ("Update to 0.3.1", "Update", true, quiet)),
        (.downloading("0.3.1", fraction: 0.42), ("Downloading 0.3.1…", "42%", false, quiet)),
        (.downloading("0.3.1", fraction: nil), ("Downloading 0.3.1…", nil, false, quiet)),
        (.downloading("0.3.1", fraction: 1), ("Downloading 0.3.1…", "100%", false, quiet)),
        (.preparing("0.3.1"), ("Preparing 0.3.1…", nil, false, quiet)),
        (.ready("0.3.1"), ("Restart to Update", "0.3.1", true, restart)),
        (.installing("0.3.1"), ("Installing 0.3.1…", nil, false, restart)),
        (.failed(.unreachable), ("Check for Updates", nil, true, "Couldn't reach GitHub to check for updates.")),
        (.failed(.wrongLocation), ("Check for Updates", nil, true, "Move Bellhop to your Applications folder to update it.")),
        (.failed(.noPermission), ("Check for Updates", nil, true, "Bellhop doesn't have permission to replace itself here.")),
        (.failed(.other(code: 4005)), ("Check for Updates", nil, true, "The update couldn't be installed (error 4005).")),
        (.available("10.10.10"), ("Update to 10.10.10", "Update", true, quiet)),
    ]

    @Test(arguments: phaseRows.indices)
    func everyPhaseHasItsRowValueTargetAndFootnote(index: Int) {
        let (phase, expected) = Self.phaseRows[index]
        let row = SystemRows.updateRow(phase, automaticChecks: true)
        #expect(row.title == expected.title, "\(phase)")
        #expect(row.value == expected.value, "\(phase)")
        #expect(row.isTarget == expected.target, "\(phase)")
        #expect(row.footnote == expected.footnote, "\(phase)")
    }

    @Test func onlyAFailureIsDrawnInSecondaryGrey() {
        for (phase, _) in Self.phaseRows {
            let isFailure: Bool = { if case .failed = phase { true } else { false } }()
            #expect(SystemRows.updateRow(phase, automaticChecks: true).level == (isFailure ? .secondary : .tertiary), "\(phase)")
        }
    }

    @Test func withTheSwitchOffTheQuietFootnoteSaysSoAndTheOthersAreUnchanged() {
        for phase in [UpdatePhase.idle, .checking, .upToDate, .available("0.3.1"), .downloading("0.3.1", fraction: 0.5),
                      .preparing("0.3.1")] {
            #expect(SystemRows.updateRow(phase, automaticChecks: false).footnote == "Automatic checks are off.", "\(phase)")
        }
        for phase in [UpdatePhase.ready("0.3.1"), .installing("0.3.1"), .failed(.unreachable)] {
            #expect(SystemRows.updateRow(phase, automaticChecks: false)
                    == SystemRows.updateRow(phase, automaticChecks: true), "\(phase): about the update, not the checks")
        }
    }

    @Test func theFractionIsRoundedToAWholePercent() {
        #expect(SystemRows.updateRow(.downloading("1", fraction: 1.0), automaticChecks: true).value == "100%")
        #expect(SystemRows.updateRow(.downloading("1", fraction: 0.004), automaticChecks: true).value == "0%")
    }

    @Test func theFixtureStateCarriesAnUpdaterAndOnlyTheNamedStatesLackOne() {
        let state = SystemSettingsState.release(.ready("0.3.1"))
        #expect(state.update == .ready("0.3.1") && state.version == "0.3.0")
        #expect(SystemSettingsState.healthy.update == nil)
    }
}

@Suite struct DemoStateTests {
    @Test func theNamedStatesSayWhatTheirNamesSay() {
        #expect(SystemRows.hooksSummary(.healthy).text == "Claude Code, Codex")
        #expect(SystemRows.hooksSummary(.codexUntrusted).text == "Codex needs repair")
        #expect(SystemRows.hooksSummary(.claudePartial).text == "Claude Code needs repair")
        #expect(SystemRows.hooksSummary(.nothingInstalled).text == "Not installed")
        #expect(SystemRows.hooksSummary(.checking).text == "Checking…")
        #expect(SystemRows.hooksSummary(.failed).text == "Claude Code failed")
        #expect(SystemRows.hookRow(agent: .claude, .running).status == "Installing…")
        #expect(SystemRows.hookRow(agent: .codex, .running).status == "Trusted")
    }

    @Test func theDemoStatesAreDistinctAndCarryAVersion() {
        let all: [SystemSettingsState] = [.healthy, .allInstalled, .codexUntrusted, .claudePartial, .nothingInstalled,
                                          .checking, .running, .failed]
        for (i, a) in all.enumerated() {
            #expect(!a.version.isEmpty)
            for b in all[(i + 1)...] { #expect(a != b) }
        }
    }

    @Test func theApprovalDemoStatesCarryTheirSwitchesAndStayDistinct() {
        let states: [SystemSettingsState] = [.approval(), .approval(on: [.claude]), .approval(on: [.claude, .codex]),
                                             .approval(on: [.claude], running: [.claude]), .approval(failed: [.claude]),
                                             .approval(base: .codexUntrusted, on: [.codex], untrusted: [.codex])]
        for (i, a) in states.enumerated() {
            for b in states[(i + 1)...] { #expect(a != b) }
        }
        #expect(SystemSettingsState.healthy.localApproval == LocalApprovalState(), "nothing is on until it is switched on")
        #expect(SystemSettingsState().localApproval.on.isEmpty)
    }

    @Test func aFreshStateIsCheckingWithNothingRunning() {
        let s = SystemSettingsState()
        #expect(s.claude == .unknown && s.codex == .unknown && s.agy == .unknown)
        #expect(s.running.isEmpty)
        #expect(s.command(for: .claude) == nil)
        #expect(SystemRows.hooksSummary(s).text == "Checking…")
    }

    @Test func theAgentsCarryTheirHarnessNames() {
        #expect(HookAgent.claude.rawValue == "claude" && HookAgent.claude.name == "Claude Code")
        #expect(HookAgent.codex.rawValue == "codex" && HookAgent.codex.name == "Codex")
        #expect(HookAgent.agy.rawValue == "agy" && HookAgent.agy.name == "Antigravity CLI")
    }
}

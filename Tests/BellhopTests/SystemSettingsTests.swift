import BellhopSupport
import Carbon.HIToolbox
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// Antigravity is off unless a test says otherwise, as it is on a Mac that never switched it on.
private func state(_ claude: HookState, _ codex: HookState, agy: HookState = .notInstalled,
                   running: [AgentID: HookCommand] = [:]) -> SystemSettingsState {
    SystemSettingsState(hooks: [.claude: claude, .codex: codex, .agy: agy], running: running)
}

private let claudeAll = HookState.counted(13, of: 13)
private let claudeNine = HookState.counted(9, of: 13)
private let claudeNone = HookState.counted(0, of: 13)
private let readFailed = HookState.readFailed
private let updateFailed = HookState.updateFailed

@Suite struct HooksSummaryTests {
    private func summary(_ claude: HookState, _ codex: HookState) -> HooksSummary {
        SystemRows.hooksSummary(state(claude, codex))
    }

    // One case per row of the Hooks summary table, in the table's order.

    @Test func checkingWhileEitherAgentIsUnknown() {
        let expected = HooksSummary(text: "Checking…", dot: nil)
        #expect(summary(.unknown, .installed) == expected)
        #expect(summary(claudeAll, .unknown) == expected)
        #expect(summary(.unknown, .unknown) == expected)
    }

    @Test func aFailedClaudeCommandIsRed() {
        #expect(summary(updateFailed, .installed) == HooksSummary(text: "Claude Code failed", dot: .red))
    }

    @Test func aCodexErrorIsRed() {
        #expect(summary(claudeAll, readFailed) == HooksSummary(text: "Codex failed", dot: .red))
    }

    @Test func bothFailedIsOneRedLine() {
        #expect(summary(updateFailed, readFailed) == HooksSummary(text: "2 failed", dot: .red))
    }

    @Test func codexNeedsReloadSaysRestartCodex() {
        #expect(summary(claudeAll, .needsReload) == HooksSummary(text: "Restart Codex", dot: .amber))
    }

    @Test func codexUntrustedNeedsRepair() {
        #expect(summary(claudeAll, .untrusted) == HooksSummary(text: "Codex needs repair", dot: .amber))
    }

    @Test func claudeWithSomeEventsNeedsRepair() {
        #expect(summary(claudeNine, .installed) == HooksSummary(text: "Claude Code needs repair", dot: .amber))
    }

    @Test func bothNeedingRepairIsCounted() {
        #expect(summary(claudeNine, .untrusted) == HooksSummary(text: "2 need repair", dot: .amber))
    }

    @Test func nothingInstalledIsAmber() {
        #expect(summary(claudeNone, .notInstalled) == HooksSummary(text: "Not installed", dot: .amber))
    }

    @Test func theInstalledAgentsAreNamed() {
        #expect(summary(claudeAll, .installed) == HooksSummary(text: "Claude Code, Codex", dot: nil))
        #expect(summary(claudeAll, .notInstalled) == HooksSummary(text: "Claude Code", dot: nil))
        #expect(summary(claudeNone, .installed) == HooksSummary(text: "Codex", dot: nil))
    }

    // First match wins.

    @Test func aKnownProblemTakesPriorityOverAnotherAgentsPendingRead() {
        #expect(summary(.unknown, readFailed).text == "Codex failed")
        #expect(summary(updateFailed, .unknown).text == "Claude Code failed")
        #expect(summary(.unknown, .untrusted).text == "Codex needs repair")
    }

    @Test func failedBeatsRestartAndRepair() {
        #expect(summary(updateFailed, .untrusted).text == "Claude Code failed")
        #expect(summary(claudeNine, readFailed).text == "Codex failed")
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
        let s = state(claudeAll, .installed, running: [.claude: .removing])
        #expect(SystemRows.hooksSummary(s).text == "Claude Code, Codex")
    }

    // Antigravity.

    private func summary(_ claude: HookState, _ codex: HookState, agy: HookState) -> HooksSummary {
        SystemRows.hooksSummary(state(claude, codex, agy: agy))
    }

    @Test func checkingAlsoWaitsOnAntigravity() {
        let expected = HooksSummary(text: "Checking…", dot: nil)
        #expect(summary(claudeAll, .installed, agy: .unknown) == expected)
        #expect(summary(claudeNone, .notInstalled, agy: .unknown) == expected)
        #expect(summary(updateFailed, readFailed, agy: .unknown) == HooksSummary(text: "2 failed", dot: .red))
        #expect(SystemRows.hooksSummary(state(claudeAll, .installed, agy: .notInstalled)).text != "Checking…")
    }

    @Test func aNotInstalledAntigravityAddsNoWarningAndNoName() {
        #expect(summary(claudeAll, .installed, agy: .notInstalled) == HooksSummary(text: "Claude Code, Codex", dot: nil))
        #expect(summary(claudeNone, .notInstalled, agy: .notInstalled) == HooksSummary(text: "Not installed", dot: .amber))
    }

    @Test func antigravityAloneIsNamedWithoutAWarning() {
        #expect(summary(claudeNone, .notInstalled, agy: .installed) == HooksSummary(text: "Antigravity CLI", dot: nil))
        #expect(summary(claudeAll, .notInstalled, agy: .installed) == HooksSummary(text: "Claude Code, Antigravity CLI", dot: nil))
    }

    @Test func threeInstalledAgentsReadAsACount() {
        #expect(summary(claudeAll, .installed, agy: .installed) == HooksSummary(text: "3 agents", dot: nil))
        #expect(summary(claudeAll, .trustUnknown, agy: .installed) == HooksSummary(text: "3 agents", dot: nil))
    }

    @Test func antigravityProblemsAreCountedLikeTheOthers() {
        #expect(summary(claudeAll, .installed, agy: readFailed) == HooksSummary(text: "Antigravity CLI failed", dot: .red))
        #expect(summary(claudeAll, readFailed, agy: readFailed) == HooksSummary(text: "2 failed", dot: .red))
        #expect(summary(updateFailed, readFailed, agy: readFailed) == HooksSummary(text: "3 failed", dot: .red))
        #expect(summary(claudeAll, .installed, agy: .partial) == HooksSummary(text: "Antigravity CLI needs repair", dot: .amber))
        #expect(summary(claudeNine, .untrusted, agy: .partial) == HooksSummary(text: "3 need repair", dot: .amber))
        #expect(summary(claudeNine, .installed, agy: .partial) == HooksSummary(text: "2 need repair", dot: .amber))
    }

    @Test func aTakenNameCountsAsFailedLikeAnyOtherAntigravityError() {
        #expect(summary(claudeAll, .installed, agy: .nameTaken) == HooksSummary(text: "Antigravity CLI failed", dot: .red))
        #expect(summary(claudeAll, readFailed, agy: .nameTaken) == HooksSummary(text: "2 failed", dot: .red))
        #expect(summary(claudeNine, .needsReload, agy: .nameTaken).text == "Antigravity CLI failed")
    }

    @Test func aFailedAntigravityBeatsRepairAndRestart() {
        #expect(summary(claudeNine, .needsReload, agy: readFailed).text == "Antigravity CLI failed")
        #expect(summary(claudeAll, .needsReload, agy: .partial).text == "Restart Codex")
    }

    // The count rule: three or more names overflow the row, however many agents there are.

    private func entry(_ name: String, _ state: HookState) -> SystemRows.HookSummaryEntry {
        SystemRows.HookSummaryEntry(name: name, shortName: name, state: state)
    }

    @Test func fourAgentsWithThreeInstalledReadAsACount() {
        let entries = [entry("A", .installed), entry("B", .installed), entry("C", .installed), entry("D", .notInstalled)]
        #expect(SystemRows.hooksSummary(entries) == HooksSummary(text: "3 agents", dot: nil))
    }

    @Test func fourAgentsWithTwoInstalledAreNamed() {
        let entries = [entry("A", .installed), entry("B", .notInstalled), entry("C", .installed), entry("D", .notInstalled)]
        #expect(SystemRows.hooksSummary(entries) == HooksSummary(text: "A, C", dot: nil))
    }

    @Test func theRestartLineNamesTheFirstAgentThatNeedsOne() {
        let entries = [entry("A", .installed), entry("B", .needsReload), entry("C", .needsReload)]
        #expect(SystemRows.hooksSummary(entries) == HooksSummary(text: "Restart B", dot: .amber))
    }

    @Test func noAgentAtAllReadsAsNotInstalled() {
        #expect(SystemRows.hooksSummary([]) == HooksSummary(text: "Not installed", dot: .amber))
    }
}

@Suite struct AgyHookRowTests {
    private func row(_ agy: HookState, running: [AgentID: HookCommand] = [:]) -> HookRowModel {
        SystemRows.hookRow(agent: .agy, state(claudeAll, .installed, agy: agy, running: running))
    }

    @Test func eachStateHasItsRow() {
        #expect(row(.notInstalled) == HookRowModel(status: "Not installed", dot: nil, level: .tertiary,
                                                   switchOn: false, switchEnabled: true, offersRepair: false))
        #expect(row(.installed) == HookRowModel(status: "Installed", dot: nil, level: .tertiary,
                                                switchOn: true, switchEnabled: true, offersRepair: false))
        #expect(row(.partial) == HookRowModel(status: "Needs repair", dot: .amber, level: .secondary,
                                              switchOn: true, switchEnabled: true, offersRepair: true))
        #expect(row(readFailed) == HookRowModel(status: "Couldn’t read hooks.json", dot: .red, level: .secondary,
                                                switchOn: false, switchEnabled: true, offersRepair: true))
        #expect(row(.unknown) == HookRowModel(status: "Checking…", dot: nil, level: .tertiary,
                                              switchOn: false, switchEnabled: false, offersRepair: false))
    }

    @Test func aTakenNameHasItsOwnRowWithNoRepair() {
        #expect(row(.nameTaken) == HookRowModel(status: "Another hook is already named bellhop", dot: .red, level: .secondary,
                                                switchOn: false, switchEnabled: true, offersRepair: false))
        #expect(row(.nameTaken).status != row(readFailed).status)
    }

    @Test func aRunningCommandWinsOverTheStatus() {
        #expect(row(.partial, running: [.agy: .installing]).status == "Installing…")
        #expect(row(.installed, running: [.agy: .removing]).status == "Removing…")
        #expect(!row(.partial, running: [.agy: .installing]).offersRepair)
    }

    @Test func theAntigravityRowIsNeverOutdatedUnlessItsStatusSaysSo() {
        #expect(!row(.installed).offersUpdate)
        #expect(!SystemRows.hookRow(agent: .agy, .outdated).offersUpdate, "the outdated demo outdates Claude and Codex only")
    }

    @Test func theTurnOffQuestionNamesAntigravity() {
        let prompt = SystemRows.turnOffPrompt(agent: .agy)
        #expect(prompt.question == "Turn off Antigravity CLI hooks?")
        #expect(prompt.consequence == "Bellhop will stop seeing Antigravity sessions.")
    }

    @Test func theActivityLineWaitsOnlyForAnInstalledHook() {
        func activity(_ agy: HookState, received: Bool, running: [AgentID: HookCommand] = [:]) -> String? {
            SystemRows.hookActivity(agent: .agy, state(claudeAll, .installed, agy: agy, running: running), received: received)
        }
        #expect(activity(.installed, received: false) == "Start or restart Antigravity CLI to send the first event.")
        #expect(activity(.installed, received: true) == "Receiving events")
        for state in [HookState.unknown, .notInstalled, .partial, readFailed, .nameTaken] {
            #expect(activity(state, received: true) == nil, "\(state)")
        }
        #expect(activity(.installed, received: false, running: [.agy: .removing]) == nil)
    }

    @Test func everyAntigravityStateHasACoherentRow() {
        for agy in [HookState.unknown, .notInstalled, .partial, .installed, readFailed, .nameTaken] {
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
    private func row(_ agent: AgentID, _ claude: HookState, _ codex: HookState,
                     running: [AgentID: HookCommand] = [:]) -> HookRowModel {
        SystemRows.hookRow(agent: agent, state(claude, codex, running: running))
    }

    // One case per row of the Hooks status table.

    @Test func claudeAllEvents() {
        #expect(row(.claude, claudeAll, .installed) == HookRowModel(
            status: "13 of 13 events", dot: nil, level: .tertiary,
            switchOn: true, switchEnabled: true, offersRepair: false))
    }

    @Test func claudeSomeEvents() {
        #expect(row(.claude, claudeNine, .installed) == HookRowModel(
            status: "9 of 13 events", dot: .amber, level: .secondary,
            switchOn: true, switchEnabled: true, offersRepair: true))
    }

    @Test func claudeNoEvents() {
        #expect(row(.claude, claudeNone, .installed) == HookRowModel(
            status: "Not installed", dot: nil, level: .tertiary,
            switchOn: false, switchEnabled: true, offersRepair: false))
    }

    @Test func codexActive() {
        #expect(row(.codex, claudeAll, .installed) == HookRowModel(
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
        #expect(row(.codex, claudeAll, readFailed) == HookRowModel(
            status: "Couldn’t read hooks.json", dot: .red, level: .secondary,
            switchOn: false, switchEnabled: true, offersRepair: true))
    }

    @Test func eitherAgentUnknownIsCheckingAndDimmed() {
        let expected = HookRowModel(status: "Checking…", dot: nil, level: .tertiary,
                                    switchOn: false, switchEnabled: false, offersRepair: false)
        #expect(row(.claude, .unknown, .installed) == expected)
        #expect(row(.codex, claudeAll, .unknown) == expected)
    }

    @Test func aCommandRunningShowsInstallingOrRemoving() {
        for agent in AgentID.shipped {
            let installing = row(agent, claudeNine, .untrusted, running: [agent: .installing])
            #expect(installing == HookRowModel(status: "Installing…", dot: nil, level: .tertiary,
                                               switchOn: true, switchEnabled: false, offersRepair: false))
            let removing = row(agent, claudeAll, .installed, running: [agent: .removing])
            #expect(removing == HookRowModel(status: "Removing…", dot: nil, level: .tertiary,
                                             switchOn: false, switchEnabled: false, offersRepair: false))
        }
    }

    @Test func aFailedClaudeCommandIsRedWithRepair() {
        #expect(row(.claude, updateFailed, .installed) == HookRowModel(
            status: "Couldn’t update settings.json", dot: .red, level: .secondary,
            switchOn: false, switchEnabled: true, offersRepair: true))
    }

    @Test func aFailedUpdateOfAFullInstallKeepsTheSwitchOn() {
        let r = row(.claude, claudeAll.afterUpdateFailure(output: ""), .installed)
        #expect(r.status == "Couldn’t update settings.json")
        #expect(r.switchOn && r.switchEnabled && r.offersRepair && r.dot == .red)
    }

    @Test func aFailedUpdateOfAPartialInstallKeepsTheSwitchOn() {
        #expect(row(.claude, claudeNine.afterUpdateFailure(output: ""), .installed).switchOn)
    }

    @Test func aFailedUpdateWithNothingInstalledOrNoPriorReadIsOff() {
        #expect(!row(.claude, claudeNone.afterUpdateFailure(output: ""), .installed).switchOn)
        #expect(!row(.claude, updateFailed, .installed).switchOn)
    }

    @Test func aReadFailureSaysCouldntRead() {
        let r = row(.claude, readFailed, .installed)
        #expect(r == HookRowModel(status: "Couldn’t read settings.json", dot: .red, level: .secondary,
                                  switchOn: false, switchEnabled: true, offersRepair: true))
        #expect(row(.claude, HookState(condition: .failed(.read), lastCount: 13), .installed).switchOn)
    }

    @Test func readAndUpdateFailuresHaveDifferentWords() {
        #expect(row(.claude, readFailed, .installed).status != row(.claude, updateFailed, .installed).status)
    }

    // The table in full: every condition of every agent, with literal expectations.

    private static let update = "Update available: protects against a deleted Bellhop"

    private static func settled(_ status: String, dot: StatusDot? = nil, level: HookStatusLevel,
                                on: Bool, enabled: Bool = true, repair: Bool = false,
                                update: Bool = false) -> HookRowModel {
        HookRowModel(status: status, dot: dot, level: level, switchOn: on, switchEnabled: enabled,
                     offersRepair: repair, offersUpdate: update)
    }

    private static func outdated(_ state: HookState) -> HookState {
        var state = state
        state.outdated = true
        return state
    }

    private static let table: [(String, AgentID, HookState, HookRowModel)] = [
        ("claude unknown", .claude, HookState(), settled("Checking…", level: .tertiary, on: false, enabled: false)),
        ("claude 0 of 13", .claude, .counted(0, of: 13), settled("Not installed", level: .tertiary, on: false)),
        ("claude 13 of 13", .claude, .counted(13, of: 13), settled("13 of 13 events", level: .tertiary, on: true)),
        ("claude 13 of 13 outdated", .claude, outdated(.counted(13, of: 13)),
         settled(update, level: .secondary, on: true, update: true)),
        ("claude 9 of 13", .claude, .counted(9, of: 13),
         settled("9 of 13 events", dot: .amber, level: .secondary, on: true, repair: true)),
        ("claude read failed, last 13", .claude, HookState(condition: .failed(.read), lastCount: 13),
         settled("Couldn’t read settings.json", dot: .red, level: .secondary, on: true, repair: true)),
        ("claude read failed, last 0", .claude, HookState(condition: .failed(.read), lastCount: 0),
         settled("Couldn’t read settings.json", dot: .red, level: .secondary, on: false, repair: true)),
        ("claude read failed, no count", .claude, HookState(condition: .failed(.read)),
         settled("Couldn’t read settings.json", dot: .red, level: .secondary, on: false, repair: true)),
        ("claude update failed, last 13", .claude, HookState(condition: .failed(.update), lastCount: 13),
         settled("Couldn’t update settings.json", dot: .red, level: .secondary, on: true, repair: true)),
        ("claude update failed, no count", .claude, HookState(condition: .failed(.update)),
         settled("Couldn’t update settings.json", dot: .red, level: .secondary, on: false, repair: true)),

        ("codex unknown", .codex, HookState(), settled("Checking…", level: .tertiary, on: false, enabled: false)),
        ("codex not installed", .codex, HookState(condition: .notInstalled),
         settled("Not installed", level: .tertiary, on: false)),
        ("codex installed", .codex, HookState(condition: .installed), settled("Trusted", level: .tertiary, on: true)),
        ("codex installed outdated", .codex, outdated(HookState(condition: .installed)),
         settled(update, level: .secondary, on: true, update: true)),
        ("codex untrusted", .codex, HookState(condition: .untrusted),
         settled("Not trusted", dot: .amber, level: .secondary, on: true, repair: true)),
        ("codex needs reload", .codex, HookState(condition: .needsReload),
         settled("Restart Codex to load hooks", dot: .amber, level: .secondary, on: true)),
        ("codex trust unknown", .codex, HookState(condition: .trustUnknown),
         settled("Installed · trust not confirmed", level: .tertiary, on: true, repair: true)),
        ("codex failed", .codex, HookState(condition: .failed(.read)),
         settled("Couldn’t read hooks.json", dot: .red, level: .secondary, on: false, repair: true)),

        ("agy unknown", .agy, HookState(), settled("Checking…", level: .tertiary, on: false, enabled: false)),
        ("agy not installed", .agy, HookState(condition: .notInstalled),
         settled("Not installed", level: .tertiary, on: false)),
        ("agy installed", .agy, HookState(condition: .installed), settled("Installed", level: .tertiary, on: true)),
        ("agy partial", .agy, HookState(condition: .partial),
         settled("Needs repair", dot: .amber, level: .secondary, on: true, repair: true)),
        ("agy failed", .agy, HookState(condition: .failed(.read)),
         settled("Couldn’t read hooks.json", dot: .red, level: .secondary, on: false, repair: true)),
        ("agy name taken", .agy, HookState(condition: .nameTaken),
         settled("Another hook is already named bellhop", dot: .red, level: .secondary, on: false)),
    ]

    @Test func everyStateOfEveryAgentKeepsItsRow() {
        for (label, agent, hook, expected) in Self.table {
            var s = SystemSettingsState()
            s.hooks[agent] = hook
            #expect(SystemRows.hookRow(agent: agent, s) == expected, "\(label)")
        }
    }

    @Test func aRunningCommandWinsForEveryAgentInEveryState() {
        for (label, agent, hook, _) in Self.table {
            var s = SystemSettingsState()
            s.hooks[agent] = hook
            s.running[agent] = .installing
            #expect(SystemRows.hookRow(agent: agent, s) == Self.settled("Installing…", level: .tertiary, on: true, enabled: false),
                    "\(label)")
            s.running[agent] = .removing
            #expect(SystemRows.hookRow(agent: agent, s) == Self.settled("Removing…", level: .tertiary, on: false, enabled: false),
                    "\(label)")
        }
    }

    @Test func anApprovalChangeKeepsTheWordsDimsTheSwitchAndHidesRepairAndUpdate() {
        for (label, agent, hook, expected) in Self.table {
            var s = SystemSettingsState()
            s.hooks[agent] = hook
            s.localApproval.syncing = [agent]
            var busy = expected
            busy.switchEnabled = false
            busy.offersRepair = false
            busy.offersUpdate = false
            #expect(SystemRows.hookRow(agent: agent, s) == busy, "\(label)")
        }
    }

    @Test func aStateOnAnotherAgentsKeyDoesNotLeakIntoARow() {
        var s = SystemSettingsState()
        s.hooks[.claude] = .counted(13, of: 13)
        #expect(SystemRows.hookRow(agent: .codex, s).status == "Checking…")
        #expect(SystemRows.hookRow(agent: .agy, s).status == "Checking…")
    }

    // The Agent connections page's rows: what a settled hook says about events.

    @Test func aPartialClaudeInstallReadsSomeHooksAreMissing() {
        var s = SystemSettingsState()
        s.hooks[.claude] = .counted(9, of: 13)
        let row = SystemRows.connectionRow(agent: .claude, s, received: false)
        #expect(row.status == "Some hooks are missing")
        #expect(row.detail == "9 of 13 events")
        s.running[.claude] = .installing
        #expect(SystemRows.connectionRow(agent: .claude, s, received: false).status == "Installing…")
    }

    @Test func aPartialInstallWithNoCountKeepsItsOwnWords() {
        var s = SystemSettingsState()
        s.hooks[.agy] = HookState(condition: .partial)
        let row = SystemRows.connectionRow(agent: .agy, s, received: false)
        #expect(row.status == "Needs repair")
        #expect(row.detail == nil)
    }

    @Test func anInstalledHookSaysWhetherAnEventCameAndKeepsItsStatusBelow() {
        var s = SystemSettingsState()
        s.hooks = [.claude: .counted(13, of: 13), .codex: HookState(condition: .installed),
                   .agy: HookState(condition: .installed)]
        let waiting = [(AgentID.claude, "Claude Code", "13 of 13 events"), (.codex, "Codex", "Trusted"),
                       (.agy, "Antigravity CLI", "Installed")]
        for (agent, name, below) in waiting {
            let quiet = SystemRows.connectionRow(agent: agent, s, received: false)
            #expect(quiet.status == "Start or restart \(name) to send the first event.", "\(agent)")
            #expect(quiet.detail == below && quiet.level == .secondary, "\(agent)")
            #expect(SystemRows.connectionRow(agent: agent, s, received: true).status == "Receiving events", "\(agent)")
        }
    }

    @Test func anOutdatedHookKeepsItsUpdateLineAndGainsTheActivityBelow() {
        var s = SystemSettingsState()
        s.hooks[.codex] = Self.outdated(HookState(condition: .installed))
        let row = SystemRows.connectionRow(agent: .codex, s, received: true)
        #expect(row.status == Self.update)
        #expect(row.detail == "Receiving events")
        #expect(row.offersUpdate)
    }

    @Test func aHookThatIsNotInstalledSaysNothingAboutEvents() {
        var s = SystemSettingsState()
        s.hooks[.codex] = HookState(condition: .untrusted)
        #expect(SystemRows.hookActivity(agent: .codex, s, received: true) == nil)
        s.hooks[.codex] = HookState(condition: .installed)
        s.running[.codex] = .installing
        #expect(SystemRows.hookActivity(agent: .codex, s, received: true) == nil)
    }

    // The approval entry rides on the hooks being present.

    @Test func theApprovalEntryNeedsHooksOnlyForAnAgentThatCanBeAnsweredInTheIsland() {
        var s = SystemSettingsState()
        #expect(SystemRows.hooksAreOn(agent: .claude, s) == nil)
        #expect(SystemRows.hooksAreOn(agent: .codex, s) == nil)
        s.hooks = [.claude: .counted(13, of: 13), .codex: HookState(condition: .needsReload),
                   .agy: HookState(condition: .installed)]
        #expect(SystemRows.hooksAreOn(agent: .claude, s) == true)
        #expect(SystemRows.hooksAreOn(agent: .codex, s) == true)
        #expect(SystemRows.hooksAreOn(agent: .agy, s) == false, "Antigravity declares no localApproval")
        s.hooks = [.claude: .counted(0, of: 13), .codex: HookState(condition: .notInstalled)]
        #expect(SystemRows.hooksAreOn(agent: .claude, s) == false)
        #expect(SystemRows.hooksAreOn(agent: .codex, s) == false)
        s.hooks = [.claude: HookState(condition: .failed(.update), lastCount: 13),
                   .codex: HookState(condition: .failed(.read))]
        #expect(SystemRows.hooksAreOn(agent: .claude, s) == true, "a failure keeps the switch where it was")
        #expect(SystemRows.hooksAreOn(agent: .codex, s) == false)
    }

    // Negatives.

    @Test func aRunningCommandDisablesTheSwitchAndHidesRepair() {
        // Rows that would otherwise offer Repair.
        let repairable: [(AgentID, HookState, HookState)] = [
            (.claude, claudeNine, .installed), (.claude, updateFailed, .installed), (.claude, readFailed, .installed),
            (.codex, claudeAll, .untrusted), (.codex, claudeAll, .trustUnknown), (.codex, claudeAll, readFailed),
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

    static let claudeStates: [HookState] = [
        .unknown, readFailed, updateFailed, HookState(condition: .failed(.update), lastCount: 13),
        HookState(condition: .failed(.read), lastCount: 9), claudeNone, .counted(1, of: 13), claudeNine,
        .counted(12, of: 13), claudeAll,
    ]
    static let codexStates: [HookState] = [
        .unknown, .notInstalled, .installed, .untrusted, .needsReload, .trustUnknown, readFailed,
    ]

    @Test func everyStateOfEveryAgentHasACoherentRow() {
        for claude in Self.claudeStates {
            for codex in Self.codexStates {
                let s = state(claude, codex)
                for agent in AgentID.shipped {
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
                for agent in AgentID.shipped {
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
        // HookState.codex(exitCode:output:) is the only way the app builds the state; pin the pairing the
        // rows rely on (CodexInstaller.swift:196-208 for the codes).
        let byCode: [(Int32, String)] = [
            (0, "Trusted"), (1, "Not installed"), (2, "Not trusted"), (3, "Restart Codex to load hooks"),
            (4, "Installed · trust not confirmed"), (5, "Couldn’t read hooks.json"), (99, "Couldn’t read hooks.json"),
        ]
        for (code, text) in byCode {
            let s = state(claudeAll, .codex(exitCode: code, output: ""))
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
        #expect(rows.map(\.title) == ["Appearance", "Sounds", "Phone", "Agent connections", "Agent settings",
                                      "Smart Titles", "General", "Usage & Costs", "About"])
        #expect(rows.map(\.kind) == RootRowKind.allCases)
        #expect(rows.map(\.kind) == RootRowKind.groups.flatMap { $0 })
        #expect(rows.map(\.symbol) == ["circle.lefthalf.filled", "speaker.wave.2.fill", "iphone", "link",
                                       "slider.horizontal.3", "textformat", "gearshape.fill", "chart.bar.xaxis", "info"])
    }

    @Test func theTilesKeepTheirCategoryColors() {
        #expect(SystemRows.rootRows(.healthy).map(\.tile) == [.neutral, .sounds, .phone, .hooks, .agents, .smart,
                                                           .neutral, .neutral, .neutral])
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

    @Test func soundsShowsTheSavedLevelMutedOrOff() {
        var s = SystemSettingsState.healthy
        s.soundsOn = true
        s.soundVolumePercent = 47
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "47%")
        s.soundsOn = false
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "Off")
        s.soundVolumePercent = 0
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "Off")
        s.soundsOn = true
        #expect(SystemRows.rootRows(s).first { $0.kind == .sounds }?.value == "Muted")
    }

    @Test func usageShowsItsEnabledProvidersAndCostOptIn() throws {
        var s = SystemSettingsState.healthy
        s.showCodexUsage = false
        let disabled = try #require(SystemRows.rootRows(s).first { $0.kind == .usageAndCosts })
        #expect(disabled.value == "Off · Estimates off" && disabled.dot == nil)
        s.showCodexUsage = true
        s.claudeUsage = .installed
        s.showClaudeCost = true
        let enabled = try #require(SystemRows.rootRows(s).first { $0.kind == .usageAndCosts })
        #expect(enabled.value == "2 agents · Estimates on" && enabled.dot == nil)
        #expect(enabled.accessibilityValue == enabled.value)
        s.claudeCostError = "Couldn’t save the setting."
        let warning = try #require(SystemRows.rootRows(s).first { $0.kind == .usageAndCosts })
        #expect(warning.value == enabled.value && warning.dot == .red)
        #expect(warning.accessibilityValue == "2 agents · Estimates on · Needs attention")
        #expect(SystemRows.usageSummary(s).text == "2 agents · Needs attention")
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
        s.update = .available(UpdateOffer(version: "1.2.4"))
        #expect(SystemRows.rootRows(s).first { $0.kind == .about }?.value == "Update available")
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

    @Test func restoreIdentifiesTheBuildWhenTheVersionsAreTheSame() {
        let target = RestoreTarget(version: "10.10.10", build: "12345678901", id: UUID())
        let state = SystemSettingsState.release(.idle, version: "10.10.10", build: "12345678902",
                                                recovery: .available(target))
        #expect(state.restoreTarget == target)
        #expect(SystemRows.restoreVersion(target, state: state) == "10.10.10 (build 12345678901)")
        #expect(SystemRows.restoreVersion(target, state: .release(.idle)) == target.version)
        #expect(SystemSettingsState.release(.checking, recovery: .available(target)).restoreTarget == nil)
        var source = SystemSettingsState.healthy
        source.recovery = .available(target)
        #expect(source.restoreTarget == nil)
    }

    @Test func busyRecoveryHasNoUpdateActionAndFailureKeepsForwardUpdates() {
        let target = RestoreTarget(version: "0.3.0", build: "3", id: UUID())
        let offer = UpdateOffer(version: "0.3.4")
        let phase = UpdatePhase.available(offer)
        for recovery in [RecoveryPhase.saving, .restoring(target)] {
            let state = SystemSettingsState.release(phase, recovery: recovery)
            let row = SystemRows.recoveryUpdateRow(phase, state: state)
            #expect(!row.isTarget && state.updateIntent == nil)
            #expect(row.footnote == UpdateOffer.restartDetail)
        }
        let failed = SystemSettingsState.release(phase, recovery: .failed)
        let row = SystemRows.recoveryUpdateRow(phase, state: failed)
        #expect(row.intent == .install(offer) && row.level == .secondary)
        #expect(row.footnote.contains("Release Notes"))
    }

    @Test func aStateHasNoUpdaterUntilOneIsGiven() {
        #expect(SystemSettingsState().update == nil, "a source build")
        #expect(SystemSettingsState.healthy.update == nil)
        #expect(SystemSettingsState().updateChecksAutomatically)
    }

    @Test func aRestoreFailureLabelsTheCheckIndependentlyOfAnEarlierUpdateFailure() {
        let phase = UpdatePhase.failed(.unreachable)
        let row = SystemRows.recoveryUpdateRow(phase, state: .release(phase, recovery: .failed))
        #expect(row.title == "Check for Updates" && row.intent == .check)
        #expect(row.footnote == "Couldn’t restore Bellhop. Open Release Notes for previous versions.")
        let updateOnly = SystemRows.recoveryUpdateRow(phase, state: .release(phase))
        #expect(updateOnly.title == "Try Again" && updateOnly.footnote == UpdateFailure.unreachable.sentence)
    }

    // MARK: The Updates group's first row and its footnote, for every phase

    private typealias Expected = (title: String, value: String?, target: Bool, footnote: String)
    private static let quiet = "Bellhop checks GitHub once a day."
    private static let restart = "Your sessions keep running while Bellhop restarts."

    private static let phaseRows: [(UpdatePhase, Expected)] = [
        (.idle, ("Check for Updates", nil, true, quiet)),
        (.checking, ("Checking…", nil, false, quiet)),
        (.upToDate, ("Check for Updates", "Up to date", true, quiet)),
        (.available(UpdateOffer(version: "0.3.1")), ("Update & Restart", "0.3.1", true, restart)),
        (.downloading("0.3.1", fraction: 0.42), ("Downloading 0.3.1…", "42%", false, quiet)),
        (.downloading("0.3.1", fraction: nil), ("Downloading 0.3.1…", nil, false, quiet)),
        (.downloading("0.3.1", fraction: 1), ("Downloading 0.3.1…", "100%", false, quiet)),
        (.preparing("0.3.1"), ("Preparing 0.3.1…", nil, false, quiet)),
        (.preparing("0.3.1", fraction: 0.5), ("Preparing 0.3.1…", "50%", false, quiet)),
        (.installing("0.3.1"), ("Installing 0.3.1…", nil, false, restart)),
        (.failed(.unreachable), ("Try Again", nil, true, "Couldn't reach GitHub to check for updates.")),
        (.failed(.wrongLocation), ("Try Again", nil, true, "Move Bellhop to your Applications folder to update it.")),
        (.failed(.noPermission), ("Try Again", nil, true, "Bellhop doesn't have permission to replace itself here.")),
        (.failed(.other(code: 4005)), ("Try Again", nil, true, "The update couldn't be installed (error 4005).")),
        (.available(Snapshot.longUpdateOffer), ("Update & Restart", Snapshot.longUpdateOffer.version, true, restart)),
    ]

    @Test(arguments: phaseRows.indices)
    func everyPhaseHasItsRowValueTargetAndFootnote(index: Int) {
        let (phase, expected) = Self.phaseRows[index]
        let row = SystemRows.updateRow(phase, automaticChecks: true)
        #expect(row.title == expected.title, "\(phase)")
        #expect(row.value == expected.value, "\(phase)")
        #expect(row.isTarget == expected.target, "\(phase)")
        #expect(row.intent == phase.intent)
        if let offer = phase.pendingOffer {
            #expect(row.accessibilityLabel == "Update Bellhop to \(offer.version) and restart")
        }
        #expect(row.footnote == expected.footnote, "\(phase)")
    }

    @Test func onlyAFailureIsDrawnInSecondaryGrey() {
        for (phase, _) in Self.phaseRows {
            let isFailure: Bool = { if case .failed = phase { true } else { false } }()
            #expect(SystemRows.updateRow(phase, automaticChecks: true).level == (isFailure ? .secondary : .tertiary), "\(phase)")
        }
    }

    @Test func withTheSwitchOffTheQuietFootnoteSaysSoAndTheOthersAreUnchanged() {
        for phase in [UpdatePhase.idle, .checking, .upToDate, .downloading("0.3.1", fraction: 0.5),
                      .preparing("0.3.1")] {
            #expect(SystemRows.updateRow(phase, automaticChecks: false).footnote == "Automatic checks are off.", "\(phase)")
        }
        for phase in [UpdatePhase.available(UpdateOffer(version: "0.3.1")), .installing("0.3.1"), .failed(.unreachable)] {
            #expect(SystemRows.updateRow(phase, automaticChecks: false)
                    == SystemRows.updateRow(phase, automaticChecks: true), "\(phase): about the update, not the checks")
        }
    }

    @Test func theFractionIsRoundedToAWholePercent() {
        #expect(SystemRows.updateRow(.downloading("1", fraction: 1.0), automaticChecks: true).value == "100%")
        #expect(SystemRows.updateRow(.downloading("1", fraction: 0.004), automaticChecks: true).value == "0%")
    }

    @Test func theFixtureStateCarriesAnUpdaterAndOnlyTheNamedStatesLackOne() {
        let state = SystemSettingsState.release(.installing("0.3.1"))
        #expect(state.update == .installing("0.3.1") && state.version == "0.3.0")
        #expect(SystemSettingsState.healthy.update == nil)
    }
}

@Suite struct DemoStateTests {
    @Test(arguments: [SettingsMenuDemoState.aboutUpdateAvailable, .aboutUpdateLong])
    func forwardUpdateDemosCarryTheSameFullOfferOnBothSurfaces(demo: SettingsMenuDemoState) throws {
        let state = demo.system
        let phase = try #require(state.update)
        let offer = try #require(phase.pendingOffer)
        let expected = demo == .aboutUpdateLong ? Snapshot.longUpdateOffer : Snapshot.updateOffer
        #expect(offer == expected)
        #expect(offer.version.utf8.count == (demo == .aboutUpdateLong ? 64 : 5))
        let row = SystemRows.recoveryUpdateRow(phase, state: state)
        #expect(row.title == "Update & Restart" && row.value == expected.version)
        #expect(row.intent == .install(expected))
        let notice = Snapshot.updateNotice(.available(expected))
        #expect(notice.title == "Bellhop \(expected.version) is available")
        #expect(notice.button?.label == row.title && notice.button?.action == .update(.install(expected)))
        #expect(notice.buttonAccessibilityLabel == "Update Bellhop to \(expected.version) and restart")
        #expect(row.accessibilityLabel == notice.buttonAccessibilityLabel)
    }

    @Test func theForwardAndRestoreDemosUseTheSameMaximumLengthVersion() {
        let restore = SettingsMenuDemoState.aboutRestoreConfirmLong.system
        #expect(restore.restoreTarget?.version == Snapshot.longUpdateOffer.version)
    }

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
        #expect(s.hooks.isEmpty)
        #expect(AgentID.shipped.allSatisfy { s.hook($0) == HookState() })
        #expect(s.running.isEmpty)
        #expect(s.command(for: .claude) == nil)
        #expect(SystemRows.hooksSummary(s).text == "Checking…")
    }

    @Test func theAgentsCarryTheirHarnessNames() {
        #expect(AgentID.claude.rawValue == "claude" && SystemRows.name(.claude) == "Claude Code")
        #expect(AgentID.codex.rawValue == "codex" && SystemRows.name(.codex) == "Codex")
        #expect(AgentID.agy.rawValue == "agy" && SystemRows.name(.agy) == "Antigravity CLI")
    }
}


// MARK: - Every agent of the roster is listed

/// A descriptor for a later agent, as its author would declare it: Claude's features with `edits` applied.
private func futureAgent(_ edits: [AgentDescriptor.Feature: AgentDescriptor.Support?] = [:]) -> AgentDescriptor {
    var support = AgentDescriptor.claude.support
    for (feature, value) in edits { support[feature] = value }
    return AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                           processModel: .ownProcess, approvalTiming: nil, support: support)
}

private func stateWith(_ extra: AgentDescriptor, hookWords: Bool = true) -> SystemSettingsState {
    var state = SystemSettingsState.healthy
    state.roster = AgentDescriptor.all + [extra]
    if hookWords { state.hookWords[extra.id] = HookWords(file: "hooks.json", installed: "Installed") }
    return state
}

@Suite struct HookRowListingTests {
    private let agyReason = "Antigravity sends no event while it waits for approval"
    private let dimmed = { (reason: String) in
        HookRowModel(status: reason, dot: nil, level: .tertiary, switchOn: false, switchEnabled: false,
                     offersRepair: false, unavailable: true)
    }

    @Test func theHookRowsListEveryAgentAndAllThreeAreLive() {
        let listings = SystemRows.hookListings(.healthy)
        #expect(listings.map(\.id) == [.claude, .codex, .agy])
        #expect(listings.allSatisfy { $0.isAvailable })
        #expect(SystemRows.hookRow(agent: .agy, .healthy).unavailable == false)
    }

    @Test func allowAndDenyListsClaudeAndCodexLiveAndAntigravityDimmedWithItsReason() {
        let listings = SystemRows.approvalListings(.healthy)
        #expect(listings.map(\.id) == [.claude, .codex, .agy], "the old list stopped at Codex")
        #expect(listings.filter(\.isAvailable).map(\.id) == [.claude, .codex])
        #expect(listings.last?.unavailable == agyReason)
        #expect(SystemRows.approvalRow(agent: .agy, .healthy) == dimmed(agyReason))
        #expect(SystemRows.approvalRow(agent: .claude, .healthy).unavailable == false)
    }

    @Test func aSavedOnForAnAgentThatCannotBeAnsweredNeverLightsItsRow() {
        var state = SystemSettingsState.approval(on: [.agy])
        state.hooks[.agy] = .installed
        #expect(SystemRows.approvalRow(agent: .agy, state) == dimmed(agyReason))
        #expect(SystemRows.approvalFooters(state).count == 1, "no line for a switch that cannot be on")
    }

    @Test func aDimmedRowOffersNothingWhateverTheAgentsStateIs() {
        var state = SystemSettingsState.approval(on: [.agy], failed: [.agy], untrusted: [.agy])
        state.running[.agy] = .installing
        let row = SystemRows.approvalRow(agent: .agy, state)
        #expect(row == dimmed(agyReason))
        #expect(!row.switchOn && !row.switchEnabled && !row.offersRepair && !row.offersUpdate && row.dot == nil)
        #expect(row.level == .tertiary, "a grey, never a state hue")
    }

    @Test func anAgentThatDeclaresHooksWithNoDriverIsADimmedNotBuiltRow() {
        let state = stateWith(futureAgent(), hookWords: false)
        let future = AgentID(rawValue: "future")
        let listing = SystemRows.hookListings(state).first { $0.id == future }
        #expect(listing?.unavailable == AgentMenu.notBuilt)
        let row = SystemRows.hookRow(agent: future, state)
        #expect(row == dimmed(AgentMenu.notBuilt))
        #expect(SystemRows.connectionRow(agent: future, state, received: true) == row, "no activity line on a row with no driver")
        var running = state
        running.hooks[future] = .installed
        running.running[future] = .installing
        #expect(SystemRows.hookRow(agent: future, running) == dimmed(AgentMenu.notBuilt), "even with a command recorded")
    }

    @Test func anAgentWithoutHookInstallShowsItsRegistryReason() {
        let state = stateWith(futureAgent([.hookInstall: .unsupported("not offered for Future yet")]))
        let row = SystemRows.hookRow(agent: AgentID(rawValue: "future"), state)
        #expect(row == dimmed("Not offered for Future yet"))
        #expect(SystemRows.hooksSummary(state) == SystemRows.hooksSummary(.healthy), "the summary ignores it")
    }

    @Test func theSummaryIgnoresADimmedAgentWhateverItsHookStateSays() {
        var state = stateWith(futureAgent([.hookInstall: nil]))
        state.hooks[AgentID(rawValue: "future")] = HookState(condition: .failed(.update))
        #expect(SystemRows.hooksSummary(state) == SystemRows.hooksSummary(.healthy))
        var undriven = stateWith(futureAgent(), hookWords: false)
        undriven.hooks[AgentID(rawValue: "future")] = HookState(condition: .failed(.update))
        #expect(SystemRows.hooksSummary(undriven) == SystemRows.hooksSummary(.healthy))
        #expect(SystemRows.hooksSummary(stateWith(futureAgent())) != SystemRows.hooksSummary(.healthy),
                "a live agent with no answer yet does count: it is still being checked")
    }

    @Test func aLaterAgentThatDeclaresApprovalGetsASwitchThatStartsOff() {
        let state = stateWith(futureAgent())
        let future = AgentID(rawValue: "future")
        #expect(SystemRows.approvalListings(state).last?.isAvailable == true)
        #expect(!SystemRows.approvalRow(agent: future, state).switchOn, "being listed switches nothing on")
        #expect(state.localApproval.on.isEmpty)
    }
}

// MARK: - Usage & Costs

@Suite struct UsageSettingsRowsTests {
    @Test(arguments: SettingsMenuDemoState.allCases.filter { $0.route == .usageAndCosts })
    func providerRowsFollowTheRegistry(demo: SettingsMenuDemoState) {
        let rows = SystemRows.usageRows(demo.system)
        #expect(rows.map(\.agent) == (demo.system.showsAgyUsage ? [.claude, .codex, .agy] : [.claude, .codex]))
        #expect(rows.map(\.on) == ([demo.system.claudeUsageOn, demo.system.showCodexUsage]
                                    + (demo.system.showsAgyUsage ? [demo.system.agyUsageOn] : [])))
        #expect(rows.allSatisfy { $0.unavailable == nil })
    }

    @Test func busyAndUnknownStatesHaveNoActionsAndExplainTheWait() {
        var state = SystemSettingsState.allInstalled
        state.agyUsage = .installed
        let checking = SystemRows.usageRows(state)
        #expect(checking.first?.enabled == false)
        #expect(checking.first?.detail == "Checking status line…")
        state.claudeUsage = .installed
        state.claudeUsageBusy = true
        state.agyUsageBusy = true
        let rows = SystemRows.usageRows(state)
        #expect(rows.map(\.enabled) == [false, true, false])
        #expect(rows.compactMap(\.detail) == ["Removing status line…", "Removing status line…"])
    }

    @Test func antigravityAppearsOnlyOnceThereIsSomethingToSwitch() {
        #expect(SystemRows.usageRows(.healthy).map(\.agent) == [.claude, .codex])
        var state = SystemSettingsState.allInstalled
        state.agyUsage = .absent
        #expect(SystemRows.usageRows(state).map(\.agent) == [.claude, .codex, .agy])
    }

    @Test func anAgentWithoutUsageIsADimmedRowWithItsOwnExplanation() {
        let future = futureAgent([.usage: .unsupported("not offered for Future yet")])
        var state = stateWith(future)
        state.agyUsage = .installed
        state.hooks[.agy] = .installed
        let rows = SystemRows.usageRows(state)
        #expect(rows.map(\.agent) == [.claude, .codex, .agy, future.id])
        #expect(rows.last == UsageRow(agent: future.id, title: "Show Future usage", on: false, enabled: false,
                                      action: nil, unavailable: "Not offered for Future yet"))
        #expect(rows.dropLast().allSatisfy { $0.unavailable == nil && $0.action != nil })
        #expect(rows.last?.detail == "Not offered for Future yet")
    }

    @Test func anAgentThatDoesNotMentionUsageSaysNotOffered() {
        let rows = SystemRows.usageRows(stateWith(futureAgent([.usage: nil])))
        #expect(rows.last?.unavailable == AgentMenu.notOffered && rows.last?.action == nil)
    }

    @Test func anAgentThatDeclaresUsageButHasNoReaderIsNotBuilt() {
        let rows = SystemRows.usageRows(stateWith(futureAgent()))
        #expect(rows.last?.agent.rawValue == "future")
        #expect(rows.last?.unavailable == AgentMenu.notBuilt)
        #expect(rows.last?.action == nil && rows.last?.enabled == false && rows.last?.on == false)
        #expect(rows.last?.detail == AgentMenu.notBuilt)
    }
}

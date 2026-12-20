import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// Every string fed to the parsers below is the real output of `bellhop-hook`: Installer.swift:84
// prints `Bellhop hooks: n/13 events installed`, and CodexInstaller maps its statuses to exit codes
// 0 to 5 that `HookState.codex(exitCode:output:)` reads.

private let claudeOutput: (Int) -> String = { "Bellhop hooks: \($0)/13 events installed\n" }

extension AgentID {
    /// The agents this build ships, in the registry's order.
    static let shipped: [AgentID] = AgentDescriptor.all.map(\.id)
}

/// Short names for the states the tests of other suites build by hand.
extension HookState {
    static let unknown = HookState()
    static let notInstalled = HookState(condition: .notInstalled)
    static let installed = HookState(condition: .installed)
    static let partial = HookState(condition: .partial)
    static let untrusted = HookState(condition: .untrusted)
    static let needsReload = HookState(condition: .needsReload)
    static let trustUnknown = HookState(condition: .trustUnknown)
    static let nameTaken = HookState(condition: .nameTaken)
    static let readFailed = HookState(condition: .failed(.read))
    static let updateFailed = HookState(condition: .failed(.update))
}

@Suite struct HookStateTests {
    private let all = HookState.counted(13, of: 13)
    private let nine = HookState.counted(9, of: 13)
    private let none = HookState.counted(0, of: 13)

    // MARK: Claude

    @Test func thirteenOfThirteenParses() {
        #expect(HookState.claude(output: claudeOutput(13), exitCode: 0) == all)
    }

    @Test func nineOfThirteenParses() {
        #expect(HookState.claude(output: claudeOutput(9), exitCode: 1) == nine)
    }

    @Test func zeroOfThirteenParsesAsNone() {
        #expect(HookState.claude(output: claudeOutput(0), exitCode: 1) == none)
    }

    @Test func aNonZeroExitWithAParsableCountIsAnInstalledCountNotAFailure() {
        for code: Int32 in [1, 2, 127] {
            #expect(HookState.claude(output: claudeOutput(9), exitCode: code) == nine)
        }
    }

    @Test func theCountIsFoundAmongOtherLines() {
        let out = "noise\r\n  Bellhop hooks: 4/13 events installed  \nmore"
        #expect(HookState.claude(output: out, exitCode: 1) == .counted(4, of: 13))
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
        for code: Int32 in [0, 1] {
            let state = HookState.claude(output: output, exitCode: code)
            #expect(state.condition == .failed(.read))
            #expect(state.lastCount == nil)
        }
    }

    @Test func aCountedStateKnowsWhichConditionItIs() {
        #expect(all.condition == .installed && all.events == .init(count: 13, total: 13) && all.lastCount == 13)
        #expect(nine.condition == .partial && nine.events == .init(count: 9, total: 13) && nine.lastCount == 9)
        #expect(none.condition == .notInstalled && none.events == .init(count: 0, total: 13) && none.lastCount == 0)
        #expect(HookState().condition == .unknown)
        #expect(HookState.readFailed.condition != .installed && HookState.updateFailed.condition != .partial)
    }

    @Test func theTotalIsWhateverTheOutputSays() {
        #expect(HookState.claude(output: "Bellhop hooks: 5/12 events installed\n", exitCode: 1) == .counted(5, of: 12))
        #expect(HookState.claude(output: "Bellhop hooks: 14/14 events installed\n", exitCode: 0) == .counted(14, of: 14))
        #expect(HookState.claude(output: "Bellhop hooks: 14/14 events installed\n", exitCode: 0).condition == .installed)
    }

    @Test func aReadFailureKeepsTheLastCountAndSaysWhy() {
        let garbled = "Could not parse /Users/someone/.claude/settings.json\n"
        let fromFull = HookState.claude(output: garbled, exitCode: 1, previous: all)
        #expect(fromFull.condition == .failed(.read) && fromFull.lastCount == 13)
        #expect(fromFull.connectFailure == .invalidFile)
        let fromUpdateFailure = HookState.claude(
            output: garbled, exitCode: 1, previous: HookState(condition: .failed(.update), lastCount: 9))
        #expect(fromUpdateFailure.condition == .failed(.read) && fromUpdateFailure.lastCount == 9)
        let fresh = HookState.claude(output: garbled, exitCode: 1, previous: HookState())
        #expect(fresh.condition == .failed(.read) && fresh.lastCount == nil)
    }

    @Test func aReadThatParsesClearsTheFailureReason() {
        #expect(HookState.claude(output: claudeOutput(13), exitCode: 0, previous: .updateFailed).connectFailure == nil)
        #expect(HookState.claude(output: claudeOutput(13), exitCode: 0, previous: .updateFailed) == all)
    }

    @Test func anUpdateFailureKeepsTheLastRead() {
        func after(_ state: HookState) -> HookState { state.afterUpdateFailure(output: "") }
        #expect(after(all).condition == .failed(.update) && after(all).lastCount == 13)
        #expect(after(none).condition == .failed(.update) && after(none).lastCount == 0)
        #expect(after(HookState()).condition == .failed(.update) && after(HookState()).lastCount == nil)
        #expect(after(.readFailed).condition == .failed(.update))
        let nineFailed = after(HookState(condition: .failed(.read), lastCount: 9))
        #expect(nineFailed.condition == .failed(.update) && nineFailed.lastCount == 9)
    }

    @Test func anUpdateFailureCarriesTheInstallersWords() {
        #expect(all.afterUpdateFailure(output: "Could not parse /x/settings.json").connectFailure == .invalidFile)
        #expect(all.afterUpdateFailure(output: "Could not write /x/settings.json").connectFailure == .notWritable)
        #expect(all.afterUpdateFailure(output: "").connectFailure == .other)
    }

    @Test func anUpdateFailureKeepsWhetherTheHooksWereOutdated() {
        var outdated = all
        outdated.outdated = true
        #expect(outdated.afterUpdateFailure(output: "").outdated)
        #expect(!all.afterUpdateFailure(output: "").outdated)
    }

    @Test func theOutdatedLineIsReadFromItsOwnLine() {
        let outdated = "Bellhop hooks: 13/13 events installed\n"
            + "Bellhop hooks: outdated (the entries still work; bellhop-hook install updates them)\n"
        #expect(HookState.claude(output: outdated, exitCode: 0).outdated)
        #expect(HookState.claude(output: outdated, exitCode: 0).condition == .installed)
        #expect(!HookState.claude(output: claudeOutput(13), exitCode: 0).outdated)
        #expect(HookState.claudeOutdated(output: "  Bellhop hooks: outdated"))
        #expect(!HookState.claudeOutdated(output: "Bellhop hooks: 13/13 events installed, outdated"))
    }

    @Test func aReadFailureStillReadsTheOutdatedLine() {
        let state = HookState.claude(
            output: "Bellhop hooks: outdated (the entries still work; bellhop-hook install updates them)\n", exitCode: 1)
        #expect(state.condition == .failed(.read) && state.outdated)
    }

    // MARK: Codex

    @Test(arguments: [
        (Int32(0), HookState.Condition.installed), (1, .notInstalled), (2, .untrusted), (3, .needsReload),
        (4, .trustUnknown), (5, .failed(.read)), (6, .failed(.read)), (99, .failed(.read)), (-1, .failed(.read)),
    ])
    func theExitCodesOfCodexStatusMapToTheStates(code: Int32, condition: HookState.Condition) {
        #expect(HookState.codex(exitCode: code, output: "").condition == condition)
    }

    @Test(arguments: [
        ("Codex hooks: 10/10 events installed, trusted, outdated", true),
        ("Codex hooks: 10/10 events installed, trusted, outdated; restart Codex (VS Code or terminal sessions)", true),
        ("Codex hooks: 10/10 events installed, untrusted, outdated; run bellhop-hook codex-install", true),
        ("bellhop-hook: using codex /x (BELLHOP_CODEX)\nCodex hooks: 10/10 events installed, trusted, outdated", true),
        ("Codex hooks: 10/10 events installed, trusted", false),
        ("Codex hooks: 0/10 events installed", false),
        ("", false),
        ("outdated", false),
    ])
    func statusTextSaysWhetherTheCodexEntriesAreOutdated(_ output: String, _ expected: Bool) {
        #expect(HookState.codexOutdated(output: output) == expected)
        #expect(HookState.codex(exitCode: 0, output: output).outdated == expected)
    }

    @Test(arguments: [
        ("Bellhop hooks: 13/13 events installed\nBellhop hooks: outdated (the entries still work; bellhop-hook install updates them)", true),
        ("Bellhop hooks: 13/13 events installed", false),
        ("Bellhop hooks: 1/13 events installed", false),
        ("Could not parse /x/settings.json", false),
    ])
    func claudeStatusTextSaysWhetherTheEntriesAreOutdated(_ output: String, _ expected: Bool) {
        #expect(HookState.claudeOutdated(output: output) == expected)
        if output.hasPrefix("Bellhop hooks: 13/13") {
            #expect(HookState.claude(output: output, exitCode: 0).events == .init(count: 13, total: 13), "the count still parses")
        }
    }

    @Test func codexOutdatedIsReadFromTheStatusLine() {
        #expect(HookState.codex(exitCode: 0, output: "Codex hooks: 13/13 events installed, trusted, outdated\n").outdated)
        #expect(HookState.codex(exitCode: 0, output: "  Codex hooks: trusted, outdated  \n").outdated)
        #expect(!HookState.codex(exitCode: 0, output: "Codex hooks: 13/13 events installed, trusted\n").outdated)
        #expect(!HookState.codex(exitCode: 0, output: "Bellhop hooks: 13/13, outdated\n").outdated)
        #expect(!HookState.codex(exitCode: 0, output: "").outdated)
    }

    @Test func aCodexStateHasNoEventCount() {
        let state = HookState.codex(exitCode: 0, output: "")
        #expect(state.events == nil && state.lastCount == nil && state.connectFailure == nil)
    }

    // MARK: Antigravity

    @Test func theExitCodesOfAgyStatusMapToTheStates() {
        #expect(HookState.agy(exitCode: 0) == .installed)
        #expect(HookState.agy(exitCode: 1) == .notInstalled)
        #expect(HookState.agy(exitCode: 2) == .partial)
        #expect(HookState.agy(exitCode: 5) == .readFailed)
    }

    @Test(arguments: [Int32(3), 4, 6, 127, 134, -1, 255])
    func anyOtherExitCodeIsAReadFailure(_ code: Int32) {
        #expect(HookState.agy(exitCode: code) == .readFailed)
    }

    @Test func aFailedInstallOrUninstallIsATakenNameOnlyForExitSix() {
        #expect(HookState.agyFailure(exitCode: 6) == .nameTaken)
        for code in [Int32(1), 2, 5, 7, 127, 134, -1] {
            #expect(HookState.agyFailure(exitCode: code) == .readFailed, "\(code)")
        }
    }

    // MARK: entriesPresent

    @Test func entriesArePresentExactlyWhereBellhopsEntriesAreInTheFile() {
        let expected: [(HookState.Condition, Bool?)] = [
            (.unknown, nil), (.notInstalled, false), (.nameTaken, false),
            (.installed, true), (.partial, true), (.untrusted, true), (.needsReload, true), (.trustUnknown, true),
        ]
        for (condition, present) in expected {
            #expect(HookState(condition: condition).entriesPresent == present, "\(condition)")
        }
    }

    @Test func aFailureHasEntriesOnlyWhenTheLastReadCountedSome() {
        for failure in [HookState.Failure.read, .update] {
            #expect(HookState(condition: .failed(failure)).entriesPresent == false)
            #expect(HookState(condition: .failed(failure), lastCount: 0).entriesPresent == false)
            #expect(HookState(condition: .failed(failure), lastCount: 13).entriesPresent == true)
            #expect(HookState(condition: .failed(failure), lastCount: 1).entriesPresent == true)
        }
    }

    @Test func countedStatesReportTheirEntries() {
        #expect(all.entriesPresent == true && nine.entriesPresent == true && none.entriesPresent == false)
    }

    // MARK: Words

    @Test func everyShippedAgentHasWordsAndTheyAreTheOnesTheRowsUse() {
        #expect(HookWords.all.count == 3)
        #expect(AgentID.shipped.allSatisfy { HookWords.all[$0] != nil })
        #expect(HookWords.all[.claude] == HookWords(file: "settings.json", installed: "Installed"))
        #expect(HookWords.all[.codex] == HookWords(file: "hooks.json", installed: "Trusted"))
        #expect(HookWords.all[.agy] == HookWords(file: "hooks.json", installed: "Installed"))
    }
}

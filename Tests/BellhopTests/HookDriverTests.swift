import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The drivers hold what the controller used to hold per agent: the epoch that drops a superseded
// read and the flag that lets a later read end a command. The runner is a recording fake that
// answers when the test says so, so nothing here starts a process or reads a real home.

/// Records every `bellhop-hook` subcommand a driver asks for and holds its answer until the test gives it.
private final class RecordingRunner {
    private var requests: [(command: String, done: (Int32, String) -> Void)] = []

    func run(_ command: String, _ done: @escaping (Int32, String) -> Void) {
        requests.append((command, done))
    }

    var commands: [String] { requests.map(\.command) }

    func answer(_ index: Int, _ code: Int32, _ output: String = "") {
        requests[index].done(code, output)
    }
}

/// What a driver reported, in order.
private final class Events {
    var list: [String] = []
    var configured: Int { list.filter { $0 == "configured" }.count }
    var finished: Int { list.filter { $0 == "finish" }.count }
}

private func make(_ commands: HookCommands, _ runner: RecordingRunner, _ events: Events) -> CommandHookDriver {
    let driver = CommandHookDriver(commands, run: runner.run)
    driver.onChange = { events.list.append("change") }
    driver.onFinish = { events.list.append("finish") }
    return driver
}

private func claudeStatus(_ count: Int) -> String { "Bellhop hooks: \(count)/13 events installed\n" }

@Suite struct HookDriverTests {
    private let runner = RecordingRunner()
    private let events = Events()

    private func claude() -> CommandHookDriver { make(.claude, runner, events) }
    private func agy() -> CommandHookDriver { make(.agy, runner, events) }
    private func configured() -> () -> Void { { [events] in events.list.append("configured") } }

    // MARK: Reading

    @Test func aDriverStartsUnknownAndAsksNothing() {
        let driver = claude()
        #expect(driver.state == HookState())
        #expect(runner.commands.isEmpty && events.list.isEmpty)
    }

    @Test func aReadAppliesOnlyTheLatestEpoch() {
        let driver = claude()
        driver.refresh(force: false)
        driver.refresh(force: false)
        runner.answer(0, 0, claudeStatus(13))  // the older request answers first, and is dropped
        #expect(driver.state == HookState() && events.list.isEmpty)
        runner.answer(1, 1, claudeStatus(9))
        #expect(driver.state == .counted(9, of: 13))
        #expect(events.list == ["change"])
    }

    @Test func aSupersededAnswerThatArrivesLastIsStillDropped() {
        let driver = claude()
        driver.refresh(force: false)
        driver.refresh(force: false)
        runner.answer(1, 0, claudeStatus(13))
        runner.answer(0, 1, claudeStatus(0))
        #expect(driver.state == .counted(13, of: 13))
        #expect(events.list == ["change"])
    }

    @Test func forceChangesNothingBecauseTheseReadsAreNeverThrottled() {
        let driver = claude()
        driver.refresh(force: false)
        driver.refresh(force: false)
        driver.refresh(force: true)
        #expect(runner.commands == ["status", "status", "status"])
    }

    @Test func anAnswerThatChangesNothingPublishesNothing() {
        let driver = agy()
        driver.refresh(force: false)
        runner.answer(0, 0)
        driver.refresh(force: false)
        runner.answer(1, 0)
        #expect(driver.state == .installed)
        #expect(events.list == ["change"])
    }

    @Test func eachDriverAsksItsOwnSubcommands() {
        let claude = claude()
        claude.refresh(force: false)
        claude.run(.installing, onConfigured: configured())
        claude.run(.removing, onConfigured: configured())
        #expect(runner.commands == ["status", "install", "uninstall"])

        let other = RecordingRunner()
        let agy = make(.agy, other, events)
        agy.refresh(force: false)
        agy.run(.installing, onConfigured: configured())
        agy.run(.removing, onConfigured: configured())
        #expect(other.commands == ["agy-status", "agy-install", "agy-uninstall"])
    }

    @Test func claudeReadsItsStatusLineAndAgyReadsItsExitCode() {
        let claude = claude()
        claude.refresh(force: false)
        runner.answer(0, 1, claudeStatus(9) + "Bellhop hooks: outdated (the entries still work; bellhop-hook install updates them)\n")
        #expect(claude.state.condition == .partial && claude.state.outdated)

        let other = RecordingRunner()
        let agy = make(.agy, other, events)
        agy.refresh(force: false)
        other.answer(0, 2, "ignored: agy reads the exit code only")
        #expect(agy.state == .partial)
    }

    // MARK: Install and removal that work

    @Test func aSuccessfulInstallConfiguresThenReadsThenFinishesOnce() {
        let driver = claude()
        driver.run(.installing, onConfigured: configured())
        #expect(runner.commands == ["install"] && events.list.isEmpty)

        runner.answer(0, 0)
        #expect(events.list == ["configured"], "the file changed: the receipt can reset before the state settles")
        #expect(runner.commands == ["install", "status"])

        runner.answer(1, 0, claudeStatus(13))
        #expect(events.list == ["configured", "change", "finish"], "the state is written before the command ends")
        #expect(driver.state == .counted(13, of: 13))
    }

    @Test func aLaterReadThatSupersedesTheFirstStillEndsTheCommandOnce() {
        let driver = claude()
        driver.run(.installing, onConfigured: configured())
        runner.answer(0, 0)
        driver.refresh(force: true)  // asked after the install, so it supersedes the read that follows it
        #expect(runner.commands == ["install", "status", "status"])

        runner.answer(1, 0, claudeStatus(13))  // dropped
        #expect(events.list == ["configured"] && events.finished == 0)
        runner.answer(2, 0, claudeStatus(13))
        #expect(events.list == ["configured", "change", "finish"])
        #expect(events.finished == 1)
    }

    @Test func aPlainReadAfterTheCommandEndedDoesNotEndTheNextOne() {
        let driver = agy()
        driver.run(.installing, onConfigured: configured())
        runner.answer(0, 0)
        runner.answer(1, 0)
        #expect(events.finished == 1)

        driver.run(.removing, onConfigured: configured())
        driver.refresh(force: false)
        runner.answer(3, 1)  // the plain read answers before the removal does
        #expect(events.finished == 1, "only the read that follows a finished command ends it")
    }

    @Test func aSuccessfulRemovalReadsTheStatusToo() {
        let driver = agy()
        driver.run(.removing, onConfigured: configured())
        runner.answer(0, 0)
        #expect(runner.commands == ["agy-uninstall", "agy-status"])
        runner.answer(1, 1)
        #expect(driver.state == .notInstalled)
        #expect(events.list == ["configured", "change", "finish"])
    }

    // MARK: Install and removal that fail

    @Test func aFailedClaudeInstallKeepsTheLastCountAndSaysWhy() {
        let driver = claude()
        driver.refresh(force: false)
        runner.answer(0, 0, claudeStatus(13))
        events.list = []

        driver.run(.installing, onConfigured: configured())
        runner.answer(1, 1, "Could not write /Users/x/.claude/settings.json: Permission denied")
        #expect(driver.state.condition == .failed(.update))
        #expect(driver.state.lastCount == 13)
        #expect(driver.state.connectFailure == .notWritable)
        #expect(events.list == ["change", "finish"], "no configure, no status read")
        #expect(runner.commands == ["status", "install"])
    }

    @Test func aClaudeStatusAnswerAlreadyInFlightStillLandsAfterAFailedCommand() {
        let driver = claude()
        driver.refresh(force: false)  // in flight
        driver.run(.installing, onConfigured: configured())
        runner.answer(1, 1, "Could not parse /Users/x/.claude/settings.json")
        #expect(driver.state.condition == .failed(.update))

        runner.answer(0, 1, claudeStatus(9))
        #expect(driver.state == .counted(9, of: 13), "Claude's failure does not outlive a read")
    }

    @Test func aFailedAgyInstallWithExitSixIsATakenName() {
        let driver = agy()
        driver.run(.installing, onConfigured: configured())
        runner.answer(0, 6)
        #expect(driver.state == .nameTaken)
        #expect(events.list == ["change", "finish"])
        #expect(runner.commands == ["agy-install"], "a failed install reads no status")
    }

    @Test func aTakenNameDropsAStatusThatWasStillOnItsWay() {
        let driver = agy()
        driver.refresh(force: false)  // in flight
        driver.run(.installing, onConfigured: configured())
        runner.answer(1, 6)
        runner.answer(0, 1)  // agy-status reports a taken name as not installed
        #expect(driver.state == .nameTaken)
        #expect(events.list == ["change", "finish"])
    }

    @Test func aFailedAgyInstallWithExitFiveIsAReadFailure() {
        let driver = agy()
        driver.run(.installing, onConfigured: configured())
        runner.answer(0, 5)
        #expect(driver.state.condition == .failed(.read))
        #expect(events.finished == 1 && events.configured == 0)
    }

    @Test func aFailedAgyRemovalIsTheSameAsAFailedInstall() {
        let driver = agy()
        driver.run(.removing, onConfigured: configured())
        runner.answer(0, 5)
        #expect(driver.state.condition == .failed(.read))
        let second = agy()
        second.run(.removing, onConfigured: configured())
        runner.answer(1, 6)
        #expect(second.state == .nameTaken)
    }

    @Test func aFailureEndsTheCommandEvenWhenTheStateDoesNotChange() {
        let driver = agy()
        driver.run(.installing, onConfigured: configured())
        runner.answer(0, 5)
        driver.run(.installing, onConfigured: configured())
        runner.answer(1, 5)
        #expect(events.list == ["change", "finish", "finish"])
    }

    @Test func aFailureAfterASuccessDoesNotLeaveTheOldFlagToEndAnotherRead() {
        let driver = agy()
        driver.run(.installing, onConfigured: configured())
        runner.answer(0, 0)  // the status read that would end it is now in flight
        driver.run(.removing, onConfigured: configured())
        runner.answer(2, 6)  // fails first: the read in flight is dropped, and the flag with it
        #expect(events.finished == 1)
        runner.answer(1, 0)
        #expect(events.finished == 1, "the dropped read ends nothing")
        #expect(driver.state == .nameTaken)
    }
}

// MARK: - Codex through the same interface

@Suite struct CodexHookDriverTests {
    private let fake = FakeHookRunner()
    private let events = Events()

    private func driver(mentioned: Bool = true) -> CodexHooks {
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-driver-\(UUID().uuidString).json")
        if mentioned { try? "bellhop-hook".write(to: file, atomically: true, encoding: .utf8) }
        let hooks = CodexHooks(binary: "/fake/bellhop-hook", hooksURL: { file }, runner: fake.runner)
        hooks.onChange = { [events] in events.list.append("change") }
        hooks.onFinish = { [events] in events.list.append("finish") }
        return hooks
    }

    private func configured() -> () -> Void { { [events] in events.list.append("configured") } }

    @Test func codexIsAHookDriver() {
        let hooks: any HookDriving = driver()
        #expect(hooks.state == HookState())
    }

    @Test func installRunsCodexInstallAndConfiguresWhenTheEntriesAreWritten() {
        let hooks = driver()
        hooks.run(.installing, onConfigured: configured())
        #expect(fake.calls == [["codex-install"]])
        fake.answer(0, 3, "Codex hooks: 10/10 events installed, trusted; restart Codex")
        #expect(hooks.state == .needsReload)
        #expect(events.list == ["configured", "change", "finish"])
    }

    @Test func anInstallWhoseEntriesCouldNotBeConfirmedStillConfigures() {
        let hooks = driver()
        hooks.run(.installing, onConfigured: configured())
        fake.answer(0, 4)
        #expect(hooks.state == .trustUnknown)
        #expect(events.configured == 1)
    }

    @Test func aFailedInstallDoesNotConfigureButStillFinishes() {
        let hooks = driver()
        hooks.run(.installing, onConfigured: configured())
        fake.answer(0, 5)
        #expect(hooks.state.condition == .failed(.read))
        #expect(events.list == ["change", "finish"])
    }

    @Test func removalRunsCodexUninstallAndAFailureReadsAsAFailedRead() {
        let hooks = driver()
        hooks.run(.removing, onConfigured: configured())
        #expect(fake.calls == [["codex-uninstall"]])
        fake.answer(0, 5)
        #expect(hooks.state == .readFailed)
        #expect(events.list == ["change", "finish"])
    }

    @Test func refreshPassesForceThroughToTheThrottle() {
        let hooks = driver()
        hooks.refresh(force: false)
        fake.answer(0, 0)
        hooks.refresh(force: false)
        #expect(fake.calls.count == 1, "within the interval")
        hooks.refresh(force: true)
        #expect(fake.calls.count == 2)
    }
}

// MARK: - The controller's side

/// A driver the test controls: it answers nothing by itself and counts what it was asked.
private final class FakeDriver: HookDriving {
    var state = HookState()
    var onChange: (() -> Void)?
    var onFinish: (() -> Void)?
    private(set) var refreshes: [Bool] = []
    private(set) var runs: [HookCommand] = []
    private var configure: [() -> Void] = []

    func refresh(force: Bool) { refreshes.append(force) }

    func run(_ command: HookCommand, onConfigured: @escaping () -> Void) {
        runs.append(command)
        configure.append(onConfigured)
    }

    func settle(_ new: HookState) {
        state = new
        onChange?()
    }

    func configured() { configure.removeFirst()() }
}

@MainActor @Suite(.serialized) struct HookDriverControllerTests {
    private func sessionStart(_ agent: AgentID) -> [String: Any] {
        agentEnvelope("SessionStart", session: "s-\(agent.rawValue)", agent: agent.rawValue)
    }

    @Test func runHookForAnAgentWithNoDriverRunsNothing() {
        let rig = AgyAppTests.Rig()
        let future = AgentID(rawValue: "future")
        #expect(rig.c.hookDrivers[future] == nil)
        rig.c.runHook(future, .installing)
        #expect(rig.runs.value.isEmpty)
        #expect(rig.hooks.running.isEmpty)
        #expect(rig.settings.running.isEmpty)
    }

    @Test func anAgentWithNoDriverDoesNotStopTheOthers() {
        let rig = AgyAppTests.Rig()
        rig.c.runHook(AgentID(rawValue: "future"), .installing)
        rig.c.runHook(.claude, .installing)
        #expect(rig.runs.value == ["install"])
        #expect(rig.hooks.running == [.claude: .installing])
    }

    @Test func everyShippedAgentGetsADriverAtInit() {
        let rig = AgyAppTests.Rig()
        #expect(Set(rig.c.hookDrivers.keys) == Set(AgentID.shipped))
        #expect(rig.c.hookDrivers[.codex] === rig.c.codexHooks)
    }

    @Test func aDriverIsSeededWiredAndAnsweredThroughTheSharedState() throws {
        let rig = AgyAppTests.Rig()
        let fake = FakeDriver()
        fake.state = .partial
        rig.c.setHookDriver(fake, for: .agy)
        #expect(rig.hooks.states[.agy] == .partial, "seeded from the driver")

        fake.settle(.installed)
        #expect(rig.hooks.states[.agy] == .installed)
        #expect(rig.settings.hook(.agy) == .installed, "and copied to the settings model")
        #expect(rig.settings.hook(.claude) == HookState(), "the other agents are untouched")

        rig.c.runHook(.agy, .removing)
        #expect(fake.runs == [.removing] && rig.runs.value.isEmpty, "the fake ran it, not the hook binary")
        #expect(rig.hooks.running[.agy] == .removing && rig.settings.running[.agy] == .removing)

        fake.onFinish?()
        #expect(rig.hooks.running.isEmpty && rig.settings.running.isEmpty)
    }

    @Test func aSecondCommandForARunningAgentStartsNothing() {
        let rig = AgyAppTests.Rig()
        let fake = FakeDriver()
        rig.c.setHookDriver(fake, for: .agy)
        rig.c.runHook(.agy, .installing)
        rig.c.runHook(.agy, .removing)
        #expect(fake.runs == [.installing])
    }

    @Test func openingSettingsRefreshesEveryDriverWithForce() {
        let rig = AgyAppTests.Rig()
        let fakes = Dictionary(uniqueKeysWithValues: AgentID.shipped.map { ($0, FakeDriver()) })
        for (agent, fake) in fakes { rig.c.setHookDriver(fake, for: agent) }
        rig.c.runSettingsEffect(.refreshHookStatus)
        for agent in AgentID.shipped { #expect(fakes[agent]?.refreshes == [true], "\(agent)") }
    }

    @Test func theReceiptResetsWhenTheCommandChangedTheFileAndNothingElseConfirmedSince() {
        let rig = AgyAppTests.Rig()
        let fake = FakeDriver()
        rig.c.setHookDriver(fake, for: .claude)
        rig.c.store.ingest(sessionStart(.claude))
        #expect(rig.c.store.liveHookAgents == [.claude])

        rig.c.runHook(.claude, .installing)
        #expect(rig.c.store.liveHookAgents == [.claude], "nothing changed yet")
        fake.configured()
        #expect(rig.c.store.liveHookAgents.isEmpty, "the next event proves the new hooks")
    }

    @Test func aReceiptThatArrivedWhileTheCommandRanIsKept() {
        let rig = AgyAppTests.Rig()
        let fake = FakeDriver()
        rig.c.setHookDriver(fake, for: .claude)
        rig.c.runHook(.claude, .installing)
        rig.c.store.ingest(sessionStart(.claude))
        fake.configured()
        #expect(rig.c.store.liveHookAgents == [.claude], "an event after the command started is not stale")
    }

    @Test func aFailedCommandNeverResetsTheReceipt() {
        let rig = AgyAppTests.Rig()
        let fake = FakeDriver()
        rig.c.setHookDriver(fake, for: .claude)
        rig.c.store.ingest(sessionStart(.claude))
        rig.c.runHook(.claude, .installing)
        fake.onFinish?()  // ends without ever calling onConfigured
        #expect(rig.c.store.liveHookAgents == [.claude])
    }
}

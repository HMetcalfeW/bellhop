import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// A Claude session whose turn has ended but whose background agents or commands still run shows
// as working, and turns to your turn once the last of them ends. Payloads follow Claude Code's
// hook shapes; the process table is a fixture.

private let pid = 6100

private func agentCall(_ id: String, _ description: String) -> [String: Any] {
    ["tool_name": "Agent", "tool_use_id": id,
     "tool_input": ["subagent_type": "builder", "description": description, "prompt": "…", "run_in_background": true]]
}

private func agent(_ id: String) -> [String: Any] { ["agent_id": id, "agent_type": "builder"] }

private func backgroundBash(_ command: String, id: String, agent: String? = nil) -> [String: Any] {
    var ev: [String: Any] = ["tool_name": "Bash", "tool_use_id": id,
                             "tool_input": ["command": command, "description": "Run it", "run_in_background": true]]
    if let agent { ev["agent_id"] = agent; ev["agent_type"] = "builder" }
    return ev
}

private func shellTask(_ id: String, _ command: String) -> [String: Any] {
    ["id": id, "type": "shell", "status": "running", "description": "Run it", "command": command]
}

private func agentTask(_ id: String) -> [String: Any] {
    ["id": id, "type": "subagent", "status": "running", "description": "WP1", "agent_type": "builder"]
}

private func stop(_ tasks: [[String: Any]] = []) -> [String: Any] {
    ["last_assistant_message": "Launched.", "background_tasks": tasks]
}

/// The argv of the shell Claude Code runs a Bash command in, joined with spaces, as
/// `ProcessTree.descendantProcesses` reports it.
private func wrapper(_ command: String) -> String {
    let quoted = command.replacingOccurrences(of: "'", with: #"'"'"'"#)
    return "/bin/zsh -c source /Users/u/.claude/shell-snapshots/snapshot-zsh-1796588475495-xkgzb8.sh 2>/dev/null"
        + #" || true && \builtin setopt NO_EXTENDED_GLOB 2>/dev/null || true && eval '"# + quoted
        + "' < /dev/null && pwd -P >| /tmp/claude-c9cb-cwd"
}

private func process(_ command: String, started: Double, pid: Int32 = 7000) -> ProcessTree.Descendant {
    ProcessTree.Descendant(pid: pid, command: wrapper(command), started: at(started))
}

private let suite = "go test -race -count=1 ./hack/..."
private let ciWatch = "gh run watch 4821 --exit-status"

private let a1 = ShellLiveness.Owner(id: "a1", startedAt: nil)

private final class Rig {
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    var moves: [(Phase, Phase)] = []
    /// What the process table shows under the session.
    var running: [ProcessTree.Descendant] = []

    init() {
        _ = TestEnv.support
        store.onTransition = { [unowned self] s, old in self.moves.append((old, s.phase)) }
    }

    func send(_ name: String, at ts: Double, _ extra: [String: Any] = [:], replay: Bool = false) {
        store.ingest(agentEnvelope(name, session: "bg", ts: ts, pid: pid, extra: extra), replay: replay)
    }

    func prune(at ts: Double, times: Int = 1) {
        let table = running
        for _ in 0..<times { store.prune(now: at(ts), alive: { _ in true }, descendants: { _ in table }) }
    }

    var session: AgentSession? { store.sessions["bg"] }
    var phase: Phase? { session?.phase }
    var finished: Int { moves.filter { $0.1 == .yourTurn }.count }
}

@Suite struct BackgroundWorkTests {
    // MARK: The cases from the report

    @Test func noBackgroundWorkGoesGreenAsBefore() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, ["tool_name": "Read", "tool_input": ["file_path": "/x"]])
        rig.send("Stop", at: 3, stop())
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
        rig.prune(at: 10, times: 3)
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.shells.isEmpty == true)
    }

    @Test func oneBackgroundAgentHoldsUntilItStops() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, agentCall("toolu_a", "WP1"))
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("PostToolUse", at: 4, agentCall("toolu_a", "WP1"))
        rig.send("Stop", at: 5, stop([agentTask("a1")]))
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "1 agent working")
        #expect(rig.finished == 0)
        rig.send("SubagentStop", at: 60, agent("a1"))
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    /// The report: an agent ends its turn while its own background command runs. Claude says it
    /// "is waiting on its own background work"; `SubagentStop` has fired, the command has not ended.
    @Test func anAgentWaitingOnItsOwnBackgroundWorkKeepsTheSessionWorking() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, agentCall("toolu_a", "WP1"))
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        rig.send("PreToolUse", at: 10, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("PostToolUse", at: 11, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 12, agent("a1"))
        #expect(rig.session?.subagents.isEmpty == true)
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "1 command running")
        // The main thread wakes for the "waiting" notice and stops again; its list may omit the
        // agent's own command, which must not end the hold.
        rig.send("Stop", at: 20, stop())
        #expect(rig.phase == .working)
        #expect(rig.finished == 0)
        rig.running = [process(suite, started: 10)]
        rig.prune(at: 30, times: 3)
        #expect(rig.phase == .working)
        // The command ends; the agent resumes, reports and stops.
        rig.running = []
        rig.send("PreToolUse", at: 40, ["agent_id": "a1", "agent_type": "builder", "tool_name": "Read",
                                        "tool_input": ["file_path": "/log"]])
        rig.prune(at: 41, times: 2)
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.phase == .working)  // the agent itself is running again
        rig.send("SubagentStop", at: 50, agent("a1"))
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func aStopThatListsTheAgentsCommandDoesNotCountItTwice() {
        let rig = Rig()
        rig.send("PreToolUse", at: 10, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 12, agent("a1"))
        rig.send("Stop", at: 20, stop([shellTask("bozhwzat0", suite)]))
        #expect(rig.session?.shells.map(\.id) == ["bozhwzat0"])
        #expect(rig.session?.shells.first?.startedAt == at(10))
        #expect(rig.session?.subagentActivity == "1 command running")
    }

    // MARK: The main thread's own background shell

    private func watching(_ rig: Rig, stopAt: Double = 4) {
        rig.send("UserPromptSubmit", at: 1, ["prompt": "push and watch CI"])
        rig.send("PreToolUse", at: 2, backgroundBash(ciWatch, id: "toolu_w"))
        rig.send("PostToolUse", at: 3, backgroundBash(ciWatch, id: "toolu_w"))
        rig.send("Stop", at: stopAt, ["last_assistant_message": "Watching the run.",
                                      "background_tasks": [shellTask("b1", ciWatch)]])
    }

    @Test func aMainThreadShellHoldsTheRowAtStopAndItsExitIsOneMoment() {
        let rig = Rig()
        watching(rig)
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "A shell is running")
        #expect(RowText.activity(rig.session!).verb == "A shell is running")
        #expect(rig.finished == 0, "no sound while the shell runs")
        #expect(rig.session?.shells.map(\.command) == [ciWatch], "still listed on the child line")
        rig.running = [process(ciWatch, started: 2)]
        rig.prune(at: 30, times: 3)
        #expect(rig.phase == .working)
        // The run finishes; Claude Code wakes the model, so the row waits for it rather than flashing green.
        rig.running = []
        rig.prune(at: 60, times: 2)
        #expect(rig.phase == .working)
        #expect(rig.session?.shells.isEmpty == false, "kept as ended, not listed")
        #expect(RowText.children(rig.session!).items.isEmpty)
        #expect(rig.finished == 0)
        #expect(AgentSession.resumeGrace == 90)
        rig.prune(at: 60 + 90)
        #expect(rig.phase == .working)  // exactly the grace: not yet
        // Nothing woke the model: one finished sound, when the grace runs out.
        rig.prune(at: 60 + 91)
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.phaseSince == at(60 + 91))
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.finished == 1)
        rig.prune(at: 400, times: 3)
        #expect(rig.finished == 1)
    }

    @Test func aWokenModelsStopIsTheOnlySoundWhenAMainThreadShellEnds() {
        let rig = Rig()
        watching(rig)
        rig.running = [process(ciWatch, started: 2)]
        rig.prune(at: 30)
        rig.running = []
        rig.prune(at: 60, times: 2)
        #expect(rig.phase == .working)
        #expect(rig.finished == 0)
        rig.send("PreToolUse", at: 70, ["tool_name": "Read", "tool_input": ["file_path": "/tmp/b1.output"]])
        rig.send("Stop", at: 75, ["last_assistant_message": "CI is green."])
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1, "the woken turn's Stop is the one sound")
        rig.prune(at: 60 + 200, times: 3)
        #expect(rig.finished == 1, "the grace does not sound a second time")
        #expect(rig.session?.shells.isEmpty == true)
    }

    @Test func aRestoredRowDropsAnEndedMainThreadShellWithoutGrace() {
        let rig = Rig()
        rig.store.clock = { at(110) }
        rig.send("Stop", at: 100, stop([shellTask("b1", ciWatch)]), replay: true)
        #expect(rig.phase == .working)
        rig.prune(at: 120, times: 2)  // it ended while Bellhop was not running
        #expect(rig.phase == .yourTurn)
        #expect(rig.moves.isEmpty, "a restored row never sounds")
    }

    // MARK: A restart keeps the hold

    @Test func aReplayedStopInsideTheWindowStillHoldsWithoutASound() {
        let rig = Rig()
        rig.store.clock = { at(100 + AgentSession.mainShellHold - 60) }
        rig.send("Stop", at: 100, stop([shellTask("b1", ciWatch)]), replay: true)
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "A shell is running")
        rig.running = [process(ciWatch, started: 50)]
        rig.prune(at: 100 + AgentSession.mainShellHold)
        #expect(rig.phase == .working)
        rig.prune(at: 100 + AgentSession.mainShellHold + 1)
        #expect(rig.phase == .yourTurn, "the hold runs out fifteen minutes after the Stop, not after the restart")
        #expect(rig.session?.shells.count == 1)
        #expect(rig.moves.isEmpty, "replay and a restored row never sound")
    }

    @Test func aReplayedStopPastTheWindowDoesNotHold() {
        let rig = Rig()
        rig.store.clock = { at(100 + AgentSession.mainShellHold + 1) }
        rig.send("Stop", at: 100, stop([shellTask("b1", ciWatch)]), replay: true)
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.shells.count == 1, "still listed")
        rig.running = [process(ciWatch, started: 50)]
        rig.prune(at: 100 + AgentSession.mainShellHold + 2)
        #expect(rig.phase == .yourTurn)
    }

    // MARK: A hold that ran out stays out

    @Test func aWakeUpStopDoesNotStartAnotherHoldAfterOneRanOut() {
        let rig = Rig()
        watching(rig)
        rig.running = [process(ciWatch, started: 2)]
        let late = 4 + AgentSession.mainShellHold + 1
        rig.prune(at: late)
        #expect(rig.phase == .yourTurn)
        rig.send("PreToolUse", at: late + 5, ["tool_name": "Read", "tool_input": ["file_path": "/tmp/x"]])
        rig.send("Stop", at: late + 10, stop([shellTask("b1", ciWatch)]))
        #expect(rig.phase == .yourTurn, "the shell is still there but its hold is spent")
        #expect(rig.session?.subagentActivity == nil)
    }

    @Test func aSnapshotMatchesThisTurnsShellBeforeAnEarlierTurnsWithTheSameCommand() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, backgroundBash(ciWatch, id: "toolu_1"))
        rig.send("Stop", at: 3, stop([shellTask("b1", ciWatch)]))
        rig.send("UserPromptSubmit", at: 10, ["prompt": "again"])  // retires the first
        rig.send("PreToolUse", at: 11, backgroundBash(ciWatch, id: "toolu_2"))
        rig.send("Stop", at: 12, stop([shellTask("b2", ciWatch)]))
        #expect(rig.phase == .working, "the new shell is the one that just ended its turn")
        #expect(rig.session?.shells.map(\.id) == ["b2"])
    }

    @Test func twoMainThreadShellsHoldUntilTheLastEnds() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, backgroundBash(ciWatch, id: "toolu_w"))
        rig.send("PreToolUse", at: 3, backgroundBash(suite, id: "toolu_s"))
        rig.send("Stop", at: 4, stop([shellTask("b1", ciWatch), shellTask("b2", suite)]))
        #expect(rig.session?.subagentActivity == "2 shells running")
        rig.running = [process(suite, started: 3)]  // the watch ended
        rig.prune(at: 30, times: 2)
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "A shell is running")
        #expect(rig.finished == 0)
        rig.running = []
        rig.prune(at: 40, times: 2)
        #expect(rig.phase == .working, "the last one ended: the row waits for the model to wake")
        #expect(rig.finished == 0)
        rig.prune(at: 40 + 91)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func aMainThreadShellStopsHoldingFifteenMinutesAfterTheTurnEnded() {
        let rig = Rig()
        // A long turn: the limit counts from the Stop, not from when the shell started.
        watching(rig, stopAt: 1_000)
        rig.running = [process(ciWatch, started: 2)]
        #expect(AgentSession.mainShellHold == 15 * 60)
        rig.prune(at: 1_000 + AgentSession.mainShellHold)
        #expect(rig.phase == .working)  // exactly the limit: not yet
        let late = 1_000 + AgentSession.mainShellHold + 1
        rig.prune(at: late)
        #expect(rig.phase == .yourTurn, "a dev server never ends: the owner is not kept waiting")
        #expect(rig.session?.phaseSince == at(late))
        #expect(rig.session?.shells.map(\.command) == [ciWatch], "the shell stays listed")
        #expect(rig.session?.subagentActivity == nil)
        #expect(rig.finished == 1, "the turn's finished moment, once")
        rig.prune(at: late + 60, times: 3)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
        rig.running = []
        rig.prune(at: late + 120, times: 2)
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.finished == 1, "its later end is not a second moment")
    }

    @Test func aQuestionDuringAMainThreadShellStillNeedsTheOwner() {
        let rig = Rig()
        watching(rig)
        #expect(rig.phase == .working)
        rig.send("PreToolUse", at: 20, ["tool_name": "AskUserQuestion", "tool_use_id": "toolu_q",
                                        "tool_input": ["questions": [["question": "Merge it?", "options": []]]]])
        #expect(rig.phase == .attention)
        #expect(rig.session?.pillLabel == "question")
        rig.running = [process(ciWatch, started: 2)]
        rig.prune(at: 30, times: 3)
        #expect(rig.phase == .attention)
        #expect(rig.session?.shells.count == 1, "the shell is kept while the owner is asked")
    }

    @Test func aShellFromAnEarlierTurnDoesNotHoldALaterTurn() {
        let rig = Rig()
        watching(rig)
        rig.running = [process(ciWatch, started: 2)]
        rig.send("UserPromptSubmit", at: 10, ["prompt": "now something else"])
        rig.send("Stop", at: 12, stop([shellTask("b1", ciWatch)]))
        #expect(rig.phase == .yourTurn, "the shell is not this turn's")
        #expect(rig.session?.shells.count == 1)
        #expect(rig.session?.subagentActivity == nil)
        rig.prune(at: 20, times: 3)
        #expect(rig.phase == .yourTurn)
    }

    @Test func aStopThatListsNoShellEndsTheTurnAtOnce() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, backgroundBash("npm run dev", id: "toolu_d"))
        rig.send("Stop", at: 4, stop())  // the shell already ended
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.finished == 1)
    }

    @Test func aStopWithoutAShellListDoesNotHoldTheRow() {
        // An older Claude Code sends no list: the main thread's shells are dropped, as before.
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, backgroundBash(ciWatch, id: "toolu_w"))
        rig.send("Stop", at: 4, ["last_assistant_message": "Watching."])
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.shells.isEmpty == true)
    }

    @Test func aMainThreadShellWithNoProcessCheckIsOnlyListed() {
        // No pid: nothing can see the shell end, so it would hold the row for the whole limit.
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        _ = TestEnv.support
        store.ingest(agentEnvelope("PreToolUse", session: "np", ts: 2, extra: backgroundBash(ciWatch, id: "toolu_w")))
        store.ingest(agentEnvelope("Stop", session: "np", ts: 4, extra: stop([shellTask("b1", ciWatch)])))
        #expect(store.sessions["np"]?.phase == .yourTurn)
        #expect(store.sessions["np"]?.shells.count == 1)
        store.remove("np")
    }

    @Test func aMainThreadShellBesideASubagentsReadsAsCommands() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, backgroundBash(ciWatch, id: "toolu_w"))
        rig.send("PreToolUse", at: 3, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 4, agent("a1"))
        rig.send("Stop", at: 5, stop([shellTask("b1", ciWatch), shellTask("b2", suite)]))
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "2 commands running")
    }

    @Test func aSubagentsBackgroundTestRunHoldsUntilItsProcessEnds() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, agentCall("toolu_a", "WP1"))
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        rig.send("PreToolUse", at: 5, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 6, agent("a1"))
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "1 command running")
        #expect(rig.finished == 0)
        rig.running = [process(suite, started: 5)]
        rig.prune(at: 8, times: 5)
        #expect(rig.phase == .working)
        // All background work completed: two ticks without the process end it. The agent is told and
        // usually resumes, so the row waits `resumeGrace` for its next hook. None comes: one finished moment.
        rig.running = []
        rig.prune(at: 30)
        rig.prune(at: 34)
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "1 agent working")
        #expect(RowText.children(rig.session!).items.isEmpty, "the ended command is not listed")
        #expect(AgentSession.resumeGrace == 90)
        rig.prune(at: 34 + 90)
        #expect(rig.phase == .working)  // exactly the grace: not yet
        rig.prune(at: 34 + 91)
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.phaseSince == at(34 + 91))
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.finished == 1)
        rig.prune(at: 34 + 200, times: 2)
        #expect(rig.finished == 1)
    }

    @Test func anAgentThatResumesWithinTheGraceIsFollowedWithOneMoment() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        rig.send("PreToolUse", at: 5, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 6, agent("a1"))
        rig.prune(at: 30, times: 2)  // the command ended
        #expect(rig.phase == .working)
        // The agent reads its output, reports and stops: the row follows it, never green in between.
        rig.send("PreToolUse", at: 33, ["agent_id": "a1", "agent_type": "builder", "tool_name": "Read",
                                        "tool_input": ["file_path": "/tmp/s.output"]])
        #expect(rig.phase == .working)
        #expect(rig.session?.shells.isEmpty == true)
        rig.send("SubagentStop", at: 40, agent("a1"))
        #expect(rig.phase == .yourTurn)
        rig.send("Stop", at: 45, stop())  // the main thread's wake-up turn
        rig.prune(at: 200, times: 2)
        #expect(rig.finished == 1, "one your-turn moment")
        #expect(!rig.moves.contains { $0.0 == .yourTurn && $0.1 == .working }, "no flap back to working")
    }

    @Test func anAgentThatResumesBeforeTheCheckNoticesNeedsNoGrace() {
        let rig = Rig()
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        rig.send("PreToolUse", at: 5, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 6, agent("a1"))
        rig.send("PreToolUse", at: 20, ["agent_id": "a1", "agent_type": "builder", "tool_name": "Read",
                                        "tool_input": ["file_path": "/tmp/s.output"]])
        rig.prune(at: 22, times: 2)  // the agent already holds the row: the shell just goes
        #expect(rig.session?.shells.isEmpty == true)
        rig.send("SubagentStop", at: 30, agent("a1"))
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func aCompletionThatRestartsTheTurnGoesBackToWorkingThenFinishes() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, backgroundBash("make test", id: "toolu_m"))
        rig.send("Stop", at: 4, stop([shellTask("b1", "make test")]))
        #expect(rig.phase == .working)
        #expect(rig.finished == 0)
        rig.prune(at: 30, times: 2)  // it completed
        #expect(rig.phase == .working, "the model is being woken: no flash of your turn")
        #expect(rig.finished == 0)
        // The completion notice wakes the main thread, which reads the output and answers.
        rig.send("PreToolUse", at: 35, ["tool_name": "Read", "tool_input": ["file_path": "/tmp/b1.output"]])
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == nil)  // the main thread's own work shows
        rig.send("Stop", at: 40, stop())
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1, "the woken turn's Stop is the only sound")
    }

    @Test func aTurnThatRestartsWhileTheAgentsCommandIsStillListedFinishesOnce() {
        let rig = Rig()
        rig.send("PreToolUse", at: 2, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("SubagentStop", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([shellTask("b1", suite)]))
        #expect(rig.phase == .working)
        rig.send("PreToolUse", at: 35, ["tool_name": "Read", "tool_input": ["file_path": "/tmp/b1.output"]])
        rig.prune(at: 36, times: 2)  // the process is gone while the main thread works: no moment
        #expect(rig.phase == .working)
        #expect(rig.finished == 0)
        rig.send("Stop", at: 40, stop())
        #expect(rig.phase == .working, "the agent may still pick up its result")
        rig.prune(at: 36 + 91)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    // MARK: Stale work is bounded

    @Test func anAgentsCommandThatNeverEndsStopsHoldingAfterTheLimit() {
        let rig = Rig()
        rig.send("PreToolUse", at: 2, backgroundBash("npm run watch", id: "toolu_w", agent: "a1"))
        rig.send("SubagentStop", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([shellTask("b1", "npm run watch")]))
        rig.running = [process("npm run watch", started: 2)]
        #expect(AgentSession.shellHoldLimit == 60 * 60)
        rig.prune(at: 2 + AgentSession.shellHoldLimit)
        #expect(rig.phase == .working)  // exactly the limit: not yet
        let late = 2 + AgentSession.shellHoldLimit + 1
        rig.prune(at: late)
        #expect(rig.phase == .yourTurn)
        #expect(rig.session?.phaseSince == at(late))
        #expect(rig.session?.shells.count == 1, "still running, so still listed")
        #expect(rig.finished == 1, "the last hold ending is the turn's finished moment")
        // A later Stop that still lists it does not make it hold again.
        rig.send("Stop", at: late + 10, stop([shellTask("b1", "npm run watch")]))
        #expect(rig.phase == .yourTurn)
    }

    @Test func anAgentsCommandWithoutAProbeIsTrackedByItsExactText() {
        let rig = Rig()
        // The probe stops at the quote, so only the exact text can tell this command ended.
        let quoted = #"cd "/w/repo" && go test ./..."#
        #expect(ShellLiveness.probe(quoted) == nil)
        rig.send("PreToolUse", at: 2, backgroundBash(quoted, id: "toolu_q", agent: "a1"))
        rig.send("SubagentStop", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([shellTask("b1", quoted)]))
        rig.running = [process(quoted, started: 2)]
        rig.prune(at: 100, times: 3)
        #expect(rig.phase == .working)
        rig.running = []
        rig.prune(at: 104, times: 2)
        rig.prune(at: 104 + 91)
        #expect(rig.phase == .yourTurn, "within minutes of its end, not after an hour")
        #expect(rig.finished == 1)
    }

    @Test func aSessionWhoseProcessIsGoneIsRemovedWithItsWork() {
        let rig = Rig()
        rig.send("PreToolUse", at: 2, backgroundBash(suite, id: "toolu_s", agent: "a1"))
        rig.send("Stop", at: 4, stop([shellTask("b1", suite)]))
        rig.store.prune(now: at(10), alive: { _ in false }, descendants: { _ in [] })
        #expect(rig.session == nil)
    }

    // MARK: An agent's foreground command is not background work

    /// The review's repro: a background agent runs `go build` in the foreground after the main turn ended.
    @Test func anAgentsForegroundCommandIsNotAdoptedAndItsStopIsPrompt() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("PreToolUse", at: 2, agentCall("toolu_a", "WP1"))
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        let build = ["agent_id": "a1", "agent_type": "builder", "tool_name": "Bash", "tool_use_id": "toolu_b",
                     "tool_input": ["command": "go build ./...", "description": "Build"]] as [String: Any]
        rig.send("PreToolUse", at: 7, build)
        rig.running = [process("go build ./...", started: 7, pid: 7100)]
        rig.prune(at: 8)
        #expect(rig.session?.shells.isEmpty == true, "its current foreground command")
        rig.running = []
        rig.send("PostToolUse", at: 9, build)
        rig.send("SubagentStop", at: 10, agent("a1"))
        #expect(rig.phase == .yourTurn)
        rig.prune(at: 12, times: 2)
        rig.prune(at: 200)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func aFoundCommandThatWasTheAgentsLastForegroundCallEndsWithItsStop() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        // The check runs before the command's PreToolUse is delivered, so the command is found.
        rig.running = [process("set -e\ngo build ./...", started: 7, pid: 7100)]
        rig.prune(at: 8)
        #expect(rig.session?.shells.first?.agentID == "a1")
        let build = ["agent_id": "a1", "agent_type": "builder", "tool_name": "Bash", "tool_use_id": "toolu_b",
                     "tool_input": ["command": "set -e\ngo build ./..."]] as [String: Any]
        rig.send("PreToolUse", at: 8.5, build)
        rig.running = []
        rig.send("PostToolUse", at: 9, build)
        rig.send("SubagentStop", at: 10, ["agent_id": "a1", "agent_type": "builder", "background_tasks": [agentTask("a1")]])
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.phase == .yourTurn)
        rig.prune(at: 12, times: 2)
        rig.prune(at: 200)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func anotherFoundCommandIsKeptByTheStopButGetsNoGrace() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("SubagentStart", at: 3, agent("a1"))
        rig.send("Stop", at: 4, stop([agentTask("a1")]))
        rig.send("PostToolUse", at: 5, ["agent_id": "a1", "agent_type": "builder", "tool_name": "Bash",
                                        "tool_input": ["command": "set -e\ngo build ./..."]])
        // Shares the first line with its last foreground call, but is a different script.
        rig.running = [process("set -e\ngo vet ./...", started: 7, pid: 7100)]
        rig.prune(at: 8)
        rig.send("SubagentStop", at: 10, ["agent_id": "a1", "agent_type": "builder", "background_tasks": [agentTask("a1")]])
        #expect(rig.session?.shells.map(\.id) == ["pid:7100"])
        #expect(rig.phase == .working)
        // Found, so maybe a foreground command whose hooks were missed: no resume grace once it ends.
        rig.running = []
        rig.prune(at: 12, times: 2)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func aFoundCommandOlderThanTheOnlyAgentIsNotItsWork() {
        let rig = Rig()
        rig.send("SubagentStart", at: 30, agent("a1"))
        rig.send("Stop", at: 31, stop([agentTask("a1")]))
        rig.running = [process(suite, started: 10, pid: 7100)]  // started before a1 existed
        rig.prune(at: 32)
        #expect(rig.session?.shells.first?.agentID == nil)
        #expect(rig.session?.runningShellCount == 0)
    }

    // MARK: Restarts and missed hooks

    @Test func aRestartWithARunningAgentPutsTheFoundCommandDownToIt() {
        let rig = Rig()
        // Only the last event survives a restart: here, a tool call of the running agent.
        rig.send("PreToolUse", at: 100, ["agent_id": "a1", "agent_type": "builder", "tool_name": "Read",
                                         "tool_input": ["file_path": "/x"]], replay: true)
        rig.running = [process(suite, started: 40, pid: 7100)]
        rig.prune(at: 200)
        #expect(rig.session?.shells.map(\.id) == ["pid:7100"])
        #expect(rig.session?.shells.first?.agentID == "a1")
        #expect(rig.session?.shells.first?.command == suite)
        #expect(rig.session?.shells.first?.startedAt == at(40))
        // The review's repro: waiting on its own background work, with a stop that lists only the agent.
        rig.send("SubagentStop", at: 210, ["agent_id": "a1", "agent_type": "builder", "background_tasks": [agentTask("a1")]])
        #expect(rig.session?.shells.map(\.id) == ["pid:7100"])
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "1 command running")
        rig.prune(at: 214, times: 3)
        #expect(rig.phase == .working, "still running")
        rig.running = []
        rig.prune(at: 230, times: 2)
        // No main-thread event survived the restart, so the row returns to its base phase.
        #expect(rig.phase == .idle)
        #expect(rig.moves.last.map { $0.0 == .working && $0.1 == .idle } == true)
    }

    @Test func aRestartWithTheAgentOnlyInTheLastStopListPutsTheCommandDownToIt() {
        let rig = Rig()
        // The surviving event is the main Stop listing the agent; the agent is rebuilt as not holding.
        rig.send("Stop", at: 100, stop([agentTask("a1")]), replay: true)
        #expect(rig.phase == .yourTurn)
        rig.running = [process(suite, started: 40, pid: 7100)]
        rig.prune(at: 200)
        #expect(rig.session?.shells.first?.agentID == "a1")
        #expect(rig.phase == .working)
        #expect(rig.session?.subagentActivity == "1 command running")
    }

    @Test func aCommandTwoAgentsCouldOwnIsListedWithoutHolding() {
        let rig = Rig()
        rig.send("SubagentStart", at: 2, agent("a1"))
        rig.send("SubagentStart", at: 3, agent("a2"))
        rig.send("Stop", at: 4, stop([agentTask("a1"), agentTask("a2")]))
        rig.running = [process(suite, started: 5, pid: 7100)]
        rig.prune(at: 8)
        #expect(rig.session?.shells.map(\.id) == ["pid:7100"])
        #expect(rig.session?.shells.first?.agentID == nil)
        #expect(rig.session?.runningShellCount == 0)
        rig.send("SubagentStop", at: 10, agent("a1"))
        rig.send("SubagentStop", at: 11, agent("a2"))
        #expect(rig.phase == .yourTurn)
    }

    @Test func aFoundCommandWithNoKnownAgentIsTheMainThreadsAndDoesNotHold() {
        let rig = Rig()
        rig.send("SubagentStop", at: 100, agent("a1"), replay: true)
        rig.send("Stop", at: 101, stop(), replay: true)
        rig.running = [process(suite, started: 40, pid: 7100)]
        rig.prune(at: 200)
        #expect(rig.session?.shells.map(\.id) == ["pid:7100"], "listed")
        #expect(rig.session?.shells.first?.agentID == nil)
        #expect(rig.phase == .yourTurn)
        rig.running = []
        rig.prune(at: 204, times: 2)
        #expect(rig.session?.shells.isEmpty == true)
        #expect(rig.moves.isEmpty)
    }

    @Test func aMissedLaunchByAWaitingAgentIsFoundSilentlyAndItsEndIsAMoment() {
        let rig = Rig()
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.send("SubagentStart", at: 2, agent("a1"))
        rig.send("Stop", at: 3, stop([agentTask("a1")]))
        let moved = rig.moves.count
        rig.running = [process(suite, started: 4)]  // its PreToolUse never arrived
        rig.prune(at: 8)
        #expect(rig.session?.shells.first?.agentID == "a1")
        #expect(rig.moves.count == moved, "finding a command is silent")
        rig.send("SubagentStop", at: 10, agent("a1"))
        #expect(rig.phase == .working)
        // A later Stop lists it under its task id: the same command, not a second one.
        rig.send("Stop", at: 20, stop([shellTask("b9", suite)]))
        rig.prune(at: 24)
        #expect(rig.session?.shells.map(\.id) == ["b9"])
        #expect(rig.phase == .working)
        rig.running = []
        rig.prune(at: 30, times: 2)
        rig.prune(at: 30 + 91)
        #expect(rig.phase == .yourTurn)
        #expect(rig.finished == 1)
    }

    @Test func nothingIsFoundWhileTheMainThreadWorks() {
        let rig = Rig()
        rig.running = [process(suite, started: 1)]
        rig.send("UserPromptSubmit", at: 1, ["prompt": "go"])
        rig.prune(at: 2)  // a foreground command of the turn itself
        #expect(rig.session?.shells.isEmpty == true)
    }

    @Test func nothingIsFoundBeforeTheFirstTurnOrBeyondTheLimit() {
        let rig = Rig()
        rig.send("SessionStart", at: 1, ["source": "startup"])
        rig.running = [process(suite, started: 1)]
        rig.prune(at: 2)
        #expect(rig.session?.shells.isEmpty == true)
        rig.send("UserPromptSubmit", at: 3, ["prompt": "go"])
        rig.send("SubagentStart", at: 4, agent("a1"))
        rig.send("Stop", at: 5, stop([agentTask("a1")]))
        // A command started long ago (a hung `rg`, a dev server from yesterday) is not background work to wait on.
        rig.running = [process("rg -n needle --hidden", started: 5 - AgentSession.shellHoldLimit - 60)]
        rig.prune(at: 6)
        #expect(rig.session?.shells.isEmpty == true)
    }

    @Test func codexSessionsAreNotSearched() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("Stop", session: "cx", agent: "codex", ts: 1, pid: pid, extra: stop()))
        var asked = 0
        store.prune(now: at(2), alive: { _ in true }, descendants: { _ in asked += 1; return [process(suite, started: 1)] })
        #expect(asked == 0)
        #expect(store.sessions["cx"]?.shells.isEmpty == true)
        store.remove("cx")
    }

    @Test func aCodexSessionsBackgroundShellNeverHoldsTheRow() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("PreToolUse", session: "cx2", agent: "codex", ts: 2, pid: pid,
                                   extra: backgroundBash(ciWatch, id: "toolu_w")))
        store.ingest(agentEnvelope("Stop", session: "cx2", agent: "codex", ts: 4, pid: pid, extra: stop([shellTask("b1", ciWatch)])))
        #expect(store.sessions["cx2"]?.phase == .yourTurn)
        #expect(store.sessions["cx2"]?.subagentActivity == nil)
        store.remove("cx2")
    }
}

@Suite struct ClaudeCommandShellTests {
    @Test func readsTheCommandOutOfClaudesWrapper() {
        #expect(ShellLiveness.claudeCommand(wrapper(suite)) == suite)
        let quoted = "cd /w && make lint > 'lint log' 2>&1; echo \"done $?\""
        #expect(ShellLiveness.claudeCommand(wrapper(quoted)) == quoted)
    }

    @Test func ignoresEveryOtherProcess() {
        #expect(ShellLiveness.claudeCommand("node /Users/u/.npm/_npx/mcp-server/index.js") == nil)
        #expect(ShellLiveness.claudeCommand("/bin/zsh -c eval 'npm run dev' < /dev/null") == nil)  // no snapshot
        #expect(ShellLiveness.claudeCommand("go test -race ./...") == nil)
        #expect(ShellLiveness.claudeCommand(wrapper("")) == nil)
    }

    @Test func aForkedSubshellIsOneCommand() {
        let forks = [process(suite, started: 5, pid: 1), process(suite, started: 5, pid: 2)]
        let found = ShellLiveness.discover(forks, known: [], owners: [a1], now: at(10), within: 3600)
        #expect(found.map(\.id) == ["pid:1"])
        #expect(found.first?.discovered == true)
        #expect(found.first?.holds == true)
    }

    @Test func aKnownShellIsNotFoundAgain() {
        let known = [BackgroundShell(id: "toolu_s", command: suite)]
        #expect(ShellLiveness.discover([process(suite, started: 5)], known: known, owners: [], now: at(10), within: 3600).isEmpty)
    }

    @Test func aShortCommandIsFoundAndTrackedByItsText() {
        let found = ShellLiveness.discover([process("ls", started: 5)], known: [], owners: [a1], now: at(10), within: 3600)
        #expect(found.map(\.command) == ["ls"])
    }

    @Test func aMultiLineCommandShowsItsFirstLineAndMatchesWhole() {
        let script = "set -e\ngo test ./...\nmake lint"
        #expect(ShellLiveness.claudeCommand(wrapper(script)) == "set -e")
        #expect(ShellLiveness.claudeScript(wrapper(script)) == script)
        let found = ShellLiveness.discover([process(script, started: 5)], known: [], owners: [], now: at(10), within: 3600)
        #expect(found.map(\.command) == ["set -e"])
        #expect(found.first?.script == script)
        var s = AgentSession(id: "m", at: t0)
        s.apply("PreToolUse", backgroundBash(script, id: "toolu_m"), at: at(1))
        #expect(s.shells.map(\.command) == ["set -e"])
        #expect(ShellLiveness.runs(s.shells[0], wrapper(script)))
    }

    @Test func twoScriptsThatShareAFirstLineAreTwoCommands() {
        let lint = "set -e\nmake lint", tests = "set -e\ngo test ./..."
        var s = AgentSession(id: "m", at: t0)
        s.apply("PreToolUse", backgroundBash(lint, id: "toolu_l", agent: "a1"), at: at(1))
        let shell = s.shells[0]
        #expect(!ShellLiveness.runs(shell, wrapper(tests)), "the other script running says nothing about this one")
        let step = ShellLiveness.step(shells: [shell], misses: ["toolu_l": 1], commands: [wrapper(tests)])
        #expect(step.shells.isEmpty)
        // Found running, the other script is its own shell, not covered by this one.
        let found = ShellLiveness.discover([process(tests, started: 2)], known: [shell], owners: [a1], now: at(10), within: 3600)
        #expect(found.map(\.script) == [tests])
        // A snapshot listing the other script does not claim this one.
        s.apply("Stop", stop([shellTask("b2", tests)]), at: at(5))
        #expect(Set(s.shells.map(\.script)) == [lint, tests])
    }

    @Test func anAgentThatStartedAfterTheProcessIsNotItsOwner() {
        let late = ShellLiveness.Owner(id: "a2", startedAt: at(20))
        #expect(ShellLiveness.owner(among: [late], startedAt: at(10)) == nil)
        #expect(ShellLiveness.owner(among: [late], startedAt: at(30)) == "a2")
        #expect(ShellLiveness.owner(among: [late, a1], startedAt: at(10)) == "a1", "the later agent is not a candidate")
        #expect(ShellLiveness.owner(among: [late, a1], startedAt: at(30)) == nil)
    }

    @Test func aMainThreadCommandIsListedButDoesNotHold() {
        let found = ShellLiveness.discover([process("npm run dev", started: 5)], known: [], owners: [], now: at(10), within: 3600)
        #expect(found.count == 1)
        #expect(found.first?.holds == false)
    }
}

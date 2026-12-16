import Foundation
import Testing
@testable import Bellhop

private func started(_ id: String, _ type: String = "Explore") -> [String: Any] {
    ["agent_id": id, "agent_type": type]
}

private func inside(_ id: String, tool: String = "Grep") -> [String: Any] {
    ["agent_id": id, "agent_type": "Explore", "tool_name": tool, "tool_input": ["pattern": "foo"]]
}

private func task(_ id: String, _ type: String = "subagent", agent: String = "Explore") -> [String: Any] {
    var t: [String: Any] = ["id": id, "type": type, "status": "running", "description": "d"]
    if type == "shell" { t["command"] = "npm run dev" } else { t["agent_type"] = agent }
    return t
}

private func stop(_ tasks: [[String: Any]]) -> [String: Any] {
    ["background_tasks": tasks, "last_assistant_message": "launched"]
}

/// A session whose main thread stopped with `ids` still running in the background.
private func stopped(with ids: [String]) -> AgentSession {
    var s = session()
    s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
    for (i, id) in ids.enumerated() { s.apply("SubagentStart", started(id), at: at(2 + Double(i))) }
    s.apply("Stop", stop(ids.map { task($0) }), at: at(10))
    return s
}

@Suite struct SubagentPhaseTests {
    // MARK: Phase

    @Test func stopWithARunningBackgroundSubagentIsWorking() {
        let s = stopped(with: ["a1"])
        #expect(s.phase == .working)
        #expect(s.basePhase == .yourTurn)
        #expect(s.pillLabel == "working")
        #expect(s.phaseSince == at(1))  // working since the prompt; the Stop did not restart it
    }

    @Test func stopWithoutSubagentsIsStillYourTurn() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("Stop", stop([]))])
        #expect(s.phase == .yourTurn)
        #expect(s.phaseSince == at(2))
    }

    @Test func lastSubagentStopGivesYourTurnOnce() {
        var s = stopped(with: ["a1", "a2"])
        s.apply("SubagentStop", started("a1"), at: at(20))
        #expect(s.phase == .working)  // one still running
        #expect(s.phaseSince == at(1))
        s.apply("SubagentStop", started("a2"), at: at(30))
        #expect(s.phase == .yourTurn)
        #expect(s.phaseSince == at(30))
        s.apply("SubagentStop", started("a2"), at: at(40))  // a repeat is not a second moment
        #expect(s.phase == .yourTurn)
        #expect(s.phaseSince == at(30))
    }

    @Test func storeChimesExactlyOnceWhenTheLastSubagentEnds() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var moves: [(Phase, Phase)] = []
        store.onTransition = { s, old in moves.append((old, s.phase)) }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "c", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("SubagentStart", session: "c", ts: 2, extra: started("a1")))
        store.ingest(agentEnvelope("Stop", session: "c", ts: 3, extra: stop([task("a1")])))
        store.ingest(agentEnvelope("SubagentStop", session: "c", ts: 4, extra: started("a1")))
        let yourTurn = moves.filter { $0.1 == .yourTurn }
        #expect(yourTurn.count == 1)
        #expect(yourTurn.first?.0 == .working)
        #expect(store.sessions["c"]?.phase == .yourTurn)
        store.remove("c")
    }

    @Test func aStopSnapshotThatDropsTheSubagentEndsTheHold() {
        var s = stopped(with: ["a1"])
        s.apply("UserPromptSubmit", ["prompt": "again"], at: at(20))
        #expect(s.phase == .working)
        s.apply("Stop", stop([]), at: at(30))  // a1 is no longer listed: it finished unseen
        #expect(s.subagents.isEmpty)
        #expect(s.phase == .yourTurn)
        #expect(s.phaseSince == at(30))
    }

    @Test func aStopSnapshotThatStillListsItKeepsTheHold() {
        var s = stopped(with: ["a1"])
        s.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x/y.swift"]], at: at(20))
        s.apply("Stop", stop([task("a1")]), at: at(30))
        #expect(s.phase == .working)
        #expect(s.phaseSince == at(1))
    }

    @Test func mainThreadWorkRunsOnAfterTheLastSubagentStops() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("SubagentStart", started("a1"))])
        s.apply("SubagentStop", started("a1"), at: at(5))
        #expect(s.phase == .working)  // the main agent is still working: no your-turn
        #expect(s.phaseSince == at(1))
    }

    @Test func attentionFromASubagentStaysAttention() {
        var s = stopped(with: ["a1"])
        let request: [String: Any] = ["agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash",
                                      "tool_input": ["command": "make build"]]
        s.apply("PermissionRequest", request, at: at(20))
        #expect(s.phase == .attention)
        s.apply("SubagentStart", started("a2"), at: at(21))
        #expect(s.phase == .attention)
        s.apply("PostToolUse", request, at: at(22))
        #expect(s.attention == nil)
        #expect(s.phase == .working)  // the main thread is still yielded behind running subagents
        s.apply("SubagentStop", started("a1"), at: at(23))
        s.apply("SubagentStop", started("a2"), at: at(24))
        #expect(s.phase == .yourTurn)  // not stuck working
    }

    @Test func mainThreadAttentionWinsOverSubagents() {
        var s = session()
        s.apply("SubagentStart", started("a1"), at: at(1))
        s.apply("PreToolUse", askQuestion, at: at(2))
        #expect(s.phase == .attention)
        s.apply("SubagentStop", started("a1"), at: at(3))
        #expect(s.phase == .attention)
    }

    @Test func errorWinsOverSubagents() {
        var s = stopped(with: ["a1"])
        s.apply("StopFailure", ["error": "rate limited"], at: at(20))
        #expect(s.phase == .error)
        #expect(s.subagents.count == 1)
    }

    @Test func idleSessionWithASubagentIsWorkingAndSessionStartResets() {
        var s = session()
        s.apply("SubagentStart", started("a1"), at: at(1))
        #expect(s.phase == .working)
        s.apply("SessionStart", ["source": "startup"], at: at(2))
        #expect(s.subagents.isEmpty)
        #expect(s.phase == .idle)
    }

    @Test func aMainThreadShellIsListedButDoesNotHold() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Bash", "tool_use_id": "t1",
                               "tool_input": ["command": "npm run dev", "run_in_background": true]], at: at(2))
        s.apply("Stop", stop([task("sh1", "shell")]), at: at(3))
        #expect(s.shells.count == 1)
        #expect(s.runningSubagentCount == 0)
        #expect(s.runningShellCount == 0)
        #expect(s.phase == .yourTurn)
        #expect(s.subagentActivity == nil)
    }

    @Test func aShellOfUnknownLauncherIsTheRunningSubagentsAndKeepsHoldingAfterItStops() {
        var s = stopped(with: ["a1"])
        s.pid = 4242  // the process check can see the shell end
        s.apply("Stop", stop([task("a1"), task("sh1", "shell")]), at: at(20))  // no hook announced sh1
        #expect(s.shells.first?.agentID == "a1")
        #expect(s.subagentActivity == "1 agent, 1 command running")
        s.apply("SubagentStop", started("a1"), at: at(21))
        #expect(s.shells.count == 1)
        #expect(s.phase == .working)
        #expect(s.subagentActivity == "1 command running")
    }

    @Test func aSubagentsShellDoesNotHoldWhereItsEndCannotBeSeen() {
        var s = stopped(with: ["a1"])  // no pid: no process check
        s.apply("PreToolUse", ["agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash", "tool_use_id": "t9",
                               "tool_input": ["command": "go test ./...", "run_in_background": true]], at: at(20))
        s.apply("SubagentStop", started("a1"), at: at(21))
        #expect(s.shells.count == 1, "listed")
        #expect(s.runningShellCount == 0)
        #expect(s.phase == .yourTurn)
    }

    @Test func idlePromptDoesNotEndTheHold() {
        var s = stopped(with: ["a1"])
        s.apply("Notification", ["notification_type": "idle_prompt"], at: at(20))
        #expect(s.phase == .working)
    }

    // MARK: Stale guard

    @Test func aSilentSubagentExpiresAfterThirtyMinutes() {
        var s = stopped(with: ["a1"])  // last seen at 10
        #expect(AgentSession.subagentExpiry == 30 * 60)
        #expect(s.expireSubagents(now: at(10 + 30 * 60)) == false)  // exactly 30 minutes: not yet
        #expect(s.phase == .working)
        let now = at(10 + 30 * 60 + 1)
        #expect(s.expireSubagents(now: now) == true)
        #expect(s.subagents.isEmpty)
        #expect(s.phase == .yourTurn)
        #expect(s.phaseSince == now)
    }

    @Test func anEventAttributedToASubagentRenewsIt() {
        var s = stopped(with: ["a1", "a2"])
        s.apply("PreToolUse", inside("a1"), at: at(20 * 60))
        let now = at(10 + 31 * 60)
        s.expireSubagents(now: now)
        #expect(s.subagents.map(\.id) == ["a1"])  // a2 expired, a1 was active 11 minutes ago
        #expect(s.phase == .working)
        #expect(s.phaseSince == at(1))
    }

    @Test func expiryDoesNotTouchAMainThreadThatIsWorking() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("SubagentStart", started("a1"))])
        s.expireSubagents(now: at(3 * 3600))
        #expect(s.subagents.isEmpty)
        #expect(s.phase == .working)
        #expect(s.phaseSince == at(1))
    }

    @Test func expiryWithNothingToDropChangesNothing() {
        var s = session()
        #expect(s.expireSubagents(now: at(99999)) == false)
        #expect(s.phase == .idle)
        #expect(s.phaseSince == t0)
    }

    @Test func pruneExpiresSilentlyAndOnce() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var moves: [(Phase, Phase)] = []
        store.onTransition = { s, old in moves.append((old, s.phase)) }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "p", ts: 1, pid: 4242, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("SubagentStart", session: "p", ts: 2, pid: 4242, extra: started("a1")))
        store.ingest(agentEnvelope("Stop", session: "p", ts: 3, pid: 4242, extra: stop([task("a1")])))
        moves.removeAll()
        let later = t0.addingTimeInterval(3 + AgentSession.subagentExpiry + 1)
        store.prune(now: later, alive: { _ in true }, descendants: { _ in [] })
        #expect(store.sessions["p"]?.phase == .yourTurn)
        #expect(store.sessions["p"]?.phaseSince == later)
        #expect(moves.isEmpty, "expiry is housekeeping: no sound, no peek")
        store.prune(now: later.addingTimeInterval(4), alive: { _ in true }, descendants: { _ in [] })
        #expect(moves.isEmpty)
        store.remove("p")
    }

    @Test func pruneKeepsAFreshSubagent() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SubagentStart", session: "f", ts: 1, pid: 4243, extra: started("a1")))
        store.prune(now: t0.addingTimeInterval(60), alive: { _ in true }, descendants: { _ in [] })
        #expect(store.sessions["f"]?.runningSubagentCount == 1)
        #expect(store.sessions["f"]?.phase == .working)
        store.remove("f")
    }

    @Test func pruneExpiresARestoredSessionsSubagentWithoutChiming() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var moves = 0
        store.onTransition = { _, _ in moves += 1 }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "r", ts: 1, pid: 4244, extra: ["prompt": "go"]), replay: true)
        store.ingest(agentEnvelope("SubagentStart", session: "r", ts: 2, pid: 4244, extra: started("a1")), replay: true)
        store.ingest(agentEnvelope("Stop", session: "r", ts: 3, pid: 4244, extra: stop([task("a1")])), replay: true)
        #expect(store.sessions["r"]?.phase == .working)
        store.prune(now: t0.addingTimeInterval(AgentSession.subagentExpiry + 60), alive: { _ in true },
                    descendants: { _ in [] })
        #expect(store.sessions["r"]?.runningSubagentCount == 0)
        #expect(store.sessions["r"]?.phase == .yourTurn)
        #expect(moves == 0)
        store.remove("r")
    }

    @Test func sessionEndRemovesTheSessionAndItsSubagents() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SubagentStart", session: "e", ts: 1, extra: started("a1")))
        #expect(store.runningSubagentTotal == 1)
        store.ingest(agentEnvelope("SessionEnd", session: "e", ts: 2))
        #expect(store.sessions["e"] == nil)
        #expect(store.runningSubagentTotal == 0)
    }

    // MARK: Counts

    @Test func countFollowsStartsAndStops() {
        var s = session()
        #expect(s.runningSubagentCount == 0)
        s.apply("SubagentStart", started("a1"), at: at(1))
        s.apply("SubagentStart", started("a2"), at: at(2))
        s.apply("SubagentStart", started("a2"), at: at(3))  // duplicate
        #expect(s.runningSubagentCount == 2)
        s.apply("SubagentStop", started("a1"), at: at(4))
        #expect(s.runningSubagentCount == 1)
        s.apply("SubagentStop", started("ghost"), at: at(5))
        #expect(s.runningSubagentCount == 1)
    }

    @Test func storeTotalSumsLiveSessionsOnly() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        #expect(store.runningSubagentTotal == 0)
        store.ingest(agentEnvelope("SubagentStart", session: "t1", ts: 1, extra: started("a1")))
        store.ingest(agentEnvelope("SubagentStart", session: "t1", ts: 2, extra: started("a2")))
        store.ingest(agentEnvelope("SubagentStart", session: "t2", ts: 1, extra: started("b1")))
        store.ingest(agentEnvelope("SessionStart", session: "t3", ts: 1))
        #expect(store.runningSubagentTotal == 3)
        store.ingest(agentEnvelope("SubagentStop", session: "t1", ts: 3, extra: started("a1")))
        #expect(store.runningSubagentTotal == 2)
        store.remove("t2")
        #expect(store.runningSubagentTotal == 1)
        store.remove("t1")
        store.remove("t3")
        #expect(store.runningSubagentTotal == 0)
    }

    @Test func listIsNewestFirst() {
        var s = session()
        s.apply("SubagentStart", started("old"), at: at(1))
        s.apply("SubagentStart", started("mid"), at: at(2))
        s.apply("PreToolUse", inside("late"), at: at(3))  // created from a tool event
        #expect(s.subagents.map(\.id) == ["late", "mid", "old"])
        s.apply("PreToolUse", inside("old"), at: at(4))  // activity does not reorder
        #expect(s.subagents.map(\.id) == ["late", "mid", "old"])
    }

    @Test func snapshotKeepsNewestFirstUsingKnownStartTimes() {
        var s = session()
        s.apply("SubagentStart", started("old"), at: at(1))
        s.apply("SubagentStart", started("mid"), at: at(2))
        // Snapshot lists oldest first and adds one the hooks never announced.
        s.apply("Stop", stop([task("old"), task("mid"), task("new")]), at: at(9))
        #expect(s.subagents.map(\.id) == ["new", "mid", "old"])
    }

    // MARK: Activity text

    @Test func activityTextSaysHowManyAgentsAreWorking() {
        var s = stopped(with: ["a1"])
        #expect(s.subagentActivity == "1 agent working")
        s.apply("SubagentStart", started("a2"), at: at(20))
        #expect(s.subagentActivity == "2 agents working")
        s.apply("SubagentStop", started("a1"), at: at(21))
        s.apply("SubagentStop", started("a2"), at: at(22))
        #expect(s.subagentActivity == nil)
    }

    @Test func activityTextStaysOutOfTheWayOfARealMainToolOrAMainThatIsWorking() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("SubagentStart", started("a1"))])
        #expect(s.subagentActivity == nil)  // the main agent is the reason it is working
        s.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x/main.swift"]], at: at(5))
        #expect(s.subagentActivity == nil)
        #expect(s.tool == ToolActivity(name: "Read", summary: "main.swift"))
        s.apply("Stop", stop([task("a1")]), at: at(6))
        #expect(s.tool == nil)
        #expect(s.subagentActivity == "1 agent working")
    }

    @Test func activityTextIsNilOutsideWorking() {
        var s = stopped(with: ["a1"])
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "ls"]], at: at(20))
        #expect(s.phase == .attention)
        #expect(s.subagentActivity == nil)
        s.apply("StopFailure", ["error": "x"], at: at(21))
        #expect(s.subagentActivity == nil)
    }

    @Test func waitingOnForegroundAgents() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        let call: (String) -> [String: Any] = {
            ["tool_name": "Agent", "tool_use_id": $0, "tool_input": ["subagent_type": "Explore", "description": "x"]]
        }
        s.apply("PreToolUse", call("u1"), at: at(2))
        s.apply("PreToolUse", call("u2"), at: at(3))
        s.apply("SubagentStart", started("a1"), at: at(4))
        s.apply("SubagentStart", started("a2"), at: at(5))
        #expect(s.subagentActivity == "Waiting on 2 agents")
        s.apply("SubagentStop", started("a1"), at: at(6))
        s.apply("PostToolUse", call("u1"), at: at(7))
        #expect(s.subagentActivity == "Waiting on 1 agent")  // u2 is still in flight
        s.apply("SubagentStop", started("a2"), at: at(8))
        s.apply("PostToolUse", call("u2"), at: at(9))
        #expect(s.subagentActivity == nil)
        #expect(s.phase == .working)
    }

    @Test func aBackgroundAgentCallIsNotWaitedOn() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Agent", "tool_use_id": "u1",
                               "tool_input": ["subagent_type": "Explore", "run_in_background": true]], at: at(2))
        s.apply("SubagentStart", started("a1"), at: at(3))
        #expect(s.awaitedAgentCalls.isEmpty)
        #expect(s.subagentActivity == nil)
        s.apply("Stop", stop([task("a1")]), at: at(4))
        #expect(s.subagentActivity == "1 agent working")
    }

    @Test func stopClearsAnUnfinishedForegroundCall() {
        var s = session()
        s.apply("PreToolUse", ["tool_name": "Task", "tool_use_id": "u1", "tool_input": ["subagent_type": "Plan"]],
                at: at(1))
        #expect(s.awaitedAgentCalls == ["u1"])
        s.apply("Stop", stop([]), at: at(2))
        #expect(s.awaitedAgentCalls.isEmpty)
    }
}

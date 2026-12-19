import Foundation
import Testing
@testable import Bellhop

/// A Codex worker thread's events carry the session's id with the worker's own rollout. The session's
/// turn is the main thread's: a worker never sets the phase, and a stopped main thread is still
/// working while a worker is live.
private let main = codexMainThread
private let worker = codexWorkerThread
private let other = codexOtherWorker

private func stop(_ thread: String) -> [String: Any] { ["transcript_path": thread] }

private func working() -> AgentSession {
    var s = codexSession()
    s.apply("UserPromptSubmit", ["transcript_path": main, "prompt": "go"], at: at(1))
    return s
}

@Suite struct CodexWorkerThreadTests {
    init() { _ = TestEnv.support }

    @Test func aMainStopWithALiveWorkerStaysWorkingAndWaits() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("Stop", stop(main), at: at(3))
        #expect(s.phase == .working)
        #expect(s.subagentActivity == "Waiting on 1 agent")
        #expect(RowText.activity(s).verb == "Waiting on 1 agent")
    }

    @Test func theCountFollowsLiveWorkers() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("PreToolUse", codexTool("ls", id: "w2", thread: other), at: at(2))
        s.apply("Stop", stop(main), at: at(3))
        #expect(s.subagentActivity == "Waiting on 2 agents")
        s.apply("Stop", stop(worker), at: at(4))
        #expect(s.phase == .working)
        #expect(s.subagentActivity == "Waiting on 1 agent")
        s.apply("Stop", stop(other), at: at(5))
        #expect(s.phase == .yourTurn)
        #expect(s.subagentActivity == nil)
    }

    @Test func aWorkersStopNeverSetsThePhase() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("Stop", ["transcript_path": worker, "last_assistant_message": "worker done"], at: at(3))
        #expect(s.phase == .working)
        #expect(s.lastMessage == nil)
        #expect(s.runningSubagentCount == 0)
    }

    @Test(arguments: ["StopFailure", "Interrupt"])
    func aWorkersFailureOrInterruptNeverSetsThePhase(_ event: String) {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply(event, stop(worker), at: at(3))
        #expect(s.phase == .working)
        #expect(s.runningSubagentCount == 0)
    }

    @Test func aWorkerThatAlreadyStoppedDoesNotHoldTheNextMainStop() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("Stop", stop(worker), at: at(3))
        s.apply("Stop", stop(main), at: at(4))
        #expect(s.phase == .yourTurn)
    }

    @Test func aMainRolloutNamedForAnotherThreadStillEndsTheTurn() {
        let resumed = "/h/.codex/sessions/2026/12/08/rollout-2026-12-08T09-00-00-01a24dd4-cccc-7e70-9908-b12799ef1a07.jsonl"
        var s = codexSession()
        s.apply("UserPromptSubmit", ["transcript_path": resumed, "prompt": "go"], at: at(1))
        s.apply("Stop", ["transcript_path": resumed, "last_assistant_message": "done."], at: at(2))
        #expect(s.phase == .yourTurn)
        #expect(s.lastMessage == "done.")
    }

    @Test func aStopFromAWorkerThatNeverRanAToolIsTakenForTheMainThread() {
        var s = working()
        s.apply("Stop", stop(worker), at: at(2))
        #expect(s.phase == .yourTurn)
    }

    @Test func aSilentWorkerStopsHoldingTheSessionAfterTheWindow() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("Stop", stop(main), at: at(3))
        let early = s.expireSubagents(now: at(2 + AgentSession.codexWorkerWindow - 1))
        #expect(!early)
        #expect(s.phase == .working)
        let late = s.expireSubagents(now: at(2 + AgentSession.codexWorkerWindow + 1))
        #expect(late)
        #expect(s.phase == .yourTurn)
    }

    @Test func theStoresHousekeepingEndsAWorkerHold() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        func send(_ name: String, _ ts: Double, _ extra: [String: Any]) {
            store.ingest(agentEnvelope(name, session: codexSessionID, agent: "codex", ts: ts, extra: extra))
        }
        send("UserPromptSubmit", 1, ["transcript_path": main, "prompt": "go"])
        send("PreToolUse", 2, codexTool("ls", id: "w1", thread: worker))
        send("Stop", 3, stop(main))
        #expect(store.sessions[codexSessionID]?.phase == .working)
        store.prune(now: at(2 + AgentSession.codexWorkerWindow + 1), alive: { _ in true }, descendants: { _ in [] })
        #expect(store.sessions[codexSessionID]?.phase == .yourTurn)
    }

    @Test func aMainPermissionStillWinsOverWorkers() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("PreToolUse", codexTool("make", id: "m1"), at: at(3))
        s.apply("PermissionRequest", codexRequest("make"), at: at(4))
        #expect(s.phase == .attention)
        s.apply("Stop", stop(worker), at: at(5))
        #expect(s.phase == .attention)
    }

    @Test func aWorkersStartAndPromptDoNotResetOrRewriteTheSession() {
        var s = working()
        s.apply("PreToolUse", codexTool("ls", id: "m1"), at: at(2))
        s.apply("SessionStart", ["transcript_path": worker, "source": "startup"], at: at(3))
        s.apply("UserPromptSubmit", ["transcript_path": worker, "prompt": "worker task"], at: at(4))
        #expect(s.lastPrompt == "go")
        #expect(s.tool?.name == "Bash")
        #expect(s.phase == .working)
        #expect(s.runningSubagentCount == 1)
    }

    @Test func aMainPathOfAnyOtherShapeIsStillTheMainThread() {
        var s = codexSession()
        s.apply("UserPromptSubmit", ["transcript_path": "/x/rollout.jsonl", "prompt": "go"], at: at(1))
        s.apply("Stop", ["transcript_path": "/x/rollout.jsonl"], at: at(2))
        #expect(s.phase == .yourTurn)
        var noPath = codexSession()
        noPath.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        noPath.apply("Stop", [:], at: at(2))
        #expect(noPath.phase == .yourTurn)
    }

    @Test func claudeIsUnchanged() {
        var s = AgentSession(id: codexSessionID, at: t0)
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        s.apply("PreToolUse", codexTool("ls", id: "w1", thread: worker), at: at(2))
        s.apply("Stop", stop(worker), at: at(3))
        #expect(s.phase == .yourTurn)
        #expect(s.runningSubagentCount == 0)
    }
}

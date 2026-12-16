import Foundation
import Testing
@testable import Bellhop

/// Codex sends no "approved" event, and the approved call's PostToolUse can be minutes away (or never
/// come, for a background terminal). A thread is blocked while its own prompt is up, so a call that
/// starts later on the same thread proves the prompt was answered. Codex worker threads report the
/// parent's `session_id`, no `agent_id`, and their own rollout (a different UUID at the end of the name).
let codexSessionID = "01a24dd4-95c5-7e70-9908-b12799ef1a04"
let codexMainThread = "/h/.codex/sessions/2026/12/08/rollout-2026-12-08T10-00-00-\(codexSessionID).jsonl"
let codexWorkerThread = "/h/.codex/sessions/2026/12/08/rollout-2026-12-08T10-00-05-01a24dd4-aaaa-7e70-9908-b12799ef1a05.jsonl"
let codexOtherWorker = "/h/.codex/sessions/2026/12/08/rollout-2026-12-08T10-00-06-01a24dd4-bbbb-7e70-9908-b12799ef1a06.jsonl"
private let mainThread = codexMainThread
private let workerThread = codexWorkerThread
private let otherWorker = codexOtherWorker

func codexTool(_ command: String, name: String = "Bash", id: String,
               thread: String? = codexMainThread) -> [String: Any] {
    var event: [String: Any] = ["tool_name": name, "tool_input": ["command": command], "tool_use_id": id]
    event["transcript_path"] = thread
    return event
}

func codexRequest(_ command: String, thread: String? = codexMainThread) -> [String: Any] {
    var event: [String: Any] = ["tool_name": "Bash",
                                "tool_input": ["command": command, "description": "Run \(command)"]]
    event["transcript_path"] = thread
    return event
}

func codexSession() -> AgentSession {
    var s = AgentSession(id: codexSessionID, at: t0)
    s.agent = CodexHistory.agent
    return s
}

private func tool(_ command: String, name: String = "Bash", id: String, thread: String? = mainThread) -> [String: Any] {
    codexTool(command, name: name, id: id, thread: thread)
}

private func request(_ command: String, thread: String? = mainThread) -> [String: Any] {
    codexRequest(command, thread: thread)
}

private let verify = "/usr/bin/python3 /private/tmp/x/verify.py full-final"

@Suite struct CodexStalePermissionTests {
    init() { _ = TestEnv.support }

    @Test func aLaterToolOnTheSameThreadAnswersTheRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)

        s.apply("PreToolUse", tool("", name: "collaborationwait_agent", id: "c2"), at: at(3))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
        #expect(s.tool?.name == "collaborationwait_agent")
    }

    /// The owner's case: an approved command keeps running in the background while the thread goes on.
    @Test func anApprovedLongCommandDoesNotKeepTheRequestWhileOtherCommandsRun() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "x"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        #expect(s.phase == .attention)

        for (i, command) in ["ls", "git status", "swift build"].enumerated() {
            s.apply("PreToolUse", tool(command, id: "y\(i)"), at: at(10 + Double(i) * 10))
            #expect(s.attention == nil)
            #expect(s.phase == .working)
            #expect(s.tool?.summary == command)
            s.apply("PostToolUse", tool(command, id: "y\(i)"), at: at(15 + Double(i) * 10))
            #expect(s.attention == nil)
        }
        s.apply("PostToolUse", tool(verify, id: "x"), at: at(300))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
    }

    @Test func aParallelCallsCompletionDoesNotAnswerTheRequestButTheNextStartDoes() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make a", id: "a"), at: at(1))
        s.apply("PreToolUse", tool("make b", id: "b"), at: at(2))
        s.apply("PermissionRequest", request("make a"), at: at(3))
        s.apply("PostToolUse", tool("make b", id: "b"), at: at(4))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "make a")

        s.apply("PreToolUse", tool("ls", id: "c"), at: at(5))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
    }

    @Test func aDeniedCommandRunAgainReplacesItsRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool("rm -rf build", id: "x1"), at: at(1))
        s.apply("PermissionRequest", request("rm -rf build"), at: at(2))
        s.apply("PreToolUse", tool("rm -rf build", id: "x2"), at: at(3))
        #expect(s.attention == nil)
        s.apply("PermissionRequest", request("rm -rf build"), at: at(4))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "rm -rf build")
        // The denied call never completes, so the new request stays until the turn ends.
        s.apply("Stop", ["transcript_path": mainThread], at: at(5))
        #expect(s.attention == nil)
    }

    @Test func theRequestsOwnToolStartingDoesNotAnswerIt() {
        var s = codexSession()
        s.apply("PermissionRequest", request(verify), at: at(1))
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(2))
        #expect(s.phase == .attention)
        s.apply("PostToolUse", tool(verify, id: "c1"), at: at(3))
        #expect(s.attention == nil)
    }

    @Test func theRequestsOwnCompletionAnswersIt() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PostToolUse", tool(verify, id: "c1"), at: at(3))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
    }

    @Test(arguments: ["UserPromptSubmit", "Stop"])
    func aTurnBoundaryOnTheSameThreadAnswersIt(_ event: String) {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply(event, ["transcript_path": mainThread], at: at(3))
        #expect(s.attention == nil)
    }

    @Test func aSubagentThreadsEventLeavesTheMainRequestPending() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PreToolUse", tool("ls", id: "w1", thread: workerThread), at: at(3))
        s.apply("PostToolUse", tool("ls", id: "w1", thread: workerThread), at: at(4))
        s.apply("UserPromptSubmit", ["transcript_path": workerThread, "prompt": "task"], at: at(4.5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)

        s.apply("Stop", ["transcript_path": workerThread], at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)
    }

    @Test func aWorkersRequestSurvivesTheMainThreadMovingOn() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(2))
        s.apply("PreToolUse", tool("ls", id: "m1"), at: at(3))
        s.apply("UserPromptSubmit", ["transcript_path": mainThread], at: at(4))
        s.apply("Stop", ["transcript_path": mainThread], at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "make")
    }

    @Test func aWorkersNextToolAnswersItsOwnRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(2))
        s.apply("PreToolUse", tool("ls", id: "w2", thread: workerThread), at: at(3))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
    }

    @Test func aWorkersStopAnswersOnlyItsOwnRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "m1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(3))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(4))
        s.apply("Stop", ["transcript_path": workerThread], at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)

        // The main request still clears on its own completion afterwards.
        s.apply("PostToolUse", tool(verify, id: "m1"), at: at(6))
        #expect(s.attention == nil)
    }

    @Test func twoWorkersKeepIndependentRequests() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make a", id: "a", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make a", thread: workerThread), at: at(2))
        s.apply("PreToolUse", tool("make b", id: "b", thread: otherWorker), at: at(3))
        s.apply("PermissionRequest", request("make b", thread: otherWorker), at: at(4))

        s.apply("PreToolUse", tool("ls", id: "c", thread: otherWorker), at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "make a")
    }

    @Test func anEventWithoutAThreadNeverAnswersTheRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PreToolUse", tool("ls", id: "c2", thread: nil), at: at(3))
        s.apply("PostToolUse", tool("ls", id: "c2", thread: nil), at: at(4))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)
    }

    @Test func aRequestWithoutAThreadIsNotAnsweredByAThreadsToolEither() {
        var s = codexSession()
        s.apply("PermissionRequest", request(verify, thread: nil), at: at(1))
        s.apply("PreToolUse", tool("ls", id: "c2"), at: at(2))
        #expect(s.phase == .attention)
    }

    @Test func claudeKeepsItsRequestWhenAnotherToolStarts() {
        var s = AgentSession(id: codexSessionID, at: t0)
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PreToolUse", tool("ls", id: "c2"), at: at(3))
        s.apply("PostToolUse", tool("ls", id: "c2"), at: at(4))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)
        s.apply("PostToolUse", tool(verify, id: "c1"), at: at(5))
        #expect(s.attention == nil)
    }

    @Test func theStoreClearsAnAnsweredCodexRequestButNotAClaudeOne() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        func send(_ agent: String, _ name: String, _ ts: Double, _ extra: [String: Any]) {
            store.ingest(agentEnvelope(name, session: agent == "codex" ? codexSessionID : "claude", agent: agent,
                                       ts: ts, extra: extra))
        }
        for agent in ["codex", "claude"] {
            send(agent, "PreToolUse", 1, tool(verify, id: "c1"))
            send(agent, "PermissionRequest", 2, request(verify))
            send(agent, "PreToolUse", 3, tool("", name: "collaborationwait_agent", id: "c2"))
        }
        #expect(store.sessions[codexSessionID]?.phase == .working)
        #expect(store.sessions["claude"]?.phase == .attention)
    }

    @Test(arguments: ["Interrupt", "StopFailure"])
    func aMainInterruptOrFailureClearsEveryThreadsRequestButAMainStopOnlyItsOwn(_ event: String) {
        var s = codexSession()
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(2))
        s.apply("PreToolUse", tool(verify, id: "m1"), at: at(3))
        s.apply("PermissionRequest", request(verify), at: at(4))

        s.apply(event, ["transcript_path": mainThread], at: at(5))
        #expect(s.attention == nil)
        #expect(s.attentionFrom == nil)
    }

    @Test func aMainStopLeavesAWorkersRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(2))
        s.apply("Stop", ["transcript_path": mainThread], at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == workerThread)
    }

    @Test(arguments: ["Interrupt", "StopFailure"])
    func aWorkersInterruptOrFailureEndsOnlyThatWorkersRequest(_ event: String) {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "m1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(3))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(4))
        s.apply(event, ["transcript_path": workerThread], at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == verify)
        #expect(s.attentionFrom == nil)
    }

    @Test func aWorkerWithAnUnansweredRequestKeepsItUntilTheLongExpiry() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(2))
        let early = s.expireSubagents(now: at(2 + AgentSession.codexWorkerWindow + 600))
        #expect(!early)
        #expect(s.phase == .attention)

        let late = s.expireSubagents(now: at(2 + AgentSession.subagentExpiry + 1))
        #expect(late)
        #expect(s.attention == nil)
    }

    @Test func aLateRequestFromAStoppedWorkerCannotResurrect() {
        var s = codexSession()
        s.apply("PreToolUse", tool("make", id: "w1", thread: workerThread), at: at(1))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(2))
        s.apply("Stop", ["transcript_path": workerThread], at: at(5))
        s.apply("PermissionRequest", request("make", thread: workerThread), at: at(4))
        #expect(s.attention == nil)
    }

    @Test func outOfOrderDeliveryStillAnswersAndStillGuards() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        func send(_ name: String, _ ts: Double, _ extra: [String: Any]) {
            store.ingest(agentEnvelope(name, session: codexSessionID, agent: "codex", ts: ts, extra: extra))
        }
        send("PreToolUse", 1, tool(verify, id: "m1"))
        send("PermissionRequest", 2, request(verify))
        send("PreToolUse", 6, tool("ls", id: "w1", thread: workerThread))
        #expect(store.sessions[codexSessionID]?.phase == .attention)

        // The main thread's next call was stamped before the worker's event but delivered after it.
        send("PreToolUse", 3, tool("ls", id: "m2"))
        #expect(store.sessions[codexSessionID]?.attention == nil)

        // A worker request stamped before that worker's Stop arrives late.
        send("PermissionRequest", 7, request("make", thread: workerThread))
        send("Stop", 9, ["transcript_path": workerThread])
        send("PermissionRequest", 8, request("make", thread: workerThread))
        #expect(store.sessions[codexSessionID]?.attention == nil)
    }
}

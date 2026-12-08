import Foundation
import Testing
@testable import Bellhop

/// Codex sends no "approved" event, and the approved call's PostToolUse can be minutes away (or never
/// come, for a background terminal). A thread is blocked while its own prompt is up, so a later tool
/// event from the same thread (its transcript path) proves the prompt was answered. Codex subagent
/// threads report the parent's `session_id`, no `agent_id`, and their own transcript path.
private let mainThread = "/h/.codex/sessions/rollout-main.jsonl"
private let workerThread = "/h/.codex/sessions/rollout-worker.jsonl"
private let otherWorker = "/h/.codex/sessions/rollout-other.jsonl"

private func tool(_ command: String, name: String = "Bash", id: String,
                  thread: String? = mainThread) -> [String: Any] {
    var event: [String: Any] = ["tool_name": name, "tool_input": ["command": command], "tool_use_id": id]
    event["transcript_path"] = thread
    return event
}

private func request(_ command: String, thread: String? = mainThread) -> [String: Any] {
    var event: [String: Any] = ["tool_name": "Bash",
                                "tool_input": ["command": command, "description": "Run \(command)"]]
    event["transcript_path"] = thread
    return event
}

private func codexSession(_ id: String = "codex-stale") -> AgentSession {
    var s = session(id)
    s.agent = CodexHistory.agent
    return s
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

    @Test func aLaterCompletionOfAnotherCallOnTheSameThreadAnswersTheRequest() {
        var s = codexSession()
        s.apply("PreToolUse", tool(verify, id: "c1"), at: at(1))
        s.apply("PermissionRequest", request(verify), at: at(2))
        s.apply("PostToolUse", tool("ls", id: "c2"), at: at(3))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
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
        var s = session("claude-parallel")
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
        let store = SessionStore()
        func send(_ agent: String, _ name: String, _ ts: Double, _ extra: [String: Any]) {
            store.ingest(agentEnvelope(name, session: agent, agent: agent, ts: ts, extra: extra))
        }
        for agent in ["codex", "claude"] {
            send(agent, "PreToolUse", 1, tool(verify, id: "c1"))
            send(agent, "PermissionRequest", 2, request(verify))
            send(agent, "PreToolUse", 3, tool("", name: "collaborationwait_agent", id: "c2"))
        }
        #expect(store.sessions["codex"]?.phase == .working)
        #expect(store.sessions["claude"]?.phase == .attention)
    }
}

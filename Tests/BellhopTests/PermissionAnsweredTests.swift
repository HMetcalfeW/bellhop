import Foundation
import Testing
@testable import Bellhop

/// The two harnesses' hook shapes for a Bash call. Claude's PermissionRequest carries no
/// `tool_use_id` and `{command}`; Codex's carries no `tool_use_id` and `{command, description}`.
enum AnsweredHarness: String, CaseIterable {
    case claude, codex

    func start(_ command: String, id: String, agent: String? = nil) -> [String: Any] {
        var event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command], "tool_use_id": id]
        mark(&event, agent: agent)
        return event
    }

    func request(_ command: String, agent: String? = nil) -> [String: Any] {
        var input: [String: Any] = ["command": command]
        if self == .codex { input["description"] = "Run \(command) to check the result" }
        var event: [String: Any] = ["tool_name": "Bash", "tool_input": input]
        mark(&event, agent: agent)
        return event
    }

    private func mark(_ event: inout [String: Any], agent: String?) {
        guard let agent else { return }
        event["agent_id"] = agent
        event["agent_type"] = self == .codex ? "worker" : "general-purpose"
    }
}

@Suite struct PermissionAnsweredTests {
    init() { _ = TestEnv.support }

    private let id = "s1"

    private func makeStore() -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.clock = { at(1000) }
        return store
    }

    private func send(_ store: SessionStore, _ harness: AnsweredHarness, _ name: String, _ ts: Double,
                      _ fields: [String: Any] = [:]) {
        var e = envelope(name, session: id, ts: ts, extra: fields)
        e["agent"] = harness.rawValue
        store.ingest(e)
    }

    /// A Bash call that has started and is waiting on a permission.
    private func askBash(_ store: SessionStore, _ harness: AnsweredHarness, _ command: String = "swift build",
                         callID: String = "c1", agent: String? = nil, from ts: Double = 1) {
        send(store, harness, "PreToolUse", ts, harness.start(command, id: callID, agent: agent))
        send(store, harness, "PermissionRequest", ts + 1, harness.request(command, agent: agent))
    }

    // MARK: The drop

    @Test(arguments: AnsweredHarness.allCases)
    func aWaitingRowReturnsToWorking(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        #expect(store.sessions[id]?.phase == .attention)

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id]?.phase == .working)
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func withTwoPendingOneRemainsAndTheRowStillAsks(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PreToolUse", 1, harness.start("make a", id: "a"))
        send(store, harness, "PreToolUse", 2, harness.start("make b", id: "b"))
        send(store, harness, "PermissionRequest", 3, harness.request("make a"))
        send(store, harness, "PermissionRequest", 4, harness.request("make b"))
        #expect(store.sessions[id]?.attention?.detail == "make b")

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id]?.phase == .attention)
        #expect(store.sessions[id]?.attention?.detail == "make b")

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id]?.phase == .working)
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func theOldestPendingRequestIsTheOneDropped(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PreToolUse", 1, harness.start("make a", id: "a"))
        send(store, harness, "PermissionRequest", 2, harness.request("make a"))
        send(store, harness, "PreToolUse", 3, harness.start("make b", id: "b"))
        send(store, harness, "PermissionRequest", 4, harness.request("make b"))

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        // The newest request is the one that is left, and its own completion clears it.
        send(store, harness, "PostToolUse", 5, harness.start("make b", id: "b"))
        #expect(store.sessions[id]?.phase == .working)
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func aSubagentsRequestIsDroppedForThatSubagentOnly(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness, agent: "w1")
        #expect(store.sessions[id]?.attentionFrom == "w1")
        let before = store.sessions[id]

        store.permissionAnswered(sessionID: id, agentID: "w2", tool: "Bash")
        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id] == before)

        store.permissionAnswered(sessionID: id, agentID: "w1", tool: "Bash")
        #expect(store.sessions[id]?.attention == nil)
        #expect(store.sessions[id]?.attentionFrom == nil)
        #expect(store.sessions[id]?.phase == .working)
    }

    // MARK: What it leaves alone

    @Test(arguments: AnsweredHarness.allCases)
    func anotherToolsNameChangesNothing(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        let before = store.sessions[id]

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Edit")
        store.permissionAnswered(sessionID: id, agentID: nil, tool: "bash")
        store.permissionAnswered(sessionID: id, agentID: nil, tool: "")
        #expect(store.sessions[id] == before)
        #expect(store.sessions[id]?.phase == .attention)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func anUnknownSessionChangesNothing(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        let before = store.sessions

        store.permissionAnswered(sessionID: "other", agentID: nil, tool: "Bash")
        #expect(store.sessions == before)
    }

    @Test(arguments: AnsweredHarness.allCases, ["AskUserQuestion", "ExitPlanMode"])
    func aQuestionOrAPlanIsNeverDropped(_ harness: AnsweredHarness, _ tool: String) {
        let store = makeStore()
        let input: [String: Any] = tool == "ExitPlanMode"
            ? ["plan": "# Plan\nDo the thing"] : (askQuestion["tool_input"] as? [String: Any] ?? [:])
        send(store, harness, "PreToolUse", 1, ["tool_name": tool, "tool_input": input, "tool_use_id": "q1"])
        let kind = store.sessions[id]?.attention?.kind
        #expect(kind == .question || kind == .plan)
        let before = store.sessions[id]

        store.permissionAnswered(sessionID: id, agentID: nil, tool: tool)
        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id] == before)
        #expect(store.sessions[id]?.phase == .attention)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func aQuestionBesideAPermissionSurvivesTheDrop(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PreToolUse", 1, askQuestion.merging(["tool_use_id": "q1"]) { $1 })
        askBash(store, harness, from: 2)

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id]?.phase == .attention)
        #expect(store.sessions[id]?.attention?.kind == .question)
    }

    // MARK: What follows

    @Test(arguments: AnsweredHarness.allCases)
    func theRealCompletionAfterTheDropChangesNothingFurther(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        let phase = store.sessions[id]?.phase

        send(store, harness, "PostToolUse", 3, harness.start("swift build", id: "c1"))
        #expect(store.sessions[id]?.phase == phase)
        #expect(store.sessions[id]?.phase == .working)
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test func aLaterPermissionPromptNotificationRaisesTheRowAgain() {
        let store = makeStore()
        askBash(store, .claude)
        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id]?.phase == .working)

        send(store, .claude, "Notification", 10,
             ["notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
        #expect(store.sessions[id]?.phase == .attention)
        #expect(store.sessions[id]?.attention?.kind == .permission)
    }

    @Test func aPermissionRaisedByANotificationIsDroppedForAnyToolName() {
        let store = makeStore()
        send(store, .claude, "UserPromptSubmit", 1)
        send(store, .claude, "Notification", 2,
             ["notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
        #expect(store.sessions[id]?.phase == .attention)

        store.permissionAnswered(sessionID: id, agentID: nil, tool: "Bash")
        #expect(store.sessions[id]?.phase == .working)
        #expect(store.sessions[id]?.attention == nil)
    }
}

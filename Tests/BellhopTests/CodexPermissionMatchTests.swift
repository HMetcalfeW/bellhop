import Foundation
import Testing
@testable import Bellhop

/// Codex 0.174 hook shapes (Bash): PreToolUse and PostToolUse carry `tool_use_id` and `{command}`;
/// PermissionRequest carries no `tool_use_id` and `{command, description}`.
private func tool(_ command: String, id: String, agent: String? = nil) -> [String: Any] {
    var event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command], "tool_use_id": id]
    event["agent_id"] = agent
    if agent != nil { event["agent_type"] = "worker" }
    return event
}

private func request(_ command: String, agent: String? = nil) -> [String: Any] {
    var event: [String: Any] = [
        "tool_name": "Bash",
        "tool_input": ["command": command, "description": "Run \(command) to check the result"],
    ]
    event["agent_id"] = agent
    if agent != nil { event["agent_type"] = "worker" }
    return event
}

@Suite struct CodexPermissionMatchTests {
    init() { _ = TestEnv.support }

    @Test func anAnsweredRootRequestClearsWhenItsToolFinishes() {
        var s = session("codex-root")
        s.apply("PreToolUse", tool("swift build", id: "c1"), at: at(1))
        s.apply("PermissionRequest", request("swift build"), at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "swift build")

        s.apply("PostToolUse", tool("swift build", id: "c1"), at: at(3))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }

    @Test func anAnsweredSubagentRequestClearsAndLeavesTheRootRight() {
        var s = session("codex-sub")
        s.apply("PreToolUse", tool("swift build", id: "c1", agent: "w1"), at: at(1))
        s.apply("PermissionRequest", request("swift build", agent: "w1"), at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "w1")

        s.apply("PostToolUse", tool("swift build", id: "c1", agent: "w1"), at: at(3))
        #expect(s.attention == nil)
        #expect(s.attentionFrom == nil)
        #expect(s.phase == .working)
    }

    @Test func aRootRequestIsNotClearedByASubagentsMatchingCompletion() {
        var s = session("codex-mixed")
        s.apply("PreToolUse", tool("make", id: "root"), at: at(1))
        s.apply("PermissionRequest", request("make"), at: at(2))
        s.apply("PreToolUse", tool("make", id: "sub", agent: "w1"), at: at(3))
        s.apply("PostToolUse", tool("make", id: "sub", agent: "w1"), at: at(4))
        #expect(s.phase == .attention)
        s.apply("PostToolUse", tool("make", id: "root"), at: at(5))
        #expect(s.attention == nil)
    }

    @Test(arguments: ["Stop", "UserPromptSubmit"])
    func aDeniedRequestWithNoCompletionStaysUntilTheTurnEnds(_ event: String) {
        var s = session("codex-denied")
        s.apply("PreToolUse", tool("rm -rf build", id: "c1"), at: at(1))
        s.apply("PermissionRequest", request("rm -rf build"), at: at(2))
        s.apply("PreToolUse", tool("ls", id: "c2"), at: at(3))
        s.apply("PostToolUse", tool("ls", id: "c2"), at: at(4))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "rm -rf build")

        s.apply(event, [:], at: at(5))
        #expect(s.attention == nil)
    }

    @Test func aRequestForADifferentCommandNeverLinksToTheStartedTool() {
        var s = session("codex-other")
        s.apply("PreToolUse", tool("ls", id: "c1"), at: at(1))
        s.apply("PermissionRequest", request("rm -rf build"), at: at(2))
        s.apply("PostToolUse", tool("ls", id: "c1"), at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "rm -rf build")
    }

    @Test(arguments: [false, true])
    func parallelRequestsForDifferentCommandsClearOnlyOnTheirOwnCompletion(newestFirst: Bool) {
        var s = session("codex-parallel")
        s.apply("PreToolUse", tool("make a", id: "a"), at: at(1))
        s.apply("PreToolUse", tool("make b", id: "b"), at: at(2))
        s.apply("PermissionRequest", request("make a"), at: at(3))
        s.apply("PermissionRequest", request("make b"), at: at(4))

        s.apply("PostToolUse", tool(newestFirst ? "make b" : "make a", id: newestFirst ? "b" : "a"), at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == (newestFirst ? "make a" : "make b"))
        s.apply("PostToolUse", tool(newestFirst ? "make a" : "make b", id: newestFirst ? "a" : "b"), at: at(6))
        #expect(s.attention == nil)
    }

    @Test func theSameCommandTwiceKeepsOneRequestPerStartedTool() {
        var s = session("codex-twice")
        s.apply("PreToolUse", tool("make", id: "a"), at: at(1))
        s.apply("PreToolUse", tool("make", id: "b"), at: at(2))
        s.apply("PermissionRequest", request("make"), at: at(3))
        s.apply("PermissionRequest", request("make"), at: at(4))
        // A repeated delivery of the same request adds nothing: two starts allow two requests.
        s.apply("PermissionRequest", request("make"), at: at(4))

        s.apply("PostToolUse", tool("make", id: "b"), at: at(5))
        #expect(s.phase == .attention)
        s.apply("PostToolUse", tool("make", id: "a"), at: at(6))
        #expect(s.attention == nil)
    }

    @Test func aRequestThatArrivesBeforeItsToolStartsClearsAtItsCompletion() {
        var s = session("codex-early")
        s.apply("PermissionRequest", request("swift build"), at: at(1))
        #expect(s.phase == .attention)
        s.apply("PreToolUse", tool("swift build", id: "c1"), at: at(2))
        #expect(s.phase == .attention)

        s.apply("PostToolUse", tool("swift build", id: "c1"), at: at(3))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }

    /// Claude's tool events carry `description` too (Bash, Agent), and its request repeats it, so the
    /// whole input still tells two calls that differ only by description apart.
    @Test(arguments: [false, true])
    func claudeCallsThatDifferOnlyByDescriptionKeepIndependentRequests(newestFirst: Bool) {
        func call(_ description: String, id: String? = nil) -> [String: Any] {
            var event: [String: Any] = ["tool_name": "Agent",
                                        "tool_input": ["prompt": "check the build", "description": description]]
            event["tool_use_id"] = id
            return event
        }
        var s = session("claude-descriptions")
        s.apply("PreToolUse", call("first", id: "a"), at: at(1))
        s.apply("PreToolUse", call("second", id: "b"), at: at(2))
        s.apply("PermissionRequest", call("first"), at: at(3))
        s.apply("PermissionRequest", call("second"), at: at(4))

        s.apply("PostToolUse", call(newestFirst ? "second" : "first", id: newestFirst ? "b" : "a"), at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == (newestFirst ? "first" : "second"))
        s.apply("PostToolUse", call(newestFirst ? "first" : "second", id: newestFirst ? "a" : "b"), at: at(6))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }
}

import Foundation
import Testing
@testable import Bellhop

private func agentCall(_ type: String, _ desc: String? = nil) -> [String: Any] {
    var input: [String: Any] = ["subagent_type": type, "prompt": "do it"]
    if let desc { input["description"] = desc }
    return ["tool_name": "Agent", "tool_input": input]
}

private func start(_ id: String, _ type: String) -> [String: Any] {
    ["agent_id": id, "agent_type": type]
}

private func inside(_ id: String, _ type: String = "Explore", tool: String = "Grep",
                    input: [String: Any] = ["pattern": "foo"]) -> [String: Any] {
    ["agent_id": id, "agent_type": type, "tool_name": tool, "tool_input": input]
}

private func bash(_ command: String, background: Bool?, id: String = "toolu_1") -> [String: Any] {
    var input: [String: Any] = ["command": command]
    if let background { input["run_in_background"] = background }
    return ["tool_name": "Bash", "tool_input": input, "tool_use_id": id]
}

@Suite struct SubagentTests {
    @Test func startStopPair() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(2))
        #expect(s.subagents == [Subagent(id: "a1", type: "Explore")])
        #expect(s.phase == .working)
        s.apply("SubagentStop", start("a1", "Explore"), at: at(3))
        #expect(s.subagents.isEmpty)
        #expect(s.phase == .working)
    }

    @Test func startIsIdempotentAndStopOfUnknownIsHarmless() {
        var s = session()
        s.apply("SubagentStart", start("a1", "Explore"), at: at(1))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(2))
        #expect(s.subagents.count == 1)
        s.apply("SubagentStop", start("ghost", "Explore"), at: at(3))
        #expect(s.subagents.count == 1)
    }

    @Test func startWithoutAgentIdIsIgnored() {
        var s = session()
        s.apply("SubagentStart", ["agent_type": "Explore"], at: at(1))
        s.apply("SubagentStart", ["agent_id": "", "agent_type": "Explore"], at: at(2))
        #expect(s.subagents.isEmpty)
        s.apply("SubagentStart", start("a1", "Explore"), at: at(3))
        s.apply("SubagentStop", ["agent_type": "Explore"], at: at(4))
        #expect(s.subagents.count == 1)
    }

    @Test func descriptionComesFromThePendingAgentCall() {
        var s = session()
        s.apply("PreToolUse", agentCall("Explore", "Find the parser"), at: at(1))
        s.apply("PreToolUse", agentCall("Plan", "Draft the plan"), at: at(2))
        #expect(s.pendingSubagents.count == 2)
        s.apply("SubagentStart", start("b", "Plan"), at: at(3))  // matches by type, not by order
        s.apply("SubagentStart", start("a", "Explore"), at: at(4))
        #expect(s.subagents.first { $0.id == "a" }?.description == "Find the parser")
        #expect(s.subagents.first { $0.id == "b" }?.description == "Draft the plan")
        #expect(s.pendingSubagents.isEmpty)
        // No pending call left: no description, and nothing invented.
        s.apply("SubagentStart", start("c", "Explore"), at: at(5))
        #expect(s.subagents.first { $0.id == "c" }?.description == nil)
    }

    @Test func taskToolCountsAsAnAgentCallAndPendingIsCapped() {
        var s = session()
        for i in 0..<12 {
            s.apply("PreToolUse", ["tool_name": "Task", "tool_input": ["subagent_type": "T", "description": "d\(i)"]],
                    at: at(Double(i + 1)))
        }
        #expect(s.pendingSubagents.count == AgentSession.pendingCap)
        #expect(s.pendingSubagents.first?.description == "d4")
    }

    @Test func agentCallInsideASubagentIsNotQueued() {
        var s = session()
        var ev = agentCall("Explore", "nested")
        ev["agent_id"] = "a1"
        s.apply("PreToolUse", ev, at: at(1))
        #expect(s.pendingSubagents.isEmpty)
    }

    @Test func subagentToolDoesNotTouchTheSessionTool() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x/main.swift"]], at: at(2))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(3))
        s.apply("PreToolUse", inside("a1"), at: at(4))
        #expect(s.tool == ToolActivity(name: "Read", summary: "main.swift"))
        #expect(s.subagents.first?.tool == ToolActivity(name: "Grep", summary: "“foo”"))
        s.apply("PostToolUse", inside("a1", tool: "Grep"), at: at(5))
        #expect(s.tool == ToolActivity(name: "Read", summary: "main.swift"))
        #expect(s.phase == .working)
    }

    @Test func subagentEventsHoldWorkingButNeverRaiseYourTurn() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("Stop", [:])])
        #expect(s.phase == .yourTurn)
        s.apply("PreToolUse", inside("a1"), at: at(10))
        s.apply("PostToolUseFailure", inside("a1"), at: at(11))
        #expect(s.phase == .working)  // a running subagent keeps the session working
        #expect(s.basePhase == .yourTurn)
        #expect(s.attention == nil)
    }

    @Test func toolEventFromAnUnseenSubagentCreatesIt() {
        var s = session()
        s.apply("PreToolUse", inside("late", "Plan"), at: at(1))
        #expect(s.subagents.map(\.id) == ["late"])
        #expect(s.subagents.first?.type == "Plan")
        #expect(s.tool == nil)
    }

    @Test func subagentPreToolUseDoesNotClearMainThreadAttention() {
        var s = session()
        s.apply("PreToolUse", askQuestion, at: at(1))
        #expect(s.phase == .attention)
        s.apply("PreToolUse", inside("a1"), at: at(2))
        s.apply("PostToolUse", inside("a1"), at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .question)
    }

    @Test func subagentPermissionIsClearedOnlyByThatSubagent() {
        var s = session()
        var perm = inside("a1", tool: "Bash", input: ["command": "rm -rf build"])
        s.apply("PermissionRequest", perm, at: at(1))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "a1")
        #expect(s.attention?.title == "Allow Bash?")

        s.apply("PostToolUse", inside("a2"), at: at(2))  // another subagent
        s.apply("PreToolUse", inside("a2"), at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "a1")

        perm["tool_name"] = "Bash"
        s.apply("PostToolUse", perm, at: at(4))  // the one that asked
        #expect(s.attention == nil)
        #expect(s.attentionFrom == nil)
        #expect(s.phase == .working)
    }

    @Test func mainThreadStopClearsAForegroundSubagentsAttention() {
        var s = session()
        s.apply("PreToolUse", agentCall("Explore", "foreground"), at: at(0))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(0))
        s.apply("PermissionRequest", inside("a1", tool: "Bash", input: ["command": "ls"]), at: at(1))
        s.apply("Stop", [:], at: at(2))
        #expect(s.attention == nil)
        #expect(s.attentionFrom == nil)
    }

    @Test func blockingToolInsideASubagentRaisesAttentionFromIt() {
        var s = session()
        var q = askQuestion
        q["agent_id"] = "a1"
        s.apply("PreToolUse", q, at: at(1))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "a1")
        s.apply("PostToolUse", q, at: at(2))
        #expect(s.phase == .working)
    }

    @Test func mainThreadAttentionHasNoOrigin() {
        var s = session()
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "ls"]], at: at(1))
        #expect(s.attentionFrom == nil)
        #expect(s.phase == .attention)
    }

    @Test func subagentStopKeepsLastMessageAndPhase() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("SubagentStart", start("a1", "Explore"))])
        s.apply("Stop", ["last_assistant_message": "main answer"], at: at(5))
        s.apply("SubagentStop", ["agent_id": "a1", "agent_type": "Explore", "last_assistant_message": "sub answer",
                                 "background_tasks": [["id": "z", "type": "shell", "command": "x"]]], at: at(6))
        #expect(s.lastMessage == "main answer")
        #expect(s.phase == .yourTurn)
        #expect(s.shells.isEmpty)  // the snapshot is applied on the main Stop only
    }
}

@Suite struct ShellTests {
    @Test func runInBackgroundAdds() {
        var s = session()
        s.apply("PreToolUse", bash("npm run dev\nsecond line", background: true), at: at(1))
        #expect(s.shells == [BackgroundShell(id: "toolu_1", command: "npm run dev")])
        s.apply("PreToolUse", bash("npm run dev", background: true), at: at(2))  // same tool_use_id
        #expect(s.shells.count == 1)
        s.apply("PreToolUse", bash("tail -f log", background: true, id: "toolu_2"), at: at(3))
        #expect(s.shells.map(\.id) == ["toolu_1", "toolu_2"])
    }

    @Test func foregroundAndAbsentFlagDoNotAdd() {
        var s = session()
        s.apply("PreToolUse", bash("ls", background: false), at: at(1))
        s.apply("PreToolUse", bash("ls", background: nil, id: "t2"), at: at(2))
        s.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["run_in_background": true]], at: at(3))
        #expect(s.shells.isEmpty)
    }

    @Test func backgroundShellFromInsideASubagentCounts() {
        var s = session()
        var ev = bash("make watch", background: true)
        ev["agent_id"] = "a1"
        s.apply("PreToolUse", ev, at: at(1))
        #expect(s.shells.map(\.command) == ["make watch"])
        #expect(s.tool == nil)
    }

    @Test(arguments: [nil, ""] as [String?])
    func shellWithoutToolUseIdFallsBackToItsCommand(toolUseID: String?) {
        var s = session()
        var event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "sleep 99", "run_in_background": true]]
        event["tool_use_id"] = toolUseID
        s.apply("PreToolUse", event, at: at(1))
        #expect(s.shells.count == 1)
        #expect(s.shells.first?.command == "sleep 99")
        #expect(s.tool?.backgroundShellID == s.shells.first?.id)
        #expect(SessionReadout.detailLines(for: s) == [.init(label: "Background shell", text: "sleep 99", isCommand: true)])
    }

    @Test func stopSnapshotReplacesBothLists() {
        var s = session()
        s.apply("PreToolUse", bash("old", background: true, id: "gone"), at: at(1))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(2))
        s.apply("PreToolUse", inside("a1"), at: at(3))
        let tasks: [[String: Any]] = [
            ["id": "sh1", "type": "shell", "status": "running", "description": "dev server", "command": "npm run dev\nmore"],
            ["id": "a1", "type": "subagent", "status": "running", "description": "Survey", "agent_type": "Explore"],
            ["id": "mon1", "type": "monitor", "status": "running", "description": "watching", "command": "tail -f x"],
            ["id": "wf1", "type": "workflow", "status": "pending", "description": "wf"],
        ]
        s.apply("Stop", ["background_tasks": tasks], at: at(4))
        #expect(s.shells == [BackgroundShell(id: "sh1", command: "npm run dev")])
        #expect(s.subagents.count == 1)
        #expect(s.subagents.first?.id == "a1")
        #expect(s.subagents.first?.type == "Explore")
        #expect(s.subagents.first?.description == "Survey")
        #expect(s.subagents.first?.tool?.name == "Grep")  // kept: ids match
        #expect(s.phase == .working)  // a1 is still running in the background
    }

    @Test func snapshotClassifiesByFieldsWhenTypeIsMissing() {
        var s = session()
        let tasks: [[String: Any]] = [
            ["id": "x1", "command": "make"],
            ["id": "x2", "agent_type": "Plan"],
            ["id": "x3", "description": "neither"],
            ["id": "", "type": "shell", "command": "no id"],
            ["type": "shell", "command": "no id either"],
        ]
        s.apply("Stop", ["background_tasks": tasks], at: at(1))
        #expect(s.shells.map(\.id) == ["x1"])
        #expect(s.subagents.map(\.id) == ["x2"])
        #expect(s.subagents.first?.type == "Plan")
    }

    @Test func shellSnapshotWithoutCommandUsesDescription() {
        var s = session()
        s.apply("Stop", ["background_tasks": [["id": "s", "type": "shell", "description": "build"]]], at: at(1))
        #expect(s.shells.first?.command == "build")
    }

    @Test func emptySnapshotClears() {
        var s = session()
        s.apply("PreToolUse", bash("x", background: true), at: at(1))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(2))
        s.apply("Stop", ["background_tasks": [[String: Any]]()], at: at(3))
        #expect(s.shells.isEmpty)
        #expect(s.subagents.isEmpty)
    }

    @Test func stopWithoutTheKeyClearsShellsAndKeepsSubagents() {
        var s = session()
        s.apply("PreToolUse", bash("x", background: true), at: at(1))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(2))
        s.apply("Stop", ["last_assistant_message": "done"], at: at(3))
        #expect(s.shells.isEmpty)
        #expect(s.subagents.map(\.id) == ["a1"])
        s.apply("PreToolUse", bash("y", background: true, id: "t9"), at: at(4))
        s.apply("Stop", ["background_tasks": "garbage"], at: at(5))  // not an array: same as absent
        #expect(s.shells.isEmpty)
        #expect(s.subagents.count == 1)
    }

    @Test func sessionStartClearsButCompactDoesNot() {
        var s = session()
        s.apply("PreToolUse", agentCall("Explore", "d"), at: at(1))
        s.apply("PreToolUse", bash("x", background: true), at: at(2))
        s.apply("SubagentStart", start("a1", "Explore"), at: at(3))
        s.apply("PreToolUse", agentCall("Plan", "p"), at: at(4))

        s.apply("SessionStart", ["source": "compact"], at: at(5))
        #expect(s.shells.count == 1)
        #expect(s.subagents.count == 1)
        #expect(s.pendingSubagents.count == 1)

        s.apply("SessionStart", ["source": "startup"], at: at(6))
        #expect(s.shells.isEmpty)
        #expect(s.subagents.isEmpty)
        #expect(s.pendingSubagents.isEmpty)
    }

    @Test func storeCarriesSubagentsAcrossEvents() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SessionStart", session: "a", ts: 1))
        store.ingest(agentEnvelope("SubagentStart", session: "a", ts: 2, extra: start("s1", "Explore")))
        store.ingest(agentEnvelope("PreToolUse", session: "a", ts: 3, extra: bash("x", background: true)))
        #expect(store.sessions["a"]?.subagents.map(\.id) == ["s1"])
        #expect(store.sessions["a"]?.shells.count == 1)
        store.ingest(agentEnvelope("SessionEnd", session: "a", ts: 4))
    }
}

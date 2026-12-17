import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// Codex hook payloads as the agent writes them on stdin, rebuilt from the shapes the Codex tests
/// already use. Fields are the real ones; ids and paths are placeholders. A worker thread reports
/// the parent's `session_id` with its own rollout path, so the two rollouts below differ only in
/// the UUID at the end of the file name.
private let sid = "019a7d3e-0a11-7e70-9908-b12799ef1a04"
private let mainThread = "/Users/tester/.codex/sessions/2026/12/08/rollout-2026-12-08T10-00-00-\(sid).jsonl"
private let workerThread = "/Users/tester/.codex/sessions/2026/12/08/rollout-2026-12-08T10-00-05-019a7d3e-aaaa-7e70-9908-b12799ef1a05.jsonl"

private func common(thread: String = mainThread) -> String {
    #""session_id":"\#(sid)","transcript_path":"\#(thread)","cwd":"/Users/tester/work/proj","model":"gpt-6.2-sol","permission_mode":"default""#
}

private let start = #"{\#(common()),"hook_event_name":"SessionStart","source":"startup"}"#
private let prompt = #"{\#(common()),"hook_event_name":"UserPromptSubmit","prompt":"Run the unit tests"}"#
private let patch = #"*** Begin Patch\n*** Update File: /Users/tester/work/proj/src/app.swift\n@@\n-let a = 1\n+let a = 2\n*** End Patch"#

let codexScenarioFixtures: [ScenarioFixture] = [
    ScenarioFixture(
        agent: .codex, scenario: .sessionStart, events: [start],
        expect: ExpectedState(phase: .idle, sessionStartEvent: 0)),

    ScenarioFixture(
        agent: .codex, scenario: .prompt, events: [start, prompt],
        expect: ExpectedState(phase: .working)),

    ScenarioFixture(
        agent: .codex, scenario: .shell,
        events: [
            start, prompt,
            #"{\#(common()),"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"swift build"},"tool_use_id":"call_6Qm2xVn8"}"#,
        ],
        expect: ExpectedState(phase: .working, tool: ToolActivity(name: "Bash", summary: "swift build"))),

    ScenarioFixture(
        agent: .codex, scenario: .edit,
        events: [
            start, prompt,
            #"{\#(common()),"hook_event_name":"PreToolUse","tool_name":"apply_patch","tool_input":{"command":"\#(patch)"},"tool_use_id":"call_7Rn3yWo9"}"#,
        ],
        expect: ExpectedState(phase: .working, tool: ToolActivity(name: "apply_patch", summary: "*** Begin Patch"))),

    ScenarioFixture(
        agent: .codex, scenario: .permissionRequest,
        events: [
            start, prompt,
            #"{\#(common()),"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf build"},"tool_use_id":"call_8So4zXp0"}"#,
            #"{\#(common()),"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"rm -rf build","description":"Run rm -rf build"}}"#,
        ],
        expect: ExpectedState(phase: .attention, attention: .permission, attentionTitle: "Allow Bash?",
                              tool: ToolActivity(name: "Bash", summary: "rm -rf build"))),

    // A worker reports the parent's session_id; only its rollout path tells it apart.
    ScenarioFixture(
        agent: .codex, scenario: .subagent,
        events: [
            start, prompt,
            #"{\#(common(thread: workerThread)),"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"tool_use_id":"call_9Tp5aYq1"}"#,
        ],
        expect: ExpectedState(phase: .working, runningSubagents: 1)),

    ScenarioFixture(
        agent: .codex, scenario: .stop,
        events: [
            start, prompt,
            #"{\#(common()),"hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"All 12 tests pass."}"#,
        ],
        expect: ExpectedState(phase: .yourTurn, lastMessage: "All 12 tests pass.")),
]

@Suite struct CodexScenarioTests {
    init() { _ = TestEnv.support }

    @Test func coversOnlyCodex() {
        #expect(codexScenarioFixtures.allSatisfy { $0.agent == .codex })
    }

    @Test func hasNoQuestionFixtureBecauseCodexDeclaresAGap() {
        #expect(!codexScenarioFixtures.contains { $0.scenario == .question })
        #expect(!AgentID.codex.support(.question).isAvailable)
    }

    @Test(arguments: codexScenarioFixtures)
    func scenarioReachesItsExpectedState(_ fixture: ScenarioFixture) {
        #expect(ConformanceMatrix.stateProblems(fixture).isEmpty, "\(ConformanceMatrix.stateProblems(fixture))")
    }

    @Test func aWorkerThreadIsToldApartByItsRolloutNotItsSessionId() {
        let worker = codexScenarioFixtures.first { $0.scenario == .subagent }!
        // The same payload sent on the main thread's rollout is the main thread's own tool call.
        let onMain = ScenarioFixture(
            agent: .codex, scenario: .subagent,
            events: worker.events.map { $0.replacingOccurrences(of: workerThread, with: mainThread) },
            expect: worker.expect)
        #expect(!ConformanceMatrix.stateProblems(onMain).isEmpty)
    }
}

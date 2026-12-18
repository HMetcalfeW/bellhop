import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// Claude Code hook payloads as the agent writes them on stdin, rebuilt from the shapes the session
/// and store tests already use. Fields are the real ones; ids and paths are placeholders.
private let sid = "8f3a1c52-7b64-4e0d-9a21-5d6e0c7b1f90"
private let common = #""session_id":"\#(sid)","transcript_path":"/Users/tester/.claude/projects/-Users-tester-work-proj/\#(sid).jsonl","cwd":"/Users/tester/work/proj""#

private let start = #"{\#(common),"hook_event_name":"SessionStart","source":"startup","model":"claude-opus-4-8"}"#
private let prompt = #"{\#(common),"permission_mode":"default","hook_event_name":"UserPromptSubmit","prompt":"Run the unit tests"}"#

let claudeScenarioFixtures: [ScenarioFixture] = [
    ScenarioFixture(
        agent: .claude, scenario: .sessionStart, events: [start],
        expect: ExpectedState(phase: .idle, sessionStartEvent: 0)),

    ScenarioFixture(
        agent: .claude, scenario: .prompt, events: [start, prompt],
        expect: ExpectedState(phase: .working)),

    ScenarioFixture(
        agent: .claude, scenario: .shell,
        events: [
            start, prompt,
            #"{\#(common),"permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"swift build","description":"Build the package"},"tool_use_id":"toolu_01A2b3C4d5E6f7G8h9I0jKlM"}"#,
        ],
        expect: ExpectedState(phase: .working, tool: ToolActivity(name: "Bash", summary: "swift build"))),

    ScenarioFixture(
        agent: .claude, scenario: .edit,
        events: [
            start, prompt,
            #"{\#(common),"permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/Users/tester/work/proj/Sources/App.swift","old_string":"let a = 1","new_string":"let a = 2"},"tool_use_id":"toolu_01B2c3D4e5F6g7H8i9J0kLmN"}"#,
        ],
        expect: ExpectedState(phase: .working, tool: ToolActivity(name: "Edit", summary: "App.swift"))),

    ScenarioFixture(
        agent: .claude, scenario: .permissionRequest,
        events: [
            start, prompt,
            #"{\#(common),"permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"rm -rf build","description":"Remove the build folder"}}"#,
        ],
        expect: ExpectedState(phase: .attention, attention: .permission, attentionTitle: "Allow Bash?")),

    ScenarioFixture(
        agent: .claude, scenario: .question,
        events: [
            start, prompt,
            #"{\#(common),"permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which database?","header":"Database","multiSelect":false,"options":[{"label":"Postgres","description":"Hosted"},{"label":"SQLite","description":"Local file"}]}]},"tool_use_id":"toolu_01C3d4E5f6G7h8I9j0KlMnOp"}"#,
        ],
        expect: ExpectedState(phase: .attention, attention: .question, attentionTitle: "Question for you")),

    ScenarioFixture(
        agent: .claude, scenario: .subagent,
        events: [
            start, prompt,
            #"{\#(common),"permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{"description":"Survey the tests","prompt":"List the test files","subagent_type":"general-purpose"},"tool_use_id":"toolu_01D4e5F6g7H8i9J0kLmNoPqR"}"#,
            #"{\#(common),"hook_event_name":"SubagentStart","agent_id":"a1b2c3d4e5f6a7b8c","agent_type":"general-purpose"}"#,
        ],
        expect: ExpectedState(phase: .working, tool: ToolActivity(name: "Agent", summary: "Survey the tests"),
                              runningSubagents: 1)),

    ScenarioFixture(
        agent: .claude, scenario: .stop,
        events: [
            start, prompt,
            #"{\#(common),"permission_mode":"default","hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"All 12 tests pass."}"#,
        ],
        expect: ExpectedState(phase: .yourTurn, lastMessage: "All 12 tests pass.")),
]

@Suite struct ClaudeScenarioTests {
    init() { _ = TestEnv.support }

    @Test func coversOnlyClaude() {
        #expect(claudeScenarioFixtures.allSatisfy { $0.agent == .claude })
    }

    @Test(arguments: claudeScenarioFixtures)
    func scenarioReachesItsExpectedState(_ fixture: ScenarioFixture) {
        #expect(ConformanceMatrix.stateProblems(fixture).isEmpty, "\(ConformanceMatrix.stateProblems(fixture))")
    }

    @Test func aFixtureWhoseEventsDoNotReachTheExpectedStateIsReported() {
        let edit = claudeScenarioFixtures.first { $0.scenario == .edit }!
        let wrong = ScenarioFixture(agent: .claude, scenario: .edit, events: Array(edit.events.prefix(1)),
                                    expect: edit.expect)
        #expect(!ConformanceMatrix.stateProblems(wrong).isEmpty)
    }
}

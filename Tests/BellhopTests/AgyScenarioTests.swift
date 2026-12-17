import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// Antigravity CLI hook payloads as the agent writes them on stdin: camelCase protojson, from the
/// shapes its hooks documentation gives. Ids and paths are placeholders. protojson leaves out a zero,
/// so the first model call of a turn carries no `invocationNum`.
private let cid = "5b0c7e21-4d3a-4f6b-9c1e-2a8d7f305e64"
private let common = #""conversationId":"\#(cid)","workspacePaths":["/Users/tester/work/proj"],"transcriptPath":"/Users/tester/.gemini/antigravity-cli/transcript.jsonl","artifactDirectoryPath":"/Users/tester/.gemini/antigravity-cli/artifacts","modelName":"auto","cwd":"/Users/tester/work/proj""#

private let start = #"{\#(common),"hookEventName":"SessionStart"}"#
private let prompt = #"{\#(common),"lastUserInput":"Run the unit tests","hookEventName":"PreInvocation","initialNumSteps":0}"#
private let followUpCall = #"{\#(common),"lastUserInput":"Run the unit tests","hookEventName":"PreInvocation","invocationNum":1,"initialNumSteps":4}"#
private let afterCall = #"{\#(common),"lastUserInput":"Run the unit tests","hookEventName":"PostInvocation","invocationNum":1,"initialNumSteps":4}"#

private func toolEvent(_ name: String, command: String = "swift build", error: String? = nil) -> String {
    let failure = error.map { #","error":"\#($0)""# } ?? ""
    return #"{\#(common),"hookEventName":"\#(name)","toolCall":{"id":"toolu_01","name":"run_command","args":{"CommandLine":"\#(command)"}},"stepIdx":19\#(failure)}"#
}

private func stopEvent(reason: String, error: String? = nil, fullyIdle: Bool = true) -> String {
    let failure = error.map { #","error":"\#($0)""# } ?? ""
    return #"{\#(common),"hookEventName":"Stop","executionNum":1,"terminationReason":"\#(reason)","fullyIdle":\#(fullyIdle)\#(failure)}"#
}

let agyScenarioFixtures: [ScenarioFixture] = [
    ScenarioFixture(
        agent: .agy, scenario: .sessionStart, events: [start],
        expect: ExpectedState(phase: .idle, sessionStartEvent: 0)),

    ScenarioFixture(
        agent: .agy, scenario: .prompt, events: [start, prompt],
        expect: ExpectedState(phase: .working, prompt: "Run the unit tests")),

    // The second model call of the turn is not a new prompt: it is dropped.
    ScenarioFixture(
        agent: .agy, scenario: .shell, events: [start, prompt, followUpCall, toolEvent("PreToolUse")],
        expect: ExpectedState(phase: .working, tool: ToolActivity(name: "Bash", summary: "swift build")),
        droppedEvents: [2]),

    // PostInvocation fires after every model call; it never ends the turn.
    ScenarioFixture(
        agent: .agy, scenario: .stop,
        events: [start, prompt, afterCall, stopEvent(reason: "NO_TOOL_CALL")],
        expect: ExpectedState(phase: .yourTurn),
        droppedEvents: [2]),
]

@Suite struct AgyScenarioTests {
    init() { _ = TestEnv.support }

    private func makeStore() -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.branchLookup = { _ in nil }
        return store
    }

    /// Sends a native payload through its agent's dialect into the store, one second per index.
    private func send(_ store: SessionStore, _ raw: String, at index: Int, agent: AgentID = .agy, pid: Int? = nil) {
        guard let native = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              let event = HookDialect.of(agent)?.event(from: native) else { return }
        var envelope: [String: Any] = ["v": 1, "agent": agent.rawValue, "event": event,
                                       "ts": ScenarioRunner.date(ofEvent: index).timeIntervalSince1970]
        if let pid { envelope["pid"] = pid }
        store.ingest(envelope)
    }

    private func run(_ events: [String]) -> AgentSession? {
        ScenarioRunner.run(ScenarioFixture(agent: .agy, scenario: .stop, events: events,
                                           expect: ExpectedState(phase: .idle)))
    }

    @Test func coversOnlyAntigravity() {
        #expect(agyScenarioFixtures.allSatisfy { $0.agent == .agy })
    }

    @Test func hasNoFixtureForTheScenariosItDeclaresAGapFor() {
        let gaps: [AgentDescriptor.Feature] = [.edit, .permissionRequest, .question, .subagent]
        for gap in gaps {
            #expect(!agyScenarioFixtures.contains { $0.scenario == gap }, "\(gap)")
            #expect(!AgentID.agy.support(gap).isAvailable, "\(gap)")
        }
    }

    @Test(arguments: agyScenarioFixtures)
    func scenarioReachesItsExpectedState(_ fixture: ScenarioFixture) {
        #expect(ConformanceMatrix.stateProblems(fixture).isEmpty, "\(ConformanceMatrix.stateProblems(fixture))")
    }

    @Test func aPromptOtherThanTheExpectedOneIsReported() {
        let wrong = ScenarioFixture(agent: .agy, scenario: .prompt, events: [start, prompt],
                                    expect: ExpectedState(phase: .working, prompt: "Run the lint"))
        #expect(ConformanceMatrix.stateProblems(wrong).count == 1)
    }

    @Test func theShellFixtureListsExactlyTheEventsTheDialectDrops() {
        let shell = agyScenarioFixtures.first { $0.scenario == .shell }!
        let dialect = HookDialect.of(.agy)
        for (index, raw) in shell.events.enumerated() {
            let native = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
            #expect((dialect?.event(from: native) == nil) == shell.droppedEvents.contains(index), "event \(index)")
        }
    }

    // MARK: Store behaviour

    @Test func aFailedTurnIsAnErrorWithItsText() {
        let session = run([start, prompt, stopEvent(reason: "ERROR", error: "model overloaded")])
        #expect(session?.phase == .error)
        #expect(session?.lastMessage == "model overloaded")
        #expect(session?.tool == nil)
    }

    @Test func aCanceledTurnIsYourTurn() {
        let session = run([start, prompt, toolEvent("PreToolUse"), stopEvent(reason: "USER_CANCELED")])
        #expect(session?.phase == .yourTurn)
        #expect(session?.tool == nil)
    }

    @Test func anyOtherStopReasonIsYourTurn() {
        for reason in ["NO_TOOL_CALL", "MAX_INVOCATIONS", "TERMINAL_STEP_TYPE", "SOMETHING_NEW"] {
            #expect(run([start, prompt, stopEvent(reason: reason)])?.phase == .yourTurn, "\(reason)")
        }
    }

    @Test func aFailedToolKeepsTheTurnWorking() {
        let session = run([start, prompt, toolEvent("PreToolUse"), toolEvent("PostToolUse", error: "exit status 1")])
        #expect(session?.phase == .working)
    }

    /// What the installer registers: no PreToolUse, so a command is seen only when it has finished.
    /// The row never shows a running tool, and the wait for an approval looks like ordinary work.
    @Test func theShippedEventsShowWorkingWithNoToolThenYourTurn() {
        let working = run([start, prompt, toolEvent("PostToolUse")])
        #expect(working?.phase == .working)
        #expect(working?.tool == nil)
        #expect(run([start, prompt])?.tool == nil)

        let done = run([start, prompt, toolEvent("PostToolUse"), stopEvent(reason: "NO_TOOL_CALL")])
        #expect(done?.phase == .yourTurn)
        #expect(done?.tool == nil)
    }

    @Test func aSucceededToolKeepsTheTurnWorking() {
        #expect(run([start, prompt, toolEvent("PreToolUse"), toolEvent("PostToolUse")])?.phase == .working)
    }

    /// A background command outlives the main loop: agy sends a Stop that is not fully idle, then wakes
    /// the agent with a first-call PreInvocation carrying the same prompt, and ends with a fully idle Stop.
    @Test func aBackgroundCommandKeepsTheRowWorkingUntilTheFullyIdleStop() {
        let store = makeStore()
        var moves: [[Phase]] = []
        store.onTransition = { session, old in moves.append([old, session.phase]) }
        send(store, start, at: 0)
        send(store, prompt, at: 1)
        let workingSince = ScenarioRunner.date(ofEvent: 1)
        #expect(store.sessions[cid]?.phaseSince == workingSince)
        send(store, toolEvent("PostToolUse"), at: 2)
        send(store, stopEvent(reason: "NO_TOOL_CALL", fullyIdle: false), at: 3)
        #expect(store.sessions[cid]?.phase == .working)
        #expect(store.sessions[cid]?.phaseSince == workingSince, "the dropped Stop leaves the clock alone")
        send(store, prompt, at: 4)
        #expect(store.sessions[cid]?.phase == .working)
        #expect(store.sessions[cid]?.phaseSince == workingSince, "the re-prompt does not restart the clock")
        #expect(store.sessions[cid]?.lastPrompt == "Run the unit tests")
        #expect(moves == [[.idle, .working]], "no turn end before the fully idle Stop")
        send(store, stopEvent(reason: "NO_TOOL_CALL", fullyIdle: true), at: 5)
        #expect(store.sessions[cid]?.phase == .yourTurn)
        #expect(moves == [[.idle, .working], [.working, .yourTurn]], "the turn ends exactly once")
    }

    @Test func aStopThatIsNotFullyIdleStillReportsAFailureOrACancel() {
        #expect(run([start, prompt, stopEvent(reason: "ERROR", error: "boom", fullyIdle: false)])?.phase == .error)
        #expect(run([start, prompt, stopEvent(reason: "USER_CANCELED", fullyIdle: false)])?.phase == .yourTurn)
    }

    @Test func aSubagentOpensNoRowAndLeavesTheParentAlone() {
        let child = "9d4e2a77-1c5b-4e08-8a36-7f1b0c2d9e45"
        let childEvents = [
            #"{"conversationId":"\#(child)","rootConversationId":"\#(cid)","cwd":"/Users/tester/work/proj","hookEventName":"SessionStart"}"#,
            #"{"conversationId":"\#(child)","rootConversationId":"\#(cid)","lastUserInput":"Survey the tests","hookEventName":"PreInvocation"}"#,
            #"{"conversationId":"\#(child)","rootConversationId":"\#(cid)","hookEventName":"Stop","terminationReason":"ERROR","error":"boom"}"#,
        ]
        let store = makeStore()
        for (index, raw) in [start, prompt, toolEvent("PreToolUse")].enumerated() { send(store, raw, at: index) }
        let before = store.sessions[cid]
        for (index, raw) in childEvents.enumerated() { send(store, raw, at: 3 + index) }
        #expect(store.sessions.keys.sorted() == [cid])
        #expect(store.sessions[cid]?.phase == before?.phase)
        #expect(store.sessions[cid]?.tool == before?.tool)
        #expect(store.sessions[cid]?.lastMessage == before?.lastMessage)
        #expect(store.sessions[cid]?.updatedAt == before?.updatedAt)
    }

    @Test func aConversationWhoseRootIsItselfIsTheMainRow() {
        let event = #"{"conversationId":"\#(cid)","rootConversationId":"\#(cid)","hookEventName":"SessionStart"}"#
        #expect(run([event])?.id == cid)
    }

    @Test func anAgySessionSharingAClaudePidLeavesTheClaudeRow() {
        let store = makeStore()
        let claudeID = "8f3a1c52-7b64-4e0d-9a21-5d6e0c7b1f90"
        send(store, #"{"session_id":"\#(claudeID)","hook_event_name":"SessionStart","source":"startup"}"#,
             at: 0, agent: .claude, pid: 4242)
        send(store, start, at: 1, pid: 4242)
        #expect(Set(store.sessions.keys) == [claudeID, cid])
        #expect(store.sessions[claudeID]?.agent == "claude")
        #expect(store.sessions[cid]?.agent == "agy")
    }

    @Test func aClaudeSessionStartDoesNotEvictAnAgyRowOnTheSamePid() {
        let store = makeStore()
        let claudeID = "8f3a1c52-7b64-4e0d-9a21-5d6e0c7b1f90"
        send(store, start, at: 0, pid: 4242)
        send(store, #"{"session_id":"\#(claudeID)","hook_event_name":"SessionStart","source":"startup"}"#,
             at: 1, agent: .claude, pid: 4242)
        #expect(Set(store.sessions.keys) == [claudeID, cid])
    }

    @Test func aNewAgyConversationInTheSameProcessKeepsTheOlderRow() {
        let store = makeStore()
        let other = "7a1b3c5d-2e4f-4a6b-8c9d-0e1f2a3b4c5d"
        send(store, start, at: 0, pid: 4242)
        send(store, start.replacingOccurrences(of: cid, with: other), at: 1, pid: 4242)
        #expect(Set(store.sessions.keys) == [cid, other])
    }

    @Test func aRowWhoseProcessIsGoneIsPruned() {
        let store = makeStore()
        send(store, start, at: 0, pid: 4242)
        send(store, prompt, at: 1, pid: 4242)
        #expect(store.sessions[cid]?.pid == 4242)
        store.prune(now: ScenarioRunner.date(ofEvent: 2), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in nil })
        #expect(store.sessions[cid] != nil)
        store.prune(now: ScenarioRunner.date(ofEvent: 2), alive: { _ in false }, descendants: { _ in [] }, startOf: { _ in nil })
        #expect(store.sessions[cid] == nil)
    }
}

import Foundation
import Testing
@testable import Bellhop

/// Who raised a request. Claude names a subagent with `agent_id`. A Codex worker sends the parent's
/// `session_id`, no `agent_id` and its own rollout, so its transcript path is its identity.
enum AnsweredWho {
    case main, worker, otherWorker
}

/// The two harnesses' hook shapes for a Bash call; Codex's come from the shared fixtures.
enum AnsweredHarness: String, CaseIterable {
    case claude, codex

    var sessionID: String { self == .codex ? codexSessionID : "s1" }

    /// What the coordinator reads off a request to tell the store whose it was.
    func owner(_ who: AnsweredWho) -> (agentID: String?, transcriptPath: String?) {
        switch (self, who) {
        case (.claude, .main): (nil, nil)
        case (.claude, .worker): ("w1", nil)
        case (.claude, .otherWorker): ("w2", nil)
        case (.codex, .main): (nil, codexMainThread)
        case (.codex, .worker): (nil, codexWorkerThread)
        case (.codex, .otherWorker): (nil, codexOtherWorker)
        }
    }

    func start(_ command: String, id: String, who: AnsweredWho = .main) -> [String: Any] {
        guard self == .claude else { return codexTool(command, id: id, thread: owner(who).transcriptPath) }
        var event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command], "tool_use_id": id]
        mark(&event, who)
        return event
    }

    func request(_ command: String, who: AnsweredWho = .main) -> [String: Any] {
        guard self == .claude else { return codexRequest(command, thread: owner(who).transcriptPath) }
        var event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command]]
        mark(&event, who)
        return event
    }

    private func mark(_ event: inout [String: Any], _ who: AnsweredWho) {
        guard let agent = owner(who).agentID else { return }
        event["agent_id"] = agent
        event["agent_type"] = "general-purpose"
    }
}

private final class Transitions {
    var calls: [(from: Phase, to: Phase)] = []
}

@Suite struct PermissionAnsweredTests {
    init() { _ = TestEnv.support }

    private func makeStore(_ transitions: Transitions? = nil) -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.clock = { at(1000) }
        if let transitions { store.onTransition = { s, old in transitions.calls.append((old, s.phase)) } }
        return store
    }

    private func send(_ store: SessionStore, _ harness: AnsweredHarness, _ name: String, _ ts: Double,
                      _ fields: [String: Any] = [:], replay: Bool = false) {
        var fields = fields
        if harness == .codex, fields["transcript_path"] == nil { fields["transcript_path"] = codexMainThread }
        var e = envelope(name, session: harness.sessionID, ts: ts, extra: fields)
        e["agent"] = harness.rawValue
        store.ingest(e, replay: replay)
    }

    private func row(_ store: SessionStore, _ harness: AnsweredHarness) -> AgentSession? {
        store.sessions[harness.sessionID]
    }

    /// Answers the way the coordinator would for a request raised by `who`.
    private func answer(_ store: SessionStore, _ harness: AnsweredHarness, _ who: AnsweredWho = .main,
                        tool: String = "Bash", session: String? = nil) {
        let owner = harness.owner(who)
        store.permissionAnswered(sessionID: session ?? harness.sessionID, agentID: owner.agentID,
                                 transcriptPath: owner.transcriptPath, tool: tool)
    }

    /// A Bash call that has started and is waiting on a permission.
    private func askBash(_ store: SessionStore, _ harness: AnsweredHarness, _ command: String = "swift build",
                         callID: String = "c1", who: AnsweredWho = .main, from ts: Double = 1) {
        send(store, harness, "PreToolUse", ts, harness.start(command, id: callID, who: who))
        send(store, harness, "PermissionRequest", ts + 1, harness.request(command, who: who))
    }

    // MARK: The drop

    @Test(arguments: AnsweredHarness.allCases)
    func aWaitingRowReturnsToWorkingAndNothingElseMoves(_ harness: AnsweredHarness) throws {
        let store = makeStore()
        askBash(store, harness)
        let before = try #require(row(store, harness))
        #expect(before.phase == .attention)

        answer(store, harness)
        let after = try #require(row(store, harness))
        #expect(after.phase == .working)
        #expect(after.phaseSince == at(1000))
        #expect(after.attention == nil)
        #expect(after.tool == before.tool)
        #expect(after.subagents == before.subagents)
        #expect(after.shells == before.shells)
        #expect(after.pendingSubagents == before.pendingSubagents)
        #expect(after.awaitedAgentCalls == before.awaitedAgentCalls)
        #expect(after.basePhase == before.basePhase)
        #expect(after.updatedAt == before.updatedAt)
        #expect(after.lastPrompt == before.lastPrompt)
        #expect(after.cwd == before.cwd)
        #expect(after.startedAt == before.startedAt)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func withTwoPendingOneRemainsAndTheRowStillAsks(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PreToolUse", 1, harness.start("make a", id: "a"))
        send(store, harness, "PreToolUse", 2, harness.start("make b", id: "b"))
        send(store, harness, "PermissionRequest", 3, harness.request("make a"))
        send(store, harness, "PermissionRequest", 4, harness.request("make b"))
        #expect(row(store, harness)?.attention?.detail == "make b")

        answer(store, harness)
        #expect(row(store, harness)?.phase == .attention)
        #expect(row(store, harness)?.attention?.detail == "make b")

        answer(store, harness)
        #expect(row(store, harness)?.phase == .working)
        #expect(row(store, harness)?.attention == nil)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func theOldestPendingRequestIsTheOneDropped(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PreToolUse", 1, harness.start("make a", id: "a"))
        send(store, harness, "PermissionRequest", 2, harness.request("make a"))
        send(store, harness, "PreToolUse", 3, harness.start("make b", id: "b"))
        send(store, harness, "PermissionRequest", 4, harness.request("make b"))

        answer(store, harness)
        // The newest request is the one that is left, and its own completion clears it.
        send(store, harness, "PostToolUse", 5, harness.start("make b", id: "b"))
        #expect(row(store, harness)?.phase == .working)
        #expect(row(store, harness)?.attention == nil)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func aSubagentsRequestIsDroppedForThatSubagentOnly(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness, who: .worker)
        #expect(row(store, harness)?.attentionFrom != nil)
        let before = row(store, harness)

        answer(store, harness, .otherWorker)
        answer(store, harness, .main)
        #expect(row(store, harness) == before)

        answer(store, harness, .worker)
        #expect(row(store, harness)?.attention == nil)
        #expect(row(store, harness)?.attentionFrom == nil)
        #expect(row(store, harness)?.phase == .working)
    }

    @Test(arguments: [false, true])
    func aCodexWorkersRequestIsFoundByItsThreadAndTheMainThreadsStays(_ mainAlsoAsks: Bool) {
        let store = makeStore()
        send(store, .codex, "UserPromptSubmit", 1, ["prompt": "go"])
        if mainAlsoAsks { askBash(store, .codex, "make main", callID: "m1", from: 2) }
        askBash(store, .codex, "make w", callID: "w1", who: .worker, from: 4)
        #expect(row(store, .codex)?.attention?.detail == "make w")
        #expect(row(store, .codex)?.attentionFrom == codexWorkerThread)

        // The worker sends no `agent_id`; only its transcript path says whose request it is.
        answer(store, .codex, .worker)
        if mainAlsoAsks {
            #expect(row(store, .codex)?.phase == .attention)
            #expect(row(store, .codex)?.attention?.detail == "make main")
            #expect(row(store, .codex)?.attentionFrom == nil)
        } else {
            #expect(row(store, .codex)?.phase == .working)
            #expect(row(store, .codex)?.attention == nil)
        }
    }

    @Test func theMainThreadsAnswerLeavesACodexWorkersRequestAlone() {
        let store = makeStore()
        send(store, .codex, "UserPromptSubmit", 1, ["prompt": "go"])
        askBash(store, .codex, "make main", callID: "m1", from: 2)
        askBash(store, .codex, "make w", callID: "w1", who: .worker, from: 4)

        answer(store, .codex, .main)
        #expect(row(store, .codex)?.phase == .attention)
        #expect(row(store, .codex)?.attention?.detail == "make w")
        #expect(row(store, .codex)?.attentionFrom == codexWorkerThread)
    }

    // MARK: What it leaves alone

    @Test(arguments: AnsweredHarness.allCases)
    func anotherToolsNameChangesNothing(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        let before = row(store, harness)

        answer(store, harness, tool: "Edit")
        answer(store, harness, tool: "bash")
        answer(store, harness, tool: "")
        #expect(row(store, harness) == before)
        #expect(row(store, harness)?.phase == .attention)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func anUnknownSessionChangesNothing(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        let before = store.sessions

        answer(store, harness, session: "other")
        #expect(store.sessions == before)
    }

    @Test(arguments: AnsweredHarness.allCases, ["AskUserQuestion", "ExitPlanMode"])
    func aQuestionOrAPlanIsNeverDropped(_ harness: AnsweredHarness, _ tool: String) {
        let store = makeStore()
        let input: [String: Any] = tool == "ExitPlanMode"
            ? ["plan": "# Plan\nDo the thing"] : (askQuestion["tool_input"] as? [String: Any] ?? [:])
        send(store, harness, "PreToolUse", 1, ["tool_name": tool, "tool_input": input, "tool_use_id": "q1"])
        let kind = row(store, harness)?.attention?.kind
        #expect(kind == .question || kind == .plan)
        let before = row(store, harness)

        answer(store, harness, tool: tool)
        answer(store, harness, tool: "Bash")
        #expect(row(store, harness) == before)
        #expect(row(store, harness)?.phase == .attention)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func aQuestionBesideAPermissionSurvivesTheDrop(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PreToolUse", 1, askQuestion.merging(["tool_use_id": "q1"]) { $1 })
        askBash(store, harness, from: 2)

        answer(store, harness)
        #expect(row(store, harness)?.phase == .attention)
        #expect(row(store, harness)?.attention?.kind == .question)
    }

    // MARK: What follows

    @Test(arguments: AnsweredHarness.allCases)
    func theRealCompletionAfterTheDropChangesNothingFurther(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        answer(store, harness)
        let phase = row(store, harness)?.phase

        send(store, harness, "PostToolUse", 3, harness.start("swift build", id: "c1"))
        #expect(row(store, harness)?.phase == phase)
        #expect(row(store, harness)?.phase == .working)
        #expect(row(store, harness)?.attention == nil)
    }

    /// The answer is not a completion: a request for the same command that the harness raises later
    /// is a new prompt. The store clock is far ahead of the events, so a receipt recorded at the
    /// answer would hide it.
    @Test(arguments: AnsweredHarness.allCases)
    func aFreshRequestForTheSameCommandStillAsks(_ harness: AnsweredHarness) {
        let store = makeStore()
        askBash(store, harness)
        answer(store, harness)
        #expect(row(store, harness)?.phase == .working)

        send(store, harness, "PermissionRequest", 5, harness.request("swift build"))
        #expect(row(store, harness)?.phase == .attention)
        #expect(row(store, harness)?.attention?.detail == "swift build")
    }

    /// With no started call to tie it to, a request is judged by the receipts alone.
    @Test(arguments: AnsweredHarness.allCases)
    func aRequestWithNoStartedCallStillAsksAfterTheAnswer(_ harness: AnsweredHarness) {
        let store = makeStore()
        send(store, harness, "PermissionRequest", 2, harness.request("swift build"))
        #expect(row(store, harness)?.phase == .attention)
        answer(store, harness)
        #expect(row(store, harness)?.phase != .attention)

        send(store, harness, "PermissionRequest", 5, harness.request("swift build"))
        #expect(row(store, harness)?.phase == .attention)
    }

    @Test func aLaterPermissionPromptNotificationRaisesTheRowAgain() {
        let store = makeStore()
        askBash(store, .claude)
        answer(store, .claude)
        #expect(row(store, .claude)?.phase == .working)

        send(store, .claude, "Notification", 10,
             ["notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
        #expect(row(store, .claude)?.phase == .attention)
        #expect(row(store, .claude)?.attention?.kind == .permission)
    }

    // MARK: Notifications

    @Test func aPermissionRaisedByANotificationIsDroppedForAnyToolName() {
        let store = makeStore()
        send(store, .claude, "UserPromptSubmit", 1)
        send(store, .claude, "Notification", 2,
             ["notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
        #expect(row(store, .claude)?.phase == .attention)

        answer(store, .claude)
        #expect(row(store, .claude)?.phase == .working)
        #expect(row(store, .claude)?.attention == nil)
    }

    /// In auto mode a subagent's own request raises nothing, and its `permission_prompt` arrives with
    /// no `agent_id`, so the row asks as the main thread.
    @Test func aSubagentsAnswerFallsBackToTheMainThreadsNotification() {
        let store = makeStore()
        send(store, .claude, "UserPromptSubmit", 1)
        var tool = AnsweredHarness.claude.start("make", id: "c1", who: .worker)
        tool["permission_mode"] = "auto"
        send(store, .claude, "PreToolUse", 2, tool)
        var request = AnsweredHarness.claude.request("make", who: .worker)
        request["permission_mode"] = "auto"
        send(store, .claude, "PermissionRequest", 3, request)
        #expect(row(store, .claude)?.phase == .working)
        send(store, .claude, "Notification", 9,
             ["notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
        #expect(row(store, .claude)?.phase == .attention)
        #expect(row(store, .claude)?.attentionFrom == nil)

        answer(store, .claude, .worker)
        #expect(row(store, .claude)?.phase == .working)
        #expect(row(store, .claude)?.attention == nil)
    }

    @Test func aSubagentsOwnRequestWinsOverTheMainThreadsOlderNotification() {
        let store = makeStore()
        send(store, .claude, "UserPromptSubmit", 1)
        send(store, .claude, "PreToolUse", 2, AnsweredHarness.claude.start("make", id: "c1", who: .worker))
        send(store, .claude, "Notification", 3,
             ["notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
        send(store, .claude, "PermissionRequest", 4, AnsweredHarness.claude.request("make", who: .worker))
        #expect(row(store, .claude)?.attentionFrom == "w1")

        answer(store, .claude, .worker)
        // The notification is older, but the subagent's own request is the one that was answered.
        #expect(row(store, .claude)?.phase == .attention)
        #expect(row(store, .claude)?.attentionFrom == nil)
        #expect(row(store, .claude)?.attention?.title == "Claude needs your permission to use Bash")
    }

    @Test func theMainThreadNeverFallsBackToASubagentsRequest() {
        let store = makeStore()
        askBash(store, .claude, who: .worker)
        let before = row(store, .claude)

        answer(store, .claude, .main)
        #expect(row(store, .claude) == before)
    }

    /// The fallback is for the notification, which names no tool. The main thread's own request for
    /// the same tool is a different prompt and stays.
    @Test func aSubagentWithNothingOfItsOwnLeavesTheMainThreadsNamedRequest() {
        let store = makeStore()
        send(store, .claude, "UserPromptSubmit", 1)
        askBash(store, .claude, "make main", callID: "m1", from: 2)
        let before = row(store, .claude)

        answer(store, .claude, .worker)
        #expect(row(store, .claude) == before)
        #expect(row(store, .claude)?.attention?.detail == "make main")
    }

    // MARK: Transitions

    @Test(arguments: AnsweredHarness.allCases)
    func aChangeOfPhaseIsReportedOnceAndANoOpIsNot(_ harness: AnsweredHarness) {
        let transitions = Transitions()
        let store = makeStore(transitions)
        askBash(store, harness)
        transitions.calls.removeAll()

        answer(store, harness, tool: "Edit")
        answer(store, harness, session: "other")
        #expect(transitions.calls.isEmpty)

        answer(store, harness)
        #expect(transitions.calls.count == 1)
        #expect(transitions.calls.first?.from == .attention)
        #expect(transitions.calls.first?.to == .working)

        answer(store, harness)
        #expect(transitions.calls.count == 1)
    }

    @Test(arguments: AnsweredHarness.allCases)
    func aDropThatLeavesTheRowAskingIsNotATransition(_ harness: AnsweredHarness) {
        let transitions = Transitions()
        let store = makeStore(transitions)
        send(store, harness, "PreToolUse", 1, harness.start("make a", id: "a"))
        send(store, harness, "PreToolUse", 2, harness.start("make b", id: "b"))
        send(store, harness, "PermissionRequest", 3, harness.request("make a"))
        send(store, harness, "PermissionRequest", 4, harness.request("make b"))
        transitions.calls.removeAll()

        answer(store, harness)
        #expect(row(store, harness)?.phase == .attention)
        #expect(transitions.calls.isEmpty)
    }

    /// A restored session never sounds or peeks, so answering it reports no change of phase either.
    @Test(arguments: AnsweredHarness.allCases)
    func aRestoredSessionReportsNoTransition(_ harness: AnsweredHarness) {
        let transitions = Transitions()
        let store = makeStore(transitions)
        send(store, harness, "PreToolUse", 1, harness.start("swift build", id: "c1"), replay: true)
        send(store, harness, "PermissionRequest", 2, harness.request("swift build"), replay: true)
        #expect(row(store, harness)?.phase == .attention)

        answer(store, harness)
        #expect(row(store, harness)?.phase == .working)
        #expect(transitions.calls.isEmpty)
    }

    // MARK: A Codex worker whose rollout has been read

    /// A Codex home that holds a rollout header for each worker of `codexSessionID`, so the store files
    /// that worker's events under its own thread and the root sees its request only through the worker.
    private struct ClassifiedWorkers {
        static let first = "01a24dd4-aaaa-7e70-9908-b12799ef1a05"
        static let second = "01a24dd4-bbbb-7e70-9908-b12799ef1a06"

        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: SessionStore

        init() throws {
            _ = TestEnv.support
            store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }, scheduleRolloutFallback: { _ in })
            store.clock = { at(1000) }
            store.codexHome = home
            try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"),
                                                    withIntermediateDirectories: true)
            for worker in [Self.first, Self.second] { try writeRollout(worker) }
        }

        func clean() { try? FileManager.default.removeItem(at: home) }

        func thread(_ worker: String) -> String {
            home.appendingPathComponent("sessions/rollout-\(worker).jsonl").path
        }

        private func writeRollout(_ worker: String) throws {
            let header: [String: Any] = ["type": "session_meta", "payload": [
                "id": worker, "session_id": codexSessionID, "parent_thread_id": codexSessionID]]
            var bytes = try JSONSerialization.data(withJSONObject: header)
            bytes.append(UInt8(ascii: "\n"))
            try bytes.write(to: URL(fileURLWithPath: thread(worker)))
        }

        func send(_ name: String, _ ts: Double, thread: String, _ fields: [String: Any] = [:]) {
            var fields = fields
            fields["transcript_path"] = thread
            var e = envelope(name, session: codexSessionID, ts: ts, extra: fields)
            e["agent"] = "codex"
            store.ingest(e)
        }

        /// A Bash call that has started and is waiting on a permission, as `thread` sends it.
        func ask(_ command: String, thread: String, callID: String, from ts: Double) {
            send("PreToolUse", ts, thread: thread, codexTool(command, id: callID, thread: thread))
            send("PermissionRequest", ts + 1, thread: thread, codexRequest(command, thread: thread))
        }

        var row: AgentSession? { store.sessions[codexSessionID] }

        func answer(_ thread: String?, tool: String = "Bash") {
            store.permissionAnswered(sessionID: codexSessionID, agentID: nil, transcriptPath: thread, tool: tool)
        }
    }

    @Test func aClassifiedWorkersAnswerClearsItsRequestAndTheRowAndLeavesTheOtherWorker() throws {
        let h = try ClassifiedWorkers()
        defer { h.clean() }
        let first = h.thread(ClassifiedWorkers.first), second = h.thread(ClassifiedWorkers.second)
        h.send("UserPromptSubmit", 1, thread: codexMainThread, ["prompt": "go"])
        h.ask("make first", thread: first, callID: "a1", from: 2)
        h.ask("make second", thread: second, callID: "b1", from: 4)
        #expect(h.row?.attention?.detail == "make second")
        #expect(h.row?.waitingSubagentIDs == [ClassifiedWorkers.first, ClassifiedWorkers.second])
        #expect(h.row?.phase == .attention)

        h.answer(second)
        #expect(h.row?.waitingSubagentIDs == [ClassifiedWorkers.first])
        #expect(h.row?.attention?.detail == "make first")
        #expect(h.row?.attentionFrom == ClassifiedWorkers.first)
        #expect(h.row?.phase == .attention)

        h.answer(first)
        #expect(h.row?.waitingSubagentIDs.isEmpty == true)
        #expect(h.row?.attention == nil)
        #expect(h.row?.attentionFrom == nil)
        #expect(h.row?.phase == .working)
        #expect(h.row?.subagents.count == 2, "the workers are still running, only their requests are gone")
    }

    @Test func aClassifiedWorkersAnswerLeavesTheRootsOwnRequest() throws {
        let h = try ClassifiedWorkers()
        defer { h.clean() }
        let first = h.thread(ClassifiedWorkers.first)
        h.send("UserPromptSubmit", 1, thread: codexMainThread, ["prompt": "go"])
        h.ask("make main", thread: codexMainThread, callID: "m1", from: 2)
        h.ask("make first", thread: first, callID: "a1", from: 4)
        #expect(h.row?.attention?.detail == "make main")
        #expect(h.row?.waitingSubagentIDs == [ClassifiedWorkers.first])

        h.answer(first)
        #expect(h.row?.waitingSubagentIDs.isEmpty == true)
        #expect(h.row?.phase == .attention)
        #expect(h.row?.attention?.detail == "make main")
        #expect(h.row?.attentionFrom == nil)
    }

    @Test func theRootsAnswerLeavesAClassifiedWorkersRequest() throws {
        let h = try ClassifiedWorkers()
        defer { h.clean() }
        let first = h.thread(ClassifiedWorkers.first)
        h.send("UserPromptSubmit", 1, thread: codexMainThread, ["prompt": "go"])
        h.ask("make main", thread: codexMainThread, callID: "m1", from: 2)
        h.ask("make first", thread: first, callID: "a1", from: 4)

        h.answer(codexMainThread)
        #expect(h.row?.phase == .attention)
        #expect(h.row?.attention?.detail == "make first")
        #expect(h.row?.attentionFrom == ClassifiedWorkers.first)
        #expect(h.row?.waitingSubagentIDs == [ClassifiedWorkers.first])
    }

    @Test func anAnswerThatIsNotAClassifiedWorkersOwnChangesNothing() throws {
        let h = try ClassifiedWorkers()
        defer { h.clean() }
        let first = h.thread(ClassifiedWorkers.first)
        h.send("UserPromptSubmit", 1, thread: codexMainThread, ["prompt": "go"])
        h.ask("make first", thread: first, callID: "a1", from: 2)
        let before = h.row

        h.answer(first, tool: "Edit")
        h.answer(first, tool: "bash")
        h.answer(codexOtherWorker)
        h.answer(nil)
        h.store.permissionAnswered(sessionID: "other", agentID: nil, transcriptPath: first, tool: "Bash")
        #expect(h.row == before)
        #expect(h.row?.phase == .attention)
        #expect(h.row?.waitingSubagentIDs == [ClassifiedWorkers.first])
    }

    @Test func withTwoPendingOnAClassifiedWorkerTheOldestGoesFirst() throws {
        let h = try ClassifiedWorkers()
        defer { h.clean() }
        let first = h.thread(ClassifiedWorkers.first)
        h.send("UserPromptSubmit", 1, thread: codexMainThread, ["prompt": "go"])
        h.send("PreToolUse", 2, thread: first, codexTool("make a", id: "a", thread: first))
        h.send("PreToolUse", 3, thread: first, codexTool("make b", id: "b", thread: first))
        h.send("PermissionRequest", 4, thread: first, codexRequest("make a", thread: first))
        h.send("PermissionRequest", 5, thread: first, codexRequest("make b", thread: first))
        #expect(h.row?.attention?.detail == "make b")

        h.answer(first)
        #expect(h.row?.phase == .attention)
        #expect(h.row?.attention?.detail == "make b")
        #expect(h.row?.waitingSubagentIDs == [ClassifiedWorkers.first])

        h.answer(first)
        #expect(h.row?.phase == .working)
        #expect(h.row?.attention == nil)
        #expect(h.row?.waitingSubagentIDs.isEmpty == true)
    }

    @Test func aClassifiedWorkersAnswerReportsTheChangeOfPhaseOnce() throws {
        let h = try ClassifiedWorkers()
        defer { h.clean() }
        let first = h.thread(ClassifiedWorkers.first)
        let transitions = Transitions()
        h.send("UserPromptSubmit", 1, thread: codexMainThread, ["prompt": "go"])
        h.ask("make first", thread: first, callID: "a1", from: 2)
        h.store.onTransition = { s, old in transitions.calls.append((old, s.phase)) }

        h.answer(first)
        h.answer(first)
        #expect(transitions.calls.count == 1)
        #expect(transitions.calls.first?.from == .attention)
        #expect(transitions.calls.first?.to == .working)
    }
}

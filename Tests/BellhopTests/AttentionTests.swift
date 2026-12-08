import Foundation
import Testing
@testable import Bellhop

private func bash(_ command: String, id: String? = nil, agent: String? = nil) -> [String: Any] {
    var event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command]]
    event["tool_use_id"] = id
    event["agent_id"] = agent
    if agent != nil { event["agent_type"] = "Explore" }
    return event
}

@Suite struct AttentionTests {
    init() { _ = TestEnv.support }

    @Test(arguments: [false, true])
    func resolvingEitherSubagentsPermissionLeavesTheOtherPending(newestFirst: Bool) {
        var s = session()
        let a = bash("make a", id: "a", agent: "one")
        let b = bash("make b", id: "b", agent: "two")
        s.apply("PreToolUse", a, at: at(1))
        s.apply("PreToolUse", b, at: at(2))
        s.apply("PermissionRequest", bash("make a", agent: "one"), at: at(3))
        s.apply("PermissionRequest", bash("make b", agent: "two"), at: at(4))
        #expect(s.attentionFrom == "two")

        s.apply("PostToolUse", newestFirst ? b : a, at: at(5))
        #expect(s.phase == .attention)
        #expect(s.phaseSince == at(3))
        #expect(s.attentionFrom == (newestFirst ? "one" : "two"))
        #expect(s.attention?.detail == (newestFirst ? "make a" : "make b"))

        s.apply("PostToolUseFailure", newestFirst ? a : b, at: at(6))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }

    @Test func identicalParallelToolsHaveIndependentPermissionRequests() {
        var s = session()
        let a = bash("make", id: "a")
        let b = bash("make", id: "b")
        s.apply("PreToolUse", a, at: at(1))
        s.apply("PreToolUse", b, at: at(2))
        s.apply("PermissionRequest", bash("make"), at: at(3))
        s.apply("PermissionRequest", bash("make"), at: at(4))
        s.apply("PermissionRequest", bash("make"), at: at(4))
        s.apply("Notification", ["notification_type": "permission_prompt"], at: at(5))
        s.apply("PostToolUse", bash("make", id: "other"), at: at(6))
        #expect(s.phase == .attention)
        s.apply("PostToolUse", b, at: at(7))
        s.apply("PostToolUse", b, at: at(8))
        #expect(s.phase == .attention)
        #expect(s.phaseSince == at(3))
        s.apply("PostToolUse", a, at: at(9))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }

    @Test(arguments: [false, true])
    func oneAnonymousPromptAmongIdenticalStartsSurvivesEitherFirstCompletion(newestFirst: Bool) {
        var s = session()
        let a = bash("make", id: "auto")
        let b = bash("make", id: "prompted")
        s.apply("PreToolUse", a, at: at(1))
        s.apply("PreToolUse", b, at: at(2))
        s.apply("PermissionRequest", bash("make"), at: at(3))
        s.apply("PostToolUse", newestFirst ? b : a, at: at(4))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "make")
        s.apply("PostToolUse", newestFirst ? a : b, at: at(5))
        #expect(s.attention == nil)
    }

    @Test func idlessRequestsMatchTheToolInputWhenStartsWereMissed() {
        var s = session()
        s.apply("PermissionRequest", bash("make a"), at: at(1))
        s.apply("PermissionRequest", bash("make b"), at: at(2))
        s.apply("PostToolUse", bash("make c", id: "c"), at: at(3))
        #expect(s.attention?.detail == "make b")
        s.apply("PostToolUse", bash("make b", id: "b"), at: at(4))
        #expect(s.attention?.detail == "make a")
        s.apply("PostToolUse", bash("make a", id: "a"), at: at(5))
        #expect(s.attention == nil)
    }

    @Test func explicitlyEmptyToolInputDistinguishesAnIndependentPermission() {
        var s = session()
        let empty: [String: Any] = ["tool_name": "mcp__work__status", "tool_input": [String: String]()]
        let detailed: [String: Any] = ["tool_name": "mcp__work__status", "tool_input": ["query": "build"]]
        let emptyStart = empty.merging(["tool_use_id": "empty"]) { _, new in new }
        let detailedStart = detailed.merging(["tool_use_id": "detailed"]) { _, new in new }
        s.apply("PreToolUse", emptyStart, at: at(1))
        s.apply("PreToolUse", detailedStart, at: at(2))
        s.apply("PermissionRequest", detailed, at: at(3))
        s.apply("PermissionRequest", empty, at: at(4))
        s.apply("PostToolUse", emptyStart, at: at(5))
        #expect(s.attention?.detail == "build")
        s.apply("PostToolUse", detailedStart, at: at(6))
        #expect(s.attention == nil)
    }

    @Test func aParentQuestionAndSubagentPermissionSurviveUnrelatedToolEvents() {
        var s = session()
        var question = askQuestion
        question["tool_use_id"] = "question"
        let permission = bash("make", id: "permission", agent: "child")
        s.apply("PreToolUse", question, at: at(1))
        s.apply("PermissionRequest", permission, at: at(2))
        s.apply("PermissionRequest", askQuestion, at: at(3))
        s.apply("PreToolUse", bash("make", id: "work"), at: at(4))
        s.apply("PostToolUse", bash("make", id: "work"), at: at(5))
        s.apply("PreToolUse", bash("make", id: "other", agent: "child"), at: at(6))
        s.apply("PostToolUseFailure", bash("make", id: "other", agent: "child"), at: at(7))
        #expect(s.attentionFrom == "child")

        s.apply("PostToolUse", permission, at: at(8))
        #expect(s.attentionFrom == nil)
        #expect(s.attention?.kind == .question)
        #expect(s.attention?.options.first == "Postgres")
        s.apply("PostToolUse", question, at: at(9))
        #expect(s.attention == nil)
    }

    @Test func parentLifecycleEventsPreserveAnOutstandingBackgroundRequest() {
        var s = session()
        let child = bash("make child", id: "child-call", agent: "child")
        let parent = bash("make parent", id: "parent-call")
        s.apply("PreToolUse", ["tool_name": "Agent", "tool_use_id": "launch",
                               "tool_input": ["subagent_type": "Explore", "run_in_background": true]], at: at(1))
        s.apply("SubagentStart", ["agent_id": "child", "agent_type": "Explore"], at: at(2))
        s.apply("PermissionRequest", child, at: at(3))
        s.apply("PermissionRequest", parent, at: at(4))
        s.apply("Stop", ["background_tasks": [["id": "task-1", "type": "subagent", "agent_type": "Explore"]]], at: at(5))
        #expect(s.attentionFrom == "child")
        #expect(s.subagents.map(\.id) == ["child"])
        s.apply("UserPromptSubmit", [:], at: at(6))
        s.apply("SessionStart", ["source": "compact"], at: at(7))
        s.apply("StopFailure", [:], at: at(8))
        #expect(s.phase == .attention)
        s.apply("Interrupt", [:], at: at(9))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "child")
        #expect(s.phaseSince == at(3))

        s.apply("SubagentStop", ["agent_id": "child"], at: at(10))
        #expect(s.attention == nil)
        #expect(s.phase == .yourTurn)
    }

    @Test func aStopSnapshotAndANewSessionDropOnlyTheRequestsTheyEnd() {
        var s = session()
        let child = bash("make child", agent: "child")
        s.apply("PermissionRequest", child, at: at(1))
        s.apply("Stop", ["background_tasks": []], at: at(2))
        #expect(s.attention == nil)
        #expect(s.phase == .yourTurn)

        s.apply("PermissionRequest", child, at: at(3))
        s.apply("PermissionRequest", bash("make parent"), at: at(4))
        s.apply("SessionStart", ["source": "resume"], at: at(5))
        #expect(s.attention == nil)
        #expect(s.phase == .idle)
    }

    @Test func expiringASubagentExposesTheParentsPendingRequest() {
        var s = session()
        s.apply("PermissionRequest", bash("make parent"), at: at(1))
        s.apply("PermissionRequest", bash("make child", agent: "child"), at: at(2))
        let cutoff = 2 + AgentSession.subagentExpiry
        let expiredAtCutoff = s.expireSubagents(now: at(cutoff))
        #expect(!expiredAtCutoff)
        #expect(s.attentionFrom == "child")
        let expiredAfterCutoff = s.expireSubagents(now: at(cutoff + 1))
        #expect(expiredAfterCutoff)
        #expect(s.attentionFrom == nil)
        #expect(s.attention?.detail == "make parent")
        #expect(s.phase == .attention)
    }

    @Test(arguments: ["StopFailure", "Interrupt"])
    func aSubagentEndingLeavesTheOtherOriginPending(event: String) {
        var s = session()
        s.apply("PermissionRequest", bash("make parent"), at: at(1))
        s.apply("PermissionRequest", bash("make child", agent: "child"), at: at(2))
        s.apply(event, ["agent_id": "child"], at: at(3))
        #expect(s.attention?.detail == "make parent")
        #expect(s.attentionFrom == nil)
        #expect(s.subagents.isEmpty)
        #expect(s.phase == .attention)
    }

    @Test func replayedPermissionRemainsPendingDuringUnrelatedLiveProgress() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-replay"
        let child = bash("make child", agent: "child")
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: child), replay: true)
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 2, extra: bash("make parent")))
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 3, extra: bash("make parent", id: "parent-call")))
        #expect(store.sessions[id]?.phase == .attention)
        #expect(store.sessions[id]?.attentionFrom == "child")
        store.ingest(agentEnvelope("SessionEnd", session: id, ts: 4))
        #expect(store.sessions[id] == nil)
    }

    @Test(arguments: [false, true])
    func overtakenIndependentRequestsSurvive(newestFirst: Bool) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-out-of-order"
        let older = agentEnvelope("PermissionRequest", session: id, ts: 1, cwd: "/old",
                                 extra: bash("make a", id: "a", agent: "first"))
        let newer = agentEnvelope("PermissionRequest", session: id, ts: 2, cwd: "/new",
                                 extra: bash("make b", id: "b", agent: "second"))
        store.ingest(newestFirst ? newer : older)
        store.ingest(newestFirst ? older : newer)
        #expect(store.sessions[id]?.attentionFrom == "second")
        #expect(store.sessions[id]?.updatedAt == at(2))
        #expect(store.sessions[id]?.cwd == "/new")

        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 3, extra: bash("make b", id: "b", agent: "second")))
        #expect(store.sessions[id]?.attentionFrom == "first")
        #expect(store.sessions[id]?.phase == .attention)
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 4, extra: bash("make a", id: "a", agent: "first")))
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: [false, true])
    func anOvertakingCompletionPreventsRequestResurrection(permissionHasID: Bool) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-completed"
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 3, extra: bash("make", id: "done", agent: "child")))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 2,
                                   extra: bash("make", id: permissionHasID ? "done" : nil, agent: "child")))
        #expect(store.sessions[id]?.attention == nil)
        #expect(store.sessions[id]?.updatedAt == at(3))
    }

    @Test func anOvertakenCompletionClearsOnlyTheMatchingRequest() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-delayed-completion"
        let first = bash("make a", id: "a", agent: "first")
        let second = bash("make b", id: "b", agent: "second")
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: first))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 3, extra: second))
        store.ingest(agentEnvelope("PostToolUseFailure", session: id, ts: 2, extra: first))
        #expect(store.sessions[id]?.attentionFrom == "second")
        #expect(store.sessions[id]?.updatedAt == at(3))
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 4, extra: second))
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: ["SessionStart", "UserPromptSubmit", "Stop", "SubagentStop"])
    func aLifecycleResetRejectsAnOlderRequest(reset: String) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-reset"
        let child = reset == "SubagentStop" ? "child" : nil
        let resetPayload: [String: Any] = child.map { ["agent_id": $0] } ?? [:]
        store.ingest(agentEnvelope(reset, session: id, ts: 2, extra: resetPayload))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: bash("make", id: "old", agent: child)))
        #expect(store.sessions[id]?.attention == nil)
        #expect(store.sessions[id]?.updatedAt == at(2))
    }

    @Test func anOvertakenResetLeavesARequestFromTheFollowingTurn() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-delayed-reset"
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: bash("make a", id: "a")))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 3, extra: bash("make b", id: "b")))
        store.ingest(agentEnvelope("UserPromptSubmit", session: id, ts: 2))
        #expect(store.sessions[id]?.attention?.detail == "make b")
        #expect(store.sessions[id]?.updatedAt == at(3))
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 4, extra: bash("make b", id: "b")))
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test func anUnidentifiedCompletionCannotTombstoneADifferentIdentifiedRequest() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-unidentified-completion"
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 2, extra: bash("make")))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: bash("make", id: "waiting")))
        #expect(store.sessions[id]?.phase == .attention)
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 3, extra: bash("make", id: "waiting")))
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: ["SubagentStop", "StopFailure", "Interrupt"])
    func anOvertakenSubagentEndKeepsNewerRequestsAndTheirOwner(event: String) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-delayed-subagent-end"
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: bash("make a", id: "a", agent: "child")))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 3, extra: bash("make b", id: "b", agent: "child")))
        store.ingest(agentEnvelope(event, session: id, ts: 2, extra: ["agent_id": "child"]))
        #expect(store.sessions[id]?.attention?.detail == "make b")
        #expect(store.sessions[id]?.subagents.map(\.id) == ["child"])
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 4, extra: bash("make b", id: "b", agent: "child")))
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test func anEndedSessionRejectsDelayedAttentionBeforeAndAfterItResumes() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-ended"
        let waiting = bash("make", id: "old", agent: "child")
        store.ingest(agentEnvelope("SessionEnd", session: id, ts: 2))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: waiting))
        #expect(store.sessions[id] == nil)

        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 2, extra: bash("make resumed", id: "new")))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 1, extra: waiting))
        #expect(store.sessions[id]?.phase == .working)
        #expect(store.sessions[id]?.updatedAt == at(2))
    }

    @Test func equalTimestampsUseDeliveryOrderForAQuestionAndTurnReset() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-equal-reset-time"
        store.ingest(agentEnvelope("SessionStart", session: id, ts: 2, extra: ["source": "startup"]))
        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 2, extra: askQuestion))
        #expect(store.sessions[id]?.phase == .attention)
        #expect(store.sessions[id]?.attention?.kind == .question)
        store.ingest(agentEnvelope("Stop", session: id, ts: 2))
        #expect(store.sessions[id]?.phase == .yourTurn)
        #expect(store.sessions[id]?.attention == nil)

        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 1, extra: askQuestion))
        #expect(store.sessions[id]?.attention == nil)
        #expect(store.sessions[id]?.updatedAt == at(2))
    }

    @Test func aSameTimeCompletionSuppressesOnlyTheIdentifiedPermission() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "attention-equal-completion-time"
        let completed = bash("make", id: "first")
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 2, extra: completed))
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 2, extra: completed))
        #expect(store.sessions[id]?.attention == nil)
        store.ingest(agentEnvelope("PermissionRequest", session: id, ts: 2, extra: bash("make")))
        #expect(store.sessions[id]?.phase == .attention)
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: 2, extra: bash("make", id: "second")))
        #expect(store.sessions[id]?.attention == nil)
        #expect(store.sessions[id]?.updatedAt == at(2))
    }

    // Claude Code sends no PostToolUse for a denied permission, but a denial and a parallel request that
    // is still pending look the same. Missing a request that needs the user is the worse failure, so an
    // ID-less request stays until its own completion, a Stop or a UserPromptSubmit.
    @Test(arguments: ["Stop", "UserPromptSubmit"])
    func aDeniedRequestStaysWaitingUntilTheTurnEnds(ending: String) {
        var s = session()
        s.apply("PreToolUse", bash("rm -rf build", id: "denied"), at: at(1))
        s.apply("PermissionRequest", bash("rm -rf build"), at: at(2))
        s.apply("PreToolUse", bash("ls", id: "next"), at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "rm -rf build")

        s.apply(ending, [:], at: at(4))
        #expect(s.attention == nil)
        #expect(s.phase != .attention)
    }

    @Test func aRequestStaysWaitingWhenAParallelCallStartsAfterIt() {
        var s = session()
        s.apply("PreToolUse", bash("make x", id: "x"), at: at(1))
        s.apply("PermissionRequest", bash("make x"), at: at(2))
        s.apply("PreToolUse", bash("make y", id: "y"), at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == "make x")
        s.apply("PostToolUse", bash("make x", id: "x"), at: at(4))
        #expect(s.attention == nil)
    }

    @Test(arguments: [false, true])
    func parallelPermissionRequestsStayPendingUntilTheirOwnCompletion(newestFirst: Bool) {
        var s = session()
        let a = bash("make a", id: "a")
        let b = bash("make b", id: "b")
        s.apply("PreToolUse", a, at: at(1))
        s.apply("PreToolUse", b, at: at(2))
        s.apply("PermissionRequest", bash("make a"), at: at(3))
        s.apply("PermissionRequest", bash("make b"), at: at(4))
        #expect(s.phase == .attention)

        s.apply("PostToolUse", newestFirst ? b : a, at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.detail == (newestFirst ? "make a" : "make b"))
        s.apply("PostToolUse", newestFirst ? a : b, at: at(6))
        #expect(s.attention == nil)
    }

    /// A real builder call: a multi-line heredoc with quotes and `$`, a literal `\n` and a `timeout`.
    /// The request and the tool events carry the same input, so the completion finds its request.
    @Test(arguments: [false, true])
    func aSubagentsHeredocRequestClearsOnItsCompletion(requestFirst: Bool) {
        let command = """
            cd /w/slop-tests-truth && S=/p/scratchpad; pgrep -f 'bash.*scripts/(test|gate)\\.sh' | wc -l; python3 -I - <<'EOF'
            p='Sources/Bellhop/DecisionServer.swift'
            a="                buffer.append(contentsOf: chunk[0..<n])"
            open(p,'w').write(s.replace(a,"                timer?.schedule(deadline: .now() + 0.2)\\n"+a))
            EOF
            scripts/test.sh unit --filter slow > $S/mut1b.log 2>&1; echo exit $?; git checkout -- Sources/Bellhop/DecisionServer.swift
            """
        func call(id: String? = nil) -> [String: Any] {
            var event: [String: Any] = ["agent_id": "builder1", "agent_type": "builder", "tool_name": "Bash",
                                        "tool_input": ["command": command, "timeout": 600_000]]
            event["tool_use_id"] = id
            return event
        }
        var s = session()
        s.apply("SubagentStart", ["agent_id": "builder1", "agent_type": "builder"], at: at(0))
        if requestFirst {
            s.apply("PermissionRequest", call(), at: at(1))
            s.apply("PreToolUse", call(id: "toolu_1"), at: at(2))
        } else {
            s.apply("PreToolUse", call(id: "toolu_1"), at: at(1))
            s.apply("PermissionRequest", call(), at: at(2))
        }
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "builder1")

        s.apply("PostToolUse", call(id: "toolu_1"), at: at(210))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
        s.apply("PreToolUse", call(id: "toolu_2"), at: at(213))
        #expect(s.attention == nil)
    }

    // MARK: Auto mode

    private func mode(_ mode: String, _ event: [String: Any]) -> [String: Any] {
        var e = event
        e["permission_mode"] = mode
        return e
    }

    @Test(arguments: ["auto", "bypassPermissions", "dontAsk"])
    func anUnattendedModeRequestIsNotNeedsYou(_ permissionMode: String) {
        var s = session()
        s.apply("PreToolUse", mode(permissionMode, bash("make", id: "a", agent: "builder")), at: at(1))
        s.apply("PermissionRequest", mode(permissionMode, bash("make", agent: "builder")), at: at(2))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
        s.apply("PostToolUse", mode(permissionMode, bash("make", id: "a", agent: "builder")), at: at(3))
        #expect(s.phase == .working)
    }

    @Test(arguments: ["default", "acceptEdits", "plan"])
    func anAttendedModeRequestStillWaits(_ permissionMode: String) {
        var s = session()
        s.apply("PreToolUse", mode(permissionMode, bash("make", id: "a", agent: "builder")), at: at(1))
        s.apply("PermissionRequest", mode(permissionMode, bash("make", agent: "builder")), at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attentionFrom == "builder")
    }

    @Test func aRequestWithNoModeStillWaits() {
        var s = session()
        s.apply("PermissionRequest", bash("make"), at: at(1))
        #expect(s.phase == .attention)
    }

    @Test func anAutoModeQuestionStillWaits() {
        var s = session()
        s.apply("PermissionRequest", mode("auto", askQuestion), at: at(1))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .question)
    }

    @Test func aPermissionPromptNotificationRaisesWhenTheClassifierDidAsk() {
        var s = session()
        s.apply("PermissionRequest", mode("auto", bash("make", agent: "builder")), at: at(1))
        #expect(s.phase == .working)
        s.apply("Notification", ["notification_type": "permission_prompt", "message": "Claude needs your permission",
                                 "permission_mode": "auto"], at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .permission)
    }

    @Test func autoModeDoesNotHideACodexRequest() {
        var s = session()
        s.agent = CodexHistory.agent
        s.apply("PermissionRequest", mode("auto", bash("make")), at: at(1))
        #expect(s.phase == .attention)
    }

    private func promptNotification() -> [String: Any] {
        ["notification_type": "permission_prompt", "message": "Claude needs your permission", "permission_mode": "auto"]
    }

    @Test(arguments: ["PostToolUse", "PostToolUseFailure", "PreToolUse"])
    func aSubagentToolEventAfterAPermissionNotificationClearsIt(_ event: String) {
        var s = session()
        s.apply("PreToolUse", mode("auto", bash("make", id: "a", agent: "builder")), at: at(1))
        s.apply("Notification", promptNotification(), at: at(2))
        #expect(s.phase == .attention)
        s.apply(event, mode("auto", bash("make", id: "b", agent: "builder")), at: at(3))
        #expect(s.attention == nil)
        #expect(s.phase == .working)
    }

    @Test func aToolEventBeforeThePermissionNotificationDoesNotClearIt() {
        var s = session()
        s.apply("PostToolUse", mode("auto", bash("make", id: "a", agent: "builder")), at: at(1))
        s.apply("Notification", promptNotification(), at: at(2))
        #expect(s.phase == .attention)
        s.apply("Stop", [:], at: at(3))
        #expect(s.attention == nil)
    }

    @Test func aSubagentToolEventDoesNotClearAnotherAgentsQuestion() {
        var s = session()
        s.apply("PreToolUse", askQuestion, at: at(1))
        s.apply("PostToolUse", bash("make", id: "b", agent: "builder"), at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .question)
    }
}

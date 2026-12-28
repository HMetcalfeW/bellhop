import Foundation
import Testing
@testable import Bellhop

/// A Codex session whose only open request is its subagent's permission: a pending review.
func ingestPendingReview(_ store: SessionStore, _ session: String, ts: Double) {
    store.ingest(agentEnvelope("SessionStart", session: session, agent: "codex", ts: ts))
    let input = ["command": "git fetch", "sandbox_permissions": "require_escalated"]
    store.ingest(agentEnvelope("PermissionRequest", session: session, agent: "codex", ts: ts + 1,
                               extra: ["agent_id": "\(session)-worker", "turn_id": "turn",
                                       "tool_name": "Bash", "tool_input": input]))
}

/// The live approval card for `ingestPendingReview`'s request.
func workerReviewCard(_ session: String) -> LocalRequest {
    LocalRequest(id: "card-\(session)", agent: "codex", sessionID: session, agentID: nil, tool: "Bash", cwd: "/tmp/site",
                 detail: ApprovalDetail.render(tool: "Bash", input: ["command": "git fetch"], cwd: "/tmp/site",
                                               oversize: false, home: "/tmp"),
                 offeredAt: 0)
}

@Suite @MainActor struct CodexWorkerReviewOrderTests {
    /// Each session added starts later than the ones before it.
    private final class Sessions {
        let store: SessionStore
        private var ts = Date().timeIntervalSince(t0)

        init(_ store: SessionStore? = nil) {
            _ = TestEnv.support
            self.store = store ?? SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            self.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        }

        var ids: [String] { store.ordered.map(\.id) }

        private func send(_ name: String, _ session: String, agent: String = "claude", _ extra: [String: Any] = [:]) {
            ts += 1
            store.ingest(agentEnvelope(name, session: session, agent: agent, ts: ts, extra: extra))
        }

        func pendingReview(_ id: String) {
            ts += 2
            ingestPendingReview(store, id, ts: ts - 1)
        }

        func request(_ id: String, _ tool: String = "Bash", _ input: [String: Any] = ["command": "ls"]) {
            send("SessionStart", id)
            send("PermissionRequest", id, ["tool_name": tool, "tool_input": input])
        }

        func question(_ id: String) {
            request(id, "AskUserQuestion", ["questions": [["question": "Which fixture?"]]])
        }

        func ask(_ id: String, _ command: String) {
            send("PermissionRequest", id, ["tool_name": "Bash", "tool_input": ["command": command]])
        }

        func answer(_ id: String) {
            send("PostToolUse", id, ["tool_name": "Bash", "tool_input": ["command": "ls"]])
        }

        func anotherWorkerAsks(_ id: String) {
            send("PermissionRequest", id, agent: "codex",
                 ["agent_id": "\(id)-second", "turn_id": "turn", "tool_name": "Bash",
                  "tool_input": ["command": "git push", "sandbox_permissions": "require_escalated"]])
        }

        func workerQuestion(_ id: String) {
            send("PermissionRequest", id, agent: "codex",
                 ["agent_id": "\(id)-worker", "turn_id": "turn", "tool_name": "AskUserQuestion", "tool_use_id": "ask",
                  "tool_input": ["questions": [["question": "Which fixture?"]]]])
        }

        func failure(_ id: String) {
            send("SessionStart", id)
            send("UserPromptSubmit", id, ["prompt": "go"])
            send("StopFailure", id, ["error": "Rate limited"])
        }

        func permissionAfterAFailure(_ id: String) {
            send("SessionStart", id, agent: "codex")
            send("PreToolUse", id, agent: "codex",
                 ["agent_id": "\(id)-worker", "turn_id": "turn", "tool_name": "Bash", "tool_input": ["command": "ls"]])
            send("StopFailure", id, agent: "codex", ["turn_id": "turn", "error": "Rate limited"])
            send("PermissionRequest", id, agent: "codex",
                 ["agent_id": "\(id)-worker", "turn_id": "turn", "tool_name": "Bash",
                  "tool_input": ["command": "git fetch", "sandbox_permissions": "require_escalated"]])
        }

        /// A worker that asks before Codex has named its parent and is then found to be `root`'s, which is
        /// how a review in the parent's row can go stale.
        func transferredReview(to root: String, drain: () -> Void) throws {
            send("SessionStart", root, agent: "codex")
            drain()
            let worker = "20202020-2020-2020-2020-202020202020"
            let folder = store.codexHome.appendingPathComponent("sessions")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let rollout = folder.appendingPathComponent("rollout-\(worker).jsonl")
            send("PermissionRequest", worker, agent: "codex",
                 ["agent_id": worker, "transcript_path": rollout.path, "tool_name": "Read", "tool_use_id": "read"])
            let source = ["subagent": ["thread_spawn": ["parent_thread_id": root, "depth": 1]]]
            var record = try JSONSerialization.data(withJSONObject:
                ["type": "session_meta", "payload": ["id": worker, "source": source]])
            record.append(UInt8(ascii: "\n"))
            try record.write(to: rollout)
            drain()
        }

        func finished(_ id: String) {
            working(id)
            send("Stop", id)
        }

        func working(_ id: String) {
            send("SessionStart", id)
            send("UserPromptSubmit", id, ["prompt": "go"])
        }

        func started(_ id: String) { send("SessionStart", id) }

        func end(_ id: String) { send("SessionEnd", id) }

        /// A Codex session asking from its main thread and from a subagent at once.
        func requestBesideAWorkerPermission(_ id: String) {
            send("SessionStart", id, agent: "codex")
            send("PermissionRequest", id, agent: "codex",
                 ["turn_id": "turn", "tool_name": "Read", "tool_input": ["file_path": "/project/Package.swift"]])
            send("PermissionRequest", id, agent: "codex",
                 ["agent_id": "\(id)-worker", "turn_id": "turn", "tool_name": "Bash",
                  "tool_input": ["command": "git fetch", "sandbox_permissions": "require_escalated"]])
        }

        func answerMainRequest(_ id: String) {
            send("PostToolUse", id, agent: "codex",
                 ["turn_id": "turn", "tool_name": "Read", "tool_input": ["file_path": "/project/Package.swift"]])
        }

        func isPendingReview(_ id: String) -> Bool {
            store.sessions[id].map { RowText.isPendingWorkerReview($0, localWaiting: []) } ?? false
        }

        func presses(_ cycle: inout WaitingSessionCycle, _ count: Int) -> [String] {
            (0..<count).compactMap { _ in cycle.next(in: store.ordered)?.id }
        }
    }

    enum NeedsThePerson: CaseIterable { case permission, plan, question, failure }

    @Test(arguments: NeedsThePerson.allCases)
    func aNewerRequestOrFailureListsAboveAnOlderPendingReview(kind: NeedsThePerson) throws {
        let rig = Sessions()
        rig.pendingReview("review")
        switch kind {
        case .permission: rig.request("newer")
        case .plan: rig.request("newer", "ExitPlanMode", ["plan": "1. Test it"])
        case .question: rig.question("newer")
        case .failure: rig.failure("newer")
        }
        try #require(rig.isPendingReview("review"))
        let newer = try #require(rig.store.sessions["newer"])
        switch kind {
        case .permission: #expect(newer.attention?.kind == .permission)
        case .plan: #expect(newer.attention?.kind == .plan)
        case .question: #expect(newer.attention?.kind == .question)
        case .failure: #expect(newer.phase == .error)
        }
        #expect(rig.ids == ["newer", "review"])
    }

    @Test func theListPutsRequestsThenFailuresThenPendingReviewsAndKeepsStartOrderWithinEach() {
        let rig = Sessions()
        rig.started("new")
        rig.working("busy")
        rig.finished("done")
        rig.pendingReview("review-a")
        rig.failure("failed-a")
        rig.pendingReview("review-b")
        rig.request("first")
        rig.failure("failed-b")
        rig.question("second")
        #expect(rig.ids == ["first", "second", "failed-a", "failed-b", "review-a", "review-b", "done", "busy", "new"])
    }

    /// The row still reads as needing the person, but it is a failure, not a request to answer.
    @Test func aFailedRowWithAWorkerPermissionSortsWithTheFailures() throws {
        let rig = Sessions()
        rig.permissionAfterAFailure("failed")
        rig.request("direct")
        let failed = try #require(rig.store.sessions["failed"])
        try #require(failed.phase == .attention && failed.phaseForDisplay == .error)
        #expect(rig.ids == ["direct", "failed"])
    }

    @Test func aStaleWorkerPermissionStillListsBelowARequest() throws {
        var jobs: [() -> Void] = []
        let rig = Sessions(SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { jobs.append($0) }))
        rig.store.codexSpoolDirectory = rig.store.codexHome.appendingPathComponent("spool")
        try rig.transferredReview(to: "root") { while !jobs.isEmpty { jobs.removeFirst()() } }
        let later = Date().addingTimeInterval(AgentSession.subagentExpiry + 60)
        rig.store.clock = { later }
        rig.store.prune(now: later, alive: { _ in false })
        rig.request("direct")
        let review = try #require(rig.store.sessions["root"])
        try #require(review.hasOnlyCodexWorkerPermissions && review.possiblyStaleApproval)
        #expect(rig.ids == ["direct", "root"])
    }

    @Test func theShortcutTakesRequestsFirstAndReachesEachWaitingSessionOncePerRound() {
        let rig = Sessions()
        rig.pendingReview("review-a")
        rig.failure("failed")
        rig.pendingReview("review-b")
        rig.request("direct")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 7)
                == ["direct", "review-a", "review-b", "direct", "review-a", "review-b", "direct"])
    }

    @Test func twoPendingReviewsAreTakenOldestFirstAndWrap() {
        let rig = Sessions()
        rig.pendingReview("review-a")
        rig.pendingReview("review-b")
        var cycle = WaitingSessionCycle()
        #expect(rig.ids == ["review-a", "review-b"])
        #expect(rig.presses(&cycle, 3) == ["review-a", "review-b", "review-a"])
    }

    @Test func theRoundCarriesOnWhenThePreviousSessionHasGone() {
        let rig = Sessions()
        rig.pendingReview("review")
        rig.request("first")
        rig.request("second")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 2) == ["first", "second"])
        rig.end("second")
        #expect(rig.presses(&cycle, 3) == ["review", "first", "review"])
    }

    @Test func aSessionThatDropsToAPendingReviewDoesNotCarryTheRoundPastARequest() throws {
        let rig = Sessions()
        rig.requestBesideAWorkerPermission("a")
        rig.request("b")
        rig.pendingReview("c")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["a"])
        rig.answerMainRequest("a")
        try #require(rig.isPendingReview("a"))
        #expect(rig.ids == ["b", "a", "c"])
        #expect(rig.presses(&cycle, 3) == ["b", "c", "b"])
    }

    @Test func aSessionThatAsksAgainIsTakenBeforeAPendingReviewNotYetVisited() throws {
        let rig = Sessions()
        rig.request("asker")
        rig.pendingReview("review")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["asker"])
        rig.answer("asker")
        try #require(rig.store.sessions["asker"]?.phase == .working)
        rig.ask("asker", "swift test")
        #expect(rig.presses(&cycle, 2) == ["asker", "review"])
    }

    @Test func aVisitedPendingReviewThatBecomesAQuestionIsTakenAgainFirst() throws {
        let rig = Sessions()
        rig.pendingReview("a")
        rig.pendingReview("b")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["a"])
        rig.workerQuestion("a")
        try #require(!rig.isPendingReview("a"))
        #expect(rig.presses(&cycle, 2) == ["a", "b"])
    }

    @Test(arguments: [false, true])
    func aSecondPermissionInTheSameWaitDoesNotPullTheRoundBack(fromWorker: Bool) throws {
        let rig = Sessions()
        if fromWorker { rig.pendingReview("a") } else { rig.request("a") }
        rig.pendingReview("b")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["a"])
        let before = try #require(rig.store.sessions["a"])
        if fromWorker { rig.anotherWorkerAsks("a") } else { rig.ask("a", "swift test") }
        try #require(rig.store.sessions["a"] != before)
        #expect(rig.presses(&cycle, 2) == ["b", "a"])
    }

    private func turn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func controller(card: String?) async throws -> (IslandAimTests.Rig, Sessions) {
        let rig = try await IslandAimTests.Rig(sessions: [], expanded: false)
        let sessions = Sessions(rig.store)
        var requests = card.map { [workerReviewCard($0)] } ?? []
        rig.controller.approvals = LocalApprovals(requests: { requests },
                                                  handBack: { id in requests.removeAll { $0.sessionID == id } })
        return (rig, sessions)
    }

    @Test(arguments: [true, false])
    func theShortcutTreatsAPendingReviewWithALiveCardAsARequest(hasCard: Bool) async throws {
        let (rig, sessions) = try await controller(card: hasCard ? "review-b" : nil)
        sessions.pendingReview("review-a")
        sessions.failure("failed")
        sessions.pendingReview("review-b")
        rig.controller.approvalsChanged()
        rig.controller.jumpToNextWaitingSession()
        await turn()
        #expect(rig.jumps.value == [hasCard ? "review-b" : "review-a"])
    }

    @Test(arguments: [true, false])
    func thePeekStillTakesTheOlderOfTwoRequestsWhenOneIsALiveWorkerCard(hasCard: Bool) async throws {
        let (rig, sessions) = try await controller(card: hasCard ? "review" : nil)
        sessions.pendingReview("review")
        sessions.request("direct")
        rig.controller.approvalsChanged()
        #expect(rig.controller.preferredPeekSubject() == .session(hasCard ? "review" : "direct"))
    }

    @Test(arguments: [true, false])
    func thePeekThatFollowsStillTakesTheOlderRequestWhenItIsALiveWorkerCard(hasCard: Bool) async throws {
        let (rig, sessions) = try await controller(card: hasCard ? "review" : nil)
        sessions.pendingReview("review")
        sessions.request("direct")
        sessions.finished("done")
        rig.controller.approvalsChanged()
        let done = try #require(rig.store.sessions["done"])
        let expected = PeekSubject.session(hasCard ? "review" : "direct")
        func peek(on id: String) {
            rig.ui.mode = .peek
            rig.ui.peekSubject = .session(id)
            rig.ui.peekSince = .distantPast
        }

        peek(on: "done")
        rig.controller.transition(done, from: .working)
        #expect(rig.ui.peekSubject == expected, "the shown alert changed")

        peek(on: "gone")
        rig.controller.reconcilePeek(after: "gone")
        #expect(rig.ui.peekSubject == expected, "the shown session went away")
    }

    @Test(arguments: [true, false])
    func theFrozenListMeasuresALiveWorkerCardAsARequest(hasCard: Bool) async throws {
        let (rig, sessions) = try await controller(card: hasCard ? "review" : nil)
        let detail = rig.ui.appearance.preferences.detail
        sessions.pendingReview("review")
        let review = try #require(rig.store.sessions["review"])
        func fit(_ session: AgentSession, waiting: Set<String>) -> SessionRowLayout.Fit? {
            GlanceRows([session], detail: detail, frozen: nil, now: .now, localWaiting: waiting).layouts["review"]?.fit
        }
        // A title long enough that the "Permission" caption changes how it fits.
        let title = try #require((1...24).lazy.map { String(repeating: "release ", count: $0) + "end" }.first { title in
            var titled = review
            titled.title = title
            return fit(titled, waiting: ["review"]) != fit(titled, waiting: [])
        })
        rig.store.ingest(agentEnvelope("SessionStart", session: "review", agent: "codex",
                                       ts: Date().timeIntervalSince(t0) + 10,
                                       extra: ["source": "compact", "session_title": title]))
        let titled = try #require(rig.store.sessions["review"])
        try #require(titled.hasOnlyCodexWorkerPermissions)
        try #require(fit(titled, waiting: ["review"]) != fit(titled, waiting: []))

        rig.controller.approvalsChanged()
        rig.controller.set(.expanded, opener: .click)
        rig.point(rig.centre, 20)
        let frozen = try #require(rig.ui.frozen)
        #expect(frozen.sessionFits["review"] == fit(titled, waiting: hasCard ? ["review"] : []))
    }
}

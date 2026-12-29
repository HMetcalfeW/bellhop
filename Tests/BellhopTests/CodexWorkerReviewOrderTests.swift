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

/// SplitMix64: a fixed seed gives the same run of asks and presses every time.
private struct PressDice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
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

        func answer(_ id: String, _ command: String = "ls") {
            send("PostToolUse", id, ["tool_name": "Bash", "tool_input": ["command": command]])
        }

        private func workerCommand(_ id: String) -> [String: Any] {
            ["agent_id": "\(id)-worker", "turn_id": "turn", "tool_name": "Bash",
             "tool_input": ["command": "git fetch", "sandbox_permissions": "require_escalated"]]
        }

        func workerCommandRan(_ id: String) { send("PostToolUse", id, agent: "codex", workerCommand(id)) }

        func workerAsks(_ id: String) { send("PermissionRequest", id, agent: "codex", workerCommand(id)) }

        /// Clears the open request and asks once more, which starts a new wait.
        func asksAgain(_ id: String) {
            answer(id)
            ask(id, "ls")
        }

        func workerAsksAgain(_ id: String) {
            workerCommandRan(id)
            workerAsks(id)
        }

        func mainTurnFails(_ id: String) {
            send("StopFailure", id, agent: "codex", ["turn_id": "turn", "error": "Rate limited"])
        }

        func markForFollowUp(_ id: String) {
            guard let context = store.sessionContext(for: id) else { return }
            store.setFollowUp(true, for: id, context: context)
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

        func workerQuestionAnswered(_ id: String) {
            send("PostToolUse", id, agent: "codex",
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
            mainTurnFails(id)
            workerAsks(id)
        }

        /// A worker that asks before Codex has named its parent and is then found to be `root`'s, which is
        /// how a review in the parent's row can go stale.
        func transferredReview(to root: String, mainTurnFailed: Bool = false, drain: () -> Void) throws {
            startedCodex(root)
            if mainTurnFailed { mainTurnFails(root) }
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

        func startedCodex(_ id: String) { send("SessionStart", id, agent: "codex") }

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

        /// `cards` names the sessions with a live approval card.
        func presses(_ cycle: inout WaitingSessionCycle, _ count: Int, cards: Set<String> = []) -> [String] {
            (0..<count).compactMap { _ in
                cycle.next(in: store.ordered(localWaiting: cards), localWaiting: cards)?.id
            }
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

    @Test func theShortcutTakesRequestsFirstAndReachesEachWaitingSessionInTurn() {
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

    @Test func theShortcutCarriesOnWhenThePreviousSessionHasGone() {
        let rig = Sessions()
        rig.pendingReview("review")
        rig.request("first")
        rig.request("second")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 2) == ["first", "second"])
        rig.end("second")
        #expect(rig.presses(&cycle, 3) == ["review", "first", "review"])
    }

    @Test func aSessionThatDropsToAPendingReviewDoesNotCarryTheShortcutPastARequest() throws {
        let rig = Sessions()
        rig.requestBesideAWorkerPermission("a")
        rig.request("b")
        rig.pendingReview("c")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["a"])
        rig.answerMainRequest("a")
        try #require(rig.isPendingReview("a"))
        #expect(rig.ids == ["b", "a", "c"])
        #expect(rig.presses(&cycle, 3) == ["b", "c", "a"])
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

    /// The card moves no alert time. The second press shows that the session, once visited for it, gives way.
    @Test func aVisitedPendingReviewThatGetsALiveCardIsTakenBeforeTheNewReviews() throws {
        let rig = Sessions()
        ["a", "b", "c"].forEach { rig.pendingReview($0) }
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 2) == ["a", "b"])
        let before = try #require(rig.store.sessions["a"]).peekAlertSince
        rig.anotherWorkerAsks("a")
        try #require(rig.store.sessions["a"]?.peekAlertSince == before)
        #expect(rig.presses(&cycle, 2, cards: ["a"]) == ["a", "c"])
    }

    /// `b` is visited before `a`, so `b` comes first again unless `a` counts as new.
    @Test(arguments: [false, true])
    func aVisitedRequestLeftAsAPendingReviewIsNotNew(answered: Bool) throws {
        let rig = Sessions()
        ["b", "a", "c"].forEach { rig.pendingReview($0) }
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["b"])
        // Either a worker's question, answered below, or a live card, gone below.
        if answered { rig.workerQuestion("a") }
        let cards: Set<String> = answered ? [] : ["a"]
        #expect(rig.presses(&cycle, 2, cards: cards) == ["a", "c"])
        if answered { rig.workerQuestionAnswered("a") }
        try #require(rig.isPendingReview("a"))
        #expect(rig.presses(&cycle, 1) == ["b"])
    }

    @Test func aLiveCardThatComesBackIsNewAgain() {
        let rig = Sessions()
        ["a", "b", "c"].forEach { rig.pendingReview($0) }
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1, cards: ["a"]) == ["a"])
        #expect(rig.presses(&cycle, 1) == ["b"])
        #expect(rig.presses(&cycle, 1, cards: ["a"]) == ["a"])
    }

    @Test(arguments: [false, true])
    func aSecondPermissionInTheSameWaitDoesNotPullTheShortcutBack(fromWorker: Bool) throws {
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

    /// An older Codex names a worker only by its rollout. A question of it that arrives after a later
    /// command of that worker is dated by the main thread's last event, before the wait already visited.
    @Test func aNewQuestionDatedBeforeTheVisitedWaitIsStillNew() throws {
        let rig = Sessions()
        func send(_ name: String, _ session: String, at ts: Double, agent: String = "codex", _ extra: [String: Any]) {
            rig.store.ingest(agentEnvelope(name, session: session, agent: agent, ts: ts, extra: extra))
        }
        func worker(_ fields: [String: Any]) -> [String: Any] {
            fields.merging(["turn_id": "turn", "transcript_path": codexWorkerThread]) { $1 }
        }
        func question(_ id: String) -> [String: Any] { worker(askQuestion.merging(["tool_use_id": id]) { $1 }) }
        send("SessionStart", "s", at: 5, [:])
        send("UserPromptSubmit", "s", at: 5, ["prompt": "go", "turn_id": "turn"])
        send("PermissionRequest", "s", at: 20, question("q1"))
        send("PreToolUse", "b", at: 21, agent: "claude", askQuestion)
        send("PreToolUse", "c", at: 22, agent: "claude", askQuestion)
        var cycle = WaitingSessionCycle()
        try #require(rig.presses(&cycle, 5) == ["s", "b", "c", "s", "b"])

        send("PostToolUse", "s", at: 25, question("q1"))
        send("PreToolUse", "s", at: 30, worker(["tool_name": "Bash", "tool_input": ["command": "ls"]]))
        send("PermissionRequest", "s", at: 29, question("q2"))
        try #require(try #require(rig.store.sessions["s"]).peekAlertSince < at(20))

        #expect(rig.presses(&cycle, 1) == ["s"])
    }

    @Test func theShortcutTakesUnchangedWaitsInTurn() {
        let rig = Sessions()
        rig.request("a")
        rig.request("b")
        rig.pendingReview("c")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 6) == ["a", "b", "c", "a", "b", "c"])
    }

    @Test(arguments: [(["b"], ["a", "b", "a", "b", "a"]), (["b", "d"], ["a", "b", "d", "a", "b", "a", "d"])])
    func aSessionThatKeepsAskingDoesNotHoldTheShortcutFromTheOthers(others: [String], expected: [String]) throws {
        let rig = Sessions()
        rig.request("a")
        others.forEach { rig.request($0) }
        var cycle = WaitingSessionCycle()
        var command = "ls"
        var visits = rig.presses(&cycle, 1)
        for press in 1..<expected.count {
            rig.answer("a", command)
            try #require(rig.store.sessions["a"]?.phase == .working)
            command = "swift test \(press)"
            rig.ask("a", command)
            visits += rig.presses(&cycle, 1)
        }
        #expect(visits == expected)
    }

    @Test func aPendingReviewThatKeepsAskingTakesTurnsWithTheOther() throws {
        let rig = Sessions()
        rig.pendingReview("a")
        rig.pendingReview("b")
        var cycle = WaitingSessionCycle()
        var visits = rig.presses(&cycle, 1)
        for _ in 1..<4 {
            rig.workerCommandRan("a")
            rig.workerAsks("a")
            try #require(rig.isPendingReview("a"))
            visits += rig.presses(&cycle, 1)
        }
        #expect(visits == ["a", "b", "a", "b"])
    }

    /// A session that stopped waiting is forgotten, so it comes back as one never visited.
    @Test func aSessionThatReturnsComesBeforeOneVisitedSinceItsLastVisit() {
        let rig = Sessions()
        rig.request("asker")
        rig.request("returner")
        rig.request("other")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 2) == ["asker", "returner"])
        rig.answer("returner")
        #expect(rig.presses(&cycle, 1) == ["other"])
        rig.answer("asker")
        rig.ask("asker", "swift test")
        rig.ask("returner", "swift build")
        #expect(rig.presses(&cycle, 1) == ["returner"])
    }

    @Test func aPendingReviewThatAsksAgainWaitsForOneNotYetVisited() throws {
        let rig = Sessions()
        rig.pendingReview("a")
        rig.pendingReview("b")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 1) == ["a"])
        rig.workerCommandRan("a")
        try #require(rig.store.sessions["a"]?.phase != .attention)
        rig.workerAsks("a")
        try #require(rig.isPendingReview("a"))
        #expect(rig.presses(&cycle, 2) == ["b", "a"])
    }

    @Test func aReviewThatAsksAgainBeforeEveryPressTakesTurnsWithAVisitedRequest() throws {
        let rig = Sessions()
        rig.request("q")
        rig.pendingReview("r")
        var cycle = WaitingSessionCycle()
        var visits = rig.presses(&cycle, 2)
        for _ in 0..<3 {
            let before = try #require(rig.store.sessions["r"]).peekAlertSince
            rig.workerAsksAgain("r")
            try #require(rig.isPendingReview("r"))
            try #require(rig.store.sessions["r"]?.peekAlertSince != before)
            visits += rig.presses(&cycle, 1)
        }
        #expect(visits == ["q", "r", "q", "r", "q"])
    }

    @Test func aReviewThatKeepsAskingDoesNotHoldTheShortcutFromAVisitedRequest() throws {
        let rig = Sessions()
        rig.request("q")
        rig.pendingReview("r1")
        rig.pendingReview("r2")
        var cycle = WaitingSessionCycle()
        #expect(rig.presses(&cycle, 3) == ["q", "r1", "r2"])
        var visits: [String] = []
        for _ in 0..<5 {
            rig.workerAsksAgain("r2")
            try #require(rig.isPendingReview("r2"))
            visits += rig.presses(&cycle, 1)
        }
        #expect(visits == ["q", "r2", "r1", "r2", "q"])
    }

    @Test func aRequestThatAsksAgainComesBeforeANewReviewUntilItStops() throws {
        let rig = Sessions()
        rig.request("asker")
        rig.pendingReview("review")
        var cycle = WaitingSessionCycle()
        var visits = rig.presses(&cycle, 1)
        for _ in 0..<2 {
            let before = try #require(rig.store.sessions["asker"]).peekAlertSince
            rig.asksAgain("asker")
            try #require(rig.store.sessions["asker"]?.peekAlertSince != before)
            visits += rig.presses(&cycle, 1)
        }
        visits += rig.presses(&cycle, 1)
        #expect(visits == ["asker", "asker", "asker", "review"])
    }

    @Test(arguments: [false, true])
    func theOnlyWaitingSessionIsReturnedEachTimeItAsks(fromWorker: Bool) throws {
        let rig = Sessions()
        if fromWorker { rig.pendingReview("a") } else { rig.request("a") }
        var cycle = WaitingSessionCycle()
        var visits = rig.presses(&cycle, 2)
        for _ in 0..<2 {
            let before = try #require(rig.store.sessions["a"]).peekAlertSince
            if fromWorker { rig.workerAsksAgain("a") } else { rig.asksAgain("a") }
            try #require(rig.store.sessions["a"]?.peekAlertSince != before)
            visits += rig.presses(&cycle, 1)
        }
        #expect(visits == ["a", "a", "a", "a"])
    }

    @Test(arguments: [UInt64(1), 2, 3], [false, true])
    func randomAsksAndClearsOnlySendTheShortcutBackForANewRequest(seed: UInt64, liveCards: Bool) throws {
        let rig = Sessions()
        // Cards have their own dice, so a seed asks and presses alike with and without them.
        var dice = PressDice(state: seed), cardDice = PressDice(state: ~seed)
        let requests = ["request-a", "request-b"], reviews = ["review-a", "review-b"]
        var cards: Set<String> = []
        func isRequest(_ id: String) -> Bool { requests.contains(id) || cards.contains(id) }
        requests.forEach { rig.request($0) }
        reviews.forEach { rig.pendingReview($0) }
        var cycle = WaitingSessionCycle()
        var waiting = Set(requests + reviews)
        // The wait each session is on, and the one it was visited for.
        var wait = Dictionary(uniqueKeysWithValues: waiting.map { ($0, 0) })
        var visited: [String: (wait: Int, review: Bool)] = [:]
        var last: String?
        var keptFromGoingBack = 0, wentBack = 0, newRequestPresses = 0, newByCard = 0
        for step in 0..<1_000 {
            // Half the asks and clears hit the session just visited, which is where the rule is narrowest.
            let any = try #require((requests + reviews).randomElement(using: &dice))
            let id = Bool.random(using: &dice) ? last ?? any : any
            let roll = Int.random(in: 0..<4, using: &dice)
            if liveCards, Int.random(in: 0..<4, using: &cardDice) == 0,
               let review = reviews.filter(waiting.contains).randomElement(using: &cardDice) {
                cards.formSymmetricDifference([review])
            }
            if roll >= 2 {
                let clears = waiting.contains(id)
                if clears {
                    if reviews.contains(id) { rig.workerCommandRan(id) } else { rig.answer(id) }
                    waiting.remove(id)
                    cards.remove(id)
                }
                // A 2 clears a waiting session or asks for an idle one. A 3 always ends on a new wait.
                if roll == 3 || !clears {
                    if reviews.contains(id) { rig.workerAsks(id) } else { rig.ask(id, "ls") }
                    waiting.insert(id)
                    wait[id, default: 0] += 1
                }
                continue
            }
            try #require(Set(rig.store.ordered.filter { $0.phase == .attention }.map(\.id)) == waiting)
            try #require(reviews.allSatisfy { !waiting.contains($0) || rig.isPendingReview($0) })
            visited = visited.filter { waiting.contains($0.key) }
            for id in waiting where !isRequest(id) { visited[id]?.review = true }
            let others = waiting.filter { $0 != last }
            let new = waiting.filter { visited[$0]?.wait != wait[$0] || visited[$0]?.review == true && isRequest($0) }
            let aRequestIsNew = new.contains(where: isRequest)
            // Only a new request with no other request beside it may be returned to while another session waits.
            let mayGoBack = last.map { new.contains($0) && isRequest($0) } == true
                && !others.contains(where: isRequest)
            let next = cycle.next(in: rig.store.ordered(localWaiting: cards), localWaiting: cards)?.id
            if waiting.isEmpty {
                #expect(next == nil, "step \(step)")
            } else {
                let chosen = try #require(next, "step \(step)")
                #expect(waiting.contains(chosen), "step \(step)")
                if !others.isEmpty {
                    #expect((chosen == last) == mayGoBack, "step \(step)")
                    if mayGoBack { wentBack += 1 }
                    if let last, new.contains(last), !mayGoBack { keptFromGoingBack += 1 }
                }
                if aRequestIsNew {
                    newRequestPresses += 1
                    #expect(isRequest(chosen), "step \(step)")
                }
                if new.contains(where: { cards.contains($0) && visited[$0]?.wait == wait[$0] }) { newByCard += 1 }
                visited[chosen] = (wait[chosen, default: 0], !isRequest(chosen))
            }
            last = next
        }
        #expect(keptFromGoingBack > 0, "the run never had the last visited ask again")
        #expect(wentBack > 0, "the run never reached the exception")
        #expect(newRequestPresses > 0, "the run never had a new request")
        #expect(!liveCards || newByCard > 0, "the run never had a card make a visited review new")
    }

    @Test func shareCountsOnlyCountsAFailedSessionWithAWorkerPermissionOpen() throws {
        let rig = Sessions()
        rig.permissionAfterAFailure("failed")
        rig.failure("plain")
        let failed = try #require(rig.store.sessions["failed"])
        try #require(failed.phase == .attention && failed.phaseForDisplay == .error)
        #expect(IslandPrivacySummary(rig.store.ordered, localWaiting: []).pendingCount == 1)
    }

    @Test func shareCountsOnlyLeavesOutAStalePermissionBehindAFailure() throws {
        var jobs: [() -> Void] = []
        let rig = Sessions(SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { jobs.append($0) }))
        rig.store.codexSpoolDirectory = rig.store.codexHome.appendingPathComponent("spool")
        try rig.transferredReview(to: "root", mainTurnFailed: true) { while !jobs.isEmpty { jobs.removeFirst()() } }
        let later = Date().addingTimeInterval(AgentSession.subagentExpiry + 60)
        rig.store.clock = { later }
        rig.store.prune(now: later, alive: { _ in false })
        let failed = try #require(rig.store.sessions["root"])
        try #require(failed.isFailedBehindWorkerPermission && failed.possiblyStaleApproval)
        #expect(IslandPrivacySummary(rig.store.ordered, localWaiting: []).pendingCount == 0)
    }

    @Test func aFailedRowWithALiveWorkerCardSortsAsARequest() throws {
        let rig = Sessions()
        rig.permissionAfterAFailure("failed")
        rig.request("direct")
        let failed = try #require(rig.store.sessions["failed"])
        try #require(failed.phaseForDisplay == .error)
        #expect(rig.store.ordered(localWaiting: ["failed"]).map(\.id) == ["failed", "direct"])
        #expect(rig.ids == ["direct", "failed"])
    }

    @Test func aWorkersOpenQuestionKeepsItsLaterPermissionFromBeingAPendingReview() throws {
        let rig = Sessions()
        rig.startedCodex("a")
        rig.workerQuestion("a")
        rig.workerAsks("a")
        let session = try #require(rig.store.sessions["a"])
        try #require(session.openQuestions != nil && session.attention?.kind == .permission)
        #expect(!session.hasOnlyCodexWorkerPermissions)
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
    func theShortcutTakesALiveWorkerCardNotYetVisitedBeforeARequestAskingAgain(hasCard: Bool) async throws {
        let (rig, sessions) = try await controller(card: hasCard ? "review" : nil)
        sessions.request("asker")
        sessions.pendingReview("review")
        rig.controller.approvalsChanged()
        rig.controller.jumpToNextWaitingSession()
        await turn()
        sessions.answer("asker")
        sessions.ask("asker", "swift test")
        rig.controller.jumpToNextWaitingSession()
        await turn()
        #expect(rig.jumps.value == ["asker", hasCard ? "review" : "asker"])
    }

    /// These tests are about the open island's rows, so no peek comes first.
    private func silenceAlerts(_ rig: IslandAimTests.Rig) {
        rig.store.onTransition = nil
        rig.store.onWorkerReviewEscalation = nil
    }

    /// The rows from the top of the open island.
    private func drawnRows(_ rig: IslandAimTests.Rig) -> [TargetFrame] {
        rig.ui.targets.filter { if case .jump = $0.target { true } else { false } }
            .sorted { $0.rect.minY < $1.rect.minY }
    }

    private func sessionIDs(_ targets: [IslandTarget]) -> [String] {
        targets.compactMap { if case .jump(let id) = $0 { id } else { nil } }
    }

    @Test(arguments: [true, false])
    func theDrawnRowsAndTheKeysShareOneOrderWithALiveWorkerCard(hasCard: Bool) async throws {
        let (rig, sessions) = try await controller(card: hasCard ? "review-b" : nil)
        silenceAlerts(rig)
        sessions.pendingReview("review-a")
        sessions.failure("failed")
        sessions.pendingReview("review-b")
        for id in ["review-a", "failed", "review-b"] { sessions.markForFollowUp(id) }
        rig.controller.approvalsChanged()
        try #require(rig.ui.mode == .collapsed)
        rig.controller.set(.expanded, opener: .click)
        try await rig.settleHops("three rows") { drawnRows(rig).count == 3 }
        try await rig.settleStable()

        let expected = hasCard ? ["review-b", "failed", "review-a"] : ["failed", "review-a", "review-b"]
        #expect(sessionIDs(drawnRows(rig).map(\.target)) == expected)
        #expect(sessionIDs(rig.controller.keyRows()) == expected)
        #expect(rig.ui.resolveFinderSelection?("is:follow-up") == .jump(expected[0]))
        rig.controller.handle(.jumpIndex(0))
        await turn()
        #expect(rig.jumps.value == [expected[0]])
    }

    @Test func theRowsStayUnderThePointerWhenALiveWorkerCardGoes() async throws {
        let (rig, sessions) = try await controller(card: "review-b")
        silenceAlerts(rig)
        sessions.pendingReview("review-a")
        sessions.failure("failed")
        sessions.pendingReview("review-b")
        rig.controller.approvalsChanged()
        try #require(rig.ui.mode == .collapsed)
        rig.controller.set(.expanded, opener: .click)
        try await rig.settleHops("three rows") { drawnRows(rig).count == 3 }
        try await rig.settleStable()
        let held = ["review-b", "failed", "review-a"]
        #expect(sessionIDs(drawnRows(rig).map(\.target)) == held)
        let first = try #require(drawnRows(rig).first).rect
        rig.point(first.midX, first.midY)
        try #require(rig.ui.frozen != nil)

        rig.controller.approvals.handBack("review-b")
        rig.controller.approvalsChanged()
        try #require(rig.ui.approval.waiting.isEmpty)
        try await rig.settleStable()
        #expect(sessionIDs(drawnRows(rig).map(\.target)) == held)
        #expect(sessionIDs(rig.controller.keyRows()) == held)

        let top = try #require(drawnRows(rig).first)
        rig.point(top.rect.midX, top.rect.midY)
        rig.clock.value += 5
        rig.click(top.rect.midX, top.rect.midY, at: rig.clock.value)
        await turn()
        #expect(top.target == .jump("review-b") && rig.jumps.value == ["review-b"])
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

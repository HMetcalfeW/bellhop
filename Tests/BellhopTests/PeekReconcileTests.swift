import AppKit
import Foundation
import Testing
@testable import Bellhop

/// Hook events in, peeks out: a `SessionStore` feeding an `IslandController` with no panel and a
/// player that records instead of playing. `onRemove` is wired as the app does it.
@MainActor
private struct Rig {
    let store: SessionStore
    let controller: IslandController
    var jobs: Box<[() -> Void]>
    var jumps: Box<[AgentSession]>

    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    /// `holdMetadata` queues the store's background work until the test runs it.
    init(holdMetadata: Bool = false) {
        _ = TestEnv.support
        let jobs = Box<[() -> Void]>([])
        let jumps = Box<[AgentSession]>([])
        store = holdMetadata
            ? SessionStore(metadataWork: { jobs.value.append($0) }, metadataDelivery: { $0() })
            : SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        self.jobs = jobs
        self.jumps = jumps
        controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                      taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        // No wall-clock timer closes anything here (a peek's fuse is 3-6 s, the passive notice's 6 s):
        // on a slow machine those would fire mid-test. Tests read `peekFuseArmed` or fire a close themselves.
        controller.scheduleClose = { _, _ in }
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
        let settings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                          legacySound: { false })
        controller.soundStore = settings
        controller.soundLibrary = library
        controller.sounds = SoundPlayer(store: settings, library: library, output: RecordingOutput(), now: { 1000 })
        controller.runJump = { session, completion in
            jumps.value.append(session)
            completion(nil)
        }
        controller.connectStore()
        let controller = controller
        store.onRemove = { controller.reconcilePeek(after: $0) }
        controller.set(.collapsed, opener: .click)
    }

    func ask(_ id: String, at ts: Double) {
        store.ingest(agentEnvelope("PreToolUse", session: id, ts: ts, extra: askQuestion))
    }

    func fail(_ id: String, at ts: Double) {
        store.ingest(agentEnvelope("StopFailure", session: id, ts: ts, extra: ["error": "rate limited"]))
    }

    /// The question was answered: the session works again.
    func answer(_ id: String, at ts: Double) {
        store.ingest(agentEnvelope("PostToolUse", session: id, ts: ts, extra: askQuestion))
    }

    func start(_ id: String, agent: String = "claude", at ts: Double = 0) {
        store.ingest(agentEnvelope("SessionStart", session: id, agent: agent, ts: ts))
    }

    var peeked: String? { controller.ui.mode == .peek ? controller.ui.peekID : nil }

    /// One main-queue turn after everything already queued.
    func turn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }
}

// MARK: - The rule for what a peek covers

@MainActor
@Suite struct PeekFreshnessTests {
    private func sessions(_ build: (Rig) -> Void) -> [AgentSession] {
        let rig = Rig()
        build(rig)
        return rig.store.ordered
    }

    @Test func aFreshAlertCountsAndAnHoursOldOneDoesNot() throws {
        let all = sessions { rig in
            rig.ask("old", at: 1)
            rig.ask("new", at: 7200)  // two hours later
        }
        let shown = try #require(all.first { $0.id == "new" })
        #expect(PeekPolicy.peekCount(shown: shown, since: shown.phaseSince, in: all) == 1)
        let both = PeekPolicy.peekCount(shown: shown, since: at(0), in: all)
        #expect(both == 2, "an alert that began after the series started counts")
    }

    @Test func freshAlertsExcludeTheShownOneAndNonAlerts() {
        let all = sessions { rig in
            rig.ask("a", at: 10)
            rig.fail("b", at: 11)
            rig.start("c", at: 12)
            rig.store.ingest(agentEnvelope("Stop", session: "d", ts: 13))
        }
        let fresh = PeekPolicy.freshAlerts(in: all, since: at(10), excluding: "a")
        #expect(fresh.map(\.id) == ["b"])
        #expect(PeekPolicy.freshAlerts(in: all, since: at(11.5), excluding: "a").isEmpty)
        #expect(PeekPolicy.freshAlerts(in: all, since: at(10), excluding: "b").map(\.id) == ["a"])
    }

    @Test func aPeekOnAFinishCountsOne() throws {
        let all = sessions { rig in
            rig.ask("q", at: 1)
            rig.store.ingest(agentEnvelope("Stop", session: "done", ts: 2))
        }
        let done = try #require(all.first { $0.id == "done" })
        #expect(PeekPolicy.peekCount(shown: done, since: at(0), in: all) == 1)
    }

    @Test func theSeriesStartsAtTheFirstAlertAndEndsWhenTheIslandCloses() {
        let rig = Rig()
        rig.ask("a", at: 10)
        #expect(rig.controller.ui.peekSince == at(10))
        rig.fail("b", at: 11)  // joins the peek; the series keeps its start
        #expect(rig.controller.ui.peekSince == at(10))
        rig.controller.set(.collapsed)
        #expect(rig.controller.ui.peekSince == nil)
        rig.ask("c", at: 20)
        #expect(rig.controller.ui.peekSince == at(20), "a new series starts from the new alert")
    }
}

// MARK: - reconcilePeek

@MainActor
@Suite struct ReconcilePeekTests {
    @Test func resolvingTheShownAlertRePeeksAFreshOne() {
        let rig = Rig()
        rig.ask("a", at: 1)
        rig.fail("b", at: 2)  // newer, and less urgent than a question, so a stays shown
        #expect(rig.peeked == "a")
        let generation = rig.controller.ui.peekGeneration
        rig.answer("a", at: 3)
        #expect(rig.peeked == "b")
        #expect(rig.controller.ui.peekGeneration == generation + 1, "the new peek restarts the fuse")
    }

    @Test func anAlertThatWasWaitingBeforeThePeekSeriesIsNotRePeeked() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.ask("old", at: 1)  // seen in the open list, no peek
        #expect(rig.controller.ui.mode == .expanded)
        rig.controller.set(.collapsed)
        rig.ask("new", at: 7200)
        #expect(rig.peeked == "new")
        rig.answer("new", at: 7201)
        #expect(rig.controller.ui.mode == .collapsed, "the hours-old question is not announced again")
        #expect(rig.store.sessions["old"]?.phase == .attention)
    }

    @Test func aShownAlertDisplacedByAMoreUrgentOneComesBackWhenThatResolves() {
        let rig = Rig()
        rig.fail("e", at: 1)
        #expect(rig.peeked == "e")
        rig.ask("q", at: 2)  // a question replaces an error peek
        #expect(rig.peeked == "q")
        rig.answer("q", at: 3)
        #expect(rig.peeked == "e", "it began inside the series, so it is fresh")
    }

    @Test func aStaleQuestionNeverReturnsWhenALaterAlertChangesToAnError() {
        let rig = Rig()
        rig.ask("q1", at: 1)
        rig.ask("q2", at: 2)
        rig.controller.set(.collapsed)  // both announced and dismissed; they keep waiting in the list
        #expect(rig.controller.ui.peekSince == nil)
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "c", ts: 10, extra: ["prompt": "go"]))
        rig.store.ingest(agentEnvelope("Stop", session: "c", ts: 11))
        #expect(rig.peeked == "c", "the finish opens a new series")
        #expect(rig.controller.ui.peekSince == at(11))
        rig.fail("c", at: 12)  // the same session now errors: the peek is announced afresh
        #expect(rig.peeked == "c", "neither stale question takes the peek back")
        #expect(rig.controller.ui.peekSince == at(11), "and the series never starts earlier")
        #expect(PeekPolicy.peekCount(shown: rig.store.sessions["c"]!, since: rig.controller.ui.peekSince, in: rig.store.ordered) == 1)
        #expect(rig.store.sessions["q1"]?.phase == .attention && rig.store.sessions["q2"]?.phase == .attention)
    }

    @Test func aFreshQuestionStillTakesOverFromAnErrorOnTheSameSeries() {
        let rig = Rig()
        rig.fail("e", at: 1)
        rig.ask("q", at: 2)
        #expect(rig.peeked == "q")
        rig.fail("q", at: 3)  // the question turns into an error; no other question is fresh, e is the same rank
        #expect(rig.controller.ui.peekSince == at(1))
    }

    @Test func replacementOnlyConsidersFreshAlertsAndKeepsTheSeriesStart() {
        let rig = Rig()
        rig.ask("old", at: 1)
        rig.ask("fresh", at: 20)
        rig.fail("e", at: 30)
        let all = rig.store.ordered
        let changed = rig.store.sessions["e"]!
        #expect(PeekPolicy.replacement(for: changed, sessions: all, since: at(10)).id == "fresh")
        #expect(PeekPolicy.replacement(for: changed, sessions: all, since: at(25)).id == "e", "nothing fresh: the alert itself")
        #expect(PeekPolicy.replacement(for: changed, sessions: all, since: nil).id == "e", "defaults to the alert's own start")
    }

    @Test func resolvingAnAlertThatIsNotShownChangesNothing() {
        let rig = Rig()
        rig.ask("a", at: 1)
        rig.fail("b", at: 2)
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "b", ts: 3, extra: ["prompt": "retry"]))
        #expect(rig.peeked == "a")
    }

    @Test func withNothingFreshTheResolvedPeekClosesUnlessThePointerHoldsIt() {
        let closing = Rig()
        closing.ask("a", at: 1)
        closing.answer("a", at: 2)
        #expect(closing.controller.ui.mode == .collapsed)

        let held = Rig()
        held.ask("a", at: 1)
        held.controller.ui.hovering = true
        held.answer("a", at: 2)
        #expect(held.peeked == "a", "a peek under the pointer stays")
    }

    @Test func aReplacementShownWhileHoveredStartsPaused() {
        let rig = Rig()
        rig.ask("a", at: 1)
        rig.fail("b", at: 2)
        #expect(rig.controller.peekFuseArmed && !rig.controller.peekClock.isPaused)
        rig.controller.ui.hovering = true
        rig.answer("a", at: 3)
        #expect(rig.peeked == "b")
        #expect(rig.controller.peekClock.isPaused, "the pointer is on the island: the clock waits")
        #expect(!rig.controller.peekFuseArmed, "no close is scheduled while hovered")
    }

    @Test func aReplacementShownWhileNotHoveredRunsItsFuse() {
        let rig = Rig()
        rig.ask("a", at: 1)
        rig.fail("b", at: 2)
        rig.answer("a", at: 3)
        #expect(rig.peeked == "b")
        #expect(!rig.controller.peekClock.isPaused)
        #expect(rig.controller.peekFuseArmed)
    }
}

@MainActor
@Suite struct JumpRecoveryPeekTests {
    @Test func urgentPeekPreemptsPassiveRecovery() async {
        let rig = Rig()
        rig.start("source")
        rig.controller.runJump = { _, complete in complete(.tabUnavailable) }
        rig.controller.perform(.jump("source"))
        await rig.turn()
        #expect(rig.controller.ui.mode == .expanded)

        rig.ask("urgent", at: 1)
        #expect(rig.peeked == "urgent")
        #expect(rig.controller.ui.jumpRecovery == nil, "the peek replaced the notice for good")

        rig.answer("urgent", at: 2)
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.jumpRecovery == nil)
    }

    @Test func failedJumpWaitsForTheInterveningPeekToEnd() async throws {
        let rig = Rig()
        rig.start("source")
        var finish: ((JumpIssue?) -> Void)?
        rig.controller.runJump = { _, complete in finish = complete }
        rig.controller.perform(.jump("source"))
        await rig.turn()
        rig.ask("urgent", at: 1)
        let completeJump = try #require(finish)
        completeJump(.tabUnavailable)
        #expect(rig.peeked == "urgent")

        rig.answer("urgent", at: 2)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.jumpRecovery?.sessionID == "source")
    }
}

// MARK: - The peek's fuse

@MainActor
@Suite struct PeekFuseScheduleTests {
    private func scheduledFuse(_ rig: Rig, _ present: () -> Void) -> [(delay: TimeInterval, work: DispatchWorkItem)] {
        var scheduled: [(delay: TimeInterval, work: DispatchWorkItem)] = []
        rig.controller.scheduleClose = { scheduled.append(($0, $1)) }
        present()
        return scheduled
    }

    @Test func aQuestionAndAnErrorPeekForSixSecondsThenTheFuseCollapsesTheIsland() {
        for (name, present, phase) in [
            ("question", { (r: Rig) in r.ask("a", at: 1) }, Phase.attention),
            ("error", { (r: Rig) in r.fail("a", at: 1) }, Phase.error),
        ] {
            let rig = Rig()
            let scheduled = scheduledFuse(rig) { present(rig) }
            #expect(rig.peeked == "a", "\(name)")
            #expect(scheduled.map(\.delay) == [PeekClock.duration(for: phase)], "\(name)")
            #expect(scheduled.first?.delay == 6, "\(name)")
            scheduled.first?.work.perform()
            #expect(rig.controller.ui.mode == .collapsed, "\(name): the fuse closes the peek")
        }
    }

    @Test func aFinishedTurnPeeksForThreeSecondsAndTheFuseCollapsesTheIsland() {
        let rig = Rig()
        rig.start("a", at: 0)
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "a", ts: 1, extra: ["prompt": "go"]))
        let scheduled = scheduledFuse(rig) { rig.store.ingest(agentEnvelope("Stop", session: "a", ts: 2)) }
        #expect(rig.peeked == "a")
        #expect(scheduled.map(\.delay) == [PeekClock.duration(for: .yourTurn)])
        #expect(scheduled.first?.delay == 3)
        scheduled.first?.work.perform()
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aFuseThatFiresWhileThePointerHoldsThePeekChangesNothing() throws {
        let rig = Rig()
        let scheduled = scheduledFuse(rig) { rig.ask("a", at: 1) }
        let fuse = try #require(scheduled.first)
        rig.controller.ui.hovering = true
        fuse.work.perform()
        #expect(rig.peeked == "a")
    }
}

// MARK: - onRemove

@MainActor
@Suite struct RemovePeekTests {
    @Test func removingTheShownSessionRePeeksAFreshAlert() {
        let rig = Rig()
        rig.ask("a", at: 1)
        rig.fail("b", at: 2)
        rig.store.remove("a")
        #expect(rig.peeked == "b")
    }

    @Test func removingTheShownSessionWithNothingFreshCollapsesEvenUnderThePointer() {
        let alone = Rig()
        alone.ask("a", at: 1)
        alone.controller.ui.hovering = true
        alone.store.remove("a")
        #expect(alone.controller.ui.mode == .collapsed, "there is no row left to hold open")

        let stale = Rig()
        stale.controller.set(.expanded, opener: .click)
        stale.ask("old", at: 1)
        stale.controller.set(.collapsed)
        stale.ask("new", at: 7200)
        stale.store.remove("new")
        #expect(stale.controller.ui.mode == .collapsed)
        #expect(stale.store.sessions["old"] != nil)
    }

    @Test func removingAnotherSessionLeavesThePeekAlone() {
        let rig = Rig()
        rig.ask("a", at: 1)
        rig.fail("b", at: 2)
        rig.store.remove("b")
        #expect(rig.peeked == "a")
    }
}

// MARK: - jump()

@MainActor
@Suite struct JumpDeferralTests {
    private func codexSession(_ rig: Rig) {
        rig.store.detailsLookup = { _, _, _ in .init(originator: "codex-tui") }
        rig.start("c", agent: "codex", at: 1)
    }

    @Test func aCodexJumpWaitsForPendingOriginMetadataThenRunsOnceWithTheCurrentSession() async throws {
        let rig = Rig(holdMetadata: true)
        codexSession(rig)
        rig.controller.set(.expanded, opener: .click)
        let session = try #require(rig.store.sessions["c"])
        rig.controller.jump(session)
        #expect(rig.controller.ui.mode == .collapsed, "the island closes at once")
        #expect(rig.jumps.value.isEmpty, "deferred: origin metadata is still being read")
        // Complete the mocked lookup before yielding to the real jump timeout.
        rig.jobs.value.forEach { $0() }
        #expect(rig.jumps.value.map(\.id) == ["c"])
        #expect(rig.jumps.value.first?.originator == "codex-tui", "it jumps with what the lookup found")
        await rig.turn()
        #expect(rig.jumps.value.count == 1)
    }

    @Test func aJumpWithNothingPendingRunsOnTheNextTurn() async throws {
        let rig = Rig(holdMetadata: true)
        codexSession(rig)
        rig.jobs.value.forEach { $0() }  // the lookup has landed
        rig.controller.set(.expanded, opener: .click)
        let session = try #require(rig.store.sessions["c"])
        #expect(session.originator == "codex-tui")
        rig.controller.jump(session)
        #expect(rig.jumps.value.isEmpty, "never in the click's own turn: the close spring commits first")
        await rig.turn()
        #expect(rig.jumps.value.map(\.id) == ["c"])
    }

    @Test func aClaudeJumpNeverDefers() async throws {
        let rig = Rig(holdMetadata: true)
        rig.store.detailsLookup = { _, _, _ in .init(originator: "codex-tui") }
        rig.start("k", at: 1)
        rig.controller.set(.expanded, opener: .click)
        let session = try #require(rig.store.sessions["k"])
        rig.controller.jump(session)
        await rig.turn()
        #expect(rig.jumps.value.map(\.id) == ["k"])
    }
}

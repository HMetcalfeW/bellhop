import Foundation
import Testing
@testable import Bellhop

// Plan 6.5.3: the coordinator over a real PhoneNotifications and fakes. Time is the manual
// scheduler; every wait is on an event, never on wall time.

private func settled(_ probe: WaiterProbe) async -> Bool {
    await approvalEventually { !probe.finishes.isEmpty }
}

/// Waits until a timer of `seconds` is sleeping. Time must not move before the coordinator's timer
/// has registered, or its deadline is computed from the moved clock and the advance never wakes it.
@MainActor
private func awaitTimer(_ rig: ApprovalRig, _ seconds: TimeInterval) async throws {
    try #require(await approvalEventually { rig.scheduler.sleepRequests.contains(seconds) })
}

/// A check the test holds shut until `open()`, so a request can be left mid-check. It runs on a
/// background queue, so blocking it never blocks the main actor.
private final class CheckGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let holdLimit: DispatchTimeInterval
    private var threads: [Bool] = []
    private var timedOut = 0

    /// `holdLimit` is only a guard against a test that never opens the gate.
    init(holdLimit: DispatchTimeInterval = .seconds(120)) { self.holdLimit = holdLimit }

    /// Whether each check ran on the main thread.
    var ranOnMain: [Bool] { lock.withLock { threads } }

    /// How many checks gave up waiting to be released.
    var timeouts: Int { lock.withLock { timedOut } }

    var check: ApprovalCoordinator.Check {
        { [self] request, config, away in
            lock.withLock { threads.append(Thread.isMainThread) }
            entered.signal()
            // After a timeout nothing is passed on, so one stuck gate cannot release later checks.
            if released.wait(timeout: .now() + holdLimit) == .success {
                released.signal()
            } else {
                lock.withLock { timedOut += 1 }
            }
            return ApprovalCoordinator.systemCheck(request, config, away)
        }
    }

    /// Records, on the calling test, a check that gave up. Call it from the test, not the check's thread.
    func reportTimeouts() {
        if timeouts > 0 { Issue.record("\(timeouts) held eligibility check(s) were never released") }
    }

    /// Returns once a check has started; the test thread is not the main actor's, so it may block.
    func waitUntilEntered() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [entered] in
                continuation.resume(returning: entered.wait(timeout: .now() + 60) == .success)
            }
        }
    }

    func open() { released.signal() }
}

/// Hands out one fixed 16-byte request id per call, then fresh ones, so a test can force two requests to draw the same id.
private final class RidSequence {
    private var fills: [UInt8]
    private var fresh: UInt8 = 200

    init(_ fills: [UInt8]) { self.fills = fills }

    func next(_ count: Int) -> Data {
        if !fills.isEmpty { return Data(repeating: fills.removeFirst(), count: count) }
        fresh += 1
        return Data(repeating: fresh, count: count)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(2))) struct ApprovalCoordinatorTests {
    // MARK: the policy check runs off the main queue

    @Test func theEligibilityCheckRunsOffTheMainThreadAndTheRequestStillGoesOut() async throws {
        let gate = CheckGate()
        defer { gate.reportTimeouts() }
        gate.open()
        let rig = try ApprovalRig(check: gate.check)
        let (probe, opened) = try await rig.request()
        #expect(gate.ranOnMain == [false])
        #expect(opened.detail.place == "project")
        #expect(probe.finishes.isEmpty)
    }

    @Test func aWaiterThatLeavesDuringTheCheckEndsOnceAndNothingIsPublished() async throws {
        let gate = CheckGate()
        defer { gate.reportTimeouts() }
        let rig = try ApprovalRig(check: gate.check)
        let probe = rig.send(rig.editLine())
        try #require(await gate.waitUntilEntered())
        #expect(probe.finishes.isEmpty)  // the main actor was free while the check was held
        probe.gone?()
        #expect(probe.unanswered)
        probe.gone?()
        gate.open()
        await approvalSettle()
        #expect(probe.unanswered)
        #expect(rig.transport.streamCalls.isEmpty)
        #expect(rig.transport.published.isEmpty)
        #expect(rig.log.events(.approvalRequested).isEmpty)
    }

    @Test func approvalSwitchedOffDuringTheCheckEndsTheWaiterOnceAndNothingIsPublished() async throws {
        let gate = CheckGate()
        defer { gate.reportTimeouts() }
        let rig = try ApprovalRig(check: gate.check)
        let probe = rig.send(rig.editLine())
        try #require(await gate.waitUntilEntered())
        try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        try #require(await settled(probe))
        gate.open()
        await approvalSettle()
        #expect(probe.unanswered)
        #expect(rig.transport.streamCalls.isEmpty)
        #expect(rig.transport.published.isEmpty)
    }

    @Test func aResultThatArrivesAfterTheWaiterLeftDoesNotConsumeARateLimitSlot() async throws {
        let gate = CheckGate()
        defer { gate.reportTimeouts() }
        let rig = try ApprovalRig(check: gate.check)
        let probe = rig.send(rig.editLine())
        try #require(await gate.waitUntilEntered())
        probe.gone?()
        gate.open()
        await approvalSettle()
        let (second, opened) = try await rig.request(sid: "session-2")
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(second))
        #expect(second.finishes == [.allow])
        #expect(probe.unanswered)
    }

    @Test func checksPastTheCapAreUnansweredAtOnceAndASlotFreesOnlyWhenItsCheckReturns() async throws {
        let gate = CheckGate()
        defer { gate.reportTimeouts() }
        let rig = try ApprovalRig(check: gate.check)
        var stuck: [WaiterProbe] = []
        for i in 0..<ApprovalCoordinator.maxChecks {
            stuck.append(rig.send(rig.editLine(sid: "session-\(i)")))
            try #require(await gate.waitUntilEntered())
        }
        let over = rig.send(rig.editLine(sid: "session-over"))
        #expect(over.unanswered)  // concluded inside `receive`, with no check started
        #expect(rig.log.reasons(.approvalSkipped) == ["busy"])
        #expect(gate.ranOnMain.count == ApprovalCoordinator.maxChecks)
        // A waiter leaving does not free its slot: its check is still stuck.
        stuck[0].gone?()
        #expect(stuck[0].unanswered)
        let again = rig.send(rig.editLine(sid: "session-again"))
        #expect(again.unanswered)
        #expect(rig.log.reasons(.approvalSkipped) == ["busy", "busy"])
        gate.open()
        // The three checks that were still waiting return and register as waiters; that is the state
        // that says the slots are free, however long the hops take.
        try #require(await approvalEventually { rig.coordinator.waitingCount == ApprovalCoordinator.maxChecks - 1 })
        // The checks returned, so the slots are free again and a new request goes out.
        let next = rig.send(rig.editLine(sid: "session-next"))
        try #require(await approvalEventually { gate.ranOnMain.count == ApprovalCoordinator.maxChecks + 1 })
        #expect(next.finishes.isEmpty)
        #expect(rig.log.reasons(.approvalSkipped) == ["busy", "busy"])
    }

    @Test func aHeldCheckThatGivesUpIsReportedAndDoesNotReleaseTheNextOne() async throws {
        // A short hold limit is the thing under test here; nothing else in the suite sets one.
        let gate = CheckGate(holdLimit: .milliseconds(100))
        let rig = try ApprovalRig(check: gate.check)
        _ = rig.send(rig.editLine(sid: "session-a"))
        _ = rig.send(rig.editLine(sid: "session-b"))
        // Both give up. Passing the semaphore on after a timeout would let the second one through.
        try #require(await approvalEventually { gate.timeouts == 2 })
        #expect(gate.ranOnMain.count == 2)
    }

    // MARK: happy paths

    @Test func aSignedAllowIsDeliveredOnceAfterTheStreamOpensAndTheDetailAndAlertGoOut() async throws {
        let rig = try ApprovalRig()
        let probe = rig.send(rig.editLine())
        try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
        await approvalSettle()
        #expect(rig.transport.published.isEmpty)  // nothing before the open line
        rig.transport.emitOpen()
        try #require(await approvalEventually { rig.transport.published.count == 2 })
        // Logged once the alert is out; a reply that ends the waiter first would skip it.
        try #require(await approvalEventually { !rig.log.events(.approvalRequested).isEmpty })

        #expect(rig.transport.streamCalls == [.init(topic: rig.keys.replyTopic, since: "30s")])
        let published = rig.transport.published
        #expect(published.map(\.topic) == [rig.keys.dataTopic, rig.keys.alertTopic])
        let opened = try #require(rig.details().first)
        let detail = opened.detail
        #expect(detail.rid.count == 22)
        #expect(detail.sid == "session-1" && detail.agent == "Claude" && detail.tool == "Edit")
        #expect(detail.cat == "edit" && detail.place == "project")
        #expect(detail.show.hasPrefix("Edit \(rig.project)/a.txt\n"))
        let input: [String: Any] = ["file_path": rig.project + "/a.txt", "old_string": "hello", "new_string": "bye"]
        #expect(detail.digest == canonicalDigest(input))
        #expect(detail.exp == Int(rig.scheduler.now.timeIntervalSince1970) + 300)
        let alert = published[1].json
        #expect(alert["message"] as? String == "Claude needs you")
        #expect(alert["priority"] as? Int == 4)
        #expect((alert["click"] as? String)?.hasSuffix("#r=" + detail.rid) == true)
        #expect(Set(alert.keys) == ["topic", "title", "message", "priority", "click"])
        #expect(probe.finishes.isEmpty)
        // The request is audited once the alert call returns. A reply that lands first ends the
        // request before that line is written, so the reply waits for it.
        try #require(await approvalEventually { !rig.log.events(.approvalRequested).isEmpty })

        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(probe))
        #expect(probe.finishes == [.allow])
        try #require(await approvalEventually { rig.acks().count == 1 })
        #expect(rig.acks().first?.rid == detail.rid && rig.acks().first?.result == "applied")
        // The audit entries are written on their own schedule, so wait for the entries themselves.
        try #require(await approvalEventually {
            [.approvalRequested, .replyAccepted, .decisionDelivered].allSatisfy { !rig.log.events($0).isEmpty }
        })
        let events = rig.log.audit.map(\.event)
        #expect(events.contains(.approvalRequested) && events.contains(.replyAccepted))
        #expect(events.contains(.decisionDelivered))
        #expect(rig.log.events(.replyRejected).isEmpty)  // the open line is never a rejected reply
    }

    @Test func aSignedDenyIsDelivered() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        rig.transport.emit(rig.phone.reply(opened, decision: "deny"))
        try #require(await settled(probe))
        #expect(probe.finishes == [.deny])
    }

    @Test func aCodexRequestLivesOneHundredTwentySeconds() async throws {
        let rig = try ApprovalRig(approval: ["claude": true, "codex": true])
        let (probe, opened) = try await rig.request(agent: "codex")
        #expect(opened.detail.agent == "Codex")
        #expect(opened.detail.exp == Int(rig.scheduler.now.timeIntervalSince1970) + 120)
        try await awaitTimer(rig, 120)
        rig.scheduler.advance(by: 119)
        await approvalSettle()
        #expect(probe.finishes.isEmpty)
        rig.scheduler.advance(by: 1)
        try #require(await settled(probe))
        #expect(probe.unanswered)
    }

    @Test func twoSessionsWithCrossedRepliesEachGetTheirOwnDecisionOverOneStream() async throws {
        let rig = try ApprovalRig()
        let (first, openedFirst) = try await rig.request(sid: "session-a")
        let (second, openedSecond) = try await rig.request(sid: "session-b", newText: "other")
        #expect(rig.transport.streamCalls.count == 1)
        rig.transport.emit(rig.phone.reply(openedSecond, decision: "deny"))
        rig.transport.emit(rig.phone.reply(openedFirst, decision: "allow"))
        try #require(await settled(first))
        try #require(await settled(second))
        #expect(first.finishes == [.allow])
        #expect(second.finishes == [.deny])
    }

    @Test func aReplyForOneRequestSignedOverAnothersFieldsAnswersNeither() async throws {
        let rig = try ApprovalRig()
        let (first, openedFirst) = try await rig.request(sid: "session-a")
        let (second, openedSecond) = try await rig.request(sid: "session-b", newText: "other")
        rig.transport.emit(rig.phone.reply(openedSecond, over: openedFirst))
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("bad_sig") })
        await approvalSettle()
        #expect(first.finishes.isEmpty && second.finishes.isEmpty)
    }

    // MARK: replay and second replies

    @Test func aReplayedLineGetsNoSecondFinishAndNoSecondAcknowledgement() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        let line = rig.phone.reply(opened)
        rig.transport.emit(line)
        try #require(await approvalEventually { rig.acks().count == 1 })
        rig.transport.emit(line)
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("replay") })
        await approvalSettle()
        #expect(probe.finishes == [.allow])
        #expect(rig.acks().count == 1)
    }

    @Test func aReplayAgainstAnotherRequestLeavesItsWaiterAlone() async throws {
        let rig = try ApprovalRig()
        let (first, openedFirst) = try await rig.request(sid: "session-a")
        let (second, openedSecond) = try await rig.request(sid: "session-b", newText: "other")
        let line = rig.phone.reply(openedFirst)
        rig.transport.emit(line)
        try #require(await settled(first))
        rig.transport.emit(line)
        rig.transport.emit(rig.phone.reply(openedSecond, rid: openedSecond.detail.rid, over: openedFirst))
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).count >= 2 })
        await approvalSettle()
        #expect(second.finishes.isEmpty)
        #expect(first.finishes == [.allow])
    }

    @Test func aSecondReplyAfterDeliveryReachesNeitherTheWaiterNorTheDataTopic() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        rig.transport.emit(rig.phone.reply(opened, decision: "allow"))
        try #require(await approvalEventually { rig.acks().count == 1 })
        let published = rig.transport.published.count
        rig.transport.emit(rig.phone.reply(opened, decision: "deny"))
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("replay") })
        await approvalSettle()
        #expect(probe.finishes == [.allow])
        #expect(rig.transport.published.count == published)
    }

    // MARK: expiry

    @Test func atTheDeadlineTheWaiterIsUnansweredAndALateReplyGetsOneLateAcknowledgement() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        try await awaitTimer(rig, 300)
        rig.scheduler.advance(by: 299)
        await approvalSettle()
        #expect(probe.finishes.isEmpty)
        rig.scheduler.advance(by: 1)
        try #require(await settled(probe))
        #expect(probe.unanswered)
        #expect(rig.log.events(.expired).count == 1)
        let line = rig.phone.reply(opened)
        rig.transport.emit(line)
        try #require(await approvalEventually { rig.acks().count == 1 })
        rig.transport.emit(line)
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).count == 2 })
        await approvalSettle()
        #expect(rig.acks().map(\.result) == ["late"])
        #expect(probe.decisions.isEmpty)
    }

    @Test func aReplyAfterTheDeadlineIsNeverAnAllowEvenIfTheTimerHasNotRun() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        rig.scheduler.jumpWithoutWaking(by: 301)
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(probe))
        #expect(probe.unanswered)
        try #require(await approvalEventually { rig.acks().count == 1 })
        #expect(rig.acks().map(\.result) == ["late"])
        rig.scheduler.advance(by: 1)
        await approvalSettle()
        #expect(probe.finishes.count == 1)
    }

    // MARK: unknown ids and bad signatures

    @Test func aCorrectlySignedReplyForAnIdNeverIssuedChangesNothing() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        rig.transport.emit(rig.phone.reply(opened, rid: "ZZZZZZZZZZZZZZZZZZZZZZ"))
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("unknown_rid") })
        await approvalSettle()
        #expect(probe.finishes.isEmpty)
        #expect(rig.acks().isEmpty)
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(probe))
        #expect(probe.finishes == [.allow])
    }

    @Test func fiveBadSignaturesForOneIdCancelItAndAValidReplyThenChangesNothing() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        for _ in 0..<5 { rig.transport.emit(rig.phone.reply(opened, decision: "allow", signedDecision: "deny")) }
        try #require(await settled(probe))
        #expect(probe.unanswered)
        try #require(await approvalEventually { rig.acks().count == 1 })
        #expect(rig.acks().map(\.result) == ["rejected"])
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("replay") })
        await approvalSettle()
        #expect(probe.finishes.count == 1 && probe.decisions.isEmpty)
        #expect(rig.acks().count == 1)
    }

    @Test func aReplySignedByAnotherPhoneIsABadSignature() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        rig.transport.emit(rig.phone.reply(opened, signer: RelayTestPhone()))
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("bad_sig") })
        await approvalSettle()
        #expect(probe.finishes.isEmpty)
    }

    // MARK: flood

    @Test func thirtyOneLinesInTenSecondsEndsEverythingAndBlocksApprovalsForFiveMinutes() async throws {
        let rig = try ApprovalRig()
        let (first, _) = try await rig.request(sid: "session-a")
        let (second, _) = try await rig.request(sid: "session-b", newText: "other")
        // Two open lines so far; 28 more make 30, still not a flood.
        for _ in 0..<28 { rig.transport.emit(Data("junk".utf8)) }
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).count == 28 })
        #expect(first.finishes.isEmpty && second.finishes.isEmpty)
        rig.transport.emit(Data("junk".utf8))
        try #require(await settled(first))
        try #require(await settled(second))
        #expect(first.unanswered && second.unanswered)
        #expect(rig.log.events(.flood).count == 1)
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })

        let published = rig.transport.published.count
        rig.scheduler.advance(by: 240)
        let blocked = rig.send(rig.editLine(sid: "session-c"))
        try #require(await settled(blocked))
        await approvalSettle()
        #expect(blocked.unanswered)
        #expect(rig.transport.published.count == published && rig.transport.streamCalls.count == 1)
        #expect(rig.log.reasons(.approvalSkipped).last == "flood_block")

        rig.scheduler.advance(by: 61)
        let (after, _) = try await rig.request(sid: "session-d")
        #expect(after.finishes.isEmpty)
        #expect(rig.transport.streamCalls.count == 2)
    }

    // MARK: relay trouble

    @Test func ifTheStreamNeverOpensTheWaiterIsUnansweredAndNothingIsPublished() async throws {
        let rig = try ApprovalRig()
        let probe = rig.send(rig.editLine())
        try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
        try await awaitTimer(rig, ApprovalCoordinator.openTimeout)
        rig.scheduler.advance(by: 4)
        await approvalSettle()
        #expect(probe.finishes.isEmpty)
        rig.scheduler.advance(by: 1)
        try #require(await settled(probe))
        #expect(probe.unanswered)
        #expect(rig.transport.published.isEmpty)
        #expect(rig.log.reasons(.relayError) == ["stream_not_open"])
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })
    }

    @Test(arguments: [false, true])
    func aFailedPublishLeavesTheWaiterUnanswered(alertFails: Bool) async throws {
        let rig = try ApprovalRig()
        let topic = alertFails ? rig.keys.alertTopic : rig.keys.dataTopic
        rig.transport.failPublishes { $0.topic == topic }
        let probe = rig.send(rig.editLine())
        try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
        rig.transport.emitOpen()
        try #require(await settled(probe))
        #expect(probe.unanswered)
        await approvalSettle()
        #expect(rig.transport.publishes(on: rig.keys.alertTopic).count == (alertFails ? 1 : 0))
        #expect(rig.transport.publishes(on: rig.keys.dataTopic).count == 1)
        #expect(!rig.log.events(.relayError).isEmpty)
        #expect(rig.log.events(.approvalRequested).isEmpty)
    }

    @Test(arguments: [false, true])
    func aStreamThatThrowsOrEndsLeavesTheWaiterUnansweredAndIsNotReopened(throwing: Bool) async throws {
        let rig = try ApprovalRig()
        let (probe, _) = try await rig.request()
        if throwing { rig.transport.failStream() } else { rig.transport.endStream() }
        try #require(await settled(probe))
        await approvalSettle()
        #expect(probe.unanswered)
        #expect(rig.transport.streamCalls.count == 1)
        #expect(rig.log.reasons(.relayError).contains("stream_ended"))
    }

    // MARK: the phone disconnected, paused, or the record changed

    @Test func disconnectingTheMidRequestPhoneEndsTheStreamAndIgnoresALaterReply() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        try rig.notifications.unpair()
        try #require(await settled(probe))
        #expect(probe.unanswered)
        #expect(rig.log.listening == [true, false])
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })
        let published = rig.transport.published.count
        rig.transport.emit(rig.phone.reply(opened))
        await approvalSettle()
        #expect(probe.finishes.count == 1)
        #expect(rig.transport.published.count == published)
        #expect(rig.acks().isEmpty)
    }

    @Test func aNewPhoneOnTheSamePairingNeverAcceptsTheOldPhonesReply() async throws {
        let rig = try ApprovalRig()
        let (old, _) = try await rig.request()
        try rig.notifications.unpair()
        try #require(await settled(old))
        let newPhone = FakePhone()
        try rig.notifications.installPairing(ApprovalRig.qrConfig(newPhone))
        #expect(rig.log.listening == [true, false, true])
        let (probe, opened) = try await rig.request(sid: "session-2")
        rig.transport.emit(rig.phone.reply(opened))  // the old phone's key signs
        try #require(await approvalEventually { rig.log.reasons(.replyRejected).contains("bad_sig") })
        await approvalSettle()
        #expect(probe.finishes.isEmpty)
        rig.transport.emit(newPhone.reply(opened))
        try #require(await settled(probe))
        #expect(probe.finishes == [.allow])
    }

    @Test(arguments: [false, true])
    func pausingMidRequestEndsItWhetherOrNotTheSaveSucceeds(saveFails: Bool) async throws {
        let rig = try ApprovalRig()
        let (probe, _) = try await rig.request()
        rig.secrets.failSave = saveFails
        if saveFails {
            #expect(throws: PhoneNotifications.Failure.pauseFailed) { try rig.notifications.setPaused(true) }
        } else {
            try rig.notifications.setPaused(true)
        }
        try #require(await settled(probe))
        #expect(probe.unanswered)
        #expect(rig.log.listening == [true, false])
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })
    }

    @Test func anyOtherChangeToTheRecordEndsWhatIsWaiting() async throws {
        let rig = try ApprovalRig()
        let (probe, _) = try await rig.request()
        try rig.notifications.setAlertEnabled(false, bucket: "claude", moment: .finished)
        try #require(await settled(probe))
        #expect(probe.unanswered)
        #expect(rig.log.listening == [true])  // still armed
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })
    }

    @Test func theWaiterLeavingFirstIsALocalAnswerAndALaterReplyOnlyGetsALateAcknowledgement() async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        probe.gone?()
        try #require(await settled(probe))
        #expect(probe.unanswered)
        #expect(rig.log.events(.localAnswer).count == 1)
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await approvalEventually { rig.acks().count == 1 })
        await approvalSettle()
        #expect(rig.acks().map(\.result) == ["late"])
        #expect(probe.finishes.count == 1 && probe.decisions.isEmpty)
    }

    // MARK: approval unavailable or off

    @Test func aManualPairingNeverListensAndRefusesARequestHandedInAnyway() async throws {
        var manual = RelayConfig(secret: RelayVectors.secret)
        manual.approval = ["claude": true]  // planted
        let rig = try ApprovalRig(config: manual)
        #expect(rig.notifications.approvalLink == nil)
        #expect(!rig.log.listening.contains(true))
        let probe = rig.send(rig.editLine())
        try #require(await settled(probe))
        await approvalSettle()
        #expect(probe.unanswered)
        #expect(rig.transport.streamCalls.isEmpty && rig.transport.published.isEmpty)
    }

    @Test func approvalIsOffUntilSwitchedOnAndListensOnlyWhileOn() async throws {
        let rig = try ApprovalRig(approval: [:])
        #expect(rig.log.listening.isEmpty)
        let off = rig.send(rig.editLine())
        try #require(await settled(off))
        #expect(off.unanswered)
        #expect(rig.log.reasons(.approvalSkipped) == ["approval_off"])
        #expect(rig.transport.published.isEmpty)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        #expect(rig.log.listening == [true])
        try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(rig.log.listening == [true, false])
        let again = rig.send(rig.editLine())
        try #require(await settled(again))
        #expect(again.unanswered && rig.transport.streamCalls.isEmpty)
    }

    // MARK: never remote

    private static let neverRemote: [(name: String, reason: String)] = [
        ("Bash", "shell_not_remote"),
        ("an MCP tool", "unsupported_tool"),
        ("Grep on a protected file", "protected_path"),
        ("Glob of **/.env", "protected_path"),
        ("WebFetch", "category_off"),
        ("plan mode", "mode"),
        ("oversize input", "oversize"),
        ("a path outside the project", "outside_project"),
        ("a protected path", "protected_path"),
        ("a detail over 2,600 bytes", "too_large"),
    ]

    private static func neverRemoteLine(_ name: String, _ rig: ApprovalRig) -> Data {
        let project = rig.project
        let edit: [String: Any] = ["old_string": "a", "new_string": "b"]
        switch name {
        case "Bash": return ApprovalLines.waiter(tool: "Bash", input: ["command": "swift build"], cwd: project)
        case "an MCP tool": return ApprovalLines.waiter(tool: "mcp__x__y", input: ["a": "b"], cwd: project)
        case "Grep on a protected file":
            return ApprovalLines.waiter(tool: "Grep", input: ["pattern": "hello", "path": project + "/.env"], cwd: project)
        case "Glob of **/.env": return ApprovalLines.waiter(tool: "Glob", input: ["pattern": "**/.env"], cwd: project)
        case "WebFetch":
            return ApprovalLines.waiter(tool: "WebFetch", input: ["url": "https://example.com"], cwd: project)
        case "plan mode":
            return ApprovalLines.waiter(tool: "Edit", input: edit.merging(["file_path": project + "/a.txt"]) { $1 },
                                        cwd: project, mode: "plan")
        case "oversize input": return ApprovalLines.waiter(tool: "Edit", input: nil, cwd: project, oversize: true)
        case "a path outside the project":
            return ApprovalLines.waiter(tool: "Edit", input: edit.merging(["file_path": "/etc/hosts"]) { $1 }, cwd: project)
        case "a protected path":
            return ApprovalLines.waiter(tool: "Edit", input: edit.merging(["file_path": project + "/.env"]) { $1 },
                                        cwd: project)
        default:
            return ApprovalLines.waiter(tool: "Write", input: ["file_path": project + "/a.txt",
                                                               "content": String(repeating: "x", count: 3000)],
                                        cwd: project)
        }
    }

    @Test(arguments: neverRemote.map(\.name))
    func whatIsNeverRemoteIsUnansweredAndNeverSent(_ name: String) async throws {
        let rig = try ApprovalRig()
        let probe = rig.send(Self.neverRemoteLine(name, rig))
        try #require(await settled(probe))
        await approvalSettle()
        #expect(probe.unanswered)
        #expect(rig.transport.streamCalls.isEmpty)
        #expect(rig.transport.published.isEmpty)
        #expect(rig.log.reasons(.approvalSkipped) == [Self.neverRemote.first { $0.name == name }?.reason])
    }

    @Test func notBeingAwayIsUnanswered() async throws {
        let rig = try ApprovalRig()
        rig.presence.away = false
        let probe = rig.send(rig.editLine())
        try #require(await settled(probe))
        #expect(probe.unanswered && rig.transport.published.isEmpty && rig.transport.streamCalls.isEmpty)
        #expect(rig.log.reasons(.approvalSkipped) == ["not_away"])
    }

    // MARK: bad waiter lines

    /// The one eligible `Edit` every other test sends, as an object to damage. A line the parser let
    /// through would be published, so only the parser's own rejection leaves nothing behind.
    private static func baseObject(_ rig: ApprovalRig) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: rig.editLine())) as? [String: Any] ?? [:]
    }

    private static func damaged(_ rig: ApprovalRig, _ edit: (inout [String: Any]) -> Void,
                                event eventEdit: (inout [String: Any]) -> Void = { _ in }) -> Data {
        var object = baseObject(rig)
        edit(&object)
        var event = object["event"] as? [String: Any] ?? [:]
        eventEdit(&event)
        if object["event"] is [String: Any] { object["event"] = event }
        return ApprovalLines.waiter(object)
    }

    private static let badLines: [(String, @MainActor (ApprovalRig) -> Data)] = [
        ("not JSON", { _ in Data("nope".utf8) }),
        ("a JSON array", { _ in Data("[1]".utf8) }),
        ("v 2", { damaged($0, { $0["v"] = 2 }) }),
        ("v true", { damaged($0, { $0["v"] = true }) }),
        ("v missing", { damaged($0, { $0["v"] = nil }) }),
        ("v a string", { damaged($0, { $0["v"] = "1" }) }),
        ("v 1.5", { damaged($0, { $0["v"] = 1.5 }) }),
        ("agent other", { damaged($0, { $0["agent"] = "other" }) }),
        ("agent gemini", { damaged($0, { $0["agent"] = "gemini" }) }),
        ("agent agy", { damaged($0, { $0["agent"] = "agy" }) }),
        ("agent capitalised", { damaged($0, { $0["agent"] = "Claude" }) }),
        ("agent missing", { damaged($0, { $0["agent"] = nil }) }),
        ("agent a number", { damaged($0, { $0["agent"] = 1 }) }),
        ("event missing", { damaged($0, { $0["event"] = nil }) }),
        ("event a string", { damaged($0, { $0["event"] = "edit" }) }),
        ("no session id", { damaged($0, { _ in }, event: { $0["session_id"] = nil }) }),
        ("session id a number", { damaged($0, { _ in }, event: { $0["session_id"] = 7 }) }),
        ("empty session id", { damaged($0, { _ in }, event: { $0["session_id"] = "" }) }),
        ("session id with a newline", { damaged($0, { _ in }, event: { $0["session_id"] = "s1\nallow" }) }),
        ("session id with a space", { damaged($0, { _ in }, event: { $0["session_id"] = "s 1" }) }),
        ("session id with a slash", { damaged($0, { _ in }, event: { $0["session_id"] = "s1/../x" }) }),
        ("session id with a NUL", { damaged($0, { _ in }, event: { $0["session_id"] = "s1\u{0}x" }) }),
        ("session id not ASCII", { damaged($0, { _ in }, event: { $0["session_id"] = "s\u{E9}1" }) }),
        ("session id too long", { damaged($0, { _ in }, event: { $0["session_id"] = String(repeating: "a", count: 129) }) }),
        ("tool input a string", { damaged($0, { _ in }, event: { $0["tool_input"] = "rm -rf" }) }),
        ("no tool input", { damaged($0, { _ in }, event: { $0["tool_input"] = nil }) }),
        ("oversize a number and no tool input", { damaged($0, { _ in }, event: { $0["tool_input"] = nil; $0["oversize"] = 1 }) }),
        ("empty cwd", { damaged($0, { _ in }, event: { $0["cwd"] = "" }) }),
        ("no cwd", { damaged($0, { _ in }, event: { $0["cwd"] = nil }) }),
        ("empty permission mode", { damaged($0, { _ in }, event: { $0["permission_mode"] = "" }) }),
        ("no permission mode", { damaged($0, { _ in }, event: { $0["permission_mode"] = nil }) }),
        ("empty tool name", { damaged($0, { _ in }, event: { $0["tool_name"] = "" }) }),
        ("no tool name", { damaged($0, { _ in }, event: { $0["tool_name"] = nil }) }),
    ]

    @Test func theEligibleEventTheBadLinesAreBuiltFromIsAccepted() async throws {
        let rig = try ApprovalRig()
        let probe = rig.send(ApprovalLines.waiter(Self.baseObject(rig)))
        try #require(await approvalEventually { rig.coordinator.waitingCount == 1 && !rig.transport.streamCalls.isEmpty })
        #expect(probe.finishes.isEmpty)
    }

    @Test(arguments: badLines.map(\.0))
    func aBadWaiterLineIsRejectedByTheParserBeforeAnyPolicyRuns(_ name: String) async throws {
        let rig = try ApprovalRig()
        let build = try #require(Self.badLines.first { $0.0 == name }?.1)
        let probe = rig.send(build(rig))
        // The parser ends the waiter inside `receive`. A line that got past it goes to the policy check
        // off the main queue, so the waiter would still be open here.
        #expect(probe.unanswered)
        await approvalSettle()
        #expect(probe.unanswered)
        #expect(rig.transport.published.isEmpty && rig.transport.streamCalls.isEmpty)
        #expect(rig.coordinator.waitingCount == 0)
        // The policy audits every request it refuses; the parser writes nothing.
        #expect(rig.log.audit.isEmpty)
    }

    @Test(arguments: [true, false])
    func aLineAtTheLengthCapIsParsedAndOneByteOverIsNot(oneOver: Bool) async throws {
        let rig = try ApprovalRig()
        var object = Self.baseObject(rig)
        object["pad"] = ""
        let bare = ApprovalLines.waiter(object).count
        object["pad"] = String(repeating: "a", count: ApprovalCoordinator.maxLine - bare + (oneOver ? 1 : 0))
        let line = ApprovalLines.waiter(object)
        try #require(line.count == ApprovalCoordinator.maxLine + (oneOver ? 1 : 0))
        let probe = rig.send(line)
        if oneOver {
            #expect(probe.unanswered)
            await approvalSettle()
            #expect(rig.transport.published.isEmpty && rig.transport.streamCalls.isEmpty)
            #expect(rig.log.audit.isEmpty)
        } else {
            #expect(probe.finishes.isEmpty)
            try #require(await approvalEventually { rig.coordinator.waitingCount == 1 && !rig.transport.streamCalls.isEmpty })
            #expect(probe.finishes.isEmpty)
        }
    }

    /// It goes into the text the phone signs, so each of these would let a planted line through.
    @Test(arguments: [
        ("a", true), ("session-1", true), ("A_b-9", true), ("0", true),
        (String(repeating: "a", count: 128), true),
        ("", false), (String(repeating: "a", count: 129), false),
        ("s1\n", false), ("s\r1", false), ("a b", false), ("a/b", false), ("a.b", false), ("a:b", false),
        ("a,b", false), ("a\"b", false), ("a\u{0}b", false), ("\u{E9}", false), ("\u{FF41}", false),
        ("/", false), ("@", false), ("[", false), ("`", false), ("{", false), (":", false),
    ])
    func aSessionIdIsOneToOneHundredTwentyEightOfLettersDigitsUnderscoreAndHyphen(id: String, valid: Bool) {
        #expect(ApprovalCoordinator.validSessionID(id) == valid)
    }

    // MARK: a request id that is already taken, and an acknowledgement that cannot be sent

    @Test func aRequestIdAlreadyInUseEndsTheNewRequestUnansweredAndLeavesTheOldOneAndItsSlotAlone() async throws {
        let ids = RidSequence([1, 1, 2, 3, 4])
        let rig = try ApprovalRig(randomBytes: { ids.next($0) })
        let (first, openedFirst) = try await rig.request(sid: "session-a")
        let published = rig.transport.published.count
        let clash = rig.send(rig.editLine(sid: "session-clash", newText: "other"))
        try #require(await settled(clash))
        await approvalSettle()
        #expect(clash.unanswered)
        #expect(rig.transport.published.count == published, "nothing is sent for the clashing request")
        #expect(rig.coordinator.waitingCount == 1)
        #expect(first.finishes.isEmpty)
        // The clash gave its concurrency slot back: three more fit beside the first, where a leaked slot would refuse the fourth.
        var later: [WaiterProbe] = []
        for i in 0..<3 { later.append(try await rig.request(sid: "session-\(i)", newText: "n\(i)").probe) }
        #expect(rig.coordinator.waitingCount == 4)
        #expect(rig.log.events(.approvalSkipped).isEmpty)
        // The first request still answers to its own signed reply.
        rig.transport.emit(rig.phone.reply(openedFirst))
        try #require(await settled(first))
        #expect(first.finishes == [.allow])
        #expect(later.allSatisfy { $0.finishes.isEmpty })
    }

    @Test(arguments: [false, true])
    func anAcknowledgementThatCannotBePublishedIsAuditedAndTheAnswerStands(failing: Bool) async throws {
        let rig = try ApprovalRig()
        let (probe, opened) = try await rig.request()
        // The detail and the alert are already out; only the acknowledgement (a JSON object) is refused.
        if failing { rig.transport.failPublishes { $0.message?.hasPrefix("{") == true } }
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(probe))
        try #require(await approvalEventually {
            rig.transport.publishes(on: rig.keys.dataTopic).filter { $0.message?.hasPrefix("{") == true }.count == 1
        })
        if failing {
            try #require(await approvalEventually { !rig.log.events(.relayError).isEmpty })
            #expect(rig.log.reasons(.relayError) == ["ack_failed"])
            #expect(rig.log.events(.relayError).first?.rid == opened.detail.rid)
        } else {
            await approvalSettle()
            #expect(rig.log.events(.relayError).isEmpty)
        }
        #expect(probe.finishes == [.allow], "the answer was delivered before the acknowledgement")
        #expect(rig.coordinator.waitingCount == 0)
    }

    // MARK: limits and lifetime

    @Test func theFifthConcurrentRequestIsUnansweredAndAFinishedOneFreesASlot() async throws {
        let rig = try ApprovalRig()
        var requests: [(WaiterProbe, FakePhone.Opened)] = []
        for i in 0..<4 { requests.append(try await rig.request(sid: "session-\(i)", newText: "n\(i)")) }
        let published = rig.transport.published.count
        let fifth = rig.send(rig.editLine(sid: "session-4"))
        try #require(await settled(fifth))
        await approvalSettle()
        #expect(fifth.unanswered)
        #expect(rig.transport.published.count == published)
        #expect(rig.log.reasons(.approvalSkipped) == ["too_many_pending"])
        for (probe, opened) in requests {
            rig.transport.emit(rig.phone.reply(opened))
            try #require(await settled(probe))
        }
        let (next, _) = try await rig.request(sid: "session-5")
        #expect(next.finishes.isEmpty)
    }

    @Test func theStreamStaysOpenForThirtySecondsAfterTheLastRequestAndThenCloses() async throws {
        let rig = try ApprovalRig()
        let (first, openedFirst) = try await rig.request(sid: "session-a")
        let (second, openedSecond) = try await rig.request(sid: "session-b", newText: "other")
        #expect(rig.transport.streamCalls.count == 1)
        rig.transport.emit(rig.phone.reply(openedFirst))
        rig.transport.emit(rig.phone.reply(openedSecond))
        try #require(await settled(first))
        try #require(await settled(second))
        try await awaitTimer(rig, ApprovalCoordinator.linger)
        rig.scheduler.advance(by: 29)
        await approvalSettle()
        #expect(rig.transport.streamsEnded == 0)
        rig.scheduler.advance(by: 1)
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })
        let (third, _) = try await rig.request(sid: "session-c", newText: "third")
        #expect(third.finishes.isEmpty)
        #expect(rig.transport.streamCalls.count == 2)
    }

    // MARK: what leaves the Mac

    @Test func nothingPlantedLeavesInClearTextOrReachesTheAuditLog() async throws {
        let rig = try ApprovalRig()
        let sid = "SESSIONPLANTED1234567"
        rig.log.titles[sid] = "Quarterly pricing plan"
        let marker = "PLANTEDTEXT"
        let (probe, opened) = try await rig.request(sid: sid, newText: marker)
        #expect(opened.detail.show.contains(marker) && opened.detail.title == "Quarterly pricing plan")
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(probe))
        try #require(await approvalEventually { rig.acks().count == 1 })

        let planted = [sid, "Quarterly pricing plan", marker, rig.project, "a.txt", "hello"]
        for item in rig.transport.published {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: item.json), as: UTF8.self)
            for value in planted { #expect(!text.contains(value), "\(value) leaked in a published field") }
        }
        let written = try rig.log.audit.map { entry in
            String(decoding: try RelayAudit.encode(entry, at: rig.scheduler.now), as: UTF8.self)
        }
        for line in written {
            for value in planted { #expect(!line.contains(value), "\(value) in the audit log") }
        }
        #expect(written.contains { $0.contains(String(sid.prefix(8))) })
        #expect(written.allSatisfy { !$0.contains(String(sid.prefix(9))) })
    }
}

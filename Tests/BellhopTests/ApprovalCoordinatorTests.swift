import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The coordinator over a real PhoneNotifications and fakes. Time is the manual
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
/// background queue, so blocking it never blocks the main actor. A test opens the gate in a
/// `defer`, so a failed expectation cannot leave a check blocked.
private final class CheckGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var threads: [Bool] = []

    /// Whether each check ran on the main thread.
    var ranOnMain: [Bool] { lock.withLock { threads } }

    var check: ApprovalCoordinator.Check {
        { [self] request, config, away in
            lock.withLock { threads.append(Thread.isMainThread) }
            entered.signal()
            released.wait()
            // Passing the release on lets every held check through once the test opens the gate.
            released.signal()
            return ApprovalCoordinator.systemCheck(request, config, away)
        }
    }

    /// Returns once a check has started; the test thread is not the main actor's, so it may block.
    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { [entered] in
                entered.wait()
                continuation.resume()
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

/// Answers the real location of a path ending in `name` the first time and `later` every time
/// after, and counts those lookups. Every other path resolves as the system does.
private final class ChangingResolver: @unchecked Sendable {
    private let name: String
    private let later: String
    private let lock = NSLock()
    private var count = 0

    init(name: String, thenAnswers later: String) {
        self.name = name
        self.later = later
    }

    var lookups: Int { lock.withLock { count } }

    func resolve(_ asked: String) -> String? {
        guard asked.hasSuffix("/" + name) else { return ApprovalPolicy.resolvePath(asked) }
        let first = lock.withLock { () -> Bool in count += 1; return count == 1 }
        return first ? ApprovalPolicy.resolvePath(asked) : later
    }
}

@MainActor
@Suite struct ApprovalCoordinatorTests {
    // MARK: the policy check runs off the main queue

    @Test func theEligibilityCheckRunsOffTheMainThreadAndTheRequestStillGoesOut() async throws {
        let gate = CheckGate()
        gate.open()
        let rig = try ApprovalRig(check: gate.check)
        let (probe, opened) = try await rig.request()
        #expect(gate.ranOnMain == [false])
        #expect(opened.detail.place == "project")
        #expect(probe.finishes.isEmpty)
    }

    @Test func thePhoneIsShownTheFolderThePolicyScreenedAndARefusedCwdShowsNone() async throws {
        let rig = try ApprovalRig(start: false)
        let alias = rig.root.appendingPathComponent("alias").path
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: rig.project)
        let config = ApprovalPolicyConfig(hasPhoneKey: true, approvalAgents: ["claude"])
        func check(cwd: String) -> ApprovalCoordinator.Checked {
            let input: [String: Any] = ["file_path": "a.txt", "old_string": "hello", "new_string": "bye"]
            let request = ApprovalRequest(agent: "claude", sessionId: "session-1", cwd: cwd, permissionMode: "default",
                                          toolName: "Edit", toolInput: input)
            return ApprovalCoordinator.systemCheck(request, config, true)
        }
        let aliased = check(cwd: alias)
        #expect(aliased.place == "project")
        if case .eligible = aliased.verdict {} else { Issue.record("expected eligible, got \(aliased.verdict)") }
        let stepped = check(cwd: rig.project + "/sub/..")
        #expect(stepped.verdict == .no(.badCwd) && stepped.place.isEmpty)
    }

    @Test func theScreeningLooksTheCwdUpOnceSoNoLaterLookupCanChangeWhatThePhoneIsShown() async throws {
        // A resolver whose later answers for the cwd name another folder shows a second lookup,
        // anywhere between the screening and the detail, as that folder, and the count shows it directly.
        let resolver = ChangingResolver(name: "project", thenAnswers: "/elsewhere")
        let watched = try ApprovalRig(check: ApprovalCoordinator.screening(resolve: resolver.resolve))
        let (_, opened) = try await watched.request()
        #expect(opened.detail.place == "project")
        #expect(resolver.lookups == 1)
    }

    @Test func thePhoneIsShownExactlyThePlaceAndTitleTheCheckReturned() async throws {
        // A place and title no lookup could give: the phone shows them only if the coordinator passes
        // on what the check returned instead of deriving them again.
        let relabelled = try ApprovalRig(check: { request, config, away in
            let checked = ApprovalCoordinator.systemCheck(request, config, away)
            return ApprovalCoordinator.Checked(verdict: checked.verdict, place: "screened-folder",
                                               title: "screened-title")
        })
        relabelled.log.titles["session-1"] = "Quarterly plan"
        let (_, opened) = try await relabelled.request()
        #expect(opened.detail.place == "screened-folder")
        #expect(opened.detail.title == "screened-title")
    }

    @Test func aTitleThatChangesDuringTheCheckDoesNotReachThePhone() async throws {
        let gate = CheckGate()
        defer { gate.open() }
        let rig = try ApprovalRig(check: gate.check)
        rig.log.titles["session-1"] = "Screened \u{202E}title"
        _ = rig.send(rig.editLine())
        await gate.waitUntilEntered()
        // Never screened: this one trips the scrubber.
        rig.log.titles["session-1"] = "password: hunter2"
        gate.open()
        try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
        rig.transport.emitOpen()
        try #require(await approvalEventually { !rig.details().isEmpty })
        #expect(rig.details().map(\.detail.title) == ["Screened \u{2039}U+202E\u{203A}title"])
    }

    @Test func aWaiterThatLeavesDuringTheCheckEndsOnceAndNothingIsPublished() async throws {
        let gate = CheckGate()
        defer { gate.open() }
        let rig = try ApprovalRig(check: gate.check)
        let probe = rig.send(rig.editLine())
        await gate.waitUntilEntered()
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
        defer { gate.open() }
        let rig = try ApprovalRig(check: gate.check)
        let probe = rig.send(rig.editLine())
        await gate.waitUntilEntered()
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
        defer { gate.open() }
        let rig = try ApprovalRig(check: gate.check)
        let probe = rig.send(rig.editLine())
        await gate.waitUntilEntered()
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
        defer { gate.open() }
        let rig = try ApprovalRig(check: gate.check)
        var stuck: [WaiterProbe] = []
        for i in 0..<ApprovalCoordinator.maxChecks {
            stuck.append(rig.send(rig.editLine(sid: "session-\(i)")))
            await gate.waitUntilEntered()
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
        // Registration follows the check returning to the coordinator and releasing its slot.
        try #require(await approvalEventually { rig.coordinator.waitingCount == ApprovalCoordinator.maxChecks - 1 })
        let next = rig.send(rig.editLine(sid: "session-next"))
        try #require(await approvalEventually {
            rig.coordinator.waitingCount == ApprovalCoordinator.maxChecks || !next.finishes.isEmpty
        })
        #expect(next.finishes.isEmpty)
        #expect(rig.log.reasons(.approvalSkipped) == ["busy", "busy"])
        #expect(gate.ranOnMain.count == ApprovalCoordinator.maxChecks + 1)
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

// MARK: - The local channel

private func manualConfig() -> RelayConfig { RelayConfig(secret: RelayVectors.secret) }

/// What the fast path hands the coordinator for a tool event or a stop.
@MainActor
private func moved(_ rig: ApprovalRig, _ event: String, sid: String = "session-1", agent: String = "claude",
                   agentID: String? = nil, tool: String? = nil, input: [String: Any]? = nil) {
    rig.coordinator.sessionMoved(agent: agent, sessionID: sid, agentID: agentID, event: event, tool: tool,
                                 input: input)
}

private let sessionEvents = ["Stop", "StopFailure", "Interrupt", "UserPromptSubmit", "SessionEnd"]

/// Both channels on: a phone paired for both agents, the local switch on for both.
@MainActor
private func bothChannels() throws -> ApprovalRig {
    try ApprovalRig(approval: ["claude": true, "codex": true], localOn: ["claude", "codex"])
}

/// A request that both channels hold, and the local request that shares its id.
@MainActor
private func heldByBoth(_ rig: ApprovalRig, sid: String = "session-1", agent: String = "claude",
                        agentID: String? = nil) async throws -> (probe: WaiterProbe, opened: FakePhone.Opened, local: LocalRequest) {
    let (probe, opened) = try await rig.request(sid: sid, agent: agent, agentID: agentID)
    let local = try #require(rig.coordinator.localRequests.first { $0.id == opened.detail.rid })
    return (probe, opened, local)
}

/// A waiter's line whose `tool_input` is the JSON text as written, with `FILE` standing for a file
/// in the project. No Swift dictionary can hold two canonically equivalent names.
@MainActor
private func writtenLine(_ rig: ApprovalRig, tool: String, input: String, sid: String = "session-1") -> Data {
    let line = ApprovalLines.waiter(tool: tool, input: ["HERE": 0], cwd: rig.project, sid: sid)
    let written = input.replacingOccurrences(of: "FILE", with: rig.project + "/a.txt")
    return Data(String(decoding: line, as: UTF8.self).replacingOccurrences(of: #"{"HERE":0}"#, with: written).utf8)
}

/// An `Edit` of `a.txt`, which the phone would take, with `extra` pairs added.
private func writtenEdit(_ extra: String) -> String {
    #"{"file_path":"FILE","old_string":"hello","new_string":"bye",\#(extra)}"#
}

@MainActor
@Suite struct ApprovalCoordinatorLocalTests {
    // MARK: a lost name

    /// Kelvin sign against "K", and one accented letter against two scalars for it.
    private nonisolated static let lostNames: [(name: String, tool: String, input: String, skipped: String)] = [
        ("an MCP tool", "mcp__x__y", #"{"projectKey":"a","project\u212Aey":"b"}"#, "unsupported_tool"),
        ("an extra pair on Bash", "Bash", #"{"command":"ls","projectKey":"a","project\u212Aey":"b"}"#,
         "shell_not_remote"),
        ("the top of an Edit", "Edit", writtenEdit(#""projectKey":1,"project\u212Aey":2"#), "oversize"),
        ("an object inside an Edit", "Edit", writtenEdit(#""meta":{"caf\u00E9":1,"cafe\u0301":2}"#), "oversize"),
        ("an array inside a MultiEdit", "MultiEdit",
         #"{"file_path":"FILE","edits":[{"old_string":"hello","new_string":"bye","projectKey":1,"project\u212Aey":2}]}"#,
         "oversize"),
    ]

    @Test(arguments: lostNames.map(\.name))
    func aRequestThatLostANameCanOnlyBeDeniedAndIsNeverSent(_ name: String) async throws {
        let lost = try #require(Self.lostNames.first { $0.name == name })
        let rig = try bothChannels()
        let probe = rig.send(writtenLine(rig, tool: lost.tool, input: lost.input))
        try #require(await approvalEventually {
            !rig.log.events(.approvalSkipped).isEmpty || !rig.transport.streamCalls.isEmpty
        })
        #expect(rig.log.reasons(.approvalSkipped) == [lost.skipped])
        #expect(rig.transport.streamCalls.isEmpty && rig.transport.published.isEmpty)

        let offered = try #require(rig.coordinator.localRequests.first)
        #expect(!offered.canAllow)
        #expect(offered.inputDigest == nil)
        #expect(offered.detail.rows.isEmpty, "neither name's value is shown as if it were the request")
        #expect(ApprovalCardView.spokenDetail(offered).hasSuffix(ApprovalCardView.notWholeNotice))
        #expect(!rig.coordinator.decideLocally(offered.id, .allow))
        #expect(probe.finishes.isEmpty)
        #expect(rig.coordinator.decideLocally(offered.id, .deny))
        #expect(probe.finishes == [.deny])
    }

    /// One name that no other is equivalent to, and names that only look alike.
    private nonisolated static let keptNames = [
        #""project\u212Aey":1"#,
        #""time":1,"tim\u0435":2"#,
        #""meta":[{"project\u212Aey":1,"caf\u00E9":2}]"#,
    ]

    @Test(arguments: keptNames)
    func aRequestWhoseNamesAllSurviveStaysAllowableAndEligible(_ pairs: String) async throws {
        let rig = try bothChannels()
        let shell = rig.send(writtenLine(rig, tool: "Bash", input: #"{"command":"ls",\#(pairs)}"#))
        try #require(await approvalEventually { !rig.log.events(.approvalSkipped).isEmpty })
        let offered = try #require(rig.coordinator.localRequests.first)
        #expect(offered.canAllow)
        #expect(offered.inputDigest != nil)
        #expect(rig.coordinator.decideLocally(offered.id, .allow))
        #expect(shell.finishes == [.allow])

        _ = rig.send(writtenLine(rig, tool: "Edit", input: writtenEdit(pairs), sid: "session-2"))
        try #require(await approvalEventually {
            rig.log.events(.approvalSkipped).count > 1 || !rig.transport.streamCalls.isEmpty
        })
        #expect(rig.log.reasons(.approvalSkipped) == ["shell_not_remote"])
        #expect(!rig.transport.streamCalls.isEmpty)
    }

    // MARK: local only, no pairing

    @Test(arguments: [ReplyDecision.allow, .deny])
    func aLocalOnlyRequestIsOfferedWithoutAPairingAndAnswersOnce(decision: ReplyDecision) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        #expect(rig.log.listening == [true])
        let probe = rig.send(rig.bashLine("ls -la"))
        let offered = try #require(rig.coordinator.localRequests.first)
        #expect(rig.coordinator.localRequests.count == 1)
        #expect(offered.agent == "claude" && offered.sessionID == "session-1" && offered.tool == "Bash")
        #expect(offered.cwd == rig.project && offered.canAllow)
        #expect(offered.id.count == 22, "16 random bytes, base64url")
        #expect(rig.log.localLists.last == [offered])
        #expect(probe.finishes.isEmpty)
        #expect(rig.transport.streamCalls.isEmpty && rig.transport.published.isEmpty)

        rig.scheduler.advance(by: 2)
        #expect(rig.coordinator.decideLocally(offered.id, decision))
        #expect(probe.finishes == [decision])
        #expect(rig.coordinator.localRequests.isEmpty && rig.log.localLists.last?.isEmpty == true)
        #expect(rig.log.localDecisions.map(\.decision) == [decision])
        #expect(rig.log.localDecisions.first?.request == offered)

        #expect(!rig.coordinator.decideLocally(offered.id, decision))
        #expect(!rig.coordinator.decideLocally(offered.id, decision == .allow ? .deny : .allow))
        #expect(probe.finishes == [decision], "a second call changes nothing")
        #expect(rig.log.localDecisions.count == 1)

        let decided = try #require(rig.log.events(.localDecision).first)
        #expect(rig.log.events(.localDecision).count == 1)
        #expect(decided.decision == decision.rawValue && decided.ms == 2000 && decided.rid == offered.id)
        #expect(decided.agent == "claude" && decided.tool == "Bash" && decided.sid == "session-")
    }

    /// Codex names the host of a network request only in `description`; Claude Code's is the agent's prose.
    @Test func aDescriptionIsARowForACodexRequestAndLeftOutForClaudeCode() throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let input: [String: Any] = ["command": "npm install",
                                    "description": "network-access https://registry.npmjs.org:443"]
        for agent in ["codex", "claude"] {
            _ = rig.send(ApprovalLines.waiter(tool: "Bash", input: input, cwd: rig.project, agent: agent))
        }
        let codex = try #require(rig.coordinator.localRequests.first { $0.agent == "codex" })
        let claude = try #require(rig.coordinator.localRequests.first { $0.agent == "claude" })
        #expect(codex.detail.rows.map(ApprovalDetail.spoken)
            == ["npm install", "field description: \"network-access https://registry.npmjs.org:443\""])
        #expect(claude.detail.rows.map(ApprovalDetail.spoken) == ["npm install"])
        #expect(codex.canAllow && claude.canAllow)
    }

    /// A Codex session running hooks imported from Claude Code asks as `claude`; only its `turn_id`
    /// says whose request it is.
    @Test(arguments: [("a text", "turn-1" as Any), ("an empty string", "" as Any), ("a number", 5 as Any),
                      ("null", NSNull() as Any)])
    func aClaudeLabelledRequestWithATurnIDShowsItsDescription(_ name: String, _ turn: Any) throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        var event: [String: Any] = [
            "session_id": "session-1", "cwd": rig.project, "permission_mode": "default", "tool_name": "Bash",
            "tool_input": ["command": "npm install", "description": "network-access https://registry.npmjs.org:443"]]
        _ = rig.send(ApprovalLines.waiter(["v": 1, "agent": "claude", "pid": 1, "tty": "", "event": event]))
        event["turn_id"] = turn
        _ = rig.send(ApprovalLines.waiter(["v": 1, "agent": "claude", "pid": 1, "tty": "", "event": event]))
        let offered = rig.coordinator.localRequests
        try #require(offered.count == 2, "\(name): both requests are offered")
        #expect(offered[0].detail.rows.map(ApprovalDetail.spoken) == ["npm install"], "\(name): without it")
        #expect(offered[1].detail.rows.map(ApprovalDetail.spoken)
            == ["npm install", "field description: \"network-access https://registry.npmjs.org:443\""], "\(name)")
        #expect(offered.allSatisfy { $0.agent == "claude" && $0.canAllow }, "\(name): nothing else changes")
        #expect(offered[0].inputDigest == offered[1].inputDigest, "\(name)")
    }

    @Test(arguments: [("a rollout path", "/h/.codex/sessions/rollout-1.jsonl" as Any, "/h/.codex/sessions/rollout-1.jsonl" as String?),
                      ("an empty string", "" as Any, nil), ("a number", 5 as Any, nil),
                      ("a list", ["x"] as Any, nil), ("null", NSNull() as Any, nil)])
    func aRequestCarriesItsTranscriptPathOnlyWhenItIsAText(_ name: String, _ sent: Any, _ expected: String?) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        let event: [String: Any] = [
            "session_id": "session-1", "cwd": rig.project, "permission_mode": "default", "tool_name": "Bash",
            "tool_input": ["command": "ls"], "transcript_path": sent]
        let probe = rig.send(ApprovalLines.waiter(["v": 1, "agent": "codex", "pid": 1, "tty": "", "event": event]))
        let offered = try #require(rig.coordinator.localRequests.first, "\(name): the request is still offered")
        #expect(offered.transcriptPath == expected, "\(name)")
        #expect(probe.finishes.isEmpty)
    }

    @Test func anUnknownIdAndAnAllowOnARequestThatCannotBeAllowedAreRefusedAndNothingFinishes() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        #expect(!rig.coordinator.decideLocally("no-such-id", .deny))
        #expect(!rig.coordinator.decideLocally("no-such-id", .allow))
        // An oversize request is not shown whole: Deny only.
        let probe = rig.send(ApprovalLines.waiter(tool: "Bash", input: nil, cwd: rig.project, oversize: true))
        let big = try #require(rig.coordinator.localRequests.first)
        #expect(!big.canAllow)
        #expect(!rig.coordinator.decideLocally(big.id, .allow))
        #expect(probe.finishes.isEmpty && rig.coordinator.localRequests == [big])
        #expect(rig.log.events(.localDecision).isEmpty && rig.log.localDecisions.isEmpty)
        #expect(rig.coordinator.decideLocally(big.id, .deny))
        #expect(probe.finishes == [.deny])
    }

    @Test func aRequestIsOfferedWithTheSameIdTheAuditAndThePhoneUse() async throws {
        let rig = try bothChannels()
        let (probe, opened, local) = try await heldByBoth(rig)
        #expect(local.id == opened.detail.rid)
        let offered = try #require(rig.log.events(.localOffered).first)
        #expect(offered.rid == opened.detail.rid && offered.agent == "claude" && offered.tool == "Edit")
        #expect(offered.digest == String(opened.detail.digest.prefix(8)))
        #expect(offered.sid == "session-")
        #expect(probe.finishes.isEmpty)
    }

    // MARK: not offered

    @Test func withTheSwitchOffNothingIsOfferedAndTheRequestEndsUnansweredQuietly() async throws {
        let rig = try ApprovalRig(config: manualConfig())
        let probe = rig.send(rig.bashLine())
        try #require(await settled(probe))
        #expect(probe.unanswered && rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.listening.isEmpty)
        #expect(rig.log.events(.localOffered).isEmpty && rig.log.events(.approvalSkipped).isEmpty)
        #expect(rig.log.localLists.isEmpty)
    }

    @Test func theSwitchIsPerAgent() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        let codex = rig.send(rig.bashLine(agent: "codex"))
        #expect(codex.unanswered && rig.coordinator.localRequests.isEmpty)
        let claude = rig.send(rig.bashLine(agent: "claude"))
        #expect(claude.finishes.isEmpty && rig.coordinator.localRequests.count == 1)
    }

    @Test func aSessionTheStoreDoesNotKnowIsNotOffered() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        rig.log.unknownSessions = ["ghost-session"]
        let probe = rig.send(rig.bashLine(sid: "ghost-session"))
        #expect(probe.unanswered && rig.coordinator.localRequests.isEmpty)
        let skipped = try #require(rig.log.events(.approvalSkipped).first)
        #expect(skipped.reason == "local_unknown_session" && skipped.agent == "claude" && skipped.tool == "Bash")
        #expect(rig.log.events(.localOffered).isEmpty)
    }

    @Test(arguments: ["AskUserQuestion", "ExitPlanMode"])
    func anInteractionToolIsNotOffered(tool: String) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        let probe = rig.send(ApprovalLines.waiter(tool: tool, input: ["questions": []], cwd: rig.project))
        #expect(probe.unanswered && rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.reasons(.approvalSkipped) == ["local_interaction_tool"])
        #expect(rig.log.events(.localOffered).isEmpty)
    }

    @Test func theFifthRequestOfASessionIsNotOfferedAndAnotherSessionStillIs() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        let first = (0..<4).map { rig.send(rig.bashLine("echo \($0)")) }
        #expect(rig.coordinator.localRequests.count == 4)
        let fifth = rig.send(rig.bashLine("echo 4"))
        #expect(fifth.unanswered)
        #expect(rig.log.reasons(.approvalSkipped) == ["local_session_cap"])
        #expect(rig.coordinator.localRequests.count == 4 && first.allSatisfy { $0.finishes.isEmpty })
        let other = rig.send(rig.bashLine("echo 5", sid: "session-2"))
        #expect(other.finishes.isEmpty && rig.coordinator.localRequests.count == 5)
        // A slot frees when one of the four ends.
        #expect(rig.coordinator.decideLocally(rig.coordinator.localRequests[0].id, .deny))
        let again = rig.send(rig.bashLine("echo 6"))
        #expect(again.finishes.isEmpty && rig.coordinator.localRequests.count == 5)
    }

    @Test func aShellCommandIsOfferedOnlyInTheIslandAndNeverToThePhone() async throws {
        let rig = try bothChannels()
        let probe = rig.send(rig.bashLine("rm -rf build"))
        try #require(await approvalEventually { rig.log.reasons(.approvalSkipped).contains("shell_not_remote") })
        await approvalSettle()
        #expect(rig.coordinator.localRequests.count == 1 && probe.finishes.isEmpty)
        #expect(rig.transport.published.isEmpty && rig.transport.streamCalls.isEmpty)
        #expect(rig.coordinator.decideLocally(rig.coordinator.localRequests[0].id, .allow))
        #expect(probe.finishes == [.allow])
    }

    // MARK: both channels

    @Test func aPhoneReplyAnswersTheWaiterAndRemovesTheLocalRequest() async throws {
        let rig = try bothChannels()
        let (probe, opened, local) = try await heldByBoth(rig)
        #expect(rig.coordinator.localRequests == [local])
        rig.transport.emit(rig.phone.reply(opened, decision: "deny"))
        try #require(await settled(probe))
        #expect(probe.finishes == [.deny])
        #expect(rig.coordinator.localRequests.isEmpty && rig.log.localLists.last?.isEmpty == true)
        #expect(!rig.coordinator.decideLocally(local.id, .allow))
        #expect(probe.finishes == [.deny])
    }

    @Test func aLocalAnswerWinsAndAPhoneReplyAfterItDecidesNothing() async throws {
        let rig = try bothChannels()
        let (probe, opened, local) = try await heldByBoth(rig)
        #expect(rig.coordinator.decideLocally(local.id, .deny))
        rig.transport.emit(rig.phone.reply(opened, decision: "allow"))
        try #require(await approvalEventually { rig.acks().count == 1 })
        #expect(probe.finishes == [.deny] && rig.acks().map(\.result) == ["late"])
    }

    enum PhoneClose: String, CaseIterable, CustomTestStringConvertible {
        case pause, unpair, changedRecord, streamFailure, flood, failedPublish
        var testDescription: String { rawValue }

        /// Whether a reply can still be read afterwards: the stream and table survive only a failed publish.
        var streamSurvives: Bool { self == .failedPublish }
    }

    /// A Claude request both channels hold, and a Codex request only the phone holds (its switch is off).
    private func heldAndPhoneOnly(_ rig: ApprovalRig) async throws -> (held: WaiterProbe, phoneOnly: WaiterProbe) {
        let held = rig.send(rig.editLine(sid: "session-a"))
        let phoneOnly = rig.send(rig.editLine(sid: "session-b", agent: "codex"))
        try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
        rig.transport.emitOpen()
        try #require(await approvalEventually { rig.details().count == 2 })
        return (held, phoneOnly)
    }

    private func close(_ close: PhoneClose, _ rig: ApprovalRig) async throws {
        switch close {
        case .pause: try rig.notifications.setPaused(true)
        case .unpair: try rig.notifications.unpair()
        case .changedRecord: try rig.notifications.setAlertEnabled(false, bucket: "claude", moment: .finished)
        case .streamFailure: rig.transport.failStream()
        case .flood: for _ in 0..<31 { rig.transport.emit(Data("junk".utf8)) }
        case .failedPublish: try #require(await approvalEventually { !rig.log.events(.relayError).isEmpty })
        }
    }

    @Test(arguments: PhoneClose.allCases)
    func closingThePhoneChannelLeavesAWaiterTheIslandHoldsAndEndsOneItDoesNot(kind: PhoneClose) async throws {
        let rig = try ApprovalRig(approval: ["claude": true, "codex": true], localOn: ["claude"])
        if kind == .failedPublish { rig.transport.failPublishes { $0.message?.hasPrefix("{") == false } }
        let (held, phoneOnly) = try await heldAndPhoneOnly(rig)
        let local = try #require(rig.coordinator.localRequests.first)
        try await close(kind, rig)
        try #require(await settled(phoneOnly))
        await approvalSettle()
        #expect(phoneOnly.unanswered)
        #expect(held.finishes.isEmpty && rig.coordinator.localRequests == [local])
        #expect(rig.coordinator.waitingCount == 1)
        #expect(rig.coordinator.decideLocally(local.id, .allow))
        #expect(held.finishes == [.allow])
    }

    @Test(arguments: PhoneClose.allCases)
    func closingThePhoneChannelOfAWaiterWithNoLocalChannelEndsItUnanswered(kind: PhoneClose) async throws {
        let rig = try ApprovalRig()
        if kind == .failedPublish { rig.transport.failPublishes { $0.message?.hasPrefix("{") == false } }
        let probe = rig.send(rig.editLine())
        try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
        rig.transport.emitOpen()
        try #require(await approvalEventually { rig.details().count == 1 })
        try await close(kind, rig)
        try #require(await settled(probe))
        #expect(probe.unanswered && rig.coordinator.waitingCount == 0)
    }

    @Test func theLocalSwitchGoingOffLeavesAPhoneHeldWaiterWaiting() async throws {
        let rig = try bothChannels()
        let (held, opened, local) = try await heldByBoth(rig, sid: "session-a")
        let (codexHeld, _, codexLocal) = try await heldByBoth(rig, sid: "session-b", agent: "codex")

        rig.setLocal("claude", false)
        #expect(held.finishes.isEmpty && codexHeld.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == [codexLocal])
        #expect(rig.log.localLists.last == [codexLocal])
        #expect(!rig.coordinator.decideLocally(local.id, .allow), "the card is gone")
        #expect(rig.log.reasons(.localAnswer) == ["switched_off"])
        #expect(rig.log.events(.localOff).map(\.agent) == ["claude"])

        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(held))
        #expect(held.finishes == [.allow], "the phone still answers it")
    }

    @Test func theLocalSwitchGoingOffEndsALocalOnlyWaiterOfThatAgentAndNoOther() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let claude = rig.send(rig.bashLine("a"))
        let claudeToo = rig.send(rig.bashLine("b", sid: "session-2"))
        let codex = rig.send(rig.bashLine("c", sid: "session-3", agent: "codex"))
        rig.setLocal("claude", false)
        #expect(claude.unanswered && claudeToo.unanswered && codex.finishes.isEmpty)
        #expect(rig.coordinator.localRequests.map(\.sessionID) == ["session-3"])
        #expect(rig.log.reasons(.localAnswer) == ["switched_off", "switched_off"])
        #expect(rig.log.listening == [true], "the other switch keeps the socket open")
        rig.setLocal("codex", false)
        #expect(codex.unanswered && rig.log.listening == [true, false])
    }

    // MARK: a reply after the phone channel closed

    enum Close: String, CaseIterable, CustomTestStringConvertible {
        case cardAllow, cardDeny, handBack, postToolUse, postToolUseFailure, stop, stopFailure, interrupt
        case userPromptSubmit, sessionEnd, subagentStop, waiterGone, expiry, presenceReturn, failedPublish
        var testDescription: String { rawValue }
    }

    @Test(arguments: Close.allCases)
    func aSignedAllowAfterThePhoneChannelClosedDecidesNothingAndGetsOneLateAcknowledgement(kind: Close) async throws {
        let rig = try bothChannels()
        let agent = kind == .presenceReturn ? "codex" : "claude"
        let agentID = kind == .subagentStop ? "w1" : nil
        if kind == .failedPublish { rig.transport.failPublishes { $0.message?.hasPrefix("{") == false } }

        let probe: WaiterProbe
        let opened: FakePhone.Opened
        if kind == .failedPublish {
            probe = rig.send(rig.editLine())
            try #require(await approvalEventually { !rig.transport.streamCalls.isEmpty })
            rig.transport.emitOpen()
            try #require(await approvalEventually { rig.log.events(.relayError).count == 1 })
            opened = try #require(rig.details().last)
        } else {
            (probe, opened) = try await rig.request(agent: agent, agentID: agentID)
        }
        let local = try #require(rig.coordinator.localRequests.first)
        let phoneOnlyClosed = kind == .presenceReturn || kind == .failedPublish

        switch kind {
        case .cardAllow: #expect(rig.coordinator.decideLocally(local.id, .allow))
        case .cardDeny: #expect(rig.coordinator.decideLocally(local.id, .deny))
        case .handBack: rig.coordinator.handBack(sessionID: "session-1")
        case .postToolUse: moved(rig, "PostToolUse", tool: "Edit")
        case .postToolUseFailure: moved(rig, "PostToolUseFailure", tool: "Edit")
        case .stop: moved(rig, "Stop")
        case .stopFailure: moved(rig, "StopFailure")
        case .interrupt: moved(rig, "Interrupt")
        case .userPromptSubmit: moved(rig, "UserPromptSubmit")
        case .sessionEnd: moved(rig, "SessionEnd")
        case .subagentStop: moved(rig, "SubagentStop", agentID: "w1")
        case .waiterGone: probe.gone?()
        case .expiry:
            try await awaitTimer(rig, 300)
            rig.scheduler.advance(by: 300)
        case .presenceReturn:
            try await awaitTimer(rig, ApprovalCoordinator.presencePoll)
            rig.presence.away = false
            rig.scheduler.advance(by: ApprovalCoordinator.presencePoll)
        case .failedPublish: break
        }
        if phoneOnlyClosed {
            try #require(await approvalEventually { rig.log.events(.localAnswer).count == (kind == .presenceReturn ? 1 : 0) })
            await approvalSettle()
            #expect(probe.finishes.isEmpty && rig.coordinator.localRequests == [local])
        } else {
            try #require(await settled(probe))
            #expect(rig.coordinator.localRequests.isEmpty && rig.log.localLists.last?.isEmpty == true)
        }
        let finishes = probe.finishes

        rig.transport.emit(rig.phone.reply(opened))
        try #require(await approvalEventually { rig.acks().count == 1 })
        rig.transport.emit(rig.phone.reply(opened))
        await approvalSettle()
        #expect(probe.finishes == finishes, "the reply reached no finish")
        #expect(rig.acks().map(\.result) == ["late"], "exactly one late acknowledgement")
        if phoneOnlyClosed {
            #expect(rig.coordinator.localRequests == [local])
            #expect(rig.coordinator.decideLocally(local.id, .deny))
            #expect(probe.finishes == [.deny])
        }
    }

    @Test(arguments: [PhoneClose.pause, .unpair, .changedRecord, .streamFailure, .flood])
    func aReplyAfterTheWholeTableWasDroppedIsNotReadAndTheIslandKeepsItsRequest(kind: PhoneClose) async throws {
        let rig = try bothChannels()
        let (probe, opened, local) = try await heldByBoth(rig)
        try await close(kind, rig)
        try #require(await approvalEventually { rig.transport.streamsEnded == 1 })
        await approvalSettle()
        let published = rig.transport.published.count
        rig.transport.emit(rig.phone.reply(opened))
        await approvalSettle()
        #expect(probe.finishes.isEmpty && rig.coordinator.localRequests == [local])
        #expect(rig.transport.published.count == published && rig.acks().isEmpty)
        #expect(rig.coordinator.decideLocally(local.id, .allow))
        #expect(probe.finishes == [.allow])
    }

    // MARK: hand-back

    @Test func aHandBackEndsEveryRequestOfThatSessionForBothAgentsAndNoOtherSession() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let claudeOne = rig.send(rig.bashLine("one", sid: "shared"))
        let claudeTwo = rig.send(rig.bashLine("two", sid: "shared"))
        let codex = rig.send(rig.bashLine("three", sid: "shared", agent: "codex"))
        let claudeOther = rig.send(rig.bashLine("four", sid: "other"))
        let codexOther = rig.send(rig.bashLine("five", sid: "other-codex", agent: "codex"))
        #expect(rig.coordinator.localRequests.count == 5)

        rig.coordinator.handBack(sessionID: "shared")
        #expect(claudeOne.unanswered && claudeTwo.unanswered && codex.unanswered)
        #expect(claudeOther.finishes.isEmpty && codexOther.finishes.isEmpty)
        #expect(rig.coordinator.localRequests.map(\.sessionID) == ["other", "other-codex"])
        #expect(rig.log.reasons(.localAnswer) == ["handed_back", "handed_back", "handed_back"])
        rig.coordinator.handBack(sessionID: "shared")
        rig.coordinator.handBack(sessionID: "nobody")
        #expect(rig.log.events(.localAnswer).count == 3 && claudeOther.finishes.isEmpty)
    }

    // MARK: end conditions, for a Claude and a Codex request each

    @Test(arguments: [("claude", "Bash"), ("codex", "Edit")])
    func otherToolEventsMatchInputOrEndTheOldestOfThatTool(agent: String, tool: String) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let key = tool == "Bash" ? "command" : "file_path"
        func request(_ value: String) -> WaiterProbe {
            rig.send(ApprovalLines.waiter(tool: tool, input: [key: value],
                                          cwd: rig.project, agent: agent))
        }
        let one = request("one"), two = request("two"), three = request("three")
        let ids = rig.coordinator.localRequests.map(\.id)

        moved(rig, "PostToolUse", agent: agent, tool: tool, input: [key: "two"])
        #expect(two.unanswered && one.finishes.isEmpty && three.finishes.isEmpty)
        #expect(rig.coordinator.localRequests.map(\.id) == [ids[0], ids[2]])
        #expect(rig.log.events(.localAnswer).first?.rid == ids[1] && rig.log.reasons(.localAnswer) == ["session_moved"])

        moved(rig, "PostToolUseFailure", agent: agent, tool: tool, input: [key: "another"])
        #expect(one.unanswered && three.finishes.isEmpty)
        moved(rig, "PostToolUse", agent: agent, tool: tool)
        #expect(three.unanswered)
        #expect(rig.log.reasons(.localAnswer) == ["session_moved", "session_moved", "session_moved"])
        moved(rig, "PostToolUse", agent: agent, tool: tool)
        #expect(rig.log.events(.localAnswer).count == 3 && rig.coordinator.localRequests.isEmpty)
        for probe in [one, two, three] { #expect(probe.finishes.count == 1) }
    }

    @Test(arguments: ["PostToolUse", "PostToolUseFailure"])
    func anotherCodexBashCommandLeavesThePendingApprovalsUntilTheirOwnCompletions(event: String) throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        func request(_ command: String) -> WaiterProbe {
            rig.send(ApprovalLines.waiter(tool: "Bash", input: ["command": command, "description": "run \(command)"],
                                          cwd: rig.project, agent: "codex"))
        }
        let one = request("echo one"), two = request("echo two…")
        let cards = rig.coordinator.localRequests
        try #require(cards.count == 2)

        moved(rig, event, agent: "codex", tool: "Bash", input: ["command": "echo unrelated"])
        #expect(one.finishes.isEmpty && two.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == cards)
        #expect(rig.log.events(.localAnswer).isEmpty)

        moved(rig, event, agent: "codex", tool: "Bash", input: ["command": "echo two…"])
        #expect(two.unanswered && one.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == [cards[0]])
        moved(rig, event, agent: "codex", tool: "Bash", input: ["command": "echo one"])
        #expect(one.unanswered && two.unanswered)
        #expect(rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.events(.localAnswer).compactMap(\.rid) == [cards[1].id, cards[0].id])
    }

    @Test func codexWorkersWithIdenticalCommandsKeepSeparateWaiters() throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        let firstPath = "/tmp/rollout-2026-12-20T12-00-00-01000000-0000-0000-0000-000000000001.jsonl"
        let secondPath = "/tmp/rollout-2026-12-20T12-00-00-01000000-0000-0000-0000-000000000002.jsonl"
        func envelope(_ event: String, path: String?) -> [String: Any] {
            let request = event == "PermissionRequest"
            var input = ["command": "echo worker"]
            if request { input["description"] = "Check worker output" }
            var hook: [String: Any] = [
                "hook_event_name": event, "session_id": "session-1", "cwd": rig.project,
                "permission_mode": "default", "tool_name": "Bash", "tool_input": input,
            ]
            hook["transcript_path"] = path
            if !request { hook["tool_use_id"] = "worker-call" }
            return ["v": 1, "agent": "codex", "event": hook]
        }
        let first = rig.send(ApprovalLines.waiter(envelope("PermissionRequest", path: firstPath)))
        let second = rig.send(ApprovalLines.waiter(envelope("PermissionRequest", path: secondPath)))
        let cards = rig.coordinator.localRequests
        try #require(cards.count == 2)

        rig.coordinator.sessionMoved(envelope: envelope("PostToolUse", path: secondPath))
        #expect(second.unanswered && first.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == [cards[0]])
        rig.coordinator.sessionMoved(envelope: envelope("PostToolUseFailure", path: secondPath))
        rig.coordinator.sessionMoved(envelope: envelope("PostToolUseFailure", path: nil))
        #expect(first.finishes.isEmpty && rig.coordinator.localRequests == [cards[0]])
        rig.coordinator.sessionMoved(envelope: envelope("PostToolUseFailure", path: firstPath))
        #expect(first.unanswered && second.unanswered)
        #expect(rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.events(.localAnswer).compactMap(\.rid) == [cards[1].id, cards[0].id])
    }

    @Test func aCodexBashEventWithoutACommandKeepsAnApprovableWaiterUntilDisconnect() throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        let probe = rig.send(rig.bashLine("echo pending", agent: "codex"))
        let card = try #require(rig.coordinator.localRequests.first)
        try #require(card.canAllow)

        moved(rig, "PostToolUse", agent: "codex", tool: "Bash")
        moved(rig, "PostToolUseFailure", agent: "codex", tool: "Bash", input: ["description": "missing command"])
        #expect(probe.finishes.isEmpty && rig.coordinator.localRequests == [card])
        #expect(rig.log.events(.localAnswer).isEmpty)

        probe.gone?()
        #expect(probe.unanswered && rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.reasons(.localAnswer) == ["waiter_gone"])
    }

    @Test func aHookClippedCodexBashEventCannotMatchAWholeCommandEndingInAnEllipsis() throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        let command = "echo " + String(repeating: "x", count: 1600)
        let trimmed = try #require(HookDialect.claudeV1.event(from: ["tool_input": ["command": command]]))
        let input = try #require(trimmed["tool_input"] as? [String: String])
        let clipped = try #require(input["command"])
        try #require(HookDialect.isClippedToolInputString(clipped) && clipped != command)
        let unrelated = rig.send(rig.bashLine("echo unrelated", agent: "codex"))
        let samePrefix = rig.send(rig.bashLine(clipped, agent: "codex"))
        let cards = rig.coordinator.localRequests
        try #require(cards.count == 2 && cards[0].canAllow)

        moved(rig, "PostToolUseFailure", agent: "codex", tool: "Bash", input: input)
        #expect(unrelated.finishes.isEmpty && samePrefix.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == cards)
        #expect(rig.log.events(.localAnswer).isEmpty)

        moved(rig, "Stop", agent: "codex")
        #expect(unrelated.unanswered && samePrefix.unanswered && rig.coordinator.localRequests.isEmpty)
    }

    @Test(arguments: [false, true])
    func anAmbiguousCodexBashCompletionLeavesBothWaitersForTheirOwnCleanup(oversize: Bool) throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        let shown = rig.send(rig.bashLine("echo pending", agent: "codex"))
        let other = rig.send(ApprovalLines.waiter(tool: "Bash", input: oversize ? nil : [
            "command": "echo pending", "description": "A second call",
        ], cwd: rig.project, agent: "codex", oversize: oversize))
        let cards = rig.coordinator.localRequests
        try #require(cards.count == 2 && cards[0].canAllow)
        #expect(cards[1].canAllow == !oversize)

        moved(rig, "PostToolUse", agent: "codex", tool: "Bash", input: ["command": "echo pending"])
        #expect(shown.finishes.isEmpty && other.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == cards)
        #expect(rig.log.events(.localAnswer).isEmpty)

        other.gone?()
        #expect(other.unanswered && shown.finishes.isEmpty)
        #expect(rig.coordinator.localRequests == [cards[0]])
        shown.gone?()
        #expect(shown.unanswered && rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.reasons(.localAnswer) == ["waiter_gone", "waiter_gone"])
    }

    @Test(arguments: ["claude", "codex"])
    func anEventForAnotherSessionSubagentToolOrAgentEndsNothing(agent: String) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let other = agent == "claude" ? "codex" : "claude"
        let probe = rig.send(rig.bashLine("echo", agent: agent))
        let sub = rig.send(rig.bashLine("echo sub", sid: "session-2", agent: agent, agentID: "w1"))
        moved(rig, "PostToolUse", sid: "session-9", agent: agent, tool: "Bash")
        moved(rig, "PostToolUse", agent: agent, agentID: "w1", tool: "Bash")  // a subagent's tool, not the main agent's
        moved(rig, "PostToolUse", sid: "session-2", agent: agent, tool: "Bash")  // the main agent's, not the subagent's
        moved(rig, "PostToolUse", agent: agent, tool: "Edit")
        moved(rig, "PostToolUse", agent: agent, tool: nil)
        moved(rig, "PostToolUse", agent: other, tool: "Bash")
        moved(rig, "Stop", sid: "session-9", agent: agent)
        moved(rig, "Stop", agent: other)
        moved(rig, "SubagentStop", agent: agent, agentID: "w1")  // session-1 has no such subagent
        moved(rig, "SubagentStop", sid: "session-2", agent: agent, agentID: "w2")
        moved(rig, "SubagentStop", sid: "session-2", agent: agent, agentID: nil)
        moved(rig, "PreToolUse", agent: agent, tool: "Bash")
        moved(rig, "Notification", agent: agent)
        #expect(probe.finishes.isEmpty && sub.finishes.isEmpty)
        #expect(rig.coordinator.localRequests.count == 2 && rig.log.events(.localAnswer).isEmpty)
    }

    @Test(arguments: ["claude", "codex"], sessionEvents)
    func aSessionEventEndsEveryRequestOfThatSessionOnce(agent: String, event: String) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let a = rig.send(rig.bashLine("a", agent: agent))
        let b = rig.send(rig.bashLine("b", agent: agent, agentID: "w1"))
        let elsewhere = rig.send(rig.bashLine("c", sid: "session-2", agent: agent))
        moved(rig, event, agent: agent)
        #expect(a.unanswered && b.unanswered && elsewhere.finishes.isEmpty)
        #expect(rig.log.reasons(.localAnswer) == ["session_moved", "session_moved"])
        moved(rig, event, agent: agent)
        #expect(a.finishes.count == 1 && b.finishes.count == 1 && rig.log.events(.localAnswer).count == 2)
        #expect(rig.coordinator.localRequests.map(\.sessionID) == ["session-2"])
    }

    @Test(arguments: ["claude", "codex"])
    func aSubagentStopEndsOnlyThatSubagentsRequests(agent: String) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let w1a = rig.send(rig.bashLine("a", agent: agent, agentID: "w1"))
        let w1b = rig.send(rig.bashLine("b", agent: agent, agentID: "w1"))
        let w2 = rig.send(rig.bashLine("c", agent: agent, agentID: "w2"))
        let main = rig.send(rig.bashLine("d", agent: agent))
        moved(rig, "SubagentStop", agent: agent, agentID: "w1")
        #expect(w1a.unanswered && w1b.unanswered && w2.finishes.isEmpty && main.finishes.isEmpty)
        #expect(rig.log.reasons(.localAnswer) == ["session_moved", "session_moved"])
    }

    @Test(arguments: ["claude", "codex"])
    func theHooksOwnExitIsAWaiterGoneAndEndsThatRequestOnce(agent: String) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let gone = rig.send(rig.bashLine("a", agent: agent))
        let stays = rig.send(rig.bashLine("b", sid: "session-2", agent: agent))
        gone.gone?()
        gone.gone?()
        #expect(gone.unanswered && stays.finishes.isEmpty)
        #expect(rig.log.reasons(.localAnswer) == ["waiter_gone"])
        #expect(rig.coordinator.localRequests.map(\.sessionID) == ["session-2"])
    }

    @Test(arguments: ["claude", "codex"])
    func aPhoneAdmittedRequestEndedByAnEventFreesItsSlotExactlyOnce(agent: String) async throws {
        let rig = try ApprovalRig(approval: ["claude": true, "codex": true])
        var held: [WaiterProbe] = []
        for i in 0..<4 { held.append(try await rig.request(sid: "session-\(i)", agent: agent, newText: "n\(i)").probe) }
        moved(rig, "Stop", sid: "session-0", agent: agent)
        moved(rig, "Stop", sid: "session-0", agent: agent)
        held[0].gone?()
        #expect(held[0].unanswered && rig.log.reasons(.localAnswer) == ["session_moved"])
        let (fifth, _) = try await rig.request(sid: "session-4", agent: agent, newText: "n4")
        #expect(fifth.finishes.isEmpty)
        let sixth = rig.send(rig.editLine(sid: "session-5", agent: agent))
        try #require(await settled(sixth))
        #expect(rig.log.reasons(.approvalSkipped) == ["too_many_pending"], "one slot was freed, not two")
    }

    // MARK: presence

    @Test func presenceReturningEndsAPhoneOnlyCodexWaiterAndTouchesNoClaudeWaiter() async throws {
        let rig = try ApprovalRig(approval: ["claude": true, "codex": true], localOn: ["claude"])
        let (claude, claudeOpened, claudeLocal) = try await heldByBoth(rig, sid: "session-a")
        let (codex, codexOpened) = try await rig.request(sid: "session-b", agent: "codex")
        try await awaitTimer(rig, ApprovalCoordinator.presencePoll)
        rig.presence.away = false
        rig.scheduler.advance(by: ApprovalCoordinator.presencePoll)

        try #require(await settled(codex))
        #expect(codex.unanswered, "no island holds it, so it ends")
        #expect(claude.finishes.isEmpty && rig.coordinator.localRequests == [claudeLocal])
        #expect(rig.log.reasons(.localAnswer) == ["returned"])
        rig.transport.emit(rig.phone.reply(codexOpened))
        try #require(await approvalEventually { rig.acks().count == 1 })
        #expect(rig.acks().map(\.result) == ["late"] && codex.decisions.isEmpty)
        // The Claude waiter is untouched and still answers from the phone.
        rig.transport.emit(rig.phone.reply(claudeOpened))
        try #require(await settled(claude))
        #expect(claude.finishes == [.allow])
    }

    @Test func aCodexWaiterTheIslandHoldsStaysWhenThePhoneChannelCloses() async throws {
        let rig = try bothChannels()
        let (probe, opened, local) = try await heldByBoth(rig, agent: "codex")
        try await awaitTimer(rig, ApprovalCoordinator.presencePoll)
        rig.presence.away = false
        rig.scheduler.advance(by: ApprovalCoordinator.presencePoll)
        try #require(await approvalEventually { rig.log.reasons(.localAnswer) == ["returned"] })
        await approvalSettle()
        #expect(probe.finishes.isEmpty && rig.coordinator.localRequests == [local])
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await approvalEventually { rig.acks().count == 1 })
        #expect(probe.finishes.isEmpty && rig.acks().map(\.result) == ["late"])
        #expect(rig.coordinator.decideLocally(local.id, .allow))
    }

    @Test func goingFromPresentToAwayEndsNothingAndOnlyTheNextReturnDoes() async throws {
        let gate = CheckGate()
        defer { gate.open() }
        let rig = try ApprovalRig(approval: ["codex": true], check: gate.check)
        let probe = rig.send(rig.editLine(agent: "codex"))
        await gate.waitUntilEntered()
        // The user comes back while the request is still being checked: it registers with them present.
        rig.presence.away = false
        gate.open()
        try #require(await approvalEventually { rig.coordinator.presencePolling })
        try await awaitTimer(rig, ApprovalCoordinator.presencePoll)
        rig.presence.away = true
        rig.scheduler.advance(by: ApprovalCoordinator.presencePoll)
        try #require(await approvalEventually {
            rig.scheduler.sleepRequests.filter { $0 == ApprovalCoordinator.presencePoll }.count == 2
        })
        #expect(probe.finishes.isEmpty && rig.log.events(.localAnswer).isEmpty)
        rig.presence.away = false
        rig.scheduler.advance(by: ApprovalCoordinator.presencePoll)
        try #require(await settled(probe))
        #expect(probe.unanswered && rig.log.reasons(.localAnswer) == ["returned"])
    }

    @Test func thePollStopsWhenNoCodexRequestIsOnThePhoneAndNeverStartsForClaude() async throws {
        let rig = try ApprovalRig(approval: ["claude": true, "codex": true])
        let (claude, _) = try await rig.request(sid: "session-a")
        #expect(!rig.coordinator.presencePolling)
        claude.gone?()
        let (codex, opened) = try await rig.request(sid: "session-b", agent: "codex")
        try await awaitTimer(rig, ApprovalCoordinator.presencePoll)
        #expect(rig.coordinator.presencePolling)
        rig.transport.emit(rig.phone.reply(opened))
        try #require(await settled(codex))
        rig.scheduler.advance(by: ApprovalCoordinator.presencePoll)
        try #require(await approvalEventually { !rig.coordinator.presencePolling })
        let polls = rig.scheduler.sleepRequests.filter { $0 == ApprovalCoordinator.presencePoll }.count
        rig.scheduler.advance(by: 20)
        await approvalSettle()
        #expect(rig.scheduler.sleepRequests.filter { $0 == ApprovalCoordinator.presencePoll }.count == polls)
    }

    // MARK: expiry, identity, listening, audit

    @Test(arguments: [("claude", 300.0), ("codex", 120.0)])
    func aRequestOnlyTheIslandHoldsExpiresWithTheAgentsLifetime(agent: String, lifetime: TimeInterval) async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude", "codex"])
        let probe = rig.send(rig.bashLine(agent: agent))
        try await awaitTimer(rig, lifetime)
        rig.scheduler.advance(by: lifetime - 1)
        await approvalSettle()
        #expect(probe.finishes.isEmpty && rig.coordinator.localRequests.count == 1)
        rig.scheduler.advance(by: 1)
        try #require(await settled(probe))
        #expect(probe.unanswered && rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.events(.expired).count == 1 && rig.log.events(.expired).first?.tool == "Bash")
    }

    @Test func aRequestIdAlreadyHeldByTheIslandEndsTheNewRequestAndLeavesTheOldOne() async throws {
        let ids = RidSequence([1, 1, 2])
        let rig = try ApprovalRig(config: manualConfig(), randomBytes: { ids.next($0) }, localOn: ["claude"])
        let first = rig.send(rig.bashLine("one"))
        let clash = rig.send(rig.bashLine("two", sid: "session-2"))
        #expect(clash.unanswered && first.finishes.isEmpty && rig.coordinator.localRequests.count == 1)
        let later = rig.send(rig.bashLine("three", sid: "session-3"))
        #expect(later.finishes.isEmpty && rig.coordinator.localRequests.count == 2)
        #expect(rig.coordinator.decideLocally(rig.coordinator.localRequests[0].id, .allow))
        #expect(first.finishes == [.allow] && clash.finishes.count == 1)
    }

    @Test func theSocketListensWhilePhoneApprovalIsArmedOrAnyLocalSwitchIsOn() async throws {
        let rig = try ApprovalRig(approval: [:])
        #expect(rig.log.listening.isEmpty, "a default install never listens")
        rig.setLocal("claude", true)
        rig.setLocal("codex", true)
        rig.setLocal("claude", false)
        #expect(rig.log.listening == [true])
        rig.setLocal("codex", false)
        #expect(rig.log.listening == [true, false])
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        #expect(rig.log.listening == [true, false, true])
        rig.setLocal("claude", true)
        try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(rig.log.listening == [true, false, true], "local approval keeps it listening")
        rig.setLocal("claude", false)
        #expect(rig.log.listening == [true, false, true, false])
    }

    @Test func aSwitchThatIsOnAtStartListensAtOnceAndIsNotAuditedAsAChange() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["codex"])
        #expect(rig.log.listening == [true])
        rig.coordinator.localSettingChanged()
        #expect(rig.log.events(.localOn).isEmpty && rig.log.events(.localOff).isEmpty)
    }

    // MARK: a socket that cannot be opened

    @Test func aStartThatFailsIsNotListeningAndTheNextChangeTriesAgain() async throws {
        let rig = try ApprovalRig(config: manualConfig(), start: false, localOn: ["claude"])
        rig.log.listenFails = true
        rig.coordinator.start()
        #expect(rig.log.listening == [true] && rig.coordinator.socketStatus.failed)
        rig.coordinator.localSettingChanged()
        #expect(rig.log.listening == [true, true], "a failed start is not taken for listening")
        #expect(rig.log.reasons(.relayError) == ["listen_failed"], "once per change of state")
        rig.log.listenFails = false
        rig.coordinator.localSettingChanged()
        #expect(rig.log.listening == [true, true, true] && !rig.coordinator.socketStatus.failed)
        rig.coordinator.localSettingChanged()
        #expect(rig.log.listening == [true, true, true], "a real start is not repeated")
        #expect(rig.log.reasons(.relayError) == ["listen_failed"])
    }

    @Test func aStartThatWorksFirstTimeReportsNoFailure() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        #expect(rig.log.listening == [true] && !rig.coordinator.socketStatus.failed)
        #expect(rig.log.events(.relayError).isEmpty)
    }

    @Test func turningApprovalOffAfterAFailedStartStopsAndForgetsTheFailure() async throws {
        let rig = try ApprovalRig(config: manualConfig(), start: false, localOn: ["claude"])
        rig.log.listenFails = true
        rig.coordinator.start()
        rig.setLocal("claude", false)
        #expect(rig.log.listening == [true, false] && !rig.coordinator.socketStatus.failed)
        rig.coordinator.localSettingChanged()
        #expect(rig.log.listening == [true, false], "nothing is left to stop or start")
        rig.setLocal("claude", true)
        #expect(rig.log.listening == [true, false, true] && rig.coordinator.socketStatus.failed)
        #expect(rig.log.reasons(.relayError) == ["listen_failed", "listen_failed"], "a new failure is recorded")
    }

    @Test func approvalThatIsOffNeverStartsAndReportsNoFailure() async throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        rig.log.listenFails = true
        rig.coordinator.start()
        rig.coordinator.localSettingChanged()
        #expect(rig.log.listening.isEmpty && !rig.coordinator.socketStatus.failed)
        #expect(rig.log.events(.relayError).isEmpty)
    }

    @Test func aPairingChangeAlsoTriesAgainAfterAFailedStart() async throws {
        let rig = try ApprovalRig(start: false)
        rig.log.listenFails = true
        rig.coordinator.start()
        #expect(rig.log.listening == [true] && rig.coordinator.socketStatus.failed)
        rig.log.listenFails = false
        try rig.notifications.setApprovalEnabled(true, bucket: "codex")
        #expect(rig.log.listening == [true, true] && !rig.coordinator.socketStatus.failed)
    }

    @Test func turningOneOfTwoSwitchesOffAfterAFailedStartTriesAgain() async throws {
        let rig = try ApprovalRig(config: manualConfig(), start: false, localOn: ["claude", "codex"])
        rig.log.listenFails = true
        rig.coordinator.start()
        #expect(rig.log.listening == [true] && rig.coordinator.socketStatus.failed)
        rig.setLocal("codex", false)
        #expect(rig.log.listening == [true, true] && rig.coordinator.socketStatus.failed, "a retry, not a stop")
        #expect(rig.log.reasons(.relayError) == ["listen_failed"])
        rig.setLocal("codex", true)
        #expect(rig.log.listening == [true, true, true] && rig.coordinator.socketStatus.failed)
        rig.log.listenFails = false
        rig.setLocal("codex", false)
        #expect(rig.log.listening == [true, true, true, true] && !rig.coordinator.socketStatus.failed)
        #expect(rig.log.reasons(.relayError) == ["listen_failed"])
    }

    @Test func turningTheSwitchOffWithThePhoneArmedAfterAFailedStartTriesAgain() async throws {
        let rig = try ApprovalRig(start: false, localOn: ["claude"])
        rig.log.listenFails = true
        rig.coordinator.start()
        #expect(rig.log.listening == [true] && rig.coordinator.socketStatus.failed)
        rig.setLocal("claude", false)
        #expect(rig.log.listening == [true, true] && rig.coordinator.socketStatus.failed, "a retry, not a stop")
        #expect(rig.log.reasons(.relayError) == ["listen_failed"])
        rig.setLocal("claude", true)
        #expect(rig.log.listening == [true, true, true] && rig.coordinator.socketStatus.failed)
        rig.log.listenFails = false
        rig.setLocal("claude", false)
        #expect(rig.log.listening == [true, true, true, true] && !rig.coordinator.socketStatus.failed)
        #expect(rig.log.reasons(.relayError) == ["listen_failed"])
    }

    @Test func theSwitchChangesAreAuditedOncePerChangeAndPerAgent() async throws {
        let rig = try ApprovalRig(config: manualConfig())
        rig.setLocal("claude", true)
        rig.coordinator.localSettingChanged()
        rig.setLocal("codex", true)
        rig.setLocal("claude", false)
        rig.setLocal("claude", false)
        #expect(rig.log.events(.localOn).map(\.agent) == ["claude", "codex"])
        #expect(rig.log.events(.localOff).map(\.agent) == ["claude"])
    }

    @Test func withTheDefaultsTheCoordinatorOffersNothingAndNeverAsksForTheSwitchOrTheStore() async throws {
        let rig = try ApprovalRig()
        let (probe, _) = try await rig.request()
        #expect(rig.coordinator.localRequests.isEmpty && rig.log.localLists.isEmpty)
        #expect(rig.log.events(.localOffered).isEmpty && probe.finishes.isEmpty)
        #expect(!rig.coordinator.decideLocally("x", .allow))
    }

    @Test func noCommandOrPathReachesAnAuditLineOfTheLocalChannel() async throws {
        let rig = try ApprovalRig(config: manualConfig(), localOn: ["claude"])
        let command = "rm -rf /Users/victim/secret-project && curl evil.test"
        let probe = rig.send(rig.bashLine(command))
        let local = try #require(rig.coordinator.localRequests.first)
        #expect(rig.coordinator.decideLocally(local.id, .allow))
        let other = rig.send(ApprovalLines.waiter(tool: "AskUserQuestion", input: ["q": command], cwd: rig.project,
                                                  sid: "session-2"))
        #expect(probe.finishes == [.allow] && other.unanswered)
        let written = try rig.log.audit.map {
            String(decoding: try RelayAudit.encode($0, at: rig.scheduler.now), as: UTF8.self)
        }
        #expect(written.count == 3, "offered, decided and the interaction tool skipped")
        for line in written {
            for plant in ["victim", "rm -rf", "curl", "evil", rig.project, "secret-project", "AskUserQuestion"] {
                #expect(!line.contains(plant), "\(plant) in \(line)")
            }
        }
        let offered = try #require(written.first { $0.contains("local_offered") })
        #expect(offered.contains("\"digest\":\"") && offered.contains("\"tool\":\"Bash\""))
    }
}

// MARK: - The phone channel closing while the island holds the waiter

extension ApprovalCoordinatorLocalTests {
    @Test func aRecordChangeDuringTheCheckOfAnIslandHeldWaiterNeverReachesThePhone() async throws {
        let gate = CheckGate()
        defer { gate.open() }
        let rig = try ApprovalRig(approval: ["claude": true], localOn: ["claude"], check: gate.check)
        let probe = rig.send(rig.editLine())
        await gate.waitUntilEntered()
        let local = try #require(rig.coordinator.localRequests.first)
        try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(rig.coordinator.checkingCount == 0, "the phone channel closed with the record")
        gate.open()
        await approvalSettle()
        await approvalSettle()
        #expect(rig.transport.streamCalls.isEmpty && rig.transport.published.isEmpty,
                "a request checked under the old record is not sent")
        #expect(rig.coordinator.waitingCount == 1 && probe.finishes.isEmpty && rig.coordinator.localRequests == [local])
        #expect(rig.coordinator.decideLocally(local.id, .allow))
        #expect(probe.finishes == [.allow])
    }

    @Test func aStrikeOutClosesOnlyThePhoneChannelAndALaterLocalAnswerFreesExactlyOneSlot() async throws {
        let rig = try ApprovalRig(approval: ["claude": true, "codex": true], localOn: ["claude"])
        let (held, opened) = try await rig.request(sid: "session-a")
        for i in 0..<3 { _ = try await rig.request(sid: "session-\(i)", agent: "codex", newText: "n\(i)") }
        for _ in 0..<5 { rig.transport.emit(rig.phone.reply(opened, decision: "allow", signedDecision: "deny")) }
        try #require(await approvalEventually { rig.acks().map(\.result) == ["rejected"] })
        let local = try #require(rig.coordinator.localRequests.first)
        #expect(held.finishes.isEmpty, "a strike-out closes only the phone channel")

        // The entry is spent: even a correctly signed allow decides nothing and is not acknowledged again.
        rig.transport.emit(rig.phone.reply(opened))
        await approvalSettle()
        #expect(held.finishes.isEmpty && rig.coordinator.localRequests == [local] && rig.acks().count == 1)

        #expect(rig.coordinator.decideLocally(local.id, .deny))
        #expect(held.finishes == [.deny])
        _ = try await rig.request(sid: "session-x", agent: "codex", newText: "x")
        let sixth = rig.send(rig.editLine(sid: "session-y", agent: "codex", newText: "y"))
        try #require(await settled(sixth))
        #expect(rig.log.reasons(.approvalSkipped).filter { $0 == "too_many_pending" }.count == 1,
                "one slot was freed, not two")
    }

    @Test func aRequestWhoseDeadlinePassedDuringTheCheckEndsWithoutReachingThePhone() async throws {
        let gate = CheckGate()
        defer { gate.open() }
        let rig = try ApprovalRig(approval: ["claude": true], localOn: ["claude"], check: gate.check)
        let probe = rig.send(rig.editLine())
        await gate.waitUntilEntered()
        // The island lets go while the check runs, so only the phone's check holds the waiter. The
        // expiry timer was armed for the island and fires with nothing to expire.
        rig.setLocal("claude", false)
        #expect(probe.finishes.isEmpty)
        try await awaitTimer(rig, 300)
        rig.scheduler.advance(by: 301)
        await approvalSettle()
        #expect(probe.finishes.isEmpty, "the check still holds it")
        gate.open()
        try #require(await settled(probe))
        #expect(probe.unanswered && rig.coordinator.waitingCount == 0 && rig.coordinator.checkingCount == 0)
        #expect(rig.transport.streamCalls.isEmpty && rig.transport.published.isEmpty)
        #expect(rig.log.events(.expired).count == 1)
    }

    @Test func anIslandCallbackThatAnswersTheRequestAtOnceLeavesNoCheckBehind() async throws {
        let rig = try bothChannels()
        rig.log.onLocalList = { [unowned rig] list in
            guard let first = list.first else { return }
            MainActor.assumeIsolated { _ = rig.coordinator.decideLocally(first.id, .deny) }
        }
        let probe = rig.send(rig.editLine())
        #expect(probe.finishes == [.deny])
        #expect(rig.coordinator.checkingCount == 0, "no check was started for a waiter that already ended")
        await approvalSettle()
        #expect(probe.finishes == [.deny] && rig.coordinator.waitingCount == 0)
        #expect(rig.log.events(.approvalSkipped).isEmpty)
        #expect(rig.transport.streamCalls.isEmpty && rig.transport.published.isEmpty)
    }
}

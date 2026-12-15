import Foundation
import Testing
@testable import Bellhop

// The pending table, pure, with a test clock and a test phone.

private let ridA = RelayVectors.rid
private let ridB = "BBBBBBBBBBBBBBBBBBBBBB"
private let info = ApprovalPending.Info(agent: "claude", tool: "Edit", category: "edit")

private final class Fixture {
    let phone = RelayTestPhone()
    var clock = RelayTestClock()
    var table = ApprovalPending()

    var config: RelayConfig { RelayConfig(secret: RelayVectors.secret, phoneKey: phone.publicKey) }
    var pid: String { RelayVectors.pid }

    static func request(_ rid: String, sid: String, deadline: TimeInterval = 1300) -> PendingRequest {
        PendingRequest(rid: rid, sid: sid, digest: RelayVectors.toolInputDigest, exp: RelayVectors.exp,
                       ct: RelayVectors.ct, deadline: deadline)
    }

    init(_ rids: [(String, String)] = [(ridA, "session-a")], deadline: TimeInterval = 1300) {
        for (rid, sid) in rids { _ = table.insert(Self.request(rid, sid: sid, deadline: deadline), info: info) }
    }

    /// A reply the phone would send. `signedSid` and `signedRid` let a test sign over something else.
    func line(_ rid: String, _ decision: String = "allow", sid: String = "session-a", signedRid: String? = nil,
              signedSid: String? = nil, pairing: String? = nil) -> Data {
        let sig = phone.sign(pid: pid, rid: signedRid ?? rid, d: decision, sid: signedSid ?? sid,
                             digest: RelayVectors.toolInputDigest, exp: RelayVectors.exp, ct: RelayVectors.ct)
        return ApprovalLines.ntfy(message: ApprovalLines.replyBody(
            pid: pairing ?? pid, rid: rid, decision: decision, sig: Base64URL.encode(sig)))
    }

    func note(_ uptime: TimeInterval) -> Bool { table.noteLine(at: uptime) }
    func expire(_ uptime: TimeInterval) -> [String] { table.expire(at: uptime) }
    func cancel(_ rid: String) -> Bool { table.cancel(rid) }
    func cancelAll() -> [String] { table.cancelAll() }

    func handle(_ line: Data) -> ApprovalPending.Outcome {
        table.handle(line: line, config: config, clock: clock)
    }
}

@Suite struct ApprovalPendingTests {
    @Test(arguments: ["allow", "deny"])
    func aSignedReplyDeliversAndConsumesTheEntryFirst(decision: String) {
        let f = Fixture()
        let outcome = f.handle(f.line(ridA, decision))
        #expect(outcome == .deliver(rid: ridA, decision: ReplyDecision(rawValue: decision)!))
        #expect(f.table.request(ridA)?.state == .consumed)
        #expect(!f.table.hasWaiting)
    }

    @Test func repliesArrivingCrossedEachGetTheirOwnDecision() {
        let f = Fixture([(ridA, "session-a"), (ridB, "session-b")])
        #expect(f.handle(f.line(ridB, "deny", sid: "session-b")) == .deliver(rid: ridB, decision: .deny))
        #expect(f.table.isWaiting(ridA))
        #expect(f.handle(f.line(ridA, "allow")) == .deliver(rid: ridA, decision: .allow))
    }

    @Test func aSecondReplyIsLateAndNeverAcknowledged() {
        let f = Fixture()
        let accepted = f.line(ridA, "allow")
        #expect(f.handle(accepted) == .deliver(rid: ridA, decision: .allow))
        #expect(f.handle(accepted) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
        #expect(f.handle(f.line(ridA, "deny")) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
    }

    @Test func aReplayedLineNeverAnswersAnotherRequest() {
        let f = Fixture([(ridA, "session-a"), (ridB, "session-b")])
        let first = f.line(ridA)
        #expect(f.handle(first) == .deliver(rid: ridA, decision: .allow))
        #expect(f.handle(first) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
        // B's rid, signed over A's fields.
        let crossed = f.line(ridB, sid: "session-b", signedRid: ridA)
        #expect(f.handle(crossed) == .rejected(.badSig, rid: ridB))
        #expect(f.table.isWaiting(ridB))
    }

    @Test func expireReturnsADueRequestOnceAtItsDeadline() {
        let f = Fixture()
        #expect(f.expire(1299).isEmpty)
        #expect(f.expire(1300) == [ridA])
        #expect(f.expire(1300).isEmpty)
        #expect(!f.table.hasWaiting)
    }

    @Test func aReplyPastTheDeadlineIsLateEvenIfTheTimerHasNotRun() {
        let f = Fixture()
        f.clock.uptime = 1301
        let outcome = f.handle(f.line(ridA))
        #expect(outcome == .late(rid: ridA, reason: .expired, endedNow: true, acknowledge: true))
        #expect(f.table.request(ridA)?.state == .consumed)
        let again = f.handle(f.line(ridA))
        #expect(again == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
    }

    @Test func anExpiredRequestAcknowledgesLateOnce() {
        let f = Fixture()
        _ = f.expire(1300)
        f.clock.uptime = 1300
        #expect(f.handle(f.line(ridA)) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: true))
        #expect(f.handle(f.line(ridA)) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
    }

    @Test func anUnknownIdWrongPairingAndMalformedLinesChangeNothing() {
        let f = Fixture()
        let unknown = f.line("ZZZZZZZZZZZZZZZZZZZZZZ")
        #expect(f.handle(unknown) == .rejected(.unknownRid, rid: nil))
        #expect(f.handle(f.line(ridA, pairing: "0000000000000000")) == .rejected(.wrongPairing, rid: nil))
        #expect(f.handle(Data("not json".utf8)) == .rejected(.malformed, rid: nil))
        #expect(f.handle(ApprovalLines.ntfy(message: "{}", event: "keepalive")) == .rejected(.malformed, rid: nil))
        #expect(f.table.isWaiting(ridA))
        #expect(f.handle(f.line(ridA)) == .deliver(rid: ridA, decision: .allow))
    }

    @Test func fourBadSignaturesThenAValidReplyDelivers() {
        let f = Fixture()
        for _ in 0..<4 {
            #expect(f.handle(f.line(ridA, signedSid: "other")) == .rejected(.badSig, rid: ridA))
        }
        #expect(f.handle(f.line(ridA)) == .deliver(rid: ridA, decision: .allow))
    }

    @Test func theFifthBadSignatureStrikesTheEntryOut() {
        let f = Fixture()
        for _ in 0..<4 { _ = f.handle(f.line(ridA, signedSid: "other")) }
        #expect(f.handle(f.line(ridA, signedSid: "other")) == .struckOut(rid: ridA))
        #expect(f.table.request(ridA)?.state == .consumed)
        #expect(f.handle(f.line(ridA)) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
    }

    @Test func aFloodIsMoreThanThirtyLinesInTenSeconds() {
        let f = Fixture()
        for i in 0..<30 { #expect(!f.note(1000 + Double(i) * 0.1)) }
        #expect(f.note(1003))
    }

    @Test func linesSpreadOverTheWindowAreNotAFlood() {
        let f = Fixture()
        // 31 lines over 11 seconds: never more than 28 inside any 10.
        for i in 0..<31 { #expect(!f.note(1000 + Double(i) * 11 / 30)) }
    }

    @Test func aCancelledRequestAcknowledgesLateOnceAndCancelAllReturnsEveryWaiter() {
        let f = Fixture([(ridA, "session-a"), (ridB, "session-b")])
        #expect(f.cancel(ridA))
        #expect(!f.cancel(ridA))
        #expect(f.handle(f.line(ridA)) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: true))
        #expect(f.handle(f.line(ridA)) == .late(rid: ridA, reason: .replay, endedNow: false, acknowledge: false))
        #expect(f.cancelAll() == [ridB])
        #expect(f.cancelAll().isEmpty)
        #expect(f.handle(f.line(ridB, sid: "session-b")) == .late(rid: ridB, reason: .replay, endedNow: false,
                                                                    acknowledge: true))
    }

    @Test func insertingARidAlreadyPresentIsRefusedAndLeavesTheFirstAlone() {
        let f = Fixture()
        let other = Fixture.request(ridA, sid: "session-z", deadline: 5000)
        let inserted = f.table.insert(other, info: info)
        #expect(!inserted)
        #expect(f.table.request(ridA)?.sid == "session-a")
        #expect(f.table.request(ridA)?.deadline == 1300)
        f.table.removeAll()
        #expect(f.table.request(ridA) == nil && f.table.info(ridA) == nil)
    }

    @Test func aRecordWithoutAPhoneKeyVerifiesNothing() {
        let f = Fixture()
        let manual = RelayConfig(secret: RelayVectors.secret)
        let outcome = f.table.handle(line: f.line(ridA), config: manual, clock: f.clock)
        #expect(outcome == .rejected(.badSig, rid: ridA))
        #expect(f.table.isWaiting(ridA))
    }
}

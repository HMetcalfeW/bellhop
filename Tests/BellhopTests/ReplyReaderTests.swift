import Darwin
import Foundation
import Testing
@testable import BellhopSupport

/// `ReplyReader.read` over a `socketpair`, the way the hook reads the decision server's reply. A zero
/// window makes the deadline pass before the first look, so what is already queued on the socket
/// decides the result. A test whose peer acts after the line was read does it from the reader's
/// `afterLine` hook with a window that cannot end, so no test waits on a clock or a second thread.
@Suite struct ReplyReaderTests {
    private struct Pair {
        let hook: Int32
        let peer: Int32

        init() throws {
            var fds: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            hook = fds[0]
            peer = fds[1]
            // A process spawned by a concurrent test must not inherit the peer and hold it open.
            for fd in fds { try #require(fcntl(fd, F_SETFD, FD_CLOEXEC) == 0) }
        }

        func send(_ text: String) {
            let bytes = Array(text.utf8)
            #expect(write(peer, bytes, bytes.count) == bytes.count)
        }

        func closePeer() {
            shutdown(peer, SHUT_WR)
            close(peer)
        }
        func closeHook() { close(hook) }
    }

    @Test func aReplyClosedBeforeTheWindowEndsStillCountsWithNoWindowLeft() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send("allow\n")
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, eofWindow: 0).map { String(decoding: $0, as: UTF8.self) } == "allow")
    }

    @Test func aReplyWithTheConnectionStillOpenIsNoAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook(); pair.closePeer() }
        pair.send("allow\n")
        #expect(ReplyReader.read(pair.hook, eofWindow: 0) == nil)
    }

    @Test func bytesAfterTheLineAlreadyQueuedAreNoAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send("allow\ndeny")
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, eofWindow: 0) == nil)
    }

    /// A window that cannot end, for the cases where the peer's EOF is certain to come.
    private let unbounded = Int32.max

    @Test func aByteThatArrivesAfterTheLineIsNoAnswerEvenWithEOFBehindIt() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send("allow\n")
        var hookRuns = 0
        let answer = ReplyReader.read(pair.hook, limit: ReplyReader.replyLimit, eofWindow: unbounded) {
            hookRuns += 1
            pair.send("x")
            pair.closePeer()
        }
        #expect(hookRuns == 1, "the byte was written after the line was read, so the EOF wait is what saw it")
        #expect(answer == nil)
    }

    @Test func aLineThenEOFThatArrivesAfterTheLineWasReadIsTheAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send("deny\n")
        var hookRuns = 0
        let answer = ReplyReader.read(pair.hook, limit: ReplyReader.replyLimit, eofWindow: unbounded) {
            hookRuns += 1
            pair.closePeer()
        }
        #expect(hookRuns == 1)
        #expect(answer.map { String(decoding: $0, as: UTF8.self) } == "deny")
    }

    @Test func theHookDoesNotRunWhenBytesAlreadyFollowTheLine() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send("allow\ndeny")
        pair.closePeer()
        var hookRuns = 0
        let answer = ReplyReader.read(pair.hook, limit: ReplyReader.replyLimit, eofWindow: unbounded) { hookRuns += 1 }
        #expect(hookRuns == 0)
        #expect(answer == nil)
    }

    @Test func eofBeforeAnyNewlineIsNoAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send("allow")
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, eofWindow: 0) == nil)
    }

    @Test func aCloseWithNoBytesIsNoAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, eofWindow: 0) == nil)
    }

    @Test func moreThanTheLimitWithNoNewlineIsNoAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send(String(repeating: "a", count: 600))
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, limit: 512, eofWindow: 0) == nil)
    }

    @Test func aTerminatedLineExactlyAtTheLimitIsTheAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send(String(repeating: "a", count: 512) + "\n")
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, limit: 512, eofWindow: 0) == Data(repeating: 0x61, count: 512))
    }

    @Test func aTerminatedLineOneByteOverTheLimitIsNoAnswerWithEOFBehindIt() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        pair.send(String(repeating: "a", count: 513) + "\n")
        pair.closePeer()
        #expect(ReplyReader.read(pair.hook, limit: 512, eofWindow: 0) == nil)
    }

    @Test func aBadDescriptorIsNoAnswer() {
        #expect(ReplyReader.read(-1, eofWindow: 0) == nil)
    }

    // The window arithmetic is pure, so these pin its length without waiting on a clock.

    @Test func theDefaultWindowIsTwoSeconds() {
        #expect(ReplyReader.replyEOFWindowMs == 2000)
    }

    @Test(arguments: [(Int32(2000), UInt64(2_000_000_000)), (1, 1_000_000), (0, 0), (-5, 0)])
    func theDeadlineIsTheWindowAfterNow(windowMs: Int32, offsetNs: UInt64) {
        #expect(ReplyReader.deadline(now: 123_456_789, windowMs: windowMs) == 123_456_789 + offsetNs)
    }

    @Test func aZeroWindowEndsNow() {
        #expect(ReplyReader.deadline(now: 42, windowMs: 0) == 42)
    }

    @Test(arguments: [
        (UInt64(1), Int32(1)),
        (999_999, 1),
        (1_000_000, 1),
        (1_000_001, 2),
        (2_000_000_000, 2000),
    ])
    func theRemainingTimeRoundsUp(leftNs: UInt64, expectedMs: Int32) {
        #expect(ReplyReader.remainingMs(deadline: 5_000 + leftNs, now: 5_000) == expectedMs)
    }

    @Test func aDeadlineThatHasPassedLeavesNothing() {
        #expect(ReplyReader.remainingMs(deadline: 100, now: 100) == 0)
        #expect(ReplyReader.remainingMs(deadline: 100, now: 5_000_000_000) == 0)
    }

    @Test func aHugeGapIsCappedAtWhatPollTakes() {
        #expect(ReplyReader.remainingMs(deadline: 1_000_000_000_000_000_000, now: 0) == Int32.max)
        #expect(ReplyReader.remainingMs(deadline: UInt64(Int32.max) * 1_000_000 + 1, now: 0) == Int32.max)
    }

    @Test func theLargestWindowStaysInsideTheCap() {
        let deadline = ReplyReader.deadline(now: 0, windowMs: Int32.max)
        #expect(ReplyReader.remainingMs(deadline: deadline, now: 0) == Int32.max)
    }
}

import BellhopSupport
import Darwin
import Foundation
import Testing

/// `ReplyReader.read` over a `socketpair`, the way the hook reads the decision server's reply. A zero
/// window makes the deadline pass before the first look, so what is already queued on the socket
/// decides the result and no test waits on a clock.
@Suite struct ReplyReaderTests {
    private struct Pair {
        let hook: Int32
        let peer: Int32

        init() throws {
            var fds: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            hook = fds[0]
            peer = fds[1]
        }

        func send(_ text: String) {
            let bytes = Array(text.utf8)
            #expect(write(peer, bytes, bytes.count) == bytes.count)
        }

        func closePeer() { close(peer) }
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

    @Test func aByteThatArrivesAfterTheLineIsNoAnswerEvenWithEOFBehindIt() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        // Whether the byte lands before or after the first read, the line is not followed by EOF alone.
        let writer = Thread {
            pair.send("allow\n")
            pair.send("x")
            pair.closePeer()
        }
        writer.start()
        #expect(ReplyReader.read(pair.hook, eofWindow: 5000) == nil)
    }

    @Test func aLineThenEOFThatArrivesWithinAWideWindowIsTheAnswer() throws {
        let pair = try Pair()
        defer { pair.closeHook() }
        let writer = Thread {
            pair.send("deny\n")
            pair.closePeer()
        }
        writer.start()
        #expect(ReplyReader.read(pair.hook, eofWindow: 5000).map { String(decoding: $0, as: UTF8.self) } == "deny")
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

    @Test func aBadDescriptorIsNoAnswer() {
        #expect(ReplyReader.read(-1, eofWindow: 0) == nil)
    }
}

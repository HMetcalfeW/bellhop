import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

// The request line's size limit, at and one byte past it. Real sockets under a short temp directory.
// Every wait is on an event and none has a deadline.

/// The lines the handler saw, readable from the test thread.
private final class Lines: @unchecked Sendable {
    private let cond = NSCondition()
    private var lines: [Data] = []
    private var connections: [DecisionServer.Connection] = []

    func record(_ line: Data, _ connection: DecisionServer.Connection) {
        cond.lock()
        lines.append(line)
        connections.append(connection)
        cond.broadcast()
        cond.unlock()
    }

    var count: Int { cond.withLock { lines.count } }
    var first: (line: Data, connection: DecisionServer.Connection)? {
        cond.withLock { lines.first.flatMap { line in connections.first.map { (line, $0) } } }
    }

    /// Returns once `n` lines have arrived; throws if one of `peers` is closed first.
    func wait(lines n: Int, from peers: [Peer]) throws {
        try waitForDelivery(cond, peers: peers.map(\.fd)) { lines.count >= n }
    }
}

/// A plain blocking client.
private final class Peer {
    let fd: Int32

    init?(path: String) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else { close(fd); return nil }
    }

    deinit { close(fd) }

    /// False when the whole of `data` could not be written.
    @discardableResult
    func send(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// Reads until EOF (a reset counts as one) or a read error.
    func readToEnd() -> (bytes: Data, eof: Bool) {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let ready = poll(&pfd, 1, -1)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 { return (data, false) }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { return (data, errno == ECONNRESET) }
            if n == 0 { return (data, true) }
            data.append(contentsOf: chunk[0..<n])
        }
    }
}

private func makeTempDirectory() throws -> String { try makeSocketDirectory(prefix: "db", socket: "d.sock") }

private func drainMain() {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { done.signal() }
    done.wait()
}

@Suite(.serialized) struct DecisionServerBoundaryTests {
    private struct Rig {
        let directory: String
        let path: String
        let lines: Lines
        let server: DecisionServer
    }

    private func rig(lineCap: Int) throws -> Rig {
        let directory = try makeTempDirectory()
        let path = directory + "/d.sock"
        let lines = Lines()
        var limits = DecisionServer.Limits()
        limits.lineCap = lineCap
        // The whole-request read deadline is not what these tests check, so it never fires.
        limits.deadline = { _, _, _ in {} }
        let server = DecisionServer(path: path, limits: limits) { line, connection in lines.record(line, connection) }
        try server.start()
        return Rig(directory: directory, path: path, lines: lines, server: server)
    }

    private func cleanUp(_ rig: Rig) {
        rig.server.stop()
        try? FileManager.default.removeItem(atPath: rig.directory)
    }

    /// Both caps pin `newline <= lineCap` in `takeLine`. The line is `cap` bytes plus a newline, so however the
    /// kernel splits the reads the buffer never holds more than `cap` bytes without a newline, the earlier
    /// no-newline check never fires, and the comparison is reached on every run. Read splitting matters only
    /// for a line that is over the cap (below).
    @Test(arguments: [64, DecisionServer.Limits().lineCap])
    func aLineOfExactlyTheCapIsHandled(cap: Int) throws {
        let r = try rig(lineCap: cap)
        defer { cleanUp(r) }
        let peer = try #require(Peer(path: r.path))
        try #require(peer.send(Data(repeating: 0x61, count: cap) + Data("\n".utf8)))
        try r.lines.wait(lines: 1, from: [peer])
        let seen = try #require(r.lines.first)
        #expect(seen.line.count == cap)
        seen.connection.finish(.deny)
        #expect(peer.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))
    }

    /// The one-over pair at a small cap is `DecisionServerTests.aTerminatedLineOverTheCapIsClosedUnanswered`. Here it
    /// is the app's cap. The connection may close at either of `takeLine`'s two cap checks, depending on how the
    /// read splits; both end it unanswered.
    @Test func aTerminatedLineOneByteOverTheDefaultCapIsClosedUnanswered() throws {
        let cap = DecisionServer.Limits().lineCap
        let r = try rig(lineCap: cap)
        defer { cleanUp(r) }
        let peer = try #require(Peer(path: r.path))
        peer.send(Data(repeating: 0x61, count: cap + 1) + Data("\n".utf8))
        let (bytes, eof) = peer.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.lines.count == 0)
    }
}

import Darwin
import Foundation
import Testing
@testable import Bellhop

// Real sockets under a short temp directory (sun_path holds about 100 bytes). Every wait is on an
// event, with a hang guard that only a failure reaches. The handler runs on the main queue, and the
// full parallel run keeps main busy with rendering tests for seconds at a time (a request waited
// 7 s for it, and a 10 s ceiling was reached under load), so the guard is far above that.
// Every wait that precedes an index is a `#require`, so a timeout fails the test instead of
// crashing the whole test process on an out-of-range read.

/// Seconds. Not a deadline any passing run comes near.
private let hangGuard: TimeInterval = 60

/// What the handler saw, readable from the test thread.
private final class Seen: @unchecked Sendable {
    private let cond = NSCondition()
    private var lines: [Data] = []
    private var connections: [DecisionServer.Connection] = []
    private var mainFlags: [Bool] = []
    private var goneCount = 0

    func record(_ line: Data, _ connection: DecisionServer.Connection, onGone: Bool = false) {
        cond.lock()
        lines.append(line)
        connections.append(connection)
        mainFlags.append(Thread.isMainThread)
        if onGone {
            connection.onGone = { [weak self] in
                guard let self else { return }
                cond.lock()
                goneCount += 1
                mainFlags.append(Thread.isMainThread)
                cond.broadcast()
                cond.unlock()
            }
        }
        cond.broadcast()
        cond.unlock()
    }

    var count: Int { cond.withLock { lines.count } }
    var gone: Int { cond.withLock { goneCount } }
    var allOnMain: Bool { cond.withLock { mainFlags.allSatisfy { $0 } } }
    func line(_ i: Int) -> Data { cond.withLock { lines[i] } }
    func connection(_ i: Int) -> DecisionServer.Connection { cond.withLock { connections[i] } }

    @discardableResult
    func wait(lines n: Int, timeout: TimeInterval = hangGuard) -> Bool {
        wait(timeout: timeout) { lines.count >= n }
    }

    @discardableResult
    func wait(gone n: Int, timeout: TimeInterval = hangGuard) -> Bool {
        wait(timeout: timeout) { goneCount >= n }
    }

    private func wait(timeout: TimeInterval, until done: () -> Bool) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !done() { if !cond.wait(until: deadline) { return done() } }
        return true
    }
}

/// A value set on one thread and read on another.
private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? { lock.withLock { stored } }
    func set(_ new: Value) { lock.withLock { stored = new } }
}

/// A plain blocking client.
private final class Client {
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

    @discardableResult
    func send(_ text: String) -> Bool { send(Data(text.utf8)) }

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

    func halfClose() { shutdown(fd, SHUT_WR) }

    /// Reads until EOF (a reset counts as one) or `timeout`.
    func readToEnd(timeout: TimeInterval = hangGuard) -> (bytes: Data, eof: Bool) {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        let deadline = Date(timeIntervalSinceNow: timeout)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
            if remaining == 0 { return (data, false) }
            let ready = poll(&pfd, 1, remaining)
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 { return (data, false) }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { return (data, errno == ECONNRESET) }
            if n == 0 { return (data, true) }
            data.append(contentsOf: chunk[0..<n])
        }
    }

    /// The reply the way `Await.readReply` takes it: one line, the newline the last byte, then EOF.
    func hookReply() -> Data? {
        let (bytes, eof) = readToEnd()
        guard eof, let newline = bytes.firstIndex(of: 0x0A), newline == bytes.count - 1 else { return nil }
        return Data(bytes[0..<newline])
    }
}

private func makeTempDirectory() throws -> String {
    // `/tmp`, not `TMPDIR`: a socket path must fit `sun_path` (about 100 bytes). `mkdtemp` makes each
    // test's directory, and so its socket path, its own.
    var template = Array("/tmp/ds-XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw DecisionServer.Failure(call: "mkdtemp", code: errno) }
    return String(cString: template)
}

private func drainMain() {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { done.signal() }
    done.wait()
}

@Suite(.serialized, .timeLimit(.minutes(2))) struct DecisionServerTests {
    private struct Rig {
        let directory: String
        let path: String
        let seen: Seen
        let server: DecisionServer
    }

    /// A started server; `handle` runs on the main queue for each request, after it is recorded.
    private func rig(limits: DecisionServer.Limits = .init(),
                     peerAllowed: @escaping (uid_t) -> Bool = { $0 == getuid() },
                     watchGone: Bool = true,
                     handle: ((Data, DecisionServer.Connection) -> Void)? = nil) throws -> Rig {
        let directory = try makeTempDirectory()
        let path = directory + "/d.sock"
        let seen = Seen()
        let server = DecisionServer(path: path, limits: limits, peerAllowed: peerAllowed) { line, connection in
            seen.record(line, connection, onGone: watchGone)
            handle?(line, connection)
        }
        try server.start()
        return Rig(directory: directory, path: path, seen: seen, server: server)
    }

    private func cleanUp(_ rig: Rig) {
        rig.server.stop()
        try? FileManager.default.removeItem(atPath: rig.directory)
    }

    private func line(_ text: String = "{\"v\":1}") -> String { text + "\n" }

    // MARK: Replies

    @Test(arguments: [(ReplyDecision.allow, "{\"d\":\"allow\"}"), (.deny, "{\"d\":\"deny\"}")])
    func replyIsExactlyOneLineThenEOF(decision: ReplyDecision, expected: String) throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line("{\"v\":1,\"x\":\"y\"}"))
        try #require(r.seen.wait(lines: 1))
        #expect(r.seen.line(0) == Data("{\"v\":1,\"x\":\"y\"}".utf8))
        #expect(r.seen.allOnMain)
        r.seen.connection(0).finish(decision)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data((expected + "\n").utf8))
        #expect(eof)
        #expect(Client(path: r.path)?.fd != nil)
    }

    @Test func hookReaderLogicAcceptsTheReply() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(.allow)
        #expect(client.hookReply() == Data("{\"d\":\"allow\"}".utf8))
    }

    @Test func finishWithNilClosesWithNoByte() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(nil)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        #expect(client.hookReply() == nil)
    }

    @Test(arguments: [(ReplyDecision?.some(.allow), ReplyDecision?.some(.deny)),
                      (.some(.deny), .some(.allow)),
                      (nil, .some(.allow)),
                      (.some(.allow), nil)])
    func onlyTheFirstFinishCounts(first: ReplyDecision?, second: ReplyDecision?) throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        let connection = r.seen.connection(0)
        connection.finish(first)
        connection.finish(second)
        let (bytes, eof) = client.readToEnd()
        let expected: Data = switch first {
        case .allow?: Data(DecisionServer.allowLine.utf8)
        case .deny?: Data(DecisionServer.denyLine.utf8)
        case nil: Data()
        }
        #expect(bytes == expected)
        #expect(eof)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    // MARK: Size, shape and time

    @Test func aLineAtTheHooksCeilingIsHandled() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        let body = String(repeating: "a", count: 120 * 1024)
        client.send(line(body))
        try #require(r.seen.wait(lines: 1))
        #expect(r.seen.line(0).count == 120 * 1024)
        r.seen.connection(0).finish(.deny)
        #expect(client.readToEnd().bytes == Data(DecisionServer.denyLine.utf8))
    }

    @Test(arguments: [128 * 1024 + 1, 300 * 1024])
    func anOversizedLineIsClosedUnanswered(size: Int) throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(Data(repeating: 0x61, count: size))
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    @Test func aTerminatedLineOverTheCapIsClosedUnanswered() throws {
        let r = try rig(limits: .init(lineCap: 64))
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line(String(repeating: "a", count: 65)))
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    @Test(arguments: ["{\"v\":1}\n{\"v\":1}\n", "{\"v\":1}\nx", "\n", "\n{\"v\":1}\n"])
    func extraBytesOrAnEmptyLineAreClosedUnanswered(payload: String) throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(payload)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    @Test func aPartialLineThenEOFIsClosedUnanswered() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send("{\"v\":1")
        client.halfClose()
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
        #expect(r.seen.gone == 0)
    }

    @Test func aSilentClientTimesOut() throws {
        let r = try rig(limits: .init(readTimeout: 0.05))
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    private enum Drip { case closedInTime, closedAfterAStall, neverClosed }

    /// Sends one byte every 20 ms until a send fails. A close counts for the deadline only when no
    /// gap since `start` reached `timeout`; after a longer gap even a deadline that restarts on every
    /// byte would have closed the connection.
    private func drip(_ client: Client, timeout: Duration, since start: ContinuousClock.Instant) -> Drip {
        let clock = ContinuousClock()
        var last = start
        var stalled = false
        let giveUp = Date(timeIntervalSinceNow: hangGuard)
        while Date() < giveUp {
            let now = clock.now
            if now - last >= timeout { stalled = true }
            last = now
            if !client.send("a") {
                // A stall between reading the clock and the send is a gap too.
                if clock.now - last >= timeout { stalled = true }
                return stalled ? .closedAfterAStall : .closedInTime
            }
            usleep(20_000)
        }
        return .neverClosed
    }

    @Test func aSlowDripDoesNotExtendTheDeadline() throws {
        let timeout: TimeInterval = 0.2
        let r = try rig(limits: .init(readTimeout: timeout))
        defer { cleanUp(r) }
        // One absolute deadline closes the connection while the client is still dripping, so a send
        // fails. A deadline that restarted on every byte would leave the loop running to the hang
        // guard. A runner stall can stretch one gap past the timeout and close any server, so such an
        // attempt proves nothing and is repeated on a fresh connection.
        var outcome = Drip.closedAfterAStall
        var client: Client?
        for _ in 0..<5 where outcome == .closedAfterAStall {
            let start = ContinuousClock().now
            let attempt = try #require(Client(path: r.path))
            client = attempt
            outcome = drip(attempt, timeout: .seconds(timeout), since: start)
        }
        try #require(outcome != .closedAfterAStall, "every attempt had a gap as long as the timeout")
        try #require(outcome == .closedInTime, "the server kept reading a client that never finished its line")
        let (bytes, eof) = try #require(client).readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    @Test func theTimeoutStopsOnceTheLineIsIn() throws {
        // The line has to beat the timer, and the server's queue can be starved for a while under
        // load, so the timeout is long next to anything a passing run needs.
        let r = try rig(limits: .init(readTimeout: 1))
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        usleep(1_300_000)
        r.seen.connection(0).finish(.allow)
        #expect(client.readToEnd().bytes == Data(DecisionServer.allowLine.utf8))
    }

    // MARK: Two clients, peers that leave

    @Test func twoConnectionsGetTheirOwnReplies() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let first = try #require(Client(path: r.path))
        let second = try #require(Client(path: r.path))
        first.send(line("{\"n\":1}"))
        second.send(line("{\"n\":2}"))
        try #require(r.seen.wait(lines: 2))
        for i in 0..<2 {
            let wanted: ReplyDecision = r.seen.line(i) == Data("{\"n\":1}".utf8) ? .allow : .deny
            r.seen.connection(i).finish(wanted)
        }
        #expect(first.readToEnd().bytes == Data(DecisionServer.allowLine.utf8))
        #expect(second.readToEnd().bytes == Data(DecisionServer.denyLine.utf8))
    }

    @Test func aPeerThatClosesBeforeFinishFiresGoneOnceOnMain() throws {
        let r = try rig()
        defer { cleanUp(r) }
        var client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        client = try #require(Client(path: r.path))  // the first is released and closes
        try #require(r.seen.wait(gone: 1))
        r.seen.connection(0).finish(.allow)
        drainMain()
        #expect(r.seen.gone == 1)
        #expect(r.seen.allOnMain)
        #expect(r.seen.connection(0).descriptor == -1)
        _ = client
    }

    @Test func aByteWhileWaitingClosesUnansweredAndFiresGone() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        client.send("x")
        try #require(r.seen.wait(gone: 1))
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        r.seen.connection(0).finish(.allow)
        drainMain()
        #expect(r.seen.gone == 1)
    }

    // MARK: Cap and peer

    @Test func theNinthConnectionIsRefusedAndASlotFreesUp() throws {
        let r = try rig()
        defer { cleanUp(r) }
        var held: [Client] = []
        for _ in 0..<8 {
            let c = try #require(Client(path: r.path))
            c.send(line())
            held.append(c)
        }
        try #require(r.seen.wait(lines: 8))
        let ninth = try #require(Client(path: r.path))
        ninth.send(line())
        let (bytes, eof) = ninth.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 8)

        r.seen.connection(0).finish(nil)
        #expect(held[0].readToEnd().eof)
        let tenth = try #require(Client(path: r.path))
        tenth.send(line("{\"n\":10}"))
        try #require(r.seen.wait(lines: 9))
        #expect(r.seen.line(8) == Data("{\"n\":10}".utf8))
        r.seen.connection(8).finish(.allow)
        #expect(tenth.readToEnd().bytes == Data(DecisionServer.allowLine.utf8))
    }

    @Test func aPeerThatIsNotAllowedIsClosedUnanswered() throws {
        let uids = NSLock()
        nonisolated(unsafe) var checked: [uid_t] = []
        let r = try rig(peerAllowed: { uid in
            uids.withLock { checked.append(uid) }
            return false
        })
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
        #expect(uids.withLock { checked } == [getuid()])
    }

    // MARK: Descriptors

    @Test func theListenerAndEveryAcceptedSocketAreCloseOnExec() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let listener = r.server.listenerDescriptor
        #expect(listener >= 0)
        #expect(fcntl(listener, F_GETFD) & FD_CLOEXEC != 0)
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        let accepted = r.seen.connection(0).descriptor
        #expect(accepted >= 0)
        #expect(fcntl(accepted, F_GETFD) & FD_CLOEXEC != 0)
        var nosigpipe: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, &size) == 0)
        #expect(nosigpipe != 0)
        r.seen.connection(0).finish(nil)
    }

    @Test func aChildProcessHoldsNoConnection() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))

        // Plain posix_spawn inherits every descriptor that is not close-on-exec.
        var pid: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("30"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/bin/sleep", nil, nil, arguments, environ) == 0)
        defer {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }

        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionServer.allowLine.utf8))
        #expect(eof)
        #expect(kill(pid, 0) == 0)
    }

    // MARK: Socket file and lifecycle

    @Test func theSocketFileIsOwnerOnlyAndReplacesAStaleOne() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        try Data("stale".utf8).write(to: URL(fileURLWithPath: path))
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        defer { server.stop() }
        try server.start()
        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(Client(path: path) != nil)
    }

    @Test func aMissingDirectoryIsCreatedOwnerOnly() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let inner = directory + "/support"
        let server = DecisionServer(path: inner + "/d.sock") { _, connection in connection.finish(nil) }
        defer { server.stop() }
        try server.start()
        var info = stat()
        #expect(stat(inner, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }

    @Test func aPathTooLongForASocketThrowsAndBindsNothing() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/" + String(repeating: "x", count: 120) + ".sock"
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
        #expect(server.listenerDescriptor == -1)
    }

    @Test func aSecondStartWhileListeningChangesNothing() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let before = r.server.listenerDescriptor
        try r.server.start()
        #expect(r.server.listenerDescriptor == before)
        #expect(r.server.isListening)
    }

    @Test func stopClosesWaitersWithNoByteRemovesTheFileAndCanRestart() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        let waiting = r.seen.connection(0)

        r.server.stop()
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        #expect(!FileManager.default.fileExists(atPath: r.path))
        #expect(Client(path: r.path) == nil)
        #expect(!r.server.isListening)
        waiting.finish(.allow)  // after the stop: writes nothing, crashes nothing
        drainMain()
        #expect(r.seen.gone == 0)

        try r.server.start()
        let again = try #require(Client(path: r.path))
        again.send(line("{\"n\":2}"))
        try #require(r.seen.wait(lines: 2))
        r.seen.connection(1).finish(.deny)
        #expect(again.readToEnd().bytes == Data(DecisionServer.denyLine.utf8))
    }

    @Test func stopWhileAClientIsStillSendingClosesIt() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send("{\"v\"")
        r.server.stop()
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    @Test func aStoppedServerRefusesNewConnections() throws {
        let r = try rig()
        defer { cleanUp(r) }
        r.server.stop()
        #expect(Client(path: r.path) == nil)
    }

    @Test func theServerWritesNothingUntilFinished() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        var pfd = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
        #expect(poll(&pfd, 1, 50) == 0)
        r.seen.connection(0).finish(nil)
    }

    // MARK: A stop between admit and start (F1)

    @Test func aStopBetweenAdmitAndStartClosesTheDescriptorAndStartsNothing() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let seen = Seen()
        let server = DecisionServer(path: path) { line, connection in seen.record(line, connection) }
        defer { server.stop() }
        let caught = Box<DecisionServer.Connection>()
        let ran = DispatchSemaphore(value: 0)
        server.beforeStart = { [unowned server] connection in
            caught.set(connection)
            server.stop()
            ran.signal()
        }
        try server.start()
        let client = try #require(Client(path: path))
        client.send(line())
        try #require(ran.wait(timeout: .now() + hangGuard) == .success)
        // The queue is serial: this returns once the admit that ran the hook, and so `start`, is done.
        server.queue.sync {}
        let connection = try #require(caught.value)
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(seen.count == 0)
    }

    @Test func aConnectionThatWasNotStoppedReleasesItsDescriptorOnClose() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        let connection = r.seen.connection(0)
        #expect(!connection.descriptorReleased)
        connection.finish(nil)
        #expect(client.readToEnd().eof)
        r.server.queue.sync {}
        #expect(connection.descriptorReleased)
    }

    // MARK: What is at the socket path (F2, F3)

    private func fileMode(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode : nil
    }

    @Test func aSymlinkAtTheSocketPathIsReplacedAndItsTargetIsLeftAlone() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let target = directory + "/target"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
        #expect(chmod(target, 0o644) == 0)
        let path = directory + "/d.sock"
        #expect(symlink(target, path) == 0)
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        defer { server.stop() }
        try server.start()
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFSOCK)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o600)
        #expect(fileMode(target).map { $0 & 0o777 } == 0o644)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("keep".utf8))
        #expect(Client(path: path) != nil)
    }

    @Test func aDirectoryAtTheSocketPathFailsTheStartCleanly() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        #expect(mkdir(path, 0o755) == 0)
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
        #expect(server.listenerDescriptor == -1)
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFDIR)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o755)
    }

    @Test func aSymlinkSwappedInAfterBindIsNeverFollowedOrListenedThrough() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let target = directory + "/target"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
        #expect(chmod(target, 0o644) == 0)
        let path = directory + "/d.sock"
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        server.afterBind = {
            unlink(path)
            symlink(target, path)
        }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
        #expect(server.listenerDescriptor == -1)
        #expect(fileMode(target).map { $0 & 0o777 } == 0o644)
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFLNK)
        #expect(Client(path: path) == nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("keep".utf8))
    }

    /// The process umask is shared with every thread, so no test (and no server) changes it. The
    /// widest case is built directly instead: the hook makes the freshly bound file world-accessible,
    /// as a umask of 0 would, and the server must narrow it by itself.
    @Test func theSocketIsNarrowedToOwnerOnlyWhateverBindCreatedIt() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let widened = Box<mode_t>()
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        defer { server.stop() }
        server.afterBind = {
            chmod(path, 0o777)
            widened.set(self.fileMode(path).map { $0 & 0o777 } ?? 0)
        }
        try server.start()
        #expect(widened.value == 0o777)
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFSOCK)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o600)
        #expect(Client(path: path) != nil)
    }

    // MARK: The socket directory (F2)

    @Test func aSymlinkAsTheSocketDirectoryFailsTheStartAndNothingIsCreatedThroughIt() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let real = directory + "/real"
        #expect(mkdir(real, 0o700) == 0)
        #expect(symlink(real, directory + "/link") == 0)
        let server = DecisionServer(path: directory + "/link/d.sock") { _, connection in connection.finish(nil) }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
        #expect(try FileManager.default.contentsOfDirectory(atPath: real).isEmpty)
    }

    @Test func aFileAsTheSocketDirectoryFailsTheStart() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: directory + "/notadir"))
        let server = DecisionServer(path: directory + "/notadir/d.sock") { _, connection in connection.finish(nil) }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
    }

    @Test func anExistingDirectoryWiderThanOwnerOnlyIsNarrowedBeforeTheSocketIsBound() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(chmod(directory, 0o755) == 0)
        let server = DecisionServer(path: directory + "/d.sock") { _, connection in connection.finish(nil) }
        defer { server.stop() }
        try server.start()
        #expect(fileMode(directory).map { $0 & 0o777 } == 0o700)
        #expect(Client(path: directory + "/d.sock") != nil)
    }

    // MARK: A failed listen removes only the socket it bound (F3)

    @Test func aFailedListenRemovesTheSocketItBound() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        server.listenCall = { _, _ in
            errno = EINVAL
            return -1
        }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
        #expect(fileMode(path) == nil)
    }

    @Test func aFailedListenLeavesAReplacementAtTheSocketPath() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        server.listenCall = { _, _ in
            unlink(path)
            try? Data("other".utf8).write(to: URL(fileURLWithPath: path))
            errno = EINVAL
            return -1
        }
        #expect(throws: DecisionServer.Failure.self) { try server.start() }
        #expect(!server.isListening)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("other".utf8))
    }

    @Test func stopLeavesAReplacementAtTheSocketPath() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let server = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        try server.start()
        unlink(path)
        try Data("other".utf8).write(to: URL(fileURLWithPath: path))
        server.stop()
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("other".utf8))
    }

    @Test func stoppingAnOlderServerDoesNotRemoveTheNewerOnesSocket() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let older = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        let newer = DecisionServer(path: path) { _, connection in connection.finish(nil) }
        defer { newer.stop() }
        try older.start()
        try newer.start()  // takes the name over
        older.stop()
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(Client(path: path) != nil)
        newer.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    // MARK: A reply that cannot be written at once (F5)

    /// A `write` that fails with `errors` first, then writes `chunk` bytes at a time.
    private final class FlakyWrite: @unchecked Sendable {
        private let lock = NSLock()
        private var errors: [Int32]
        private let chunk: Int
        private(set) var calls = 0

        init(errors: [Int32], chunk: Int = .max) {
            self.errors = errors
            self.chunk = chunk
        }

        func callAsFunction(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
            let fail = lock.withLock { () -> Int32? in
                calls += 1
                return errors.isEmpty ? nil : errors.removeFirst()
            }
            if let fail {
                errno = fail
                return -1
            }
            return Darwin.write(fd, bytes, min(count, chunk))
        }
    }

    @Test(arguments: [
        ([EAGAIN], Int.max), ([EAGAIN, EAGAIN, EAGAIN], Int.max), ([ENOBUFS, ENOBUFS], Int.max),
        ([EINTR, EAGAIN, ENOBUFS], Int.max), ([], 1), ([EAGAIN], 1),
    ] as [([Int32], Int)])
    func aReplyThatCannotBeWrittenAtOnceIsStillDeliveredWhole(errors: [Int32], chunk: Int) throws {
        let flaky = FlakyWrite(errors: errors, chunk: chunk)
        var limits = DecisionServer.Limits()
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionServer.allowLine.utf8))
        #expect(eof)
        #expect(flaky.calls >= errors.count + 1)
    }

    @Test(arguments: [EAGAIN, ENOBUFS])
    func aSocketThatNeverTakesTheReplyEndsUnansweredWithinTheWriteTimeout(error: Int32) throws {
        let flaky = FlakyWrite(errors: Array(repeating: error, count: 1_000_000))
        var limits = DecisionServer.Limits()
        limits.writeTimeout = 0.1
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        #expect(flaky.calls > 1)
    }

    /// A `write` that sends `first` bytes of the first call, then fails with `error` for good.
    private final class StuckWrite: @unchecked Sendable {
        private let lock = NSLock()
        private let first: Int
        private let error: Int32
        private var sent = false
        private(set) var calls = 0

        init(first: Int, error: Int32) {
            self.first = first
            self.error = error
        }

        func callAsFunction(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
            let part = lock.withLock { () -> Int? in
                calls += 1
                defer { sent = true }
                return sent ? nil : min(first, count)
            }
            if let part, part > 0 { return Darwin.write(fd, bytes, part) }
            errno = error
            return -1
        }
    }

    @Test func aKernelOutOfBuffersIsRetriedAfterAPauseNotSpunOn() throws {
        let stuck = StuckWrite(first: 0, error: ENOBUFS)
        var limits = DecisionServer.Limits()
        limits.writeTimeout = 1
        limits.write = { stuck($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        // A pause of about 10 ms allows about 100 calls in a second; a spin makes many thousands.
        #expect(stuck.calls > 1)
        #expect(stuck.calls < 200)
    }

    @Test(arguments: [EAGAIN, ENOBUFS])
    func aPartlyWrittenReplyThatCannotFinishNeverLooksLikeAFullLine(error: Int32) throws {
        let stuck = StuckWrite(first: 5, error: error)
        var limits = DecisionServer.Limits()
        limits.writeTimeout = 0.1
        limits.write = { stuck($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionServer.allowLine.utf8.prefix(5)))
        #expect(bytes.last != 0x0A)
        #expect(eof)
        #expect(client.hookReply() == nil)
    }

    @Test func aHardWriteErrorEndsUnansweredAtOnce() throws {
        let flaky = FlakyWrite(errors: [EIO])
        var limits = DecisionServer.Limits()
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        client.send(line())
        try #require(r.seen.wait(lines: 1))
        r.seen.connection(0).finish(.deny)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        #expect(flaky.calls == 1)
    }
}

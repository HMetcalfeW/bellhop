import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

// Real sockets under a short temp directory (sun_path holds about 100 bytes). Every wait is on an
// event and none has a deadline: the handler runs on the main queue, which the full parallel run
// keeps busy for seconds at a time, so any clock here would measure that queue and not the server.
// The server's own read deadline is a seam (`Limits.deadline`): tests that are not about it pass one
// that never fires, and the tests about it fire it by hand.

/// A read deadline that is never armed, for tests that are not about it.
private func undated(_ edit: (inout DecisionServer.Limits) -> Void = { _ in }) -> DecisionServer.Limits {
    var limits = DecisionServer.Limits()
    limits.deadline = { _, _, _ in {} }
    edit(&limits)
    return limits
}

/// The directory a socket fixture binds in. Under the run's temporary directory when the longest socket path
/// in it fits `sun_path`, so a hard-killed run's cleanup finds the files; under `/tmp` when it would not.
func socketDirectoryBase(
    temporary: String, prefix: String, socket: String,
    limit: Int = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
) -> String {
    let longest = "\(temporary)/\(prefix)-XXXXXX/\(socket)"
    return longest.utf8.count < limit ? temporary : "/tmp"
}

/// A fresh directory for one test's socket, named `<prefix>-XXXXXX` so each test's socket path is its own.
func makeSocketDirectory(prefix: String, socket: String) throws -> String {
    let base = socketDirectoryBase(temporary: TestEnv.temporaryDirectory.path, prefix: prefix, socket: socket)
    var template = Array("\(base)/\(prefix)-XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return String(cString: template)
}

/// A peer closed its end before the request line it was to deliver arrived.
struct PeerClosedBeforeDelivery: Error {}

/// Watches client descriptors for the server closing them, so a delivery wait ends with an error instead of
/// waiting for a line that can no longer come. Bytes waiting on a descriptor are a reply, not a close: the
/// watch stops looking at that descriptor.
final class PeerWatch: @unchecked Sendable {
    private let cond: NSCondition
    private let wake: (read: Int32, write: Int32)
    private let ended = DispatchSemaphore(value: 0)
    private var closedPeer = false

    /// Read with `cond` held.
    var closed: Bool { closedPeer }

    init(_ descriptors: [Int32], cond: NSCondition) {
        self.cond = cond
        var ends: [Int32] = [-1, -1]
        precondition(pipe(&ends) == 0, "wake pipe")
        ends.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        wake = (ends[0], ends[1])
        Thread.detachNewThread { [self] in
            watch(descriptors)
            ended.signal()
        }
    }

    /// Ends the watch and waits for it. Call without `cond` held.
    func stop() {
        var byte: UInt8 = 0
        _ = write(wake.write, &byte, 1)
        ended.wait()
        close(wake.read)
        close(wake.write)
    }

    private func watch(_ descriptors: [Int32]) {
        var fds = descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        fds.append(pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0))
        let last = fds.count - 1
        while true {
            if poll(&fds, nfds_t(fds.count), -1) < 0 {
                if errno == EINTR { continue }
                return
            }
            if fds[last].revents != 0 { return }
            for i in 0..<last where fds[i].revents != 0 {
                var byte: UInt8 = 0
                let n = recv(fds[i].fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if n > 0 {
                    fds[i].fd = -1
                    continue
                }
                cond.lock()
                closedPeer = true
                cond.broadcast()
                cond.unlock()
                return
            }
        }
    }
}

/// Blocks on `cond` until `done` holds. Throws once a peer has closed while it still does not.
func waitForDelivery(_ cond: NSCondition, peers: [Int32], until done: () -> Bool) throws {
    let watch = PeerWatch(peers, cond: cond)
    defer { watch.stop() }
    cond.lock()
    defer { cond.unlock() }
    while !done() {
        if watch.closed { throw PeerClosedBeforeDelivery() }
        cond.wait()
    }
}

/// Something that happens once, on another thread, that a test waits for while its client is open.
final class Occurrence: @unchecked Sendable {
    private let cond = NSCondition()
    private var happened = false

    func happen() {
        cond.lock()
        happened = true
        cond.broadcast()
        cond.unlock()
    }

    /// Returns once it has happened; throws if `client` is closed first.
    func wait(closedBy client: Int32) throws {
        try waitForDelivery(cond, peers: [client]) { happened }
    }

    /// Blocks until `happen()` has been called.
    func wait() {
        cond.lock()
        defer { cond.unlock() }
        while !happened { cond.wait() }
    }
}

/// Records each write retry scheduled on `ENOBUFS` and each one cancelled, and fires one when told to.
private final class HeldRetry: @unchecked Sendable {
    struct Arm {
        let delayMs: Int32
        let fire: () -> Void
        var cancelled = false
    }

    private let lock = NSLock()
    private var recorded: [Arm] = []

    var arms: [Arm] { lock.withLock { recorded } }

    func install(on limits: inout DecisionServer.Limits) {
        limits.retryWrite = { [self] delayMs, _, fire in
            let index = lock.withLock { () -> Int in
                recorded.append(Arm(delayMs: delayMs, fire: fire))
                return recorded.count - 1
            }
            return { [self] in lock.withLock { recorded[index].cancelled = true } }
        }
    }

    /// Runs arm `index`'s `fire` on the server's queue, cancelled or not.
    func fire(_ index: Int, on queue: DispatchQueue) {
        let fire = lock.withLock { recorded[index].fire }
        queue.sync { fire() }
    }
}

/// Records each deadline the server arms and each one it cancels, and fires one when told to.
private final class HeldDeadline: @unchecked Sendable {
    struct Arm {
        let delay: TimeInterval
        let fire: () -> Void
        var cancelled = false
    }

    private let lock = NSLock()
    private var recorded: [Arm] = []

    var arms: [Arm] { lock.withLock { recorded } }

    func limits(_ edit: (inout DecisionServer.Limits) -> Void = { _ in }) -> DecisionServer.Limits {
        var limits = DecisionServer.Limits()
        limits.now = { 0 }
        limits.deadline = { [self] delay, _, fire in
            let index = lock.withLock { () -> Int in
                recorded.append(Arm(delay: delay, fire: fire))
                return recorded.count - 1
            }
            return { [self] in lock.withLock { recorded[index].cancelled = true } }
        }
        edit(&limits)
        return limits
    }

    /// Runs arm `index`'s `fire` on the server's queue, as the timer would, cancelled or not.
    func fire(_ index: Int, on queue: DispatchQueue) {
        let fire = lock.withLock { recorded[index].fire }
        queue.sync { fire() }
    }
}

/// What the handler saw, readable from the test thread.
private final class Seen: @unchecked Sendable {
    private let cond = NSCondition()
    private var lines: [Data] = []
    private var connections: [DecisionServer.Connection] = []
    private var mainFlags: [Bool] = []
    private var goneCount = 0
    private var admittedConnections: [DecisionServer.Connection] = []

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

    /// Called from `beforeStart`, which runs on the server's queue just before the connection's sources
    /// and read deadline are armed.
    func admit(_ connection: DecisionServer.Connection) {
        cond.lock()
        admittedConnections.append(connection)
        cond.broadcast()
        cond.unlock()
    }

    /// The `i`th connection the server admitted, whether or not it has delivered a line.
    func admitted(_ i: Int) -> DecisionServer.Connection { cond.withLock { admittedConnections[i] } }

    /// Returns once `n` lines have arrived; throws if one of `clients` is closed first.
    func wait(lines n: Int, from clients: [Client]) throws {
        try waitForDelivery(cond, peers: clients.map(\.fd)) { lines.count >= n }
    }
    func wait(gone n: Int) { block { goneCount >= n } }

    /// Returns once `n` connections have been admitted and, the queue being serial, started; throws if one of
    /// `clients` is closed first.
    func wait(admitted n: Int, on queue: DispatchQueue, from clients: [Client]) throws {
        try waitForDelivery(cond, peers: clients.map(\.fd)) { admittedConnections.count >= n }
        queue.sync {}
    }

    private func block(until done: () -> Bool) {
        cond.lock()
        defer { cond.unlock() }
        while !done() { cond.wait() }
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
    private(set) var fd: Int32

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

    deinit { if fd >= 0 { close(fd) } }

    func closeNow() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
    }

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

    /// Reads `count` bytes, returning nil if EOF or an error arrives sooner.
    func readExact(_ count: Int) -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        var chunk = [UInt8](repeating: 0, count: 4096)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while data.count < count {
            let ready = poll(&pfd, 1, -1)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 { return nil }
            let want = min(chunk.count, count - data.count)
            let n = read(fd, &chunk, want)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            data.append(contentsOf: chunk[0..<n])
        }
        return data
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

    /// The reply the way `Await.readReply` takes it: one line, the newline the last byte, then EOF.
    func hookReply() -> Data? {
        let (bytes, eof) = readToEnd()
        guard eof, let newline = bytes.firstIndex(of: 0x0A), newline == bytes.count - 1 else { return nil }
        return Data(bytes[0..<newline])
    }
}

private func makeTempDirectory() throws -> String { try makeSocketDirectory(prefix: "ds", socket: "d.sock") }

private func drainMain() {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { done.signal() }
    done.wait()
}

/// Fills a non-blocking socket's send buffer until `write(2)` returns `EAGAIN`/`EWOULDBLOCK`,
/// returning the exact number of filler bytes written so the peer can drain them later.
private func fillSocketBuffer(_ fd: Int32) -> Int {
    let chunk = [UInt8](repeating: 0x58, count: 4096)
    var total = 0
    for step in [chunk.count, 1] {
        while true {
            let n = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, step) }
            if n > 0 {
                total += n
                continue
            }
            if n < 0 && errno == EINTR { continue }
            break
        }
    }
    return total
}

@Suite(.serialized) struct DecisionServerTests {
    private struct Rig {
        let directory: String
        let path: String
        let seen: Seen
        let server: DecisionServer
    }

    /// A started server; `handle` runs on the main queue for each request, after it is recorded.
    /// `limits` has a read deadline that never fires unless the test passes its own.
    private func rig(limits: DecisionServer.Limits = undated(),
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
        server.beforeStart = { seen.admit($0) }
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
        try #require(client.send(line("{\"v\":1,\"x\":\"y\"}")))
        try r.seen.wait(lines: 1, from: [client])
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        r.seen.connection(0).finish(.allow)
        #expect(client.hookReply() == Data("{\"d\":\"allow\"}".utf8))
    }

    @Test func finishWithNilClosesWithNoByte() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)
        connection.finish(first)
        connection.finish(second)
        let (bytes, eof) = client.readToEnd()
        let expected: Data = switch first {
        case .allow?: Data(DecisionWire.allowLine.utf8)
        case .deny?: Data(DecisionWire.denyLine.utf8)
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
        try #require(client.send(line(body)))
        try r.seen.wait(lines: 1, from: [client])
        #expect(r.seen.line(0).count == 120 * 1024)
        r.seen.connection(0).finish(.deny)
        #expect(client.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))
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
        let r = try rig(limits: undated { $0.lineCap = 64 })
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
        try #require(client.send("{\"v\":1"))
        client.halfClose()
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
        #expect(r.seen.gone == 0)
    }

    // The read deadline is held by the test: it records when the server arms and cancels it, and the
    // test fires it on the server's queue when it wants the deadline to have passed.

    /// A server whose deadline is held, with one client connected and the deadline armed for it.
    private func heldRig(_ held: HeldDeadline) throws -> (rig: Rig, client: Client) {
        let r = try rig(limits: held.limits { $0.readTimeout = 7 })
        let client = try #require(Client(path: r.path))
        try r.seen.wait(admitted: 1, on: r.server.queue, from: [client])
        // A test that fires arm 0 would otherwise crash the run on an empty list.
        try #require(held.arms.count == 1, "the deadline was armed")
        return (r, client)
    }

    @Test func theDeadlineIsCancelledOnceTheLineIsIn() throws {
        let held = HeldDeadline()
        let (r, client) = try heldRig(held)
        defer { cleanUp(r) }
        #expect(held.arms.map(\.delay) == [7], "armed once, with the read timeout")
        #expect(held.arms.map(\.cancelled) == [false])
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        // The reply has not been asked for yet, so only the line can have cancelled it.
        #expect(held.arms.map(\.cancelled) == [true])
        r.seen.connection(0).finish(.allow)
        #expect(client.readToEnd().bytes == Data(DecisionWire.allowLine.utf8))
    }

    @Test func aDeadlineThatFiresAfterTheLineIsInChangesNothing() throws {
        let held = HeldDeadline()
        let (r, client) = try heldRig(held)
        defer { cleanUp(r) }
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        // A deadline already running when the line arrived cannot be recalled by cancelling it.
        held.fire(0, on: r.server.queue)
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8))
        #expect(eof)
    }

    @Test func aSilentClientIsClosedWhenTheDeadlineFires() throws {
        let held = HeldDeadline()
        let (r, client) = try heldRig(held)
        defer { cleanUp(r) }
        var pending = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
        #expect(poll(&pending, 1, 0) == 0, "nothing closes the client before the deadline")
        held.fire(0, on: r.server.queue)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    /// Returns once the server has read everything the client sent so far and finished handling it.
    /// A write to a Unix socket lands in the peer's receive buffer before it returns, so an empty
    /// buffer means the server's `read` has taken the bytes. That `read` and the handling after it
    /// run under the connection's lock, which `descriptor` takes, so the handling is over once it returns.
    private func drained(_ connection: DecisionServer.Connection) {
        while true {
            var byte: UInt8 = 0
            let pending = recv(connection.descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if pending <= 0 { break }
            usleep(1_000)  // a poll interval, not a deadline
        }
        _ = connection.descriptor
    }

    @Test func theDefaultDeadlineClosesASilentClient() throws {
        // The one test that runs the deadline the app uses: a short delay, and no clock here. The
        // server's own timer is what ends the wait for EOF.
        var limits = DecisionServer.Limits()
        limits.readTimeout = 0.05
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    @Test func bytesBeforeTheLineIsCompleteDoNotRearmTheDeadline() throws {
        let held = HeldDeadline()
        let (r, client) = try heldRig(held)
        defer { cleanUp(r) }
        let connection = r.seen.admitted(0)
        // Each part is its own read, so a deadline re-armed when a read leaves the line unfinished shows.
        for part in ["{\"v\"", ":1"] {
            try #require(client.send(part))
            drained(connection)
            #expect(held.arms.count == 1, "a read that left the line unfinished re-armed the deadline")
        }
        try #require(client.send("}\n"))
        try r.seen.wait(lines: 1, from: [client])
        #expect(held.arms.count == 1, "one deadline for the whole line, however many reads it took")
        r.seen.connection(0).finish(nil)
    }

    @Test func theDeadlineClosesAClientThatNeverFinishesItsLine() throws {
        let held = HeldDeadline()
        let (r, client) = try heldRig(held)
        defer { cleanUp(r) }
        try #require(client.send("{\"v\""))
        drained(r.seen.admitted(0))
        held.fire(0, on: r.server.queue)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 0)
    }

    // MARK: Two clients, peers that leave

    @Test func twoConnectionsGetTheirOwnReplies() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let first = try #require(Client(path: r.path))
        let second = try #require(Client(path: r.path))
        try #require(first.send(line("{\"n\":1}")))
        try #require(second.send(line("{\"n\":2}")))
        try r.seen.wait(lines: 2, from: [first, second])
        for i in 0..<2 {
            let wanted: ReplyDecision = r.seen.line(i) == Data("{\"n\":1}".utf8) ? .allow : .deny
            r.seen.connection(i).finish(wanted)
        }
        #expect(first.readToEnd().bytes == Data(DecisionWire.allowLine.utf8))
        #expect(second.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))
    }

    @Test func aPeerThatClosesBeforeFinishFiresGoneOnceOnMain() throws {
        let r = try rig()
        defer { cleanUp(r) }
        var client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        client = try #require(Client(path: r.path))  // the first is released and closes
        r.seen.wait(gone: 1)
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        try #require(client.send("x"))
        r.seen.wait(gone: 1)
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
        for i in 0..<8 {
            let c = try #require(Client(path: r.path))
            try #require(c.send(line("{\"n\":\(i)}")))
            held.append(c)
        }
        try r.seen.wait(lines: 8, from: held)
        let ninth = try #require(Client(path: r.path))
        ninth.send(line())
        let (bytes, eof) = ninth.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.count == 8)

        // The first request to arrive need not be the first client to connect; finish the connection
        // that request came in on and read from the client that sent it.
        let first = try #require(held.indices.first { r.seen.line(0) == Data("{\"n\":\($0)}".utf8) })
        r.seen.connection(0).finish(nil)
        #expect(held[first].readToEnd().eof)
        let tenth = try #require(Client(path: r.path))
        try #require(tenth.send(line("{\"n\":10}")))
        try r.seen.wait(lines: 9, from: [tenth])
        #expect(r.seen.line(8) == Data("{\"n\":10}".utf8))
        r.seen.connection(8).finish(.allow)
        #expect(tenth.readToEnd().bytes == Data(DecisionWire.allowLine.utf8))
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let accepted = r.seen.connection(0).descriptor
        #expect(accepted >= 0)
        #expect(fcntl(accepted, F_GETFD) & FD_CLOEXEC != 0)
        var nosigpipe: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, &size) == 0)
        #expect(nosigpipe != 0)
        r.seen.connection(0).finish(nil)
    }

    /// A live child, spawned while the connection is open, reports whether it holds the listener and the accepted
    /// socket. Closing the server's end would reach a child's copy as well, so only the child's own view shows it.
    @Test func aChildProcessHoldsNeitherTheListenerNorTheConnection() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let listener = r.server.listenerDescriptor
        let accepted = r.seen.connection(0).descriptor
        try #require(listener >= 0 && accepted >= 0)

        // The child's stdin is a pipe it blocks on, so it is alive and has exec'd before it looks. Both pipe
        // ends in this process are close-on-exec; `dup2` into the child's 0 and 1 clears that for those two only.
        var release: [Int32] = [-1, -1]
        var report: [Int32] = [-1, -1]
        try #require(pipe(&release) == 0)
        try #require(pipe(&report) == 0)
        for end in release + report { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(release[1], F_SETNOSIGPIPE, 1)
        defer {
            for end in release + report where end >= 0 { close(end) }
        }

        var actions: posix_spawn_file_actions_t?
        try #require(posix_spawn_file_actions_init(&actions) == 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        try #require(posix_spawn_file_actions_adddup2(&actions, release[0], 0) == 0)
        try #require(posix_spawn_file_actions_adddup2(&actions, report[1], 1) == 0)

        // `/bin/test -e /dev/fd/N` is true only when this process holds descriptor N. The child needs nothing
        // from the environment, so it gets none.
        let script = "read go; for n in \(listener) \(accepted); do /bin/test -e /dev/fd/$n && echo open || echo closed; done"
        var pid: pid_t = 0
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sh"), strdup("-c"), strdup(script), nil]
        defer { arguments.forEach { free($0) } }
        let environment: [UnsafeMutablePointer<CChar>?] = [nil]
        // `kill(0, ...)` signals the test's own process group, so cleanup is armed only for a real child.
        try #require(posix_spawn(&pid, "/bin/sh", &actions, nil, arguments, environment) == 0)
        try #require(pid > 0)
        defer {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }

        // The connection is still open and unanswered: the descriptors are checked while the server holds them.
        #expect(write(release[1], "go\n", 3) == 3)
        close(release[1])
        release[1] = -1
        close(report[1])
        report[1] = -1
        var answer = Data()
        var chunk = [UInt8](repeating: 0, count: 64)
        while true {
            let n = read(report[0], &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            answer.append(chunk, count: n)
        }
        #expect(String(decoding: answer, as: UTF8.self) == "closed\nclosed\n")
        r.seen.connection(0).finish(nil)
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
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
        try #require(again.send(line("{\"n\":2}")))
        try r.seen.wait(lines: 2, from: [again])
        r.seen.connection(1).finish(.deny)
        #expect(again.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))
    }

    @Test func stopWhileAClientIsStillSendingClosesIt() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send("{\"v\""))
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        var pfd = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
        #expect(poll(&pfd, 1, 50) == 0)
        r.seen.connection(0).finish(nil)
    }

    // MARK: A stop between admit and start

    @Test func aStopBetweenAdmitAndStartClosesTheDescriptorAndStartsNothing() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let seen = Seen()
        let server = DecisionServer(path: path) { line, connection in seen.record(line, connection) }
        defer { server.stop() }
        let caught = Box<DecisionServer.Connection>()
        let ran = Occurrence()
        server.beforeStart = { [unowned server] connection in
            caught.set(connection)
            // Before the stop, which closes the client: a close seen first is a server that never got here.
            ran.happen()
            server.stop()
        }
        try server.start()
        let client = try #require(Client(path: path))
        client.send(line())
        try ran.wait(closedBy: client.fd)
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
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)
        #expect(!connection.descriptorReleased)
        connection.finish(nil)
        #expect(client.readToEnd().eof)
        r.server.queue.sync {}
        #expect(connection.descriptorReleased)
    }

    // MARK: What is at the socket path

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

    // MARK: The socket directory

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

    // MARK: A failed listen removes only the socket it bound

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

    // MARK: A reply that cannot be written at once

    /// A `write` that fails with `errors` first, then writes `chunk` bytes at a time; with `forever`
    /// set, it fails with that error on every call.
    private final class FlakyWrite: @unchecked Sendable {
        private let lock = NSLock()
        private var errors: [Int32]
        private let forever: Int32?
        private let chunk: Int
        private(set) var calls = 0

        init(errors: [Int32], chunk: Int = .max) {
            self.errors = errors
            forever = nil
            self.chunk = chunk
        }

        init(alwaysFailingWith error: Int32) {
            errors = []
            forever = error
            chunk = .max
        }

        func callAsFunction(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
            let fail = lock.withLock { () -> Int32? in
                calls += 1
                if let forever { return forever }
                return errors.isEmpty ? nil : errors.removeFirst()
            }
            if let fail {
                errno = fail
                return -1
            }
            return Darwin.write(fd, bytes, min(count, chunk))
        }
    }

    /// A clock that moves `step` nanoseconds on every reading, so a write deadline passes after a
    /// fixed number of retries however fast or slow the machine runs.
    private final class SteppedClock: @unchecked Sendable {
        private let lock = NSLock()
        private let step: UInt64
        private var current: UInt64 = 0

        init(step: UInt64) { self.step = step }

        func callAsFunction() -> UInt64 {
            lock.withLock {
                defer { current += step }
                return current
            }
        }
    }

    @Test(arguments: [
        ([EAGAIN], Int.max), ([EAGAIN, EAGAIN, EAGAIN], Int.max), ([ENOBUFS, ENOBUFS], Int.max),
        ([EINTR, EAGAIN, ENOBUFS], Int.max), ([], 1), ([EAGAIN], 1),
    ] as [([Int32], Int)])
    func aReplyThatCannotBeWrittenAtOnceIsStillDeliveredWhole(errors: [Int32], chunk: Int) throws {
        let flaky = FlakyWrite(errors: errors, chunk: chunk)
        var limits = undated()
        limits.now = { 0 }  // the write deadline never passes, so only the retries decide the result
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8))
        #expect(eof)
        #expect(flaky.calls >= errors.count + 1)
    }

    @Test(arguments: [EAGAIN, ENOBUFS])
    func aSocketThatNeverTakesTheReplyEndsUnansweredOnceTheWriteDeadlinePasses(error: Int32) throws {
        let flaky = FlakyWrite(alwaysFailingWith: error)
        let clock = SteppedClock(step: 30_000_000)
        var limits = undated()
        limits.writeTimeout = 0.1
        limits.now = { clock() }
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        #expect(flaky.calls == 4, "a retry per clock step until the deadline passes")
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
        let clock = SteppedClock(step: 300_000_000)
        let pauses = Box<[Int32]>()
        pauses.set([])
        var limits = undated()
        limits.writeTimeout = 1
        limits.now = { clock() }
        limits.retryWrite = { ms, queue, fire in
            pauses.set((pauses.value ?? []) + [ms])
            let item = DispatchWorkItem(block: fire)
            queue.async(execute: item)
            return item.cancel
        }
        limits.write = { stuck($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        // The clock reads 0 (deadline 1 s), then 0.3, 0.6, 0.9 s: three retries, each after a 10 ms
        // delay, and the fourth reading at 1.2 s ends the wait. A spin would make calls with no delay.
        #expect(stuck.calls == 4)
        #expect(pauses.value == [10, 10, 10])
    }

    @Test(arguments: [EAGAIN, ENOBUFS])
    func aPartlyWrittenReplyThatCannotFinishNeverLooksLikeAFullLine(error: Int32) throws {
        let stuck = StuckWrite(first: 5, error: error)
        let clock = SteppedClock(step: 30_000_000)
        var limits = undated()
        limits.writeTimeout = 0.1
        limits.now = { clock() }
        limits.write = { stuck($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        r.seen.connection(0).finish(.allow)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8.prefix(5)))
        #expect(bytes.last != 0x0A)
        #expect(eof)
        #expect(client.hookReply() == nil)
    }

    @Test func aHardWriteErrorEndsUnansweredAtOnce() throws {
        let flaky = FlakyWrite(errors: [EIO])
        var limits = undated()
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        r.seen.connection(0).finish(.deny)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        #expect(flaky.calls == 1)
    }

    // MARK: Non-blocking replies off the caller's thread

    @Test func finishReturnsBeforeWritingAndDeliversOffMainThread() throws {
        let writeStarted = DispatchSemaphore(value: 0)
        let allowWrite = DispatchSemaphore(value: 0)
        let ranOnMain = Box<Bool>()
        var limits = undated()
        limits.write = { fd, bytes, count in
            ranOnMain.set(Thread.isMainThread)
            writeStarted.signal()
            allowWrite.wait()
            return Darwin.write(fd, bytes, count)
        }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        var releasedGate = false
        defer { if !releasedGate { allowWrite.signal() } }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)

        // Calling finish on the main queue must return immediately even though `allowWrite` is not
        // signalled until after this block finishes.
        DispatchQueue.main.sync {
            #expect(Thread.isMainThread)
            connection.finish(.allow)
            connection.finish(.deny)
        }
        writeStarted.wait()
        #expect(ranOnMain.value == false)
        // A concurrent finish and descriptor read must not block while `write` is executing.
        DispatchQueue.main.sync {
            #expect(connection.descriptor >= 0)
            connection.finish(.deny)
        }
        releasedGate = true
        allowWrite.signal()

        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8))
        #expect(eof)
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test func finishOnFullSocketReturnsImmediatelyAndDeliversOnceWritable() throws {
        let held = HeldDeadline()
        let r = try rig(limits: held.limits { $0.writeTimeout = 5 })
        defer { cleanUp(r) }
        let first = try #require(Client(path: r.path))
        try #require(first.send(line("{\"n\":1}")))
        try r.seen.wait(lines: 1, from: [first])
        let firstConnection = r.seen.connection(0)
        let filled = fillSocketBuffer(firstConnection.descriptor)
        try #require(filled > 0)

        DispatchQueue.main.sync {
            firstConnection.finish(.allow)
            firstConnection.finish(.deny)
        }
        r.server.queue.sync {}
        try #require(held.arms.count == 2)
        #expect(held.arms[1].delay == 5)
        #expect(!held.arms[1].cancelled)
        #expect(!firstConnection.descriptorReleased)
        #expect(firstConnection.descriptor >= 0)

        // A second connection completes end to end while the first is paused waiting for writability.
        let second = try #require(Client(path: r.path))
        try #require(second.send(line("{\"n\":2}")))
        try r.seen.wait(lines: 2, from: [second])
        DispatchQueue.main.sync { r.seen.connection(1).finish(.deny) }
        #expect(second.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))

        // Draining the filler frees the kernel buffer and lets the write source deliver the reply.
        let drainedFiller = try #require(first.readExact(filled))
        #expect(drainedFiller.count == filled)
        let (bytes, eof) = first.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8))
        #expect(eof)
        firstConnection.waitUntilReleased()
        #expect(firstConnection.descriptorReleased)
        #expect(firstConnection.descriptor == -1)
        #expect(held.arms[1].cancelled)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test func finishOnFullSocketTimesOutViaWriteDeadlineWithoutStarvingOtherConnections() throws {
        let held = HeldDeadline()
        let r = try rig(limits: held.limits { $0.writeTimeout = 5 })
        defer { cleanUp(r) }
        let first = try #require(Client(path: r.path))
        try #require(first.send(line("{\"n\":1}")))
        try r.seen.wait(lines: 1, from: [first])
        let firstConnection = r.seen.connection(0)
        let filled = fillSocketBuffer(firstConnection.descriptor)
        try #require(filled > 0)

        DispatchQueue.main.sync { firstConnection.finish(.allow) }
        r.server.queue.sync {}
        try #require(held.arms.count == 2)
        #expect(!firstConnection.descriptorReleased)

        let second = try #require(Client(path: r.path))
        try #require(second.send(line("{\"n\":2}")))
        try r.seen.wait(lines: 2, from: [second])
        DispatchQueue.main.sync { r.seen.connection(1).finish(.deny) }
        #expect(second.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))

        held.fire(1, on: r.server.queue)
        firstConnection.waitUntilReleased()
        #expect(firstConnection.descriptorReleased)
        #expect(firstConnection.descriptor == -1)
        let (bytes, eof) = first.readToEnd()
        #expect(bytes == Data(repeating: 0x58, count: filled))
        #expect(eof)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test func finishOnENOBUFSTimesOutViaWriteDeadlineWithoutStarvingOtherConnections() throws {
        let heldDeadline = HeldDeadline()
        let heldRetry = HeldRetry()
        let stalledFD = Box<Int32>()
        var limits = heldDeadline.limits { $0.writeTimeout = 5 }
        heldRetry.install(on: &limits)
        limits.write = { fd, bytes, count in
            if stalledFD.value == fd {
                errno = ENOBUFS
                return -1
            }
            return Darwin.write(fd, bytes, count)
        }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let first = try #require(Client(path: r.path))
        try #require(first.send(line("{\"n\":1}")))
        try r.seen.wait(lines: 1, from: [first])
        let firstConnection = r.seen.connection(0)
        stalledFD.set(firstConnection.descriptor)

        DispatchQueue.main.sync { firstConnection.finish(.allow) }
        r.server.queue.sync {}
        try #require(heldRetry.arms.count == 1)
        #expect(heldRetry.arms[0].delayMs == 10)
        #expect(!heldRetry.arms[0].cancelled)
        try #require(heldDeadline.arms.count == 2)
        #expect(!firstConnection.descriptorReleased)

        let second = try #require(Client(path: r.path))
        try #require(second.send(line("{\"n\":2}")))
        try r.seen.wait(lines: 2, from: [second])
        DispatchQueue.main.sync { r.seen.connection(1).finish(.deny) }
        #expect(second.readToEnd().bytes == Data(DecisionWire.denyLine.utf8))

        heldDeadline.fire(1, on: r.server.queue)
        firstConnection.waitUntilReleased()
        #expect(heldRetry.arms[0].cancelled)
        #expect(firstConnection.descriptorReleased)
        #expect(firstConnection.descriptor == -1)
        // A retry block already queued when cancelled is a safe no-op.
        heldRetry.fire(0, on: r.server.queue)
        let (bytes, eof) = first.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test func eagainThenENOBUFSCancelsWriteSourceUntilRetryFires() throws {
        let heldDeadline = HeldDeadline()
        let heldRetry = HeldRetry()
        let flaky = FlakyWrite(errors: [EAGAIN, ENOBUFS])
        let retryScheduled = Occurrence()
        var limits = heldDeadline.limits { $0.writeTimeout = 5 }
        heldRetry.install(on: &limits)
        let scheduleRetry = limits.retryWrite
        limits.retryWrite = { delayMs, queue, fire in
            let cancel = scheduleRetry(delayMs, queue, fire)
            retryScheduled.happen()
            return cancel
        }
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)

        DispatchQueue.main.sync { connection.finish(.allow) }
        // Call 1 returns EAGAIN (arms write source); write source fires call 2 returning ENOBUFS,
        // cancelling the write source and scheduling a retry without spinning.
        retryScheduled.wait()
        r.server.queue.sync {}
        #expect(heldRetry.arms.count == 1)
        #expect(heldRetry.arms[0].delayMs == 10)
        #expect(!heldRetry.arms[0].cancelled)
        #expect(flaky.calls == 2)
        #expect(!connection.descriptorReleased)

        heldRetry.fire(0, on: r.server.queue)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8))
        #expect(eof)
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        #expect(flaky.calls == 3)
        #expect(heldDeadline.arms[1].cancelled)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test func stopWhileReplyWriteIsWaitingOnEAGAINCancelsAndReleasesDescriptor() throws {
        let held = HeldDeadline()
        let r = try rig(limits: held.limits { $0.writeTimeout = 5 })
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)
        let filled = fillSocketBuffer(connection.descriptor)
        try #require(filled > 0)

        DispatchQueue.main.sync { connection.finish(.allow) }
        r.server.queue.sync {}
        try #require(held.arms.count == 2)
        #expect(!connection.descriptorReleased)

        r.server.stop()
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        #expect(held.arms[1].cancelled)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(repeating: 0x58, count: filled))
        #expect(eof)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test func peerDisconnectWhileReplyIsDrainingDoesNotFireGone() throws {
        let held = HeldDeadline()
        let writeFailed = Occurrence()
        var limits = held.limits { $0.writeTimeout = 5 }
        limits.write = { fd, bytes, count in
            let n = Darwin.write(fd, bytes, count)
            let code = errno
            if n < 0 && code != EINTR && code != EAGAIN && code != EWOULDBLOCK && code != ENOBUFS {
                writeFailed.happen()
            }
            errno = code
            return n
        }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)
        let filled = fillSocketBuffer(connection.descriptor)
        try #require(filled > 0)

        DispatchQueue.main.sync { connection.finish(.allow) }
        r.server.queue.sync {}
        try #require(held.arms.count == 2)
        #expect(!connection.descriptorReleased)

        client.closeNow()
        writeFailed.wait()
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        #expect(held.arms[1].cancelled)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test(arguments: [0.0, -1.0])
    func nonPositiveWriteTimeoutClosesImmediatelyWhenWriteWouldBlock(timeout: TimeInterval) throws {
        let held = HeldDeadline()
        let flaky = FlakyWrite(alwaysFailingWith: EAGAIN)
        var limits = held.limits { $0.writeTimeout = timeout }
        limits.write = { flaky($0, $1, $2) }
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)

        DispatchQueue.main.sync { connection.finish(.allow) }
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(flaky.calls == 1)
        #expect(held.arms.count == 1)
    }

    @Test(arguments: [0.0, -1.0])
    func nonPositiveWriteTimeoutStillDeliversWhenWriteSucceedsImmediately(timeout: TimeInterval) throws {
        let held = HeldDeadline()
        let r = try rig(limits: held.limits { $0.writeTimeout = timeout })
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)

        DispatchQueue.main.sync { connection.finish(.allow) }
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(DecisionWire.allowLine.utf8))
        #expect(eof)
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(held.arms.count == 1)
    }

    @Test func theDefaultWriteDeadlineClosesAStalledFullSocket() throws {
        var limits = DecisionServer.Limits()
        let defaultDeadline = limits.deadline
        let writeDeadlineFired = Occurrence()
        let armLock = NSLock()
        nonisolated(unsafe) var armCount = 0
        limits.now = { 0 }
        limits.deadline = { delay, queue, fire in
            let index = armLock.withLock { () -> Int in
                defer { armCount += 1 }
                return armCount
            }
            if index == 0 { return {} }
            return defaultDeadline(delay, queue) {
                fire()
                if index == 1 { writeDeadlineFired.happen() }
            }
        }
        limits.writeTimeout = 0.05
        let r = try rig(limits: limits)
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)
        let filled = fillSocketBuffer(connection.descriptor)
        try #require(filled > 0)

        DispatchQueue.main.sync { connection.finish(.allow) }
        // Wait for the real write deadline timer before reading from `client`, because reading
        // drains the kernel buffer and would allow the write to succeed.
        writeDeadlineFired.wait()
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        let (bytes, eof) = client.readToEnd()
        #expect(bytes == Data(repeating: 0x58, count: filled))
        #expect(eof)
        drainMain()
        #expect(r.seen.gone == 0)
    }

    @Test(arguments: [ReplyDecision?.some(.allow), nil])
    func finishBeforeStartDeliversAndReleasesDescriptor(decision: ReplyDecision?) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let seen = Seen()
        let server = DecisionServer(path: path, limits: undated()) { line, connection in
            seen.record(line, connection, onGone: true)
        }
        defer { server.stop() }
        let caught = Box<DecisionServer.Connection>()
        server.beforeStart = { connection in
            caught.set(connection)
            connection.finish(decision)
            connection.finish(.deny)
        }
        try server.start()
        let client = try #require(Client(path: path))
        let (bytes, eof) = client.readToEnd()
        let expected = decision == .allow ? Data(DecisionWire.allowLine.utf8) : Data()
        #expect(bytes == expected)
        #expect(eof)
        let connection = try #require(caught.value)
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        drainMain()
        #expect(seen.count == 0)
        #expect(seen.gone == 0)
    }

    @Test func finishWithNilAndDuplicateFinishFromMainActorCloseCleanlyWithoutGone() throws {
        let r = try rig()
        defer { cleanUp(r) }
        let client = try #require(Client(path: r.path))
        try #require(client.send(line()))
        try r.seen.wait(lines: 1, from: [client])
        let connection = r.seen.connection(0)

        DispatchQueue.main.sync {
            connection.finish(nil)
            connection.finish(.allow)
        }
        let (bytes, eof) = client.readToEnd()
        #expect(bytes.isEmpty)
        #expect(eof)
        connection.waitUntilReleased()
        #expect(connection.descriptorReleased)
        #expect(connection.descriptor == -1)
        drainMain()
        #expect(r.seen.gone == 0)
    }
}

@Suite struct SocketDirectoryTests {
    @Test func theRunsTemporaryDirectoryIsUsedWhenTheSocketPathFits() {
        #expect(socketDirectoryBase(temporary: "/tmp/bellhop-run.AbC123", prefix: "ds", socket: "d.sock") == "/tmp/bellhop-run.AbC123")
    }

    @Test func slashTmpIsUsedWhenTheSocketPathWouldNotFit() {
        let long = "/var/folders/" + String(repeating: "x", count: 90)
        #expect(socketDirectoryBase(temporary: long, prefix: "ds", socket: "d.sock") == "/tmp")
    }

    @Test func aPathOneByteUnderTheLimitFitsAndAtTheLimitDoesNot() {
        // "<base>/ds-XXXXXX/d.sock" is the base plus 17 bytes, and `sun_path` needs room for the NUL.
        let limit = 40
        let fits = String(repeating: "a", count: limit - 1 - 17)
        #expect(socketDirectoryBase(temporary: fits, prefix: "ds", socket: "d.sock", limit: limit) == fits)
        let tooLong = fits + "a"
        #expect(socketDirectoryBase(temporary: tooLong, prefix: "ds", socket: "d.sock", limit: limit) == "/tmp")
    }

    @Test func aFixtureDirectoryIsUnderTheRunsTemporaryDirectoryAndHoldsASocketPath() throws {
        let directory = try makeSocketDirectory(prefix: "sd", socket: "d.sock")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socketPath = directory + "/d.sock"
        #expect(socketPath.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        #expect(directory.hasPrefix(TestEnv.temporaryDirectory.path) || directory.hasPrefix("/tmp/"))
    }
}

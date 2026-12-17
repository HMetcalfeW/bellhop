import BellhopSupport
import Darwin
import Foundation

/// Listens on `decide.sock` for the request line `bellhop-hook await` sends, hands it to the
/// approval coordinator, and writes back one of exactly two lines (`{"d":"allow"}\n` or
/// `{"d":"deny"}\n`) before closing. "No answer" is a close with no bytes: every error, refusal,
/// timeout and `stop()` ends that way, so nothing here can ever allow anything.
///
/// The listening socket and every accepted one are close-on-exec and are never passed to another
/// process: the hook believes only a listener no other process holds, and a child holding an
/// accepted connection would withhold the EOF that makes a reply count.
final class DecisionServer {
    struct Failure: Error { let call: String; let code: Int32 }

    struct Limits {
        /// The most bytes in one request line, newline excluded.
        var lineCap = DecisionWire.requestLineCap
        /// The whole time a connection has to deliver its line.
        var readTimeout: TimeInterval = 2
        var maxConnections = 8
        /// The whole time a reply has to be written once `finish` is called with a decision.
        var writeTimeout: TimeInterval = 2
        /// The monotonic clock, in nanoseconds, that the write deadline is measured on. Replaceable so a
        /// test decides when the deadline passes.
        var now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
        /// Sleeps for the given milliseconds between retries after `ENOBUFS`. Replaceable so a test can
        /// record the pause without waiting for it.
        var pause: (Int32) -> Void = { _ = poll(nil, 0, $0) }
        /// `write(2)`; replaceable so tests can make it fail the way a full or exhausted socket does.
        var write: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
        /// Arms a connection's read deadline: `fire` runs on `queue` after the delay unless the returned
        /// closure was called first. Replaceable so a test decides when, and whether, it fires.
        var deadline: (TimeInterval, DispatchQueue, @escaping () -> Void) -> () -> Void = { delay, queue, fire in
            let item = DispatchWorkItem(block: fire)
            queue.asyncAfter(deadline: .now() + delay, execute: item)
            return item.cancel
        }
    }

    /// One waiting hook. The handler keeps it until the request ends, then calls `finish` once.
    final class Connection {
        /// Called on the main queue, once, if the peer closes or sends any further byte before
        /// `finish`. Set by the handler on the main queue.
        var onGone: (() -> Void)?

        private let lock = NSLock()
        private var fd: Int32
        private var source: DispatchSourceRead?
        private var cancelDeadline: (() -> Void)?
        private var buffer = Data()
        private var delivered = false
        private var finished = false
        private var closed = false
        private var released = false
        private let lineCap: Int
        private let writeTimeout: TimeInterval
        private let writeBytes: (Int32, UnsafeRawPointer, Int) -> Int
        private let now: () -> UInt64
        private let pause: (Int32) -> Void
        private let armDeadline: (TimeInterval, DispatchQueue, @escaping () -> Void) -> () -> Void
        private let deliver: (Data, Connection) -> Void
        private let onClosed: (Connection) -> Void

        fileprivate init(fd: Int32, limits: Limits, deliver: @escaping (Data, Connection) -> Void,
                         onClosed: @escaping (Connection) -> Void) {
            self.fd = fd
            lineCap = limits.lineCap
            writeTimeout = limits.writeTimeout
            writeBytes = limits.write
            now = limits.now
            pause = limits.pause
            armDeadline = limits.deadline
            self.deliver = deliver
            self.onClosed = onClosed
        }

        /// The descriptor while the connection is open, else -1. For tests of close-on-exec only.
        var descriptor: Int32 { lock.withLock { closed ? -1 : fd } }

        /// True once `close(2)` has been called on the descriptor. For tests only.
        var descriptorReleased: Bool { lock.withLock { released } }

        /// Writes the one reply line for `decision` and closes; `nil` closes with no bytes. Only the
        /// first call does anything. Safe from any thread and after the peer has gone.
        func finish(_ decision: ReplyDecision?) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            if !closed, let decision { writeLine(decision) }
            endLocked(notifyGone: false)
        }

        // MARK: Server side

        fileprivate func start(on queue: DispatchQueue, timeout: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            // A `stop()` between the admit and here closed the connection before any source
            // existed, so nothing else will ever close the descriptor. A read source on it would
            // also fire on EOF forever.
            guard !closed else {
                released = true
                close(fd)
                return
            }
            let fd = self.fd
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.readable() }
            src.setCancelHandler { [weak self] in
                close(fd)
                self?.markReleased()
            }
            source = src
            src.resume()
            cancelDeadline = armDeadline(timeout, queue) { [weak self] in self?.timedOut() }
        }

        /// Closes without writing and without telling the handler (a `stop()`).
        fileprivate func shutDown() {
            lock.lock()
            defer { lock.unlock() }
            finished = true
            endLocked(notifyGone: false)
        }

        /// Refused before it was started: nothing watches it, so the descriptor closes here.
        fileprivate func refuse() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }
            closed = true
            finished = true
            released = true
            close(fd)
        }

        private func markReleased() { lock.withLock { released = true } }

        private func timedOut() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed, !delivered else { return }
            endLocked(notifyGone: false)
        }

        private func readable() {
            lock.lock()
            defer { lock.unlock() }
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while !closed {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    endLocked(notifyGone: true)
                    return
                }
                // EOF, or any byte after the request line: the waiter is gone or misbehaving.
                if n == 0 || delivered {
                    endLocked(notifyGone: true)
                    return
                }
                buffer.append(contentsOf: chunk[0..<n])
                takeLine()
            }
        }

        /// The line ends at the first newline, which must be the last byte received so far.
        private func takeLine() {
            guard let newline = buffer.firstIndex(of: 0x0A) else {
                if buffer.count > lineCap { endLocked(notifyGone: false) }
                return
            }
            guard newline == buffer.count - 1, newline > 0, newline <= lineCap else {
                endLocked(notifyGone: false)
                return
            }
            let line = Data(buffer[0..<newline])
            buffer = Data()
            delivered = true
            cancelDeadline?()
            cancelDeadline = nil
            deliver(line, self)
        }

        /// Writes the whole line, or as much as the deadline allows. A full socket (`EAGAIN`) is
        /// waited on with `poll`, and an exhausted kernel buffer pool (`ENOBUFS`) is retried after a
        /// short pause: either would otherwise turn a verified answer into no answer. Giving up
        /// closes the connection, and a hook takes a line without its newline as no answer.
        private func writeLine(_ decision: ReplyDecision) {
            let bytes = Array((decision == .allow ? DecisionWire.allowLine : DecisionWire.denyLine).utf8)
            let deadline = now() + UInt64(min(max(writeTimeout, 0), 1e9) * 1_000_000_000)
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { writeBytes(fd, $0.baseAddress! + offset, bytes.count - offset) }
                if n > 0 {
                    offset += n
                    continue
                }
                let error = errno
                if n < 0 && error == EINTR { continue }
                guard n < 0, error == EAGAIN || error == EWOULDBLOCK || error == ENOBUFS else { return }
                let current = now()
                guard deadline > current else { return }
                let remaining = Int32(clamping: (deadline - current) / 1_000_000 + 1)
                if error == ENOBUFS {
                    // A socket stays writable while the kernel is out of buffers, so `poll` would
                    // return at once and spin; sleep instead.
                    pause(min(remaining, 10))
                    continue
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&pfd, 1, min(remaining, 50))
            }
        }

        /// The peer sees EOF at once through `shutdown`; the descriptor itself closes in the
        /// source's cancel handler, after any handler still running on the queue.
        private func endLocked(notifyGone: Bool) {
            guard !closed else { return }
            closed = true
            cancelDeadline?()
            cancelDeadline = nil
            shutdown(fd, SHUT_RDWR)
            source?.cancel()
            source = nil
            let notify = notifyGone && delivered && !finished
            finished = true
            onClosed(self)
            guard notify else { return }
            DispatchQueue.main.async { [self] in
                let gone = onGone
                onGone = nil
                gone?()
            }
        }
    }

    static var socketPath: String { Paths.support.appendingPathComponent(DecisionWire.socketName).path }

    private let path: String
    private let limits: Limits
    private let peerAllowed: (uid_t) -> Bool
    private let handler: (Data, Connection) -> Void
    /// Not private so a test can wait for the queue to drain.
    let queue = DispatchQueue(label: "bellhop.decide")
    private let queueKey = DispatchSpecificKey<Void>()
    private let lock = NSLock()
    private var listener: DispatchSourceRead?
    private var listenerClosed: DispatchSemaphore?
    private var listenFD: Int32 = -1
    private var generation = 0
    private var connections: [ObjectIdentifier: Connection] = [:]
    /// The socket file this server bound, to remove only that file at `stop()`.
    private var bound: (dev: dev_t, ino: ino_t)?

    /// Test seams. `afterBind` runs between `bind` and the check of what is at the path;
    /// `beforeStart` runs between a connection's admission and its sources starting.
    var afterBind: (() -> Void)?
    /// `listen`, replaceable so a test can fail it, and change what is at the path, at that point.
    var listenCall: (Int32, Int32) -> Int32 = { listen($0, $1) }
    var beforeStart: ((Connection) -> Void)?

    init(path: String, limits: Limits = Limits(), peerAllowed: @escaping (uid_t) -> Bool = { $0 == getuid() },
         handler: @escaping (Data, Connection) -> Void) {
        self.path = path
        self.limits = limits
        self.peerAllowed = peerAllowed
        self.handler = handler
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    /// The listening descriptor, or -1. For tests of close-on-exec only.
    var listenerDescriptor: Int32 { lock.withLock { listenFD } }

    var isListening: Bool { lock.withLock { listener != nil } }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard listener == nil else { return }

        guard let addr = UnixSocketAddress(path: path) else { throw Failure(call: "path", code: ENAMETOOLONG) }
        do {
            try SocketSecurity.secureDirectory(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        } catch let failure as SocketSecurity.Failure {
            throw Failure(call: failure.call, code: failure.code)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(call: "socket", code: errno) }
        // Before anything else: nothing may inherit the listener.
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Self.fail("fcntl", closing: fd) }

        unlink(path)
        guard addr.bind(fd) == 0 else { throw Self.fail("bind", closing: fd) }
        afterBind?()
        // `bind` makes the file with the process umask, which this code never changes (it is shared
        // with every other thread). Nothing can connect before `listen`, so the brief wider mode is
        // harmless; anything that is not the socket just bound (swapped in, not ours, still wide)
        // fails closed, is not unlinked here, and nothing listens through it.
        let identity: SocketSecurity.Identity
        do {
            identity = try SocketSecurity.narrowAndVerify(path)
        } catch let failure as SocketSecurity.Failure {
            close(fd)
            throw Failure(call: failure.call, code: failure.code)
        }
        guard listenCall(fd, 16) == 0 else { throw Self.fail("listen", closing: fd, unlinking: identity, at: path) }
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            throw Self.fail("fcntl", closing: fd, unlinking: identity, at: path)
        }
        bound = identity

        generation += 1
        let current = generation
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd: fd, generation: current) }
        let closedSignal = DispatchSemaphore(value: 0)
        source.setCancelHandler {
            close(fd)
            closedSignal.signal()
        }
        listener = source
        listenerClosed = closedSignal
        listenFD = fd
        source.resume()
    }

    /// Stops accepting, closes the listener, removes the socket file, and closes every open
    /// connection without writing.
    func stop() {
        lock.lock()
        let source = listener
        let closedSignal = listenerClosed
        let open = Array(connections.values)
        let identity = bound
        bound = nil
        listener = nil
        listenerClosed = nil
        listenFD = -1
        generation += 1
        lock.unlock()

        guard let source else { return }
        // Only the file this server bound: a restarted or other instance may own the name now.
        if let identity { SocketSecurity.unlinkIfSame(path, as: identity) }
        source.cancel()
        // The descriptor closes in the cancel handler; wait so a connect right after `stop()` fails.
        // On the queue itself (a `deinit` there) waiting would never end.
        if DispatchQueue.getSpecific(key: queueKey) == nil { _ = closedSignal?.wait(timeout: .now() + 1) }
        for connection in open { connection.shutDown() }
    }

    private static func fail(_ call: String, closing fd: Int32,
                             unlinking identity: SocketSecurity.Identity? = nil, at path: String = "") -> Failure {
        let code = errno
        close(fd)
        if let identity { SocketSecurity.unlinkIfSame(path, as: identity) }
        return Failure(call: call, code: code)
    }

    private func acceptAll(fd listenFD: Int32, generation: Int) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }
            admit(fd, generation: generation)
        }
    }

    private func admit(_ fd: Int32, generation: Int) {
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            close(fd)
            return
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, peerAllowed(uid) else {
            close(fd)
            return
        }
        let connection = Connection(
            fd: fd, limits: limits,
            deliver: { [handler] line, connection in
                DispatchQueue.main.async { handler(line, connection) }
            },
            onClosed: { [weak self] connection in self?.forget(connection) })
        lock.lock()
        guard generation == self.generation, listener != nil, connections.count < limits.maxConnections else {
            lock.unlock()
            connection.refuse()
            return
        }
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        beforeStart?(connection)
        connection.start(on: queue, timeout: limits.readTimeout)
    }

    private func forget(_ connection: Connection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = nil
        lock.unlock()
    }
}

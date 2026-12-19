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

    /// Per-connection caps, timeouts and test seams. `now`, `retryWrite`, `deadline`, and their
    /// returned cancel closures run while `Connection` holds its lock, so implementations must
    /// schedule callbacks asynchronously on the given queue and must not call back into
    /// `Connection`.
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
        /// Schedules a retry on `queue` after the given milliseconds when `write(2)` fails with
        /// `ENOBUFS`, returning a cancel closure. Replaceable so a test can record or drive retries
        /// without waiting for them.
        var retryWrite: (Int32, DispatchQueue, @escaping () -> Void) -> () -> Void = { ms, queue, fire in
            let item = DispatchWorkItem(block: fire)
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(ms)), execute: item)
            return item.cancel
        }
        /// `write(2)`; replaceable so tests can make it fail the way a full or exhausted socket does.
        var write: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
        /// Arms a connection's read or write deadline: `fire` runs on `queue` after the delay unless
        /// the returned closure was called first. Replaceable so a test decides when, and whether, it fires.
        var deadline: (TimeInterval, DispatchQueue, @escaping () -> Void) -> () -> Void = { delay, queue, fire in
            let item = DispatchWorkItem(block: fire)
            queue.asyncAfter(deadline: .now() + delay, execute: item)
            return item.cancel
        }
    }

    /// One waiting hook. The handler keeps it until the request ends, then calls `finish` once.
    final class Connection {
        /// Tracks the file descriptor and the sources or in-flight writes using it so `close(2)`
        /// runs once, only after the connection closes and every user has finished, even if
        /// `Connection` itself has already been deallocated.
        private final class DescriptorState {
            private let cond = NSCondition()
            private let fd: Int32
            private var activeUsers = 0
            private var closing = false
            private var closeClaimed = false
            private var released = false

            init(fd: Int32) { self.fd = fd }

            deinit {
                if !closeClaimed { close(fd) }
            }

            var isReleased: Bool {
                cond.lock()
                defer { cond.unlock() }
                return released
            }

            func retain() {
                cond.lock()
                activeUsers += 1
                cond.unlock()
            }

            func release() {
                let fdToClose = claimClose { activeUsers -= 1 }
                if let fdToClose { finishClose(fdToClose) }
            }

            func closeWhenIdle() {
                let fdToClose = claimClose { closing = true }
                if let fdToClose { finishClose(fdToClose) }
            }

            func waitUntilReleased() {
                cond.lock()
                defer { cond.unlock() }
                while !released { cond.wait() }
            }

            private func claimClose(_ mutate: () -> Void) -> Int32? {
                cond.lock()
                defer { cond.unlock() }
                mutate()
                guard closing, activeUsers == 0, !closeClaimed else { return nil }
                closeClaimed = true
                return fd
            }

            private func finishClose(_ fdToClose: Int32) {
                close(fdToClose)
                cond.lock()
                released = true
                cond.broadcast()
                cond.unlock()
            }
        }

        /// Called on the main queue, once, if the peer closes or sends any further byte before
        /// `finish`. Set by the handler on the main queue.
        var onGone: (() -> Void)?

        private let lock = NSLock()
        private let fd: Int32
        private let fdState: DescriptorState
        private let queue: DispatchQueue
        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var writeSourceGeneration: UInt64 = 0
        private var cancelReadDeadline: (() -> Void)?
        private var cancelWriteDeadline: (() -> Void)?
        private var cancelWriteRetry: (() -> Void)?
        private var writeRetryGeneration: UInt64 = 0
        private var buffer = Data()
        private var writeBuffer: [UInt8] = []
        private var writeOffset = 0
        private var writeDeadline: UInt64 = 0
        private var delivered = false
        private var finished = false
        private var closed = false
        private let lineCap: Int
        private let writeTimeout: TimeInterval
        private let writeBytes: (Int32, UnsafeRawPointer, Int) -> Int
        private let now: () -> UInt64
        private let scheduleWriteRetry: (Int32, DispatchQueue, @escaping () -> Void) -> () -> Void
        private let armDeadline: (TimeInterval, DispatchQueue, @escaping () -> Void) -> () -> Void
        private let deliver: (Data, Connection) -> Void
        private let onClosed: (Connection) -> Void

        fileprivate init(fd: Int32, queue: DispatchQueue, limits: Limits,
                         deliver: @escaping (Data, Connection) -> Void,
                         onClosed: @escaping (Connection) -> Void) {
            self.fd = fd
            fdState = DescriptorState(fd: fd)
            self.queue = queue
            lineCap = limits.lineCap
            writeTimeout = limits.writeTimeout
            writeBytes = limits.write
            now = limits.now
            scheduleWriteRetry = limits.retryWrite
            armDeadline = limits.deadline
            self.deliver = deliver
            self.onClosed = onClosed
        }

        /// The descriptor while the connection is open, else -1. For tests of close-on-exec only.
        var descriptor: Int32 { lock.withLock { closed ? -1 : fd } }

        /// True once `close(2)` has been called on the descriptor. For tests only.
        var descriptorReleased: Bool { fdState.isReleased }

        /// Blocks until `close(2)` has been called on the descriptor. For tests only.
        func waitUntilReleased() { fdState.waitUntilReleased() }

        /// Writes the one reply line for `decision` and closes; `nil` closes with no bytes. Only the
        /// first call does anything. Returns without blocking and drains on the server queue. Safe
        /// from any thread and after the peer has gone.
        func finish(_ decision: ReplyDecision?) {
            let shouldRun: Bool = lock.withLock {
                guard !finished else { return false }
                finished = true
                cancelReadDeadline?()
                cancelReadDeadline = nil
                readSource?.cancel()
                readSource = nil
                return !closed
            }
            guard shouldRun else { return }
            queue.async { [self] in
                if let decision {
                    beginWrite(decision)
                } else {
                    closeFromFinish()
                }
            }
        }

        // MARK: Server side

        fileprivate func start(timeout: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            // Skip arming a read source when `stop()` closed or `finish` ended the connection
            // between admission and start; `shutDown()` already closed the descriptor, and a read
            // source on a closed socket would fire on EOF forever.
            guard !closed, !finished else { return }
            let fdState = self.fdState
            fdState.retain()
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.readable() }
            src.setCancelHandler { fdState.release() }
            readSource = src
            src.resume()
            cancelReadDeadline = armDeadline(timeout, queue) { [weak self] in self?.timedOut() }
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
            fdState.closeWhenIdle()
        }

        private func timedOut() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed, !delivered, !finished else { return }
            endLocked(notifyGone: false)
        }

        private func readable() {
            lock.lock()
            defer { lock.unlock() }
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while !closed, !finished {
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
            cancelReadDeadline?()
            cancelReadDeadline = nil
            deliver(line, self)
        }

        private static func boundedTimeout(_ value: TimeInterval) -> TimeInterval {
            guard !value.isNaN, value > 0 else { return 0 }
            return min(value, 1e9)
        }

        private func closeFromFinish() {
            lock.lock()
            defer { lock.unlock() }
            endLocked(notifyGone: false)
        }

        private func beginWrite(_ decision: ReplyDecision) {
            let shouldDrain: Bool = lock.withLock {
                guard !closed else { return false }
                let line = decision == .allow ? DecisionWire.allowLine : DecisionWire.denyLine
                writeBuffer = Array(line.utf8)
                writeOffset = 0
                let timeout = Self.boundedTimeout(writeTimeout)
                if timeout > 0 {
                    let timeoutNs = UInt64(timeout * 1_000_000_000)
                    let (sum, overflow) = now().addingReportingOverflow(timeoutNs)
                    writeDeadline = overflow ? UInt64.max : sum
                } else {
                    writeDeadline = 0
                }
                return true
            }
            guard shouldDrain else { return }
            drainWrite()
        }

        private func writable(generation: UInt64) {
            let active = lock.withLock { !closed && writeSource != nil && writeSourceGeneration == generation }
            guard active else { return }
            drainWrite()
        }

        private func writeRetryFired(generation: UInt64) {
            let active: Bool = lock.withLock {
                guard !closed, writeRetryGeneration == generation else { return false }
                cancelWriteRetry = nil
                return true
            }
            guard active else { return }
            drainWrite()
        }

        private func writeTimedOut() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }
            endLocked(notifyGone: false)
        }

        /// Writes as much of the reply line as the non-blocking socket accepts without waiting. A
        /// full socket (`EAGAIN`) waits on a write dispatch source and an exhausted kernel buffer
        /// pool (`ENOBUFS`) retries after a scheduled delay, both bounded by `writeTimeout`. Giving
        /// up closes the connection, and a hook takes a line without its newline as no answer.
        private func drainWrite() {
            while true {
                let step: (bytes: [UInt8], offset: Int)? = lock.withLock {
                    guard !closed else { return nil }
                    guard writeOffset < writeBuffer.count else {
                        endLocked(notifyGone: false)
                        return nil
                    }
                    fdState.retain()
                    return (writeBuffer, writeOffset)
                }
                guard let step else { return }

                let n = step.bytes.withUnsafeBytes {
                    writeBytes(fd, $0.baseAddress! + step.offset, step.bytes.count - step.offset)
                }
                let error = n < 0 ? errno : 0
                fdState.release()

                enum Outcome { case more, done }
                let outcome: Outcome = lock.withLock {
                    guard !closed else { return .done }
                    if n > 0 {
                        writeOffset = min(writeOffset + n, writeBuffer.count)
                        if writeOffset >= writeBuffer.count {
                            endLocked(notifyGone: false)
                            return .done
                        }
                        return .more
                    }
                    if n < 0 && error == EINTR { return .more }
                    guard n < 0, error == EAGAIN || error == EWOULDBLOCK || error == ENOBUFS else {
                        endLocked(notifyGone: false)
                        return .done
                    }
                    let timeout = Self.boundedTimeout(writeTimeout)
                    guard timeout > 0 else {
                        endLocked(notifyGone: false)
                        return .done
                    }
                    let current = now()
                    guard writeDeadline > current else {
                        endLocked(notifyGone: false)
                        return .done
                    }
                    if cancelWriteDeadline == nil {
                        cancelWriteDeadline = armDeadline(timeout, queue) { [weak self] in self?.writeTimedOut() }
                    }
                    if error == ENOBUFS {
                        // A socket stays writable while the kernel is out of buffers, so a write
                        // source would fire immediately and spin; retry after a short delay instead.
                        cancelWriteSourceLocked()
                        let remaining = Int32(clamping: (writeDeadline - current) / 1_000_000 + 1)
                        scheduleRetryLocked(delayMs: min(remaining, 10))
                        return .done
                    }
                    cancelWriteRetryLocked()
                    armWriteSourceLocked()
                    return .done
                }
                if outcome == .done { return }
            }
        }

        private func armWriteSourceLocked() {
            guard writeSource == nil else { return }
            writeSourceGeneration &+= 1
            let expected = writeSourceGeneration
            let fdState = self.fdState
            fdState.retain()
            let src = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.writable(generation: expected) }
            src.setCancelHandler { fdState.release() }
            writeSource = src
            src.resume()
        }

        private func cancelWriteSourceLocked() {
            writeSourceGeneration &+= 1
            writeSource?.cancel()
            writeSource = nil
        }

        private func scheduleRetryLocked(delayMs: Int32) {
            writeRetryGeneration &+= 1
            let expected = writeRetryGeneration
            cancelWriteRetry?()
            cancelWriteRetry = scheduleWriteRetry(delayMs, queue) { [weak self] in
                self?.writeRetryFired(generation: expected)
            }
        }

        private func cancelWriteRetryLocked() {
            writeRetryGeneration &+= 1
            cancelWriteRetry?()
            cancelWriteRetry = nil
        }

        /// The peer sees EOF at once through `shutdown`; the descriptor itself closes once every
        /// active source and in-flight write has finished.
        private func endLocked(notifyGone: Bool) {
            guard !closed else { return }
            closed = true
            cancelReadDeadline?()
            cancelReadDeadline = nil
            cancelWriteDeadline?()
            cancelWriteDeadline = nil
            cancelWriteRetryLocked()
            readSource?.cancel()
            readSource = nil
            cancelWriteSourceLocked()
            let notify = notifyGone && delivered && !finished
            finished = true
            onClosed(self)
            shutdown(fd, SHUT_RDWR)
            fdState.closeWhenIdle()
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
            fd: fd, queue: queue, limits: limits,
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
        connection.start(timeout: limits.readTimeout)
    }

    private func forget(_ connection: Connection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = nil
        lock.unlock()
    }
}

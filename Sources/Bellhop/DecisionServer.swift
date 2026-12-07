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
        var lineCap = 128 * 1024
        /// The whole time a connection has to deliver its line.
        var readTimeout: TimeInterval = 2
        var maxConnections = 8
    }

    /// One waiting hook. The handler keeps it until the request ends, then calls `finish` once.
    final class Connection {
        /// Called on the main queue, once, if the peer closes or sends any further byte before
        /// `finish`. Set by the handler on the main queue.
        var onGone: (() -> Void)?

        private let lock = NSLock()
        private var fd: Int32
        private var source: DispatchSourceRead?
        private var timer: DispatchSourceTimer?
        private var buffer = Data()
        private var delivered = false
        private var finished = false
        private var closed = false
        private let lineCap: Int
        private let deliver: (Data, Connection) -> Void
        private let onClosed: (Connection) -> Void

        fileprivate init(fd: Int32, lineCap: Int, deliver: @escaping (Data, Connection) -> Void,
                         onClosed: @escaping (Connection) -> Void) {
            self.fd = fd
            self.lineCap = lineCap
            self.deliver = deliver
            self.onClosed = onClosed
        }

        /// The descriptor while the connection is open, else -1. For tests of close-on-exec only.
        var descriptor: Int32 { lock.withLock { closed ? -1 : fd } }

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
            let fd = self.fd
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.readable() }
            src.setCancelHandler { close(fd) }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in self?.timedOut() }
            source = src
            self.timer = timer
            src.resume()
            timer.resume()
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
            close(fd)
        }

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
            timer?.cancel()
            timer = nil
            deliver(line, self)
        }

        private func writeLine(_ decision: ReplyDecision) {
            let bytes = Array((decision == .allow ? DecisionServer.allowLine : DecisionServer.denyLine).utf8)
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
                if n < 0 && errno == EINTR { continue }
                // A full or broken socket gives up: a partial line is no line, so no answer.
                if n <= 0 { return }
                offset += n
            }
        }

        /// The peer sees EOF at once through `shutdown`; the descriptor itself closes in the
        /// source's cancel handler, after any handler still running on the queue.
        private func endLocked(notifyGone: Bool) {
            guard !closed else { return }
            closed = true
            timer?.cancel()
            timer = nil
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

    static let allowLine = "{\"d\":\"allow\"}\n"
    static let denyLine = "{\"d\":\"deny\"}\n"

    static var socketPath: String { Paths.support.appendingPathComponent("decide.sock").path }

    private let path: String
    private let limits: Limits
    private let peerAllowed: (uid_t) -> Bool
    private let handler: (Data, Connection) -> Void
    private let queue = DispatchQueue(label: "bellhop.decide")
    private let queueKey = DispatchSpecificKey<Void>()
    private let lock = NSLock()
    private var listener: DispatchSourceRead?
    private var listenerClosed: DispatchSemaphore?
    private var listenFD: Int32 = -1
    private var generation = 0
    private var connections: [ObjectIdentifier: Connection] = [:]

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

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw Failure(call: "path", code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(call: "socket", code: errno) }
        // Before anything else: nothing may inherit the listener.
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Self.fail("fcntl", closing: fd) }

        unlink(path)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard rc == 0 else { throw Self.fail("bind", closing: fd) }
        guard chmod(path, 0o600) == 0 else { throw Self.fail("chmod", closing: fd, unlinking: path) }
        guard listen(fd, 16) == 0 else { throw Self.fail("listen", closing: fd, unlinking: path) }
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            throw Self.fail("fcntl", closing: fd, unlinking: path)
        }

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
        listener = nil
        listenerClosed = nil
        listenFD = -1
        generation += 1
        lock.unlock()

        guard let source else { return }
        unlink(path)
        source.cancel()
        // The descriptor closes in the cancel handler; wait so a connect right after `stop()` fails.
        // On the queue itself (a `deinit` there) waiting would never end.
        if DispatchQueue.getSpecific(key: queueKey) == nil { _ = closedSignal?.wait(timeout: .now() + 1) }
        for connection in open { connection.shutDown() }
    }

    private static func fail(_ call: String, closing fd: Int32, unlinking path: String? = nil) -> Failure {
        let code = errno
        close(fd)
        if let path { unlink(path) }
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
            fd: fd, lineCap: limits.lineCap,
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
        connection.start(on: queue, timeout: limits.readTimeout)
    }

    private func forget(_ connection: Connection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = nil
        lock.unlock()
    }
}

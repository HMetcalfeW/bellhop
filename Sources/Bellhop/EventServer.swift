import BellhopSupport
import Darwin
import Foundation

/// Listens on a Unix socket for hook envelopes. One connection carries one JSON event.
///
/// All socket lifecycle, accept flow control, non-blocking client reads, read deadlines, and
/// teardown run on one serial I/O queue; JSON decoding runs one head frame at a time off that
/// queue and delivers decoded dictionaries asynchronously to the main queue in accept order.
final class EventServer {
    struct Failure: Error { let call: String; let code: Int32 }

    /// UserDefaults key selecting the emergency serial blocking read path.
    static let serialFallbackDefaultsKey = "eventServerSerialFallback"

    /// Byte bounds derived from `maxPayload` and `maxRawBytes`.
    struct BufferBudget: Equatable, Sendable {
        let effectiveMaxPayload: Int
        let headReserve: Int
        let effectiveMaxRawBytes: Int

        /// Maximum buffered bytes before non-head readers and new accepts pause, leaving
        /// `headReserve` bytes free so the head connection can always finish or trip the cap.
        var nonHeadAcceptCeiling: Int { effectiveMaxRawBytes - headReserve }
    }

    /// Snapshot of server flow-control state, captured on the I/O queue.
    struct StateSnapshot: Equatable, Sendable {
        let inFlight: Int
        let totalRawBytes: Int
        let acceptPaused: Bool
        let pausedReaderCount: Int
        let decodePending: Bool
        let usingSerialFallback: Bool
    }

    private enum ConnectionState {
        case reading
        case completed(Data)
        case decoding(byteCount: Int)
        case tombstoned
    }

    private final class ClientConnection {
        let seq: UInt64
        var fd: Int32
        var state: ConnectionState = .reading
        var buffer = Data()
        var readSource: DispatchSourceRead?
        var readClosed: DispatchSemaphore?
        var readPaused = true
        var cancelDeadline: (() -> Void)?

        init(seq: UInt64, fd: Int32) {
            self.seq = seq
            self.fd = fd
        }
    }

    private let path: String
    private let defaults: UserDefaults
    private let handler: ([String: Any]) -> Void
    private let ioQueue = DispatchQueue(label: "bellhop.event.io")
    private let ioQueueKey = DispatchSpecificKey<Void>()
    private let decodeQueue = DispatchQueue(label: "bellhop.event.decode")
    private let serialReadQueue = DispatchQueue(label: "bellhop.event.serial-read")

    private var fd: Int32 = -1
    private var boundIdentity: SocketSecurity.Identity?
    private var acceptSource: DispatchSourceRead?
    private var listenerClosed: DispatchSemaphore?
    private var acceptPaused = false
    private var running = false
    private var generation: UInt64 = 0
    private var useSerialFallback = false
    private var effectiveMaxConcurrentConnections = 16
    private var activeBudget = EventServer.bufferBudget(maxPayload: 8_000_000, maxRawBytes: 16_000_002)

    private var nextSeq: UInt64 = 0
    private var nextDeliverSeq: UInt64 = 0
    private var connections: [UInt64: ClientConnection] = [:]
    private var totalRawBytes = 0
    private var decodePending = false

    init(path: String, defaults: UserDefaults = .standard, handler: @escaping ([String: Any]) -> Void) {
        self.path = path
        self.defaults = defaults
        self.handler = handler
        ioQueue.setSpecific(key: ioQueueKey, value: ())
    }

    deinit { stop() }

    /// Test seam: runs between `bind` and the check of what is at the path.
    var afterBind: (() -> Void)?
    /// `listen`, replaceable so a test can fail it.
    var listenCall: (Int32, Int32) -> Int32 = { listen($0, $1) }
    /// The mode change, replaceable so a test can make the filesystem refuse it.
    var chmodCall: SocketSecurity.ChmodCall = SocketSecurity.chmodByName
    /// The effective uid of the process on the other end of an accepted connection, or nil when it cannot be read.
    var peerUID: (Int32) -> uid_t? = UnixSocketIO.peerEffectiveUID
    /// Test seam: runs after a connection from another user, or from an unidentifiable peer, is closed unread.
    var afterRejectingPeer: (() -> Void)?
    /// Test seam: runs on each accepted descriptor once it is close-on-exec, before the peer is checked.
    var afterAccept: ((Int32) -> Void)?
    /// The volume flags of the socket's directory, replaceable so a test can report an ignore-ownership volume.
    var filesystemFlags: SocketSecurity.FilesystemFlags = SocketSecurity.filesystemFlagsOf
    /// How long, in seconds, a connected client may take to finish sending before its read is aborted.
    /// Clamped between a microsecond and a day so no value can disable the timeout.
    var readTimeout: TimeInterval = 2
    /// The most bytes accepted from one connection; any excess drops the connection immediately.
    var maxPayload = 8_000_000
    /// Maximum concurrent undelivered connections buffered before pausing accept.
    var maxConcurrentConnections = 16
    /// Global raw-byte cap across live and buffered connections; clamped to at least `2 * (maxPayload + 1)`.
    var maxRawBytes = 16_000_002
    /// Schedules per-connection read deadlines. Replaceable so tests trigger timeouts deterministically.
    var deadline: UnixSocketIO.DeadlineScheduler = UnixSocketIO.defaultDeadline
    /// Decodes a completed payload into a hook envelope dictionary. Replaceable in tests to inspect backpressure.
    var decodePayload: (Data) -> [String: Any]? = EventServer.defaultDecode
    /// Shuts down an accepted peer descriptor before closing. Replaceable in tests to observe `shutdown` calls.
    var shutdownPeer: (Int32) -> Void = { _ = Darwin.shutdown($0, SHUT_RDWR) }
    /// Optional observer called on the I/O queue whenever flow-control state changes. For tests only.
    var onFlowControlChange: ((StateSnapshot) -> Void)?
    /// Where the one note about a socket left wider than owner-only goes. Never the environment.
    var log: (String) -> Void = { NSLog("Bellhop: %@", $0) }

    /// The listening descriptor, or -1 once closed or after a failed start. For tests only.
    var listenerDescriptor: Int32 { onIOQueueSync { fd } }

    /// Current flow-control snapshot. For tests only.
    var stateSnapshot: StateSnapshot { onIOQueueSync { snapshotLocked() } }

    /// Top-level `schema` is reserved for versioned protocols on other sockets; hook envelopes on
    /// `bellhop.sock` carry no `schema` key.
    static func acceptsHookEnvelope(_ envelope: [String: Any]) -> Bool {
        envelope["schema"] == nil
    }

    static func defaultDecode(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Computes overflow-safe byte budgets, clamping `maxPayload` to at least 1 byte and
    /// `maxRawBytes` to at least `2 * (effectiveMaxPayload + 1)` so `nonHeadAcceptCeiling` never underflows.
    static func bufferBudget(maxPayload: Int, maxRawBytes: Int) -> BufferBudget {
        let cappedPayload = min(max(1, maxPayload), Int.max / 4)
        let headReserve = cappedPayload + 1
        let effectiveRaw = max(maxRawBytes, 2 * headReserve)
        return BufferBudget(
            effectiveMaxPayload: cappedPayload,
            headReserve: headReserve,
            effectiveMaxRawBytes: effectiveRaw
        )
    }

    /// Clamps a timeout in seconds to `[1 µs, 86_400 s]`; `NaN` clamps to `1 µs`.
    static func clampedTimeout(_ seconds: TimeInterval) -> TimeInterval {
        let shortest: TimeInterval = 0.000_001
        let longest: TimeInterval = 86_400
        return seconds.isNaN ? shortest : min(max(seconds, shortest), longest)
    }

    /// `readTimeout` as the kernel's receive timeout. A zero `timeval` means no timeout at all and an invalid one is
    /// ignored, so the value is clamped to between a microsecond and a day (NaN counts as the shortest): a bad
    /// value can only make the timeout short, never remove it. `tv_usec` is always in 0..<1_000_000.
    static func receiveTimeout(_ seconds: TimeInterval) -> timeval {
        let bounded = clampedTimeout(seconds)
        let whole = bounded.rounded(.down)
        var micros = Int32(((bounded - whole) * 1_000_000).rounded())
        var secs = Int(whole)
        if micros >= 1_000_000 {
            secs += 1
            micros = 0
        }
        return timeval(tv_sec: secs, tv_usec: micros)
    }

    func start() throws {
        try onIOQueueSync {
            guard acceptSource == nil else { return }
            // A retry after a failed attempt must not leak a descriptor, so every failure closes its own.
            if fd >= 0 {
                close(fd)
                fd = -1
            }
            unlink(path)
            let listener = socket(AF_UNIX, SOCK_STREAM, 0)
            guard listener >= 0 else { throw Failure(call: "socket", code: errno) }
            fd = listener
            // Before anything else: nothing may inherit the listener.
            guard UnixSocketIO.setCloseOnExec(listener) else { throw closeListenerLocked("fcntl", errno) }

            guard let addr = UnixSocketAddress(path: path) else { throw closeListenerLocked("path", ENAMETOOLONG) }
            guard addr.bind(listener) == 0 else { throw closeListenerLocked("bind", errno) }
            afterBind?()
            // Narrowed by name without following a link, and checked, before anything listens: a socket
            // that is not the one just bound, or is still wider than owner-only, is never listened on.
            // The one exception: this socket carries every hook event, so a filesystem that cannot change
            // the mode is accepted when the owner-only directory around the socket keeps others out.
            // Every connection is still checked for the owner's uid when it is accepted.
            let identity: SocketSecurity.Identity
            do {
                let narrowed = try SocketSecurity.narrowAndVerifyRelyingOnDirectory(
                    path, chmod: chmodCall, filesystemFlags: filesystemFlags)
                identity = narrowed.identity
                if let note = narrowed.note { log("event socket: \(note)") }
            } catch let failure as SocketSecurity.Failure {
                throw closeListenerLocked(failure.call, failure.code)
            }
            guard listenCall(listener, 64) == 0 else {
                let code = errno
                SocketSecurity.unlinkIfSame(path, as: identity)
                throw closeListenerLocked("listen", code)
            }
            guard UnixSocketIO.setNonBlocking(listener, enabled: true) else {
                let code = errno
                SocketSecurity.unlinkIfSame(path, as: identity)
                throw closeListenerLocked("fcntl", code)
            }

            boundIdentity = identity
            useSerialFallback = defaults.bool(forKey: Self.serialFallbackDefaultsKey)
            effectiveMaxConcurrentConnections = max(1, maxConcurrentConnections)
            activeBudget = Self.bufferBudget(maxPayload: maxPayload, maxRawBytes: maxRawBytes)
            acceptPaused = false
            running = true
            generation &+= 1
            let currentGen = generation

            let closedSignal = DispatchSemaphore(value: 0)
            let src = DispatchSource.makeReadSource(fileDescriptor: listener, queue: ioQueue)
            src.setEventHandler { [weak self] in self?.acceptAll(listenFD: listener, gen: currentGen) }
            src.setCancelHandler {
                close(listener)
                closedSignal.signal()
            }
            acceptSource = src
            listenerClosed = closedSignal
            src.resume()
        }
    }

    /// Stops accepting, cancels active reads and deadlines, unlinks only the socket this server
    /// bound, and closes every descriptor. Idempotent and safe from `@MainActor` or the I/O queue.
    func stop() {
        let waitList: [DispatchSemaphore] = onIOQueueSync {
            let wasActive = running || acceptSource != nil || fd >= 0 || !connections.isEmpty
            running = false
            generation &+= 1

            if let identity = boundIdentity {
                boundIdentity = nil
                SocketSecurity.unlinkIfSame(path, as: identity)
            }

            var semaphores: [DispatchSemaphore] = []
            if let src = acceptSource {
                acceptSource = nil
                // A suspended DispatchSource traps libdispatch if released or cancelled without resuming first.
                if acceptPaused {
                    acceptPaused = false
                    src.resume()
                }
                src.cancel()
                if let sem = listenerClosed {
                    semaphores.append(sem)
                }
                listenerClosed = nil
                fd = -1
            } else if fd >= 0 {
                close(fd)
                fd = -1
            }

            for conn in connections.values {
                if let sem = cancelReadSourceLocked(of: conn, shutdownPeer: true) {
                    semaphores.append(sem)
                }
                conn.buffer = Data()
            }
            connections.removeAll()
            totalRawBytes = 0
            decodePending = false
            nextDeliverSeq = nextSeq

            if wasActive {
                notifyFlowControlLocked()
            }
            return semaphores
        }

        // Wait for cancel handlers to close descriptors when called off the I/O queue; on the I/O
        // queue itself waiting would deadlock, and the cancel handlers run right after the caller returns.
        if DispatchQueue.getSpecific(key: ioQueueKey) == nil {
            for sem in waitList {
                sem.wait()
            }
        }
    }

    // MARK: - Serial I/O queue state machine

    private func onIOQueueSync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: ioQueueKey) != nil {
            return try body()
        }
        return try ioQueue.sync(execute: body)
    }

    private func isGenerationActive(_ gen: UInt64) -> Bool {
        onIOQueueSync { running && generation == gen }
    }

    private func closeListenerLocked(_ call: String, _ code: Int32) -> Failure {
        close(fd)
        fd = -1
        return Failure(call: call, code: code)
    }

    private var headRawBytesLocked: Int {
        guard let head = connections[nextDeliverSeq] else { return 0 }
        switch head.state {
        case .reading: return head.buffer.count
        case .completed(let data): return data.count
        case .decoding(let byteCount): return byteCount
        case .tombstoned: return 0
        }
    }

    private func shouldPauseAcceptLocked() -> Bool {
        if connections.count >= effectiveMaxConcurrentConnections { return true }
        if totalRawBytes >= activeBudget.nonHeadAcceptCeiling { return true }
        if headRawBytesLocked >= activeBudget.effectiveMaxPayload { return true }
        if decodePending { return true }
        return false
    }

    private func shouldPauseNonHeadReadsLocked() -> Bool {
        totalRawBytes >= activeBudget.nonHeadAcceptCeiling
    }

    private func snapshotLocked() -> StateSnapshot {
        var pausedReaders = 0
        for conn in connections.values {
            if case .reading = conn.state, conn.readPaused {
                pausedReaders += 1
            }
        }
        return StateSnapshot(
            inFlight: connections.count,
            totalRawBytes: totalRawBytes,
            acceptPaused: acceptPaused,
            pausedReaderCount: pausedReaders,
            decodePending: decodePending,
            usingSerialFallback: useSerialFallback
        )
    }

    private func notifyFlowControlLocked() {
        guard let observer = onFlowControlChange else { return }
        observer(snapshotLocked())
    }

    /// Symmetrically updates head reader, non-head readers, and accept source after any byte,
    /// connection, or decode state transition. The head reader is always allowed to make progress
    /// using `headReserve` so head-of-line deadlock cannot occur.
    private func reevaluateFlowControlLocked() {
        guard running, !useSerialFallback else { return }

        if let head = connections[nextDeliverSeq], case .reading = head.state, head.readPaused,
           let src = head.readSource {
            head.readPaused = false
            src.resume()
        }

        let pauseNonHead = shouldPauseNonHeadReadsLocked()
        for (seq, conn) in connections where seq != nextDeliverSeq {
            guard case .reading = conn.state, let src = conn.readSource else { continue }
            if pauseNonHead && !conn.readPaused {
                conn.readPaused = true
                src.suspend()
            } else if !pauseNonHead && conn.readPaused {
                conn.readPaused = false
                src.resume()
            }
        }

        if let src = acceptSource {
            let pauseAccept = shouldPauseAcceptLocked()
            if pauseAccept && !acceptPaused {
                acceptPaused = true
                src.suspend()
            } else if !pauseAccept && acceptPaused {
                acceptPaused = false
                src.resume()
            }
        }

        notifyFlowControlLocked()
    }

    private func acceptAll(listenFD: Int32, gen: UInt64) {
        guard running, generation == gen else { return }
        while running && generation == gen {
            if !useSerialFallback, shouldPauseAcceptLocked() {
                if !acceptPaused, let src = acceptSource {
                    acceptPaused = true
                    src.suspend()
                    notifyFlowControlLocked()
                }
                return
            }
            let c = accept(listenFD, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                return
            }
            admitLocked(c, gen: gen)
        }
    }

    private func admitLocked(_ c: Int32, gen: UInt64) {
        // A child must not inherit the connection: holding it, the child would keep the peer open after the server closes it.
        guard UnixSocketIO.setCloseOnExec(c) else {
            close(c)
            return
        }
        afterAccept?(c)
        guard running, generation == gen else {
            close(c)
            return
        }
        // Whatever the filesystem says about the socket, only this user's processes are read. Unreadable fails closed.
        guard peerUID(c) == getuid() else {
            close(c)
            afterRejectingPeer?()
            return
        }

        if useSerialFallback {
            admitSerialFallbackLocked(c, gen: gen)
            return
        }

        guard UnixSocketIO.setNonBlocking(c, enabled: true) else {
            close(c)
            return
        }
        _ = UnixSocketIO.setNoSigPipe(c)

        let seq = nextSeq
        nextSeq += 1
        let conn = ClientConnection(seq: seq, fd: c)
        let closedSignal = DispatchSemaphore(value: 0)
        let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: ioQueue)
        src.setEventHandler { [weak self] in self?.handleReadable(seq: seq, gen: gen) }
        src.setCancelHandler {
            close(c)
            closedSignal.signal()
        }
        conn.readSource = src
        conn.readClosed = closedSignal
        conn.readPaused = true

        let timeout = Self.clampedTimeout(readTimeout)
        conn.cancelDeadline = deadline(timeout, ioQueue) { [weak self] in
            self?.handleReadTimeout(seq: seq, gen: gen)
        }

        connections[seq] = conn
        reevaluateFlowControlLocked()
    }

    private func admitSerialFallbackLocked(_ c: Int32, gen: UInt64) {
        _ = UnixSocketIO.setNonBlocking(c, enabled: false)
        var tv = Self.receiveTimeout(readTimeout)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = UnixSocketIO.setNoSigPipe(c)

        let cap = activeBudget.effectiveMaxPayload
        let deliver = handler
        let decode = decodePayload
        serialReadQueue.async { [weak self] in
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            var oversized = false
            while true {
                let remaining = (cap + 1) - data.count
                if remaining <= 0 {
                    oversized = true
                    break
                }
                let n = read(c, &buf, min(buf.count, remaining))
                if n < 0 {
                    if errno == EINTR { continue }
                    close(c)
                    return
                }
                if n == 0 { break }
                data.append(buf, count: n)
                if data.count > cap {
                    oversized = true
                    break
                }
            }
            close(c)
            guard !oversized, !data.isEmpty else { return }
            guard let self, self.isGenerationActive(gen) else { return }
            guard let obj = decode(data) else { return }
            DispatchQueue.main.async { deliver(obj) }
        }
    }

    private func handleReadable(seq: UInt64, gen: UInt64) {
        guard running, generation == gen, let conn = connections[seq], case .reading = conn.state else { return }
        let isHead = (seq == nextDeliverSeq)
        let perConnAllowed = (activeBudget.effectiveMaxPayload + 1) - conn.buffer.count
        let budget: Int
        if isHead {
            budget = perConnAllowed
        } else {
            let globalAllowed = activeBudget.nonHeadAcceptCeiling - totalRawBytes
            guard globalAllowed > 0 else {
                reevaluateFlowControlLocked()
                return
            }
            budget = min(perConnAllowed, globalAllowed)
        }

        let result = UnixSocketIO.readAvailableNonBlocking(conn.fd, maxBytes: budget, into: &conn.buffer)
        let bytesRead: Int
        switch result {
        case .wouldBlock(let n), .budgetExhausted(let n), .eof(let n), .error(_, let n):
            bytesRead = n
        }
        totalRawBytes += bytesRead

        if conn.buffer.count > activeBudget.effectiveMaxPayload {
            tombstoneConnectionLocked(seq)
            return
        }

        switch result {
        case .eof:
            if conn.buffer.isEmpty {
                tombstoneConnectionLocked(seq)
            } else {
                completeConnectionLocked(seq)
            }
        case .error:
            tombstoneConnectionLocked(seq)
        case .wouldBlock, .budgetExhausted:
            reevaluateFlowControlLocked()
        }
    }

    private func handleReadTimeout(seq: UInt64, gen: UInt64) {
        guard running, generation == gen else { return }
        tombstoneConnectionLocked(seq)
    }

    @discardableResult
    private func cancelReadSourceLocked(of conn: ClientConnection, shutdownPeer: Bool) -> DispatchSemaphore? {
        conn.cancelDeadline?()
        conn.cancelDeadline = nil
        guard let src = conn.readSource else { return nil }
        conn.readSource = nil
        let sem = conn.readClosed
        conn.readClosed = nil
        let peerFD = conn.fd
        conn.fd = -1
        if shutdownPeer, peerFD >= 0 {
            self.shutdownPeer(peerFD)
        }
        if conn.readPaused {
            conn.readPaused = false
            src.resume()
        }
        src.cancel()
        return sem
    }

    private func tombstoneConnectionLocked(_ seq: UInt64) {
        guard let conn = connections[seq], case .reading = conn.state else { return }
        cancelReadSourceLocked(of: conn, shutdownPeer: true)
        let freed = conn.buffer.count
        conn.buffer = Data()
        totalRawBytes = max(0, totalRawBytes - freed)
        conn.state = .tombstoned
        drainHeadLocked()
        reevaluateFlowControlLocked()
    }

    private func completeConnectionLocked(_ seq: UInt64) {
        guard let conn = connections[seq], case .reading = conn.state else { return }
        cancelReadSourceLocked(of: conn, shutdownPeer: false)
        let data = conn.buffer
        conn.buffer = Data()
        conn.state = .completed(data)
        drainHeadLocked()
        reevaluateFlowControlLocked()
    }

    private func drainHeadLocked() {
        guard running, !decodePending else { return }
        while let head = connections[nextDeliverSeq] {
            switch head.state {
            case .tombstoned:
                connections.removeValue(forKey: nextDeliverSeq)
                nextDeliverSeq += 1
            case .completed(let data):
                let seq = nextDeliverSeq
                let byteCount = data.count
                head.state = .decoding(byteCount: byteCount)
                decodePending = true
                let gen = generation
                let decode = decodePayload
                decodeQueue.async { [weak self] in
                    let decoded = decode(data)
                    self?.ioQueue.async { [weak self] in
                        guard let self, self.generation == gen, self.running else { return }
                        self.finishHeadDecodeLocked(seq: seq, byteCount: byteCount, decoded: decoded)
                    }
                }
                return
            case .reading, .decoding:
                return
            }
        }
    }

    private func finishHeadDecodeLocked(seq: UInt64, byteCount: Int, decoded: [String: Any]?) {
        connections.removeValue(forKey: seq)
        totalRawBytes = max(0, totalRawBytes - byteCount)
        decodePending = false
        nextDeliverSeq = seq + 1
        if let obj = decoded {
            let deliver = handler
            DispatchQueue.main.async { deliver(obj) }
        }
        drainHeadLocked()
        reevaluateFlowControlLocked()
    }
}

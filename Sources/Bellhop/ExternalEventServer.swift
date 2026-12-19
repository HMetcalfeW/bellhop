import BellhopSupport
import Darwin
import Foundation

/// Dedicated Unix-domain socket server for `external.sock` (`bellhop.external.v1`).
///
/// Accepts 1 EOF-delimited UTF-8 JSON request per connection (`<= 16 KiB`, `1 s` read deadline),
/// enforces strict socket security (`0700` owner-only directory, strict `0600` socket, same-UID
/// peer), caps concurrency (`8` clients) and ingress rate (`20/s`, burst `20`) before JSON
/// parsing, bounds queued parse/apply jobs (`16`), and writes compact `\n`-terminated ACKs
/// non-blockingly with a `1 s` write deadline.
final class ExternalEventServer {
    /// Bind or setup failure. Never carries filesystem paths or raw error descriptions.
    struct Failure: Error, Equatable, Sendable {
        let call: String
        let code: Int32
    }

    /// Flow-control snapshot captured on the serial I/O queue.
    struct StateSnapshot: Equatable, Sendable {
        let inFlight: Int
        let acceptPaused: Bool
        let queuedParseJobs: Int
        let running: Bool
    }

    static let defaultMaxConcurrentConnections = 8
    static let defaultMaxQueuedParseJobs = 16
    static let defaultReadTimeout: TimeInterval = 1
    static let defaultWriteTimeout: TimeInterval = 1
    static let defaultRateLimitPerSecond: Double = 20
    static let defaultRateLimitBurst: Double = 20

    private enum ConnectionPhase {
        case reading
        case parsing
        case writing
        case closing
    }

    private enum WriteStepResult {
        case finished
        case wouldBlock
        case failed
    }

    private final class ClientConnection {
        let id: UInt64
        let rawFD: Int32
        var fdOpen = true
        var phase: ConnectionPhase = .reading
        var frameBuffer = ExternalWireFrameBuffer()
        var readSource: DispatchSourceRead?
        var readSourceSuspended = false
        var cancelReadDeadline: (() -> Void)?
        var pendingReply = Data()
        var replyOffset = 0
        var writeSource: DispatchSourceWrite?
        var writeSourceSuspended = false
        var cancelWriteDeadline: (() -> Void)?
        var liveSources = 0
        var closeRequested = false

        init(id: UInt64, fd: Int32) {
            self.id = id
            self.rawFD = fd
        }
    }

    private let path: String
    private let store: ExternalNoticeStore
    private let ioQueue = DispatchQueue(label: "bellhop.external.io")
    private let ioQueueKey = DispatchSpecificKey<Void>()
    private let parseQueue = DispatchQueue(label: "bellhop.external.parse")
    private let sourcesGroup = DispatchGroup()

    private var fd: Int32 = -1
    private var boundIdentity: SocketSecurity.Identity?
    private var acceptSource: DispatchSourceRead?
    private var acceptPaused = false
    private var running = false
    private var serverGeneration: UInt64 = 0
    private var activeStoreGeneration: UInt64?

    private var nextConnectionID: UInt64 = 0
    private var connections: [UInt64: ClientConnection] = [:]
    private var queuedParseJobs = 0

    private var effectiveMaxConcurrentConnections = ExternalEventServer.defaultMaxConcurrentConnections
    private var effectiveMaxQueuedParseJobs = ExternalEventServer.defaultMaxQueuedParseJobs
    private var effectiveRateLimitPerSecond = ExternalEventServer.defaultRateLimitPerSecond
    private var effectiveRateLimitBurst = ExternalEventServer.defaultRateLimitBurst
    private var tokenBucketTokens: Double = ExternalEventServer.defaultRateLimitBurst
    private var tokenBucketLastRefill: TimeInterval = 0

    init(path: String, store: ExternalNoticeStore) {
        self.path = path
        self.store = store
        ioQueue.setSpecific(key: ioQueueKey, value: ())
    }

    deinit { stop() }

    // MARK: - Configurable limits and test seams

    /// Directory hardening step, replaceable in tests to simulate a directory that cannot be narrowed.
    var secureDirectoryCall: (String) throws -> Void = SocketSecurity.secureDirectory
    /// Volume flags check used by `SocketSecurity.isOwnerOnlyDirectory`.
    var filesystemFlags: SocketSecurity.FilesystemFlags = SocketSecurity.filesystemFlagsOf
    /// Runs between `bind` and `narrowAndVerify`.
    var afterBind: (() -> Void)?
    /// Socket mode narrowing call, replaceable in tests.
    var chmodCall: SocketSecurity.ChmodCall = SocketSecurity.chmodByName
    /// `listen(2)`, replaceable so tests can fail it.
    var listenCall: (Int32, Int32) -> Int32 = { listen($0, $1) }
    /// Peer UID lookup, replaceable in tests.
    var peerUID: (Int32) -> uid_t? = UnixSocketIO.peerEffectiveUID
    /// Runs on each accepted descriptor once `FD_CLOEXEC` and `SO_NOSIGPIPE` are set, before peer check.
    var afterAccept: ((Int32) -> Void)?
    /// Runs after a peer from another UID or unreadable peer credentials is closed unread.
    var afterRejectingPeer: (() -> Void)?
    /// Maximum concurrent in-flight connections before suspending accept.
    var maxConcurrentConnections = ExternalEventServer.defaultMaxConcurrentConnections
    /// Maximum queued parse/apply jobs before rejecting with `rate_limited`.
    var maxQueuedParseJobs = ExternalEventServer.defaultMaxQueuedParseJobs
    /// Per-connection EOF read deadline in seconds.
    var readTimeout: TimeInterval = ExternalEventServer.defaultReadTimeout
    /// Per-connection ACK write deadline in seconds.
    var writeTimeout: TimeInterval = ExternalEventServer.defaultWriteTimeout
    /// Ingress token-bucket refill rate (frames per second) checked before JSON parse.
    var rateLimitPerSecond: Double = ExternalEventServer.defaultRateLimitPerSecond
    /// Ingress token-bucket burst capacity checked before JSON parse.
    var rateLimitBurst: Double = ExternalEventServer.defaultRateLimitBurst
    /// Monotonic clock in seconds for the ingress token bucket.
    var nowMonotonic: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Schedules per-connection read deadlines.
    var readDeadline: UnixSocketIO.DeadlineScheduler = UnixSocketIO.defaultDeadline
    /// Schedules per-connection ACK write deadlines.
    var writeDeadline: UnixSocketIO.DeadlineScheduler = UnixSocketIO.defaultDeadline
    /// `write(2)`, replaceable in tests to exercise `EINTR`, partial writes, and `EAGAIN`.
    var writeCall: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
    /// `shutdown(2)` called before closing an open peer descriptor.
    var shutdownPeer: (Int32) -> Void = { _ = Darwin.shutdown($0, SHUT_RDWR) }
    /// Test hook invoked on `parseQueue` right before decoding a frame.
    var onBeforeParse: (() -> Void)?
    /// Test observer invoked on `ioQueue` whenever flow-control state changes.
    var onFlowControlChange: ((StateSnapshot) -> Void)?

    /// The listening descriptor, or `-1` when stopped or after a failed start.
    var listenerDescriptor: Int32 { onIOQueueSync { fd } }

    /// Current flow-control state snapshot, read on the serial I/O queue.
    var stateSnapshot: StateSnapshot { onIOQueueSync { snapshotLocked() } }

    // MARK: - Lifecycle

    /// Secures the parent directory (`0700` owner-only, no ACLs), binds and strictly narrows
    /// `external.sock` (`0600`), activates `store`, and begins accepting connections. Idempotent.
    func start() throws {
        try onIOQueueSync {
            guard acceptSource == nil else { return }
            if fd >= 0 {
                close(fd)
                fd = -1
            }

            do {
                guard let addr = UnixSocketAddress(path: path) else {
                    throw Failure(call: "path", code: ENAMETOOLONG)
                }

                let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
                do {
                    try secureDirectoryCall(directory)
                } catch let failure as SocketSecurity.Failure {
                    throw Failure(call: failure.call, code: failure.code)
                }
                guard SocketSecurity.isOwnerOnlyDirectory(directory, filesystemFlags: filesystemFlags) else {
                    throw Failure(call: "directory", code: EACCES)
                }

                let listener = socket(AF_UNIX, SOCK_STREAM, 0)
                guard listener >= 0 else { throw Failure(call: "socket", code: errno) }
                fd = listener

                guard UnixSocketIO.setCloseOnExec(listener) else {
                    throw closeListenerLocked("fcntl", errno)
                }
                guard UnixSocketIO.setNoSigPipe(listener) else {
                    throw closeListenerLocked("setsockopt", errno)
                }

                unlink(path)
                guard addr.bind(listener) == 0 else {
                    throw closeListenerLocked("bind", errno)
                }
                afterBind?()

                // Strict 0600 only: never fall back to directory permissions for external.sock.
                let identity: SocketSecurity.Identity
                do {
                    identity = try SocketSecurity.narrowAndVerify(path, chmod: chmodCall)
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
                effectiveMaxConcurrentConnections = max(1, maxConcurrentConnections)
                effectiveMaxQueuedParseJobs = max(1, maxQueuedParseJobs)
                effectiveRateLimitPerSecond = max(0, rateLimitPerSecond)
                effectiveRateLimitBurst = max(1, rateLimitBurst)
                tokenBucketTokens = effectiveRateLimitBurst
                tokenBucketLastRefill = nowMonotonic()
                queuedParseJobs = 0
                acceptPaused = false
                running = true
                serverGeneration &+= 1
                let currentGen = serverGeneration

                // Activate the store before resuming accept so every connection sees an active generation.
                activeStoreGeneration = store.activate()

                let group = sourcesGroup
                group.enter()
                let src = DispatchSource.makeReadSource(fileDescriptor: listener, queue: ioQueue)
                src.setEventHandler { [weak self] in
                    self?.acceptAllLocked(listenFD: listener, gen: currentGen)
                }
                src.setCancelHandler {
                    close(listener)
                    group.leave()
                }
                acceptSource = src
                src.resume()
                notifyFlowControlLocked()
            } catch {
                activeStoreGeneration = nil
                _ = store.deactivate()
                throw error
            }
        }
    }

    /// Deactivates `store` (clearing all external notices), stops accepting, cancels active
    /// read/write sources and deadlines, unlinks only the socket this server bound, and closes
    /// every descriptor. Idempotent and safe from any queue.
    func stop() {
        onIOQueueSync {
            let wasActive = running || acceptSource != nil || fd >= 0 || !connections.isEmpty || activeStoreGeneration != nil
            running = false
            serverGeneration &+= 1
            queuedParseJobs = 0

            if activeStoreGeneration != nil {
                activeStoreGeneration = nil
                _ = store.deactivate()
            }

            if let identity = boundIdentity {
                boundIdentity = nil
                SocketSecurity.unlinkIfSame(path, as: identity)
            }

            if let src = acceptSource {
                acceptSource = nil
                if acceptPaused {
                    acceptPaused = false
                    src.resume()
                }
                src.cancel()
                fd = -1
            } else if fd >= 0 {
                close(fd)
                fd = -1
            }

            for conn in Array(connections.values) {
                closeConnectionLocked(conn, shutdownPeer: true)
            }
            connections.removeAll()

            if wasActive {
                notifyFlowControlLocked()
            }
        }

        if DispatchQueue.getSpecific(key: ioQueueKey) == nil {
            sourcesGroup.wait()
        }
    }

    // MARK: - Serial I/O queue state machine

    private func onIOQueueSync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: ioQueueKey) != nil {
            return try body()
        }
        return try ioQueue.sync(execute: body)
    }

    private func closeListenerLocked(_ call: String, _ code: Int32) -> Failure {
        close(fd)
        fd = -1
        return Failure(call: call, code: code)
    }

    private func snapshotLocked() -> StateSnapshot {
        StateSnapshot(
            inFlight: connections.count,
            acceptPaused: acceptPaused,
            queuedParseJobs: queuedParseJobs,
            running: running
        )
    }

    private func notifyFlowControlLocked() {
        onFlowControlChange?(snapshotLocked())
    }

    private func pauseAcceptLocked(_ src: DispatchSourceRead) {
        acceptPaused = true
        src.suspend()
    }

    private func reevaluateAcceptLocked() {
        guard running, let src = acceptSource else {
            notifyFlowControlLocked()
            return
        }
        let shouldPause = connections.count >= effectiveMaxConcurrentConnections
        if shouldPause && !acceptPaused {
            pauseAcceptLocked(src)
        } else if !shouldPause && acceptPaused {
            acceptPaused = false
            src.resume()
        }
        notifyFlowControlLocked()
    }

    private func acceptAllLocked(listenFD: Int32, gen: UInt64) {
        guard running, serverGeneration == gen else { return }
        while running && serverGeneration == gen {
            if connections.count >= effectiveMaxConcurrentConnections {
                if !acceptPaused, let src = acceptSource {
                    pauseAcceptLocked(src)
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
        guard UnixSocketIO.setCloseOnExec(c), UnixSocketIO.setNoSigPipe(c) else {
            close(c)
            return
        }
        afterAccept?(c)
        guard running, serverGeneration == gen else {
            close(c)
            return
        }
        guard peerUID(c) == getuid() else {
            close(c)
            afterRejectingPeer?()
            return
        }
        guard UnixSocketIO.setNonBlocking(c, enabled: true) else {
            close(c)
            return
        }

        nextConnectionID &+= 1
        let connID = nextConnectionID
        let conn = ClientConnection(id: connID, fd: c)
        let group = sourcesGroup
        group.enter()
        conn.liveSources += 1

        let rs = DispatchSource.makeReadSource(fileDescriptor: c, queue: ioQueue)
        rs.setEventHandler { [weak self] in
            self?.handleReadableLocked(connID: connID, gen: gen)
        }
        rs.setCancelHandler {
            Self.finishSourceCancelOnIOQueue(conn: conn, group: group)
        }
        conn.readSource = rs
        conn.readSourceSuspended = false

        let timeout = EventServer.clampedTimeout(readTimeout)
        conn.cancelReadDeadline = readDeadline(timeout, ioQueue) { [weak self] in
            self?.handleReadTimeoutLocked(connID: connID, gen: gen)
        }

        connections[connID] = conn
        rs.resume()
        reevaluateAcceptLocked()
    }

    private func handleReadableLocked(connID: UInt64, gen: UInt64) {
        guard running, serverGeneration == gen,
              let conn = connections[connID], conn.phase == .reading else { return }

        let remaining = (ExternalWire.maxFrameBytes + 1) - conn.frameBuffer.byteCount
        guard remaining > 0 else {
            cancelReadLocked(conn)
            beginWriteLocked(conn, ack: .rejected(.oversize), gen: gen)
            return
        }

        var chunk = Data()
        let result = UnixSocketIO.readAvailableNonBlocking(conn.rawFD, maxBytes: remaining, into: &chunk)

        if !chunk.isEmpty {
            do {
                try conn.frameBuffer.append(chunk)
            } catch {
                cancelReadLocked(conn)
                beginWriteLocked(conn, ack: .rejected(.oversize), gen: gen)
                return
            }
        }

        switch result {
        case .wouldBlock:
            return
        case .budgetExhausted:
            cancelReadLocked(conn)
            beginWriteLocked(conn, ack: .rejected(.oversize), gen: gen)
        case .error:
            closeConnectionLocked(conn, shutdownPeer: true)
            reevaluateAcceptLocked()
        case .eof:
            cancelReadLocked(conn)
            handleEOFReadyLocked(conn, gen: gen)
        }
    }

    private func handleReadTimeoutLocked(connID: UInt64, gen: UInt64) {
        guard running, serverGeneration == gen,
              let conn = connections[connID], conn.phase == .reading else { return }
        cancelReadLocked(conn)
        beginWriteLocked(conn, ack: .rejected(.timeout), gen: gen)
    }

    private func cancelReadLocked(_ conn: ClientConnection) {
        conn.cancelReadDeadline?()
        conn.cancelReadDeadline = nil
        if let rs = conn.readSource {
            conn.readSource = nil
            if conn.readSourceSuspended {
                conn.readSourceSuspended = false
                rs.resume()
            }
            rs.cancel()
        }
    }

    private func handleEOFReadyLocked(_ conn: ClientConnection, gen: UInt64) {
        // Rate limit is checked before JSON parsing so floods never burn parser CPU.
        guard consumeRateLimitTokenLocked() else {
            beginWriteLocked(conn, ack: .rejected(.rateLimited), gen: gen)
            return
        }
        guard queuedParseJobs < effectiveMaxQueuedParseJobs else {
            beginWriteLocked(conn, ack: .rejected(.rateLimited), gen: gen)
            return
        }

        conn.phase = .parsing
        queuedParseJobs += 1
        notifyFlowControlLocked()

        let buffer = conn.frameBuffer
        conn.frameBuffer = ExternalWireFrameBuffer()
        let storeRef = store
        let storeGen = activeStoreGeneration ?? 0
        let beforeParse = onBeforeParse
        let connID = conn.id

        parseQueue.async { [weak self] in
            beforeParse?()
            let ack = Self.processFrame(buffer: buffer, store: storeRef, storeGeneration: storeGen)
            self?.ioQueue.async { [weak self] in
                self?.finishParseLocked(connID: connID, gen: gen, ack: ack)
            }
        }
    }

    private func consumeRateLimitTokenLocked() -> Bool {
        let current = nowMonotonic()
        let elapsed = max(0, current - tokenBucketLastRefill)
        if elapsed > 0 {
            tokenBucketTokens = min(
                effectiveRateLimitBurst,
                tokenBucketTokens + elapsed * effectiveRateLimitPerSecond
            )
            tokenBucketLastRefill = current
        }
        guard tokenBucketTokens >= 1 else { return false }
        tokenBucketTokens -= 1
        return true
    }

    static func processFrame(
        buffer: ExternalWireFrameBuffer,
        store: ExternalNoticeStore,
        storeGeneration: UInt64
    ) -> ExternalWireAck {
        guard let effectiveNow = store.effectiveNowIfActive(generation: storeGeneration) else {
            return .rejected(.disabled)
        }
        let frame: ExternalWireFrame
        do {
            frame = try buffer.finish(effectiveNowUnix: effectiveNow)
        } catch let code as ExternalWireErrorCode {
            return .rejected(code)
        } catch {
            return .rejected(.malformedJSON)
        }
        switch frame {
        case .ping(let source):
            return store.handlePing(source: source, generation: storeGeneration)
        case .snapshot(let source, let notices):
            return store.applySnapshot(source: source, notices: notices, generation: storeGeneration)
        }
    }

    private func finishParseLocked(connID: UInt64, gen: UInt64, ack: ExternalWireAck) {
        guard serverGeneration == gen else { return }
        queuedParseJobs = max(0, queuedParseJobs - 1)
        notifyFlowControlLocked()
        guard running, let conn = connections[connID], conn.phase == .parsing else { return }
        beginWriteLocked(conn, ack: ack, gen: gen)
    }

    // MARK: - Non-blocking ACK write

    private func beginWriteLocked(_ conn: ClientConnection, ack: ExternalWireAck, gen: UInt64) {
        conn.phase = .writing
        conn.pendingReply = ack.encodeLine()
        conn.replyOffset = 0

        switch drainWriteLocked(conn) {
        case .finished, .failed:
            closeConnectionLocked(conn, shutdownPeer: true)
            reevaluateAcceptLocked()
        case .wouldBlock:
            let group = sourcesGroup
            group.enter()
            conn.liveSources += 1
            let connID = conn.id
            let ws = DispatchSource.makeWriteSource(fileDescriptor: conn.rawFD, queue: ioQueue)
            ws.setEventHandler { [weak self] in
                self?.handleWritableLocked(connID: connID, gen: gen)
            }
            ws.setCancelHandler {
                Self.finishSourceCancelOnIOQueue(conn: conn, group: group)
            }
            conn.writeSource = ws
            conn.writeSourceSuspended = false
            ws.resume()

            let timeout = EventServer.clampedTimeout(writeTimeout)
            conn.cancelWriteDeadline = writeDeadline(timeout, ioQueue) { [weak self] in
                self?.handleWriteTimeoutLocked(connID: connID, gen: gen)
            }
        }
    }

    private func handleWritableLocked(connID: UInt64, gen: UInt64) {
        guard running, serverGeneration == gen,
              let conn = connections[connID], conn.phase == .writing else { return }

        switch drainWriteLocked(conn) {
        case .wouldBlock:
            return
        case .finished, .failed:
            closeConnectionLocked(conn, shutdownPeer: true)
            reevaluateAcceptLocked()
        }
    }

    private func handleWriteTimeoutLocked(connID: UInt64, gen: UInt64) {
        guard running, serverGeneration == gen,
              let conn = connections[connID], conn.phase == .writing else { return }
        closeConnectionLocked(conn, shutdownPeer: true)
        reevaluateAcceptLocked()
    }

    private func drainWriteLocked(_ conn: ClientConnection) -> WriteStepResult {
        while conn.replyOffset < conn.pendingReply.count {
            let remaining = conn.pendingReply.count - conn.replyOffset
            let (written, code): (Int, Int32) = conn.pendingReply.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return (0, 0) }
                let n = writeCall(conn.rawFD, base.advanced(by: conn.replyOffset), remaining)
                return (n, n < 0 ? errno : 0)
            }
            if written > 0 {
                conn.replyOffset += written
                continue
            }
            if written < 0 && code == EINTR { continue }
            if written < 0 && (code == EAGAIN || code == EWOULDBLOCK) {
                return .wouldBlock
            }
            return .failed
        }
        return .finished
    }

    // MARK: - Descriptor close & cancellation

    private func closeConnectionLocked(_ conn: ClientConnection, shutdownPeer: Bool) {
        guard !conn.closeRequested else { return }
        conn.closeRequested = true
        conn.phase = .closing
        conn.cancelReadDeadline?()
        conn.cancelReadDeadline = nil
        conn.cancelWriteDeadline?()
        conn.cancelWriteDeadline = nil

        if shutdownPeer && conn.fdOpen {
            self.shutdownPeer(conn.rawFD)
        }

        if let rs = conn.readSource {
            conn.readSource = nil
            if conn.readSourceSuspended {
                conn.readSourceSuspended = false
                rs.resume()
            }
            rs.cancel()
        }
        if let ws = conn.writeSource {
            conn.writeSource = nil
            if conn.writeSourceSuspended {
                conn.writeSourceSuspended = false
                ws.resume()
            }
            ws.cancel()
        }

        connections.removeValue(forKey: conn.id)

        if conn.liveSources == 0 && conn.fdOpen {
            conn.fdOpen = false
            close(conn.rawFD)
        }
    }

    /// Runs unconditionally on `ioQueue` even during server `deinit`, guaranteeing every descriptor
    /// closes and every `DispatchGroup` entry leaves.
    private static func finishSourceCancelOnIOQueue(conn: ClientConnection, group: DispatchGroup) {
        conn.liveSources -= 1
        if conn.closeRequested && conn.liveSources == 0 && conn.fdOpen {
            conn.fdOpen = false
            close(conn.rawFD)
        }
        group.leave()
    }
}

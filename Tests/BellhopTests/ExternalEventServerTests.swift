import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

private func makeExternalSocketDir() throws -> String {
    try makeSocketDirectory(prefix: "xs", socket: "external.sock")
}

private func externalFileMode(_ path: String) -> mode_t? {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_mode : nil
}

private func connectExternal(to path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    guard let addr = UnixSocketAddress(path: path), addr.connect(fd) == 0 else {
        close(fd)
        return nil
    }
    return fd
}

private func writeAllBytes(_ data: Data, to fd: Int32) -> Bool {
    let bytes = Array(data)
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress! + offset, bytes.count - offset)
        }
        if written < 0 && errno == EINTR { continue }
        guard written > 0 else { return false }
        offset += written
    }
    return true
}

private func readAllBytes(from fd: Int32) -> Data {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 1024)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        out.append(contentsOf: buf[0..<n])
    }
    return out
}

/// Sends one EOF-delimited request frame and reads the full `\n`-terminated ACK line.
private func requestAck(_ payload: Data, to path: String) throws -> ExternalWireAck {
    let fd = try #require(connectExternal(to: path), "failed to connect to \(path)")
    defer { close(fd) }
    _ = writeAllBytes(payload, to: fd)
    _ = shutdown(fd, SHUT_WR)
    let rawReply = readAllBytes(from: fd)
    return try ExternalWireAck.decodeLine(rawReply)
}

private func requestAck(_ text: String, to path: String) throws -> ExternalWireAck {
    try requestAck(Data(text.utf8), to: path)
}

private func grantACLRead(on directory: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = ["+a", "everyone allow list", directory]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw ExternalEventServer.Failure(call: "chmod +a", code: process.terminationStatus)
    }
}

private func hasNoSigPipe(_ fd: Int32) -> Bool {
    var value: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, &len) == 0 else { return false }
    return value != 0
}

private final class ExternalFlowMonitor: @unchecked Sendable {
    private let cond = NSCondition()
    private var latest = ExternalEventServer.StateSnapshot(
        inFlight: 0, acceptPaused: false, queuedParseJobs: 0, running: false
    )
    private var peakInFlight = 0
    private var pausedEver = false

    var maxInFlight: Int { cond.withLock { peakInFlight } }
    var sawAcceptPaused: Bool { cond.withLock { pausedEver } }

    func record(_ snapshot: ExternalEventServer.StateSnapshot) {
        cond.lock()
        latest = snapshot
        if snapshot.inFlight > peakInFlight { peakInFlight = snapshot.inFlight }
        if snapshot.acceptPaused { pausedEver = true }
        cond.broadcast()
        cond.unlock()
    }

    func wait(_ predicate: (ExternalEventServer.StateSnapshot) -> Bool) {
        cond.lock()
        defer { cond.unlock() }
        while !predicate(latest) { cond.wait() }
    }
}

private final class HeldExternalDeadline: @unchecked Sendable {
    private struct Entry {
        let queue: DispatchQueue
        let fire: () -> Void
        var cancelled = false
    }

    private let cond = NSCondition()
    private var entries: [Entry] = []

    var scheduler: UnixSocketIO.DeadlineScheduler {
        { [self] _, queue, fire in
            cond.lock()
            let index = entries.count
            entries.append(Entry(queue: queue, fire: fire))
            cond.broadcast()
            cond.unlock()
            return { [self] in
                cond.lock()
                entries[index].cancelled = true
                cond.broadcast()
                cond.unlock()
            }
        }
    }

    func wait(armedCount: Int) {
        cond.lock()
        defer { cond.unlock() }
        while entries.count < armedCount { cond.wait() }
    }

    func fire(index: Int) {
        let entry: Entry = cond.withLock { entries[index] }
        entry.queue.async(execute: entry.fire)
    }
}

private final class AtomicDouble: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double

    init(_ initial: Double) { stored = initial }

    var value: Double {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int

    init(_ initial: Int = 0) { stored = initial }

    var value: Int { lock.withLock { stored } }
    @discardableResult
    func incrementAndGet() -> Int { lock.withLock { stored += 1; return stored } }
}

private final class AtomicUnixClock: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int64

    init(_ initial: Int64) { stored = initial }

    var value: Int64 {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class AcceptedSocketRecord: @unchecked Sendable {
    private let cond = NSCondition()
    private var cloexec: Bool?
    private var noSigPipe: Bool?
    private var descriptors: [Int32] = []

    func record(fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        let nsp = hasNoSigPipe(fd)
        cond.lock()
        descriptors.append(fd)
        cloexec = flags >= 0 && (flags & FD_CLOEXEC) != 0
        noSigPipe = nsp
        cond.broadcast()
        cond.unlock()
    }

    func waitCount(_ count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while descriptors.count < count { cond.wait() }
    }

    var firstDescriptor: Int32? { cond.withLock { descriptors.first } }
    var lastCloexec: Bool? { cond.withLock { cloexec } }
    var lastNoSigPipe: Bool? { cond.withLock { noSigPipe } }
}

private final class HookEventCollector: @unchecked Sendable {
    private let cond = NSCondition()
    private var items: [Int?] = []

    func add(_ envelope: [String: Any]) {
        cond.lock()
        items.append(envelope["n"] as? Int)
        cond.broadcast()
        cond.unlock()
    }

    func wait(count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while items.count < count { cond.wait() }
    }

    var numbers: [Int?] { cond.withLock { items } }
}

private struct ExternalManifestFixture: Decodable {
    let effectiveNowUnix: Int64
    let validFrames: [String]
    let invalidManifest: String

    enum CodingKeys: String, CodingKey {
        case effectiveNowUnix = "effective_now_unix"
        case validFrames = "valid_frames"
        case invalidManifest = "invalid_manifest"
    }
}

private struct ExternalInvalidManifestFixture: Decodable {
    struct Entry: Decodable {
        let file: String
        let expectedError: String

        enum CodingKeys: String, CodingKey {
            case file
            case expectedError = "expected_error"
        }
    }

    let cases: [Entry]
}

@Suite(.serialized) struct ExternalEventServerTests {
    private let baseNow: Int64 = 1_766_000_000

    private func makeStore(now: Int64 = 1_766_000_000) -> ExternalNoticeStore {
        ExternalNoticeStore(
            now: { now },
            scheduleFlush: { _, fire in fire(); return {} },
            deliverMain: { _ in },
            resolveWorktree: { $0 }
        )
    }

    // MARK: - Socket Security

    @Test func bindsOwnerOnlyDirectoryAndStrict0600SocketWithCloexecAndNoSigPipe() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(chmod(dir, 0o755) == 0)
        let path = dir + "/external.sock"
        let store = makeStore()
        let accepted = AcceptedSocketRecord()
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.afterBind = { _ = chmod(path, 0o777) }
        server.afterAccept = { accepted.record(fd: $0) }

        try server.start()
        defer { server.stop() }

        #expect(store.isEnabled)
        #expect(externalFileMode(dir).map { $0 & 0o777 } == 0o700)
        #expect(externalFileMode(path).map { $0 & S_IFMT } == S_IFSOCK)
        #expect(externalFileMode(path).map { $0 & 0o777 } == 0o600)

        let listenFD = server.listenerDescriptor
        #expect(listenFD >= 0)
        #expect((fcntl(listenFD, F_GETFD) & FD_CLOEXEC) != 0)
        #expect(hasNoSigPipe(listenFD))

        let ack = try requestAck(#"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#, to: path)
        #expect(ack == .pingOK)
        accepted.waitCount(1)
        #expect(accepted.lastCloexec == true)
        #expect(accepted.lastNoSigPipe == true)
    }

    @Test func rejectsWideDirectoryACLDirectoryIgnoreOwnershipVolumeAndSymlinkDirectory() throws {
        // Wide directory when narrowing cannot tighten it.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            #expect(chmod(dir, 0o750) == 0)
            let store = makeStore()
            let server = ExternalEventServer(path: dir + "/external.sock", store: store)
            server.secureDirectoryCall = { _ in }
            #expect(throws: ExternalEventServer.Failure(call: "directory", code: EACCES)) {
                try server.start()
            }
            #expect(!store.isEnabled)
            #expect(connectExternal(to: dir + "/external.sock") == nil)
        }

        // Directory with an extended ACL entry fails isOwnerOnlyDirectory.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            #expect(chmod(dir, 0o700) == 0)
            try grantACLRead(on: dir)
            let store = makeStore()
            let server = ExternalEventServer(path: dir + "/external.sock", store: store)
            #expect(throws: ExternalEventServer.Failure(call: "directory", code: EACCES)) {
                try server.start()
            }
            #expect(!store.isEnabled)
        }

        // Volume ignoring ownership fails isOwnerOnlyDirectory.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let store = makeStore()
            let server = ExternalEventServer(path: dir + "/external.sock", store: store)
            server.filesystemFlags = { _ in UInt32(MNT_IGNORE_OWNERSHIP) }
            #expect(throws: ExternalEventServer.Failure(call: "directory", code: EACCES)) {
                try server.start()
            }
            #expect(!store.isEnabled)
        }

        // Symlink parent directory fails secureDirectory.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let linkDir = dir + "/linkdir"
            #expect(symlink(dir, linkDir) == 0)
            let store = makeStore()
            let server = ExternalEventServer(path: linkDir + "/external.sock", store: store)
            #expect(throws: ExternalEventServer.Failure.self) {
                try server.start()
            }
            #expect(!store.isEnabled)
        }
    }

    @Test func strictNarrowAndVerifyRejectsUnsupportedChmodWideSocketAndSymlinkSwap() throws {
        // Unsupported chmod fails even inside an owner-only 0700 directory (no fallback).
        for code in [ENOTSUP, EOPNOTSUPP] {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            #expect(chmod(dir, 0o700) == 0)
            let path = dir + "/external.sock"
            let store = makeStore()
            let server = ExternalEventServer(path: path, store: store)
            server.afterBind = { _ = chmod(path, 0o666) }
            server.chmodCall = { _, _ in errno = code; return -1 }
            #expect(throws: ExternalEventServer.Failure(call: "chmod", code: code)) {
                try server.start()
            }
            #expect(!store.isEnabled)
            #expect(connectExternal(to: path) == nil)
        }

        // Chmod that reports 0 without clearing group/other bits fails.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/external.sock"
            let store = makeStore()
            let server = ExternalEventServer(path: path, store: store)
            server.afterBind = { _ = chmod(path, 0o640) }
            server.chmodCall = { _, _ in 0 }
            #expect(throws: ExternalEventServer.Failure(call: "path", code: EEXIST)) {
                try server.start()
            }
            #expect(!store.isEnabled)
        }

        // Symlink swapped in after bind fails and leaves target intact.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let target = dir + "/target"
            try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
            #expect(chmod(target, 0o644) == 0)
            let path = dir + "/external.sock"
            let store = makeStore()
            let server = ExternalEventServer(path: path, store: store)
            server.afterBind = {
                unlink(path)
                _ = symlink(target, path)
            }
            #expect(throws: ExternalEventServer.Failure.self) {
                try server.start()
            }
            #expect(externalFileMode(target).map { $0 & 0o777 } == 0o644)
            #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("keep".utf8))
            #expect(!store.isEnabled)
        }

        // Failed listen closes descriptor and removes only its own socket.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/external.sock"
            let store = makeStore()
            let server = ExternalEventServer(path: path, store: store)
            server.listenCall = { _, _ in errno = EINVAL; return -1 }
            #expect(throws: ExternalEventServer.Failure(call: "listen", code: EINVAL)) {
                try server.start()
            }
            #expect(server.listenerDescriptor == -1)
            #expect(externalFileMode(path) == nil)
            #expect(!store.isEnabled)
        }
    }

    @Test func rejectsOtherPeerUIDAndUnreadablePeerUnreadWhileServingOwner() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }

        let lock = NSLock()
        var simulatedUID: uid_t? = getuid() &+ 1
        let rejected = DispatchSemaphore(value: 0)
        server.peerUID = { _ in lock.withLock { simulatedUID } }
        server.afterRejectingPeer = { rejected.signal() }
        try server.start()
        defer { server.stop() }

        // Foreign UID receives EOF without ACK.
        do {
            let fd = try #require(connectExternal(to: path))
            defer { close(fd) }
            rejected.wait()
            #expect(readAllBytes(from: fd).isEmpty)
        }

        // Unreadable peer UID receives EOF without ACK.
        lock.withLock { simulatedUID = nil }
        do {
            let fd = try #require(connectExternal(to: path))
            defer { close(fd) }
            rejected.wait()
            #expect(readAllBytes(from: fd).isEmpty)
        }

        // Owner UID is served normally.
        lock.withLock { simulatedUID = getuid() }
        let ack = try requestAck(#"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#, to: path)
        #expect(ack == .pingOK)
    }

    // MARK: - Golden Fixtures, Framing, Validation & Read Deadline

    @Test func processesEveryBundledValidAndInvalidGoldenFixtureOverSocket() throws {
        let root = try #require(Bundle.module.url(forResource: "external-v1", withExtension: nil))
        let manifest = try JSONDecoder().decode(
            ExternalManifestFixture.self,
            from: try Data(contentsOf: root.appendingPathComponent("manifest.json"))
        )
        let invalidManifest = try JSONDecoder().decode(
            ExternalInvalidManifestFixture.self,
            from: try Data(contentsOf: root.appendingPathComponent(manifest.invalidManifest))
        )

        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore(now: manifest.effectiveNowUnix)
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.rateLimitBurst = 100
        try server.start()
        defer { server.stop() }

        for relPath in manifest.validFrames {
            let raw = try Data(contentsOf: root.appendingPathComponent(relPath))
            let decoded = try ExternalWire.decodeFrame(raw, effectiveNowUnix: manifest.effectiveNowUnix)
            let ack = try requestAck(raw, to: path)
            switch decoded {
            case .ping:
                #expect(ack == .pingOK, "Expected pingOK for \(relPath)")
            case .snapshot(_, let notices):
                let expectedSurviving = notices.filter { $0.expiresAtUnix > manifest.effectiveNowUnix }.count
                #expect(ack == .snapshotOK(accepted: expectedSurviving), "Unexpected ACK for \(relPath)")
            }
        }

        for item in invalidManifest.cases {
            let expected = try #require(ExternalWireErrorCode(rawValue: item.expectedError))
            let raw = try Data(contentsOf: root.appendingPathComponent("invalid/\(item.file)"))
            let ack = try requestAck(raw, to: path)
            #expect(ack == .rejected(expected), "invalid/\(item.file): expected \(expected.rawValue), got \(ack)")
        }
    }

    @Test func fragmentedWritesOversizeImmediateRejectAndMissingShutdownTimeout() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore(now: baseNow)
        let heldRead = HeldExternalDeadline()
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = heldRead.scheduler
        server.writeDeadline = { _, _, _ in {} }
        try server.start()
        defer { server.stop() }

        // 1. Fragmented multi-chunk snapshot with shutdown(SHUT_WR) succeeds.
        let snapshotFrame = ExternalWire.encodeFrame(.snapshot(
            source: "doorman",
            notices: [
                ExternalNotice(
                    id: "pr:7",
                    eventID: "evt:7",
                    kind: .readyToMerge,
                    urgency: .attention,
                    title: "PR #7 ready",
                    expiresAtUnix: baseNow + 3_600
                ),
            ]
        ))
        do {
            let fd = try #require(connectExternal(to: path))
            defer { close(fd) }
            var offset = 0
            while offset < snapshotFrame.count {
                let end = min(offset + 7, snapshotFrame.count)
                #expect(writeAllBytes(Data(snapshotFrame[offset..<end]), to: fd))
                offset = end
            }
            _ = shutdown(fd, SHUT_WR)
            let ack = try ExternalWireAck.decodeLine(readAllBytes(from: fd))
            #expect(ack == .snapshotOK(accepted: 1))
            #expect(store.activeNoticesSnapshot().map(\.id) == ["pr:7"])
        }

        // 2. Oversize 16,385-byte frame immediately replies oversize even without shutdown(SHUT_WR).
        do {
            let fd = try #require(connectExternal(to: path))
            defer { close(fd) }
            let oversize = Data(repeating: 0x61, count: ExternalWire.maxFrameBytes + 1)
            #expect(writeAllBytes(oversize, to: fd))
            let ack = try ExternalWireAck.decodeLine(readAllBytes(from: fd))
            #expect(ack == .rejected(.oversize))
        }

        // 3. Large 64 KiB payload still yields clean oversize ACK without SIGPIPE.
        do {
            let fd = try #require(connectExternal(to: path))
            defer { close(fd) }
            let large = Data(repeating: 0x62, count: 64 * 1024)
            _ = writeAllBytes(large, to: fd)
            let ack = try ExternalWireAck.decodeLine(readAllBytes(from: fd))
            #expect(ack == .rejected(.oversize))
        }

        // 4. Client omitting shutdown(SHUT_WR) hits read deadline and receives timeout ACK.
        do {
            let fd = try #require(connectExternal(to: path))
            defer { close(fd) }
            #expect(writeAllBytes(Data(#"{"schema":"bellhop.external.v1","kind":"ping","source":"a"}"#.utf8), to: fd))
            heldRead.wait(armedCount: 4)
            heldRead.fire(index: 3)
            let ack = try ExternalWireAck.decodeLine(readAllBytes(from: fd))
            #expect(ack == .rejected(.timeout))
        }

        // 5. Empty EOF body returns malformed_json.
        let emptyAck = try requestAck(Data(), to: path)
        #expect(emptyAck == .rejected(.malformedJSON))
    }

    // MARK: - Concurrency Cap, Token Bucket & Parse Queue Backpressure

    @Test func pausesAcceptAtEightConcurrentConnectionsAndResumesWhenSlotFrees() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let monitor = ExternalFlowMonitor()
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()
        defer { server.stop() }

        var silentClients: [Int32] = []
        defer { silentClients.forEach { close($0) } }
        for _ in 0..<8 {
            silentClients.append(try #require(connectExternal(to: path)))
        }
        monitor.wait { $0.inFlight == 8 && $0.acceptPaused }
        #expect(monitor.maxInFlight == 8)
        #expect(monitor.sawAcceptPaused)

        // Ninth client connects into the kernel listen backlog while accept is suspended.
        let ninth = try #require(connectExternal(to: path))
        defer { close(ninth) }
        let pingBytes = Data(#"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#.utf8)
        #expect(writeAllBytes(pingBytes, to: ninth))
        _ = shutdown(ninth, SHUT_WR)

        // Close one silent client to free a slot and resume accept symmetrically.
        close(silentClients.removeFirst())
        let ack = try ExternalWireAck.decodeLine(readAllBytes(from: ninth))
        #expect(ack == .pingOK)
        #expect(monitor.maxInFlight == 8)

        while let fd = silentClients.popLast() {
            close(fd)
        }
        monitor.wait { $0.inFlight == 0 && !$0.acceptPaused }
    }

    @Test func ingressTokenBucketRateLimitsTwentyFirstFrameBeforeJSONParseAndRefills() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let monotonic = AtomicDouble(100.0)
        let parseAttempts = AtomicInt()
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.nowMonotonic = { monotonic.value }
        server.onBeforeParse = { parseAttempts.incrementAndGet() }
        try server.start()
        defer { server.stop() }

        let ping = #"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#
        for _ in 0..<20 {
            #expect(try requestAck(ping, to: path) == .pingOK)
        }
        #expect(parseAttempts.value == 20)

        // 21st frame carries malformed JSON yet gets rate_limited BEFORE JSON parsing runs.
        #expect(try requestAck("{{{not-json", to: path) == .rejected(.rateLimited))
        #expect(parseAttempts.value == 20)

        // Advancing 25 ms adds 0.5 tokens (still below 1.0), so the next frame is still rate_limited.
        monotonic.value = 100.025
        #expect(try requestAck(ping, to: path) == .rejected(.rateLimited))
        #expect(parseAttempts.value == 20)

        // Advancing to 100.0625 (+62.5 ms total, exact binary float = 1.25 tokens at 20/sec) refills 1 token.
        monotonic.value = 100.0625
        #expect(try requestAck(ping, to: path) == .pingOK)
        #expect(parseAttempts.value == 21)

        // Only 0.25 tokens remain, so another immediate frame is rate_limited again.
        #expect(try requestAck(ping, to: path) == .rejected(.rateLimited))
        #expect(parseAttempts.value == 21)
    }

    @Test func queuedParseJobsBackpressureRejectsSeventeenthJobWithRateLimited() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let monitor = ExternalFlowMonitor()
        let parseStarted = DispatchSemaphore(value: 0)
        let releaseParse = DispatchSemaphore(value: 0)
        let parseCount = AtomicInt()

        let server = ExternalEventServer(path: path, store: store)
        server.maxConcurrentConnections = 24
        server.maxQueuedParseJobs = ExternalEventServer.defaultMaxQueuedParseJobs
        server.rateLimitBurst = 30
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        server.onBeforeParse = {
            if parseCount.incrementAndGet() == 1 {
                parseStarted.signal()
                releaseParse.wait()
            }
        }
        try server.start()
        defer {
            releaseParse.signal()
            server.stop()
        }

        let ping = Data(#"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#.utf8)
        var queuedClients: [Int32] = []
        defer { queuedClients.forEach { close($0) } }

        // First client enters parseQueue and blocks; next 15 fill queuedParseJobs to 16.
        for i in 0..<16 {
            let fd = try #require(connectExternal(to: path))
            queuedClients.append(fd)
            #expect(writeAllBytes(ping, to: fd))
            _ = shutdown(fd, SHUT_WR)
            if i == 0 {
                parseStarted.wait()
            }
        }
        monitor.wait { $0.queuedParseJobs == 16 }

        // 17th frame receives immediate rate_limited without waiting for parseQueue.
        #expect(try requestAck(ping, to: path) == .rejected(.rateLimited))

        // Release parseQueue and verify all 16 queued jobs complete cleanly.
        releaseParse.signal()
        for fd in queuedClients {
            let ack = try ExternalWireAck.decodeLine(readAllBytes(from: fd))
            #expect(ack == .pingOK)
        }
        monitor.wait { $0.queuedParseJobs == 0 && $0.inFlight == 0 }
    }

    // MARK: - Non-Blocking ACK Write & Write Deadline

    @Test func stalledAckReaderHitsWriteDeadlineWithoutBlockingOtherConnections() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let monitor = ExternalFlowMonitor()
        let heldWrite = HeldExternalDeadline()
        let lock = NSLock()
        var stalledServerFD: Int32?

        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = heldWrite.scheduler
        server.onFlowControlChange = { monitor.record($0) }
        server.afterAccept = { fd in
            lock.withLock {
                if stalledServerFD == nil { stalledServerFD = fd }
            }
        }
        server.writeCall = { fd, ptr, count in
            let isStalled: Bool = lock.withLock { stalledServerFD == fd }
            if isStalled {
                // Fill the kernel send buffer on this accepted socket until EAGAIN so the write
                // source waits cleanly on real kernel backpressure with zero spin.
                let filler = [UInt8](repeating: 0x20, count: 4096)
                while true {
                    let n = filler.withUnsafeBytes { raw in
                        Darwin.write(fd, raw.baseAddress!, raw.count)
                    }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                }
            }
            return Darwin.write(fd, ptr, count)
        }

        try server.start()
        defer { server.stop() }

        let ping = Data(#"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#.utf8)
        let stalledClient = try #require(connectExternal(to: path))
        defer { close(stalledClient) }
        #expect(writeAllBytes(ping, to: stalledClient))
        _ = shutdown(stalledClient, SHUT_WR)
        heldWrite.wait(armedCount: 1)

        // While client 1 is stalled in writeSource, client 2 completes immediately without blocking.
        #expect(try requestAck(ping, to: path) == .pingOK)

        // Fire client 1's write deadline and verify it closes cleanly.
        heldWrite.fire(index: 0)
        monitor.wait { $0.inFlight == 0 }
    }

    @Test func partialWriteAndEINTRAndEAGAINResumeCompletesIntactAckLine() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let step = AtomicInt()

        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.writeCall = { fd, ptr, count in
            switch step.incrementAndGet() {
            case 1:
                errno = EINTR
                return -1
            case 2:
                return Darwin.write(fd, ptr, min(4, count))
            case 3:
                errno = EAGAIN
                return -1
            default:
                return Darwin.write(fd, ptr, count)
            }
        }
        try server.start()
        defer { server.stop() }

        let ack = try requestAck(#"{"schema":"bellhop.external.v1","kind":"ping","source":"doorman"}"#, to: path)
        #expect(ack == .pingOK)
        #expect(step.value >= 4)
    }

    // MARK: - Teardown & Flood Isolation

    @Test func stopWithSuspendedAcceptAndActiveWriteCleansUpUnlinksAndDeactivatesStore() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore(now: baseNow)
        let monitor = ExternalFlowMonitor()
        let heldWrite = HeldExternalDeadline()
        let lock = NSLock()
        var writeStallFD: Int32?

        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = heldWrite.scheduler
        server.onFlowControlChange = { monitor.record($0) }
        server.afterAccept = { fd in
            lock.withLock {
                if writeStallFD == nil { writeStallFD = fd }
            }
        }
        server.writeCall = { fd, ptr, count in
            let stall = lock.withLock { writeStallFD == fd }
            if stall {
                let filler = [UInt8](repeating: 0x20, count: 4096)
                while true {
                    let n = filler.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                }
            }
            return Darwin.write(fd, ptr, count)
        }
        try server.start()

        // First client sends a valid snapshot (storing a notice) and then stalls in writeSource.
        let snapshotData = ExternalWire.encodeFrame(.snapshot(
            source: "doorman",
            notices: [
                ExternalNotice(id: "pr:1", eventID: "e1", kind: .info, urgency: .done,
                               title: "Notice", expiresAtUnix: baseNow + 3_600),
            ]
        ))
        let writerClient = try #require(connectExternal(to: path))
        defer { close(writerClient) }
        #expect(writeAllBytes(snapshotData, to: writerClient))
        _ = shutdown(writerClient, SHUT_WR)
        heldWrite.wait(armedCount: 1)
        #expect(store.metrics.activeCount == 1)

        // Seven more silent clients push inFlight to 8 and suspend acceptSource.
        var silentClients: [Int32] = []
        defer { silentClients.forEach { close($0) } }
        for _ in 0..<7 {
            silentClients.append(try #require(connectExternal(to: path)))
        }
        monitor.wait { $0.inFlight == 8 && $0.acceptPaused }

        server.stop()
        #expect(server.listenerDescriptor == -1)
        #expect(externalFileMode(path) == nil)
        #expect(server.stateSnapshot.inFlight == 0)
        #expect(!server.stateSnapshot.running)
        #expect(!store.isEnabled)
        #expect(store.metrics.activeCount == 0)
        #expect(connectExternal(to: path) == nil)

        // Idempotent second stop.
        server.stop()
    }

    @Test func stopFromInsideAfterAcceptDoesNotDeadlockAndLeavesReplacementFileAlone() throws {
        // Re-entrant stop from ioQueue.
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/external.sock"
            let store = makeStore()
            let stopped = DispatchSemaphore(value: 0)
            let server = ExternalEventServer(path: path, store: store)
            server.readDeadline = { _, _, _ in {} }
            server.afterAccept = { [unowned server] _ in
                server.stop()
                stopped.signal()
            }
            try server.start()
            let client = try #require(connectExternal(to: path))
            defer { close(client) }
            stopped.wait()
            #expect(server.listenerDescriptor == -1)
            #expect(!store.isEnabled)
        }

        // Replacement file at external.sock is untouched by stop().
        do {
            let dir = try makeExternalSocketDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/external.sock"
            let store = makeStore()
            let server = ExternalEventServer(path: path, store: store)
            try server.start()
            unlink(path)
            try Data("replacement".utf8).write(to: URL(fileURLWithPath: path))
            server.stop()
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("replacement".utf8))
        }
    }

    @Test func floodOnExternalSocketDoesNotStarveOrDropHookEventsOnBellhopSocket() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let hookPath = dir + "/bellhop.sock"
        let externalPath = dir + "/external.sock"

        let hooks = HookEventCollector()
        let eventServer = EventServer(path: hookPath) { hooks.add($0) }
        eventServer.deadline = { _, _, _ in {} }
        try eventServer.start()
        defer { eventServer.stop() }

        let store = makeStore(now: baseNow)
        let externalServer = ExternalEventServer(path: externalPath, store: store)
        externalServer.readDeadline = { _, _, _ in {} }
        externalServer.writeDeadline = { _, _, _ in {} }
        externalServer.nowMonotonic = { 0 }
        try externalServer.start()
        defer { externalServer.stop() }

        let floodCount = 120
        let floodDone = DispatchGroup()
        let rateLimitedCount = AtomicInt()
        let oversizeCount = AtomicInt()
        let pingBytes = Data(#"{"schema":"bellhop.external.v1","kind":"ping","source":"flood"}"#.utf8)
        let oversizeBytes = Data(repeating: 0x78, count: ExternalWire.maxFrameBytes + 1)

        floodDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { floodDone.leave() }
            for i in 0..<floodCount {
                let payload = (i % 10 == 0) ? oversizeBytes : pingBytes
                if let ack = try? requestAck(payload, to: externalPath) {
                    if ack == .rejected(.rateLimited) { rateLimitedCount.incrementAndGet() }
                    if ack == .rejected(.oversize) { oversizeCount.incrementAndGet() }
                }
            }
        }

        // Concurrently deliver 20 hook events over bellhop.sock.
        for i in 0..<20 {
            let fd = try #require(connectExternal(to: hookPath))
            defer { close(fd) }
            #expect(writeAllBytes(Data("{\"n\":\(i)}".utf8), to: fd))
            _ = shutdown(fd, SHUT_WR)
        }

        hooks.wait(count: 20)
        floodDone.wait()

        #expect(hooks.numbers == Array(0..<20))
        #expect(oversizeCount.value > 0)
        #expect(rateLimitedCount.value > 0)
    }

    @Test func deinitWhileClientConnectionIsOpenTearsDownWithoutDeadlockAndClosesClient() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let monitor = ExternalFlowMonitor()

        let client: Int32
        do {
            var server: ExternalEventServer? = ExternalEventServer(path: path, store: store)
            server?.readDeadline = { _, _, _ in {} }
            server?.writeDeadline = { _, _, _ in {} }
            server?.onFlowControlChange = { monitor.record($0) }
            try server?.start()

            client = try #require(connectExternal(to: path))
            monitor.wait { $0.inFlight == 1 }

            // Drop the last strong reference without calling stop(); deinit must return cleanly.
            server = nil
        }
        defer { close(client) }

        #expect(readAllBytes(from: client).isEmpty)
        #expect(externalFileMode(path) == nil)
        #expect(!store.isEnabled)
    }

    @Test func concurrentStopCallsWhileClientsAreActiveAllReturnWithoutDeadlocking() throws {
        let dir = try makeExternalSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/external.sock"
        let store = makeStore()
        let monitor = ExternalFlowMonitor()
        let server = ExternalEventServer(path: path, store: store)
        server.readDeadline = { _, _, _ in {} }
        server.writeDeadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()

        let client1 = try #require(connectExternal(to: path))
        let client2 = try #require(connectExternal(to: path))
        defer {
            close(client1)
            close(client2)
        }
        monitor.wait { $0.inFlight == 2 }

        let callers = 4
        let ready = DispatchGroup()
        let startGate = DispatchSemaphore(value: 0)
        let done = DispatchGroup()
        for _ in 0..<callers {
            ready.enter()
            done.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                ready.leave()
                startGate.wait()
                server.stop()
                done.leave()
            }
        }
        ready.wait()
        for _ in 0..<callers { startGate.signal() }
        done.wait()

        #expect(readAllBytes(from: client1).isEmpty)
        #expect(readAllBytes(from: client2).isEmpty)
        #expect(externalFileMode(path) == nil)
        #expect(!store.isEnabled)
    }

    @Test func processFrameWithStaleOrDisabledGenerationRejectsDisabledWithoutAdvancingClock() throws {
        let clock = AtomicUnixClock(baseNow)
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: { _ in },
            resolveWorktree: { $0 }
        )

        let gen1 = store.activate()
        #expect(store.currentEffectiveNowUnix() == baseNow)
        _ = store.deactivate()

        var malformed = ExternalWireFrameBuffer()
        try malformed.append(Data("{{{not-json".utf8))

        // Disabled store: stale generation returns .disabled without parsing JSON or advancing effectiveNowUnix.
        clock.value = baseNow + 5_000
        #expect(ExternalEventServer.processFrame(buffer: malformed, store: store, storeGeneration: gen1) == .rejected(.disabled))

        clock.value = baseNow + 100
        let gen3 = store.activate()
        #expect(store.currentEffectiveNowUnix() == baseNow + 100)

        // Enabled store with mismatched stale generation also returns .disabled without advancing effectiveNowUnix.
        clock.value = baseNow + 9_000
        #expect(ExternalEventServer.processFrame(buffer: malformed, store: store, storeGeneration: gen1) == .rejected(.disabled))

        clock.value = baseNow + 200
        #expect(store.currentEffectiveNowUnix() == baseNow + 200)
        #expect(store.effectiveNowIfActive(generation: gen3) == baseNow + 200)
        #expect(store.effectiveNowIfActive(generation: gen1) == nil)
    }
}

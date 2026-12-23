import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

// The hook's event socket: owner-only, never created or changed through a link, and not listening
// unless what is at the path is the socket it just bound.

private func makeTempDirectory() throws -> String { try makeSocketDirectory(prefix: "es", socket: "e.sock") }

private func fileMode(_ path: String) -> mode_t? {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_mode : nil
}

/// Connects, runs `afterConnect`, sends `text`, closes. Nil when nothing listens at `path`; false when the
/// server had already closed the connection (EPIPE or ECONNRESET, which a rejected peer must expect).
/// The socket never raises SIGPIPE: that would kill the whole test process, not fail one test.
private func send(_ text: String, to path: String, afterConnect: () -> Void = {}) -> Bool? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard ok == 0 else { return nil }
    afterConnect()
    let data = Array(text.utf8)
    return write(fd, data, data.count) == data.count
}

/// A client that has connected and not yet written. The caller closes the descriptor. Nil when nothing listens.
private func connect(to path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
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
    return fd
}

/// What a filesystem without mode changes does to the call: refuse it, or accept it and change nothing.
enum ModeChange: CaseIterable {
    case notSupported, operationNotSupported, doesNotStick

    var call: SocketSecurity.ChmodCall {
        switch self {
        case .notSupported: return { _, _ in errno = ENOTSUP; return -1 }
        case .operationNotSupported: return { _, _ in errno = EOPNOTSUPP; return -1 }
        case .doesNotStick: return { _, _ in 0 }
        }
    }
}

/// A server whose socket comes out of `bind` wider than owner-only and whose mode cannot be narrowed.
fileprivate func serverWithWideSocket(
    _ change: ModeChange, at path: String, logged: Lines, handler: @escaping ([String: Any]) -> Void = { _ in }
) -> EventServer {
    let server = EventServer(path: path, handler: handler)
    server.chmodCall = change.call
    server.log = { logged.add($0) }
    server.afterBind = { _ = chmod(path, 0o666) }
    return server
}

/// A receive timeout that cannot fire during a test, for fixtures that wait on a delivery: a sender that
/// is held off the CPU after it connects must not lose its event to the server's real timeout.
private let neverTimesOut: TimeInterval = 3_600

@Suite(.serialized) struct EventServerTests {
    @Test func theSocketIsOwnerOnlyAndDeliversAnEvent() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let got = DispatchSemaphore(value: 0)
        let server = EventServer(path: path) { _ in got.signal() }
        server.readTimeout = neverTimesOut
        try server.start()
        defer { server.stop() }
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFSOCK)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o600)
        try #require(send("{\"v\":1}", to: path) == true)
        got.wait()
    }

    @Test func aSocketBindCreatedWiderThanOwnerOnlyIsNarrowedBeforeItListens() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let widened = Box()
        let server = EventServer(path: path) { _ in }
        server.afterBind = {
            chmod(path, 0o777)
            widened.set(fileMode(path).map { $0 & 0o777 } ?? 0)
        }
        try server.start()
        defer { server.stop() }
        #expect(widened.value == 0o777)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o600)
        #expect(send("{}", to: path) == true)
    }

    @Test func aSymlinkAtTheSocketPathIsReplacedAndItsTargetIsLeftAlone() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let target = directory + "/target"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
        #expect(chmod(target, 0o644) == 0)
        let path = directory + "/e.sock"
        #expect(symlink(target, path) == 0)
        let server = EventServer(path: path) { _ in }
        try server.start()
        defer { server.stop() }
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFSOCK)
        #expect(fileMode(target).map { $0 & 0o777 } == 0o644)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("keep".utf8))
    }

    @Test func aSymlinkSwappedInAfterBindIsNeverFollowedOrListenedThrough() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let target = directory + "/target"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
        #expect(chmod(target, 0o644) == 0)
        let path = directory + "/e.sock"
        let server = EventServer(path: path) { _ in }
        server.afterBind = {
            unlink(path)
            symlink(target, path)
        }
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(fileMode(target).map { $0 & 0o777 } == 0o644)
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFLNK)
        #expect(send("{}", to: path) == nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("keep".utf8))
    }

    @Test func somethingElseSwappedInAfterBindFailsTheStartAndNothingListens() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let server = EventServer(path: path) { _ in }
        server.afterBind = {
            unlink(path)
            try? Data("other".utf8).write(to: URL(fileURLWithPath: path))
        }
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFREG)
        #expect(send("{}", to: path) == nil)
    }

    // MARK: Nothing inherits the listener or an accepted connection

    @Test func theListenerIsCloseOnExec() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = EventServer(path: directory + "/e.sock") { _ in }
        try server.start()
        defer { server.stop() }
        let listener = server.listenerDescriptor
        #expect(listener >= 0)
        #expect(fcntl(listener, F_GETFD) & FD_CLOEXEC != 0)
    }

    @Test func anAcceptedConnectionIsCloseOnExec() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let accepted = AcceptedFlags()
        let server = EventServer(path: path) { _ in }
        server.afterAccept = { accepted.record(fcntl($0, F_GETFD)) }
        try server.start()
        defer { server.stop() }
        // Only the accept is needed, so nothing is sent: a payload would have to arrive inside the server's
        // receive timeout, and this test is not about that.
        let client = try #require(connect(to: path))
        defer { close(client) }
        try accepted.wait(closedBy: client)
        let flags = try #require(accepted.value)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0)
    }

    // MARK: A failed listen closes the descriptor and removes only the socket it bound

    @Test func aFailedListenClosesTheDescriptorAndRemovesItsOwnSocket() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let server = EventServer(path: path) { _ in }
        let seen = Box()
        server.listenCall = { fd, _ in
            seen.setDescriptor(fd)
            errno = EINVAL
            return -1
        }
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(seen.descriptor.map { $0 >= 0 } == true, "listen was reached with a real descriptor")
        // Not `fcntl` on the old number: another test may already hold it again.
        #expect(server.listenerDescriptor == -1, "the listener is closed")
        #expect(fileMode(path) == nil, "its own socket is unlinked")
    }

    @Test func aFailedListenLeavesAReplacementAtTheSocketPath() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let server = EventServer(path: path) { _ in }
        let seen = Box()
        server.listenCall = { fd, _ in
            seen.setDescriptor(fd)
            unlink(path)
            try? Data("other".utf8).write(to: URL(fileURLWithPath: path))
            errno = EINVAL
            return -1
        }
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(seen.descriptor.map { $0 >= 0 } == true, "listen was reached with a real descriptor")
        // Not `fcntl` on the old number: another test may already hold it again.
        #expect(server.listenerDescriptor == -1, "the listener is closed")
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("other".utf8), "the replacement stays")
    }

    // MARK: A filesystem that cannot change the mode

    @Test(arguments: ModeChange.allCases)
    func anUnsupportedModeChangeInAnOwnerOnlyDirectoryStillListensAndLogsOnce(_ change: ModeChange) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(chmod(directory, 0o700) == 0)
        let path = directory + "/e.sock"
        let logged = Lines()
        let server = serverWithWideSocket(change, at: path, logged: logged)
        try server.start()
        defer { server.stop() }
        #expect(fileMode(path).map { $0 & 0o077 } == 0o066, "the socket really is wider")
        #expect(send("{\"v\":1}", to: path) == true)
        #expect(logged.values.count == 1)
        let line = try #require(logged.values.first)
        #expect(line.contains(directory))
        #expect(!line.contains("PATH") && !line.contains(NSHomeDirectory()))
    }

    @Test(arguments: ModeChange.allCases)
    func anUnsupportedModeChangeInAGroupReadableDirectoryFails(_ change: ModeChange) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(chmod(directory, 0o750) == 0)
        let path = directory + "/e.sock"
        let logged = Lines()
        let server = serverWithWideSocket(change, at: path, logged: logged)
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(send("{}", to: path) == nil)
        #expect(logged.values.isEmpty)
    }

    @Test func anUnsupportedModeChangeStillFailsForALinkOrAFileSwappedInAfterBind() throws {
        for makeReplacement in [{ (path: String, target: String) in _ = symlink(target, path) },
                                { (path: String, _: String) in
                                    try? Data("other".utf8).write(to: URL(fileURLWithPath: path))
                                }] {
            let directory = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: directory) }
            let target = directory + "/target"
            try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
            #expect(chmod(target, 0o644) == 0)
            let path = directory + "/e.sock"
            let logged = Lines()
            let server = serverWithWideSocket(.notSupported, at: path, logged: logged)
            server.afterBind = {
                unlink(path)
                makeReplacement(path, target)
            }
            #expect(throws: EventServer.Failure.self) { try server.start() }
            #expect(send("{}", to: path) == nil)
            #expect(fileMode(target).map { $0 & 0o777 } == 0o644)
            #expect(logged.values.isEmpty)
        }
    }

    @Test(arguments: [EACCES, EPERM, ENOENT])
    func anotherModeChangeErrorStillFailsEvenInAnOwnerOnlyDirectory(_ code: Int32) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let server = EventServer(path: path) { _ in }
        server.chmodCall = { _, _ in errno = code; return -1 }
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(send("{}", to: path) == nil)
    }

    @Test func anUnsupportedModeChangeInADirectoryWithAnACLFails() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(SocketSecurity.isOwnerOnlyDirectory(directory))
        try grantEveryoneRead(on: directory)
        #expect(!SocketSecurity.isOwnerOnlyDirectory(directory), "mode 700 plus an ACL is not owner-only")
        let path = directory + "/e.sock"
        let logged = Lines()
        let server = serverWithWideSocket(.notSupported, at: path, logged: logged)
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(send("{}", to: path) == nil)
        #expect(logged.values.isEmpty)
    }

    @Test func anUnsupportedModeChangeOnAVolumeThatIgnoresOwnershipFails() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let ignoring: SocketSecurity.FilesystemFlags = { _ in UInt32(MNT_IGNORE_OWNERSHIP) }
        #expect(!SocketSecurity.isOwnerOnlyDirectory(directory, filesystemFlags: ignoring))
        #expect(!SocketSecurity.isOwnerOnlyDirectory(directory, filesystemFlags: { _ in nil }), "unreadable fails closed")
        let path = directory + "/e.sock"
        let logged = Lines()
        let server = serverWithWideSocket(.notSupported, at: path, logged: logged)
        server.filesystemFlags = ignoring
        #expect(throws: EventServer.Failure.self) { try server.start() }
        #expect(send("{}", to: path) == nil)
        #expect(logged.values.isEmpty)
    }

    // MARK: Every connection is checked for the owner's uid, whatever the filesystem allows

    @Test func aConnectionFromAnotherUserIsClosedUnreadAndOwnersAreStillServed() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let delivered = DispatchSemaphore(value: 0)
        let handled = Counter()
        let server = EventServer(path: path) { _ in
            handled.increment()
            delivered.signal()
        }
        let peer = PeerUID(getuid() &+ 1)
        let checked = Counter()
        let rejected = DispatchSemaphore(value: 0)
        server.peerUID = { _ in
            checked.increment()
            return peer.value
        }
        server.afterRejectingPeer = { rejected.signal() }
        server.readTimeout = neverTimesOut
        try server.start()
        defer { server.stop() }
        // The write comes only after the server has closed the connection, so it meets a closed peer (EPIPE
        // or ECONNRESET, both fine here) on every run, not only when the server wins a race.
        #expect(send("{\"v\":1}", to: path) { rejected.wait() } != nil, "it connected")
        #expect(checked.value == 1)
        #expect(handled.value == 0, "another uid's event is dropped")
        peer.value = getuid()
        try #require(send("{\"v\":1}", to: path) == true)
        delivered.wait()  // the owner is served
    }

    @Test func aConnectionWhosePeerCannotBeIdentifiedIsClosedUnread() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let handled = Counter()
        let server = EventServer(path: path) { _ in handled.increment() }
        let checked = Counter()
        let rejected = DispatchSemaphore(value: 0)
        server.peerUID = { _ in
            checked.increment()
            return nil
        }
        server.afterRejectingPeer = { rejected.signal() }
        server.readTimeout = neverTimesOut
        try server.start()
        defer { server.stop() }
        // The write comes only after the server has closed the connection, so it meets a closed peer (EPIPE
        // or ECONNRESET, both fine here) on every run, not only when the server wins a race.
        #expect(send("{\"v\":1}", to: path) { rejected.wait() } != nil, "it connected")
        #expect(checked.value == 1)
        #expect(handled.value == 0)
    }

    @Test func theUidCheckAlsoAppliesWhenTheModeChangeWasUnsupported() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let delivered = DispatchSemaphore(value: 0)
        let handled = Counter()
        let server = serverWithWideSocket(.notSupported, at: path, logged: Lines()) { _ in
            handled.increment()
            delivered.signal()
        }
        let peer = PeerUID(getuid() &+ 1)
        let rejected = DispatchSemaphore(value: 0)
        server.peerUID = { _ in peer.value }
        server.afterRejectingPeer = { rejected.signal() }
        server.readTimeout = neverTimesOut
        try server.start()
        defer { server.stop() }
        // The write comes only after the server has closed the connection, so it meets a closed peer (EPIPE
        // or ECONNRESET, both fine here) on every run, not only when the server wins a race.
        #expect(send("{\"v\":1}", to: path) { rejected.wait() } != nil, "it connected")
        #expect(handled.value == 0)
        peer.value = getuid()
        try #require(send("{\"v\":1}", to: path) == true)
        delivered.wait()  // the owner is served
    }

    @Test func aDirectoryThatIsALinkIsNotOwnerOnly() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(SocketSecurity.isOwnerOnlyDirectory(directory))
        #expect(!SocketSecurity.isOwnerOnlyDirectory(directory + "/missing"))
        #expect(symlink(directory, directory + "/link") == 0)
        #expect(!SocketSecurity.isOwnerOnlyDirectory(directory + "/link"))
        #expect(chmod(directory, 0o710) == 0)
        #expect(!SocketSecurity.isOwnerOnlyDirectory(directory))
    }

    @Test func theStrictCheckDecisionServerUsesStillFailsWhenTheModeChangeIsUnsupported() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        // The strict check takes no leniency: an unsupported change fails even in an owner-only directory.
        #expect(chmod(directory, 0o700) == 0)
        #expect(throws: SocketSecurity.Failure.self) {
            try SocketSecurity.narrowAndVerify(directory + "/d.sock", chmod: { _, _ in errno = ENOTSUP; return -1 })
        }
    }

    // MARK: A strict check refuses a socket that is still wider than owner-only

    @Test func theStrictCheckFailsWhenTheModeChangeReportsSuccessButTheSocketStaysWide() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let listener = try bindSocket(at: path, mode: 0o666)
        defer { close(listener) }
        let asked = Box()
        do {
            _ = try SocketSecurity.narrowAndVerify(path, chmod: { _, mode in
                asked.set(mode)
                return 0
            })
            Issue.record("a socket left at 0666 passed the check")
        } catch let failure as SocketSecurity.Failure {
            #expect(failure.call == "path")
        }
        #expect(asked.value == 0o600, "the narrowing was asked for")
        #expect(fileMode(path).map { $0 & 0o777 } == 0o666, "the stub changed nothing")
    }

    @Test(arguments: [mode_t(0o640), 0o604, 0o660, 0o666])
    func theStrictCheckFailsForAnyGroupOrOtherBit(_ wide: mode_t) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let listener = try bindSocket(at: path, mode: wide)
        defer { close(listener) }
        #expect(throws: SocketSecurity.Failure.self) {
            try SocketSecurity.narrowAndVerify(path, chmod: { _, _ in 0 })
        }
    }

    @Test func theStrictCheckNarrowsAWideSocketAndReturnsItsIdentity() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/d.sock"
        let listener = try bindSocket(at: path, mode: 0o666)
        defer { close(listener) }
        let identity = try SocketSecurity.narrowAndVerify(path)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o600)
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(identity.dev == info.st_dev && identity.ino == info.st_ino)
        // Already owner-only, with a stub that changes nothing: still accepted.
        _ = try SocketSecurity.narrowAndVerify(path, chmod: { _, _ in 0 })
    }

    // MARK: A silent or oversized client cannot hold up or flood the read queue

    @Test func theReadLimitsKeepTheirDocumentedDefaults() {
        let server = EventServer(path: "/tmp/unused.sock") { _ in }
        #expect(server.readTimeout == 2)
        #expect(server.maxPayload == 8_000_000)
    }

    @Test(arguments: [
        (2.0, 2, 0), (0.25, 0, 250_000), (2.5, 2, 500_000), (0.000_001, 0, 1), (1.999_999_9, 2, 0),
    ] as [(TimeInterval, Int, Int32)])
    func theReceiveTimeoutIsTheValueAsSecondsAndMicroseconds(seconds: TimeInterval, secs: Int, micros: Int32) {
        let value = EventServer.receiveTimeout(seconds)
        #expect(value.tv_sec == secs)
        #expect(value.tv_usec == micros)
    }

    @Test(arguments: [0, -1, -0.5, 1e-9, -TimeInterval.infinity, TimeInterval.nan, 1e300, TimeInterval.infinity,
                      TimeInterval.greatestFiniteMagnitude, 86_400, 86_401])
    func noValueCanTurnTheReceiveTimeoutOffOrBreakTheTimeval(seconds: TimeInterval) {
        let value = EventServer.receiveTimeout(seconds)
        #expect(value.tv_usec >= 0 && value.tv_usec < 1_000_000)
        #expect(value.tv_sec >= 0 && value.tv_sec <= 86_400, "no overflow, and no more than a day")
        #expect(value.tv_sec > 0 || value.tv_usec > 0, "never {0, 0}, which the kernel reads as no timeout")
    }

    @Test func tooSmallAndTooLargeValuesClampToTheEnds() {
        for tooSmall in [0, -1, 1e-9, TimeInterval.nan, -TimeInterval.infinity] {
            let value = EventServer.receiveTimeout(tooSmall)
            #expect(value.tv_sec == 0 && value.tv_usec == 1)
        }
        for tooLarge in [86_401, 1e300, TimeInterval.infinity] {
            let value = EventServer.receiveTimeout(tooLarge)
            #expect(value.tv_sec == 86_400 && value.tv_usec == 0)
        }
    }

    @Test func aClientThatConnectsAndSendsNothingDoesNotBlockTheNextEvent() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let server = EventServer(path: path) { received.add($0) }
        // The timeout is read as each connection is accepted. The silent client, accepted first, gets a short
        // one, which is what is under test; the client behind it gets one that cannot fire, so a sender held
        // off the CPU after it connects is never cut off.
        let accepted = Counter()
        server.afterAccept = { [unowned server] _ in
            server.readTimeout = accepted.value == 0 ? 0.05 : neverTimesOut
            accepted.increment()
        }
        try server.start()
        defer { server.stop() }
        let silent = try #require(connect(to: path), "the silent client connected")
        defer { close(silent) }
        // Reads are serial, so without a receive timeout this event waits behind the silent client for good.
        try #require(send("{\"n\":2}", to: path) == true)
        received.wait(count: 1)  // the event behind the silent client, delivered while it was still connected
        #expect(received.numbers == [2])
        // The server hung up on the silent client rather than waiting on it: end of file, not a pending read.
        var pending = pollfd(fd: silent, events: Int16(POLLIN), revents: 0)
        let hungUp = poll(&pending, 1, 0) == 1
        #expect(hungUp, "the silent client was closed by the server")
        var byte: UInt8 = 0
        // Only a readable descriptor is read: a still-open one would block here for good.
        if hungUp { #expect(read(silent, &byte, 1) == 0) }
    }

    @Test func aPayloadOverTheCapIsDroppedAndTheEventsAroundItAreDelivered() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let server = EventServer(path: path) { received.add($0) }
        server.maxPayload = 1024
        server.readTimeout = neverTimesOut
        try server.start()
        defer { server.stop() }
        func event(_ n: Int, padding: Int) -> String {
            "{\"n\":\(n),\"pad\":\"" + String(repeating: "a", count: padding) + "\"}"
        }
        try #require(send(event(1, padding: 500), to: path) == true)
        // Far past the cap plus one read buffer, so what the server keeps is cut off mid-object. The server
        // closes on the client part-way through, so the client's write may report that.
        _ = send(event(2, padding: 300_000), to: path)
        try #require(send(event(3, padding: 500), to: path) == true)
        // Connections are read in order, so once the third is delivered the second has been dealt with.
        received.wait(count: 2)
        #expect(received.numbers == [1, 3])
    }

    // MARK: Bounded concurrent I/O, flow control, deadlines, teardown, and serial fallback

    @Test func bufferBudgetMatchesDefaultsAndClampsLoweredOrInvalidLimits() {
        let defaults = EventServer.bufferBudget(maxPayload: 8_000_000, maxRawBytes: 16_000_002)
        #expect(defaults.effectiveMaxPayload == 8_000_000)
        #expect(defaults.headReserve == 8_000_001)
        #expect(defaults.effectiveMaxRawBytes == 16_000_002)
        #expect(defaults.nonHeadAcceptCeiling == 8_000_001)

        let lowered = EventServer.bufferBudget(maxPayload: 1024, maxRawBytes: 100)
        #expect(lowered.effectiveMaxPayload == 1024)
        #expect(lowered.headReserve == 1025)
        #expect(lowered.effectiveMaxRawBytes == 2050)
        #expect(lowered.nonHeadAcceptCeiling == 1025)

        let raised = EventServer.bufferBudget(maxPayload: 10_000_000, maxRawBytes: 16_000_002)
        #expect(raised.headReserve == 10_000_001)
        #expect(raised.effectiveMaxRawBytes == 20_000_002)
        #expect(raised.nonHeadAcceptCeiling == 10_000_001)

        for invalidPayload in [0, -1, -10_000] {
            let clamped = EventServer.bufferBudget(maxPayload: invalidPayload, maxRawBytes: -5)
            #expect(clamped.effectiveMaxPayload == 1)
            #expect(clamped.headReserve == 2)
            #expect(clamped.effectiveMaxRawBytes == 4)
            #expect(clamped.nonHeadAcceptCeiling == 2)
        }

        let extreme = EventServer.bufferBudget(maxPayload: Int.max, maxRawBytes: 0)
        #expect(extreme.headReserve == extreme.effectiveMaxPayload + 1)
        #expect(extreme.nonHeadAcceptCeiling == extreme.headReserve)
    }

    @Test func exactMaxPayloadBytesIsAcceptedAndOneByteOverIsDropped() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let server = EventServer(path: path) { received.add($0) }
        server.maxPayload = 128
        server.deadline = { _, _, _ in {} }
        try server.start()
        defer { server.stop() }

        let exact = paddedJSON(number: 1, exactBytes: 128)
        let over = paddedJSON(number: 2, exactBytes: 129)
        #expect(exact.utf8.count == 128)
        #expect(over.utf8.count == 129)

        try #require(send(exact, to: path) == true)
        _ = send(over, to: path)
        try #require(send("{\"n\":3}", to: path) == true)
        received.wait(count: 2)
        #expect(received.numbers == [1, 3])
    }

    @Test func acceptAllPausesWithinABurstOfFortyClientsAndDeliversAllInOrder() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let monitor = FlowMonitor()
        let server = EventServer(path: path) { received.add($0) }
        server.maxConcurrentConnections = 16
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()
        defer { server.stop() }

        let blocker = try #require(connect(to: path))
        defer { close(blocker) }
        monitor.wait { $0.inFlight == 1 }

        for i in 1...40 {
            try #require(send("{\"n\":\(i)}", to: path) == true)
        }
        monitor.wait { $0.acceptPaused && $0.inFlight == 16 }
        #expect(monitor.maxInFlight == 16)
        #expect(monitor.sawAcceptPaused)

        try writeAll("{\"n\":0}", to: blocker)
        _ = shutdown(blocker, SHUT_WR)

        received.wait(count: 41)
        #expect(received.numbers == Array(0...40))
        #expect(monitor.maxInFlight <= 16)
    }

    @Test func concurrentBurstOfFifteenSendersDeliversInStrictAcceptOrder() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let monitor = FlowMonitor()
        let server = EventServer(path: path) { received.add($0) }
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()
        defer { server.stop() }

        var clients: [Int32] = []
        defer { clients.forEach { close($0) } }
        for _ in 0..<15 {
            clients.append(try #require(connect(to: path)))
        }
        monitor.wait { $0.inFlight == 15 }

        // Complete clients in reverse accept order to verify strict sequence-ordered delivery.
        for index in stride(from: clients.count - 1, through: 0, by: -1) {
            try writeAll("{\"n\":\(index)}", to: clients[index])
            _ = shutdown(clients[index], SHUT_WR)
        }

        received.wait(count: 15)
        #expect(received.numbers == Array(0..<15))
    }

    @Test(arguments: [15, 40], [false, true])
    @MainActor func deliveryReplayWithApproval(clients: Int, waiterFirst: Bool) async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let replay = DeliveryReplay(in: directory)
        defer { replay.stop() }
        try await replay.start()

        let middle = clients / 2
        var peers: [Int32] = []
        defer { peers.forEach { close($0) } }
        for _ in 0..<clients {
            peers.append(try replay.connectEvent())
        }
        // Finish later senders in reverse order. Leave the permission and final frame in our hands
        // so both approval arrival orders take place before the burst can finish.
        for index in (1..<(clients - 1)).reversed() where index != middle {
            try replay.sendEvent(index, to: peers[index])
        }
        try #require(await approvalEventually {
            let state = replay.server.stateSnapshot
            return state.inFlight == min(clients, replay.server.maxConcurrentConnections) && state.totalRawBytes > 0
        })
        #expect(replay.delivered == [-1])
        try replay.sendEvent(0, to: peers[0])
        try await replay.waitForEvent(middle - 1)

        if !waiterFirst {
            try replay.sendPermission(middle, to: peers[middle])
            try await replay.waitForEvent(middle)
            #expect(replay.phase == .attention)
            #expect(replay.requests.isEmpty)
        }
        let waiter = try replay.sendWaiter()
        defer { close(waiter) }
        let request = try await replay.waitForRequest(from: waiter)
        if waiterFirst {
            #expect(replay.delivered == Array(-1..<middle))
            #expect(replay.phase == .working)
            try replay.sendPermission(middle, to: peers[middle])
        }
        try replay.sendEvent(clients - 1, to: peers[clients - 1])
        try await replay.waitForEvent(clients - 1)
        #expect(replay.server.stateSnapshot.inFlight == 0)
        // All deliveries have been scheduled by the I/O queue. Let any extra callbacks run.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(replay.delivered == Array(-1..<clients))
        #expect(replay.store.sessions.count == clients)
        #expect(replay.store.briefReceiptOrder == UInt64(clients + 1))
        #expect(replay.requests == [request])
        #expect(replay.phase == .attention)

        try #require(replay.wiring.path.localApprovals.decide(request.id, .deny))
        try await replay.expectSingleDenial(on: waiter)
        #expect(!replay.wiring.path.localApprovals.decide(request.id, .deny))
        #expect(replay.requests.isEmpty)
        #expect(replay.offers == 1)
        #expect(replay.phase == .working)
        replay.report(clients: clients, waiterFirst: waiterFirst)
    }

    @Test func oneFrameDecodeBackpressureAndSymmetricFlowControlResumePausedReadersAndAccept() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let monitor = FlowMonitor()
        let decodeCalls = Counter()
        let firstDecodeStarted = DispatchSemaphore(value: 0)
        let releaseFirstDecode = DispatchSemaphore(value: 0)

        let server = EventServer(path: path) { received.add($0) }
        server.maxPayload = 1024
        server.maxRawBytes = 2050
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        server.decodePayload = { data in
            let callIndex = decodeCalls.incrementAndGet()
            if callIndex == 1 {
                firstDecodeStarted.signal()
                releaseFirstDecode.wait()
            }
            return EventServer.defaultDecode(data)
        }
        try server.start()
        defer {
            releaseFirstDecode.signal()
            server.stop()
        }

        let client0 = try #require(connect(to: path))
        let client1 = try #require(connect(to: path))
        let client2 = try #require(connect(to: path))
        defer {
            close(client0)
            close(client1)
            close(client2)
        }
        monitor.wait { $0.inFlight == 3 }

        try writeAll("{\"n\":0}", to: client0)
        _ = shutdown(client0, SHUT_WR)
        firstDecodeStarted.wait()

        // Client 1 completes while client 0 is paused mid-decode; decode backpressure holds client 1 at 1 frame.
        try writeAll(paddedJSON(number: 1, exactBytes: 700), to: client1)
        _ = shutdown(client1, SHUT_WR)
        monitor.wait { $0.totalRawBytes >= 700 && $0.decodePending }
        #expect(decodeCalls.value == 1)

        // Client 2 pushes total raw bytes to nonHeadAcceptCeiling (1025), pausing non-head readers and accept.
        try writeAll(paddedJSON(number: 2, exactBytes: 800), to: client2)
        _ = shutdown(client2, SHUT_WR)
        monitor.wait { $0.acceptPaused && $0.pausedReaderCount >= 1 && $0.totalRawBytes == 1025 }
        #expect(decodeCalls.value == 1)

        // Client 3 queues in the listen backlog while accept is paused.
        try #require(send("{\"n\":3}", to: path) == true)

        // Releasing frame 0 drains head, frees raw bytes, and symmetrically resumes client 2 and accept.
        releaseFirstDecode.signal()
        received.wait(count: 4)
        #expect(received.numbers == [0, 1, 2, 3])
        #expect(decodeCalls.value == 4)
        monitor.wait { $0.inFlight == 0 && $0.totalRawBytes == 0 && !$0.acceptPaused && $0.pausedReaderCount == 0 }
    }

    @Test func headConnectionMakesProgressUsingHeadReserveEvenWhenNonHeadFillsCeiling() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let monitor = FlowMonitor()
        let server = EventServer(path: path) { received.add($0) }
        server.maxPayload = 1024
        server.maxRawBytes = 2050
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()
        defer { server.stop() }

        let head = try #require(connect(to: path))
        let nonHead1 = try #require(connect(to: path))
        let nonHead2 = try #require(connect(to: path))
        defer {
            close(head)
            close(nonHead1)
            close(nonHead2)
        }
        monitor.wait { $0.inFlight == 3 }

        try writeAll(paddedJSON(number: 1, exactBytes: 600), to: nonHead1)
        _ = shutdown(nonHead1, SHUT_WR)
        try writeAll(paddedJSON(number: 2, exactBytes: 600), to: nonHead2)
        _ = shutdown(nonHead2, SHUT_WR)
        monitor.wait { $0.totalRawBytes == 1025 && $0.pausedReaderCount >= 1 && $0.acceptPaused }

        // Head still reads a full maxPayload frame using headReserve without deadlocking.
        try writeAll(paddedJSON(number: 0, exactBytes: 1024), to: head)
        _ = shutdown(head, SHUT_WR)

        received.wait(count: 3)
        #expect(received.numbers == [0, 1, 2])
    }

    @Test func activeReadDeadlineTombstoneUnblocksSubsequentEventsDeterministically() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let held = HeldEventDeadline()
        let server = EventServer(path: path) { received.add($0) }
        server.deadline = held.scheduler
        try server.start()
        defer { server.stop() }

        let silent = try #require(connect(to: path))
        defer { close(silent) }
        held.wait(armedCount: 1)

        try #require(send("{\"n\":2}", to: path) == true)
        held.wait(armedCount: 2)
        held.waitCancelled(index: 1)
        #expect(received.numbers.isEmpty)

        held.fire(index: 0)
        received.wait(count: 1)
        #expect(received.numbers == [2])

        var pending = pollfd(fd: silent, events: Int16(POLLIN), revents: 0)
        let hungUp = poll(&pending, 1, 0) == 1
        #expect(hungUp)
        var byte: UInt8 = 0
        if hungUp { #expect(read(silent, &byte, 1) == 0) }
    }

    @Test func stopWhileAcceptAndClientReadersAreSuspendedCleansUpWithoutCrashing() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let monitor = FlowMonitor()
        let server = EventServer(path: path) { _ in }
        server.maxPayload = 1024
        server.maxRawBytes = 2050
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()

        let head = try #require(connect(to: path))
        let nonHead1 = try #require(connect(to: path))
        let nonHead2 = try #require(connect(to: path))
        defer {
            close(head)
            close(nonHead1)
            close(nonHead2)
        }
        monitor.wait { $0.inFlight == 3 }

        try writeAll(paddedJSON(number: 1, exactBytes: 600), to: nonHead1)
        _ = shutdown(nonHead1, SHUT_WR)
        try writeAll(paddedJSON(number: 2, exactBytes: 600), to: nonHead2)
        _ = shutdown(nonHead2, SHUT_WR)
        monitor.wait { $0.acceptPaused && $0.pausedReaderCount >= 1 }

        server.stop()
        #expect(server.listenerDescriptor == -1)
        #expect(fileMode(path) == nil)
        #expect(server.stateSnapshot.inFlight == 0)
        #expect(server.stateSnapshot.totalRawBytes == 0)
        #expect(connect(to: path) == nil)

        var pending = pollfd(fd: head, events: Int16(POLLIN), revents: 0)
        let hungUp = poll(&pending, 1, 0) == 1
        #expect(hungUp)
        var byte: UInt8 = 0
        if hungUp { #expect(read(head, &byte, 1) == 0) }

        // Idempotent second stop.
        server.stop()
    }

    @Test func stopDoesNotShutDownAnAlreadyCompletedConnectionsDescriptor() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let monitor = FlowMonitor()
        let accepted = AcceptedDescriptorList()
        let shutDown = AcceptedDescriptorList()
        let server = EventServer(path: path) { _ in }
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        server.afterAccept = { accepted.append($0) }
        server.shutdownPeer = { fd in
            shutDown.append(fd)
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        try server.start()
        defer { server.stop() }

        // Keep head open so the completed non-head connection stays buffered in `connections` until `stop()`.
        let head = try #require(connect(to: path))
        defer { close(head) }
        accepted.wait(count: 1)
        let headFD = try #require(accepted.at(0))

        let completed = try #require(connect(to: path))
        defer { close(completed) }
        accepted.wait(count: 2)
        let completedFD = try #require(accepted.at(1))

        try writeAll("{\"n\":1}", to: completed)
        _ = shutdown(completed, SHUT_WR)

        // Peer sees EOF only after the server cancels the read source and closes `completedFD`.
        var eofByte: UInt8 = 0
        #expect(read(completed, &eofByte, 1) == 0)
        monitor.wait { $0.inFlight == 2 && $0.totalRawBytes > 0 }
        #expect(shutDown.all.isEmpty)

        server.stop()

        // Stopping shuts down only the live open head descriptor and never touches the already-closed descriptor.
        #expect(shutDown.all == [headFD])
        #expect(!shutDown.all.contains(completedFD))
        var pending = pollfd(fd: head, events: Int16(POLLIN), revents: 0)
        let hungUp = poll(&pending, 1, 0) == 1
        #expect(hungUp)
        if hungUp { #expect(read(head, &eofByte, 1) == 0) }
    }

    @Test func malformedJSONHeadFramesAdvanceDeliveryOrderForSubsequentEvents() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let received = Received()
        let monitor = FlowMonitor()
        let server = EventServer(path: path) { received.add($0) }
        server.deadline = { _, _, _ in {} }
        server.onFlowControlChange = { monitor.record($0) }
        try server.start()
        defer { server.stop() }

        let client0 = try #require(connect(to: path))
        let client1 = try #require(connect(to: path))
        let client2 = try #require(connect(to: path))
        defer {
            close(client0)
            close(client1)
            close(client2)
        }
        monitor.wait { $0.inFlight == 3 }

        try writeAll("{\"n\":42}", to: client2)
        _ = shutdown(client2, SHUT_WR)
        try writeAll("[1,2,3]", to: client1)
        _ = shutdown(client1, SHUT_WR)
        try writeAll("not-valid-json", to: client0)
        _ = shutdown(client0, SHUT_WR)

        received.wait(count: 1)
        #expect(received.numbers == [42])
        monitor.wait { $0.inFlight == 0 && $0.totalRawBytes == 0 && !$0.decodePending }
    }

    @Test func stopLeavesAReplacementFileAtTheSocketPathAlone() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let server = EventServer(path: path) { _ in }
        try server.start()
        unlink(path)
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: path))
        server.stop()
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("replacement".utf8))
    }

    @Test func stopCalledFromInsideAfterAcceptOnTheIOQueueDoesNotDeadlock() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let stopped = DispatchSemaphore(value: 0)
        let server = EventServer(path: path) { _ in }
        server.afterAccept = { [unowned server] _ in
            server.stop()
            stopped.signal()
        }
        try server.start()
        defer { server.stop() }
        let client = try #require(connect(to: path))
        defer { close(client) }
        stopped.wait()
        #expect(server.listenerDescriptor == -1)
    }

    @Test func serialFallbackKillSwitchUsesIsolatedUserDefaultsAndEnforcesCap() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let suiteName = "dev.bellhop.tests.event-server-fallback.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: EventServer.serialFallbackDefaultsKey)

        let path = directory + "/e.sock"
        let received = Received()
        let acceptedFlags = AcceptedFlags()
        let server = EventServer(path: path, defaults: defaults) { received.add($0) }
        server.maxPayload = 1024
        server.readTimeout = neverTimesOut
        server.afterAccept = { fd in
            if acceptedFlags.value == nil { acceptedFlags.record(fcntl(fd, F_GETFD)) }
        }
        try server.start()
        defer { server.stop() }

        #expect(server.stateSnapshot.usingSerialFallback)
        try #require(send(paddedJSON(number: 1, exactBytes: 500), to: path) == true)
        _ = send(paddedJSON(number: 2, exactBytes: 2048), to: path)
        try #require(send(paddedJSON(number: 3, exactBytes: 500), to: path) == true)

        received.wait(count: 2)
        #expect(received.numbers == [1, 3])
        let flags = try #require(acceptedFlags.value)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0)

        server.stop()
        #expect(server.listenerDescriptor == -1)
        #expect(fileMode(path) == nil)
    }
}

@MainActor
private final class DeliveryReplay {
    private static let sessionID = "replay-approval"
    private static let tool = "Bash"
    private static let input = ["command": "printf fixture"]
    private let directory: String
    private let defaults = PrivateDefaults()
    private let observed = ReplayTimings.enabled
    private var timings = ReplayTimings()
    private var connectStarts: [UInt64] = []
    private var acceptedAt: (() -> [UInt64])?
    private var waiterStarted: UInt64?
    private(set) var delivered: [Int] = []
    private(set) var offers = 0
    let store: SessionStore
    let wiring: ApprovalWiring
    lazy var server = makeServer()

    var phase: Phase? { store.sessions[Self.sessionID]?.phase }
    var requests: [LocalRequest] { wiring.coordinator.localRequests }
    private var eventSocket: String { directory + "/e.sock" }
    private var decisionSocket: String { directory + "/d.sock" }

    init(in directory: String) {
        _ = TestEnv.support
        self.directory = directory
        // Leave checkout and title lookup out of the delivery timing.
        store = SessionStore(metadataWork: { _ in })
        store.clock = { at(100) }
        store.exactProcessStartLookup = { _ in nil }
        let clock = ManualScheduler()
        let presence = SettablePresence()
        let phone = PhoneNotifications(secrets: MemorySecretStore(), presence: presence, clock: clock,
                                       makeTransport: { _, _ in FakeRelayTransport() }, audit: { _ in })
        let controls = fakeLocalApproval()
        controls.set(true, .claude)
        var limits = DecisionServer.Limits()
        limits.deadline = { _, _, _ in {} }
        wiring = ApprovalWiring(
            store: store, controls: controls, notifications: phone, presence: presence, clock: clock,
            socketPath: directory + "/d.sock", sleep: { try await clock.sleep($0) },
            randomBytes: { Data(repeating: 1, count: $0) }, limits: limits, audit: { _ in },
            socketStatus: ApprovalSocketStatus())
        wiring.observe(changed: { [weak self] requests in
            guard let self, !requests.isEmpty else { return }
            self.offers += 1
            if let start = self.waiterStarted {
                self.timings.record("delivery.waiter-to-offer", nanoseconds: DispatchTime.now().uptimeNanoseconds - start)
            }
        })
    }

    private func makeServer() -> EventServer {
        let eventServer = EventServer(path: eventSocket, defaults: defaults.defaults) { [weak self] event in
            self?.receive(event)
        }
        eventServer.deadline = { _, _, _ in {} }
        if observed {
            let acceptLock = NSLock()
            var accepts: [UInt64] = []
            eventServer.afterAccept = { _ in
                let accepted = DispatchTime.now().uptimeNanoseconds
                acceptLock.withLock { accepts.append(accepted) }
            }
            acceptedAt = { acceptLock.withLock { Array(accepts.dropFirst()) } }
            eventServer.decodePayload = { bytes in
                let start = DispatchTime.now().uptimeNanoseconds
                guard var decoded = EventServer.defaultDecode(bytes) else { return nil }
                let end = DispatchTime.now().uptimeNanoseconds
                decoded["replayDecodeTiming"] = (start, end)
                return decoded
            }
        }
        return eventServer
    }

    private func receive(_ incoming: [String: Any]) {
        let arrived = observed ? DispatchTime.now().uptimeNanoseconds : 0
        var event = incoming
        guard let index = event.removeValue(forKey: "replayIndex") as? Int else {
            Issue.record("Replay event lost its sequence number")
            return
        }
        let decode = observed ? event.removeValue(forKey: "replayDecodeTiming") as? (UInt64, UInt64) : nil
        let ingestStart = observed ? DispatchTime.now().uptimeNanoseconds : 0
        wiring.ingest(event)
        if let (decodeStart, decodeEnd) = decode, index >= 0 {
            timings.record("delivery.ingest", nanoseconds: DispatchTime.now().uptimeNanoseconds - ingestStart)
            timings.record("delivery.decode", nanoseconds: decodeEnd - decodeStart)
            // Includes the decoder's handoff through the I/O queue and the main-queue wait.
            timings.record("delivery.decode-to-main", nanoseconds: arrived - decodeEnd)
        }
        delivered.append(index)
    }

    func start() async throws {
        try #require(wiring.path.server.isListening)
        try server.start()
        let peer = try #require(connect(to: eventSocket))
        defer { close(peer) }
        try sendEnvelope("UserPromptSubmit", session: Self.sessionID, index: -1, to: peer)
        try await waitForEvent(-1)
        try #require(phase == .working)
    }

    func stop() {
        server.stop()
        wiring.path.server.stop()
        defaults.remove()
    }

    func connectEvent() throws -> Int32 {
        let start = observed ? DispatchTime.now().uptimeNanoseconds : 0
        let peer = try #require(connect(to: eventSocket))
        if observed {
            connectStarts.append(start)
            timings.record("delivery.connect", nanoseconds: DispatchTime.now().uptimeNanoseconds - start)
        }
        return peer
    }

    func sendEvent(_ index: Int, to peer: Int32) throws {
        try sendEnvelope("UserPromptSubmit", session: "replay-\(index)", index: index, to: peer)
    }

    func sendPermission(_ index: Int, to peer: Int32) throws {
        try sendEnvelope("PermissionRequest", session: Self.sessionID, index: index, to: peer,
                         extra: ["tool_name": Self.tool, "tool_input": Self.input])
    }

    private func sendEnvelope(_ name: String, session: String, index: Int, to peer: Int32,
                              extra: [String: Any] = [:]) throws {
        var event = envelope(name, session: session, ts: Double(index + 2), cwd: directory, extra: extra)
        event["replayIndex"] = index
        let bytes = try JSONSerialization.data(withJSONObject: event)
        let start = observed ? DispatchTime.now().uptimeNanoseconds : 0
        try writeAll(String(decoding: bytes, as: UTF8.self), to: peer)
        try #require(shutdown(peer, SHUT_WR) == 0)
        if observed && index >= 0 {
            timings.record("delivery.write", nanoseconds: DispatchTime.now().uptimeNanoseconds - start)
        }
    }

    func waitForEvent(_ index: Int) async throws {
        try #require(await approvalEventually { delivered.contains(index) })
    }

    func sendWaiter() throws -> Int32 {
        let line = ApprovalLines.waiter(tool: Self.tool, input: Self.input, cwd: directory, sid: Self.sessionID)
        if observed { waiterStarted = DispatchTime.now().uptimeNanoseconds }
        let peer = try #require(connect(to: decisionSocket))
        do {
            try writeAll(String(decoding: line, as: UTF8.self) + "\n", to: peer)
            try #require(UnixSocketIO.setNonBlocking(peer, enabled: true))
            return peer
        } catch {
            close(peer)
            throw error
        }
    }

    func waitForRequest(from peer: Int32) async throws -> LocalRequest {
        // A refused waiter closes instead of making a request. Surface that failure without timing it out.
        var byte: UInt8 = 0
        try #require(await approvalEventually {
            if !requests.isEmpty { return true }
            let received = recv(peer, &byte, 1, MSG_PEEK)
            return received >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
        })
        let request = try #require(requests.first)
        #expect(request.sessionID == Self.sessionID)
        #expect(request.tool == Self.tool)
        return request
    }

    func expectSingleDenial(on peer: Int32) async throws {
        let expected = Data(DecisionWire.denyLine.utf8)
        var bytes = Data()
        var result: UnixSocketIO.ReadChunkResult?
        try #require(await approvalEventually {
            let read = UnixSocketIO.readAvailableNonBlocking(peer, maxBytes: expected.count + 1 - bytes.count,
                                                             into: &bytes)
            if case .wouldBlock = read { return false }
            result = read
            return true
        })
        guard case .eof = result else {
            Issue.record("The decision socket did not close after one reply")
            return
        }
        #expect(bytes == expected)
    }

    func report(clients: Int, waiterFirst: Bool) {
        guard observed else { return }
        let accepts = acceptedAt?() ?? []
        #expect(connectStarts.count == clients)
        #expect(accepts.count == clients)
        for (index, (start, accepted)) in zip(connectStarts, accepts).enumerated() {
            // The incomplete first frame keeps the initial connections in flight until the fixture releases it.
            let label: StaticString = index < server.maxConcurrentConnections
                ? "delivery.connect-to-accept" : "delivery.connect-to-accept.held"
            timings.record(label, nanoseconds: accepted - start)
        }
        timings.count("delivery.clients", total: clients)
        timings.count("delivery.waiter-first", total: waiterFirst ? 1 : 0)
        timings.count("delivery.events", total: delivered.count - 1)
        timings.count("delivery.offers", total: offers)
        timings.report()
    }
}

/// Binds a socket at `path` and leaves the file at `mode`, as `bind` does before anything narrows it.
/// The caller closes the descriptor.
private func bindSocket(at path: String, mode: mode_t) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw EventServer.Failure(call: "socket", code: errno) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        close(fd)
        throw EventServer.Failure(call: "path", code: ENAMETOOLONG)
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard ok == 0, chmod(path, mode) == 0 else {
        let code = errno
        close(fd)
        throw EventServer.Failure(call: "bind", code: code)
    }
    return fd
}

/// The events the server handed over, readable from the test thread.
private final class Received: @unchecked Sendable {
    private let cond = NSCondition()
    private var events: [[String: Any]] = []

    func add(_ event: [String: Any]) {
        cond.lock()
        events.append(event)
        cond.broadcast()
        cond.unlock()
    }

    var numbers: [Int?] { cond.withLock { events.map { $0["n"] as? Int } } }

    /// Waits until `count` events are in.
    func wait(count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while events.count < count { cond.wait() }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: mode_t?

    var value: mode_t? { lock.withLock { stored } }
    func set(_ new: mode_t) { lock.withLock { stored = new } }

    private var storedDescriptor: Int32?
    var descriptor: Int32? { lock.withLock { storedDescriptor } }
    func setDescriptor(_ new: Int32) { lock.withLock { storedDescriptor = new } }
}

/// The descriptor flags the server's `afterAccept` seam saw on an accepted connection.
private final class AcceptedFlags: @unchecked Sendable {
    private let cond = NSCondition()
    private var stored: Int32?

    var value: Int32? { cond.withLock { stored } }

    func record(_ flags: Int32) {
        cond.lock()
        stored = flags
        cond.broadcast()
        cond.unlock()
    }

    /// Returns once the flags are recorded; throws if the server closes `client` first, which it does for a
    /// connection it cannot accept.
    func wait(closedBy client: Int32) throws {
        try waitForDelivery(cond, peers: [client]) { stored != nil }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    var value: Int { lock.withLock { stored } }
    func increment() { lock.withLock { stored += 1 } }
    func incrementAndGet() -> Int { lock.withLock { stored += 1; return stored } }
}

private func paddedJSON(number: Int, exactBytes: Int) -> String {
    let prefix = "{\"n\":\(number),\"p\":\""
    let suffix = "\"}"
    let padCount = max(0, exactBytes - prefix.utf8.count - suffix.utf8.count)
    return prefix + String(repeating: "a", count: padCount) + suffix
}

private func writeAll(_ text: String, to fd: Int32) throws {
    let bytes = Array(text.utf8)
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress! + offset, bytes.count - offset)
        }
        if written < 0 && errno == EINTR { continue }
        guard written > 0 else { throw EventServer.Failure(call: "write", code: errno) }
        offset += written
    }
}

private final class FlowMonitor: @unchecked Sendable {
    private let cond = NSCondition()
    private var latest = EventServer.StateSnapshot(
        inFlight: 0, totalRawBytes: 0, acceptPaused: false,
        pausedReaderCount: 0, decodePending: false, usingSerialFallback: false
    )
    private var peakInFlight = 0
    private var pausedEver = false

    var maxInFlight: Int { cond.withLock { peakInFlight } }
    var sawAcceptPaused: Bool { cond.withLock { pausedEver } }

    func record(_ snapshot: EventServer.StateSnapshot) {
        cond.lock()
        latest = snapshot
        if snapshot.inFlight > peakInFlight { peakInFlight = snapshot.inFlight }
        if snapshot.acceptPaused { pausedEver = true }
        cond.broadcast()
        cond.unlock()
    }

    func wait(_ predicate: (EventServer.StateSnapshot) -> Bool) {
        cond.lock()
        defer { cond.unlock() }
        while !predicate(latest) { cond.wait() }
    }
}

private final class AcceptedDescriptorList: @unchecked Sendable {
    private let cond = NSCondition()
    private var descriptors: [Int32] = []

    func append(_ fd: Int32) {
        cond.lock()
        descriptors.append(fd)
        cond.broadcast()
        cond.unlock()
    }

    func wait(count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while descriptors.count < count { cond.wait() }
    }

    func at(_ index: Int) -> Int32? {
        cond.withLock { descriptors.indices.contains(index) ? descriptors[index] : nil }
    }

    var all: [Int32] {
        cond.withLock { descriptors }
    }
}

private final class HeldEventDeadline: @unchecked Sendable {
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

    func waitCancelled(index: Int) {
        cond.lock()
        defer { cond.unlock() }
        while entries.count <= index || !entries[index].cancelled { cond.wait() }
    }

    func fire(index: Int) {
        let entry: Entry = cond.withLock { entries[index] }
        entry.queue.async(execute: entry.fire)
    }
}

private final class PeerUID: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: uid_t

    init(_ uid: uid_t) { stored = uid }
    var value: uid_t {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// A real ACL entry: `chmod +a "everyone allow read"`.
private func grantEveryoneRead(on directory: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = ["+a", "everyone allow list", directory]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw EventServer.Failure(call: "chmod +a", code: process.terminationStatus) }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var values: [String] { lock.withLock { stored } }
    func add(_ line: String) { lock.withLock { stored.append(line) } }
}

import Darwin
import Foundation
import Testing
@testable import Bellhop

// The hook's event socket: owner-only, never created or changed through a link, and not listening
// unless what is at the path is the socket it just bound.

private let hangGuard: TimeInterval = 60

private func makeTempDirectory() throws -> String {
    // `/tmp`, not `TMPDIR`: a socket path must fit `sun_path` (about 100 bytes).
    var template = Array("/tmp/es-XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw EventServer.Failure(call: "mkdtemp", code: errno) }
    return String(cString: template)
}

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

@Suite(.serialized, .timeLimit(.minutes(2))) struct EventServerTests {
    @Test func theSocketIsOwnerOnlyAndDeliversAnEvent() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/e.sock"
        let got = DispatchSemaphore(value: 0)
        let server = EventServer(path: path) { _ in got.signal() }
        try server.start()
        #expect(fileMode(path).map { $0 & S_IFMT } == S_IFSOCK)
        #expect(fileMode(path).map { $0 & 0o777 } == 0o600)
        #expect(send("{\"v\":1}", to: path) == true)
        #expect(got.wait(timeout: .now() + hangGuard) == .success)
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

    // MARK: A filesystem that cannot change the mode (B3)

    @Test(arguments: ModeChange.allCases)
    func anUnsupportedModeChangeInAnOwnerOnlyDirectoryStillListensAndLogsOnce(_ change: ModeChange) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(chmod(directory, 0o700) == 0)
        let path = directory + "/e.sock"
        let logged = Lines()
        let server = serverWithWideSocket(change, at: path, logged: logged)
        try server.start()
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
        try server.start()
        // The write comes only after the server has closed the connection, so it meets a closed peer (EPIPE
        // or ECONNRESET, both fine here) on every run, not only when the server wins a race.
        var closedFirst = false
        #expect(send("{\"v\":1}", to: path) {
            closedFirst = rejected.wait(timeout: .now() + hangGuard) == .success
        } != nil, "it connected")
        #expect(closedFirst, "the connection was checked and closed before the client wrote")
        #expect(checked.value == 1)
        #expect(handled.value == 0, "another uid's event is dropped")
        peer.value = getuid()
        #expect(send("{\"v\":1}", to: path) == true)
        #expect(delivered.wait(timeout: .now() + hangGuard) == .success, "the owner is served")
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
        try server.start()
        // The write comes only after the server has closed the connection, so it meets a closed peer (EPIPE
        // or ECONNRESET, both fine here) on every run, not only when the server wins a race.
        var closedFirst = false
        #expect(send("{\"v\":1}", to: path) {
            closedFirst = rejected.wait(timeout: .now() + hangGuard) == .success
        } != nil, "it connected")
        #expect(closedFirst, "the connection was checked and closed before the client wrote")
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
        try server.start()
        // The write comes only after the server has closed the connection, so it meets a closed peer (EPIPE
        // or ECONNRESET, both fine here) on every run, not only when the server wins a race.
        var closedFirst = false
        #expect(send("{\"v\":1}", to: path) {
            closedFirst = rejected.wait(timeout: .now() + hangGuard) == .success
        } != nil, "it connected")
        #expect(closedFirst, "the connection was checked and closed before the client wrote")
        #expect(handled.value == 0)
        peer.value = getuid()
        #expect(send("{\"v\":1}", to: path) == true)
        #expect(delivered.wait(timeout: .now() + hangGuard) == .success)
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

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    var value: Int { lock.withLock { stored } }
    func increment() { lock.withLock { stored += 1 } }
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

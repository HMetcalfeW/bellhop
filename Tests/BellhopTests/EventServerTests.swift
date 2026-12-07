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

/// Connects, sends `text`, closes. Nil when nothing listens at `path`.
private func send(_ text: String, to path: String) -> Bool? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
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
    let data = Array(text.utf8)
    return write(fd, data, data.count) == data.count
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
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: mode_t?

    var value: mode_t? { lock.withLock { stored } }
    func set(_ new: mode_t) { lock.withLock { stored = new } }
}

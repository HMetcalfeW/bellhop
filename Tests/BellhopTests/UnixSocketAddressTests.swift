import BellhopSupport
import Darwin
import Foundation
import Testing

/// A directory under `/tmp`, not `TMPDIR`: a socket path must fit `sun_path` (about 100 bytes).
private func shortDirectory() throws -> String {
    var template = Array("/tmp/ua-XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return String(cString: template)
}

private func streamSocket() -> Int32 { socket(AF_UNIX, SOCK_STREAM, 0) }

@Suite struct UnixSocketAddressTests {
    @Test func aPathThatFitsHasAnAddress() {
        #expect(UnixSocketAddress(path: "/tmp/a.sock") != nil)
        #expect(UnixSocketAddress(path: String(repeating: "x", count: UnixSocketAddress.maxPathBytes)) != nil)
    }

    @Test func aPathTooLongForSunPathHasNoAddress() {
        // The terminating NUL has to fit too, so one byte more than the buffer minus one is refused.
        #expect(UnixSocketAddress(path: String(repeating: "x", count: UnixSocketAddress.maxPathBytes + 1)) == nil)
        #expect(UnixSocketAddress(path: String(repeating: "x", count: 4096)) == nil)
    }

    @Test func theLimitIsTheSizeOfSunPathLessItsNul() {
        #expect(UnixSocketAddress.maxPathBytes == MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1)
    }

    @Test func bindThenConnectReachesTheSameSocket() throws {
        let directory = try shortDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let address = try #require(UnixSocketAddress(path: directory + "/s.sock"))

        let listener = streamSocket()
        defer { close(listener) }
        try #require(address.bind(listener) == 0)
        try #require(listen(listener, 1) == 0)

        let client = streamSocket()
        defer { close(client) }
        #expect(address.connect(client) == 0)
        let accepted = accept(listener, nil, nil)
        #expect(accepted >= 0)
        if accepted >= 0 { close(accepted) }
    }

    @Test func aPathOfExactlyTheLimitReachesTheKernelWhole() throws {
        let directory = try shortDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let prefix = directory + "/"
        let path = prefix + String(repeating: "p", count: UnixSocketAddress.maxPathBytes - prefix.utf8.count)
        try #require(path.utf8.count == UnixSocketAddress.maxPathBytes)
        let address = try #require(UnixSocketAddress(path: path))

        let listener = streamSocket()
        defer { close(listener) }
        try #require(address.bind(listener) == 0)
        try #require(listen(listener, 1) == 0)
        // A truncated name would have bound a different file.
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory) == [String(path.dropFirst(prefix.count))])

        let client = streamSocket()
        defer { close(client) }
        #expect(address.connect(client) == 0)
        let accepted = accept(listener, nil, nil)
        #expect(accepted >= 0)
        if accepted >= 0 { close(accepted) }
    }

    @Test func connectingToAPathNobodyListensOnFailsWithTheKernelsError() throws {
        let directory = try shortDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let address = try #require(UnixSocketAddress(path: directory + "/none.sock"))
        let client = streamSocket()
        defer { close(client) }
        let result = address.connect(client)
        let error = errno
        #expect(result == -1)
        #expect(error == ENOENT)
    }

    @Test func bindingAPathThatIsTakenFailsWithAddressInUse() throws {
        let directory = try shortDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let address = try #require(UnixSocketAddress(path: directory + "/s.sock"))
        let first = streamSocket()
        let second = streamSocket()
        defer { close(first); close(second) }
        try #require(address.bind(first) == 0)
        let result = address.bind(second)
        let error = errno
        #expect(result == -1)
        #expect(error == EADDRINUSE)
    }
}

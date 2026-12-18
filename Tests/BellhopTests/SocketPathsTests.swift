import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

@Suite struct SocketPathsTests {
    @Test func socketNamesMatchExpectedFilenames() {
        #expect(SocketPaths.eventSocketName == "bellhop.sock")
        #expect(SocketPaths.externalSocketName == "external.sock")
        #expect(SocketPaths.decisionSocketName == DecisionWire.socketName)
        #expect(SocketPaths.decisionSocketName == "decide.sock")
    }

    @Test func socketURLsResolveStrictlyInsideTheGivenSupportDirectory() {
        let support = URL(fileURLWithPath: "/tmp/example-support", isDirectory: true)
        #expect(SocketPaths.eventSocket(in: support).path == "/tmp/example-support/bellhop.sock")
        #expect(SocketPaths.externalSocket(in: support).path == "/tmp/example-support/external.sock")
        #expect(SocketPaths.decisionSocket(in: support).path == "/tmp/example-support/decide.sock")
    }

    @Test func socketURLsResolveUnderDistinctExplicitDirectoriesIndependentOfEnvironment() {
        let first = TestEnv.temporaryDirectory.appendingPathComponent("sock-paths-a-\(UUID().uuidString)", isDirectory: true)
        let second = TestEnv.temporaryDirectory.appendingPathComponent("sock-paths-b-\(UUID().uuidString)", isDirectory: true)
        let envHome = ProcessInfo.processInfo.environment["BELLHOP_HOME"]

        for dir in [first, second] {
            let event = SocketPaths.eventSocket(in: dir)
            let external = SocketPaths.externalSocket(in: dir)
            let decision = SocketPaths.decisionSocket(in: dir)
            #expect(event.path == dir.appendingPathComponent("bellhop.sock").path)
            #expect(external.path == dir.appendingPathComponent("external.sock").path)
            #expect(decision.path == dir.appendingPathComponent("decide.sock").path)
            if let envHome, !envHome.isEmpty {
                #expect(!event.path.hasPrefix(envHome + "/Library/Application Support/Bellhop/"))
                #expect(!external.path.hasPrefix(envHome + "/Library/Application Support/Bellhop/"))
                #expect(!decision.path.hasPrefix(envHome + "/Library/Application Support/Bellhop/"))
            }
        }
        #expect(SocketPaths.eventSocket(in: first) != SocketPaths.eventSocket(in: second))
        #expect(SocketPaths.externalSocket(in: first) != SocketPaths.externalSocket(in: second))
        #expect(SocketPaths.decisionSocket(in: first) != SocketPaths.decisionSocket(in: second))
    }

    @Test func appPathsSocketUsesSocketPathsEventSocket() {
        let support = TestEnv.support
        #expect(Paths.socket == SocketPaths.eventSocket(in: support).path)
    }
}

@Suite struct PullRequestEnterpriseURLTests {
    @Test(arguments: [
        ("https://github.com/owner/repo/pull/1", 1, "github.com", nil),
        ("https://ghe.example.com/team/repo/pull/8", 8, "ghe.example.com", nil),
        ("https://ghe.example.com:8443/team/repo/pull/8", 8, "ghe.example.com", 8443),
        ("https://ghe.example.com:443/team/repo/pull/42", 42, "ghe.example.com", 443),
        ("https://ghe.example.com:1/team/repo/pull/2", 2, "ghe.example.com", 1),
        ("https://ghe.example.com:65535/team/repo/pull/99", 99, "ghe.example.com", 65535),
        ("HTTPS://GHE.EXAMPLE.COM:8443/org.1/my_repo-2/pull/12", 12, "GHE.EXAMPLE.COM", 8443),
        ("https://ghe.example.com/org/.github/pull/5", 5, "ghe.example.com", nil),
        ("https://127.0.0.1:8443/org/repo/pull/6", 6, "127.0.0.1", 8443),
        ("https://[2001:db8::1]:8443/org/repo/pull/7", 7, "2001:db8::1", 8443),
        ("https://[::1]:8443/owner/repo/pull/8", 8, "::1", 8443),
    ] as [(String, Int, String, Int?)])
    func acceptsValidEnterprisePullRequestURLs(raw: String, number: Int, expectedHost: String, expectedPort: Int?) throws {
        let url = try #require(GitHubURL.enterprisePullRequest(raw, number: number))
        #expect(url.host == expectedHost)
        #expect(url.port == expectedPort)
        #expect(url.absoluteString == raw)
    }

    @Test(arguments: [
        ("", 1),
        ("https://github.com/owner/repo/pull/0", 0),
        ("https://github.com/owner/repo/pull/-1", -1),
        ("http://ghe.example.com/owner/repo/pull/8", 8),
        ("http://ghe.example.com:8443/owner/repo/pull/8", 8),
        ("file:///owner/repo/pull/8", 8),
        ("https:///owner/repo/pull/8", 8),
        ("https://ghe.example.com:0/owner/repo/pull/8", 8),
        ("https://ghe.example.com:65536/owner/repo/pull/8", 8),
        ("https://ghe.example.com:99999/owner/repo/pull/8", 8),
        ("https://ghe.example.com:08443/owner/repo/pull/8", 8),
        ("https://ghe.example.com:/owner/repo/pull/8", 8),
        ("https://ghe.example.com:80:80/owner/repo/pull/8", 8),
        ("https://[2001:db8::1]:/owner/repo/pull/8", 8),
        ("https://[2001:db8::1]:0/owner/repo/pull/8", 8),
        ("https://[]/owner/repo/pull/8", 8),
        ("https://[not-ipv6]/owner/repo/pull/8", 8),
        ("https://[v1.a:b]/owner/repo/pull/8", 8),
        ("https://[::1%25en0]/owner/repo/pull/8", 8),
        ("https://[:::]/owner/repo/pull/8", 8),
        ("https://[::1/owner/repo/pull/8", 8),
        ("https://../owner/repo/pull/8", 8),
        ("https://./owner/repo/pull/8", 8),
        ("https://-ghe.example.com/owner/repo/pull/8", 8),
        ("https://ghe-.example.com/owner/repo/pull/8", 8),
        ("https://ghe..example.com/owner/repo/pull/8", 8),
        ("https://.ghe.example.com/owner/repo/pull/8", 8),
        ("https://ghe.example.com./owner/repo/pull/8", 8),
        ("https://ghe.example.com;evil=1/owner/repo/pull/8", 8),
        ("https://ghe_host.example.com/owner/repo/pull/8", 8),
        ("https://ghe\u{200B}.example.com/owner/repo/pull/8", 8),
        ("https://ghe\u{202E}.example.com/owner/repo/pull/8", 8),
        ("https://999.999.999.999/owner/repo/pull/8", 8),
        ("https://\(String(repeating: "a", count: 64)).example.com/owner/repo/pull/8", 8),
        ("https://\(Array(repeating: String(repeating: "a", count: 50), count: 5).joined(separator: "."))/owner/repo/pull/8", 8),
        ("https://user@ghe.example.com/owner/repo/pull/8", 8),
        ("https://user:pass@ghe.example.com/owner/repo/pull/8", 8),
        ("https://@ghe.example.com/owner/repo/pull/8", 8),
        ("https://ghe.example.com/owner/repo/pull/8?w=1", 8),
        ("https://ghe.example.com/owner/repo/pull/8?", 8),
        ("https://ghe.example.com/owner/repo/pull/8#diff", 8),
        ("https://ghe.example.com/owner/repo/pull/8#", 8),
        ("https://ghe.example.com/owner/repo/pull/9", 8),
        ("https://ghe.example.com/owner/repo/pull/08", 8),
        ("https://ghe.example.com/owner/repo/pull/8/", 8),
        ("https://ghe.example.com/owner/repo/pull/8/files", 8),
        ("https://ghe.example.com/owner/repo/issues/8", 8),
        ("https://ghe.example.com/owner/repo/PULL/8", 8),
        ("https://ghe.example.com//owner/repo/pull/8", 8),
        ("https://ghe.example.com/owner//pull/8", 8),
        ("https://ghe.example.com/./repo/pull/8", 8),
        ("https://ghe.example.com/../repo/pull/8", 8),
        ("https://ghe.example.com/owner/./pull/8", 8),
        ("https://ghe.example.com/owner/../pull/8", 8),
        ("https://ghe.example.com/owner/../repo/pull/8", 8),
        ("https://ghe.example.com/owner\\repo/pull/8", 8),
        ("https://ghe.example.com/%6fwner/repo/pull/8", 8),
        ("https://ghe.example.com/owner/repo/pull/%38", 8),
        ("https://ghe%20.example.com/owner/repo/pull/8", 8),
        (" https://ghe.example.com/owner/repo/pull/8", 8),
        ("https://ghe.example.com/owner/repo/pull/8 ", 8),
        ("https://ghe.example.com/owner/repo/pull/8\n", 8),
        ("https://ghe.example.com/owner/repo/pull/8\r", 8),
        ("https://ghe.example.com/owner/repo/pull/8\u{00}", 8),
        ("https://ghe.example.com/owner/repo/pull/8\u{7F}", 8),
        ("https://ghe.example.com/owner/repo/pull/8\u{85}", 8),
        ("https://ghe.example.com/owner/repo/pull/8\u{2028}", 8),
        ("https://ghe.example.com/owner/repo/pull/8\u{2029}", 8),
        ("https://ghe.example.com/owner/repo/pull/8\u{00A0}", 8),
    ] as [(String, Int)])
    func rejectsMalformedOrUnsafeEnterpriseURLs(raw: String, number: Int) {
        #expect(GitHubURL.enterprisePullRequest(raw, number: number) == nil, "Expected rejection for \(raw)")
    }
}

@Suite struct SocketPathsUnixIOTests {
    @Test func socketDescriptorHelpersApplyFlagsAndReadPeerUID() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            close(pair[0])
            close(pair[1])
        }

        #expect(UnixSocketIO.setCloseOnExec(pair[0]))
        #expect(fcntl(pair[0], F_GETFD) & FD_CLOEXEC != 0)

        #expect(UnixSocketIO.setNoSigPipe(pair[0]))
        var noSigPipe: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, &len) == 0)
        #expect(noSigPipe != 0)

        #expect(UnixSocketIO.setNonBlocking(pair[0], enabled: true))
        #expect(fcntl(pair[0], F_GETFL) & O_NONBLOCK != 0)
        #expect(UnixSocketIO.setNonBlocking(pair[0], enabled: false))
        #expect(fcntl(pair[0], F_GETFL) & O_NONBLOCK == 0)

        #expect(UnixSocketIO.peerEffectiveUID(pair[0]) == getuid())
        #expect(UnixSocketIO.peerEffectiveUID(-1) == nil)
    }

    @Test func readAvailableNonBlockingHandlesEINTRWouldBlockBudgetEOFAndError() {
        var step = 0
        var buf = Data()
        let result = UnixSocketIO.readAvailableNonBlocking(-1, maxBytes: 10, into: &buf, chunkSize: 4) { _, ptr, count in
            step += 1
            switch step {
            case 1:
                errno = EINTR
                return -1
            case 2:
                let bytes = Array("abc".utf8)
                let n = min(count, bytes.count)
                ptr.copyMemory(from: bytes, byteCount: n)
                return n
            case 3:
                errno = EAGAIN
                return -1
            default:
                return 0
            }
        }
        #expect(result == .wouldBlock(bytesRead: 3))
        #expect(String(decoding: buf, as: UTF8.self) == "abc")

        var capBuf = Data()
        let capResult = UnixSocketIO.readAvailableNonBlocking(-1, maxBytes: 4, into: &capBuf, chunkSize: 2) { _, ptr, count in
            let fill = [UInt8](repeating: 0x78, count: count)
            ptr.copyMemory(from: fill, byteCount: count)
            return count
        }
        #expect(capResult == .budgetExhausted(bytesRead: 4))
        #expect(capBuf.count == 4)

        var eofBuf = Data()
        let eofResult = UnixSocketIO.readAvailableNonBlocking(-1, maxBytes: 4, into: &eofBuf) { _, _, _ in 0 }
        #expect(eofResult == .eof(bytesRead: 0))

        var errBuf = Data()
        let errResult = UnixSocketIO.readAvailableNonBlocking(-1, maxBytes: 4, into: &errBuf) { _, _, _ in
            errno = ECONNRESET
            return -1
        }
        #expect(errResult == .error(code: ECONNRESET, bytesRead: 0))

        var zeroBuf = Data()
        let zeroResult = UnixSocketIO.readAvailableNonBlocking(-1, maxBytes: 0, into: &zeroBuf) { _, _, _ in 0 }
        #expect(zeroResult == .budgetExhausted(bytesRead: 0))
    }
}

@Suite struct EventServerHookEnvelopeFilterTests {
    @Test func acceptsHookEnvelopesWithoutTopLevelSchemaKey() {
        #expect(EventServer.acceptsHookEnvelope(["event": ["hook_event_name": "SessionStart"], "ts": 1.0]))
        #expect(EventServer.acceptsHookEnvelope(["kind": "usage", "agent": "claude"]))
        #expect(EventServer.acceptsHookEnvelope([:]))
    }

    @Test func rejectsAnyEnvelopeCarryingTopLevelSchemaKey() {
        #expect(!EventServer.acceptsHookEnvelope(["schema": "bellhop.external.v1", "kind": "snapshot"]))
        #expect(!EventServer.acceptsHookEnvelope(["schema": "bellhop.external.v1", "kind": "usage", "agent": "claude"]))
        #expect(!EventServer.acceptsHookEnvelope(["schema": ""]))
        #expect(!EventServer.acceptsHookEnvelope(["schema": NSNull()]))
    }
}

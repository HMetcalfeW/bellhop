import Foundation
import Testing
@testable import Bellhop

@Suite struct NtfyServerTests {
    private func parts(_ text: String) throws -> URLComponents { try #require(URLComponents(string: text)) }

    @Test(arguments: ["https://ntfy.example", "https://ntfy.example/", "HTTPS://ntfy.example", "https://ntfy.example:8443/base",
                      "https://relay.example/ntfy"])
    func aPlainHTTPSAddressPasses(text: String) throws {
        #expect(NtfyServer.isPlain(try parts(text)))
    }

    @Test(arguments: ["http://ntfy.example", "ftp://ntfy.example", "ntfy.example", "https://", "https:///path",
                      "https://user@ntfy.example", "https://user:pw@ntfy.example", "https://ntfy.example?x=1",
                      "https://ntfy.example#frag"])
    func anythingElseIsRefused(text: String) throws {
        let components = try parts(text)
        #expect(!NtfyServer.isPlain(components))
    }

    @Test func secureNeedsHTTPSAndANonEmptyHost() {
        #expect(NtfyServer.isSecure(scheme: "https", host: "ntfy.example"))
        #expect(NtfyServer.isSecure(scheme: "HTTPS", host: "ntfy.example"))
        #expect(!NtfyServer.isSecure(scheme: "http", host: "ntfy.example"))
        #expect(!NtfyServer.isSecure(scheme: nil, host: "ntfy.example"))
        #expect(!NtfyServer.isSecure(scheme: "https", host: ""))
        #expect(!NtfyServer.isSecure(scheme: "https", host: nil))
    }

    @Test(arguments: [nil, "", "tk_abc123", "!~", "a.b-c"])
    func noTokenOrPrintableASCIIWithoutSpacesPasses(token: String?) {
        #expect(NtfyServer.isValidToken(token))
    }

    @Test(arguments: ["has space", "tab\t", "new\nline", "é", "tok\u{7F}", "tok\u{0}", " "])
    func aTokenWithAnythingElseIsRefused(token: String) {
        #expect(!NtfyServer.isValidToken(token))
    }

    @Test func theTransportAppliesTheSameSchemeRule() {
        #expect((try? NtfyTransport(server: URL(string: "https://ntfy.example")!)) != nil)
        #expect(throws: NtfyError.insecureURL) { try NtfyTransport(server: URL(string: "http://ntfy.example")!) }
        #expect(throws: NtfyError.insecureURL) { try NtfyTransport(server: URL(string: "https://")!) }
    }
}

@Suite struct NtfyLineOpenTests {
    private func line(_ text: String) -> Data { Data(text.utf8) }

    @Test func anOpenEventIsTheStreamBeingUp() {
        #expect(NtfyLine.isOpen(line(#"{"event":"open","id":"x","topic":"t"}"#)))
        #expect(NtfyLine.isOpen(line(#"{"event":"open"}"#)))
    }

    @Test(arguments: [#"{"event":"message","message":"hi"}"#, #"{"event":"keepalive"}"#, #"{"event":"Open"}"#,
                      #"{"event":1}"#, #"{"topic":"t"}"#, "not json", "", #"["open"]"#])
    func anythingElseIsNot(text: String) {
        #expect(!NtfyLine.isOpen(line(text)))
    }

    @Test func aLineOverTheCapIsNotOpenEvenIfItIs() {
        let prefix = #"{"event":"open","pad":""#
        let suffix = #""}"#
        let room = NtfyLine.maxLine - prefix.utf8.count - suffix.utf8.count
        let exact = line(prefix + String(repeating: "a", count: room) + suffix)
        #expect(exact.count == NtfyLine.maxLine)
        #expect(NtfyLine.isOpen(exact))
        #expect(!NtfyLine.isOpen(line(prefix + String(repeating: "a", count: room + 1) + suffix)))
    }

    @Test func theStreamAndTheEventShareOneLineCap() {
        #expect(NtfyLine.maxLine == 4096)
    }
}

@Suite struct RelayPreferenceDefaultsTests {
    @Test func anAbsentAlertMomentIsOnAndAnAbsentApprovalIsOff() {
        #expect(RelayConfig.alertEnabled([:], bucket: "claude", moment: "finished"))
        #expect(!RelayConfig.approvalEnabled([:], bucket: "claude"))
    }

    @Test func storedChoicesWinAndOtherBucketsAreUntouched() {
        let alerts = ["claude": ["finished": false]]
        #expect(!RelayConfig.alertEnabled(alerts, bucket: "claude", moment: "finished"))
        #expect(RelayConfig.alertEnabled(alerts, bucket: "claude", moment: "attention"))
        #expect(RelayConfig.alertEnabled(alerts, bucket: "codex", moment: "finished"))
        #expect(RelayConfig.approvalEnabled(["codex": true], bucket: "codex"))
        #expect(!RelayConfig.approvalEnabled(["codex": true], bucket: "claude"))
    }

    @Test func theConfigAndItsPreferencesAnswerTheSame() {
        var config = RelayConfig(secret: Data(repeating: 5, count: 32))
        config.alerts = ["claude": ["finished": false]]
        config.approval = ["claude": true]
        #expect(!config.alertEnabled(bucket: "claude", moment: "finished"))
        #expect(config.alertEnabled(bucket: "codex", moment: "finished"))
        #expect(config.approvalEnabled(bucket: "claude"))
        #expect(!config.approvalEnabled(bucket: "codex"))
    }
}

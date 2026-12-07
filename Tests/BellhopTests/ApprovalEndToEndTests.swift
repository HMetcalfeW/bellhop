import Darwin
import Foundation
import Testing
@testable import Bellhop

// The hook end to end (docs/plans/bellhop-phone-relay.md 6.5.5). The real `bellhop-hook await`
// runs against a real `DecisionServer` built by the function the app uses (`makeApprovalPath`),
// driven by the R6b fixtures: a fake relay transport and a fake phone. The hook's own peer checks
// all run for real (audit token, executable path, sole-holder scan), with `BELLHOP_APP_PATH`
// naming this test process, which is the one holding the listener.
//
// Nothing here touches the real ~/.claude, ~/.codex, the Keychain or the real support directory:
// the hook gets a temp `BELLHOP_HOME` and the server listens under it. The app is never launched.
// Waits are on events; the 30 s bound in `eventually` is reached only by a failing test.

private let allowOutput =
    #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"# + "\n"
private let denyOutput =
    #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied from your phone (Bellhop)"}}}"#
    + "\n"

/// `bellhop-hook`, built by SwiftPM beside the test bundle (`swift test` builds every product).
private enum HookBinary {
    static var url: URL? {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["BELLHOP_HOOK_BIN"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            candidates.append(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("bellhop-hook"))
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(root.appendingPathComponent(".build/debug/bellhop-hook"))
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

private func ownExecutablePath() -> String {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    return proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
}

/// Polls on the main actor. The long bound is a failure bound: a hook process has to start first.
@MainActor
private func eventually(_ predicate: () -> Bool) async -> Bool {
    for _ in 0..<30_000 {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return predicate()
}

/// One run of the hook. The result is read off the main actor so the server, which answers on the
/// main queue, is never starved by the wait.
private final class HookRun: @unchecked Sendable {
    struct Result {
        let stdout: String
        let status: Int32
    }

    private let task: Task<Result, Never>

    init(binary: URL, arguments: [String], environment: [String: String], stdin: Data) throws {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: stdin)
        try input.fileHandleForWriting.close()
        task = Task.detached {
            let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return Result(stdout: String(decoding: data, as: UTF8.self), status: process.terminationStatus)
        }
    }

    func result() async -> Result { await task.value }
}

@MainActor
private final class Harness {
    let rig: ApprovalRig
    let home: String
    let socket: String
    let path: ApprovalPath

    /// `sun_path` holds about 100 bytes, so the home is short (not `TMPDIR`).
    init(config: RelayConfig? = nil, approval: [String: Bool] = ["claude": true]) throws {
        var template = Array("/tmp/bh-e2e.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw FixtureFailure.refused }
        home = URL(fileURLWithPath: String(cString: template)).path
        socket = home + "/Library/Application Support/Bellhop/decide.sock"
        rig = try ApprovalRig(config: config, approval: approval, start: false)
        let scheduler = rig.scheduler
        let log = rig.log
        path = makeApprovalPath(
            notifications: rig.notifications, presence: rig.presence, clock: scheduler, socketPath: socket,
            sleep: { try await scheduler.sleep($0) }, title: { log.titles[$0] ?? "" },
            audit: { log.audit.append($0) })
    }

    func close() {
        path.server.stop()
        try? FileManager.default.removeItem(atPath: home)
    }

    var socketExists: Bool { FileManager.default.fileExists(atPath: socket) }

    func payload(tool: String = "Edit", input: [String: Any]? = nil) throws -> Data {
        let toolInput = input ?? ["file_path": rig.project + "/a.txt", "old_string": "hello", "new_string": "bye"]
        let object: [String: Any] = [
            "hook_event_name": "PermissionRequest", "session_id": "session-1", "cwd": rig.project,
            "permission_mode": "default", "tool_name": tool, "tool_input": toolInput]
        return try JSONSerialization.data(withJSONObject: object)
    }

    func runHook(arguments: [String] = ["await"], appPath: String? = nil, stdin: Data) throws -> HookRun {
        let binary = try #require(HookBinary.url, "bellhop-hook is not built: run `swift build --product bellhop-hook`")
        // An explicit environment: the hook gets only what it reads, never the caller's.
        let environment = [
            "BELLHOP_HOME": home, "BELLHOP_APP_PATH": appPath ?? ownExecutablePath(),
            "BELLHOP_AWAIT_ALARM": "20", "PATH": "/usr/bin:/bin"]
        return try HookRun(binary: binary, arguments: arguments, environment: environment, stdin: stdin)
    }

    /// Plays the relay up to the point where the phone has the request: stream opened, detail and
    /// alert published.
    func phoneHasRequest() async throws -> FakePhone.Opened {
        try #require(await eventually { !rig.transport.streamCalls.isEmpty }, "the hook's request never arrived")
        rig.transport.emitOpen()
        try #require(await eventually {
            rig.details().count == 1 && !rig.transport.publishes(on: rig.keys.alertTopic).isEmpty
        }, "the request was never published")
        return try #require(rig.details().last)
    }

    func ack(_ rid: String) -> String? { rig.acks().first { $0.rid == rid }?.result }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct ApprovalEndToEndTests {
    // MARK: The phone answers

    @Test func phoneAllowsAndTheHookPrintsAllow() async throws {
        let h = try Harness()
        defer { h.close() }
        #expect(h.path.server.isListening)
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest()
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        let result = await run.result()
        #expect(result.stdout == allowOutput)
        #expect(result.status == 0)
        #expect(await eventually { h.ack(opened.detail.rid) == "applied" })
        #expect(h.rig.log.events(.decisionDelivered).count == 1)
    }

    @Test func phoneDeniesAndTheHookPrintsDeny() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest()
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "deny"))
        let result = await run.result()
        #expect(result.stdout == denyOutput)
        #expect(result.status == 0)
    }

    @Test func aReplySignedByAnotherPhoneIsNoAnswerAndTheRealOneStillWorks() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest()
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow", signer: RelayTestPhone()))
        #expect(await eventually { h.rig.log.reasons(.replyRejected).contains("bad_sig") })
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "deny"))
        let result = await run.result()
        #expect(result.stdout == denyOutput)
    }

    // MARK: No answer

    @Test func noAnswerBeforeExpiryFallsBackAndALateReplyIsIgnored() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest()
        h.rig.scheduler.advance(by: 301)
        let result = await run.result()
        #expect(result.stdout.isEmpty)
        #expect(result.status == 0)
        #expect(await eventually { !h.rig.log.events(.expired).isEmpty })

        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        #expect(await eventually { h.ack(opened.detail.rid) == "late" })
        #expect(h.rig.log.events(.decisionDelivered).isEmpty)
        #expect(h.rig.log.reasons(.replyRejected).contains("replay"))
    }

    @Test func approvalSwitchedOffWhileTheHookWaitsEndsItUnanswered() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest()
        try h.rig.notifications.setApprovalEnabled(false, bucket: "claude")
        let result = await run.result()
        #expect(result.stdout.isEmpty)
        #expect(result.status == 0)
        #expect(await eventually { !h.path.server.isListening })
        #expect(!h.socketExists)

        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        await approvalSettle()
        #expect(h.rig.log.events(.decisionDelivered).isEmpty)
    }

    @Test func aShellCommandIsNeverPublishedAndTheHookFallsBack() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload(tool: "Bash", input: ["command": "ls"]))
        let result = await run.result()
        #expect(result.stdout.isEmpty)
        #expect(result.status == 0)
        #expect(h.rig.transport.published.isEmpty)
        #expect(h.rig.log.reasons(.approvalSkipped).count == 1)
    }

    // MARK: Disarmed, and the peer check

    @Test func approvalOffMeansNoSocketAndTheHookFallsBackAtOnce() async throws {
        let h = try Harness(approval: [:])
        defer { h.close() }
        #expect(!h.path.server.isListening)
        #expect(!h.socketExists)
        let result = await (try h.runHook(stdin: h.payload())).result()
        #expect(result.stdout.isEmpty)
        #expect(result.status == 0)
        #expect(h.rig.transport.streamCalls.isEmpty)
        #expect(h.rig.log.audit.isEmpty)
    }

    @Test func aManualPairingNeverListens() async throws {
        var config = RelayConfig(secret: RelayVectors.secret)
        config.approval = ["claude": true]
        let h = try Harness(config: config)
        defer { h.close() }
        #expect(!h.path.server.isListening)
        #expect(!h.socketExists)
        let result = await (try h.runHook(stdin: h.payload())).result()
        #expect(result.stdout.isEmpty)
        #expect(result.status == 0)
    }

    @Test func aPausedPairingNeverListens() async throws {
        var config = ApprovalRig.qrConfig(FakePhone())
        config.paused = true
        let h = try Harness(config: config)
        defer { h.close() }
        #expect(!h.path.server.isListening)
        #expect(!h.socketExists)
    }

    @Test func armingAndDisarmingStartsAndStopsTheListener() async throws {
        let h = try Harness(approval: [:])
        defer { h.close() }
        #expect(!h.path.server.isListening)
        try h.rig.notifications.setApprovalEnabled(true, bucket: "claude")
        #expect(await eventually { h.path.server.isListening })
        #expect(h.socketExists)
        try h.rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(await eventually { !h.path.server.isListening })
        #expect(!h.socketExists)
    }

    @Test func aHookWhoseAppIsAnotherProgramNeverReachesTheCoordinator() async throws {
        let h = try Harness()
        defer { h.close() }
        let result = await (try h.runHook(appPath: "/bin/ls", stdin: h.payload())).result()
        #expect(result.stdout.isEmpty)
        #expect(result.status == 0)
        await approvalSettle()
        #expect(h.rig.transport.streamCalls.isEmpty)
        #expect(h.rig.log.audit.isEmpty)
    }
}

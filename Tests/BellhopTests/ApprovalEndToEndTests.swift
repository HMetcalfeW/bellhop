import Darwin
import Foundation
import Testing
@testable import Bellhop

// The hook end to end (docs/plans/bellhop-phone-relay.md). The real `bellhop-hook await`
// runs against a real `DecisionServer` built by the function the app uses (`makeApprovalPath`),
// driven by the approval fixtures: a fake relay transport and a fake phone. The hook's own peer checks
// all run for real (audit token, executable path, sole-holder scan), with `BELLHOP_APP_PATH`
// naming this test process, which is the one holding the listener.
//
// Nothing here touches the real ~/.claude, ~/.codex, the Keychain or the real support directory:
// the hook gets a temp `BELLHOP_HOME` and the server listens under it. The app is never launched.
// Waits are on events or on state polled from the main actor, and none has a clock bound. The
// server answers on the main queue, which the full parallel run keeps busy for seconds at a time,
// so no passing run may depend on a short wait. A hook that exits without answering prints
// nothing, so a failing check carries `Harness.fallbackReport`: it shows how far the hook got.

private let allowOutput =
    #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"# + "\n"
private let denyOutput =
    #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied in Bellhop"}}}"#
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

/// One run of the hook. The result is read off the main actor so the server, which answers on the
/// main queue, is never starved by the wait.
private final class HookRun: @unchecked Sendable {
    struct Result {
        let stdout: String
        let status: Int32
    }

    private var task: Task<Result, Never>!
    private let lock = NSLock()
    private var finished: Result?
    private var finishedAt: ContinuousClock.Instant?

    /// When the hook was started. Instants are for the failure report only, never asserted.
    let startedAt = ContinuousClock.now

    /// Set once the hook has exited. A hook that exits before a request arrives has fallen back.
    var exited: Result? { lock.withLock { finished } }

    /// When the hook exited, or nil while it runs.
    var exitedAt: ContinuousClock.Instant? { lock.withLock { finishedAt } }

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
        task = Task.detached { [weak self] in
            let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            let result = Result(stdout: String(decoding: data, as: UTF8.self), status: process.terminationStatus)
            self?.lock.withLock {
                self?.finished = result
                self?.finishedAt = ContinuousClock.now
            }
            return result
        }
    }

    func result() async -> Result { await task.value }
}

/// The connections the server admitted. `beforeStart` runs on the server's queue, so the state is
/// locked.
private final class Admissions: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var latest: ContinuousClock.Instant?

    var count: Int { lock.withLock { total } }
    var lastAt: ContinuousClock.Instant? { lock.withLock { latest } }

    func note() {
        lock.withLock {
            total += 1
            latest = ContinuousClock.now
        }
    }
}

@MainActor
private final class Harness {
    let rig: ApprovalRig
    let home: String
    let socket: String
    let path: ApprovalPath
    let admissions = Admissions()

    private static let socketTail = "/Library/Application Support/Bellhop/decide.sock"

    /// `sun_path` holds 104 bytes, so the home is under the run's temporary directory when the socket
    /// path fits there, which lets the run's cleanup find the holder, and under /tmp when it does not.
    private static func homeTemplate() -> String {
        let name = "/bh-e2e.XXXXXX"
        let run = TestEnv.temporaryDirectory.path
        let base = run.hasSuffix("/") ? String(run.dropLast()) : run
        return (base + name + socketTail).utf8.count < 104 ? base + name : "/tmp" + name
    }

    init(config: RelayConfig? = nil, approval: [String: Bool] = ["claude": true]) throws {
        var template = Array(Self.homeTemplate().utf8CString)
        guard mkdtemp(&template) != nil else { throw FixtureFailure.refused }
        home = URL(fileURLWithPath: String(cString: template)).path
        socket = home + Self.socketTail
        rig = try ApprovalRig(config: config, approval: approval, start: false)
        let scheduler = rig.scheduler
        let log = rig.log
        // These tests are about the hook, the coordinator and the phone, not the read deadline, so it
        // never fires: a hook starved of CPU can need longer than the product's 2 s to write its request
        // line. A hook that dies still closes its end, and a hook that hangs is caught by the run guard.
        var limits = DecisionServer.Limits()
        limits.deadline = { _, _, _ in {} }
        path = makeApprovalPath(
            notifications: rig.notifications, presence: rig.presence, clock: scheduler, socketPath: socket,
            sleep: { try await scheduler.sleep($0) }, limits: limits, title: { log.titles[$0] ?? "" },
            audit: { log.audit.append($0) })
        let admissions = self.admissions
        path.server.beforeStart = { _ in admissions.note() }
    }

    private var helper: Process?

    /// A process, other than this one, listening on the socket path: `python3 -I` as
    /// `scripts/test-hook.sh` does. It keeps listening until `close()`.
    func startHolder() async throws {
        let directory = (socket as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let script = home + "/holder.py"
        let ready = home + "/holder.ready"
        try Data("""
            import os, socket, sys, time
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.bind(sys.argv[1]); s.listen(16)
            open(sys.argv[2], "w").close()
            while True: time.sleep(1)
            """.utf8).write(to: URL(fileURLWithPath: script))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script, socket, ready]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        helper = process
        // A holder that died is the other way this wait ends.
        try #require(
            await approvalEventually { FileManager.default.fileExists(atPath: ready) || !process.isRunning },
            "the holder never listened")
        try #require(FileManager.default.fileExists(atPath: ready), "the holder exited before it listened")
    }

    func close() {
        helper?.terminate()
        helper?.waitUntilExit()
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
            "BELLHOP_HOME": home, "BELLHOP_APP_PATH": appPath ?? ownExecutablePath(), "PATH": "/usr/bin:/bin"]
        return try HookRun(binary: binary, arguments: arguments, environment: environment, stdin: stdin)
    }

    /// What the test saw of one hook run, for the message of a failed check. A hook that exits
    /// without an answer prints nothing, so this is how a failure says where it left: never
    /// connected, left after the peer check, closed by the server's read deadline, refused by the
    /// coordinator, or ended by its own alarm.
    func fallbackReport(_ run: HookRun) -> String {
        func seconds(_ duration: Duration) -> String {
            let parts = duration.components
            return String(format: "%.2f s", Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
        let hook: String
        if let result = run.exited {
            hook = "exited with status \(result.status), \(result.stdout.utf8.count) bytes of stdout"
        } else {
            hook = "still running"
        }
        var parts = ["hook \(hook)"]
        if let exitedAt = run.exitedAt { parts.append("start to exit \(seconds(exitedAt - run.startedAt))") }
        if let exitedAt = run.exitedAt, let admittedAt = admissions.lastAt {
            parts.append("admission to exit \(seconds(exitedAt - admittedAt))")
        }
        let audit = rig.log.audit.map { entry in "\(entry.event)" + (entry.reason.map { "(\($0))" } ?? "") }
        parts.append("connections admitted \(admissions.count)")
        parts.append("audit [\(audit.joined(separator: ", "))]")
        parts.append("streams opened \(rig.transport.streamCalls.count)")
        parts.append("publishes \(rig.transport.published.count)")
        parts.append("listening \(path.server.isListening)")
        parts.append("socket file \(socketExists)")
        return parts.joined(separator: "; ")
    }

    /// Plays the relay up to the point where the phone has the request: stream opened, detail and
    /// alert published. Each wait also ends when the hook exits, which is then reported.
    func phoneHasRequest(from run: HookRun) async throws -> FakePhone.Opened {
        _ = await approvalEventually { !rig.transport.streamCalls.isEmpty || run.exited != nil }
        try #require(!rig.transport.streamCalls.isEmpty,
                     "the hook exited before sending a request: \(fallbackReport(run))")
        rig.transport.emitOpen()
        _ = await approvalEventually {
            (rig.details().count == 1 && !rig.transport.publishes(on: rig.keys.alertTopic).isEmpty)
                || run.exited != nil
        }
        try #require(rig.details().count == 1 && !rig.transport.publishes(on: rig.keys.alertTopic).isEmpty,
                     "the request was never published: \(fallbackReport(run))")
        return try #require(rig.details().last)
    }

    /// A `tail -f` of a file in the run's directory, started through `Run.detached` the way the app starts
    /// children. It runs until `end()` or `terminate()`; its arguments name that directory, so the run's
    /// cleanup finds it if the test is killed.
    @MainActor
    final class Child {
        private(set) var exited = false
        private let handle = Run.Handle()
        private let file: String
        private var waiting: CheckedContinuation<Void, Never>?

        init(in directory: String) throws {
            file = directory + "/child-\(UUID().uuidString).log"
            try Data().write(to: URL(fileURLWithPath: file))
        }

        func start() {
            Run.detached("/usr/bin/tail", ["-f", file], handle: handle) { [self] _, _ in
                exited = true
                waiting?.resume()
                waiting = nil
            }
        }

        /// Stops the child it started, and no other process.
        func terminate() { handle.terminate() }

        func end() async {
            guard !exited else { return }
            await withCheckedContinuation { continuation in
                waiting = continuation
                handle.terminate()
            }
        }
    }

    func ack(_ rid: String) -> String? { rig.acks().first { $0.rid == rid }?.result }
}

@Suite(.serialized) @MainActor
struct ApprovalEndToEndTests {
    // MARK: The fixture

    @Test func theHomeFitsAUnixSocketAndIsUnderTheRunsDirectoryWhenThatIsShort() throws {
        let h = try Harness()
        defer { h.close() }
        #expect(h.socket.utf8.count < 104, "sun_path holds 104 bytes")
        let run = TestEnv.temporaryDirectory.path
        // A short run directory leaves room for the socket path, so the run's cleanup can find the holder.
        if run.utf8.count < 40 { #expect(h.home.hasPrefix(run), "\(h.home) is not under \(run)") }
    }

    // MARK: The phone answers

    @Test func phoneAllowsAndTheHookPrintsAllow() async throws {
        let h = try Harness()
        defer { h.close() }
        #expect(h.path.server.isListening)
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        let result = await run.result()
        #expect(result.stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.admissions.count == 1, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { h.ack(opened.detail.rid) == "applied" })
        #expect(h.rig.log.events(.decisionDelivered).count == 1)
    }

    @Test func phoneDeniesAndTheHookPrintsDeny() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "deny"))
        let result = await run.result()
        #expect(result.stdout == denyOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
    }

    @Test func aReplySignedByAnotherPhoneIsNoAnswerAndTheRealOneStillWorks() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow", signer: RelayTestPhone()))
        #expect(await approvalEventually { h.rig.log.reasons(.replyRejected).contains("bad_sig") })
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "deny"))
        let result = await run.result()
        #expect(result.stdout == denyOutput, "\(h.fallbackReport(run))")
    }

    // MARK: No answer

    @Test func noAnswerBeforeExpiryFallsBackAndALateReplyIsIgnored() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        // The clock moves only once the expiry timer is registered; a jump before that would have the
        // timer start from the advanced time and never come due.
        try #require(await approvalEventually { h.rig.scheduler.sleepRequests.contains(300) })
        h.rig.scheduler.advance(by: 301)
        let result = await run.result()
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { !h.rig.log.events(.expired).isEmpty })

        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        #expect(await approvalEventually { h.ack(opened.detail.rid) == "late" })
        #expect(h.rig.log.events(.decisionDelivered).isEmpty)
        #expect(h.rig.log.reasons(.replyRejected).contains("replay"))
    }

    @Test func approvalSwitchedOffWhileTheHookWaitsEndsItUnanswered() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        try h.rig.notifications.setApprovalEnabled(false, bucket: "claude")
        let result = await run.result()
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { !h.path.server.isListening })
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
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.rig.transport.published.isEmpty)
        #expect(h.rig.log.reasons(.approvalSkipped).count == 1)
    }

    // MARK: Disarmed, and the peer check

    @Test func approvalOffMeansNoSocketAndTheHookFallsBackAtOnce() async throws {
        let h = try Harness(approval: [:])
        defer { h.close() }
        #expect(!h.path.server.isListening)
        #expect(!h.socketExists)
        let run = try h.runHook(stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.admissions.count == 0, "\(h.fallbackReport(run))")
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
        let run = try h.runHook(stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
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
        #expect(await approvalEventually { h.path.server.isListening })
        #expect(h.socketExists)
        try h.rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(await approvalEventually { !h.path.server.isListening })
        #expect(!h.socketExists)
    }

    @Test func aHookWhoseAppIsAnotherProgramNeverReachesTheCoordinator() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(appPath: "/bin/ls", stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        // The accept can follow the hook's exit, so wait for the connection before reading the audit.
        #expect(await approvalEventually { h.admissions.count >= 1 })
        await approvalSettle()
        #expect(h.admissions.count == 1, "\(h.fallbackReport(run))")
        #expect(h.rig.transport.streamCalls.isEmpty, "\(h.fallbackReport(run))")
        #expect(h.rig.log.audit.filter { $0.event != .approvalOn }.isEmpty, "\(h.fallbackReport(run))")
    }

    // MARK: Peer check, second holder and live children

    @Test func aSecondProcessHoldingTheSocketNameMakesTheHookFallBack() async throws {
        let h = try Harness(approval: [:])
        defer { h.close() }
        try await h.startHolder()
        // The server starts after the helper and replaces the file, but the helper still holds a
        // listening socket bound to the same name.
        try h.rig.notifications.setApprovalEnabled(true, bucket: "claude")
        #expect(await approvalEventually { h.path.server.isListening })
        let run = try h.runHook(stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout.isEmpty, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { h.admissions.count >= 1 })
        await approvalSettle()
        #expect(h.admissions.count == 1, "\(h.fallbackReport(run))")
        #expect(h.rig.transport.streamCalls.isEmpty, "\(h.fallbackReport(run))")
        #expect(h.rig.log.audit.filter { $0.event != .approvalOn }.isEmpty, "\(h.fallbackReport(run))")
    }

    @Test func aLiveChildStartedByTheAppDoesNotHoldTheListenerOrTheConnection() async throws {
        let h = try Harness()
        defer { h.close() }
        // One child before the request (it must not hold the listener), one while the hook is
        // connected (it must not hold the accepted connection, or the hook never sees EOF).
        let before = try Harness.Child(in: h.home)
        defer { before.terminate() }
        before.start()
        let run = try h.runHook(stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        let during = try Harness.Child(in: h.home)
        defer { during.terminate() }
        during.start()
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        let result = await run.result()
        #expect(!before.exited)
        #expect(!during.exited)
        #expect(result.stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        await before.end()
        await during.end()
    }

    // MARK: Codex

    @Test func codexAwaitWithApprovalOnForCodexAllows() async throws {
        let h = try Harness(approval: ["codex": true])
        defer { h.close() }
        #expect(h.path.server.isListening)
        let run = try h.runHook(arguments: ["codex-await"], stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        #expect(opened.detail.agent == "Codex")
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        let result = await run.result()
        #expect(result.stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
    }
}

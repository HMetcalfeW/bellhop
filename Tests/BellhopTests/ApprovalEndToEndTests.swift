import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

// The hook end to end. The real `bellhop-hook await`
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

/// The two agents whose hooks wait, with what each one's request and session look like.
enum LocalAgent: CaseIterable, CustomTestStringConvertible {
    case claude, codex

    static let subagent = "w1"

    var arguments: [String] { self == .claude ? ["await"] : ["codex-await"] }
    var bucket: String { self == .claude ? "claude" : "codex" }
    var hookAgent: AgentID { self == .claude ? .claude : .codex }
    var sessionID: String { self == .claude ? "session-1" : codexSessionID }
    /// Seconds the request waits for an answer.
    var expiry: TimeInterval { TimeInterval((self == .claude ? DecisionWire.claude : DecisionWire.codex).expiry) }
    var testDescription: String { bucket }

    /// Codex's rollout for the main thread or a worker; Claude sends none that matters here.
    func thread(worker: Bool) -> String? {
        guard self == .codex else { return nil }
        return worker ? codexWorkerThread : codexMainThread
    }
}

/// One run of the hook. Each pipe is drained on its own thread to avoid blocking the main queue
/// that answers the hook, the cooperative pool, or the other pipe.
private final class HookRun: @unchecked Sendable {
    enum FailureCode: String {
        case initialPeer = "await-initial-peer"
        case requestWrite = "await-request-write"
        case replyRead = "await-reply-read"
        case peerIdentity = "await-reply-peer-identity"
        case missingHolder = "await-reply-missing-holder"
        case extraHolder = "await-reply-extra-holder"
        case replyBody = "await-reply-body"
    }

    enum Diagnostic: Equatable {
        case notRequested, absent, code(FailureCode), captureFailed

        init(capture: Data?, requested: Bool) {
            guard let capture else { self = .captureFailed; return }
            guard !capture.isEmpty else { self = requested ? .absent : .notRequested; return }
            if capture.last == 0x0A,
               let code = FailureCode(rawValue: String(decoding: capture.dropLast(), as: UTF8.self)) {
                self = .code(code)
            } else {
                self = .captureFailed
            }
        }

        var report: String {
            switch self {
            case .notRequested: "await trace not requested"
            case .absent: "no await diagnostic (inconclusive)"
            case .code(let code): code.rawValue
            case .captureFailed: "stderr capture failed"
            }
        }
    }

    struct Result {
        let stdout: String?
        let diagnostic: Diagnostic
        let status: Int32
    }

    private let process: Process
    private let lock = NSLock()
    private var diagnostic: Diagnostic = .captureFailed
    private var finished: Result?
    private var waiters: [CheckedContinuation<Result, Never>] = []
    private var finishedAt: ContinuousClock.Instant?

    /// When the hook was started. Instants are for the failure report only, never asserted.
    let startedAt = ContinuousClock.now

    /// Set once the hook has exited. A hook that exits before a request arrives has fallen back.
    var exited: Result? { lock.withLock { finished } }

    /// When the hook exited, or nil while it runs.
    var exitedAt: ContinuousClock.Instant? { lock.withLock { finishedAt } }

    init(binary: URL, arguments: [String], environment: [String: String], trace: Bool,
         nonblockingStderr: Bool, stdin: Data) throws {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        if nonblockingStderr {
            let writer = errors.fileHandleForWriting.fileDescriptor
            let flags = fcntl(writer, F_GETFL)
            try #require(flags >= 0 && fcntl(writer, F_SETFL, flags | O_NONBLOCK) == 0,
                         "the private stderr pipe could not be made nonblocking")
        }
        var environment = environment
        if trace { environment["BELLHOP_AWAIT_TEST_TRACE"] = "1" }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        self.process = process
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: stdin)
        try input.fileHandleForWriting.close()
        let stderrRead = DispatchGroup()
        stderrRead.enter()
        let stderrReader = Thread { [weak self] in
            let capture = try? (errors.fileHandleForReading.readToEnd() ?? Data())
            if let self {
                self.lock.withLock { self.diagnostic = Diagnostic(capture: capture, requested: trace) }
            }
            stderrRead.leave()
        }
        stderrReader.name = "bellhop.test.hook-stderr"
        stderrReader.start()
        let reader = Thread { [weak self] in
            let stdout = try? String(decoding: output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
            process.waitUntilExit()
            stderrRead.wait()
            self?.finish(stdout: stdout, status: process.terminationStatus)
        }
        reader.name = "bellhop.test.hook-run"
        reader.start()
    }

    private func finish(stdout: String?, status: Int32) {
        let (result, resumed) = lock.withLock {
            let result = Result(stdout: stdout, diagnostic: diagnostic, status: status)
            finished = result
            finishedAt = ContinuousClock.now
            defer { waiters = [] }
            return (result, waiters)
        }
        for waiter in resumed { waiter.resume(returning: result) }
    }

    func result() async -> Result {
        await withCheckedContinuation { continuation in
            let ready: Result? = lock.withLock {
                if finished == nil { waiters.append(continuation) }
                return finished
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// The hook is killed, which is how a user closing the terminal or an agent giving up looks to the app.
    func terminate() { process.terminate() }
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

/// What the app's callbacks were told: every list of local requests, and each decision.
private final class LocalAnswers {
    var lists: [[LocalRequest]] = []
    var decisions: [(request: LocalRequest, decision: ReplyDecision)] = []
}

@MainActor
private final class Harness {
    let rig: ApprovalRig
    let home: String
    let socket: String
    /// The app's own wiring, built by the factory the app uses.
    let wiring: ApprovalWiring
    let socketStatus = ApprovalSocketStatus()
    let path: ApprovalPath
    let admissions = Admissions()
    /// What the app's own wiring is given: the store the session rows live in, and the saved switch.
    let store: SessionStore
    let answers = LocalAnswers()
    private let suite = PrivateDefaults()
    private(set) var controls: LocalApprovalControls
    private var eventTime = 1.0

    private static let socketTail = "/Library/Application Support/Bellhop/decide.sock"

    /// `sun_path` holds 104 bytes, so the home is under the run's temporary directory when the socket
    /// path fits there, which lets the run's cleanup find the holder, and under /tmp when it does not.
    private static func homeTemplate() -> String {
        let name = "/bh-e2e.XXXXXX"
        let run = TestEnv.temporaryDirectory.path
        let base = run.hasSuffix("/") ? String(run.dropLast()) : run
        return (base + name + socketTail).utf8.count < 104 ? base + name : "/tmp" + name
    }

    init(config: RelayConfig? = nil, approval: [String: Bool] = ["claude": true],
         local: Set<AgentID> = [], writeReply: ((Int32, UnsafeRawPointer, Int) -> Int)? = nil) throws {
        _ = TestEnv.support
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
        if let writeReply { limits.write = writeReply }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.clock = { at(1000) }
        self.store = store
        let saved = LocalApprovalControls(defaults: suite.defaults)
        for agent in local { saved.set(true, agent) }
        let answers = self.answers
        wiring = ApprovalWiring(
            store: store, controls: saved, notifications: rig.notifications, presence: rig.presence,
            clock: scheduler, socketPath: socket, sleep: { try await scheduler.sleep($0) }, limits: limits,
            audit: { log.audit.append($0) }, socketStatus: socketStatus)
        wiring.observe(changed: { answers.lists.append($0) }, decided: { answers.decisions.append(($0, $1)) })
        path = wiring.path
        controls = wiring.localApproval
        let admissions = self.admissions
        path.server.beforeStart = { _ in admissions.note() }
    }

    private var helper: Process?

    /// A process, other than this one, listening on the socket path: `python3 -I` as
    /// `scripts/test-hook.sh` does. It keeps listening until `close()`, or until this process is gone:
    /// a run that is killed never gets to `close()`, and the failed `os.kill` then ends the script.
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
            while True:
                os.kill(int(sys.argv[3]), 0)
                time.sleep(0.1)
            """.utf8).write(to: URL(fileURLWithPath: script))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script, socket, ready, "\(getpid())"]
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
        suite.remove()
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

    func runHook(arguments: [String] = ["await"], appPath: String? = ownExecutablePath(), trace: Bool = false,
                 nonblockingStderr: Bool = true, homeOverride: String? = nil, stdin: Data) throws -> HookRun {
        let binary = try #require(HookBinary.url, "bellhop-hook is not built: run `swift build --product bellhop-hook`")
        // An explicit environment: the hook gets only what it reads, never the caller's.
        var environment = ["BELLHOP_HOME": homeOverride ?? home, "PATH": "/usr/bin:/bin"]
        if let appPath { environment["BELLHOP_APP_PATH"] = appPath }
        return try HookRun(binary: binary, arguments: arguments, environment: environment, trace: trace,
                           nonblockingStderr: nonblockingStderr, stdin: stdin)
    }

    /// What the test saw of one hook run, including a recognized trace code when the hook supplied one.
    func fallbackReport(_ run: HookRun) -> String {
        func seconds(_ duration: Duration) -> String {
            let parts = duration.components
            return String(format: "%.2f s", Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
        let hook: String
        if let result = run.exited {
            let stdout = result.stdout.map { "\($0.utf8.count) bytes of stdout" } ?? "stdout read failed"
            hook = "exited with status \(result.status), \(stdout), \(result.diagnostic.report)"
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

    /// A shell started through `Run.detached` the way the app starts children. While this process lives it
    /// runs until `end()` or `terminate()`; its arguments name a file in the run's directory, so the run's
    /// cleanup finds it too.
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
            Run.detached("/bin/sh", ["-c", fixtureWait(), file], handle: handle) { [self] _, _ in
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

    // MARK: Local approval

    /// The request the hook sends for `agent`, as that agent's hook would: Codex adds its rollout path,
    /// and a worker's is not the main thread's. A Claude subagent names itself with `agent_id`.
    func payload(_ agent: LocalAgent, tool: String = "Bash", input: [String: Any]? = nil,
                 worker: Bool = false, long: Bool = false, thread: String? = nil) throws -> Data {
        var object: [String: Any] = [
            "hook_event_name": "PermissionRequest", "session_id": agent.sessionID, "cwd": rig.project,
            "permission_mode": "default", "tool_name": tool,
            "tool_input": input ?? ["command": long ? String(repeating: "a", count: 70_000) : "swift build"]]
        if let thread = thread ?? agent.thread(worker: worker) { object["transcript_path"] = thread }
        if worker, agent == .claude { object["agent_id"] = LocalAgent.subagent }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// The session's own events as the event socket would hand them to the store: a prompt, then the
    /// tool call and its permission request, which put the row in "needs you".
    func ask(_ agent: LocalAgent, tool: String = "Bash", input: [String: Any] = ["command": "swift build"],
             worker: Bool = false, callID: String = "c1") {
        if store.sessions[agent.sessionID] == nil { send(agent, "UserPromptSubmit", ["prompt": "go"]) }
        var shared: [String: Any] = ["tool_name": tool, "tool_input": input]
        if let thread = agent.thread(worker: worker) { shared["transcript_path"] = thread }
        if worker, agent == .claude {
            shared["agent_id"] = LocalAgent.subagent
            shared["agent_type"] = "general-purpose"
        }
        send(agent, "PreToolUse", shared.merging(["tool_use_id": callID]) { $1 })
        send(agent, "PermissionRequest", shared)
    }

    func send(_ agent: LocalAgent, _ name: String, _ extra: [String: Any]) {
        var line = envelope(name, session: agent.sessionID, ts: eventTime, extra: extra)
        line["agent"] = agent.bucket
        eventTime += 1
        store.ingest(line)
    }

    func phase(_ agent: LocalAgent) -> Phase? { store.sessions[agent.sessionID]?.phase }

    /// The hook has asked and the request is on the local list, or the hook has already left.
    func card(from run: HookRun) async throws -> LocalRequest {
        _ = await approvalEventually { !path.coordinator.localRequests.isEmpty || run.exited != nil }
        return try #require(path.coordinator.localRequests.first, "no card: \(fallbackReport(run))")
    }

    /// A hook event as the event socket delivers it: to the coordinator and to the store.
    func event(_ agent: LocalAgent, _ name: String, tool: String? = "Bash", session: String? = nil,
               input: [String: Any]? = ["command": "swift build"], agentID: String? = nil,
               fields: [String: Any] = [:]) {
        var extra = fields
        if let tool { extra["tool_name"] = tool }
        if let input { extra["tool_input"] = input }
        if let agentID { extra["agent_id"] = agentID }
        if let thread = agent.thread(worker: false) { extra["transcript_path"] = thread }
        var line = envelope(name, session: session ?? agent.sessionID, ts: eventTime, extra: extra)
        line["agent"] = agent.bucket
        eventTime += 1
        wiring.ingest(line)
    }

    /// A minimal island, with every seam that could touch the owner's config faked, held by the wiring.
    func attachIsland() -> IslandController {
        let island = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                      taskUsage: tempTaskUsage())
        island.approvalHooks = fakeApprovalHooks()
        island.localApproval = fakeLocalApproval()
        island.runHooks = { _, _ in }
        island.general = fakeGeneralControls()
        wiring.attach(to: island)
        return island
    }

    /// The hook ended with nothing printed, and the app did not tell the store anything was answered.
    /// `storeMoved` is for an end that is itself a store event, which may change the row.
    func expectNoDecision(_ run: HookRun, _ agent: LocalAgent, storeMoved: Bool = false,
                          sourceLocation: SourceLocation = #_sourceLocation) async {
        let result = await run.result()
        #expect(result.stdout == "", "\(fallbackReport(run))", sourceLocation: sourceLocation)
        #expect(result.status == 0, "\(fallbackReport(run))", sourceLocation: sourceLocation)
        #expect(await approvalEventually { path.coordinator.localRequests.isEmpty }, sourceLocation: sourceLocation)
        #expect(answers.decisions.isEmpty, "the store is told of decisions only", sourceLocation: sourceLocation)
        if !storeMoved { #expect(phase(agent) == .attention, "the row still asks", sourceLocation: sourceLocation) }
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
        let run = try h.runHook(trace: true, stdin: h.payload())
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
        let run = try h.runHook(trace: true, stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "deny"))
        let result = await run.result()
        #expect(result.stdout == denyOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
    }

    @Test func aReplySignedByAnotherPhoneIsNoAnswerAndTheRealOneStillWorks() async throws {
        let h = try Harness()
        defer { h.close() }
        let run = try h.runHook(trace: true, stdin: h.payload())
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
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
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
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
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
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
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
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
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
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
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

    @Test(arguments: [true, false], [true, false])
    func aHookWhoseAppIsAnotherProgramNeverReachesTheCoordinator(_ trace: Bool, _ nonblockingStderr: Bool) async throws {
        let h = try Harness()
        defer { h.close() }
        try #require(h.path.server.isListening, "the temporary server did not start")
        let run = try h.runHook(appPath: "/bin/ls", trace: trace, nonblockingStderr: nonblockingStderr, stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        let expected: HookRun.Diagnostic = if trace {
            nonblockingStderr ? .code(.initialPeer) : .absent
        } else {
            .notRequested
        }
        #expect(result.diagnostic == expected, "\(h.fallbackReport(run))")
        // The accept can follow the hook's exit, so wait for the connection before reading the audit.
        #expect(await approvalEventually { h.admissions.count >= 1 })
        await approvalSettle()
        #expect(h.admissions.count == 1, "\(h.fallbackReport(run))")
        #expect(h.rig.transport.streamCalls.isEmpty, "\(h.fallbackReport(run))")
        #expect(h.rig.log.audit.filter { $0.event != .approvalOn }.isEmpty, "\(h.fallbackReport(run))")
    }

    @Test(arguments: [nil, ""] as [String?])
    func tracingRequiresANonemptyAppOverride(_ appPath: String?) async throws {
        let h = try Harness()
        defer { h.close() }
        try #require(h.path.server.isListening, "the temporary server did not start")
        let run = try h.runHook(appPath: appPath, trace: true, stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .absent, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { h.admissions.count >= 1 }, "\(h.fallbackReport(run))")
        #expect(h.admissions.count == 1, "\(h.fallbackReport(run))")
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
        let run = try h.runHook(trace: true, stdin: h.payload())
        let result = await run.result()
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.initialPeer), "\(h.fallbackReport(run))")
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
        let run = try h.runHook(trace: true, stdin: h.payload())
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
        #expect(result.diagnostic == .absent, "\(h.fallbackReport(run))")
        await before.end()
        await during.end()
    }

    // MARK: Codex

    @Test func codexAwaitWithApprovalOnForCodexAllows() async throws {
        let h = try Harness(approval: ["codex": true])
        defer { h.close() }
        #expect(h.path.server.isListening)
        let run = try h.runHook(arguments: ["codex-await"], trace: true, stdin: h.payload())
        let opened = try await h.phoneHasRequest(from: run)
        #expect(opened.detail.agent == "Codex")
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        let result = await run.result()
        #expect(result.stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
    }
}

// MARK: - Allow and Deny in the notch

/// The same hook and the same `makeApprovalPath`, with the island's switch on. The island's own input
/// rules (what counts as a click, which keys decide) are tested with the card; here the answer comes
/// through the seam the island holds, `ApprovalPath.localApprovals`, and the checks are what the
/// waiting hook prints and what the store is told.
@Suite(.serialized) @MainActor
struct LocalApprovalEndToEndTests {
    // MARK: A socket that cannot be opened

    @Test func aSocketThatCannotBeOpenedLeavesThePromptAloneUntilALaterChangeOpensIt() async throws {
        let h = try Harness(approval: [:])
        defer { h.close() }
        let folder = (h.socket as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: (folder as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // A file where the socket's folder belongs, so the real server cannot bind.
        try Data().write(to: URL(fileURLWithPath: folder))
        h.ask(.claude)
        h.controls.set(true, .claude)
        #expect(!h.path.server.isListening && h.socketStatus.failed)
        #expect(h.path.coordinator.socketStatus === h.socketStatus, "the wiring hands on the instance it was given")
        #expect(!ApprovalSocketStatus.app.failed, "and writes no other")
        #expect(h.rig.log.reasons(.relayError) == ["listen_failed"])
        let unheard = try h.runHook(stdin: h.payload(.claude))
        await h.expectNoDecision(unheard, .claude)

        try FileManager.default.removeItem(atPath: folder)
        h.controls.set(false, .claude)
        h.controls.set(true, .claude)
        #expect(h.path.server.isListening && !h.path.coordinator.socketStatus.failed)
        let run = try h.runHook(trace: true, stdin: h.payload(.claude))
        let card = try await h.card(from: run)
        #expect(h.path.localApprovals.decide(card.id, .deny))
        #expect(await run.result().stdout == denyOutput, "\(h.fallbackReport(run))")
    }

    // MARK: An answer

    @Test(arguments: LocalAgent.allCases)
    func allowPrintsTheExactAllowAndTheStoreIsTold(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        #expect(h.phase(agent) == .attention)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        #expect(card.agent == agent.bucket && card.sessionID == agent.sessionID && card.tool == "Bash")
        #expect(h.path.localApprovals.requests().map(\.id) == [card.id])
        #expect(h.path.localApprovals.decide(card.id, .allow))
        let result = await run.result()
        #expect(result.stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .absent, "\(h.fallbackReport(run))")
        #expect(h.answers.decisions.map(\.decision) == [.allow] && h.answers.decisions.first?.request.id == card.id)
        #expect(h.phase(agent) == .working, "the row stops asking at once")
        #expect(h.path.localApprovals.requests().isEmpty)
        #expect(h.rig.log.reasons(.localDecision).count == 1 && h.rig.log.events(.localDecision).first?.decision == "allow")
    }

    @Test(arguments: LocalAgent.allCases)
    func denyPrintsTheExactDenyAndTheStoreIsTold(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        #expect(h.path.localApprovals.decide(card.id, .deny))
        let result = await run.result()
        #expect(result.stdout == denyOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .absent, "\(h.fallbackReport(run))")
        #expect(h.answers.decisions.map(\.decision) == [.deny])
        #expect(h.phase(agent) == .working)
    }

    @Test(arguments: LocalAgent.allCases, [ReplyDecision.allow, .deny])
    func aSecondListenerAfterAdmissionMakesTheHookRefuseTheReply(_ agent: LocalAgent,
                                                                _ choice: ReplyDecision) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        // Unlink only the name. The original listener and the hook's accepted connection stay open.
        try FileManager.default.removeItem(atPath: h.socket)
        try await h.startHolder()
        try #require(h.path.localApprovals.decide(card.id, choice), "\(h.fallbackReport(run))")
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.extraHolder), "\(h.fallbackReport(run))")
        #expect(!h.path.localApprovals.decide(card.id, choice), "the consumed card cannot answer again")
        #expect(h.path.localApprovals.requests().isEmpty)
        #expect(h.answers.decisions.map(\.decision) == [choice] && h.answers.decisions.first?.request.id == card.id)
        #expect(h.rig.log.events(.localDecision).map(\.decision) == [choice.rawValue])

        if agent == .claude {
            #expect(h.phase(agent) == .working, "the store has been told about the island's choice")
            h.event(agent, "Notification", tool: nil, input: nil, fields: [
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"])
            #expect(h.phase(agent) == .attention)
            #expect(h.store.sessions[agent.sessionID]?.attention?.kind == .permission)
            #expect(h.path.localApprovals.requests().isEmpty)
            #expect(h.answers.decisions.count == 1)
        }
    }

    @Test func aRequestThatExceedsTheWireLimitIsReportedBeforeSending() async throws {
        let h = try Harness(approval: [:], local: [.claude])
        defer { h.close() }
        try #require(h.path.server.isListening, "the temporary server did not start")
        // Each field fits the character cap. Together their UTF-8 bytes exceed the request cap.
        let field = String(repeating: "👨‍👩‍👧‍👦", count: 2_600)
        try #require(field.count == 2_600 && 2 * field.utf8.count > DecisionWire.hookLineLimit)
        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "session_id": field, "cwd": field, "tool_name": "Bash"])
        let run = try h.runHook(trace: true, stdin: payload)
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.requestWrite), "\(h.fallbackReport(run))")
        #expect(h.path.localApprovals.requests().isEmpty && h.answers.decisions.isEmpty)
    }

    @Test func aReplyThatCouldNotBeWrittenIsReportedAsAReadFailure() async throws {
        let h = try Harness(approval: [:], local: [.claude], writeReply: { _, _, _ in 0 })
        defer { h.close() }
        h.ask(.claude)
        let run = try h.runHook(trace: true, stdin: h.payload(.claude))
        let card = try await h.card(from: run)
        try #require(h.path.localApprovals.decide(card.id, .deny), "\(h.fallbackReport(run))")
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.replyRead), "\(h.fallbackReport(run))")
    }

    @Test func aChangedExpectedAppPathMakesTheHookRefuseTheReply() async throws {
        let h = try Harness(approval: [:], local: [.claude])
        defer { h.close() }
        let expectedApp = h.home + "/expected-app"
        try FileManager.default.createSymbolicLink(atPath: expectedApp, withDestinationPath: ownExecutablePath())
        h.ask(.claude)
        let run = try h.runHook(appPath: expectedApp, trace: true, stdin: h.payload(.claude))
        let card = try await h.card(from: run)
        try FileManager.default.removeItem(atPath: expectedApp)
        try FileManager.default.createSymbolicLink(atPath: expectedApp, withDestinationPath: "/bin/ls")
        try #require(h.path.localApprovals.decide(card.id, .deny), "\(h.fallbackReport(run))")
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.peerIdentity), "\(h.fallbackReport(run))")
    }

    @Test func aChangedHomeAliasMakesTheExpectedListenerUnobservable() async throws {
        let h = try Harness(approval: [:], local: [.claude])
        defer { h.close() }
        try #require(h.path.server.isListening, "the temporary server did not start")
        // Leave room for the socket's fixed suffix in sun_path even under a long test temp path.
        var template = Array("/tmp/bh-alias.XXXXXX".utf8CString)
        try #require(mkdtemp(&template) != nil, "could not create a short temporary directory")
        let directory = String(cString: template)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let alias = directory + "/home"
        let emptyHome = directory + "/empty"
        try FileManager.default.createDirectory(atPath: emptyHome, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: h.home)

        h.ask(.claude)
        let run = try h.runHook(trace: true, homeOverride: alias, stdin: h.payload(.claude))
        let card = try await h.card(from: run)
        // Retarget the lookup while the original listener and its accepted connection stay open.
        try FileManager.default.removeItem(atPath: alias)
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: emptyHome)
        try #require(h.path.localApprovals.decide(card.id, .deny), "\(h.fallbackReport(run))")
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.missingHolder), "\(h.fallbackReport(run))")
    }

    @Test func aFramedReplyWithAnInvalidBodyIsReportedSeparately() async throws {
        let h = try Harness(approval: [:], local: [.claude], writeReply: { fd, bytes, count in
            // Preserve the frame length so partial writes keep their offsets.
            let invalid = UnsafeRawBufferPointer(start: bytes, count: count).map {
                $0 == UInt8(ascii: "d") ? UInt8(ascii: "x") : $0
            }
            return invalid.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        })
        defer { h.close() }
        h.ask(.claude)
        let run = try h.runHook(trace: true, stdin: h.payload(.claude))
        let card = try await h.card(from: run)
        try #require(h.path.localApprovals.decide(card.id, .deny), "\(h.fallbackReport(run))")
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(result.diagnostic == .code(.replyBody), "\(h.fallbackReport(run))")
    }

    @Test(arguments: LocalAgent.allCases)
    func aDecisionForAnIdThatIsNotWaitingChangesNothing(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        #expect(!h.path.localApprovals.decide(card.id + "x", .allow))
        #expect(!h.path.localApprovals.decide("", .deny))
        await approvalSettle()
        #expect(run.exited == nil && h.answers.decisions.isEmpty && h.path.coordinator.localRequests.count == 1)
        #expect(h.path.localApprovals.decide(card.id, .deny))
        #expect(await run.result().stdout == denyOutput, "\(h.fallbackReport(run))")
        #expect(!h.path.localApprovals.decide(card.id, .allow), "an answered request cannot be answered again")
        #expect(h.answers.decisions.count == 1)
    }

    // MARK: A request that cannot be allowed

    @Test(arguments: LocalAgent.allCases)
    func aRequestThatWasNotShownWholeCannotBeAllowedAndPrintsNothingUntilItEnds(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent, long: true))
        let card = try await h.card(from: run)
        #expect(!card.canAllow)
        #expect(!h.path.localApprovals.decide(card.id, .allow), "allow is refused")
        await approvalSettle()
        #expect(run.exited == nil, "the hook is still waiting and printed nothing")
        #expect(h.answers.decisions.isEmpty && h.path.coordinator.localRequests.count == 1)
        h.path.localApprovals.handBack(agent.sessionID)
        await h.expectNoDecision(run, agent)
    }

    @Test(arguments: LocalAgent.allCases)
    func aRequestThatWasNotShownWholeCanStillBeDenied(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent, long: true))
        let card = try await h.card(from: run)
        #expect(!h.path.localApprovals.decide(card.id, .allow))
        #expect(h.path.localApprovals.decide(card.id, .deny))
        let result = await run.result()
        #expect(result.stdout == denyOutput, "\(h.fallbackReport(run))")
        #expect(result.status == 0)
        #expect(h.answers.decisions.map(\.decision) == [.deny])
    }

    // The parser drops a mark that begins a string, and one of two equal names, so only the hook can
    // tell that something was lost.
    @Test(arguments: LocalAgent.allCases, [false, true])
    func aNameLostInParsingCanOnlyBeDeniedAndIsNeverSentToThePhone(_ agent: LocalAgent, repeated: Bool) async throws {
        let h = try Harness(approval: [agent.bucket: true], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent, tool: "Edit", input: editInput(h))
        var input = editInput(h)
        // A dictionary holds a name once, so a repeat goes in under another name and is renamed in the bytes.
        input[repeated ? "repeat" : "\u{FEFF}old_string"] = "other"
        let payload = String(decoding: try h.payload(agent, tool: "Edit", input: input), as: UTF8.self)
            .replacingOccurrences(of: #""repeat":"#, with: #""old_string":"#)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: Data(payload.utf8))
        let card = try await h.card(from: run)
        try #require(!card.canAllow, "\(h.fallbackReport(run))")
        #expect(!h.path.localApprovals.decide(card.id, .allow), "allow is refused")
        // The phone policy runs off the main queue, so its answer comes before "nothing was sent" means anything.
        _ = await approvalEventually {
            !h.rig.log.events(.approvalSkipped).isEmpty || !h.rig.transport.streamCalls.isEmpty || run.exited != nil
        }
        #expect(h.rig.transport.streamCalls.isEmpty && h.rig.transport.published.isEmpty)
        #expect(h.path.localApprovals.decide(card.id, .deny))
        #expect(await run.result().stdout == denyOutput, "\(h.fallbackReport(run))")
    }

    // MARK: Ends with no decision

    @Test(arguments: LocalAgent.allCases)
    func handingBackPrintsNothingAndLeavesAnotherSessionAlone(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        h.path.localApprovals.handBack("another-session")
        await approvalSettle()
        #expect(run.exited == nil && h.path.coordinator.localRequests.map(\.id) == [card.id], "another session's hand-back")
        h.path.localApprovals.handBack(agent.sessionID)
        await h.expectNoDecision(run, agent)
        #expect(h.rig.log.reasons(.localAnswer) == ["handed_back"])
    }

    @Test(arguments: LocalAgent.allCases, ["PostToolUse", "PostToolUseFailure", "Stop", "StopFailure", "Interrupt",
                                           "UserPromptSubmit", "SessionEnd"])
    func eachEndConditionPrintsNothingAndTheStoreIsNotTold(_ agent: LocalAgent, _ name: String) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        _ = try await h.card(from: run)
        h.event(agent, name)
        await h.expectNoDecision(run, agent, storeMoved: true)
        #expect(h.rig.log.reasons(.localAnswer) == ["session_moved"])
    }

    @Test func aSubagentStoppingEndsOnlyItsOwnRequest() async throws {
        let h = try Harness(approval: [:], local: [.claude])
        defer { h.close() }
        h.ask(.claude, worker: true)
        let run = try h.runHook(arguments: ["await"], stdin: h.payload(.claude, worker: true))
        let card = try await h.card(from: run)
        #expect(card.agentID == LocalAgent.subagent)
        h.event(.claude, "SubagentStop", tool: nil, input: nil, agentID: "someone-else")
        await approvalSettle()
        #expect(run.exited == nil && h.path.coordinator.localRequests.count == 1)
        h.event(.claude, "SubagentStop", tool: nil, input: nil, agentID: LocalAgent.subagent)
        await h.expectNoDecision(run, .claude, storeMoved: true)
    }

    @Test(arguments: LocalAgent.allCases)
    func anEventForAnotherSessionOrToolOrKindEndsNothing(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        h.event(agent, "Stop", session: "another-session")
        h.event(agent, "PostToolUse", tool: "Edit", input: ["file_path": "/x"])
        h.event(agent, "PostToolUse", tool: nil, input: nil)
        h.event(agent, "PreToolUse")
        h.event(agent, "PermissionRequest")
        h.event(agent, "Notification", tool: nil, input: nil)
        h.event(agent, "SubagentStop", tool: nil, input: nil)
        h.wiring.ingest(["event": "not an object"])
        h.wiring.ingest([:])
        await approvalSettle()
        #expect(run.exited == nil && h.path.coordinator.localRequests.map(\.id) == [card.id])
        #expect(h.path.localApprovals.decide(card.id, .allow))
        #expect(await run.result().stdout == allowOutput, "\(h.fallbackReport(run))")
    }

    @Test(arguments: LocalAgent.allCases)
    func expiryPrintsNothingAndTheStoreIsNotTold(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        _ = try await h.card(from: run)
        // The clock moves only once the expiry timer is registered, or the timer would start from the later time.
        try #require(await approvalEventually { h.rig.scheduler.sleepRequests.contains(agent.expiry) })
        h.rig.scheduler.advance(by: agent.expiry + 1)
        await h.expectNoDecision(run, agent)
        #expect(!h.rig.log.events(.expired).isEmpty)
    }

    @Test(arguments: LocalAgent.allCases)
    func theSwitchGoingOffPrintsNothingAndStopsListening(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        #expect(h.path.server.isListening)
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        h.controls.set(false, agent.hookAgent)
        await h.expectNoDecision(run, agent)
        #expect(await approvalEventually { !h.path.server.isListening })
        #expect(!h.socketExists)
        #expect(!h.path.localApprovals.decide(card.id, .allow), "the card is gone for good")
        #expect(h.rig.log.reasons(.localAnswer) == ["switched_off"])
    }

    @Test(arguments: LocalAgent.allCases)
    func theAppSideStoppingPrintsNothing(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        _ = try await h.card(from: run)
        h.path.server.stop()
        let result = await run.result()
        #expect(result.stdout == "", "\(h.fallbackReport(run))")
        #expect(result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.answers.decisions.isEmpty)
    }

    @Test(arguments: LocalAgent.allCases)
    func theHookLeavingTakesTheCardAway(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        _ = try await h.card(from: run)
        run.terminate()
        _ = await run.result()
        #expect(await approvalEventually { h.path.coordinator.localRequests.isEmpty })
        #expect(h.rig.log.reasons(.localAnswer) == ["waiter_gone"])
        #expect(h.answers.decisions.isEmpty && h.phase(agent) == .attention)
    }

    // MARK: Not offered

    @Test(arguments: LocalAgent.allCases)
    func withTheSwitchOffAndNoPairingTheHookCannotConnect(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:])
        defer { h.close() }
        h.ask(agent)
        #expect(!h.path.server.isListening && !h.socketExists)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.admissions.count == 0 && h.rig.log.audit.isEmpty)
        #expect(h.answers.lists.isEmpty && h.phase(agent) == .attention)
    }

    @Test func theSwitchOfTheOtherAgentOffersNothing() async throws {
        let h = try Harness(approval: [:], local: [.claude])
        defer { h.close() }
        h.ask(.codex)
        let run = try h.runHook(arguments: ["codex-await"], stdin: h.payload(.codex))
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { h.admissions.count >= 1 })
        #expect(h.admissions.count == 1, "the hook connected and was turned away: \(h.fallbackReport(run))")
        #expect(h.answers.lists.isEmpty && h.answers.decisions.isEmpty)
    }

    @Test(arguments: LocalAgent.allCases, ["AskUserQuestion", "ExitPlanMode"])
    func anExcludedToolPrintsNothingAndIsNeverListed(_ agent: LocalAgent, _ tool: String) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent, tool: tool, input: ["plan": "x"]))
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.rig.log.reasons(.approvalSkipped).contains("local_interaction_tool"))
        #expect(h.answers.lists.isEmpty && h.answers.decisions.isEmpty)
    }

    @Test(arguments: LocalAgent.allCases)
    func anUnknownSessionPrintsNothingAndIsNeverListed(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        let result = await run.result()
        #expect(result.stdout == "" && result.status == 0, "\(h.fallbackReport(run))")
        #expect(h.rig.log.reasons(.approvalSkipped).contains("local_unknown_session"))
        #expect(h.answers.lists.isEmpty)
    }

    @Test func aSessionOfAnotherAgentIsNotKnown() async throws {
        let h = try Harness(approval: [:], local: [.claude, .codex])
        defer { h.close() }
        h.ask(.claude)
        #expect(h.store.shows(agent: "claude", sessionID: LocalAgent.claude.sessionID))
        #expect(!h.store.shows(agent: "codex", sessionID: LocalAgent.claude.sessionID))
        #expect(!h.store.shows(agent: "claude", sessionID: "nobody"))
    }

    // MARK: Whose request it was

    @Test func aCodexWorkersRequestReachesTheStoreByItsTranscriptPathAndTheMainThreadsStays() async throws {
        let h = try Harness(approval: [:], local: [.codex])
        defer { h.close() }
        h.ask(.codex, input: ["command": "make main"], callID: "m1")
        h.ask(.codex, input: ["command": "make worker"], worker: true, callID: "w1")
        #expect(h.store.sessions[LocalAgent.codex.sessionID]?.attentionFrom == codexWorkerThread)
        let run = try h.runHook(arguments: ["codex-await"], trace: true,
                                stdin: h.payload(.codex, input: ["command": "make worker"], worker: true))
        let card = try await h.card(from: run)
        #expect(card.transcriptPath == codexWorkerThread, "the hook sent the worker's rollout")
        #expect(card.agentID == nil)
        #expect(h.path.localApprovals.decide(card.id, .allow))
        #expect(await run.result().stdout == allowOutput, "\(h.fallbackReport(run))")
        let row = h.store.sessions[LocalAgent.codex.sessionID]
        #expect(row?.phase == .attention && row?.attention?.detail == "make main" && row?.attentionFrom == nil)
    }

    /// A worker whose rollout the store has read keeps its request in its own entry, so the answer has to
    /// reach it there. The row's own request is another thread's and stays.
    @Test(arguments: [true, false])
    func aClassifiedCodexWorkersRequestIsClearedFromTheRowAndTheTreeWhenAnsweredInTheIsland(_ allow: Bool) async throws {
        let h = try Harness(approval: [:], local: [.codex])
        defer { h.close() }
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let worker = "01a24dd4-aaaa-7e70-9908-b12799ef1a05"
        let thread = home.appendingPathComponent("sessions/rollout-\(worker).jsonl")
        try FileManager.default.createDirectory(at: thread.deletingLastPathComponent(), withIntermediateDirectories: true)
        let header: [String: Any] = ["type": "session_meta", "payload": [
            "id": worker, "session_id": codexSessionID, "parent_thread_id": codexSessionID]]
        try (JSONSerialization.data(withJSONObject: header) + Data("\n".utf8)).write(to: thread)
        h.store.codexHome = home

        h.ask(.codex, input: ["command": "make main"], callID: "m1")
        let shared: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "make worker"],
                                     "transcript_path": thread.path]
        h.send(.codex, "PreToolUse", shared.merging(["tool_use_id": "w1"]) { $1 })
        h.send(.codex, "PermissionRequest", shared)
        let id = LocalAgent.codex.sessionID
        #expect(h.store.sessions[id]?.waitingSubagentIDs == [worker], "the worker's request is held in its own entry")
        let run = try h.runHook(arguments: ["codex-await"], trace: true,
                                stdin: h.payload(.codex, input: ["command": "make worker"], worker: true, thread: thread.path))
        let card = try await h.card(from: run)
        #expect(card.transcriptPath == thread.path && card.agentID == nil)

        #expect(h.path.localApprovals.decide(card.id, allow ? .allow : .deny))
        #expect(await run.result().stdout == (allow ? allowOutput : denyOutput), "\(h.fallbackReport(run))")
        let row = h.store.sessions[id]
        #expect(row?.waitingSubagentIDs.isEmpty == true, "the tree no longer shows the worker waiting")
        #expect(row?.phase == .attention && row?.attention?.detail == "make main" && row?.attentionFrom == nil)
        #expect(row?.subagents.map(\.id) == [worker], "the worker itself keeps running")
    }

    @Test func aClaudeSubagentsRequestReachesTheStoreByItsAgentIDAndTheMainAgentsStays() async throws {
        let h = try Harness(approval: [:], local: [.claude])
        defer { h.close() }
        h.ask(.claude, input: ["command": "make main"], callID: "m1")
        h.ask(.claude, input: ["command": "make sub"], worker: true, callID: "w1")
        let run = try h.runHook(arguments: ["await"], trace: true,
                                stdin: h.payload(.claude, input: ["command": "make sub"], worker: true))
        let card = try await h.card(from: run)
        #expect(card.agentID == LocalAgent.subagent && card.transcriptPath == nil)
        #expect(h.path.localApprovals.decide(card.id, .deny))
        #expect(await run.result().stdout == denyOutput, "\(h.fallbackReport(run))")
        let row = h.store.sessions[LocalAgent.claude.sessionID]
        #expect(row?.phase == .attention && row?.attention?.detail == "make main")
    }

    // MARK: Both channels

    @Test(arguments: LocalAgent.allCases)
    func theIslandFirstWinsAndAPhoneReplyAfterItIsLateAndThePhoneIsAnsweredOnce(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [agent.bucket: true], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent, tool: "Edit", input: editInput(h))
        let run = try h.runHook(arguments: agent.arguments, trace: true,
                                stdin: h.payload(agent, tool: "Edit", input: editInput(h)))
        let opened = try await h.phoneHasRequest(from: run)
        let card = try await h.card(from: run)
        #expect(h.path.localApprovals.decide(card.id, .allow))
        let result = await run.result()
        #expect(result.stdout == allowOutput, "the hook prints once: \(h.fallbackReport(run))")
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "deny"))
        #expect(await approvalEventually { h.ack(opened.detail.rid) == "late" })
        #expect(h.rig.log.events(.decisionDelivered).isEmpty)
        #expect(h.answers.decisions.map(\.decision) == [.allow])
    }

    @Test(arguments: LocalAgent.allCases)
    func thePhoneFirstWinsAndTheCardLeavesWithNoAnswerFromTheStore(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [agent.bucket: true], local: [agent.hookAgent])
        defer { h.close() }
        h.ask(agent, tool: "Edit", input: editInput(h))
        let run = try h.runHook(arguments: agent.arguments, trace: true,
                                stdin: h.payload(agent, tool: "Edit", input: editInput(h)))
        let opened = try await h.phoneHasRequest(from: run)
        let card = try await h.card(from: run)
        h.rig.transport.emit(h.rig.phone.reply(opened, decision: "allow"))
        let result = await run.result()
        #expect(result.stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(await approvalEventually { h.path.coordinator.localRequests.isEmpty })
        #expect(!h.path.localApprovals.decide(card.id, .deny), "the card's answer comes too late")
        #expect(h.answers.decisions.isEmpty, "the island decided nothing")
    }

    @Test func aShellCommandIsOfferedInTheIslandAndNeverToThePhone() async throws {
        let h = try Harness(approval: ["claude": true], local: [.claude])
        defer { h.close() }
        h.ask(.claude)
        let run = try h.runHook(arguments: ["await"], trace: true, stdin: h.payload(.claude))
        let card = try await h.card(from: run)
        // The phone policy runs off the main queue and a publish follows the stream's open line, so
        // "nothing was published" proves nothing until the policy has answered.
        let skipped = { h.rig.log.reasons(.approvalSkipped).contains("shell_not_remote") }
        _ = await approvalEventually {
            !h.rig.log.events(.approvalSkipped).isEmpty || !h.rig.transport.streamCalls.isEmpty
        }
        #expect(skipped(), "the phone policy refused the shell command")
        #expect(h.rig.transport.streamCalls.isEmpty, "no reply stream was opened for it")
        #expect(h.rig.transport.published.isEmpty)
        #expect(h.path.localApprovals.decide(card.id, .allow))
        #expect(await run.result().stdout == allowOutput, "\(h.fallbackReport(run))")
    }

    // MARK: The app's own wiring

    @Test(arguments: LocalAgent.allCases)
    func theIslandHoldsTheRequestsAnswersThemAndTheSwitchClosesThem(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        let island = h.attachIsland()
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, trace: true, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        #expect(island.approvals.requests().map(\.id) == [card.id], "the island lists the coordinator's requests")
        #expect(island.ui.approval.open?.id == card.id, "and was told when one arrived")
        try #require(island.approvals.decide(card.id, .allow), "the island answers through the coordinator")
        #expect(await run.result().stdout == allowOutput, "\(h.fallbackReport(run))")
        #expect(island.ui.approval.open == nil, "and when it ended")
        #expect(h.phase(agent) == .working)
    }

    @Test(arguments: LocalAgent.allCases)
    func theIslandsSwitchWritesTellTheCoordinator(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        let island = h.attachIsland()
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        _ = try await h.card(from: run)
        island.localApproval.set(false, agent.hookAgent)
        await h.expectNoDecision(run, agent)
        #expect(island.ui.approval.open == nil)
        #expect(h.rig.log.reasons(.localAnswer) == ["switched_off"])
    }

    @Test(arguments: LocalAgent.allCases)
    func aRowThatIsRemovedTakesItsRequestWithIt(_ agent: LocalAgent) async throws {
        let h = try Harness(approval: [:], local: [agent.hookAgent])
        defer { h.close() }
        let island = h.attachIsland()
        h.ask(agent)
        let run = try h.runHook(arguments: agent.arguments, stdin: h.payload(agent))
        let card = try await h.card(from: run)
        h.store.remove(agent.sessionID)
        await h.expectNoDecision(run, agent, storeMoved: true)
        #expect(h.store.sessions[agent.sessionID] == nil)
        #expect(!island.approvals.decide(card.id, .allow), "the card is not answerable any more")
        #expect(island.ui.approval.open == nil)
        #expect(h.rig.log.reasons(.localAnswer) == ["handed_back"])
    }

    private func editInput(_ h: Harness) -> [String: Any] {
        ["file_path": h.rig.project + "/a.txt", "old_string": "hello", "new_string": "bye"]
    }
}

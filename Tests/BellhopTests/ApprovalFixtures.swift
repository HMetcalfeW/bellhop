import CryptoKit
import Foundation
import Testing
@testable import Bellhop

// Shared fixtures for the approval path. Internal so the end-to-end tests can reuse them.
// Nothing here touches a network, a Keychain, a notification, the real home or the real support
// directory.

// MARK: - Time

/// One manual scheduler backs both the `RelayClock` and the injected `sleep`. Advancing it moves
/// `uptime` and wakes the sleepers that are due, in order. Nothing waits on wall time.
final class ManualScheduler: RelayClock, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let due: TimeInterval
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var current: TimeInterval
    private var sleepers: [Sleeper] = []
    private var requested: [TimeInterval] = []
    private let wallBase: TimeInterval

    init(uptime: TimeInterval = 1000, wall: TimeInterval = 1_796_471_700) {
        current = uptime
        wallBase = wall - uptime
    }

    var uptime: TimeInterval { lock.withLock { current } }
    var now: Date { Date(timeIntervalSince1970: wallBase + uptime) }
    /// The durations that were asked of `sleep`, in order.
    var sleepRequests: [TimeInterval] { lock.withLock { requested } }
    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                requested.append(seconds)
                if seconds <= 0 {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                sleepers.append(Sleeper(id: id, due: current + seconds, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            let cancelled = lock.withLock { () -> Sleeper? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time on and wakes every sleeper that is now due.
    func advance(by seconds: TimeInterval) {
        let due = lock.withLock { () -> [Sleeper] in
            current += seconds
            let ready = sleepers.filter { $0.due <= current }.sorted { $0.due < $1.due }
            sleepers.removeAll { $0.due <= current }
            return ready
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Moves time on and wakes nobody: a timer that has not run yet.
    func jumpWithoutWaking(by seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }
}

// MARK: - Relay

/// A transport that records everything and delivers only what a test yields.
final class FakeRelayTransport: AlertTransport, @unchecked Sendable {
    struct Published {
        let topic: String
        let json: [String: Any]
        var message: String? { json["message"] as? String }
    }

    struct StreamCall: Equatable {
        let topic: String
        let since: String
    }

    private let lock = NSLock()
    private var recorded: [Published] = []
    private var calls: [StreamCall] = []
    private var continuations: [AsyncThrowingStream<Data, Error>.Continuation] = []
    private var ended = 0
    private var failIf: ((Published) -> Bool)?

    var published: [Published] { lock.withLock { recorded } }
    var streamCalls: [StreamCall] { lock.withLock { calls } }
    /// How many streams the consumer has stopped reading.
    var streamsEnded: Int { lock.withLock { ended } }

    func failPublishes(where predicate: ((Published) -> Bool)?) { lock.withLock { failIf = predicate } }

    func publish(topic: String, json: [String: Any]) async throws {
        let item = Published(topic: topic, json: json)
        let fail = lock.withLock { () -> Bool in
            recorded.append(item)
            return failIf?(item) ?? false
        }
        if fail { throw FixtureFailure.refused }
    }

    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        lock.withLock {
            calls.append(StreamCall(topic: topic, since: since))
            continuations.append(continuation)
        }
        continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.ended += 1 } }
        return stream
    }

    /// Yields one raw line to the newest stream.
    func emit(_ line: Data) { _ = lock.withLock { continuations.last }?.yield(line) }
    func emitOpen() { emit(Data(#"{"id":"o1","time":1796471700,"event":"open","topic":"t"}"#.utf8)) }
    func failStream(since: String? = nil) {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation? = lock.withLock {
            if let since, let index = calls.lastIndex(where: { $0.since == since }) { return continuations[index] }
            return since == nil ? continuations.last : nil
        }
        continuation?.finish(throwing: FixtureFailure.refused)
    }
    func endStream() { lock.withLock { continuations.last }?.finish() }

    func publishes(on topic: String) -> [Published] { published.filter { $0.topic == topic } }
}

enum FixtureFailure: Error { case refused }

final class MemorySecretStore: SecretStore {
    var data: Data?
    var failSave = false
    var failDelete = false
    var onLoad: (() -> Void)?
    func load() throws -> Data? {
        onLoad?()
        return data
    }
    func save(_ data: Data) throws {
        if failSave { throw FixtureFailure.refused }
        self.data = data
    }
    func delete() throws {
        if failDelete { throw FixtureFailure.refused }
        data = nil
    }
}

final class SettablePresence: PresenceSource {
    var away = true
    func isAway(threshold: TimeInterval) -> Bool { away }
}

// MARK: - The waiter and the phone

/// Records every `finish` the coordinator makes for one waiter.
final class WaiterProbe {
    private(set) var finishes: [ReplyDecision?] = []
    var gone: (() -> Void)?

    func record(_ decision: ReplyDecision?) { finishes.append(decision) }
    /// Exactly one `finish(nil)`.
    var unanswered: Bool { finishes.count == 1 && finishes[0] == nil }
    /// The decisions that were ever delivered.
    var decisions: [ReplyDecision] { finishes.compactMap { $0 } }
}

/// What the Remote page does: opens the sealed box, takes `ct` from the exact plaintext, signs.
struct FakePhone {
    struct Opened {
        let detail: RequestDetail
        let ct: String
    }

    let signer = RelayTestPhone()
    let keys: RelayKeys

    init() { keys = try! RelayKeys(secret: RelayVectors.secret) }

    var publicKey: Data { signer.publicKey }

    func open(_ box: String) -> Opened? {
        guard let plain = try? RelayBox.open(box, key: keys.encKey, pid: keys.pid, kind: .req),
              let detail = RequestDetail.parse(plain) else { return nil }
        return Opened(detail: detail, ct: contentDigest(plain))
    }

    /// A reply line. `over` is what the signature covers; by default the request being answered.
    func reply(_ opened: Opened, decision: String = "allow", signedDecision: String? = nil, rid: String? = nil,
               over: Opened? = nil, pairing: String? = nil, signer other: RelayTestPhone? = nil) -> Data {
        let covered = over ?? opened
        let target = rid ?? opened.detail.rid
        let sig = (other ?? signer).sign(pid: keys.pid, rid: target, d: signedDecision ?? decision,
                                         sid: covered.detail.sid, digest: covered.detail.digest,
                                         exp: covered.detail.exp, ct: covered.ct)
        return ApprovalLines.ntfy(message: ApprovalLines.replyBody(
            pid: pairing ?? keys.pid, rid: target, decision: decision, sig: Base64URL.encode(sig)))
    }
}

enum ApprovalLines {
    static func ntfy(message: String, event: String = "message") -> Data {
        let object: [String: Any] = ["id": "abc123", "time": 1_796_471_800, "event": event, "topic": "t",
                                     "message": message]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    static func replyBody(pid: String, rid: String, decision: String, sig: String) -> String {
        #"{"v":1,"t":"reply","p":"\#(pid)","rid":"\#(rid)","d":"\#(decision)","sig":"\#(sig)"}"#
    }

    /// The line `bellhop-hook await` sends (`Await.request`).
    static func waiter(tool: String, input: [String: Any]?, cwd: String, sid: String = "session-1",
                       agent: String = "claude", mode: String = "default", oversize: Bool = false,
                       agentID: String? = nil) -> Data {
        var event: [String: Any] = ["session_id": sid, "cwd": cwd, "permission_mode": mode, "tool_name": tool]
        if let input { event["tool_input"] = input }
        if oversize { event["oversize"] = true }
        if let agentID { event["agent_id"] = agentID }
        return waiter(["v": 1, "agent": agent, "pid": 1, "tty": "", "event": event])
    }

    static func waiter(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

// MARK: - Waiting on events

/// Polls on the main actor in 1 ms steps and returns true the moment the predicate holds. It has
/// no clock bound, because the main actor's backlog under load counts against any bound. It
/// returns false only when the task is cancelled: a cancelled sleep returns at once, so without
/// that exit the loop would spin.
@MainActor
func approvalEventually(_ predicate: () -> Bool) async -> Bool {
    while !predicate() {
        if Task.isCancelled { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

/// Lets queued main-actor work and hops run before a "nothing happened" check. Bounded under 100 ms.
@MainActor
func approvalSettle() async {
    for _ in 0..<20 {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(1))
    }
}

// MARK: - The rig

final class ApprovalLog {
    var audit: [RelayAuditEntry] = []
    var listening: [Bool] = []
    var titles: [String: String] = [:]
    /// The agents whose local switch is on, and the sessions the store does not know.
    var localOn: Set<String> = []
    var unknownSessions: Set<String> = []
    var localLists: [[LocalRequest]] = []
    /// Runs inside `onLocalChange`, after the list is recorded.
    var onLocalList: (([LocalRequest]) -> Void)?
    var localDecisions: [(request: LocalRequest, decision: ReplyDecision)] = []

    func events(_ event: RelayAuditEvent) -> [RelayAuditEntry] { audit.filter { $0.event == event } }
    func reasons(_ event: RelayAuditEvent) -> [String?] { events(event).map(\.reason) }
}

/// A real `PhoneNotifications` and `ApprovalCoordinator` over fakes, with a temp project.
@MainActor
final class ApprovalRig {
    let scheduler = ManualScheduler()
    let transport = FakeRelayTransport()
    let secrets = MemorySecretStore()
    let presence = SettablePresence()
    let phone = FakePhone()
    let log = ApprovalLog()
    let notifications: PhoneNotifications
    let coordinator: ApprovalCoordinator
    let root: URL
    let project: String

    /// The record a QR pairing leaves, with Claude's approval on.
    static func qrConfig(_ phone: FakePhone, approval: [String: Bool] = ["claude": true]) -> RelayConfig {
        var config = RelayConfig(secret: RelayVectors.secret, phoneKey: phone.publicKey)
        config.approval = approval
        return config
    }

    init(config: RelayConfig? = nil, approval: [String: Bool] = ["claude": true], start: Bool = true,
         randomBytes: ((Int) -> Data)? = nil, localOn: Set<String> = [],
         check: @escaping ApprovalCoordinator.Check = ApprovalCoordinator.systemCheck) throws {
        root = TestEnv.temporaryDirectory
            .appendingPathComponent("bellhop-approval-\(UUID().uuidString)", isDirectory: true)
        let projectURL = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: projectURL.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(at: projectURL.appendingPathComponent("sub"),
                                                withIntermediateDirectories: true)
        project = try #require(ApprovalPolicy.resolvePath(projectURL.path))

        secrets.data = try StrictJSON.encode(config ?? Self.qrConfig(phone, approval: approval))
        let transport = self.transport
        let scheduler = self.scheduler
        let log = self.log
        log.localOn = localOn
        notifications = PhoneNotifications(
            secrets: secrets, presence: presence, clock: scheduler, makeTransport: { _, _ in transport },
            audit: { log.audit.append($0) }, sleep: { try await scheduler.sleep($0) })
        coordinator = ApprovalCoordinator(
            notifications: notifications, presence: presence, clock: scheduler,
            sleep: { try await scheduler.sleep($0) }, randomBytes: randomBytes ?? ApprovalCoordinator.systemRandom,
            title: { log.titles[$0] ?? "" }, audit: { log.audit.append($0) },
            setListening: { log.listening.append($0) },
            local: { log.localOn.contains($0) }, sessionKnown: { _, sid in !log.unknownSessions.contains(sid) },
            onLocalChange: { log.localLists.append($0); log.onLocalList?($0) },
            onLocalDecision: { log.localDecisions.append(($0, $1)) }, check: check)
        if start { coordinator.start() }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var keys: RelayKeys { phone.keys }

    /// An `Edit` of `a.txt` inside the project: eligible while the record allows it.
    func editLine(sid: String = "session-1", agent: String = "claude", newText: String = "bye",
                  agentID: String? = nil) -> Data {
        ApprovalLines.waiter(
            tool: "Edit", input: ["file_path": project + "/a.txt", "old_string": "hello", "new_string": newText],
            cwd: project, sid: sid, agent: agent, agentID: agentID)
    }

    /// A shell command: never eligible for the phone, offered in the island when local approval is on.
    func bashLine(_ command: String = "ls -la", sid: String = "session-1", agent: String = "claude",
                  agentID: String? = nil) -> Data {
        ApprovalLines.waiter(tool: "Bash", input: ["command": command], cwd: project, sid: sid, agent: agent,
                             agentID: agentID)
    }

    /// Flips an agent's local switch the way the settings do: save it, then tell the coordinator.
    func setLocal(_ agent: String, _ on: Bool) {
        if on { log.localOn.insert(agent) } else { log.localOn.remove(agent) }
        coordinator.localSettingChanged()
    }

    func send(_ line: Data) -> WaiterProbe {
        let probe = WaiterProbe()
        probe.gone = coordinator.receive(line) { probe.record($0) }
        return probe
    }

    /// Hands in an eligible request and plays the relay through `open`, the detail and the alert.
    func request(sid: String = "session-1", agent: String = "claude", newText: String = "bye",
                 agentID: String? = nil) async throws
        -> (probe: WaiterProbe, opened: FakePhone.Opened) {
        let before = details().count
        let waiting = coordinator.waitingCount
        let probe = send(editLine(sid: sid, agent: agent, newText: newText, agentID: agentID))
        // The eligibility check runs off the main queue, so the request registers a little later.
        try #require(await approvalEventually { coordinator.waitingCount > waiting && !transport.streamCalls.isEmpty })
        transport.emitOpen()
        try #require(await approvalEventually {
            details().count == before + 1 && transport.publishes(on: keys.alertTopic).count >= before + 1
        })
        return (probe, try #require(details().last))
    }

    func details() -> [FakePhone.Opened] {
        transport.publishes(on: keys.dataTopic).compactMap { item in
            guard let message = item.message, !message.hasPrefix("{") else { return nil }
            return phone.open(message)
        }
    }

    /// The acknowledgements published so far, with their results, for requests that verify.
    func acks() -> [(rid: String, result: String)] {
        transport.publishes(on: keys.dataTopic).compactMap { item in
            guard let message = item.message, message.hasPrefix("{"),
                  let ack = Ack.parse(body: Data(message.utf8), keys: keys) else { return nil }
            return (ack.rid, ack.r)
        }
    }
}

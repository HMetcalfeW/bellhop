import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

private enum FakeFailure: Error { case unavailable }

private final class NotificationSecrets: SecretStore {
    var data: Data?
    var failLoad = false
    var failSave = false
    var failDelete = false
    var loadCount = 0
    var saveCount = 0

    func load() throws -> Data? {
        loadCount += 1
        if failLoad { throw FakeFailure.unavailable }
        return data
    }

    func save(_ data: Data) throws {
        saveCount += 1
        if failSave { throw FakeFailure.unavailable }
        self.data = data
    }

    func delete() throws {
        if failDelete { throw FakeFailure.unavailable }
        data = nil
    }
}

private final class NotificationPresence: PresenceSource {
    var idle: TimeInterval = 0
    var locked = true
    var thresholds: [TimeInterval] = []

    func isAway(threshold: TimeInterval) -> Bool {
        thresholds.append(threshold)
        return locked || idle >= threshold
    }
}

private final class NotificationClock: RelayClock {
    var uptime: TimeInterval = 0
    var now: Date { Date(timeIntervalSince1970: uptime) }
}

private final class NotificationAudit {
    var entries: [RelayAuditEntry] = []
}

private final class NotificationTransport: AlertTransport, @unchecked Sendable {
    struct Attempt: Equatable {
        let destination: String
        let topic: String?
        let title: String?
        let message: String?
        let priority: Int?
        let keys: Set<String>
    }

    enum Behavior { case send, fail, suspend }

    private let lock = NSLock()
    private var behavior: Behavior = .send
    private var recorded: [Attempt] = []
    private var cancellations = 0

    var attempts: [Attempt] { lock.withLock { recorded } }
    var cancelCount: Int { lock.withLock { cancellations } }

    func setBehavior(_ behavior: Behavior) { lock.withLock { self.behavior = behavior } }

    func publish(topic: String, json: [String: Any]) async throws {
        try Task.checkCancellation()
        let attempt = Attempt(destination: topic, topic: json["topic"] as? String,
                              title: json["title"] as? String, message: json["message"] as? String,
                              priority: json["priority"] as? Int, keys: Set(json.keys))
        let current = lock.withLock {
            recorded.append(attempt)
            return behavior
        }
        switch current {
        case .send: return
        case .fail: throw FakeFailure.unavailable
        case .suspend:
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            for await _ in stream { break }
            if Task.isCancelled { lock.withLock { cancellations += 1 } }
            try Task.checkCancellation()
        }
    }

    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        Issue.record("Outbound notifications must never open a reply stream")
        return AsyncThrowingStream { $0.finish() }
    }
}

@MainActor
private struct NotificationRig {
    let secrets = NotificationSecrets()
    let presence = NotificationPresence()
    let clock = NotificationClock()
    let transport = NotificationTransport()
    let audit = NotificationAudit()
    let service: PhoneNotifications

    static func pairing() -> RelayConfig {
        RelayConfig(secret: Data(repeating: 0x42, count: 32))
    }

    init(_ config: RelayConfig? = nil, storedData: Data? = nil, failLoad: Bool = false) throws {
        secrets.data = try config.map(StrictJSON.encode) ?? storedData
        secrets.failLoad = failLoad
        let transport = self.transport
        let audit = self.audit
        service = PhoneNotifications(secrets: secrets, presence: presence, clock: clock,
                                     makeTransport: { _, _ in transport }, audit: { audit.entries.append($0) })
    }

    var storedPairing: RelayConfig {
        get throws { try JSONDecoder().decode(RelayConfig.self, from: #require(secrets.data)) }
    }

    func event(_ id: String, agent: String = "codex", moment: SoundMoment = .attention,
               title: String? = nil, firstPrompt: String? = nil) -> Task<Result<Void, PhoneNotifications.Failure>, Never>? {
        var session = AgentSession(id: id, at: clock.now)
        session.agent = agent
        session.title = title
        session.firstPrompt = firstPrompt
        session.cwd = "/some/project"
        session.lastMessage = "Private assistant output"
        session.phase = switch moment {
        case .attention: .attention
        case .finished: .yourTurn
        case .error: .error
        }
        return service.transition(session, from: .working)
    }
}

@MainActor
@Suite struct PhoneNotificationsTests {
    @Test func liveHookTransitionsSendOnceAndReplayStaysLocal() async throws {
        _ = TestEnv.support
        let rig = try NotificationRig(NotificationRig.pairing())
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.branchLookup = { _ in nil }
        let controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage(), phoneNotifications: rig.service)
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.scheduleClose = { _, _ in }
        let output = RecordingOutput()
        let soundSettings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sounds.json"),
                                               legacySound: { false })
        controller.sounds = SoundPlayer(store: soundSettings, library: SoundLibrary(roots: []), output: output)
        controller.connectStore()
        store.onRemove = { [weak controller] in controller?.sessionRemoved($0) }

        let tool: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "do private work"]]
        store.ingest(agentEnvelope("UserPromptSubmit", session: "restored", ts: 1), replay: true)
        store.ingest(agentEnvelope("PermissionRequest", session: "restored", ts: 2, extra: tool), replay: true)
        store.ingest(agentEnvelope("PermissionRequest", session: "restored", ts: 3, extra: tool))
        store.ingest(agentEnvelope("UserPromptSubmit", session: "interrupted", ts: 1))
        store.ingest(agentEnvelope("PermissionRequest", session: "interrupted", ts: 2, extra: tool))
        store.ingest(agentEnvelope("SessionEnd", session: "interrupted", ts: 3))
        store.ingest(agentEnvelope("UserPromptSubmit", session: "claude-live", ts: 1))
        store.ingest(agentEnvelope("PermissionRequest", session: "claude-live", ts: 2, extra: tool))
        store.ingest(agentEnvelope("Notification", session: "claude-live", ts: 3,
                                  extra: ["notification_type": "permission_prompt", "message": "Private question"]))
        store.ingest(agentEnvelope("UserPromptSubmit", session: "codex-live", agent: "codex", ts: 1))
        store.ingest(agentEnvelope("Stop", session: "codex-live", agent: "codex", ts: 2))
        store.ingest(agentEnvelope("Stop", session: "codex-live", agent: "codex", ts: 3))

        try #require(await eventually { rig.transport.attempts.count >= 2 })
        try await rig.service.sendTestAlert()  // A complete send after the queued hook events.
        let attempts = rig.transport.attempts
        #expect(attempts.count == 3)
        #expect(Set(attempts.compactMap(\.message)) == ["Claude needs you", "Codex finished", "Bellhop test notification"])
        #expect(attempts.first { $0.message == "Claude needs you" }?.priority == 4)
        #expect(attempts.first { $0.message == "Codex finished" }?.priority == 3)
        #expect(attempts.allSatisfy { $0.keys == ["topic", "title", "message", "priority"] && $0.title == "Bellhop" })
        #expect(attempts.allSatisfy { $0.destination == rig.service.subscription?.topic && $0.topic == $0.destination })
    }

    enum AgyGate: String, CaseIterable { case on, defaults, paused, atTheDesk }

    /// Payloads as agy writes them on stdin, through its dialect and the store to the phone.
    @Test(arguments: AgyGate.allCases, [false, true])
    func antigravityTurnsThatEndAlertOnlyWhenOnUnpausedAndAway(gate: AgyGate, lockScreenName: Bool) async throws {
        _ = TestEnv.support
        var config = NotificationRig.pairing()
        if gate != .defaults { config.alerts = ["agy": ["finished": true, "error": true]] }
        config.paused = gate == .paused
        config.sessionNameOnLockScreen = lockScreenName
        let rig = try NotificationRig(config)
        rig.presence.locked = gate != .atTheDesk
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.branchLookup = { _ in nil }
        let controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage(), phoneNotifications: rig.service)
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.scheduleClose = { _, _ in }
        let soundSettings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sounds.json"),
                                               legacySound: { false })
        controller.sounds = SoundPlayer(store: soundSettings, library: SoundLibrary(roots: []),
                                        output: RecordingOutput())
        controller.connectStore()

        var ts = 0.0
        func send(_ conversation: String, _ name: String, _ extra: [String: Any] = [:]) throws {
            var payload: [String: Any] = [
                "conversationId": conversation, "hookEventName": name, "modelName": "private-model",
                "cwd": "/Users/tester/private-project", "workspacePaths": ["/Users/tester/private-project"],
                "transcriptPath": "/Users/tester/private-transcript.jsonl",
            ]
            payload.merge(extra) { _, new in new }
            let event = try #require(HookDialect.of(.agy)?.event(from: payload))
            ts += 1
            store.ingest(["v": 1, "agent": "agy", "event": event, "ts": ts])
        }
        let done = "private-done-id", failed = "private-failed-id"
        for conversation in [done, failed] {
            try send(conversation, "SessionStart")
            try send(conversation, "PreInvocation", ["lastUserInput": "Private first prompt"])
        }
        try send(done, "PostToolUse", ["toolCall": ["id": "1", "name": "run_command",
                                                    "args": ["CommandLine": "private-command"]]])
        let stop: [String: Any] = ["terminationReason": "NO_TOOL_CALL", "fullyIdle": true]
        try send(done, "Stop", stop)
        try send(done, "Stop", stop)
        try send(failed, "Stop", ["terminationReason": "ERROR", "error": "Private failure text"])
        #expect(store.sessions[done]?.phase == .yourTurn && store.sessions[failed]?.phase == .error)

        // With the obstacle gone, anything queued despite it would be published ahead of the test alert.
        if gate == .paused { try rig.service.setPaused(false) }
        rig.presence.locked = true
        let expected = gate == .on ? 2 : 0
        try #require(await eventually { rig.transport.attempts.count >= expected })
        try await rig.service.sendTestAlert()
        let attempts = rig.transport.attempts
        #expect(attempts.last?.message == "Bellhop test notification")
        let alerts = attempts.dropLast()
        #expect(alerts.count == expected)
        guard gate == .on else { return }
        #expect(alerts.compactMap(\.message).sorted() == ["Antigravity finished", "Antigravity hit an error"])
        #expect(alerts.allSatisfy { $0.keys == ["topic", "title", "message", "priority"] && $0.title == "Bellhop" })
        #expect(alerts.allSatisfy { $0.priority == 3 && $0.topic == rig.service.subscription?.topic })
    }

    @Test func awayThresholdAndPerAgentMomentsGateAlerts() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        rig.presence.locked = false
        #expect(rig.event("at-desk") == nil)
        try rig.service.setAwayMinutes(5)
        #expect(throws: PhoneNotifications.Failure.invalidThreshold) { try rig.service.setAwayMinutes(0) }
        rig.presence.idle = 299
        #expect(rig.event("not-yet") == nil)
        #expect(rig.presence.thresholds == [180, 300])
        rig.presence.idle = 300
        try await sent(rig.event("threshold", moment: .finished))
        rig.presence.idle = 0
        rig.presence.locked = true
        try rig.service.setAlertEnabled(false, bucket: "codex", moment: .error)
        #expect(rig.event("disabled", moment: .error) == nil)
        try await sent(rig.event("other-agent-error", agent: "claude", moment: .error))
        try await sent(rig.event("other-moment"))
        #expect(rig.event("unsupported", agent: "unknown") == nil)
        rig.presence.locked = false
        try rig.service.setOnlyWhenAway(false)
        try await sent(rig.event("always", agent: "claude"))
        #expect(rig.transport.attempts.compactMap(\.message) == ["Codex finished", "Claude hit an error",
                                                                "Codex needs you", "Claude needs you"])
    }

    @Test func optingInAllowsOnlyAScrubbedExplicitTitle() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        try await sent(rig.event("private", title: "Explicit title"))
        try rig.service.setSessionNameOnLockScreen(true)
        let longTitle = "Review " + String(repeating: "bright ", count: 10)
        try await sent(rig.event("explicit", title: longTitle))
        try await sent(rig.event("prompt-fallback", firstPrompt: "Private first prompt"))
        try await sent(rig.event("detected", title: "Review\nAuthorization: placeholder"))
        #expect(rig.transport.attempts.compactMap(\.message) == ["Codex needs you",
                                                                "Codex needs you · " + String(longTitle.prefix(40)),
                                                                "Codex needs you", "Codex needs you"])
    }

    @Test func losingPresenceOrChangingPhaseBeforePublishCancelsTheQueuedAttempt() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        let away = try #require(rig.event("returned"))
        rig.presence.locked = false
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await away.value.get() }
        rig.presence.locked = true
        let queued = try #require(rig.event("resolved"))
        var resolved = AgentSession(id: "resolved", at: rig.clock.now)
        resolved.phase = .working
        #expect(rig.service.transition(resolved, from: .attention) == nil)
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await queued.value.get() }
        #expect(rig.transport.attempts.isEmpty)
    }

    @Test func limiterDeduplicatesAndCoalescesOnlyStillRelevantSessions() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        try await sent(rig.event("duplicate"))
        let duplicate = try #require(rig.event("duplicate"))
        await #expect(throws: PhoneNotifications.Failure.rateLimited) { try await duplicate.value.get() }
        for i in 0..<9 { try await sent(rig.event("burst-\(i)")) }
        for id in ["held", "resolved"] {
            let held = try #require(rig.event(id))
            await #expect(throws: PhoneNotifications.Failure.rateLimited) { try await held.value.get() }
        }
        rig.service.sessionRemoved("resolved")
        await #expect(throws: PhoneNotifications.Failure.rateLimited) { try await rig.service.sendTestAlert() }
        rig.clock.uptime += 30
        try await rig.service.sendTestAlert()
        rig.clock.uptime += 30
        try await sent(rig.event("new"))
        #expect(rig.transport.attempts.suffix(2).compactMap(\.message) == ["Bellhop test notification", "2 sessions need you"])
        let limited = try #require(rig.event("another", title: "Private title", firstPrompt: "Private prompt"))
        await #expect(throws: PhoneNotifications.Failure.rateLimited) { try await limited.value.get() }
        let drops = rig.audit.entries.filter { $0.event == .alertDropped }
        #expect(drops.map(\.reason) == ["rate_limit", "rate_limit"])
        #expect(drops.map(\.sid) == ["duplicate", "another"])
        let encoded = try RelayAudit.encode(#require(drops.last), at: rig.clock.now)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        #expect(Set(fields.keys) == ["ts", "event", "agent", "sid", "reason"])
    }

    @Test func testSendsShareTheDailyBudgetAndRecoverWhenTheWindowRolls() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        let limit = RateLimiter.dailyCap - RateLimiter.approvalReserve
        for _ in 0..<limit {
            try await rig.service.sendTestAlert()
            rig.clock.uptime += RateLimiter.bucketRefill
        }
        await #expect(throws: PhoneNotifications.Failure.rateLimited) { try await rig.service.sendTestAlert() }
        #expect(rig.transport.attempts.count == limit)
        rig.clock.uptime = RateLimiter.day
        try await rig.service.sendTestAlert()
        #expect(rig.transport.attempts.count == limit + 1)
    }

    @Test func settingsUseCachedPairingAndReadBackOnlyAfterAWrite() throws {
        var latest = NotificationRig.pairing()
        latest.phoneKey = Data(repeating: 0x04, count: 65)
        latest.approval = ["claude": true]
        latest.categories = ["net": true, "read": false, "shell": false]
        latest.pageURL = "https://page.example.invalid/"
        latest.alerts = ["claude": ["error": false]]
        let rig = try NotificationRig(latest)
        #expect(rig.secrets.loadCount == 1)
        try rig.service.setAlertEnabled(false, bucket: "codex", moment: .finished)
        latest.alerts["codex"] = ["finished": false]
        #expect(try rig.storedPairing == latest)
        #expect(rig.secrets.loadCount == 2 && rig.secrets.saveCount == 1)
        try rig.service.setAlertEnabled(false, bucket: "codex", moment: .finished)
        #expect(throws: PhoneNotifications.Failure.alreadyPaired) { try rig.service.installPairing(latest) }
        #expect(rig.secrets.loadCount == 2 && rig.secrets.saveCount == 1)
        #expect(try rig.storedPairing == latest)
    }

    @Test func unavailableOrCorruptStorageNeverBecomesAnUnpairedDraft() async throws {
        let invalid = Data("{}".utf8)
        let rig = try NotificationRig(storedData: invalid)
        #expect(rig.service.state == .unavailable)
        #expect(rig.service.subscription == nil)
        #expect(rig.event("blocked") == nil)
        #expect(throws: PhoneNotifications.Failure.storageUnavailable) {
            try rig.service.installPairing(NotificationRig.pairing())
        }
        #expect(rig.secrets.data == invalid)
        rig.secrets.data = nil
        rig.service.reload()
        #expect(rig.service.state == .unpaired)
        await #expect(throws: PhoneNotifications.Failure.notPaired) { try await rig.service.sendTestAlert() }
        let config = NotificationRig.pairing()
        rig.secrets.failSave = true
        #expect(throws: PhoneNotifications.Failure.saveFailed) { try rig.service.installPairing(config) }
        #expect(rig.service.state == .unpaired)
        rig.secrets.failSave = false
        try rig.service.installPairing(config)
        let queued = try #require(rig.event("queued"))
        rig.secrets.failLoad = true
        #expect(throws: PhoneNotifications.Failure.storageUnavailable) { try rig.service.setOnlyWhenAway(false) }
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await queued.value.get() }
        await #expect(throws: PhoneNotifications.Failure.storageUnavailable) { try await rig.service.sendTestAlert() }
        #expect(rig.transport.attempts.isEmpty)
        rig.secrets.failLoad = false
        rig.service.reload()
        try await sent(rig.event("recovered"))
    }

    @Test(arguments: ["http://alerts.example.invalid", "https://a@alerts.example.invalid",
                      "https://alerts.example.invalid/?query=yes", "https://alerts.example.invalid/#fragment"])
    func rejectsInvalidStoredDestinations(server: String) throws {
        var config = NotificationRig.pairing()
        config.server = server
        let rig = try NotificationRig(config)
        #expect(rig.service.state == .unavailable)
        #expect(rig.service.subscription == nil)
    }

    @Test(arguments: [true, false])
    func failedPauseCancelsInFlightDeliveryAndStaysStoppedUntilRetry(readFailure: Bool) async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        rig.transport.setBehavior(.suspend)
        let inFlight = try #require(rig.event("in-flight"))
        try #require(await eventually { rig.transport.attempts.count == 1 })
        let queued = try #require(rig.event("queued"))
        rig.secrets.failLoad = readFailure
        rig.secrets.failSave = !readFailure
        #expect(throws: PhoneNotifications.Failure.pauseFailed) { try rig.service.setPaused(true) }
        #expect(rig.service.pendingStop == .pause)
        #expect(rig.service.pendingStop?.failure.localizedDescription.contains("may resume after restarting") == true)
        if readFailure { #expect(rig.service.state == .unavailable) }
        #expect(throws: PhoneNotifications.Failure.pauseFailed) { try rig.service.retryPendingStop() }
        #expect(rig.service.pendingStop == .pause)
        try #require(await eventually { rig.transport.cancelCount == 1 })
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await inFlight.value.get() }
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await queued.value.get() }
        #expect(try rig.storedPairing.paused == readFailure)
        rig.secrets.failLoad = false
        if !readFailure { rig.service.reload() }
        #expect(rig.service.pendingStop == .pause)
        #expect(rig.event("still-stopped") == nil)
        if readFailure {
            await #expect(throws: PhoneNotifications.Failure.storageUnavailable) { try await rig.service.sendTestAlert() }
        } else {
            await #expect(throws: PhoneNotifications.Failure.paused) { try await rig.service.sendTestAlert() }
        }
        rig.secrets.failSave = false
        try rig.service.retryPendingStop()
        guard case .paired(let preferences) = rig.service.state else {
            Issue.record("Expected the existing pairing to be available after reload")
            return
        }
        #expect(preferences.paused)
        #expect(try rig.storedPairing.paused)
        #expect(rig.service.pendingStop == nil)
        #expect(rig.event("persistently-stopped") == nil)
        try rig.service.setPaused(false)
        rig.transport.setBehavior(.send)
        try await sent(rig.event("resumed"))
        #expect(!rig.service.deliveryFailed)
        #expect(rig.transport.attempts.count == 2)
    }

    @Test func unreadableDisconnectReadbackPreservesTheTemporaryStopUntilRetry() throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        rig.secrets.failLoad = true
        #expect(throws: PhoneNotifications.Failure.unpairFailed) { try rig.service.unpair() }
        #expect(rig.secrets.data == nil)
        #expect(rig.service.state == .unavailable && rig.service.pendingStop == .disconnect)
        #expect(rig.event("blocked") == nil)
        rig.secrets.failLoad = false
        try rig.service.retryPendingStop()
        #expect(rig.service.state == .unpaired && rig.service.pendingStop == nil)
    }

    @Test func failedUnpairStopsPublishingAndSuccessfulRetryRemovesThePairing() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        let queued = try #require(rig.event("queued"))
        rig.secrets.failDelete = true
        #expect(throws: PhoneNotifications.Failure.unpairFailed) { try rig.service.unpair() }
        #expect(rig.service.pendingStop == .disconnect)
        #expect(rig.service.pendingStop?.failure.localizedDescription.contains("may resume after restarting") == true)
        rig.secrets.failLoad = true
        rig.service.reload()
        #expect(rig.service.state == .unavailable)
        #expect(throws: PhoneNotifications.Failure.unpairFailed) { try rig.service.retryPendingStop() }
        #expect(rig.service.pendingStop == .disconnect)
        rig.secrets.failLoad = false
        rig.service.reload()
        #expect(rig.service.pendingStop == .disconnect)
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await queued.value.get() }
        #expect(rig.secrets.data != nil)
        #expect(rig.event("blocked") == nil)
        #expect(rig.transport.attempts.isEmpty)
        rig.secrets.failDelete = false
        try rig.service.retryPendingStop()
        #expect(rig.service.state == .unpaired)
        #expect(rig.service.pendingStop == nil)
        #expect(rig.service.subscription == nil)
        #expect(rig.secrets.data == nil)
    }

    @Test(arguments: [PhoneNotifications.PendingStop.pause, .disconnect])
    func successfulExplicitResumeClearsAnUnsavedStop(intent: PhoneNotifications.PendingStop) async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        rig.secrets.failSave = true
        rig.secrets.failDelete = true
        switch intent {
        case .pause: #expect(throws: intent.failure) { try rig.service.setPaused(true) }
        case .disconnect: #expect(throws: intent.failure) { try rig.service.unpair() }
        }
        rig.secrets.failLoad = true
        rig.service.reload()
        #expect(throws: PhoneNotifications.Failure.storageUnavailable) { try rig.service.setPaused(false) }
        #expect(rig.service.pendingStop == intent)
        #expect(rig.event("blocked") == nil)
        rig.secrets.failLoad = false
        rig.service.reload()
        // The pairing was durably unpaused, so an explicit resume only has to lift the local stop.
        try rig.service.setPaused(false)
        #expect(rig.service.pendingStop == nil)
        try await sent(rig.event("resumed"))
    }

    @Test func explicitTestReportsFailureAndCanRetryWithoutPresence() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        rig.presence.locked = false
        rig.transport.setBehavior(.fail)
        await #expect(throws: PhoneNotifications.Failure.deliveryFailed) { try await rig.service.sendTestAlert() }
        #expect(rig.service.deliveryFailed)
        rig.transport.setBehavior(.send)
        try await rig.service.sendTestAlert()
        #expect(!rig.service.deliveryFailed)
        #expect(rig.presence.thresholds.isEmpty)
        #expect(rig.transport.attempts.count == 2)
    }

    @Test func cancellingATestCancelsItsTransportAndAllowsRetry() async throws {
        let rig = try NotificationRig(NotificationRig.pairing())
        rig.transport.setBehavior(.suspend)
        let test = Task { try await rig.service.sendTestAlert() }
        defer { test.cancel() }
        try #require(await eventually { rig.transport.attempts.count == 1 })
        await #expect(throws: PhoneNotifications.Failure.testInProgress) { try await rig.service.sendTestAlert() }
        test.cancel()
        try #require(await eventually { rig.transport.cancelCount == 1 })
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await test.value }
        #expect(!rig.service.deliveryFailed)
        rig.transport.setBehavior(.send)
        try await rig.service.sendTestAlert()
    }

    private func sent(_ task: Task<Result<Void, PhoneNotifications.Failure>, Never>?) async throws {
        let pending = try #require(task)
        try await pending.value.get()
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await approvalEventually(predicate)
    }
}

// MARK: - The approval seam

@MainActor
@Suite struct PhoneNotificationsApprovalTests {
    private typealias Delivery = Task<Result<Void, PhoneNotifications.Failure>, Never>

    private func transition(_ rig: ApprovalRig, _ id: String = "session-1", agent: String = "claude",
                            to phase: Phase = .attention, from old: Phase = .working,
                            title: String? = nil) -> Delivery? {
        var session = AgentSession(id: id, at: rig.scheduler.now)
        session.agent = agent
        session.phase = phase
        session.title = title
        return rig.notifications.transition(session, from: old)
    }

    private func alerts(_ rig: ApprovalRig) -> [FakeRelayTransport.Published] {
        rig.transport.publishes(on: rig.keys.alertTopic)
    }

    private func waiting(_ rig: ApprovalRig) async throws {
        try #require(await approvalEventually { rig.scheduler.sleeperCount == 1 })
    }

    @Test func withoutApprovalAnAttentionAlertGoesOutAtOnceWithNoWait() async throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        let task = try #require(transition(rig))
        try await task.value.get()
        #expect(rig.scheduler.sleepRequests.isEmpty)
        #expect(alerts(rig).compactMap { $0.json["message"] as? String } == ["Claude needs you"])
    }

    @Test func withApprovalOnAnAttentionAlertWaitsThreeSecondsThenGoesOut() async throws {
        let rig = try ApprovalRig(start: false)
        let task = try #require(transition(rig))
        try await waiting(rig)
        #expect(rig.scheduler.sleepRequests == [PhoneNotifications.approvalGrace] && PhoneNotifications.approvalGrace == 3)
        await approvalSettle()
        #expect(alerts(rig).isEmpty)
        rig.scheduler.advance(by: 3)
        try await task.value.get()
        #expect(alerts(rig).compactMap { $0.json["message"] as? String } == ["Claude needs you"])
    }

    @Test func anApprovalAlertDuringTheWaitReplacesThePlainOneAndCarriesNoSessionTitle() async throws {
        let rig = try ApprovalRig(start: false)
        try rig.notifications.setSessionNameOnLockScreen(true)
        let task = try #require(transition(rig, title: "Private title"))
        try await waiting(rig)
        let sent = await rig.notifications.sendApprovalAlert(sessionID: "session-1", bucket: "claude", requestID: "RID123")
        #expect(sent)
        let alert = try #require(alerts(rig).first).json
        #expect(alerts(rig).count == 1)
        #expect(alert["message"] as? String == "Claude needs you")
        #expect(alert["priority"] as? Int == 4)
        #expect(Set(alert.keys) == ["topic", "title", "message", "priority", "click"])
        #expect((alert["click"] as? String)?.hasSuffix("#r=RID123") == true)
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await task.value.get() }
        rig.scheduler.advance(by: 3)
        await approvalSettle()
        #expect(alerts(rig).count == 1)
        #expect(rig.log.events(.alertSent).count == 1)
    }

    @Test func anAttentionTransitionWithinThreeSecondsOfAnApprovalAlertSendsNothing() async throws {
        let rig = try ApprovalRig(start: false)
        #expect(await rig.notifications.sendApprovalAlert(sessionID: "session-1", bucket: "claude", requestID: "RID1"))
        rig.scheduler.advance(by: 2)
        #expect(transition(rig) == nil)
        await approvalSettle()
        #expect(alerts(rig).count == 1 && rig.scheduler.sleepRequests.isEmpty)
        rig.scheduler.advance(by: 1)
        let later = try #require(transition(rig, from: .idle))
        try await waiting(rig)
        rig.scheduler.advance(by: 3)
        try await later.value.get()
        #expect(alerts(rig).count == 2)
    }

    @Test func aFailedApprovalAlertReturnsFalseAndTheWaitingPlainAlertStillGoesOut() async throws {
        let rig = try ApprovalRig(start: false)
        rig.transport.failPublishes { $0.json["click"] != nil }
        let task = try #require(transition(rig))
        try await waiting(rig)
        #expect(await !rig.notifications.sendApprovalAlert(sessionID: "session-1", bucket: "claude", requestID: "RID1"))
        #expect(rig.log.events(.relayError).count == 1)
        rig.scheduler.advance(by: 3)
        try await task.value.get()
        #expect(alerts(rig).compactMap { $0.json["message"] as? String } == ["Claude needs you", "Claude needs you"])
        #expect(alerts(rig).last?.json["click"] == nil)
    }

    @Test(arguments: [Phase.yourTurn, .error])
    func finishedAndErrorAlertsAreNeverDelayed(phase: Phase) async throws {
        let rig = try ApprovalRig(start: false)
        let task = try #require(transition(rig, to: phase))
        try await task.value.get()
        #expect(rig.scheduler.sleepRequests.isEmpty)
        #expect(alerts(rig).count == 1)
    }

    @Test func aManualPairingHasNoLinkIsNeverDelayedAndSendsNoApprovalAlert() async throws {
        var manual = RelayConfig(secret: RelayVectors.secret)
        manual.approval = ["claude": true]
        let rig = try ApprovalRig(config: manual, start: false)
        #expect(rig.notifications.approvalLink == nil)
        let task = try #require(transition(rig))
        try await task.value.get()
        #expect(rig.scheduler.sleepRequests.isEmpty)
        let before = rig.transport.published.count
        #expect(await !rig.notifications.sendApprovalAlert(sessionID: "session-1", bucket: "claude", requestID: "RID1"))
        #expect(rig.transport.published.count == before)
        guard case .paired(let preferences) = rig.notifications.state else { Issue.record("not paired"); return }
        #expect(!preferences.canApprove)
    }

    @Test(arguments: ["paused", "pause save fails", "disconnected", "record unreadable"])
    func theLinkGoesAwayAndTheChangeIsAnnounced(_ how: String) throws {
        let rig = try ApprovalRig(start: false)
        var changes = 0
        rig.notifications.onApprovalLinkChange = { changes += 1 }
        #expect(rig.notifications.approvalLink != nil)
        switch how {
        case "paused": try rig.notifications.setPaused(true)
        case "pause save fails":
            rig.secrets.failSave = true
            #expect(throws: PhoneNotifications.Failure.pauseFailed) { try rig.notifications.setPaused(true) }
        case "disconnected": try rig.notifications.unpair()
        default:
            rig.secrets.data = Data("garbage".utf8)
            rig.notifications.reload()
        }
        #expect(rig.notifications.approvalLink == nil)
        #expect(changes >= 1)
    }

    @Test func approvalCanBeSwitchedOnlyForClaudeAndCodexAndOnlyWithAPhoneKey() throws {
        var manual = RelayConfig(secret: RelayVectors.secret)
        manual.approval = [:]
        let manualRig = try ApprovalRig(config: manual, start: false)
        let stored = manualRig.secrets.data
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try manualRig.notifications.setApprovalEnabled(true, bucket: "claude")
        }
        #expect(manualRig.secrets.data == stored)

        let rig = try ApprovalRig(approval: [:], start: false)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        #expect(try JSONDecoder().decode(RelayConfig.self, from: #require(rig.secrets.data)).approval["claude"] == true)
        #expect(rig.log.events(.approvalOn).count == 1)
        try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(try JSONDecoder().decode(RelayConfig.self, from: #require(rig.secrets.data)).approval["claude"] == false)
        #expect(rig.log.events(.approvalOff).count == 1)
        let before = rig.secrets.data
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try rig.notifications.setApprovalEnabled(true, bucket: "other")
        }
        #expect(rig.secrets.data == before)
    }

    @Test(arguments: ["future", "gemini", "", "Claude", "claude "])
    func anUnknownAgentCanNeverHaveApprovalSwitchedOnOrAnAlertSent(_ name: String) async throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        let before = rig.secrets.data
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try rig.notifications.setApprovalEnabled(true, bucket: name)
        }
        #expect(rig.secrets.data == before)
        let approving = try ApprovalRig(start: false)
        #expect(await !approving.notifications.sendApprovalAlert(sessionID: "session-1", bucket: name, requestID: "RID1"))
        #expect(alerts(approving).isEmpty)
    }

    @Test func antigravityAlertsStartOffAndItNeverGetsAnApprovalSwitchOrAlert() async throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        let before = rig.secrets.data
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try rig.notifications.setApprovalEnabled(true, bucket: "agy")
        }
        #expect(rig.secrets.data == before)
        #expect(transition(rig, agent: "agy") == nil)
        let approving = try ApprovalRig(start: false)
        #expect(await !approving.notifications.sendApprovalAlert(sessionID: "session-1", bucket: "agy", requestID: "RID1"))
        await approvalSettle()
        #expect(alerts(rig).isEmpty && alerts(approving).isEmpty)
    }

    @Test func anUnknownAgentGetsNoAttentionAlertEvenWithEveryMomentOn() async throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        #expect(transition(rig, agent: "future") == nil)
        await approvalSettle()
        #expect(alerts(rig).isEmpty && rig.scheduler.sleepRequests.isEmpty)
        let known = try #require(transition(rig, agent: "codex"))
        try await known.value.get()
        #expect(alerts(rig).count == 1)
    }

    @Test func aRecordAsPairingLeavesItHasApprovalOffForBothAgents() throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        guard case .paired(let preferences) = rig.notifications.state else { Issue.record("not paired"); return }
        #expect(!preferences.approvalEnabled(bucket: "claude") && !preferences.approvalEnabled(bucket: "codex"))
        #expect(preferences.canApprove)
        try rig.notifications.setApprovalEnabled(true, bucket: "codex")
        guard case .paired(let next) = rig.notifications.state else { Issue.record("not paired"); return }
        #expect(next.approvalEnabled(bucket: "codex") && !next.approvalEnabled(bucket: "claude"))
    }

    @Test func aPhaseChangeAwayFromAttentionDuringTheWaitCancelsTheWaitingAlert() async throws {
        let rig = try ApprovalRig(start: false)
        let task = try #require(transition(rig))
        try await waiting(rig)
        #expect(transition(rig, to: .working, from: .attention) == nil)
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await task.value.get() }
        rig.scheduler.advance(by: 3)
        await approvalSettle()
        #expect(alerts(rig).isEmpty)
    }
}

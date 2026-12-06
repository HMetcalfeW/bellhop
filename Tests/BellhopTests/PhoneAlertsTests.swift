import AppKit
import Foundation
import Testing
@testable import Bellhop

@MainActor
@Suite struct PhoneAlertsTests {
    @Test func setupSavesOnlyAfterEnableAndRestoresTheSameTopic() async throws {
        let rig = Rig()
        let alerts = rig.model()
        let attention = attentionSession()
        #expect(alerts.state == .unpaired)
        #expect(alerts.transition(attention, from: .working) == nil)

        alerts.prepare(server: " https://relay.example.test/ntfy ", token: " test-access-token ")
        let draft = try #require(alerts.subscription)
        #expect(draft.server == "https://relay.example.test/ntfy")
        #expect(alerts.state == .unpaired)
        #expect(rig.secrets.data == nil)
        #expect(alerts.transition(attention, from: .working) == nil)
        alerts.cancelSetup()
        #expect(alerts.subscription == nil)
        #expect(rig.secrets.data == nil)

        alerts.prepare(server: draft.server, token: "test-access-token")
        let subscription = try #require(alerts.subscription)
        #expect(subscription.topic != draft.topic)
        alerts.enable()
        let config = try rig.savedConfig()
        #expect(config.phoneKey == nil)
        #expect(config.approval.isEmpty)
        #expect(config.onlyWhenAway)
        #expect(!config.sessionNameOnLockScreen)
        #expect(config.token == "test-access-token")
        #expect(rig.tokenUsed == config.token)
        #expect(config.keys?.alertTopic == subscription.topic)
        #expect(alerts.state == .enabled)
        #expect(await rig.transport.messages.isEmpty)

        let restored = rig.model()
        #expect(restored.state == .enabled)
        #expect(restored.subscription == subscription)
        restored.setPaused(true)
        #expect(restored.state == .disabled)
        #expect(try rig.savedConfig().paused)
        #expect(rig.model().state == .disabled)
        #expect(restored.transition(attention, from: .working) == nil)
        restored.setPaused(false)
        #expect(!((try rig.savedConfig()).paused))
        #expect(restored.state == .enabled)
        restored.unpair()
        #expect(restored.state == .unpaired)
        #expect(restored.subscription == nil)
        #expect(rig.secrets.data == nil)
        #expect(rig.model().state == .unpaired)
        #expect(restored.transition(attention, from: .working) == nil)
    }

    @Test(arguments: ["http://relay.example.test", "/ntfy", "https://", "https://a:b@relay.example.test",
                      "https://relay.example.test/?query=x", "https://relay.example.test/#fragment"])
    func rejectsInvalidDestination(_ destination: String) {
        let rig = Rig()
        let alerts = rig.model()
        alerts.prepare(server: destination, token: "")
        alerts.enable()
        #expect(alerts.issue == .invalidServer)
        #expect(alerts.subscription == nil)
        #expect(rig.secrets.data == nil)
        #expect(rig.transportBuilds == 0)
    }

    @Test func rejectsMalformedTokenAndRecoversFromSetupFailure() {
        let rig = Rig()
        let alerts = rig.model()
        alerts.prepare(server: RelayConfig.defaultServer, token: "line\nbreak")
        #expect(alerts.issue == .invalidToken)
        #expect(rig.transportBuilds == 0)
        rig.failTransportBuild = true
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        #expect(alerts.issue == .setupFailed)
        #expect(alerts.subscription == nil)
        rig.failTransportBuild = false
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        #expect(alerts.subscription != nil)
        #expect(alerts.issue == nil)
    }

    @Test func recoversFromUnreadableOrCorruptKeychainWithoutSending() {
        let rig = Rig()
        rig.secrets.failLoad = true
        let alerts = rig.model()
        #expect(alerts.state == .unavailable)
        #expect(alerts.issue == .loadFailed)
        #expect(alerts.transition(attentionSession(), from: .working) == nil)
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        #expect(alerts.subscription == nil)

        rig.secrets.failLoad = false
        rig.secrets.data = Data("bad record".utf8)
        alerts.restore()
        #expect(alerts.state == .unavailable)
        #expect(alerts.issue == .loadFailed)
        alerts.unpair()
        #expect(alerts.state == .unpaired)
        #expect(alerts.issue == nil)
        #expect(rig.secrets.data == nil)
    }

    @Test func failedWritesAllowRetryAndFailedRemovalStopsSending() async throws {
        let rig = Rig()
        let alerts = rig.model()
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        let subscription = try #require(alerts.subscription)
        rig.secrets.failSave = true
        alerts.enable()
        #expect(alerts.state == .unpaired)
        #expect(alerts.issue == .saveFailed)
        #expect(alerts.subscription == subscription)
        #expect(rig.secrets.data == nil)
        rig.secrets.failSave = false
        alerts.enable()
        #expect(alerts.state == .enabled)

        let queued = try #require(alerts.transition(attentionSession(), from: .working))
        rig.secrets.failSave = true
        alerts.setPaused(true)
        await queued.value
        #expect(await rig.transport.messages.isEmpty)
        #expect(alerts.state == .disabled)
        #expect(alerts.issue == .disableFailed)
        #expect(!(try rig.savedConfig().paused))
        rig.secrets.failSave = false
        alerts.setPaused(true)
        #expect(try rig.savedConfig().paused)
        alerts.setPaused(false)

        rig.secrets.failDelete = true
        alerts.unpair()
        #expect(alerts.state == .disabled)
        #expect(alerts.issue == .removeFailed)
        #expect(alerts.transition(attentionSession(), from: .working) == nil)
        #expect(rig.secrets.data != nil)
        rig.secrets.failDelete = false
        alerts.unpair()
        #expect(alerts.state == .unpaired)
        #expect(alerts.issue == nil)
        #expect(rig.secrets.data == nil)
    }

    @Test func liveHookPhaseSendsOnlyGenericAttentionAndSuppressesReplayAndDuplicates() async throws {
        _ = TestEnv.support
        let rig = Rig()
        let alerts = rig.paired()
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { _ in })
        var tasks: [Task<Void, Never>] = []
        var localPhases: [Phase] = []
        store.onTransition = { session, old in
            localPhases.append(session.phase)
            if let task = alerts.transition(session, from: old) { tasks.append(task) }
        }
        let event = envelope("PermissionRequest", session: "local-session-id", ts: 2, cwd: "/local/path",
                             extra: ["tool_name": "Bash", "tool_input": ["command": "local-command"]])
        store.ingest(envelope("PermissionRequest", session: "from-spool"), replay: true)
        store.ingest(envelope("StopFailure", session: "failed"))
        store.ingest(envelope("UserPromptSubmit", session: "finished", ts: 1))
        store.ingest(envelope("Stop", session: "finished", ts: 2))
        #expect(tasks.isEmpty)
        store.ingest(envelope("UserPromptSubmit", session: "local-session-id", ts: 1,
                              extra: ["prompt": "local-prompt"]))
        store.ingest(event)
        store.ingest(event)
        #expect(localPhases == [.error, .working, .yourTurn, .working, .attention])
        let task = try #require(tasks.first)
        #expect(tasks.count == 1)
        await task.value
        let sent = try #require(await rig.transport.messages.first)
        #expect(await rig.transport.messages.count == 1)
        #expect(sent.topic == alerts.subscription?.topic)
        #expect(sent.json["topic"] as? String == sent.topic)
        #expect(Set(sent.json.keys) == ["topic", "title", "message", "priority"])
        #expect(sent.json["title"] as? String == "Bellhop")
        #expect(sent.json["message"] as? String == "Claude needs you")
        #expect(sent.json["priority"] as? Int == 4)
    }

    @Test func neverQueuesWhilePresentAndRechecksBeforeSending() async throws {
        let rig = Rig()
        let alerts = rig.paired()
        let attention = attentionSession()
        rig.presence.away = false
        #expect(alerts.transition(attention, from: .working) == nil)
        rig.presence.away = true
        #expect(alerts.transition(attention, from: .attention) == nil)

        let queued = try #require(alerts.transition(attention, from: .working))
        rig.presence.away = false
        await queued.value
        #expect(await rig.transport.messages.isEmpty)
        #expect(rig.presence.thresholds == [180, 180, 180])
    }

    @Test func settingsNeverEnableAtDeskDeliveryOrLockScreenTitles() async throws {
        let rig = Rig()
        var config = RelayConfig(secret: Data(repeating: 1, count: 32))
        config.onlyWhenAway = false
        config.sessionNameOnLockScreen = true
        config.awayMinutes = 2
        config.alerts["claude"] = ["attention": false]
        rig.secrets.data = try StrictJSON.encode(config)
        let alerts = rig.model()
        #expect(alerts.transition(attentionSession(), from: .working) == nil)

        var codex = attentionSession()
        codex.agent = "codex"
        codex.title = "Local title"
        rig.presence.away = false
        #expect(alerts.transition(codex, from: .working) == nil)
        #expect(rig.presence.thresholds == [120])
        rig.presence.away = true
        let task = try #require(alerts.transition(codex, from: .working))
        await task.value
        #expect(await rig.transport.messages.first?.json["message"] as? String == "Codex needs you")
    }

    @Test func pendingNotificationsAreCancelledOnResolutionRemovalAndUnpair() async throws {
        let rig = Rig()
        let alerts = rig.paired()
        var attention = attentionSession()
        let cleared = try #require(alerts.transition(attention, from: .working))
        attention.phase = .working
        #expect(alerts.transition(attention, from: .attention) == nil)
        attention.phase = .attention
        let removed = try #require(alerts.transition(attention, from: .working))
        alerts.sessionRemoved(attention.id)
        let unpaired = try #require(alerts.transition(attention, from: .working))
        alerts.unpair()
        await cleared.value
        await removed.value
        await unpaired.value
        #expect(await rig.transport.messages.isEmpty)
    }

    @Test func lateFailureFromCancelledPairingDoesNotReplaceCurrentState() async throws {
        let rig = Rig()
        let alerts = rig.paired()
        let (started, start) = AsyncStream<Void>.makeStream()
        await rig.transport.holdNext(start)
        let pending = try #require(alerts.transition(attentionSession(), from: .working))
        for await _ in started { break }
        alerts.unpair()
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        alerts.enable()
        await rig.transport.failHeld()
        await pending.value
        #expect(alerts.state == .enabled)
        #expect(alerts.issue == nil)
    }

    @Test func failedDeliveryIsVisibleAndDoesNotRetry() async throws {
        let rig = Rig()
        let alerts = rig.paired()
        await rig.transport.failNext()
        let attention = attentionSession()
        let failure = try #require(alerts.transition(attention, from: .working))
        await failure.value
        #expect(alerts.issue == .deliveryFailed)
        let duplicate = try #require(alerts.transition(attention, from: .working))
        await duplicate.value
        #expect(await rig.transport.messages.count == 1)

        rig.clock.uptime += RateLimiter.alertKeyInterval
        let next = try #require(alerts.transition(attention, from: .working))
        await next.value
        #expect(await rig.transport.messages.count == 2)
        #expect(alerts.issue == nil)
    }

    @Test func rateLimitedAlertsAreNeverReplayedAfterReturningToTheMac() async throws {
        let rig = Rig()
        let alerts = rig.paired()
        for index in 0 ..< Int(RateLimiter.bucketSize) {
            let task = try #require(alerts.transition(attentionSession("from-turn-\(index)"), from: .working))
            await task.value
        }
        let held = try #require(alerts.transition(attentionSession("rate-limited"), from: .working))
        await held.value
        #expect(await rig.transport.messages.count == Int(RateLimiter.bucketSize))

        rig.presence.away = false
        var resolved = attentionSession("rate-limited")
        resolved.phase = .working
        #expect(alerts.transition(resolved, from: .attention) == nil)
        rig.clock.uptime += RateLimiter.bucketRefill
        rig.presence.away = true
        let fresh = try #require(alerts.transition(attentionSession("current-turn"), from: .working))
        await fresh.value
        #expect(await rig.transport.messages.count == Int(RateLimiter.bucketSize) + 1)
        #expect(await rig.transport.messages.last?.json["message"] as? String == "Claude needs you")
    }

    @Test func thePhoneMenuOpensSettingsWhenWired() throws {
        let support = TestEnv.support
        let alerts = Rig().model()
        let hooks = CodexHooks(hooksURL: { support.appendingPathComponent("absent-phone-test-hooks.json") },
                               runner: { _, _, _ in })
        let controller = IslandController(store: SessionStore(), history: HistoryStore(preview: []),
                                          codexHooks: hooks)
        #expect(controller.makeMenu().item(withTitle: "Phone Alerts…") == nil)
        var settings: PhoneAlertsWindow?
        controller.openPhoneAlerts = {
            _ = NSApplication.shared
            settings = PhoneAlertsWindow(alerts: alerts)
        }
        let item = try #require(controller.makeMenu().item(withTitle: "Phone Alerts…"))
        let target = try #require(item.target)
        let action = try #require(item.action)
        _ = (target as AnyObject).perform(action, with: item)
        let panel = try #require(settings?.window)
        let content = try #require(panel.contentView)
        #expect(panel.sharingType == .none)
        #expect(content.frame.width >= 390)
        #expect(content.frame.height > 100)
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        #expect(alerts.subscription != nil)
        panel.close()
        #expect(alerts.subscription == nil)
    }

    private func attentionSession(_ id: String = "local-session-id") -> AgentSession {
        var s = session(id)
        s.phase = .attention
        return s
    }
}

private enum PhoneFixtureError: Error { case failed }

private final class MemorySecrets: SecretStore {
    var data: Data?
    var failLoad = false
    var failSave = false
    var failDelete = false

    func load() throws -> Data? {
        if failLoad { throw PhoneFixtureError.failed }
        return data
    }

    func save(_ data: Data) throws {
        if failSave { throw PhoneFixtureError.failed }
        self.data = data
    }

    func delete() throws {
        if failDelete { throw PhoneFixtureError.failed }
        data = nil
    }
}

private final class PhonePresence: PresenceSource {
    var away = true
    var thresholds: [TimeInterval] = []

    func isAway(threshold: TimeInterval) -> Bool {
        thresholds.append(threshold)
        return away
    }
}

private final class PhoneClock: RelayClock {
    var now = t0
    var uptime: TimeInterval = 0
}

private actor PhoneTransport: AlertTransport {
    struct Publish {
        let topic: String
        let json: [String: Any]
    }

    private(set) var messages: [Publish] = []
    private var nextFails = false
    private var nextStarts: AsyncStream<Void>.Continuation?
    private var held: CheckedContinuation<Void, Error>?

    func failNext() { nextFails = true }

    func holdNext(_ started: AsyncStream<Void>.Continuation) { nextStarts = started }

    func failHeld() {
        held?.resume(throwing: PhoneFixtureError.failed)
        held = nil
    }

    func publish(topic: String, json: [String: Any]) async throws {
        messages.append(Publish(topic: topic, json: json))
        if nextFails {
            nextFails = false
            throw PhoneFixtureError.failed
        }
        if let started = nextStarts {
            nextStarts = nil
            try await withCheckedThrowingContinuation { continuation in
                held = continuation
                started.yield()
                started.finish()
            }
        }
    }

    nonisolated func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        Issue.record("Phone alerts must never subscribe to a relay stream")
        return AsyncThrowingStream { $0.finish() }
    }
}

@MainActor
private final class Rig {
    let secrets = MemorySecrets()
    let presence = PhonePresence()
    let clock = PhoneClock()
    let transport = PhoneTransport()
    var failTransportBuild = false
    private(set) var tokenUsed: String?
    private(set) var transportBuilds = 0
    private var seed: UInt8 = 0

    func model() -> PhoneAlerts {
        PhoneAlerts(secrets: secrets, presence: presence, clock: clock,
                    makeTransport: { _, token in
                        self.transportBuilds += 1
                        self.tokenUsed = token
                        if self.failTransportBuild { throw PhoneFixtureError.failed }
                        return self.transport
                    },
                    makeSecret: {
                        self.seed += 1
                        return Data(repeating: self.seed, count: 32)
                    })
    }

    func paired() -> PhoneAlerts {
        let alerts = model()
        alerts.prepare(server: RelayConfig.defaultServer, token: "")
        alerts.enable()
        return alerts
    }

    func savedConfig() throws -> RelayConfig {
        try JSONDecoder().decode(RelayConfig.self, from: #require(secrets.data))
    }
}

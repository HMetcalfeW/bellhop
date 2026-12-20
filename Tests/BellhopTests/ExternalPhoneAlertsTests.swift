import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

private enum ExternalPhoneTestFailure: Error { case unavailable }

private final class ExternalPhoneSecrets: SecretStore {
    var data: Data?
    var failLoad = false
    var failSave = false
    var failDelete = false
    var saveCount = 0

    func load() throws -> Data? {
        if failLoad { throw ExternalPhoneTestFailure.unavailable }
        return data
    }

    func save(_ data: Data) throws {
        saveCount += 1
        if failSave { throw ExternalPhoneTestFailure.unavailable }
        self.data = data
    }

    func delete() throws {
        if failDelete { throw ExternalPhoneTestFailure.unavailable }
        data = nil
    }
}

private final class ExternalPhonePresence: PresenceSource {
    var idle: TimeInterval = 0
    var locked = true
    var thresholds: [TimeInterval] = []

    func isAway(threshold: TimeInterval) -> Bool {
        thresholds.append(threshold)
        return locked || idle >= threshold
    }
}

private final class ExternalPhoneClock: RelayClock {
    var uptime: TimeInterval = 0
    var now: Date { Date(timeIntervalSince1970: 1_800_000_000 + uptime) }
}

private final class ExternalPhoneTransport: AlertTransport, @unchecked Sendable {
    struct Published: Equatable {
        let destination: String
        let topic: String?
        let title: String?
        let message: String?
        let priority: Int?
        let keys: Set<String>
        let rawJSON: String
    }

    private let lock = NSLock()
    var fails = false
    private var items: [Published] = []

    var attempts: [Published] { lock.withLock { items } }

    func publish(topic: String, json: [String: Any]) async throws {
        let rawData = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let rawJSON = String(decoding: rawData, as: UTF8.self)
        let entry = Published(
            destination: topic,
            topic: json["topic"] as? String,
            title: json["title"] as? String,
            message: json["message"] as? String,
            priority: json["priority"] as? Int,
            keys: Set(json.keys),
            rawJSON: rawJSON
        )
        let shouldFail = lock.withLock {
            items.append(entry)
            return fails
        }
        if shouldFail { throw ExternalPhoneTestFailure.unavailable }
    }

    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        Issue.record("Outbound external alerts must never open a reply stream")
        return AsyncThrowingStream { $0.finish() }
    }
}

private final class LockedUnixClock: @unchecked Sendable {
    private let lock = NSLock()
    private var unix: Int64 = 1_800_000_000

    var value: Int64 {
        get { lock.withLock { unix } }
        set { lock.withLock { unix = newValue } }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class ExternalPhoneState {
    var externalEnabled = true
    var auditEntries: [RelayAuditEntry] = []
}

@MainActor
private final class ExternalPhoneRig {
    let secrets = ExternalPhoneSecrets()
    let presence = ExternalPhonePresence()
    let clock = ExternalPhoneClock()
    let transport = ExternalPhoneTransport()
    private let stateBox = ExternalPhoneState()
    var auditEntries: [RelayAuditEntry] {
        get { stateBox.auditEntries }
        set { stateBox.auditEntries = newValue }
    }
    var externalEnabled: Bool {
        get { stateBox.externalEnabled }
        set { stateBox.externalEnabled = newValue }
    }
    private let storeClock = LockedUnixClock()
    var storeNowUnix: Int64 {
        get { storeClock.value }
        set { storeClock.value = newValue }
    }
    let externalStore: ExternalNoticeStore
    let service: PhoneNotifications
    var pendingTasks: [Task<Result<Void, PhoneNotifications.Failure>, Never>] = []
    var generation: UInt64 = 0

    nonisolated static func pairing(withPhoneKey: Bool = false) -> RelayConfig {
        let phoneKey = withPhoneKey ? RelayTestPhone().publicKey : nil
        return RelayConfig(secret: Data(repeating: 0x37, count: 32), phoneKey: phoneKey)
    }

    init(config: RelayConfig? = ExternalPhoneRig.pairing(), externalEnabled: Bool = true) throws {
        stateBox.externalEnabled = externalEnabled
        secrets.data = try config.map(StrictJSON.encode)
        let storeClock = self.storeClock
        externalStore = ExternalNoticeStore(
            now: { storeClock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: { work in MainActor.assumeIsolated(work) },
            resolveWorktree: { $0 }
        )
        let transport = self.transport
        let stateBox = self.stateBox
        service = PhoneNotifications(
            secrets: secrets,
            presence: presence,
            clock: clock,
            makeTransport: { _, _ in transport },
            externalAlertsEnabled: { stateBox.externalEnabled },
            audit: { entry in stateBox.auditEntries.append(entry) }
        )
        externalStore.onAlert = { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let task = self.service.externalAlert(event) {
                    self.pendingTasks.append(task)
                }
            }
        }
        generation = externalStore.activate()
    }

    func makeNotice(
        id: String = "gh:repo:987654321:pr:42",
        eventID: String = "dm:event-1",
        kind: ExternalNoticeKind = .readyToMerge,
        urgency: ExternalNoticeUrgency = .attention,
        title: String = "SECRET-TITLE PR #42",
        detail: String = "SECRET-DETAIL checks green",
        worktree: String = "/Users/secret-owner/private-worktree",
        url: String = "https://github.com/secret-owner/secret-repo/pull/42",
        ttl: Int64 = 3_600,
        reconcile: Bool = false
    ) throws -> ExternalNotice {
        let frameJSON: [String: Any] = [
            "schema": "bellhop.external.v1",
            "kind": "snapshot",
            "source": "secret-source",
            "notices": [[
                "id": id,
                "event_id": eventID,
                "kind": kind.rawValue,
                "urgency": urgency.rawValue,
                "title": title,
                "detail": detail,
                "worktree": worktree,
                "url": url,
                "expires_at_unix": storeNowUnix + ttl,
                "reconcile": reconcile,
            ]],
        ]
        let data = try JSONSerialization.data(withJSONObject: frameJSON)
        let decoded = try ExternalWire.decodeFrame(data, effectiveNowUnix: storeNowUnix)
        guard case .snapshot(_, let notices) = decoded else {
            throw ExternalPhoneTestFailure.unavailable
        }
        return try #require(notices.first)
    }

    @discardableResult
    func drainTasks() async -> [Result<Void, PhoneNotifications.Failure>] {
        let tasks = pendingTasks
        pendingTasks.removeAll()
        var results: [Result<Void, PhoneNotifications.Failure>] = []
        for task in tasks {
            results.append(await task.value)
        }
        return results
    }
}

@Suite struct ExternalPhoneAlertsTests {
    // MARK: - Preference storage and controller wiring

    private static func userDefaultsViolations(in text: String, file: String) -> [String] {
        let forbidden = "User" + "Defaults"
        var hits: [String] = []
        for (idx, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
        where line.contains(forbidden) {
            hits.append("\(file):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))")
        }
        return hits
    }

    @Test func phoneRelayApprovalAndDecisionServerSourcesContainZeroUserDefaultsMentions() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Bellhop", isDirectory: true)
        let entries = try FileManager.default.contentsOfDirectory(atPath: sourcesDir.path).sorted()
        let guarded = entries.filter { name in
            guard name.hasSuffix(".swift") else { return false }
            return name.hasPrefix("Phone")
                || name.hasPrefix("Relay")
                || name.hasPrefix("Approval")
                || name == "DecisionServer.swift"
        }
        let expectedMinimum: Set<String> = [
            "PhoneNotifications.swift",
            "PhonePairing.swift",
            "PhonePairingView.swift",
            "PhoneQRImage.swift",
            "PhoneSettingsModel.swift",
            "PhoneSettingsView.swift",
            "RelayAudit.swift",
            "RelayCrypto.swift",
            "RelayPolicy.swift",
            "RelayProtocol.swift",
            "RelaySeams.swift",
            "ApprovalCardView.swift",
            "ApprovalCoordinator.swift",
            "ApprovalPending.swift",
            "DecisionServer.swift",
        ]
        #expect(expectedMinimum.isSubset(of: Set(guarded)))

        var violations: [String] = []
        for file in guarded {
            let contents = try String(contentsOf: sourcesDir.appendingPathComponent(file), encoding: .utf8)
            violations += Self.userDefaultsViolations(in: contents, file: file)
        }
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")

        // Prove the check catches both code and comment mentions.
        let sample = "import Foundation\n// Reads User" + "Defaults\nlet d = User" + "Defaults.standard\n"
        #expect(Self.userDefaultsViolations(in: sample, file: "PhoneSample.swift").count == 2)
    }

    @Test func prefsExternalPhoneAlertsDefaultsToFalseAndRequiresRealBooleans() throws {
        let suiteName = "dev.bellhop.tests.external-phone-pref.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!Prefs.externalPhoneAlerts(in: defaults))
        defaults.set(1, forKey: Prefs.externalPhoneAlertsKey)
        #expect(!Prefs.externalPhoneAlerts(in: defaults), "an integer 1 must not bridge to true")
        defaults.set("true", forKey: Prefs.externalPhoneAlertsKey)
        #expect(!Prefs.externalPhoneAlerts(in: defaults), "a string must not bridge to true")

        Prefs.setExternalPhoneAlerts(true, in: defaults)
        #expect(Prefs.externalPhoneAlerts(in: defaults))
        Prefs.setExternalPhoneAlerts(false, in: defaults)
        #expect(!Prefs.externalPhoneAlerts(in: defaults))
    }

    @MainActor
    private func makeControllerRig(
        defaults: UserDefaults,
        secrets: ExternalPhoneSecrets
    ) throws -> (controller: IslandController, model: SettingsModel, notifications: PhoneNotifications, linkChanges: LockedCounter) {
        _ = TestEnv.support
        let transport = ExternalPhoneTransport()
        let notifications = PhoneNotifications(
            secrets: secrets,
            presence: ExternalPhonePresence(),
            clock: ExternalPhoneClock(),
            makeTransport: { _, _ in transport },
            externalAlertsEnabled: { Prefs.externalPhoneAlerts(in: defaults) }
        )
        let linkChanges = LockedCounter()
        notifications.onApprovalLinkChange = { linkChanges.increment() }

        let controller = IslandController(
            store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
            history: HistoryStore(preview: []),
            codexHooks: fakeCodexHooks(),
            taskUsage: tempTaskUsage(),
            phoneNotifications: notifications
        )
        controller.runHooks = { _, _ in }
        var controls = fakeGeneralControls()
        controls.externalPhoneAlerts = { Prefs.externalPhoneAlerts(in: defaults) }
        controls.setExternalPhoneAlerts = { Prefs.setExternalPhoneAlerts($0, in: defaults) }
        controller.general = controls
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        let soundSettings = SoundSettingsStore(
            file: soundTempDir().appendingPathComponent("sounds.json"),
            legacySound: { false }
        )
        controller.soundStore = soundSettings
        controller.soundLibrary = SoundLibrary(roots: [])
        controller.sounds = SoundPlayer(store: soundSettings, library: controller.soundLibrary, output: RecordingOutput())

        controller.wireSettings()
        let model = try #require(controller.settingsModel)
        return (controller, model, notifications, linkChanges)
    }

    @MainActor
    @Test func controllerBridgesExternalPhoneAlertsThroughGeneralControlsWithoutKeychainMutation() throws {
        let suiteName = "dev.bellhop.tests.controller-external-phone.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let secrets = ExternalPhoneSecrets()
        secrets.data = try StrictJSON.encode(ExternalPhoneRig.pairing(withPhoneKey: true))
        let (controller, model, _, linkChanges) = try makeControllerRig(defaults: defaults, secrets: secrets)
        defer { _ = controller }
        model.perform(.open)
        model.perform(.openPage(.phone))
        #expect(!model.phone.externalAlertsEnabled)
        #expect(!Prefs.externalPhoneAlerts(in: defaults))

        model.perform(.phone(.toggleExternalAlerts))
        #expect(model.phone.externalAlertsEnabled)
        #expect(Prefs.externalPhoneAlerts(in: defaults))
        #expect(secrets.saveCount == 0, "toggling external phone alerts must never rewrite RelayConfig in Keychain")
        #expect(linkChanges.value == 0, "waiting phone approvals must never be disturbed")

        model.perform(.phone(.toggleExternalAlerts))
        #expect(!model.phone.externalAlertsEnabled)
        #expect(!Prefs.externalPhoneAlerts(in: defaults))
        #expect(secrets.saveCount == 0)
    }

    @MainActor
    @Test func openHydratesExternalPhoneAlertsFromDefaults() throws {
        let suiteName = "dev.bellhop.tests.hydrate-external-phone.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        Prefs.setExternalPhoneAlerts(true, in: defaults)

        let secrets = ExternalPhoneSecrets()
        secrets.data = try StrictJSON.encode(ExternalPhoneRig.pairing(withPhoneKey: true))
        let (controller, model, _, _) = try makeControllerRig(defaults: defaults, secrets: secrets)
        defer { _ = controller }
        #expect(model.phone.externalAlertsEnabled, "wireSettings hydrates from defaults via readGeneral")
        model.phone.externalAlertsEnabled = false
        model.perform(.open)
        #expect(model.phone.externalAlertsEnabled, "opening settings re-hydrates from defaults via readGeneral")
    }

    @MainActor
    @Test func successfulDisconnectResetsExternalPhoneAlertsWhileFailedDeletePreservesIt() throws {
        let suiteName = "dev.bellhop.tests.disconnect-external-phone.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        Prefs.setExternalPhoneAlerts(true, in: defaults)

        let secrets = ExternalPhoneSecrets()
        secrets.data = try StrictJSON.encode(ExternalPhoneRig.pairing(withPhoneKey: true))
        let (controller, model, notifications, _) = try makeControllerRig(defaults: defaults, secrets: secrets)
        defer { _ = controller }
        model.perform(.open)
        model.perform(.openPage(.phone))
        #expect(model.phone.externalAlertsEnabled)
        #expect(Prefs.externalPhoneAlerts(in: defaults))

        secrets.failDelete = true
        model.perform(.phone(.askDisconnect))
        model.perform(.phone(.confirmDisconnect))
        #expect(notifications.pendingStop == .disconnect)
        #expect(model.phone.externalAlertsEnabled, "pending disconnect must keep the preference until Keychain deletion succeeds")
        #expect(Prefs.externalPhoneAlerts(in: defaults))

        secrets.failDelete = false
        model.perform(.phone(.confirmDisconnect))
        #expect(notifications.state == .unpaired)
        #expect(!model.phone.externalAlertsEnabled)
        #expect(!Prefs.externalPhoneAlerts(in: defaults))

        _ = try notifications.installPairing(ExternalPhoneRig.pairing(withPhoneKey: true))
        model.perform(.back)
        model.perform(.back)
        model.perform(.open)
        model.perform(.openPage(.phone))
        #expect(!model.phone.externalAlertsEnabled, "a subsequent pairing starts with external alerts off")
        #expect(!Prefs.externalPhoneAlerts(in: defaults))
    }

    // MARK: - Guards, gates, closed vocabulary, and dedup

    @MainActor
    @Test func infoAlertsWithNilNtfyMessageExitBeforePresenceOrRateLimitConsumption() async throws {
        let rig = try ExternalPhoneRig()
        let callbackCounter = LockedCounter()
        let existingCallback = rig.externalStore.onAlert
        rig.externalStore.onAlert = { event in
            callbackCounter.increment()
            existingCallback?(event)
        }

        // Emit 6 alert-eligible `info` notices (3 attention + 3 error); all have `ntfyMessage == nil`.
        var infoNotices: [ExternalNotice] = []
        for idx in 1...6 {
            let urgency: ExternalNoticeUrgency = idx.isMultiple(of: 2) ? .error : .attention
            infoNotices.append(try rig.makeNotice(
                id: "info-\(idx)",
                eventID: "ev-info-\(idx)",
                kind: .info,
                urgency: urgency
            ))
        }
        let ack = rig.externalStore.applySnapshot(
            source: "cli-source",
            notices: infoNotices,
            generation: rig.generation
        )
        #expect(ack == .snapshotOK(accepted: 6))
        #expect(callbackCounter.value == 6, "ExternalNoticeStore still fires onAlert for alert-eligible info notices")
        #expect(rig.pendingTasks.isEmpty, "PhoneNotifications must return nil immediately when ntfyMessage is nil")
        #expect(rig.presence.thresholds.isEmpty, "nil ntfyMessage must exit before querying presence")
        #expect(rig.transport.attempts.isEmpty)
        #expect(rig.auditEntries.isEmpty)

        // All 4 burst tokens must still be intact immediately afterwards.
        rig.storeNowUnix += 61
        var prNotices: [ExternalNotice] = []
        for idx in 1...4 {
            prNotices.append(try rig.makeNotice(
                id: "pr-\(idx)",
                eventID: "ev-pr-\(idx)",
                kind: .readyToMerge,
                urgency: .attention
            ))
        }
        #expect(rig.externalStore.applySnapshot(source: "doorman", notices: prNotices, generation: rig.generation)
                == .snapshotOK(accepted: 4))
        let outcomes = await rig.drainTasks()
        #expect(outcomes.count == 4 && outcomes.allSatisfy { (try? $0.get()) != nil })
        #expect(rig.transport.attempts.count == 4)
    }

    @MainActor
    @Test func everyExternalAlertGateBlocksWhenClosedAndAllowsWhenOpen() async throws {
        // 1. Default off (`externalAlertsEnabled == false`).
        let defaultOffService = PhoneNotifications(
            secrets: ExternalPhoneSecrets(),
            presence: ExternalPhonePresence(),
            clock: ExternalPhoneClock(),
            makeTransport: { _, _ in ExternalPhoneTransport() }
        )
        #expect(!defaultOffService.externalAlertsEnabled())

        let rig = try ExternalPhoneRig(externalEnabled: false)
        let firstNotice = try rig.makeNotice(id: "pr-1", eventID: "e1")
        let behavior = try #require(firstNotice.behavior)
        let directEvent = ExternalAlertEvent(
            source: "doorman",
            notice: firstNotice,
            behavior: behavior,
            generation: rig.generation
        )
        #expect(rig.service.externalAlert(directEvent) == nil, "gated off when externalPhoneAlerts is false")

        // 2. Unpaired and unavailable states.
        let unpairedRig = try ExternalPhoneRig(config: nil, externalEnabled: true)
        #expect(unpairedRig.service.state == .unpaired)
        #expect(unpairedRig.service.externalAlert(directEvent) == nil)

        unpairedRig.secrets.data = Data("corrupt".utf8)
        unpairedRig.service.reload()
        #expect(unpairedRig.service.state == .unavailable)
        #expect(unpairedRig.service.externalAlert(directEvent) == nil)

        // 3. Paired + opted in, but paused.
        rig.externalEnabled = true
        try rig.service.setPaused(true)
        #expect(rig.service.externalAlert(directEvent) == nil)
        try rig.service.setPaused(false)

        // 4. `pendingStop != nil` (failed pause save, then failed unpair delete).
        rig.secrets.failSave = true
        #expect(throws: PhoneNotifications.Failure.pauseFailed) { try rig.service.setPaused(true) }
        #expect(rig.service.pendingStop == .pause)
        #expect(rig.service.externalAlert(directEvent) == nil)
        rig.secrets.failSave = false
        try rig.service.setPaused(false)
        #expect(rig.service.pendingStop == nil)

        let disconnectStopRig = try ExternalPhoneRig(externalEnabled: true)
        disconnectStopRig.secrets.failDelete = true
        #expect(throws: PhoneNotifications.Failure.unpairFailed) { try disconnectStopRig.service.unpair() }
        #expect(disconnectStopRig.service.pendingStop == .disconnect)
        #expect(disconnectStopRig.service.externalAlert(directEvent) == nil)

        // 5. `onlyWhenAway` + `awayMinutes` threshold.
        rig.presence.locked = false
        rig.presence.idle = 179
        #expect(rig.service.externalAlert(directEvent) == nil, "at desk below 3 min threshold")
        rig.presence.idle = 180
        let awaySend = try #require(rig.service.externalAlert(directEvent))
        try await awaySend.value.get()
        #expect(rig.transport.attempts.count == 1)

        // Returning to desk after enqueue but before task execution cancels without consuming budget.
        let cancelledBeforeRun = try #require(rig.service.externalAlert(directEvent))
        rig.presence.idle = 0
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await cancelledBeforeRun.value.get() }
        #expect(rig.transport.attempts.count == 1)

        // Disabling external alerts after enqueue but before task execution cancels without consuming budget.
        rig.presence.idle = 180
        let disabledBeforeRun = try #require(rig.service.externalAlert(directEvent))
        rig.externalEnabled = false
        await #expect(throws: PhoneNotifications.Failure.cancelled) { try await disabledBeforeRun.value.get() }
        #expect(rig.transport.attempts.count == 1)
        rig.externalEnabled = true

        // `onlyWhenAway == false` sends even while at desk.
        try rig.service.setOnlyWhenAway(false)
        let alwaysSend = try #require(rig.service.externalAlert(directEvent))
        try await alwaysSend.value.get()
        #expect(rig.transport.attempts.count == 2)

        // 6. Rate limiter burst 4 -> 5th rate-limited with audit -> 60 s refill recovers.
        let t3 = try #require(rig.service.externalAlert(directEvent))
        let t4 = try #require(rig.service.externalAlert(directEvent))
        try await t3.value.get()
        try await t4.value.get()
        #expect(rig.transport.attempts.count == 4)

        let limited = try #require(rig.service.externalAlert(directEvent))
        await #expect(throws: PhoneNotifications.Failure.rateLimited) { try await limited.value.get() }
        #expect(rig.transport.attempts.count == 4)
        let drop = try #require(rig.auditEntries.last { $0.event == .alertDropped })
        #expect(drop.reason == "rate_limit" && drop.agent == nil && drop.sid == nil)

        rig.clock.uptime += 60
        let recovered = try #require(rig.service.externalAlert(directEvent))
        try await recovered.value.get()
        #expect(rig.transport.attempts.count == 5)
    }

    enum ChangeBeforePhoneDelivery: CaseIterable { case none, dismiss, replace }

    @MainActor
    @Test(arguments: ChangeBeforePhoneDelivery.allCases)
    func connectedStoreSendsOnlyWhileTheAlertedNoticeIsCurrent(_ change: ChangeBeforePhoneDelivery) async throws {
        _ = TestEnv.support
        let rig = try ExternalPhoneRig()
        let store = rig.externalStore
        store.onAlert = nil
        let controller = IslandController(
            store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
            history: HistoryStore(preview: []),
            externalStore: store,
            codexHooks: fakeCodexHooks(),
            taskUsage: tempTaskUsage(),
            phoneNotifications: rig.service
        )
        defer { withExtendedLifetime(controller) {} }
        controller.runHooks = { _, _ in }
        controller.general = fakeGeneralControls()
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        let sounds = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sounds.json"),
                                        legacySound: { false })
        controller.sounds = SoundPlayer(store: sounds, library: SoundLibrary(roots: []), output: RecordingOutput())
        controller.connectStore()

        let notice = try rig.makeNotice(worktree: "")
        #expect(store.applySnapshot(source: "doorman", notices: [notice], generation: rig.generation)
                == .snapshotOK(accepted: 1))
        let queued = rig.service.pendingExternalAlertTasks
        #expect(queued.count == 1)
        let delivery = try #require(queued.first)

        switch change {
        case .none:
            try await delivery.value.get()
            #expect(rig.transport.attempts.map(\.message) == ["Local PR signal \u{00B7} ready to merge"])
        case .dismiss:
            #expect(store.dismiss(source: "doorman", id: notice.id))
        case .replace:
            let replacement = try rig.makeNotice(id: notice.id, eventID: "replacement", worktree: "", reconcile: true)
            #expect(store.applySnapshot(source: "doorman", notices: [replacement], generation: rig.generation)
                    == .snapshotOK(accepted: 1))
        }
        if change != .none {
            await #expect(throws: PhoneNotifications.Failure.cancelled) { try await delivery.value.get() }
            #expect(rig.transport.attempts.isEmpty)
        }
    }

    @MainActor
    @Test func queuedDeliveryRechecksTheSignalBeforeStartingTransport() async throws {
        enum Change: CaseIterable { case dismiss, replace, expire, shutdown }
        for change in Change.allCases {
            let rig = try ExternalPhoneRig()
            let store = rig.externalStore
            store.onAlert = nil
            let notice = try rig.makeNotice(worktree: "")
            #expect(store.applySnapshot(source: "doorman", notices: [notice], generation: rig.generation)
                    == .snapshotOK(accepted: 1))
            let current = store.activeSnapshot()
            let order = try #require(current.notices.first?.receivedOrder)
            let behavior = try #require(notice.behavior)
            let event = ExternalAlertEvent(source: "doorman", notice: notice, behavior: behavior, generation: current.generation)
            let queued = try #require(rig.service.externalAlert(event) {
                let latest = store.activeSnapshot()
                return latest.generation == current.generation && latest.notices.contains { $0.receivedOrder == order }
            })
            switch change {
            case .dismiss:
                #expect(store.dismiss(source: "doorman", id: notice.id, receivedOrder: order))
            case .replace:
                let replacement = try rig.makeNotice(eventID: "replacement", worktree: "", reconcile: true)
                #expect(store.applySnapshot(source: "doorman", notices: [replacement], generation: rig.generation)
                        == .snapshotOK(accepted: 1))
            case .expire:
                rig.storeNowUnix = notice.expiresAtUnix
            case .shutdown:
                store.deactivate()
            }
            await #expect(throws: PhoneNotifications.Failure.cancelled) { try await queued.value.get() }
            #expect(rig.transport.attempts.isEmpty)
        }
    }

    @MainActor
    @Test func closedVocabularyPayloadsNeverLeakNoticeMetadataEvenWithLockScreenTitlesEnabled() async throws {
        var config = ExternalPhoneRig.pairing(withPhoneKey: true)
        config.sessionNameOnLockScreen = true
        config.approval = ["claude": true]
        let rig = try ExternalPhoneRig(config: config, externalEnabled: true)

        let expectedByPair: [(ExternalNoticeKind, ExternalNoticeUrgency, String?, Int)] = [
            (.readyToMerge, .attention, "Local PR signal \u{00B7} ready to merge", 4),
            (.reviewPassed, .done, "Local PR signal \u{00B7} review passed", 3),
            (.changesRequested, .attention, "Local PR signal \u{00B7} review feedback", 4),
            (.ciFailed, .error, "Local PR signal \u{00B7} checks failed", 3),
            (.conflict, .error, "Local PR signal \u{00B7} merge conflict", 3),
            (.needsUpdate, .attention, nil, 0),
            (.merged, .done, "Local PR signal \u{00B7} merged", 3),
            (.mergedDifferentHead, .attention, "Local PR signal \u{00B7} merge needs review", 4),
            (.closed, .done, nil, 0),
            (.staleHead, .done, nil, 0),
            (.incompleteSnapshot, .error, nil, 0),
            (.policyBlocked, .error, nil, 0),
            (.info, .done, nil, 0),
            (.info, .attention, nil, 0),
            (.info, .error, nil, 0),
        ]
        #expect(expectedByPair.count == ExternalWire.legalPairs.count)

        var expectedMessages: [(String, Int)] = []
        for (idx, item) in expectedByPair.enumerated() {
            let notice = try rig.makeNotice(
                id: "gh:repo:999888777:pr:\(100 + idx)",
                eventID: "dm:secret-event-\(idx)",
                kind: item.0,
                urgency: item.1,
                title: "CONFIDENTIAL-TITLE-\(idx)",
                detail: "CONFIDENTIAL-DETAIL-\(idx)",
                worktree: "/Users/confidential/worktree-\(idx)",
                url: "https://github.com/confidential-org/confidential-repo/pull/\(100 + idx)"
            )
            let ack = rig.externalStore.applySnapshot(
                source: "secret-src",
                notices: [notice],
                generation: rig.generation
            )
            #expect(ack == .snapshotOK(accepted: 1))
            let results = await rig.drainTasks()
            if let text = item.2 {
                #expect(results.count == 1)
                try results.first?.get()
                expectedMessages.append((text, item.3))
                rig.clock.uptime += 60
                rig.storeNowUnix += 61
            } else {
                #expect(results.isEmpty, "\(item.0.rawValue)/\(item.1.rawValue) must not enqueue ntfy")
            }
        }

        #expect(rig.transport.attempts.count == 7)
        #expect(rig.transport.attempts.map { ($0.message ?? "", $0.priority ?? 0) }.elementsEqual(expectedMessages, by: ==))

        let forbiddenFragments = [
            "CONFIDENTIAL", "confidential", "secret-src", "999888777",
            "dm:secret", "worktree-", "github.com", "click",
        ]
        for attempt in rig.transport.attempts {
            #expect(attempt.keys == ["topic", "title", "message", "priority"])
            #expect(attempt.title == "Bellhop")
            #expect(attempt.destination == rig.service.subscription?.topic)
            #expect(attempt.topic == attempt.destination)
            for fragment in forbiddenFragments {
                #expect(!attempt.rawJSON.contains(fragment), "leaked \(fragment) in \(attempt.rawJSON)")
            }
        }
        for entry in rig.auditEntries {
            let line = String(decoding: try RelayAudit.encode(entry, at: rig.clock.now), as: UTF8.self)
            for fragment in forbiddenFragments {
                #expect(!line.contains(fragment), "leaked \(fragment) in audit line \(line)")
            }
        }
    }

    @MainActor
    @Test func reconcileAndRepeatedEventIDsStaySilentWhileNewEventEdgesSendOnce() async throws {
        let rig = try ExternalPhoneRig(externalEnabled: true)

        // 1. Reconcile snapshot on startup/recovery sends zero phone alerts.
        let reconciled = try rig.makeNotice(id: "gh:repo:1:pr:7", eventID: "dm:e1", kind: .readyToMerge,
                                            urgency: .attention, reconcile: true)
        #expect(rig.externalStore.applySnapshot(source: "doorman", notices: [reconciled], generation: rig.generation)
                == .snapshotOK(accepted: 1))
        #expect((await rig.drainTasks()).isEmpty)
        #expect(rig.transport.attempts.isEmpty)

        // Defense-in-depth: direct call with a `reconcile: true` notice is also rejected.
        let reconciledBehavior = try #require(reconciled.behavior)
        #expect(rig.service.externalAlert(ExternalAlertEvent(
            source: "doorman",
            notice: reconciled,
            behavior: reconciledBehavior,
            generation: rig.generation
        )) == nil)

        // 2. First live edge (`reconcile: false`) sends once.
        let firstEdge = try rig.makeNotice(id: "gh:repo:1:pr:7", eventID: "dm:e1", kind: .readyToMerge,
                                           urgency: .attention, reconcile: false)
        #expect(rig.externalStore.applySnapshot(source: "doorman", notices: [firstEdge], generation: rig.generation)
                == .snapshotOK(accepted: 1))
        let firstResults = await rig.drainTasks()
        #expect(firstResults.count == 1)
        try firstResults.first?.get()
        #expect(rig.transport.attempts.map(\.message) == ["Local PR signal \u{00B7} ready to merge"])

        // 3. Subsequent ticks repeating the same `(id, event_id)` (even with `reconcile: false` or `true`) do not re-send.
        rig.clock.uptime += 60
        rig.storeNowUnix += 60
        let repeatFalse = try rig.makeNotice(id: "gh:repo:1:pr:7", eventID: "dm:e1", kind: .readyToMerge,
                                             urgency: .attention, reconcile: false)
        let repeatTrue = try rig.makeNotice(id: "gh:repo:1:pr:7", eventID: "dm:e1", kind: .readyToMerge,
                                            urgency: .attention, reconcile: true)
        for notice in [repeatFalse, repeatTrue] {
            #expect(rig.externalStore.applySnapshot(source: "doorman", notices: [notice], generation: rig.generation)
                    == .snapshotOK(accepted: 1))
            #expect((await rig.drainTasks()).isEmpty)
        }
        #expect(rig.transport.attempts.count == 1)

        // 4. A new `event_id` edge (`merged`) sends once.
        let mergedEdge = try rig.makeNotice(id: "gh:repo:1:pr:7", eventID: "dm:e2", kind: .merged,
                                            urgency: .done, reconcile: false)
        #expect(rig.externalStore.applySnapshot(source: "doorman", notices: [mergedEdge], generation: rig.generation)
                == .snapshotOK(accepted: 1))
        let secondResults = await rig.drainTasks()
        #expect(secondResults.count == 1)
        try secondResults.first?.get()
        #expect(rig.transport.attempts.compactMap(\.message) == [
            "Local PR signal \u{00B7} ready to merge",
            "Local PR signal \u{00B7} merged",
        ])
    }

    @MainActor
    @Test func externalAlertTransportFailureSetsDeliveryFailedAndAuditsWithoutMetadata() async throws {
        let rig = try ExternalPhoneRig(externalEnabled: true)
        rig.transport.fails = true
        let notice = try rig.makeNotice(
            id: "gh:repo:444:pr:9",
            eventID: "dm:secret-failure",
            kind: .readyToMerge,
            urgency: .attention,
            title: "SECRET-FAIL-TITLE",
            detail: "SECRET-FAIL-DETAIL",
            worktree: "/Users/secret/fail-worktree",
            url: "https://github.com/secret-org/secret-repo/pull/9"
        )
        #expect(rig.externalStore.applySnapshot(source: "secret-src", notices: [notice], generation: rig.generation)
                == .snapshotOK(accepted: 1))
        let results = await rig.drainTasks()
        #expect(results.count == 1)
        #expect(throws: PhoneNotifications.Failure.deliveryFailed) {
            try results.first?.get()
        }
        #expect(rig.service.deliveryFailed)

        let entry = try #require(rig.auditEntries.last { $0.event == .relayError })
        #expect(entry.agent == nil && entry.sid == nil && entry.rid == nil && entry.reason == nil)
        let line = String(decoding: try RelayAudit.encode(entry, at: rig.clock.now), as: UTF8.self)
        for fragment in ["SECRET-FAIL", "secret-src", "secret-failure", "fail-worktree", "github.com"] {
            #expect(!line.contains(fragment), "leaked \(fragment) in audit line \(line)")
        }
    }
}

import BellhopSupport
import Foundation
import Observation

/// What the approval coordinator may read of the pairing: a QR pairing that is armed to send
/// (not paused, no stop pending). The coordinator never opens the Keychain; this is its only view.
struct ApprovalLink {
    let config: RelayConfig
    let keys: RelayKeys
    let transport: AlertTransport
}

/// Outbound alerts for the shared phone relay pairing.
@MainActor @Observable
final class PhoneNotifications {
    struct Preferences: Equatable {
        let paused: Bool
        let onlyWhenAway: Bool
        let awayMinutes: Int
        let sessionNameOnLockScreen: Bool
        fileprivate let alerts: [String: [String: Bool]]
        /// False for a manual pairing: it has no phone key, so approval cannot be offered.
        let canApprove: Bool
        fileprivate let approval: [String: Bool]

        func alertEnabled(bucket: String, moment: SoundMoment) -> Bool {
            RelayConfig.alertEnabled(alerts, bucket: bucket, moment: moment.rawValue)
        }

        func approvalEnabled(bucket: String) -> Bool {
            RelayConfig.approvalEnabled(approval, bucket: bucket)
        }
    }

    enum State: Equatable {
        case unpaired, paired(Preferences), unavailable
    }

    enum Installation: Equatable { case verified, savedNeedsVerification }

    enum PendingStop: Equatable {
        case pause, disconnect

        var failure: Failure {
            switch self {
            case .pause: .pauseFailed
            case .disconnect: .unpairFailed
            }
        }
    }

    struct Subscription: Equatable {
        let server: String
        let topic: String
    }

    enum Failure: LocalizedError, Equatable {
        case storageUnavailable, saveFailed, invalidPairing, alreadyPaired, notPaired
        case pauseFailed, unpairFailed, invalidThreshold
        case paused, testInProgress, rateLimited, deliveryFailed, cancelled, approvalUnavailable

        var errorDescription: String? {
            switch self {
            case .storageUnavailable: "Bellhop couldn't read the phone pairing from Keychain."
            case .saveFailed: "Bellhop couldn't save the phone settings to Keychain."
            case .invalidPairing: "The phone pairing is invalid."
            case .alreadyPaired: "Disconnect the paired phone before pairing again."
            case .notPaired: "Pair your phone to use phone notifications."
            case .pauseFailed:
                "Alerts are paused for this run and may resume after restarting Bellhop. Retry saving the pause in Keychain."
            case .unpairFailed:
                "Alerts are stopped for this run and may resume after restarting Bellhop. "
                    + "Retry disconnecting to remove the pairing from Keychain."
            case .invalidThreshold: "The away time must be at least one minute."
            case .paused: "Resume phone notifications to send a test."
            case .testInProgress: "A test notification is already sending."
            case .rateLimited: "Too many recent notifications. Try again later."
            case .deliveryFailed: "Bellhop couldn't send the notification to ntfy."
            case .cancelled: "The notification was cancelled."
            case .approvalUnavailable: "Approving from your phone needs a phone paired with the QR code."
            }
        }
    }

    private struct Pairing {
        var config: RelayConfig
        let subscription: Subscription
        let transport: AlertTransport
    }

    private struct Event {
        let sessionID: String
        let bucket: String
        let moment: SoundMoment
        let title: String?
        /// An attention alert for an agent with phone approval on waits `approvalGrace`, so the
        /// approval alert for the same prompt can claim it first.
        var waitsForApproval = false
    }

    private enum Delivery {
        case event(Event), test, external(UUID, AlertMessage.ExternalSignal, isCurrent: @MainActor () -> Bool)

        var scope: Scope {
            switch self {
            case .event(let event): .session(event.sessionID)
            case .test: .test
            case .external(let id, _, _): .external(id)
            }
        }

        var moment: SoundMoment? {
            if case .event(let event) = self { return event.moment }
            return nil
        }
    }

    private enum Scope: Hashable { case session(String), test, external(UUID) }

    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let presence: PresenceSource
    @ObservationIgnored private let clock: RelayClock
    @ObservationIgnored private let limiter: RateLimiter
    @ObservationIgnored private let makeTransport: (URL, String?) throws -> AlertTransport
    @ObservationIgnored var externalAlertsEnabled: () -> Bool
    @ObservationIgnored private let audit: (RelayAuditEntry) -> Void
    @ObservationIgnored private let sleep: (TimeInterval) async throws -> Void
    @ObservationIgnored private var pairing: Pairing?
    @ObservationIgnored private var pending: [Scope: Pending] = [:]
    @ObservationIgnored private var lastRateLimitAudit: TimeInterval = -.infinity
    /// Session id -> `uptime` of the last approval alert sent for it.
    @ObservationIgnored private var approvalClaims: [String: TimeInterval] = [:]
    /// In-flight approval alerts. They are not in `pending`, which a phase change clears.
    @ObservationIgnored private var approvalSends: [UUID: Task<Bool, Never>] = [:]

    /// How long a plain attention alert waits for an approval alert, and how long a sent approval
    /// alert suppresses the plain one.
    static let approvalGrace: TimeInterval = 3

    /// Called on the main actor after anything that can change `approvalLink`. It may be called
    /// when nothing changed; the caller compares.
    @ObservationIgnored var onApprovalLinkChange: (() -> Void)?

    private struct Pending {
        let id: UUID
        let moment: SoundMoment?
        let task: Task<Result<Void, Failure>, Never>
    }

    private(set) var state: State = .unpaired
    private(set) var subscription: Subscription?
    private(set) var pendingStop: PendingStop?
    private(set) var pairingNeedsVerification = false
    private(set) var deliveryFailed = false

    init(secrets: SecretStore, presence: PresenceSource, clock: RelayClock,
         makeTransport: @escaping (URL, String?) throws -> AlertTransport,
         externalAlertsEnabled: @escaping () -> Bool = { false },
         audit: @escaping (RelayAuditEntry) -> Void = { _ in },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.secrets = secrets
        self.presence = presence
        self.clock = clock
        limiter = RateLimiter(clock: clock)
        self.makeTransport = makeTransport
        self.externalAlertsEnabled = externalAlertsEnabled
        self.audit = audit
        self.sleep = sleep
        reload()
    }

    /// The pairing as the approval coordinator may use it, or nil unless a record is loaded, it
    /// came from the QR (it has a phone key), it is not paused and no stop is pending.
    var approvalLink: ApprovalLink? {
        guard pendingStop == nil, let pairing, !pairing.config.paused, pairing.config.canApprove,
              let keys = pairing.config.keys else { return nil }
        return ApprovalLink(config: pairing.config, keys: keys, transport: pairing.transport)
    }

    func reload() {
        _ = try? loadPairing()
        if state != .unavailable { pairingNeedsVerification = false }
    }

    @discardableResult
    func installPairing(_ config: RelayConfig) throws -> Installation {
        if state == .unavailable { _ = try loadPairing() }
        guard pairing == nil else { throw Failure.alreadyPaired }
        let next = try makePairing(config)
        try save(config)
        do { try verifyStoredConfig(config) } catch {
            pairingNeedsVerification = true
            return .savedNeedsVerification
        }
        pairingNeedsVerification = false
        apply(next)
        audit(.init(.paired))
        return .verified
    }

    func setPaused(_ paused: Bool) throws {
        if paused { stopPublishing(for: .pause) }
        do {
            try update { $0.paused = paused }
        } catch where paused && pendingStop == .pause {
            throw Failure.pauseFailed
        }
        pendingStop = nil
        refreshState()
        onApprovalLinkChange?()
        audit(.init(paused ? .paused : .resumed))
    }

    func retryPendingStop() throws {
        switch pendingStop {
        case .pause:
            if state == .unavailable {
                do { _ = try loadPairing() } catch { throw Failure.pauseFailed }
            }
            if pendingStop == .pause { try setPaused(true) }
        case .disconnect: try unpair()
        case nil: break
        }
    }

    func setOnlyWhenAway(_ onlyWhenAway: Bool) throws {
        try update { $0.onlyWhenAway = onlyWhenAway }
    }

    func setAwayMinutes(_ minutes: Int) throws {
        guard minutes > 0 else { throw Failure.invalidThreshold }
        try update { $0.awayMinutes = minutes }
    }

    func setAlertEnabled(_ enabled: Bool, bucket: String, moment: SoundMoment) throws {
        try update { $0.alerts[bucket, default: [:]][moment.rawValue] = enabled }
    }

    func setSessionNameOnLockScreen(_ visible: Bool) throws {
        try update { $0.sessionNameOnLockScreen = visible }
    }

    /// Switches remote approval for one agent. Turning it on needs a pairing with a phone key;
    /// a manual pairing throws `approvalUnavailable` and nothing is written.
    func setApprovalEnabled(_ enabled: Bool, bucket: String) throws {
        guard AgentID(rawValue: bucket).support(.phoneApprovals).isAvailable else { throw Failure.approvalUnavailable }
        if enabled, let config = pairing?.config, !config.canApprove { throw Failure.approvalUnavailable }
        let before = pairing?.config.approvalEnabled(bucket: bucket) ?? false
        try update { $0.approval[bucket] = enabled }
        if enabled != before { audit(.init(enabled ? .approvalOn : .approvalOff, agent: bucket)) }
    }

    func unpair() throws {
        stopPublishing(for: .disconnect)
        do {
            try secrets.delete()
            try verifyStoredConfig(nil)
        } catch { throw Failure.unpairFailed }
        pairingNeedsVerification = false
        apply(nil)
        audit(.init(.unpaired))
    }

    private func loadPairing() throws -> Pairing? {
        do {
            let next = try readStoredConfig().map(makePairing)
            apply(next)
            return next
        } catch {
            apply(nil, unavailable: true)
            throw Failure.storageUnavailable
        }
    }

    private func update(_ change: (inout RelayConfig) -> Void) throws {
        guard var next = pairing else {
            throw state == .unavailable ? Failure.storageUnavailable : Failure.notPaired
        }
        let previous = next.config
        change(&next.config)
        guard next.config != previous else { return }
        try save(next.config)
        try verifyStoredConfig(next.config)
        apply(next)
    }

    private func readStoredConfig() throws -> RelayConfig? {
        try secrets.load().map { try JSONDecoder().decode(RelayConfig.self, from: $0) }
    }

    private func verifyStoredConfig(_ expected: RelayConfig?) throws {
        guard let matches = try? readStoredConfig() == expected, matches else {
            apply(nil, unavailable: true)
            throw Failure.storageUnavailable
        }
    }

    private func save(_ config: RelayConfig) throws {
        do { try secrets.save(StrictJSON.encode(config)) } catch { throw Failure.saveFailed }
    }

    private func makePairing(_ config: RelayConfig) throws -> Pairing {
        if var pairing, config.secret == pairing.config.secret, config.server == pairing.config.server,
           config.token == pairing.config.token {
            pairing.config = config
            return pairing
        }
        guard let url = URL(string: config.server, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              NtfyServer.isPlain(parts), NtfyServer.isValidToken(config.token),
              let keys = config.keys else { throw Failure.invalidPairing }
        let transport: AlertTransport
        do { transport = try makeTransport(url, config.token) } catch { throw Failure.invalidPairing }
        return Pairing(config: config, subscription: .init(server: url.absoluteString, topic: keys.alertTopic),
                       transport: transport)
    }

    private func apply(_ next: Pairing?, unavailable: Bool = false) {
        if next?.config != pairing?.config {
            cancelPending()
            deliveryFailed = false
        }
        pairing = next
        subscription = next?.subscription
        if !unavailable, next == nil || (pendingStop == .pause && next?.config.paused == true) {
            pendingStop = nil
        }
        refreshState(unavailable: unavailable)
        onApprovalLinkChange?()
    }

    private func refreshState(unavailable: Bool = false) {
        guard let config = pairing?.config else {
            state = unavailable ? .unavailable : .unpaired
            return
        }
        state = .paired(.init(paused: config.paused || pendingStop != nil, onlyWhenAway: config.onlyWhenAway,
                              awayMinutes: max(1, config.awayMinutes),
                              sessionNameOnLockScreen: config.sessionNameOnLockScreen, alerts: config.alerts,
                              canApprove: config.canApprove, approval: config.approval))
    }

    private func stopPublishing(for intent: PendingStop) {
        pendingStop = intent
        cancelPending()
        if pairing != nil { refreshState() }
        onApprovalLinkChange?()
    }

    private func cancelPending() {
        for delivery in pending.values { delivery.task.cancel() }
        pending.removeAll()
        for send in approvalSends.values { send.cancel() }
        approvalSends.removeAll()
        limiter.clearHeldAlerts()
    }

    func sessionRemoved(_ id: String) {
        pending.removeValue(forKey: .session(id))?.task.cancel()
        limiter.forgetHeldAlert(session: id)
    }

    @discardableResult
    func transition(_ session: AgentSession, from old: Phase) -> Task<Result<Void, Failure>, Never>? {
        guard session.phase != old else { return nil }
        sessionRemoved(session.id)
        guard let moment = SoundMoment(phase: session.phase, from: old),
              let config = pairing?.config, allowsAlert(bucket: session.agent, moment: moment, config: config) else {
            return nil
        }
        if moment == .attention, hasRecentClaim(session.id) { return nil }
        let title = config.sessionNameOnLockScreen ? Self.alertTitle(session) : nil
        let waits = moment == .attention && config.canApprove && config.approvalEnabled(bucket: session.agent)
        return enqueue(.event(.init(sessionID: session.id, bucket: session.agent, moment: moment, title: title,
                                    waitsForApproval: waits)))
    }

    @discardableResult
    func externalAlert(_ event: ExternalAlertEvent,
                       isCurrent: @escaping @MainActor () -> Bool = { true }) -> Task<Result<Void, Failure>, Never>? {
        guard let message = event.behavior.ntfyMessage else { return nil }
        guard !event.notice.reconcile,
              let signal = AlertMessage.ExternalSignal(event.behavior),
              signal.rawValue == message else {
            return nil
        }
        guard let config = pairing?.config, allowsExternalAlert(config: config) else {
            return nil
        }
        return enqueue(.external(UUID(), signal, isCurrent: isCurrent))
    }

    /// Lets the store integration test await completion after the controller queues a delivery.
    var pendingExternalAlertTasks: [Task<Result<Void, Failure>, Never>] {
        pending.compactMap { scope, delivery in
            guard case .external = scope else { return nil }
            return delivery.task
        }
    }

    /// An approval alert went out for this session within `approvalGrace`.
    private func hasRecentClaim(_ sessionID: String) -> Bool {
        guard let at = approvalClaims[sessionID] else { return false }
        if clock.uptime - at < Self.approvalGrace { return true }
        approvalClaims[sessionID] = nil
        return false
    }

    /// Publishes the approval alert: `<Agent> needs you`, with a link to the request and nothing
    /// else, whatever "Session name on lock screen" says. Success claims the session, so a plain
    /// attention alert waiting for it (or arriving within `approvalGrace`) is not sent. False when
    /// there is no link, the budget is spent, the publish fails or the record changes meanwhile.
    func sendApprovalAlert(sessionID: String, bucket: String, requestID: String) async -> Bool {
        guard AgentID(rawValue: bucket).support(.phoneApprovals).isAvailable, let link = approvalLink else { return false }
        guard limiter.admitAlert(session: sessionID, moment: SoundMoment.attention.rawValue,
                                 approval: true) == .send else {
            audit(.init(.alertDropped, agent: bucket, sid: sessionID, reason: "rate_limit"))
            return false
        }
        let topic = link.keys.alertTopic
        let body = AlertMessage(kind: .needsYou, agentLabel: SoundAgent.label(bucket), requestId: requestID)
            .json(topic: topic, pageURL: link.config.pageURL)
        let transport = link.transport
        let send = Task<Bool, Never> { (try? await transport.publish(topic: topic, json: body)) != nil }
        let id = UUID()
        approvalSends[id] = send
        let sent = await withTaskCancellationHandler(operation: { await send.value }, onCancel: { send.cancel() })
        guard approvalSends.removeValue(forKey: id) != nil, approvalLink?.config == link.config else { return false }
        audit(.init(sent ? .alertSent : .relayError, agent: bucket, sid: sessionID, rid: requestID))
        guard sent else { return false }
        approvalClaims[sessionID] = clock.uptime
        if pending[.session(sessionID)]?.moment == .attention {
            pending.removeValue(forKey: .session(sessionID))?.task.cancel()
        }
        return true
    }

    static func alertTitle(_ session: AgentSession) -> String? {
        // The island may fall back to a prompt headline. Only authored or resolved titles leave the Mac.
        for candidate in [session.title, session.foundTitle].compactMap({ $0 }) {
            let redacted = Redactor.scrub(candidate)
            guard redacted.hits == 0 else { return nil }
            let title = AgentSession.clean(redacted.text)
            if !title.isEmpty { return title }
        }
        return nil
    }

    private func allowsAlert(bucket: String, moment: SoundMoment, config: RelayConfig) -> Bool {
        guard pendingStop == nil, !config.paused, AgentID(rawValue: bucket).support(.phoneAlerts).isAvailable,
              config.alertEnabled(bucket: bucket, moment: moment.rawValue) else { return false }
        return !config.onlyWhenAway || presence.isAway(threshold: TimeInterval(max(1, config.awayMinutes)) * 60)
    }

    private func allowsExternalAlert(config: RelayConfig) -> Bool {
        guard externalAlertsEnabled(), pendingStop == nil, !config.paused else { return false }
        return !config.onlyWhenAway || presence.isAway(threshold: TimeInterval(max(1, config.awayMinutes)) * 60)
    }

    func sendTestAlert() async throws {
        try Task.checkCancellation()
        let task = try queueTestAlert()
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        try result.get()
    }

    func queueTestAlert() throws -> Task<Result<Void, Failure>, Never> {
        guard let config = pairing?.config else {
            throw state == .unavailable ? Failure.storageUnavailable : Failure.notPaired
        }
        guard pendingStop == nil, !config.paused else { throw Failure.paused }
        guard pending[.test] == nil else { throw Failure.testInProgress }
        return enqueue(.test)
    }

    private func enqueue(_ delivery: Delivery) -> Task<Result<Void, Failure>, Never> {
        let scope = delivery.scope
        let id = UUID()
        let task = Task<Result<Void, Failure>, Never> { [weak self] in
            defer { self?.removePending(scope, id: id) }
            if case .event(let event) = delivery, event.waitsForApproval {
                guard let sleep = self?.sleep else { return .failure(.cancelled) }
                do { try await sleep(PhoneNotifications.approvalGrace) } catch { return .failure(.cancelled) }
            }
            guard let self, self.pending[scope]?.id == id, !Task.isCancelled,
                  let pairing = self.pairing, self.pendingStop == nil, !pairing.config.paused else {
                return .failure(.cancelled)
            }
            let body: [String: Any]
            do { body = try self.message(for: delivery, pairing: pairing) } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(.deliveryFailed)
            }
            return await self.publish(body, to: pairing, delivery: delivery, id: id)
        }
        pending[scope] = Pending(id: id, moment: delivery.moment, task: task)
        return task
    }

    private func removePending(_ scope: Scope, id: UUID) {
        if pending[scope]?.id == id { pending[scope] = nil }
    }

    private func message(for delivery: Delivery, pairing: Pairing) throws -> [String: Any] {
        let topic = pairing.subscription.topic
        switch delivery {
        case .test:
            guard limiter.admitTestAlert() else {
                auditRateLimit()
                throw Failure.rateLimited
            }
            return ["topic": topic, "title": AlertMessage.title, "message": "Bellhop test notification", "priority": 3]
        case .event(let event):
            guard allowsAlert(bucket: event.bucket, moment: event.moment, config: pairing.config) else {
                throw Failure.cancelled
            }
            let kind: AlertMessage.Kind
            switch limiter.admitAlert(session: event.sessionID, moment: event.moment.rawValue) {
            case .held, .dropped:
                auditRateLimit(event)
                throw Failure.rateLimited
            case .coalesced(let count): kind = .coalesced(count)
            case .send:
                switch event.moment {
                case .attention: kind = .needsYou
                case .finished: kind = .finished
                case .error: kind = .error
                }
            }
            let title = pairing.config.sessionNameOnLockScreen ? event.title : nil
            return AlertMessage(kind: kind, agentLabel: SoundAgent.label(event.bucket), sessionTitle: title)
                .json(topic: topic, pageURL: pairing.config.pageURL)
        case .external(_, let signal, let isCurrent):
            guard allowsExternalAlert(config: pairing.config), isCurrent() else {
                throw Failure.cancelled
            }
            guard limiter.admitExternal() else {
                auditRateLimit()
                throw Failure.rateLimited
            }
            return AlertMessage.external(signal).json(topic: topic, pageURL: pairing.config.pageURL)
        }
    }

    private func auditRateLimit(_ event: Event? = nil) {
        let now = clock.uptime
        guard now - lastRateLimitAudit >= RateLimiter.bucketRefill else { return }
        lastRateLimitAudit = now
        audit(.init(.alertDropped, agent: event?.bucket, sid: event?.sessionID, reason: "rate_limit"))
    }

    private func publish(_ body: [String: Any], to pairing: Pairing, delivery: Delivery,
                         id: UUID) async -> Result<Void, Failure> {
        if case .external(_, _, let isCurrent) = delivery {
            guard !Task.isCancelled, pending[delivery.scope]?.id == id,
                  allowsExternalAlert(config: pairing.config), isCurrent() else { return .failure(.cancelled) }
        }
        let sent = (try? await pairing.transport.publish(topic: pairing.subscription.topic, json: body)) != nil
        guard !Task.isCancelled, pending[delivery.scope]?.id == id else { return .failure(.cancelled) }
        deliveryFailed = !sent
        if case .event(let event) = delivery {
            audit(.init(sent ? .alertSent : .relayError, agent: event.bucket, sid: event.sessionID))
        } else {
            audit(.init(sent ? .alertSent : .relayError))
        }
        return sent ? .success(()) : .failure(.deliveryFailed)
    }
}

import BellhopSupport
import CryptoKit
import Foundation
import Observation

/// What the approval coordinator may read of the pairing: a QR pairing that is armed to send
/// (not paused, no stop pending). The coordinator never opens the Keychain; this is its only view.
struct ApprovalLink {
    let config: RelayConfig
    let keys: RelayKeys
    let transport: AlertTransport
    var generation: UUID? = nil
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

    private struct CompanionUpgrade {
        let sourceID: String
        var candidate: Pairing
        var expiredSubscription: WebPushSubscription?
    }

    private struct UpgradeReplacement {
        let previous: RelayConfig
        let attempted: RelayConfig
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
        case event(Event), test, external(UUID, AlertMessage.ExternalSignal)

        var scope: Scope {
            switch self {
            case .event(let event): .session(event.sessionID)
            case .test: .test
            case .external(let id, _): .external(id)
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
    @ObservationIgnored private let companionSender: CompanionConnection.Sender
    @ObservationIgnored private let companionRandom: (Int) -> Data
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var reloadingCompanion = false
    @ObservationIgnored private var failedCompanionDisarms: Set<String> = []
    @ObservationIgnored private var expiredCompanionSubscription: WebPushSubscription?
    @ObservationIgnored private var reportedCompanionOwners: Set<String> = []
    @ObservationIgnored private var pairing: Pairing?
    @ObservationIgnored private var unverifiedUpgrade: UpgradeReplacement?
    private var companionUpgrade: CompanionUpgrade?
    private var completedUpgrade: (sourceID: String, companionID: String)?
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
    @ObservationIgnored var onCompanionApprovalOwnersChange: ((Set<String>) -> Void)?
    @ObservationIgnored var companionAppearance: () -> AppearancePreferences = { .classic }
    @ObservationIgnored private lazy var companion = CompanionConnection(
        clock: clock, sleep: sleep, random: companionRandom, sender: companionSender,
        appearance: { [weak self] in self?.companionAppearance() ?? .classic },
        enroll: { [weak self] in self?.enrollCompanion($0, $1) ?? false },
        makeReady: { [weak self] in self?.verifyPractice($0) ?? false },
        expire: { [weak self] in self?.expireCompanion($0, $1) },
        onInterruption: { [weak self] in
            guard let self, self.companionPairingID != nil else { return }
            self.onApprovalLinkChange?()
        })

    private struct Pending {
        let id: UUID
        let moment: SoundMoment?
        let task: Task<Result<Void, Failure>, Never>
    }

    private(set) var state: State = .unpaired
    private(set) var subscription: Subscription?
    private(set) var pendingStop: PendingStop?
    private(set) var pairingNeedsVerification = false
    private(set) var disconnectTargetID: String?
    private(set) var deliveryFailed = false

    init(secrets: SecretStore, presence: PresenceSource, clock: RelayClock,
         makeTransport: @escaping (URL, String?) throws -> AlertTransport,
         externalAlertsEnabled: @escaping () -> Bool = { false },
         audit: @escaping (RelayAuditEntry) -> Void = { _ in },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         companionRandom: @escaping (Int) -> Data = ApprovalCoordinator.systemRandom,
         companionSender: @escaping CompanionConnection.Sender = {
             await WebPush.send(subscription: $0, privateKey: $1, payload: $2)
         }) {
        self.secrets = secrets
        self.presence = presence
        self.clock = clock
        limiter = RateLimiter(clock: clock)
        self.makeTransport = makeTransport
        self.externalAlertsEnabled = externalAlertsEnabled
        self.audit = audit
        self.sleep = sleep
        self.companionRandom = companionRandom
        self.companionSender = companionSender
        reload()
    }

    /// The pairing as the approval coordinator may use it, or nil unless a record is loaded, it
    /// came from the QR (it has a phone key), it is not paused and no stop is pending.
    var approvalLink: ApprovalLink? {
        guard pendingStop == nil, let pairing, !pairing.config.paused, pairing.config.canApprove,
              let keys = pairing.config.keys else { return nil }
        var config = pairing.config
        if let enrollment = config.companion {
            guard !sleeping, !reloadingCompanion, let subscription = enrollment.subscription,
                  expiredCompanionSubscription != subscription else { return nil }
            for bucket in failedCompanionDisarms { config.approval[bucket] = false }
        }
        let generation = config.companion == nil ? nil : companion.generation
        return ApprovalLink(config: config, keys: keys, transport: pairing.transport, generation: generation)
    }

    func reload() {
        if pairing?.config.companion != nil {
            reloadingCompanion = true
            cancelPending()
            onApprovalLinkChange?()
        }
        companion.update(nil, restart: true)
        reloadingCompanion = false
        _ = try? loadPairing()
        if state != .unavailable { pairingNeedsVerification = false }
    }

    var companionStatus: CompanionStatus? {
        // Reading the published state keeps the connected page in step with a verified record change.
        _ = state
        guard let enrollment = pairing?.config.companion else { return nil }
        if enrollment.expired || (enrollment.subscription != nil && enrollment.subscription == expiredCompanionSubscription) {
            return .subscriptionExpired
        }
        guard enrollment.subscription != nil else { return .waitingForSubscription }
        if enrollment.ready { return .ready }
        return companion.progress ?? .needsPractice
    }

    var companionPairingID: String? {
        pairing?.config.companion == nil ? nil : pairing?.config.pairingId
    }

    var companionUpgradeSourceID: String? {
        _ = state
        return pendingStop == nil ? legacyPairingID : nil
    }

    var companionUpgradeStatus: CompanionStatus? {
        guard let enrollment = companionUpgrade?.candidate.config.companion else { return nil }
        if enrollment.expired { return .subscriptionExpired }
        guard enrollment.subscription != nil else { return .waitingForSubscription }
        return companion.progress ?? .needsPractice
    }

    func didCompleteCompanionUpgrade(from sourceID: String) -> Bool {
        _ = state
        guard let completedUpgrade else { return false }
        return completedUpgrade.sourceID == sourceID && completedUpgrade.companionID == companionPairingID
    }

    private var legacyPairingID: String? {
        pairing?.config.companion == nil ? pairing?.config.pairingId : nil
    }

    var companionGeneration: UUID { companion.generation }

    func companionApprovalNeedsSave(bucket: String) -> Bool {
        _ = state
        return pairing?.config.companion != nil && failedCompanionDisarms.contains(bucket)
    }

    private var companionApprovalOwners: Set<String> {
        guard let config = pairing?.config, let enrollment = config.companion, enrollment.ready,
              enrollment.subscription != expiredCompanionSubscription else { return [] }
        return Set(config.approval.keys.filter { config.approvalEnabled(bucket: $0) }).subtracting(failedCompanionDisarms)
    }

    private func notifyCompanionApprovalOwners() {
        let next = companionApprovalOwners
        let changed = reportedCompanionOwners.symmetricDifference(next)
        reportedCompanionOwners = next
        if !changed.isEmpty { onCompanionApprovalOwnersChange?(changed) }
    }

    private func refreshCompanion(restart: Bool = false) {
        guard let active = pairing, !sleeping, pendingStop == nil, !active.config.paused,
              let pairing = companionUpgrade?.candidate ?? (active.config.companion == nil ? nil : active),
              let keys = pairing.config.keys else {
            return companion.update(nil)
        }
        var config = pairing.config
        if let expiredCompanionSubscription, config.companion?.subscription == expiredCompanionSubscription {
            config.companion?.subscription = nil
            config.companion?.practiced = false
            config.approval.removeAll()
        }
        companion.update(ApprovalLink(config: config, keys: keys, transport: pairing.transport), restart: restart)
    }

    func stageCompanionUpgrade(_ config: RelayConfig, from sourceID: String) throws {
        guard companionUpgrade == nil, companionUpgradeSourceID == sourceID else { throw Failure.notPaired }
        let source = try loadPairing()
        guard companionUpgradeSourceID == sourceID, let source, !sleeping, !source.config.paused,
              let pid = config.pairingId, pid != sourceID,
              let enrollment = config.companion, enrollment.subscription == nil,
              !enrollment.practiced, !enrollment.expired, config.approval.isEmpty else { throw Failure.invalidPairing }
        companionUpgrade = CompanionUpgrade(sourceID: sourceID, candidate: try makePairing(config))
        refreshCompanion()
    }

    func cancelCompanionUpgrade() {
        guard companionUpgrade != nil else { return }
        companionUpgrade = nil
        refreshCompanion()
    }

    func startCompanionUpgradePractice() {
        guard companionUpgradeStatus == .needsPractice || companionUpgradeStatus == .practiceFailed else { return }
        companion.startPractice()
    }

    func companionPaired(nonce: String, pid: String) {
        companion.paired(nonce: nonce, pid: pid)
    }

    func acknowledgeCompanion(_ rid: String, _ result: Ack.Outcome, pid: String) {
        companion.acknowledge(rid, result, pid: pid)
    }

    func startCompanionPractice() {
        guard companionStatus == .needsPractice || companionStatus == .practiceFailed else { return }
        companion.startPractice()
    }

    func companionSleepChanged(_ sleeping: Bool) {
        guard self.sleeping != sleeping else { return }
        self.sleeping = sleeping
        if companionUpgrade != nil {
            refreshCompanion(restart: true)
            return
        }
        guard pairing?.config.companion != nil else { return }
        cancelPending()
        refreshCompanion(restart: true)
        onApprovalLinkChange?()
    }

    private func enrollCompanion(_ pid: String, _ subscription: WebPushSubscription) -> Bool {
        if let upgrade = companionUpgrade, upgrade.candidate.config.pairingId == pid {
            guard canRunCompanionUpgrade(upgrade), subscription != upgrade.expiredSubscription,
                  WebPush.valid(subscription) else { return false }
            if let current = upgrade.candidate.config.companion?.subscription { return current == subscription }
            companionUpgrade?.candidate.config.companion?.subscription = subscription
            companionUpgrade?.candidate.config.companion?.expired = false
            refreshCompanion()
            return true
        }
        guard companionPairingID == pid, let enrollment = pairing?.config.companion,
              subscription != expiredCompanionSubscription, WebPush.valid(subscription) else { return false }
        if let current = enrollment.subscription, current != expiredCompanionSubscription { return current == subscription }
        do {
            try update {
                $0.companion?.subscription = subscription
                $0.companion?.practiced = false
                $0.companion?.expired = false
                $0.approval.removeAll()
            }
            return true
        } catch { return false }
    }

    private func verifyPractice(_ pid: String) -> Bool {
        if let upgrade = companionUpgrade, upgrade.candidate.config.pairingId == pid {
            return promoteCompanionUpgrade(upgrade)
        }
        guard companionPairingID == pid, let enrollment = pairing?.config.companion,
              enrollment.subscription != nil, !enrollment.expired, !sleeping, pendingStop == nil,
              pairing?.config.paused == false else { return false }
        do {
            try update { $0.companion?.practiced = true }
            return true
        } catch { return false }
    }

    private func expireCompanion(_ pid: String, _ subscription: WebPushSubscription) {
        if let upgrade = companionUpgrade, upgrade.candidate.config.pairingId == pid {
            guard canRunCompanionUpgrade(upgrade),
                  upgrade.candidate.config.companion?.subscription == subscription else { return }
            companionUpgrade?.expiredSubscription = subscription
            companionUpgrade?.candidate.config.companion?.subscription = nil
            companionUpgrade?.candidate.config.companion?.expired = true
            refreshCompanion()
            return
        }
        guard companionPairingID == pid, pairing?.config.companion?.subscription == subscription else { return }
        expiredCompanionSubscription = subscription
        do {
            try update {
                $0.companion?.subscription = nil
                $0.companion?.practiced = false
                $0.companion?.expired = true
                $0.approval.removeAll()
            }
        } catch {
            if state != .unavailable {
                // The expired endpoint cannot be used even if Keychain is temporarily unwritable.
                cancelPending()
                refreshState()
                refreshCompanion()
                onApprovalLinkChange?()
                notifyCompanionApprovalOwners()
            }
        }
    }

    private func canRunCompanionUpgrade(_ upgrade: CompanionUpgrade) -> Bool {
        companionUpgradeSourceID == upgrade.sourceID && !sleeping && pairing?.config.paused == false
    }

    private func promoteCompanionUpgrade(_ upgrade: CompanionUpgrade) -> Bool {
        guard canRunCompanionUpgrade(upgrade), let previous = pairing?.config,
              let pid = upgrade.candidate.config.pairingId else { return false }
        var next = upgrade.candidate
        next.config.companion?.practiced = true
        next.config.alerts = previous.alerts
        next.config.onlyWhenAway = previous.onlyWhenAway
        next.config.awayMinutes = previous.awayMinutes
        next.config.sessionNameOnLockScreen = previous.sessionNameOnLockScreen
        next.config.categories = previous.categories
        next.config.paused = previous.paused
        next.config.approval.removeAll()
        guard next.config.companion?.ready == true, next.config.companion?.valid == true else { return false }
        guard (try? readStoredConfig()) == previous else {
            _ = try? loadPairing()
            cancelCompanionUpgrade()
            return false
        }
        do { try save(next.config) } catch { return false }
        let replacement = UpgradeReplacement(previous: previous, attempted: next.config)
        guard (try? readStoredConfig()) == next.config else {
            recoverCompanionUpgrade(replacement)
            return false
        }

        // Keep the control stream alive for the receipt to the phone that completed practice.
        companionUpgrade = nil
        completedUpgrade = (upgrade.sourceID, pid)
        apply(next)
        let departingOwners = Set(previous.approval.keys.filter { previous.approvalEnabled(bucket: $0) })
        if !departingOwners.isEmpty { onCompanionApprovalOwnersChange?(departingOwners) }
        audit(.init(.paired))
        return true
    }

    private func recoverCompanionUpgrade(_ replacement: UpgradeReplacement) {
        do {
            let stored = try restoreUpgradeSource(replacement)
            guard stored == replacement.previous else { throw Failure.storageUnavailable }
        } catch {
            unverifiedUpgrade = replacement
            pairingNeedsVerification = true
            disconnectTargetID = UUID().uuidString
            apply(nil, unavailable: true)
        }
    }

    private func restoreUpgradeSource(_ replacement: UpgradeReplacement) throws -> RelayConfig? {
        let stored = try readStoredConfig()
        // The item may have been changed independently since the promotion was attempted.
        guard stored == replacement.attempted else { return stored }
        try save(replacement.previous)
        guard try readStoredConfig() == replacement.previous else { throw Failure.storageUnavailable }
        return replacement.previous
    }

    @discardableResult
    func installPairing(_ config: RelayConfig) throws -> Installation {
        if state == .unavailable || config.companion != nil { _ = try loadPairing() }
        guard pairing == nil else { throw Failure.alreadyPaired }
        if let enrollment = config.companion {
            guard enrollment.subscription == nil, !enrollment.practiced, !enrollment.expired,
                  !config.approval.values.contains(true) else { throw Failure.invalidPairing }
        }
        let next = try makePairing(config)
        try save(config)
        do { try verifyStoredConfig(config) } catch {
            pairingNeedsVerification = true
            disconnectTargetID = next.config.pairingId
            return .savedNeedsVerification
        }
        pairingNeedsVerification = false
        if config.companion != nil { failedCompanionDisarms.removeAll() }
        apply(next)
        audit(.init(.paired))
        return .verified
    }

    func setPaused(_ paused: Bool) throws {
        if paused { stopPublishing(for: .pause) }
        do {
            try update {
                $0.paused = paused
                if paused, $0.companion != nil { $0.approval.removeAll() }
            }
        } catch where paused && pendingStop == .pause {
            throw Failure.pauseFailed
        }
        pendingStop = nil
        if paused, pairing?.config.companion != nil { failedCompanionDisarms.removeAll() }
        refreshState()
        refreshCompanion()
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
        let wasCompanion = pairing?.config.companion != nil
        if enabled, let config = pairing?.config {
            guard config.canApprove else { throw Failure.approvalUnavailable }
            if wasCompanion {
                guard approvalLink != nil, !companionApprovalNeedsSave(bucket: bucket) else {
                    throw Failure.approvalUnavailable
                }
            }
        }
        let before = pairing?.config.approvalEnabled(bucket: bucket) ?? false
        do {
            try update { $0.approval[bucket] = enabled }
            if !enabled, wasCompanion { failedCompanionDisarms.remove(bucket) }
        } catch {
            if wasCompanion {
                failedCompanionDisarms.insert(bucket)
                if state != .unavailable {
                    refreshState()
                    notifyCompanionApprovalOwners()
                }
            }
            onApprovalLinkChange?()
            throw error
        }
        refreshState()
        onApprovalLinkChange?()
        notifyCompanionApprovalOwners()
        if enabled != before { audit(.init(enabled ? .approvalOn : .approvalOff, agent: bucket)) }
    }

    func unpair() throws {
        stopPublishing(for: .disconnect)
        do {
            try secrets.delete()
            try verifyStoredConfig(nil)
        } catch { throw Failure.unpairFailed }
        unverifiedUpgrade = nil
        pairingNeedsVerification = false
        failedCompanionDisarms.removeAll()
        apply(nil)
        audit(.init(.unpaired))
    }

    private func loadPairing() throws -> Pairing? {
        do {
            let stored: RelayConfig?
            if let unverifiedUpgrade {
                stored = try restoreUpgradeSource(unverifiedUpgrade)
                self.unverifiedUpgrade = nil
            } else {
                stored = try readStoredConfig()
            }
            let next = try stored.map(makePairing)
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
        if let enrollment = config.companion {
            guard config.pageURL == PhonePairing.companionURL.absoluteString, enrollment.valid,
                  let phoneKey = config.phoneKey, phoneKey.count == 65,
                  (try? P256.Signing.PublicKey(x963Representation: phoneKey)) != nil,
                  enrollment.ready || !config.approval.values.contains(true) else { throw Failure.invalidPairing }
        }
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
        if let upgrade = companionUpgrade,
           next?.config.companion != nil || next?.config.pairingId != upgrade.sourceID {
            companionUpgrade = nil
        }
        if let completedUpgrade, !unavailable,
           next?.config.companion == nil || next?.config.pairingId != completedUpgrade.companionID {
            self.completedUpgrade = nil
        }
        pairing = next
        if !unavailable || (pendingStop != .disconnect && !pairingNeedsVerification) {
            disconnectTargetID = next?.config.pairingId
        }
        subscription = next?.config.companion == nil ? next?.subscription : nil
        if !unavailable, next == nil || (pendingStop == .pause && next?.config.paused == true) {
            pendingStop = nil
        }
        refreshState(unavailable: unavailable)
        refreshCompanion()
        onApprovalLinkChange?()
        if !unavailable { notifyCompanionApprovalOwners() }
    }

    private func refreshState(unavailable: Bool = false) {
        guard let config = pairing?.config else {
            state = unavailable ? .unavailable : .unpaired
            return
        }
        let canApprove = config.companion == nil ? config.canApprove : companionStatus == .ready
        let approval = config.approval.filter { !failedCompanionDisarms.contains($0.key) || config.companion == nil }
        state = .paired(.init(paused: config.paused || pendingStop != nil, onlyWhenAway: config.onlyWhenAway,
                              awayMinutes: max(1, config.awayMinutes),
                              sessionNameOnLockScreen: config.sessionNameOnLockScreen, alerts: config.alerts,
                              canApprove: canApprove, approval: approval))
    }

    private func stopPublishing(for intent: PendingStop) {
        pendingStop = intent
        if intent == .disconnect { companionUpgrade = nil }
        cancelPending()
        if pairing != nil { refreshState() }
        refreshCompanion()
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
    func externalAlert(_ event: ExternalAlertEvent) -> Task<Result<Void, Failure>, Never>? {
        guard let message = event.behavior.ntfyMessage else { return nil }
        guard !event.notice.reconcile,
              let signal = AlertMessage.ExternalSignal(event.behavior),
              signal.rawValue == message else {
            return nil
        }
        guard let config = pairing?.config, allowsExternalAlert(config: config) else {
            return nil
        }
        return enqueue(.external(UUID(), signal))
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
        let send = Task<Bool, Never> { [weak self] in
            guard !Task.isCancelled else { return false }
            if link.config.companion != nil {
                guard let self, self.approvalLink?.config == link.config,
                      let kind = CompanionPush.Kind(rawValue: bucket) else { return false }
                return await self.companion.send(.init(kind: kind, rid: requestID))
            }
            let topic = link.keys.alertTopic
            let body = AlertMessage(kind: .needsYou, agentLabel: SoundAgent.label(bucket), requestId: requestID)
                .json(topic: topic, pageURL: link.config.pageURL)
            return (try? await link.transport.publish(topic: topic, json: body)) != nil
        }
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
        guard pendingStop == nil, !config.paused, PhoneAlertAgent(rawValue: bucket) != nil,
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
        case .external(_, let signal):
            guard allowsExternalAlert(config: pairing.config) else {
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
        let sent: Bool
        if pairing.config.companion != nil {
            let kind: CompanionPush.Kind
            if case .event(let event) = delivery {
                kind = CompanionPush.Kind(rawValue: event.bucket) ?? .bellhop
            } else {
                kind = .bellhop
            }
            sent = await companion.send(.init(kind: kind, rid: nil))
        } else {
            sent = (try? await pairing.transport.publish(topic: pairing.subscription.topic, json: body)) != nil
        }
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

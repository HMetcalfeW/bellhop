import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class PhoneAlerts {
    enum State: Equatable { case unpaired, enabled, disabled, unavailable }

    enum Issue: String, Equatable {
        case invalidServer = "Enter an HTTPS ntfy server URL without credentials, a query, or a fragment."
        case invalidToken = "Enter a valid ntfy access token without spaces."
        case setupFailed = "Bellhop couldn't prepare the subscription. Try creating a new topic."
        case loadFailed = "Bellhop couldn't read the pairing from Keychain."
        case saveFailed = "Bellhop couldn't save the pairing to Keychain."
        case disableFailed = "Alerts stopped for this run. Retry disabling them to save the change in Keychain."
        case removeFailed = "Alerts stopped for this run. Retry removing the pairing from Keychain."
        case deliveryFailed = "The last alert couldn't be sent to ntfy."
    }

    struct Subscription: Equatable {
        let server: String
        let topic: String
    }

    private struct Pairing {
        var config: RelayConfig
        let subscription: Subscription
        let transport: AlertTransport
    }

    private struct Pending {
        let id: UUID
        let task: Task<Void, Never>
    }

    private(set) var issue: Issue?
    private var pairing: Pairing?
    private var draft: Pairing?
    private var unavailable = false
    private var stoppedForRun = false
    @ObservationIgnored private var pending: [String: Pending] = [:]

    private let secrets: SecretStore
    private let presence: PresenceSource
    private let limiter: RateLimiter
    private let makeTransport: (URL, String?) throws -> AlertTransport
    private let makeSecret: () -> Data

    var state: State {
        if unavailable { return .unavailable }
        guard let pairing else { return .unpaired }
        return pairing.config.paused || stoppedForRun ? .disabled : .enabled
    }

    var subscription: Subscription? { (pairing ?? draft)?.subscription }

    init(secrets: SecretStore = KeychainSecretStore(),
         presence: PresenceSource = SystemPresence(), clock: RelayClock = SystemRelayClock(),
         makeTransport: @escaping (URL, String?) throws -> AlertTransport = { try NtfyTransport(server: $0, token: $1) },
         makeSecret: @escaping () -> Data = { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }) {
        self.secrets = secrets
        self.presence = presence
        self.limiter = RateLimiter(clock: clock)
        self.makeTransport = makeTransport
        self.makeSecret = makeSecret
        restore()
    }

    func restore() {
        guard pairing == nil, draft == nil else { return }
        do {
            if let data = try secrets.load() {
                let config = try JSONDecoder().decode(RelayConfig.self, from: data)
                pairing = try makePairing(config)
            }
            unavailable = false
            issue = nil
        } catch {
            unavailable = true
            issue = .loadFailed
        }
    }

    func prepare(server rawServer: String, token rawToken: String) {
        guard state == .unpaired, draft == nil else { return }
        let server = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.serverURL(server) != nil else {
            issue = .invalidServer
            return
        }
        guard Self.validToken(token) else {
            issue = .invalidToken
            return
        }
        var config = RelayConfig(secret: makeSecret())
        config.server = server
        config.token = token.isEmpty ? nil : token
        do {
            draft = try makePairing(config)
            issue = nil
        } catch {
            issue = .setupFailed
        }
    }

    func cancelSetup() {
        guard state == .unpaired else { return }
        draft = nil
        issue = nil
    }

    func enable() {
        guard state == .unpaired, let draft else { return }
        guard save(draft, failure: .saveFailed) else { return }
        self.draft = nil
    }

    func setPaused(_ paused: Bool) {
        guard var pairing else { return }
        if paused {
            stoppedForRun = true
            cancelPending()
        }
        pairing.config.paused = paused
        _ = save(pairing, failure: paused ? .disableFailed : .saveFailed)
    }

    func unpair() {
        stoppedForRun = true
        cancelPending()
        do {
            try secrets.delete()
            pairing = nil
            draft = nil
            unavailable = false
            stoppedForRun = false
            issue = nil
        } catch {
            issue = .removeFailed
        }
    }

    private func save(_ pairing: Pairing, failure: Issue) -> Bool {
        do {
            try secrets.save(StrictJSON.encode(pairing.config))
            self.pairing = pairing
            stoppedForRun = false
            issue = nil
            return true
        } catch {
            issue = failure
            return false
        }
    }

    private func makePairing(_ config: RelayConfig) throws -> Pairing {
        guard let url = Self.serverURL(config.server), Self.validToken(config.token ?? ""),
              let keys = config.keys else { throw PairingError.invalidConfig }
        return Pairing(config: config, subscription: Subscription(server: url.absoluteString, topic: keys.alertTopic),
                       transport: try makeTransport(url, config.token))
    }

    private enum PairingError: Error { case invalidConfig }

    private static func serverURL(_ server: String) -> URL? {
        guard let url = URL(string: server, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        return url
    }

    private static func validToken(_ token: String) -> Bool {
        token.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    @discardableResult
    func transition(_ session: AgentSession, from old: Phase) -> Task<Void, Never>? {
        let sessionID = session.id
        if session.phase != .attention {
            sessionRemoved(sessionID)
            return nil
        }
        guard old != .attention, pending[sessionID] == nil else { return nil }
        let bucket = SoundAgent.bucket(session.agent)
        guard alertPairing(bucket: bucket) != nil else { return nil }

        let id = UUID()
        let task = Task<Void, Never> { [weak self] in
            await self?.publish(sessionID: sessionID, bucket: bucket, id: id)
        }
        pending[sessionID] = Pending(id: id, task: task)
        return task
    }

    func sessionRemoved(_ id: String) {
        pending.removeValue(forKey: id)?.task.cancel()
    }

    private func cancelPending() {
        for alert in pending.values { alert.task.cancel() }
        pending.removeAll()
    }

    private func alertPairing(bucket: String) -> Pairing? {
        guard state == .enabled, let pairing,
              pairing.config.alertEnabled(bucket: bucket, moment: SoundMoment.attention.rawValue),
              presence.isAway(threshold: TimeInterval(max(1, pairing.config.awayMinutes)) * 60)
        else { return nil }
        return pairing
    }

    private func publish(sessionID: String, bucket: String, id: UUID) async {
        defer {
            if pending[sessionID]?.id == id { pending[sessionID] = nil }
        }
        guard pending[sessionID]?.id == id, !Task.isCancelled,
              let pairing = alertPairing(bucket: bucket) else { return }
        switch limiter.admitAlert(session: sessionID, moment: SoundMoment.attention.rawValue) {
        case .held, .dropped: return
        case .send, .coalesced: break
        }
        // Send the current attention event only. Held events may have been resolved at the desk.
        let message = AlertMessage(kind: .needsYou, agentLabel: SoundAgent.label(bucket))
        let topic = pairing.subscription.topic
        do {
            try await pairing.transport.publish(topic: topic, json: message.json(topic: topic, pageURL: pairing.config.pageURL))
            if pending[sessionID]?.id == id, issue == .deliveryFailed { issue = nil }
        } catch {
            if pending[sessionID]?.id == id, !Task.isCancelled { issue = .deliveryFailed }
        }
    }
}

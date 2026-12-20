import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class PhonePairing {
    struct Options {
        var server = RelayConfig.defaultServer
        var token: String?
        var pageURL = RelayConfig.defaultPageURL
    }

    struct ManualSetup: Equatable {
        let server: String
        let topic: String
    }

    enum Failure: LocalizedError, Equatable {
        case invalidServer, invalidPage, invalidToken, unavailable, expired, multipleDevices, companionSaveFailed
        case companionRelayRequired, companionRelayTooLong

        var errorDescription: String? {
            switch self {
            case .invalidServer: return "Enter a plain HTTPS address for the ntfy server."
            case .companionRelayRequired: return "Copy your own HTTPS ntfy server URL. It must allow browser access without credentials."
            case .companionRelayTooLong: return "This relay URL is too long for the pairing code. Use a shorter HTTPS address."
            case .invalidPage: return "Enter a plain HTTPS address for the Bellhop Remote page."
            case .invalidToken: return "Enter a valid ntfy access token."
            case .unavailable: return "Pairing was interrupted. Start again or set up by hand."
            case .expired: return "Pairing expired. Start again to get a new code."
            case .multipleDevices: return "More than one device answered. Start again."
            case .companionSaveFailed: return "Couldn’t verify the pairing in Keychain. Reload or try again."
            }
        }
    }

    enum State: Equatable {
        case idle
        case preparing
        case scan(URL)
        case compare(code: String)
        case manual(ManualSetup)
        case failed(Failure)
    }

    private struct BrowserAttempt {
        let url: URL
        let keys: RelayKeys
        let nonce: Data
        let transport: AlertTransport
        var commitStarted = false
        var hello: HelloContents?
        var companionNonce: String?
    }

    private struct Attempt {
        let id = UUID()
        let deadline: TimeInterval?
        let upgradeSourceID: String?
        var config: RelayConfig
        var browser: BrowserAttempt?
    }

    private enum Publication {
        case commit
        case reveal(code: String)
    }

    private static let lifetime: TimeInterval = 120
    private static let maxReplyLines = 64
    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private(set) var state: State = .idle
    private(set) var isAwaitingCompanion = false
    static let companionURL = URL(string: RelayConfig.defaultPageURL + "app/")!
    @ObservationIgnored var onComparison: (() -> Void)?
    @ObservationIgnored private weak var companionInstall: PhoneNotifications?
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var publishTask: Task<Void, Never>?

    private let clock: RelayClock
    private let randomBytes: () -> Data
    private let sleep: (TimeInterval) async throws -> Void
    private let makeTransport: (URL, String?) throws -> AlertTransport

    init(clock: RelayClock = SystemRelayClock(),
         randomBytes: @escaping () -> Data = { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         makeTransport: @escaping (URL, String?) throws -> AlertTransport = { try NtfyTransport(server: $0, token: $1) }) {
        self.clock = clock
        self.randomBytes = randomBytes
        self.sleep = sleep
        self.makeTransport = makeTransport
    }

    deinit {
        timeoutTask?.cancel()
        streamTask?.cancel()
        publishTask?.cancel()
    }

    func startQR(options: Options = Options()) {
        startQR(options: options, companion: false)
    }

    func startCompanion(options: Options, upgradingFrom sourceID: String? = nil) {
        do {
            let server = try Self.companionRelay(options.token == nil ? options.server : nil)
            startQR(options: Options(server: server, pageURL: Self.companionURL.absoluteString),
                    companion: true, upgradingFrom: sourceID)
        } catch {
            cancel()
            state = .failed(error)
        }
    }

    static func companionRelay(_ value: String?) throws(Failure) -> String {
        guard let value, let server = httpsAddress(value, forServer: true),
              let url = URL(string: server), let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              host != "ntfy.sh", !host.hasSuffix(".ntfy.sh"), url.port != 0 else {
            throw .companionRelayRequired
        }
        var sizingConfig = RelayConfig(secret: Data(repeating: 0, count: 32))
        sizingConfig.server = server
        sizingConfig.pageURL = companionURL.absoluteString
        // The iPhone's fallback scanner supports byte-mode QR through version 9/M.
        guard let link = pairingURL(sizingConfig), link.absoluteString.utf8.count <= 175 else {
            throw .companionRelayTooLong
        }
        return server
    }

    private func startQR(options: Options, companion: Bool, upgradingFrom sourceID: String? = nil) {
        cancel()
        do {
            var config = try makeConfig(options, requiresPage: true)
            if companion { config.companion = CompanionEnrollment(vapidKey: P256.Signing.PrivateKey().rawRepresentation) }
            guard let keys = config.keys, let url = Self.pairingURL(config), let server = URL(string: config.server) else {
                throw Failure.unavailable
            }
            let nonce = randomBytes()
            guard nonce.count == PairingCode.nonceLength else { throw Failure.unavailable }
            let transport = try makeTransport(server, config.token)
            let browser = BrowserAttempt(url: url, keys: keys, nonce: nonce, transport: transport)
            let id = begin(config: config, browser: browser, state: .preparing, upgradeSourceID: sourceID)
            // Subscribe before publishing the commitment. The QR appears only after the publish succeeds.
            let lines = transport.stream(topic: keys.replyTopic, since: "30s")
            streamTask = Task { [weak self] in
                do {
                    var received = 0
                    for try await line in lines {
                        guard let self, !Task.isCancelled else { return }
                        received += 1
                        // The reply topic needs only one hello. A flood may hide a second responder.
                        guard received <= Self.maxReplyLines else {
                            self.fail(.unavailable, id: id)
                            // The next read propagates this task's cancellation to the transport.
                            continue
                        }
                        self.receive(line, id: id)
                    }
                } catch {
                    // A disconnected reply stream cannot detect a second phone during confirmation.
                }
                self?.fail(.unavailable, id: id)
            }
        } catch let failure as Failure {
            state = .failed(failure)
        } catch {
            state = .failed(.unavailable)
        }
    }

    func startManual(options: Options = Options()) {
        cancel()
        do {
            let config = try makeConfig(options, requiresPage: false)
            guard let keys = config.keys else { throw Failure.unavailable }
            let setup = ManualSetup(server: config.server, topic: keys.alertTopic)
            begin(config: config, browser: nil, state: .manual(setup))
        } catch let failure as Failure {
            state = .failed(failure)
        } catch {
            state = .failed(.unavailable)
        }
    }

    func cancel() {
        finish(state: .idle)
    }

    /// The caller owns persistence and testing delivery once a new record has been installed.
    func confirm() -> RelayConfig? {
        guard let id = attempt?.id, let current = activeAttempt(id: id), current.config.companion == nil else { return nil }
        switch state {
        case .manual, .compare:
            finish(state: .idle)
            return current.config
        default:
            return nil
        }
    }

    func confirmCompanion(using notifications: PhoneNotifications) {
        guard case .compare = state, let id = attempt?.id, let current = activeAttempt(id: id),
              current.config.companion != nil, !isAwaitingCompanion else { return }
        isAwaitingCompanion = true
        companionInstall = notifications
        finishCompanionIfConfirmed(id: id)
    }

    private func finishCompanionIfConfirmed(id: UUID) {
        guard case .compare = state, let current = activeAttempt(id: id), isAwaitingCompanion,
              let nonce = current.browser?.companionNonce, let pid = current.config.pairingId,
              let notifications = companionInstall else { return }
        do {
            let installation: PhoneNotifications.Installation
            if let sourceID = current.upgradeSourceID {
                try notifications.stageCompanionUpgrade(current.config, from: sourceID)
                installation = .verified
            } else {
                installation = try notifications.installPairing(current.config)
            }
            finish(state: .idle)
            if installation == .verified { notifications.companionPaired(nonce: nonce, pid: pid) }
        } catch {
            fail(.companionSaveFailed, id: id)
        }
    }

    @discardableResult
    private func begin(config: RelayConfig, browser: BrowserAttempt?, state: State,
                       upgradeSourceID: String? = nil) -> UUID {
        let deadline = browser.map { _ in clock.uptime + Self.lifetime }
        let current = Attempt(deadline: deadline, upgradeSourceID: upgradeSourceID, config: config, browser: browser)
        attempt = current
        self.state = state
        let id = current.id
        guard deadline != nil else { return id }
        let sleep = sleep
        timeoutTask = Task { [weak self] in
            do {
                try await sleep(Self.lifetime)
                guard !Task.isCancelled else { return }
                self?.fail(.expired, id: id)
            } catch {
                // Cancellation closes the attempt synchronously.
            }
        }
        return id
    }

    private func activeAttempt(id: UUID) -> Attempt? {
        guard let attempt, attempt.id == id else { return nil }
        if let deadline = attempt.deadline, clock.uptime >= deadline {
            finish(state: .failed(.expired))
            return nil
        }
        return attempt
    }

    private func fail(_ reason: Failure, id: UUID) {
        guard activeAttempt(id: id) != nil else { return }
        finish(state: .failed(reason))
    }

    private func finish(state: State) {
        attempt = nil
        isAwaitingCompanion = false
        companionInstall = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        streamTask?.cancel()
        streamTask = nil
        publishTask?.cancel()
        publishTask = nil
        self.state = state
    }

    private func receive(_ line: Data, id: UUID) {
        guard let browser = activeAttempt(id: id)?.browser else { return }
        if !browser.commitStarted {
            guard NtfyLine.isOpen(line) else { return }
            attempt?.browser?.commitStarted = true
            let box = try? PairingHandshake.sealCommit(PairingCode.commitment(browser.nonce), keys: browser.keys)
            publish(box, step: .commit, browser: browser, id: id)
            return
        }

        if case .preparing = state, browser.hello == nil { return }
        if let phoneKey = browser.hello?.publicKey, attempt?.config.companion != nil,
           case .confirm(let nonce) = CompanionControl.open(line, keys: browser.keys, phoneKey: phoneKey) {
            attempt?.browser?.companionNonce = nonce
            finishCompanionIfConfirmed(id: id)
            return
        }
        guard let hello = Hello.parse(line: line)?.contents(keys: browser.keys) else { return }
        if let first = browser.hello {
            if first != hello { fail(.multipleDevices, id: id) }
            return
        }
        guard let code = PairingCode.code(nMac: browser.nonce, nPhone: hello.nonce, phoneKey: hello.publicKey) else {
            fail(.unavailable, id: id)
            return
        }
        attempt?.browser?.hello = hello
        attempt?.config.phoneKey = hello.publicKey
        state = .preparing
        let box = try? PairingHandshake.sealReveal(browser.nonce, keys: browser.keys)
        publish(box, step: .reveal(code: code), browser: browser, id: id)
    }

    private func publish(_ box: String?, step: Publication, browser: BrowserAttempt, id: UUID) {
        guard let box else {
            fail(.unavailable, id: id)
            return
        }
        let transport = browser.transport
        let topic = browser.keys.dataTopic
        publishTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await transport.publish(topic: topic, json: ["message": box])
                self?.didPublish(step, id: id)
            } catch {
                self?.fail(.unavailable, id: id)
            }
        }
    }

    private func didPublish(_ step: Publication, id: UUID) {
        guard let browser = activeAttempt(id: id)?.browser else { return }
        publishTask = nil
        switch step {
        case .commit: state = .scan(browser.url)
        case .reveal(let code):
            onComparison?()
            state = .compare(code: code)
        }
    }

    private func makeConfig(_ options: Options, requiresPage: Bool) throws -> RelayConfig {
        guard let server = Self.httpsAddress(options.server, forServer: true) else { throw Failure.invalidServer }
        let page = Self.httpsAddress(options.pageURL, forServer: false)
        if requiresPage, page == nil { throw Failure.invalidPage }
        let token = options.token.flatMap { $0.isEmpty ? nil : $0 }
        guard NtfyServer.isValidToken(token) else { throw Failure.invalidToken }
        var config = RelayConfig(secret: randomBytes())
        config.server = server
        config.token = token
        config.pageURL = page ?? RelayConfig.defaultPageURL
        return config
    }

    private static func httpsAddress(_ value: String, forServer: Bool) -> String? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains("\\"), raw.rangeOfCharacter(from: .controlCharacters) == nil,
              var parts = URLComponents(string: raw), NtfyServer.isPlain(parts), let host = parts.host
        else { return nil }
        if let port = parts.port, !(0...65_535).contains(port) { return nil }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        if forServer {
            while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        }
        return parts.url?.absoluteString
    }

    private static func pairingURL(_ config: RelayConfig) -> URL? {
        guard var page = URLComponents(string: config.pageURL) else { return nil }
        var fragment = "v=1&s=\(Base64URL.encode(config.secret))"
        if config.server != RelayConfig.defaultServer {
            guard let server = config.server.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
            fragment += "&u=\(server)"
        }
        if let token = config.token {
            guard let encoded = token.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
            fragment += "&t=\(encoded)"
        }
        page.percentEncodedFragment = fragment
        return page.url
    }
}

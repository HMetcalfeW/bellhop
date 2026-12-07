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
        case invalidServer, invalidPage, invalidToken, unreachable, interrupted, setup, expired, multipleDevices

        var errorDescription: String? {
            switch self {
            case .invalidServer: return "Enter a plain HTTPS address for the ntfy server."
            case .invalidPage: return "Enter a plain HTTPS address for the Bellhop Remote page."
            case .invalidToken: return "Enter a valid ntfy access token."
            case .unreachable: return "Bellhop couldn’t reach the alert service. Check this Mac’s internet connection, then try again."
            case .interrupted: return "Pairing was interrupted. Nothing was paired. Start again and scan the new code."
            case .setup: return "Bellhop couldn’t start pairing on this Mac. Try again."
            case .expired: return "Pairing expired. Start again to get a new code."
            case .multipleDevices: return "More than one device answered. Start again."
            }
        }
    }

    enum State: Equatable {
        case idle
        case preparing
        case scan(URL)
        /// The phone's hello was accepted and the reveal is not yet published.
        case connected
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
    }

    private struct Attempt {
        let id = UUID()
        var deadline: TimeInterval?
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
    @ObservationIgnored var onComparison: (() -> Void)?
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
        cancel()
        do {
            let config = try makeConfig(options, requiresPage: true)
            guard let keys = config.keys, let url = Self.pairingURL(config), let server = URL(string: config.server) else {
                throw Failure.setup
            }
            let nonce = randomBytes()
            guard nonce.count == PairingCode.nonceLength else { throw Failure.setup }
            let transport = try makeTransport(server, config.token)
            let browser = BrowserAttempt(url: url, keys: keys, nonce: nonce, transport: transport)
            let id = begin(config: config, browser: browser, state: .preparing)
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
                            // Someone else's traffic, not a dropped connection, so never `unreachable`.
                            self.fail(.interrupted, id: id)
                            // The next read propagates this task's cancellation to the transport.
                            continue
                        }
                        self.receive(line, id: id)
                    }
                } catch {
                    // A disconnected reply stream cannot detect a second phone during confirmation.
                }
                self?.failConnection(id: id)
            }
        } catch let failure as Failure {
            state = .failed(failure)
        } catch {
            state = .failed(.unreachable)
        }
    }

    func startManual(options: Options = Options()) {
        cancel()
        do {
            let config = try makeConfig(options, requiresPage: false)
            guard let keys = config.keys else { throw Failure.setup }
            let setup = ManualSetup(server: config.server, topic: keys.alertTopic)
            begin(config: config, browser: nil, state: .manual(setup))
        } catch let failure as Failure {
            state = .failed(failure)
        } catch {
            state = .failed(.setup)
        }
    }

    func cancel() {
        finish(state: .idle)
    }

    /// The caller owns persistence and testing delivery once a new record has been installed.
    func confirm() -> RelayConfig? {
        guard let id = attempt?.id, let current = activeAttempt(id: id) else { return nil }
        switch state {
        case .manual, .compare:
            finish(state: .idle)
            return current.config
        default:
            return nil
        }
    }

    @discardableResult
    private func begin(config: RelayConfig, browser: BrowserAttempt?, state: State) -> UUID {
        let deadline = browser.map { _ in clock.uptime + Self.lifetime }
        let current = Attempt(deadline: deadline, config: config, browser: browser)
        attempt = current
        self.state = state
        let id = current.id
        if deadline != nil { armTimeout(id: id) }
        return id
    }

    private func armTimeout(id: UUID) {
        timeoutTask?.cancel()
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

    /// A failure of the connection itself: `unreachable` until the QR has been shown, `interrupted` after.
    private func failConnection(id: UUID) {
        guard activeAttempt(id: id) != nil else { return }
        switch state {
        case .scan, .connected, .compare: finish(state: .failed(.interrupted))
        default: finish(state: .failed(.unreachable))
        }
    }

    private func finish(state: State) {
        attempt = nil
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
            guard Self.isStreamOpen(line) else { return }
            attempt?.browser?.commitStarted = true
            let box = try? PairingHandshake.sealCommit(PairingCode.commitment(browser.nonce), keys: browser.keys)
            publish(box, step: .commit, browser: browser, id: id)
            return
        }

        if case .preparing = state, browser.hello == nil { return }
        guard let hello = Hello.parse(line: line)?.contents(keys: browser.keys) else { return }
        if let first = browser.hello {
            if first != hello { fail(.multipleDevices, id: id) }
            return
        }
        guard let code = PairingCode.code(nMac: browser.nonce, nPhone: hello.nonce, phoneKey: hello.publicKey) else {
            failConnection(id: id)
            return
        }
        attempt?.browser?.hello = hello
        attempt?.config.phoneKey = hello.publicKey
        state = .connected
        let box = try? PairingHandshake.sealReveal(browser.nonce, keys: browser.keys)
        publish(box, step: .reveal(code: code), browser: browser, id: id)
    }

    private func publish(_ box: String?, step: Publication, browser: BrowserAttempt, id: UUID) {
        guard let box else {
            failConnection(id: id)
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
                self?.failConnection(id: id)
            }
        }
    }

    private func didPublish(_ step: Publication, id: UUID) {
        guard let browser = activeAttempt(id: id)?.browser else { return }
        publishTask = nil
        switch step {
        case .commit: state = .scan(browser.url)
        case .reveal(let code):
            // The number is fixed from here, so the compare step gets its own full lifetime.
            attempt?.deadline = clock.uptime + Self.lifetime
            armTimeout(id: id)
            onComparison?()
            state = .compare(code: code)
        }
    }

    private static func isStreamOpen(_ line: Data) -> Bool {
        struct Event: Decodable { let event: String }
        return line.count <= NtfyLine.maxLine && (try? JSONDecoder().decode(Event.self, from: line))?.event == "open"
    }

    private func makeConfig(_ options: Options, requiresPage: Bool) throws -> RelayConfig {
        guard let server = Self.httpsAddress(options.server, forServer: true) else { throw Failure.invalidServer }
        let page = Self.httpsAddress(options.pageURL, forServer: false)
        if requiresPage, page == nil { throw Failure.invalidPage }
        let token = options.token.flatMap { $0.isEmpty ? nil : $0 }
        guard token?.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) != false else { throw Failure.invalidToken }
        var config = RelayConfig(secret: randomBytes())
        config.server = server
        config.token = token
        config.pageURL = page ?? RelayConfig.defaultPageURL
        return config
    }

    private static func httpsAddress(_ value: String, forServer: Bool) -> String? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains("\\"), raw.rangeOfCharacter(from: .controlCharacters) == nil,
              var parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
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

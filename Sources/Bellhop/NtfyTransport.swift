import BellhopSupport
import Foundation

// The real AlertTransport: ntfy over HTTPS. The requests it makes are described in docs/remote/PROTOCOL.md.
// Errors carry no URL, topic or token, so a caller that logs one cannot leak them.

enum NtfyError: Error, Equatable {
    case insecureURL
    case invalidTopic
    case invalidSince
    case redirectRefused
    case timedOut
    case http(status: Int)
    case network(code: Int)
    case invalidBody
}

final class NtfyTransport: AlertTransport {
    static let publishTimeout: TimeInterval = 5
    /// A publish answer is read only to see it end; ntfy's is small, so anything past this is cut off.
    static let maxPublishResponseBytes = 4_096
    /// A burst of lines with a slow consumer keeps only the newest, so memory stays bounded.
    static let streamBuffer = 64
    /// ntfy sends a keepalive every 45 s; a stream silent for longer than this is dead.
    static let streamIdleTimeout: TimeInterval = 90

    private let server: URL
    private let token: String?
    private let configuration: URLSessionConfiguration
    private let publishTimeout: TimeInterval
    private let publishDeadline: TimeInterval
    private let streamEnded: (@Sendable () -> Void)?

    /// `publishTimeout` is a publish's idle limit and, unless `publishDeadline` says otherwise, its overall one.
    /// `streamEnded` runs when a stream's body has been read to its end or has failed, just before the stream
    /// finishes; a test uses it to know every line is already in the buffer.
    init(server: URL, token: String? = nil, configuration: URLSessionConfiguration = .ephemeral,
         publishTimeout: TimeInterval = NtfyTransport.publishTimeout, publishDeadline: TimeInterval? = nil,
         streamEnded: (@Sendable () -> Void)? = nil) throws {
        guard NtfyServer.isSecure(scheme: server.scheme, host: server.host) else { throw NtfyError.insecureURL }
        self.server = server
        self.token = (token?.isEmpty ?? true) ? nil : token
        self.configuration = configuration
        self.publishTimeout = publishTimeout
        self.publishDeadline = publishDeadline ?? publishTimeout
        self.streamEnded = streamEnded
    }

    func publish(topic: String, json: [String: Any]) async throws {
        guard Self.isName(topic) else { throw NtfyError.invalidTopic }
        var body = json
        body["topic"] = topic
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw NtfyError.invalidBody }

        var request = makeRequest(url: server, timeout: publishTimeout)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let guardrail = RedirectGuard()
        let session = URLSession(configuration: publishConfiguration, delegate: guardrail, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            try Self.check(response, guardrail: guardrail)
            // The answer is not used. Read a little so a slow or endless body still ends at the
            // deadline, then stop; invalidateAndCancel drops whatever is left.
            var seen = 0
            for try await _ in bytes {
                seen += 1
                if seen >= Self.maxPublishResponseBytes { break }
            }
        } catch {
            throw Self.map(error, guardrail: guardrail)
        }
    }

    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        guard Self.isName(topic) else { return Self.failed(.invalidTopic) }
        guard Self.isName(since) else { return Self.failed(.invalidSince) }
        guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            return Self.failed(.insecureURL)
        }
        let base = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        parts.path = "\(base)/\(topic)/json"
        parts.queryItems = [URLQueryItem(name: "since", value: since)]
        guard let url = parts.url else { return Self.failed(.insecureURL) }

        let request = makeRequest(url: url, timeout: Self.streamIdleTimeout)
        let guardrail = RedirectGuard()
        let session = makeSession(timeout: Self.streamIdleTimeout, guardrail: guardrail)
        let ended = streamEnded
        return AsyncThrowingStream(Data.self, bufferingPolicy: .bufferingNewest(Self.streamBuffer)) { continuation in
            let task = Task {
                defer { session.finishTasksAndInvalidate() }
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    try Self.check(response, guardrail: guardrail)
                    var splitter = LineSplitter(maxBytes: NtfyLine.maxLine)
                    for try await byte in bytes {
                        guard let line = splitter.feed(byte), !Self.isHousekeeping(line) else { continue }
                        continuation.yield(line)
                    }
                    ended?()
                    continuation.finish()
                } catch {
                    ended?()
                    continuation.finish(throwing: Self.map(error, guardrail: guardrail))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Request and session

    private func makeRequest(url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Bellhop", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// The session configuration a publish runs under: `publishTimeout` as its request (idle) timeout and
    /// `publishDeadline` as its resource (overall) timeout. Internal so a test can read both.
    var publishConfiguration: URLSessionConfiguration {
        Self.makeConfiguration(base: configuration, timeout: publishTimeout, total: publishDeadline)
    }

    private func makeSession(timeout: TimeInterval, guardrail: RedirectGuard) -> URLSession {
        let config = Self.makeConfiguration(base: configuration, timeout: timeout)
        return URLSession(configuration: config, delegate: guardrail, delegateQueue: nil)
    }

    /// Session hygiene: no cookies, cache or stored credentials, a TLS floor, and an idle
    /// timeout (`timeout`) plus an optional overall deadline (`total`). `base` keeps its protocol classes.
    static func makeConfiguration(base: URLSessionConfiguration, timeout: TimeInterval,
                                  total: TimeInterval? = nil) -> URLSessionConfiguration {
        let config = (base.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        if let total { config.timeoutIntervalForResource = total }
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        return config
    }

    // MARK: - Helpers

    private static func isName(_ s: String) -> Bool {
        ASCIIName.isURLSafe(s, lengths: 1...64)
    }

    private static func failed(_ error: NtfyError) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    private static func check(_ response: URLResponse, guardrail: RedirectGuard) throws {
        if guardrail.refused { throw NtfyError.redirectRefused }
        guard let http = response as? HTTPURLResponse else { throw NtfyError.network(code: URLError.badServerResponse.rawValue) }
        guard (200..<300).contains(http.statusCode) else {
            throw http.statusCode >= 300 && http.statusCode < 400 ? NtfyError.redirectRefused : NtfyError.http(status: http.statusCode)
        }
    }

    private static func map(_ error: Error, guardrail: RedirectGuard) -> Error {
        if error is CancellationError { return error }
        if let e = error as? NtfyError { return e }
        if guardrail.refused { return NtfyError.redirectRefused }
        guard let e = error as? URLError else { return NtfyError.network(code: URLError.unknown.rawValue) }
        switch e.code {
        case .timedOut: return NtfyError.timedOut
        case .cancelled: return CancellationError()
        default: return NtfyError.network(code: e.code.rawValue)
        }
    }

    /// `keepalive` carries nothing. `open` is passed on: it is the coordinator's proof that the
    /// stream is up (the coordinator's 5 s open check). Everything else, even unparseable, goes through.
    private static func isHousekeeping(_ line: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let event = object["event"] as? String else { return false }
        return event == "keepalive"
    }
}

/// Splits a byte stream into newline-terminated lines. A line longer than the cap is dropped whole.
struct LineSplitter {
    let maxBytes: Int
    private var buffer = Data()
    private var overflowed = false

    init(maxBytes: Int) { self.maxBytes = maxBytes }

    /// Returns a finished, non-empty line (without its terminator), or nil.
    mutating func feed(_ byte: UInt8) -> Data? {
        if byte == 0x0A {
            defer { buffer.removeAll(keepingCapacity: true); overflowed = false }
            if overflowed { return nil }
            if buffer.last == 0x0D { buffer.removeLast() }
            return buffer.isEmpty ? nil : buffer
        }
        if overflowed { return nil }
        if buffer.count >= maxBytes {
            overflowed = true
            buffer.removeAll(keepingCapacity: true)
            return nil
        }
        buffer.append(byte)
        return nil
    }
}

/// Refuses every redirect: one could carry a topic to another host.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var refused: Bool { lock.withLock { flag } }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        lock.withLock { flag = true }
        completionHandler(nil)
        task.cancel()
    }
}

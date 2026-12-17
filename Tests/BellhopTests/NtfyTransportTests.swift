import Foundation
import Testing
@testable import Bellhop

// URLProtocol stub keyed by host, so tests running in parallel never share a handler.
// Nothing here touches the network.

/// A one-way flag a test can await: `wait()` returns once `fire()` has run, or at once if it already did.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var fired: Bool { lock.withLock { done } }

    func fire() {
        let resume: [CheckedContinuation<Void, Never>] = lock.withLock {
            done = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in resume { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let alreadyFired = lock.withLock { () -> Bool in
                if done { return true }
                waiters.append(waiter)
                return false
            }
            if alreadyFired { waiter.resume() }
        }
    }
}

/// Lets a test see whether the transport stopped reading an endless body.
private final class StubProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let stoppedLatch = Latch()
    private var pushed = 0
    var bytesPushed: Int { lock.withLock { pushed } }
    var stopped: Bool { stoppedLatch.fired }
    func push(_ n: Int) { lock.withLock { pushed += n } }
    /// The transport cancelled the load, or the load failed or ended.
    func stop() { stoppedLatch.fire() }
    func waitUntilStopped() async { await stoppedLatch.wait() }
}

private enum StubReply {
    case response(status: Int, chunks: [Data])
    /// Sends the headers, then `chunk` every `interval` seconds until the transport cancels.
    case endless(status: Int, chunk: Data, interval: TimeInterval, probe: StubProbe)
    /// Sends the headers and exactly `bytes` bytes, then holds the connection open without ever ending the body.
    case held(status: Int, bytes: Int, probe: StubProbe)
    case redirect(to: URL)
    /// Delivers `body` in one piece and ends it.
    case flood(status: Int, body: Data)
    case fail(URLError.Code)
}

private final class StubRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [(request: URLRequest, body: Data)] = []
    var requests: [(request: URLRequest, body: Data)] { lock.withLock { seen } }
    func add(_ request: URLRequest, _ body: Data) { lock.withLock { seen.append((request, body)) } }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = (URLRequest, Data) -> StubReply
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    private static let lock = NSLock()

    static func register(host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        guard let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch handler(request, bodyData()) {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .redirect(let to):
            let redirect = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": to.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: to), redirectResponse: redirect)
        case .endless(let status, let chunk, let interval, let probe):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            runEndless(chunk: chunk, interval: interval, probe: probe)
        case .held(let status, let bytes, let probe):
            self.probe = probe
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x61, count: bytes))
            probe.push(bytes)
        case .flood(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .response(let status, let chunks):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private var probe: StubProbe?
    override func stopLoading() { probe?.stop() }

    /// The body has no end of its own: only the transport cancelling the load stops it, and a
    /// transport that never does leaves the test waiting for the run-level guard.
    private func runEndless(chunk: Data, interval: TimeInterval, probe: StubProbe) {
        self.probe = probe
        DispatchQueue.global().async { [weak self] in
            while !probe.stopped, let self {
                self.client?.urlProtocol(self, didLoad: chunk)
                probe.push(chunk.count)
                Thread.sleep(forTimeInterval: interval)
            }
        }
    }

    private func bodyData() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

private func stubbedConfig() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubProtocol.self]
    return config
}

/// The ordinary publish tests check the shape of a request, not timing, so their deadline is one a
/// run cannot reach (a day): a stubbed publish that is merely late must not read as a timeout. Only
/// the tests that assert a deadline firing use a short one.
private let patientPublishTimeout: TimeInterval = 86_400

private func transport(host: String, token: String? = nil, scheme: String = "https",
                       publishTimeout: TimeInterval = patientPublishTimeout, publishDeadline: TimeInterval? = nil,
                       streamEnded: (@Sendable () -> Void)? = nil,
                       _ handler: @escaping (URLRequest, Data) -> StubReply) throws -> (NtfyTransport, StubRecorder) {
    let recorder = StubRecorder()
    StubProtocol.register(host: host) { request, body in
        recorder.add(request, body)
        return handler(request, body)
    }
    let t = try NtfyTransport(server: URL(string: "\(scheme)://\(host)")!, token: token, configuration: stubbedConfig(),
                               publishTimeout: publishTimeout, publishDeadline: publishDeadline, streamEnded: streamEnded)
    return (t, recorder)
}

private func collect(_ stream: AsyncThrowingStream<Data, Error>) async throws -> [String] {
    var out: [String] = []
    for try await line in stream { out.append(String(decoding: line, as: UTF8.self)) }
    return out
}

/// What a publish's initializer is given, and the request and resource timeouts its session must end up with.
struct PublishLimits: Sendable, CustomTestStringConvertible {
    let timeout: TimeInterval?
    let deadline: TimeInterval?
    let request: TimeInterval
    let resource: TimeInterval
    var testDescription: String {
        let given = { (value: TimeInterval?) in value.map { String($0) } ?? "default" }
        return "timeout \(given(timeout)), deadline \(given(deadline))"
    }
}

private func lines(_ strings: String...) -> [Data] { [Data(strings.joined(separator: "\n").utf8)] }

struct NtfyTransportTests {
    // MARK: publish

    @Test func publishPostsJSONToServerRootWithTopicMerged() async throws {
        let (t, rec) = try transport(host: "publish-shape.test") { _, _ in .response(status: 200, chunks: []) }
        try await t.publish(topic: "bhabc", json: ["title": "Bellhop", "message": "Claude needs you", "priority": 4,
                                                  "click": "https://x.test/p/#r=abc"])
        let sent = try #require(rec.requests.first)
        #expect(sent.request.httpMethod == "POST")
        #expect(sent.request.url?.absoluteString == "https://publish-shape.test")
        #expect(sent.request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(sent.request.value(forHTTPHeaderField: "User-Agent") == "Bellhop")
        let body = try #require(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["topic"] as? String == "bhabc")
        #expect(body["title"] as? String == "Bellhop")
        #expect(body["message"] as? String == "Claude needs you")
        #expect(body["priority"] as? Int == 4)
        #expect(body["click"] as? String == "https://x.test/p/#r=abc")
        #expect(body.count == 5)
    }

    @Test func publishSendsBearerOnlyWhenTokenSet() async throws {
        let (with, withRec) = try transport(host: "bearer-yes.test", token: "tk_fake") { _, _ in .response(status: 200, chunks: []) }
        try await with.publish(topic: "t1", json: [:])
        #expect(withRec.requests.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer tk_fake")

        let (none, noneRec) = try transport(host: "bearer-no.test") { _, _ in .response(status: 200, chunks: []) }
        try await none.publish(topic: "t1", json: [:])
        #expect(noneRec.requests.first?.request.value(forHTTPHeaderField: "Authorization") == nil)

        let (empty, emptyRec) = try transport(host: "bearer-empty.test", token: "") { _, _ in .response(status: 200, chunks: []) }
        try await empty.publish(topic: "t1", json: [:])
        #expect(emptyRec.requests.first?.request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func publishSurfacesHTTPStatus() async throws {
        let (t, _) = try transport(host: "publish-403.test") { _, _ in .response(status: 403, chunks: []) }
        await #expect(throws: NtfyError.http(status: 403)) { try await t.publish(topic: "t1", json: [:]) }
    }

    @Test func publishTimeoutIsAnError() async throws {
        let (t, _) = try transport(host: "publish-timeout.test") { _, _ in .fail(.timedOut) }
        await #expect(throws: NtfyError.timedOut) { try await t.publish(topic: "t1", json: [:]) }
    }

    @Test func publishNetworkErrorCarriesNoURL() async throws {
        let (t, _) = try transport(host: "publish-down.test") { _, _ in .fail(.notConnectedToInternet) }
        await #expect(throws: NtfyError.network(code: URLError.notConnectedToInternet.rawValue)) {
            try await t.publish(topic: "t1", json: [:])
        }
    }

    @Test func publishRefusesRedirectAndNeverFollowsIt() async throws {
        let target = URL(string: "https://redirect-target.test/")!
        let (t, rec) = try transport(host: "publish-redirect.test", token: "tk_fake") { _, _ in .redirect(to: target) }
        let targetRec = StubRecorder()
        StubProtocol.register(host: "redirect-target.test") { r, b in targetRec.add(r, b); return .response(status: 200, chunks: []) }
        await #expect(throws: NtfyError.redirectRefused) { try await t.publish(topic: "t1", json: [:]) }
        #expect(rec.requests.count == 1)
        #expect(targetRec.requests.isEmpty)
    }

    @Test func publishRejectsBadTopicAndBodyBeforeSending() async throws {
        let (t, rec) = try transport(host: "publish-bad.test") { _, _ in .response(status: 200, chunks: []) }
        for topic in ["", "a/b", "a b", "a?x=1", String(repeating: "a", count: 65)] {
            await #expect(throws: NtfyError.invalidTopic) { try await t.publish(topic: topic, json: [:]) }
        }
        await #expect(throws: NtfyError.invalidBody) { try await t.publish(topic: "t1", json: ["x": Date()]) }
        #expect(rec.requests.isEmpty)
    }

    // MARK: https only

    @Test func initRefusesNonHTTPSServers() {
        for raw in ["http://ntfy.test", "ftp://ntfy.test", "ntfy.test", "https://", "file:///tmp/x"] {
            #expect(throws: NtfyError.insecureURL) { try NtfyTransport(server: URL(string: raw)!) }
        }
        #expect(throws: Never.self) { try NtfyTransport(server: URL(string: "HTTPS://ntfy.test")!) }
    }

    @Test func httpServerSendsNothing() async throws {
        let rec = StubRecorder()
        StubProtocol.register(host: "plain-http.test") { r, b in rec.add(r, b); return .response(status: 200, chunks: []) }
        #expect(throws: NtfyError.insecureURL) {
            try NtfyTransport(server: URL(string: "http://plain-http.test")!, configuration: stubbedConfig())
        }
        #expect(rec.requests.isEmpty)
    }

    // MARK: stream

    @Test func streamBuildsURLAndSendsBearer() async throws {
        let (t, rec) = try transport(host: "stream-url.test", token: "tk_fake") { _, _ in .response(status: 200, chunks: []) }
        _ = try await collect(t.stream(topic: "bhreply", since: "30s"))
        let req = try #require(rec.requests.first?.request)
        #expect(req.httpMethod == "GET" || req.httpMethod == nil)
        #expect(req.url?.absoluteString == "https://stream-url.test/bhreply/json?since=30s")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tk_fake")
        #expect(req.value(forHTTPHeaderField: "User-Agent") == "Bellhop")
    }

    @Test func streamNoBearerWithoutToken() async throws {
        let (t, rec) = try transport(host: "stream-nobearer.test") { _, _ in .response(status: 200, chunks: []) }
        _ = try await collect(t.stream(topic: "bhreply", since: "30s"))
        #expect(rec.requests.first?.request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func streamDeliversOpenAndMessageLinesVerbatimAndSkipsKeepalive() async throws {
        let open = #"{"id":"a","event":"open","topic":"bhreply"}"#
        let keep = #"{"id":"b","event":"keepalive","topic":"bhreply"}"#
        let msg1 = #"{"id":"c","event":"message","topic":"bhreply","message":"one"}"#
        let msg2 = #"{"id":"d","event":"message","topic":"bhreply","message":"two"}"#
        let (t, _) = try transport(host: "stream-skip.test") { _, _ in
            .response(status: 200, chunks: lines(open, keep, msg1, keep, msg2) + [Data("\n".utf8)])
        }
        #expect(try await collect(t.stream(topic: "bhreply", since: "30s")) == [open, msg1, msg2])
    }

    @Test func streamPassesUnparseableAndEventlessLinesToTheCoordinator() async throws {
        let (t, _) = try transport(host: "stream-passthrough.test") { _, _ in
            .response(status: 200, chunks: lines("not json", #"{"x":1}"#, #"{"event":5}"#) + [Data("\n".utf8)])
        }
        #expect(try await collect(t.stream(topic: "bhreply", since: "30s")) == ["not json", #"{"x":1}"#, #"{"event":5}"#])
    }

    @Test func streamReassemblesLinesSplitAcrossChunksAndHandlesCRLF() async throws {
        let msg = #"{"event":"message","message":"split"}"#
        let bytes = Array((msg + "\r\n").utf8)
        let chunks = stride(from: 0, to: bytes.count, by: 7).map { Data(bytes[$0..<min($0 + 7, bytes.count)]) }
        let (t, _) = try transport(host: "stream-split.test") { _, _ in .response(status: 200, chunks: chunks) }
        #expect(try await collect(t.stream(topic: "bhreply", since: "30s")) == [msg])
    }

    @Test func streamDropsOverlongLineAndKeepsTheNext() async throws {
        let good = #"{"event":"message","message":"ok"}"#
        let long = #"{"event":"message","message":""# + String(repeating: "a", count: 5_000) + #""}"#
        let (t, _) = try transport(host: "stream-long.test") { _, _ in
            .response(status: 200, chunks: lines(good, long, good) + [Data("\n".utf8)])
        }
        #expect(try await collect(t.stream(topic: "bhreply", since: "30s")) == [good, good])
    }

    @Test func streamKeepsALineOfExactlyTheCap() async throws {
        let prefix = #"{"event":"message","message":""#
        let suffix = #""}"#
        let padding = NtfyLine.maxLine - prefix.utf8.count - suffix.utf8.count
        let exact = prefix + String(repeating: "a", count: padding) + suffix
        #expect(exact.utf8.count == NtfyLine.maxLine)
        let over = prefix + String(repeating: "a", count: padding + 1) + suffix
        let (t, _) = try transport(host: "stream-cap.test") { _, _ in
            .response(status: 200, chunks: lines(exact, over) + [Data("\n".utf8)])
        }
        #expect(try await collect(t.stream(topic: "bhreply", since: "30s")) == [exact])
    }

    @Test func streamTimeoutIsAnError() async throws {
        let (t, _) = try transport(host: "stream-timeout.test") { _, _ in .fail(.timedOut) }
        await #expect(throws: NtfyError.timedOut) { _ = try await collect(t.stream(topic: "bhreply", since: "30s")) }
    }

    @Test func streamRefusesRedirect() async throws {
        let (t, rec) = try transport(host: "stream-redirect.test") { _, _ in .redirect(to: URL(string: "https://elsewhere.test/")!) }
        await #expect(throws: NtfyError.redirectRefused) { _ = try await collect(t.stream(topic: "bhreply", since: "30s")) }
        #expect(rec.requests.count == 1)
    }

    @Test func streamSurfacesHTTPStatusAndDoesNotReconnect() async throws {
        let (t, rec) = try transport(host: "stream-401.test") { _, _ in .response(status: 401, chunks: []) }
        await #expect(throws: NtfyError.http(status: 401)) { _ = try await collect(t.stream(topic: "bhreply", since: "30s")) }
        #expect(rec.requests.count == 1)
    }

    @Test func streamEndsCleanlyWhenServerClosesAndDoesNotReconnect() async throws {
        let msg = #"{"event":"message","message":"x"}"#
        let (t, rec) = try transport(host: "stream-close.test") { _, _ in .response(status: 200, chunks: lines(msg) + [Data("\n".utf8)]) }
        #expect(try await collect(t.stream(topic: "bhreply", since: "30s")) == [msg])
        try await Task.sleep(for: .milliseconds(150))
        #expect(rec.requests.count == 1)
    }

    @Test func streamRejectsBadTopicOrSinceWithoutSending() async throws {
        let (t, rec) = try transport(host: "stream-bad.test") { _, _ in .response(status: 200, chunks: []) }
        await #expect(throws: NtfyError.invalidTopic) { _ = try await collect(t.stream(topic: "a/../b", since: "30s")) }
        await #expect(throws: NtfyError.invalidSince) { _ = try await collect(t.stream(topic: "bhreply", since: "30s&x=1")) }
        #expect(rec.requests.isEmpty)
    }

    // MARK: deadline, body cap, hygiene, bounded buffer

    @Test func publishWithATricklingBodyEndsAtTheTotalDeadline() async throws {
        // The idle limit is one a run cannot reach, so only the overall deadline can end this publish.
        // The body keeps growing, and a transport with no overall deadline reads on until the 4 KB cap
        // (about four seconds at this rate) and returns without an error.
        let probe = StubProbe()
        let (t, _) = try transport(host: "publish-trickle.test", publishTimeout: patientPublishTimeout, publishDeadline: 0.2) { _, _ in
            .endless(status: 200, chunk: Data(repeating: 0x78, count: 50), interval: 0.05, probe: probe)
        }
        // The stub's body never ends by itself, so a throw shows the deadline cut a body that was still open.
        await #expect(throws: NtfyError.timedOut) { try await t.publish(topic: "t1", json: [:]) }
        await probe.waitUntilStopped()
        #expect(probe.stopped, "the transport cancelled the load, so the stub was told to stop")
    }

    @Test func publishWithASilentBodyEndsAtTheIdleLimit() async throws {
        // The overall deadline is one a run cannot reach, so only the idle limit can end this publish: the
        // body stops after 100 bytes and never ends.
        let probe = StubProbe()
        let (t, _) = try transport(host: "publish-idle.test", publishTimeout: 0.2, publishDeadline: patientPublishTimeout) { _, _ in
            .held(status: 200, bytes: 100, probe: probe)
        }
        await #expect(throws: NtfyError.timedOut) { try await t.publish(topic: "t1", json: [:]) }
        await probe.waitUntilStopped()
        #expect(probe.stopped, "the transport cancelled the load, so the stub was told to stop")
    }

    @Test func theTwoPublishLimitsDefaultToTheSamePublishTimeout() async throws {
        // No `publishDeadline`: the overall deadline follows `publishTimeout`. The idle limit cannot fire
        // here, because a chunk arrives well inside it, so only the overall deadline can cut this body.
        let probe = StubProbe()
        let (t, _) = try transport(host: "publish-same-limit.test", publishTimeout: 0.2) { _, _ in
            .endless(status: 200, chunk: Data(repeating: 0x78, count: 50), interval: 0.05, probe: probe)
        }
        await #expect(throws: NtfyError.timedOut) { try await t.publish(topic: "t1", json: [:]) }
        await probe.waitUntilStopped()
        #expect(probe.stopped)
    }

    @Test(arguments: [
        PublishLimits(timeout: nil, deadline: nil, request: NtfyTransport.publishTimeout, resource: NtfyTransport.publishTimeout),
        PublishLimits(timeout: 3, deadline: nil, request: 3, resource: 3),
        PublishLimits(timeout: 3, deadline: 7, request: 3, resource: 7),
        PublishLimits(timeout: nil, deadline: 7, request: NtfyTransport.publishTimeout, resource: 7),
    ])
    func thePublishSessionTakesItsTwoTimeoutsFromTheInitializer(limits: PublishLimits) throws {
        // The stock ephemeral configuration's own resource timeout is a week, so a deadline the initializer
        // forgot to apply cannot read as the expected one.
        let url = URL(string: "https://publish-limits.test")!
        let t: NtfyTransport
        switch (limits.timeout, limits.deadline) {
        case (nil, nil): t = try NtfyTransport(server: url)
        case (nil, let deadline?): t = try NtfyTransport(server: url, publishDeadline: deadline)
        case (let timeout?, nil): t = try NtfyTransport(server: url, publishTimeout: timeout)
        case (let timeout?, let deadline?): t = try NtfyTransport(server: url, publishTimeout: timeout, publishDeadline: deadline)
        }
        let c = t.publishConfiguration
        #expect(c.timeoutIntervalForRequest == limits.request)
        #expect(c.timeoutIntervalForResource == limits.resource)
    }

    @Test func publishStopsReadingAtTheCapInsteadOfWaitingForTheBodyToEnd() async throws {
        let probe = StubProbe()
        // The body is exactly the 4 KB cap and then never ends. Only a reader that stops at the cap can
        // return; one that waits for more runs into the deadline and throws .timedOut. The deadline
        // only has to outlast a stall of the runner, so the proof does not depend on how fast it is.
        #expect(NtfyTransport.maxPublishResponseBytes == 4_096)
        let (t, _) = try transport(host: "publish-cap.test", publishTimeout: patientPublishTimeout) { _, _ in
            .held(status: 200, bytes: 4_096, probe: probe)
        }
        try await t.publish(topic: "t1", json: [:])
        await probe.waitUntilStopped()
        #expect(probe.stopped, "the transport cancelled the load, so the stub was told to stop")
    }

    @Test func publishStopsReadingAnOversizeEndlessBody() async throws {
        let probe = StubProbe()
        // Three times the cap arrives in one piece and the body then never ends. Nothing here depends
        // on how fast the runner delivers chunks: only a reader that stops at the cap can return, and
        // one that reads on waits for an end that never comes and throws .timedOut at the deadline.
        let oversize = 3 * NtfyTransport.maxPublishResponseBytes
        let (t, _) = try transport(host: "publish-oversize.test") { _, _ in
            .held(status: 200, bytes: oversize, probe: probe)
        }
        try await t.publish(topic: "t1", json: [:])
        await probe.waitUntilStopped()
        #expect(probe.stopped, "the transport cancelled the load, so the stub was told to stop")
    }

    @Test func theDefaultPublishDeadlineIsFiveSeconds() async throws {
        #expect(NtfyTransport.publishTimeout == 5)
        let rec = StubRecorder()
        StubProtocol.register(host: "default-deadline.test") { r, b in rec.add(r, b); return .response(status: 403, chunks: []) }
        // No `publishTimeout`: the production default. A 403 ends the publish before any body is read.
        let t = try NtfyTransport(server: URL(string: "https://default-deadline.test")!, configuration: stubbedConfig())
        _ = try? await t.publish(topic: "t1", json: [:])
        let sent = try #require(rec.requests.first)
        #expect(sent.request.timeoutInterval == 5)
    }

    @Test func requestTimeoutsAreSetPerCall() async throws {
        let (t, rec) = try transport(host: "timeouts.test") { _, _ in .response(status: 200, chunks: []) }
        try await t.publish(topic: "t1", json: [:])
        _ = try await collect(t.stream(topic: "bhreply", since: "30s"))
        let seen = rec.requests.map(\.request.timeoutInterval).sorted()
        #expect(seen == [NtfyTransport.streamIdleTimeout, patientPublishTimeout])
    }

    @Test func sessionConfigurationHasNoCookiesCacheOrCredentials() {
        let base = stubbedConfig()
        base.httpCookieStorage = HTTPCookieStorage.shared
        base.urlCache = URLCache.shared
        base.urlCredentialStorage = URLCredentialStorage.shared
        base.httpShouldSetCookies = true
        let c = NtfyTransport.makeConfiguration(base: base, timeout: 5, total: 5)
        #expect(c.httpCookieStorage == nil)
        #expect(c.httpShouldSetCookies == false)
        #expect(c.urlCache == nil)
        #expect(c.urlCredentialStorage == nil)
        #expect(c.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(c.tlsMinimumSupportedProtocolVersion == .TLSv12)
        #expect(c.timeoutIntervalForRequest == 5)
        #expect(c.timeoutIntervalForResource == 5)
        #expect(c.protocolClasses?.contains { $0 == StubProtocol.self } == true)
        // The caller's configuration is not mutated.
        #expect(base.httpCookieStorage != nil)
    }

    @Test func streamConfigurationKeepsTheLongResourceTimeout() {
        let c = NtfyTransport.makeConfiguration(base: .ephemeral, timeout: NtfyTransport.streamIdleTimeout)
        #expect(c.timeoutIntervalForRequest == NtfyTransport.streamIdleTimeout)
        #expect(c.timeoutIntervalForResource > 3_600)
    }

    @Test func aFloodWithASlowConsumerKeepsOnlyTheNewest() async throws {
        let flood = (0..<2_000).map { #"{"event":"message","n":\#($0)}"# }
        let body = Data((flood.joined(separator: "\n") + "\n").utf8)
        let newest = Array(flood.suffix(NtfyTransport.streamBuffer))
        // URLSession reports the body finished as soon as it is delivered, whatever the reader has done,
        // so only the transport can say when it has taken every line. The consumer starts after that.
        let read = Latch()
        let (t, _) = try transport(host: "stream-flood.test", streamEnded: { read.fire() }) { _, _ in
            .flood(status: 200, body: body)
        }
        let stream = t.stream(topic: "bhreply", since: "30s")
        await read.wait()
        #expect(try await collect(stream) == newest)
    }

    @Test func aStreamThatFailsStillReportsItsEnd() async throws {
        let read = Latch()
        let (t, _) = try transport(host: "stream-flood-fail.test", streamEnded: { read.fire() }) { _, _ in
            .fail(.networkConnectionLost)
        }
        let stream = t.stream(topic: "bhreply", since: "30s")
        await read.wait()
        await #expect(throws: NtfyError.network(code: URLError.networkConnectionLost.rawValue)) { _ = try await collect(stream) }
    }

    // MARK: line splitter and errors

    @Test func lineSplitterSkipsBlankLinesAndRecoversAfterOverflow() {
        var s = LineSplitter(maxBytes: 4)
        var out: [String] = []
        for b in Array("ab\n\r\nabcde\nxyz\n".utf8) {
            if let l = s.feed(b) { out.append(String(decoding: l, as: UTF8.self)) }
        }
        #expect(out == ["ab", "xyz"])
    }

    @Test func errorsNeverContainTheTokenOrTopic() async throws {
        let (t, _) = try transport(host: "secret-leak.test", token: "tk_supersecret") { _, _ in .fail(.secureConnectionFailed) }
        do {
            try await t.publish(topic: "bhsecrettopic", json: [:])
            Issue.record("expected an error")
        } catch {
            let text = "\(error) \(error.localizedDescription)"
            #expect(!text.contains("tk_supersecret"))
            #expect(!text.contains("bhsecrettopic"))
            #expect(!text.contains("secret-leak.test"))
        }
    }
}

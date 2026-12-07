import Darwin
import Foundation
import Testing
@testable import Bellhop

// No test here touches the network, the Keychain or the real environment. The Claude provider
// runs against a fake transport that records each request; the command provider runs real
// scripts written into a temp directory, with every wait bounded by a hang guard that only a
// failure reaches.

// MARK: - Helpers

private let hangGuardSeconds = 20.0

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

/// Runs `operation`, or gives up with nil after the hang guard. Used so a stuck child fails the
/// test instead of the run.
private func bounded<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let once = Once()
        Task {
            let value = await operation()
            if once.take() { continuation.resume(returning: value) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(hangGuardSeconds * 1_000_000_000))
            if once.take() { continuation.resume(returning: nil) }
        }
    }
}

/// A deadline the test fires by hand: it stands in for the runner's timer. Firing before the runner
/// has scheduled it fires the moment it is scheduled.
private final class DeadlineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled: (() -> Void)?
    private var wanted = false

    func schedule(_ seconds: TimeInterval, _ fire: @escaping () -> Void) {
        let now = lock.withLock { () -> Bool in scheduled = fire; return wanted }
        if now { fire() }
    }

    func fire() {
        let action = lock.withLock { () -> (() -> Void)? in wanted = true; return scheduled }
        action?()
    }
}

private func fakeKey() -> String { "sk-ant-" + String(repeating: "Qw7_", count: 8) }

private let titleRequest = SmartRequest(task: .title, agent: "claude", input: [
    "first_prompt": .string("can you look at why the island takes a moment to open when I hover"),
    "latest_prompt": .string("also make the close animation match"),
])
private let summaryRequest = SmartRequest(task: .summary, agent: "claude", input: [
    "kind": .string("question"), "text": .string("I found two causes: the hover dwell timer waits 120 ms before it starts"),
    "options": .strings(["Shorten dwell", "Pre-warm layout", "Both"]), "question_count": .int(1),
])
private let turnRequest = SmartRequest(task: .turnSummary, agent: "codex", input: [
    "kind": .string("last_message"), "text": .string("All three tests pass. Shall I merge the branch now, or wait for CI?"),
])

private final class FakeHTTP: SmartHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URLRequest] = []
    private let respond: (URLRequest) throws -> (Int, Data)

    init(_ respond: @escaping (URLRequest) throws -> (Int, Data)) { self.respond = respond }
    convenience init(status: Int = 200, json: Any) {
        self.init { _ in (status, (try? JSONSerialization.data(withJSONObject: json)) ?? Data()) }
    }
    convenience init(status: Int, body: String = "") { self.init { _ in (status, Data(body.utf8)) } }
    convenience init(throwing error: Error) { self.init { _ in throw error } }

    var requests: [URLRequest] { lock.withLock { seen } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { seen.append(request) }
        let (status, data) = try respond(request)
        return (data, HTTPURLResponse(url: request.url ?? ClaudeAPI.messagesURL, statusCode: status,
                                      httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

private func message(stop: String? = "end_turn", content: [[String: Any]]) -> [String: Any] {
    var object: [String: Any] = ["type": "message", "role": "assistant", "content": content]
    if let stop { object["stop_reason"] = stop }
    return object
}

private func textBlock(_ json: String) -> [String: Any] { ["type": "text", "text": json] }

private func classify(_ http: FakeHTTP, model: String = "claude-haiku-5-5", key: String? = fakeKey(),
                      _ request: SmartRequest = titleRequest) async -> Result<String, SmartFailure> {
    await ClaudeClassifier(model: model, key: { key }, http: http).classify(request)
}

// MARK: - Claude request

struct SmartClaudeRequestTests {
    private static let models = ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5", "my-lab.model:2@beta"]
    private static let requests = [titleRequest, summaryRequest, turnRequest]

    private func expectedBody(model: String, request: SmartRequest) -> NSDictionary {
        let key = request.task == .title ? "title" : "summary"
        let content = SmartText.canonicalJSON(request.input)
        return [
            "model": model,
            "max_tokens": 512,
            "system": SmartText.instructions(for: request.task),
            "messages": [["role": "user", "content": content]],
            "output_config": [
                "effort": "low",
                "format": [
                    "type": "json_schema",
                    "schema": ["type": "object", "properties": [key: ["type": "string"]],
                               "required": [key], "additionalProperties": false],
                ],
            ],
        ]
    }

    @Test(arguments: models) func theBodyHasExactlyTheDocumentedFieldsForEveryModelAndTask(_ model: String) async throws {
        for request in Self.requests {
            let http = FakeHTTP(json: message(content: [textBlock(#"{"title":"x","summary":"x"}"#)]))
            _ = await classify(http, model: model, request)
            let sent = try #require(http.requests.first)
            let body = try #require(sent.httpBody)
            let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
            #expect(decoded == expectedBody(model: model, request: request), "\(model) \(request.task)")
            let text = String(decoding: body, as: UTF8.self)
            for forbidden in ["thinking", "temperature", "top_p", "top_k", "prefill", "tools", "stream", "metadata", "cache_control"] {
                #expect(!text.contains("\"\(forbidden)\""), "\(forbidden) must not be sent")
            }
            let messages = try #require(decoded["messages"] as? [[String: Any]])
            #expect(messages.count == 1 && messages.last?["role"] as? String == "user")
        }
    }

    @Test func theRequestGoesToTheMessagesEndpointWithTheRightHeadersAndTheKeyOnlyThere() async throws {
        let http = FakeHTTP(json: message(content: [textBlock(#"{"title":"x"}"#)]))
        let key = fakeKey()
        _ = await classify(http, key: key)
        let sent = try #require(http.requests.first)
        #expect(sent.url == URL(string: "https://api.anthropic.com/v1/messages"))
        #expect(sent.httpMethod == "POST")
        // Foundation capitalises header names, so compare them lower-cased.
        let headers = Dictionary(uniqueKeysWithValues: (sent.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
        #expect(headers == ["x-api-key": key, "anthropic-version": "2026-10-21", "content-type": "application/json"])
        #expect(sent.timeoutInterval == 10)
        #expect(!String(decoding: try #require(sent.httpBody), as: UTF8.self).contains(key))
        #expect(sent.url?.absoluteString.contains(key) == false)
    }

    @Test(arguments: [nil, "", "sk-ant-has space", "sk-ant-line\nbreak", "sk-ant-tab\there", "sk-ant-é"] as [String?])
    func aMissingOrUnsafeKeyIsRejectedBeforeAnythingIsSent(_ key: String?) async {
        let http = FakeHTTP(json: [:])
        let result = await classify(http, key: key)
        #expect(result == .failure(.keyRejected))
        #expect(http.requests.isEmpty)
    }

    @Test func theKeyIsReadWhenTheRequestIsBuiltNotWhenTheClassifierIsMade() async {
        let box = Box<String?>(nil)
        let http = FakeHTTP(json: message(content: [textBlock(#"{"title":"Fix it"}"#)]))
        let classifier = ClaudeClassifier(key: { box.value }, http: http)
        #expect(await classifier.classify(titleRequest) == .failure(.keyRejected))
        box.value = fakeKey()
        #expect(await classifier.classify(titleRequest) == .success("Fix it"))
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// MARK: - Claude reply

struct SmartClaudeReplyTests {
    @Test func aTextBlockGivesTheTitle() async {
        let http = FakeHTTP(json: message(content: [textBlock(#"{"title":"Speed up island hover"}"#)]))
        #expect(await classify(http) == .success("Speed up island hover"))
    }

    @Test func aThinkingBlockBeforeTheTextBlockIsSkipped() async {
        let http = FakeHTTP(json: message(content: [["type": "thinking", "thinking": "hmm", "signature": "s"],
                                                    textBlock(#"{"title":"Fix flaky parser test"}"#)]))
        #expect(await classify(http) == .success("Fix flaky parser test"))
    }

    @Test func bothSummariesReadTheSummaryKey() async {
        let http = FakeHTTP(json: message(content: [textBlock(#"{"summary":"Shorten dwell, pre-warm, or both?"}"#)]))
        #expect(await classify(http, summaryRequest) == .success("Shorten dwell, pre-warm, or both?"))
        #expect(await classify(http, turnRequest) == .success("Shorten dwell, pre-warm, or both?"))
    }

    @Test func anEmptyStringIsPassedOnAsNoResult() async {
        let http = FakeHTTP(json: message(content: [textBlock(#"{"title":""}"#)]))
        #expect(await classify(http) == .success(""))
    }

    private struct Case: CustomTestStringConvertible {
        let name: String
        let body: [String: Any]
        let expected: SmartFailure
        var testDescription: String { name }
    }

    private static let cases: [Case] = [
        Case(name: "refusal", body: message(stop: "refusal", content: [textBlock(#"{"title":"Looks fine"}"#)]), expected: .refused),
        Case(name: "max_tokens", body: message(stop: "max_tokens", content: [["type": "thinking", "thinking": "..."]]), expected: .truncated),
        Case(name: "max_tokens with a text block", body: message(stop: "max_tokens", content: [textBlock(#"{"title":"Half"}"#)]), expected: .truncated),
        Case(name: "no stop reason", body: message(stop: nil, content: [textBlock(#"{"title":"x"}"#)]), expected: .badReply),
        Case(name: "tool_use", body: message(stop: "tool_use", content: [textBlock(#"{"title":"x"}"#)]), expected: .badReply),
        Case(name: "no text block", body: message(content: [["type": "thinking", "thinking": "..."]]), expected: .badReply),
        Case(name: "no content", body: message(content: []), expected: .badReply),
        Case(name: "text that is not JSON", body: message(content: [textBlock("Speed up island hover")]), expected: .badReply),
        Case(name: "JSON that is not an object", body: message(content: [textBlock(#"["Speed up"]"#)]), expected: .badReply),
        Case(name: "the wrong key", body: message(content: [textBlock(#"{"summary":"Speed up island hover"}"#)]), expected: .badReply),
        Case(name: "a value that is not a string", body: message(content: [textBlock(#"{"title":42}"#)]), expected: .badReply),
        Case(name: "stop reason not a string", body: ["stop_reason": 5, "content": []], expected: .badReply),
    ]

    @Test(arguments: cases) private func aBadReplyMapsToItsFailure(_ item: Case) async {
        let http = FakeHTTP(json: item.body)
        #expect(await classify(http) == .failure(item.expected))
    }

    @Test func aBodyThatIsNotJSONIsABadReply() async {
        #expect(await classify(FakeHTTP(status: 200, body: "<html>proxy login</html>")) == .failure(.badReply))
    }

    @Test(arguments: [(400, SmartFailure.modelRejected), (401, .keyRejected), (403, .keyRejected), (404, .modelNotFound),
                      (429, .rateLimited), (500, .server), (502, .server), (529, .server), (413, .badReply), (302, .badReply)])
    func aStatusMapsToItsFailureWithoutReadingTheBody(_ status: Int, _ failure: SmartFailure) async {
        // The body here would be a valid reply: only the status may decide.
        let http = FakeHTTP(status: status, body: #"{"stop_reason":"end_turn","content":[{"type":"text","text":"{\"title\":\"Nope\"}"}]}"#)
        #expect(await classify(http) == .failure(failure))
    }

    @Test func aTimeoutAndATransportErrorAreFailures() async {
        #expect(await classify(FakeHTTP(throwing: URLError(.timedOut))) == .failure(.timedOut))
        #expect(await classify(FakeHTTP(throwing: URLError(.notConnectedToInternet))) == .failure(.transport))
        #expect(await classify(FakeHTTP(throwing: CancellationError())) == .failure(.transport))
    }

    @Test func onlyTheUnrecoverableFailuresAreHardStops() {
        let hard: [SmartFailure] = [.keyRejected, .modelNotFound, .modelRejected, .commandMissing]
        let soft: [SmartFailure] = [.rateLimited, .server, .timedOut, .transport, .badReply, .refused, .truncated,
                                    .commandFailed, .tooMuchOutput, .commandError("x")]
        for failure in hard { #expect(failure.isHardStop, "\(failure)") }
        for failure in soft { #expect(!failure.isHardStop, "\(failure)") }
    }
}

// MARK: - Model list

struct SmartClaudeModelListTests {
    private func entry(_ id: String, name: String? = nil, created: String = "2026-01-01T00:00:00Z", lifecycle: String? = "active",
                       structured: Bool? = true, low: Bool? = true) -> [String: Any] {
        var capabilities: [String: Any] = [:]
        if let structured { capabilities["structured_outputs"] = ["supported": structured] }
        if let low { capabilities["effort"] = ["supported": true, "low": ["supported": low]] }
        var object: [String: Any] = ["type": "model", "id": id, "display_name": name ?? id, "created_at": created,
                                     "capabilities": capabilities]
        if let lifecycle { object["lifecycle"] = lifecycle }
        return object
    }

    private func list(_ entries: [[String: Any]], has_more: Bool = false) -> FakeHTTP {
        FakeHTTP(json: ["data": entries, "has_more": has_more, "first_id": "a", "last_id": "b"])
    }

    @Test func aNormalPageIsNewestFirstWithDisplayNames() async throws {
        let http = list([entry("claude-old", name: "Old", created: "2025-03-01T00:00:00Z"),
                         entry("claude-new", name: "New One", created: "2026-06-01T12:30:00.5Z"),
                         entry("claude-mid", name: "Mid", created: "2026-01-01T00:00:00Z")])
        let models = try await ClaudeModels.list(key: fakeKey(), http: http).get()
        #expect(models.map(\.id) == ["claude-new", "claude-mid", "claude-old"])
        #expect(models.map(\.name) == ["New One", "Mid", "Old"])
        #expect(models[0].created > models[1].created)
    }

    @Test func theRequestIsAGETWithTheKeyAndNoBody() async throws {
        let http = list([])
        let key = fakeKey()
        _ = await ClaudeModels.list(key: key, http: http)
        let sent = try #require(http.requests.first)
        #expect(sent.httpMethod == "GET")
        #expect(sent.url?.absoluteString == "https://api.anthropic.com/v1/models?limit=100")
        #expect(sent.httpBody == nil)
        let headers = Dictionary(uniqueKeysWithValues: (sent.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
        #expect(headers == ["x-api-key": key, "anthropic-version": "2026-10-21"])
        #expect(sent.timeoutInterval == 10)
    }

    @Test func entriesThatCannotTakeTheRequestAreLeftOut() async throws {
        let http = list([
            entry("keep"),
            entry("no-capabilities", structured: nil, low: nil),
            entry("deprecated", lifecycle: "deprecated"),
            entry("retired", lifecycle: "retired"),
            entry("no-lifecycle", lifecycle: nil),
            entry("no-low-effort", low: false),
            entry("no-structured", structured: false),
            entry("no-effort-block", low: nil),
            ["type": "model", "id": "null-capabilities", "lifecycle": "active", "capabilities": NSNull()],
            ["type": "model", "lifecycle": "active"],
        ])
        let models = try await ClaudeModels.list(key: fakeKey(), http: http).get()
        #expect(models.map(\.id) == ["keep"])
    }

    @Test func aMissingNameFallsBackToTheIdAndABadDateSortsLast() async throws {
        let http = FakeHTTP(json: ["data": [
            ["id": "undated", "lifecycle": "active", "created_at": "yesterday",
             "capabilities": ["structured_outputs": ["supported": true], "effort": ["low": ["supported": true]]]],
            entry("dated", created: "2020-01-01T00:00:00Z"),
        ]])
        let models = try await ClaudeModels.list(key: fakeKey(), http: http).get()
        #expect(models.map(\.id) == ["dated", "undated"])
        #expect(models[1].name == "undated")
    }

    @Test func hasMoreIsIgnored() async throws {
        let models = try await ClaudeModels.list(key: fakeKey(), http: list([entry("a")], has_more: true)).get()
        #expect(models.map(\.id) == ["a"])
    }

    @Test func failuresMapToTheirCases() async {
        let key = fakeKey()
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(status: 401)) == .failure(.keyRejected))
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(status: 403)) == .failure(.keyRejected))
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(status: 500)) == .failure(.server))
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(status: 200, body: "not json")) == .failure(.badReply))
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(status: 200, body: #"{"models":[]}"#)) == .failure(.badReply))
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(throwing: URLError(.timedOut))) == .failure(.timedOut))
        #expect(await ClaudeModels.list(key: key, http: FakeHTTP(throwing: URLError(.cannotFindHost))) == .failure(.transport))
    }

    @Test func anUnsafeKeyIsRejectedBeforeAnythingIsSent() async {
        let http = list([])
        #expect(await ClaudeModels.list(key: "bad key", http: http) == .failure(.keyRejected))
        #expect(http.requests.isEmpty)
    }
}

// MARK: - The live transport's guards (no connection is made)

struct LiveSmartHTTPTests {
    @Test(arguments: ["http://api.anthropic.com/v1/messages", "https://example.com/v1/messages",
                      "https://api.anthropic.com.evil.test/v1/messages", "file:///etc/hosts"])
    func aRequestToAnyOtherHostOrSchemeIsRefusedBeforeTheNetwork(_ url: String) async throws {
        var request = URLRequest(url: try #require(URL(string: url)))
        request.setValue(fakeKey(), forHTTPHeaderField: "x-api-key")
        await #expect(throws: URLError.self) { _ = try await LiveSmartHTTP().send(request) }
    }

    @Test func theConstantsPointAtTheOneHost() {
        #expect(ClaudeAPI.messagesURL.host == ClaudeAPI.host)
        #expect(ClaudeAPI.modelsURL.host == ClaudeAPI.host)
        #expect(ClaudeAPI.messagesURL.scheme == "https" && ClaudeAPI.modelsURL.scheme == "https")
    }
}

// MARK: - Custom command: the contract with a fake runner

private final class FakeRunner: SmartCommandRunning, @unchecked Sendable {
    struct Call { let executable: URL; let input: Data; let environment: [String: String]; let timeout: TimeInterval; let maxOutput: Int }
    private let lock = NSLock()
    private var recorded: [Call] = []
    private let outcome: SmartCommandOutcome
    init(_ outcome: SmartCommandOutcome) { self.outcome = outcome }
    var calls: [Call] { lock.withLock { recorded } }

    func run(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
             maxOutput: Int) async -> SmartCommandOutcome {
        lock.withLock { recorded.append(Call(executable: executable, input: input, environment: environment, timeout: timeout, maxOutput: maxOutput)) }
        return outcome
    }
}

private func exited(_ json: String, status: Int32 = 0) -> SmartCommandOutcome { .exited(status: status, output: Data(json.utf8)) }

/// A temp directory removed when the test ends.
private final class Scratch {
    let url: URL
    init(named name: String = "bellhop-smart-test") throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func script(_ body: String, name: String = "classify.sh", executable: Bool = true, in directory: URL? = nil) throws -> URL {
        let file = (directory ?? url).appendingPathComponent(name)
        try Data(body.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: file.path)
        return file
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
}

struct SmartCommandContractTests {
    private func classify(_ outcome: SmartCommandOutcome, model: String? = nil, request: SmartRequest = titleRequest)
        async throws -> (Result<String, SmartFailure>, FakeRunner) {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\n")
        let runner = FakeRunner(outcome)
        let result = await CommandClassifier(executable: file, model: model, runner: runner, parentEnvironment: [:]).classify(request)
        return (result, runner)
    }

    @Test func aValidReplyIsReturnedAsItCame() async throws {
        let (result, _) = try await classify(exited(#"{"text":"Speed up island hover","extra":1}"#))
        #expect(result == .success("Speed up island hover"))
    }

    @Test func anEmptyTextIsNoResultNotAnError() async throws {
        #expect(try await classify(exited(#"{"text":""}"#)).0 == .success(""))
        #expect(try await classify(exited(#"{"text":"","error":""}"#)).0 == .success(""))
    }

    @Test func anErrorStringIsAFailureCutToSixtyCharacters() async throws {
        let long = String(repeating: "e", count: 100)
        #expect(try await classify(exited(#"{"error":"model is not loaded"}"#)).0 == .failure(.commandError("model is not loaded")))
        #expect(try await classify(exited(#"{"text":"fine","error":"\#(long)"}"#)).0 == .failure(.commandError(String(long.prefix(60)))))
    }

    @Test(arguments: ["hello", "", #"{"text":5}"#, #"{"text":null}"#, #"{"result":"x"}"#, #"["x"]"#, #"{"text":"a"} {"text":"b"}"#, #"{"text":"a"}garbage"#])
    func aReplyThatIsNotOneObjectWithAStringTextIsABadReply(_ stdout: String) async throws {
        #expect(try await classify(exited(stdout)).0 == .failure(.badReply))
    }

    @Test func aNonZeroExitFailsEvenWithAValidReply() async throws {
        #expect(try await classify(exited(#"{"text":"fine"}"#, status: 3)).0 == .failure(.commandFailed))
    }

    @Test func theRunnersOutcomesMapToTheirFailures() async throws {
        #expect(try await classify(.timedOut).0 == .failure(.timedOut))
        #expect(try await classify(.outputTooLarge).0 == .failure(.tooMuchOutput))
        #expect(try await classify(.launchFailed).0 == .failure(.commandMissing))
        #expect(try await classify(.cancelled).0 == .failure(.commandFailed))
    }

    @Test func theRunnerGetsTheContractLimitsAndAnAllowlistedEnvironment() async throws {
        let (_, runner) = try await classify(exited(#"{"text":"x"}"#))
        let call = try #require(runner.calls.first)
        #expect(call.timeout == 20)
        #expect(call.maxOutput == 16 * 1_024)
        #expect(Set(call.environment.keys) == ["PATH", "HOME", "TMPDIR", "BELLHOP_CLASSIFIER"])
        #expect(call.environment["BELLHOP_CLASSIFIER"] == "1")
        #expect(call.environment["PATH"] == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }

    @Test func theEnvironmentIsTheContractsAndNothingElseFromTheParent() {
        let parent = ["PATH": "/evil/bin", "HOME": "/Users/me", "TMPDIR": "/var/tmp/x/", "LANG": "fr_FR.UTF-8", "LC_ALL": "C",
                      "LC_CTYPE": "UTF-8", "LC_MESSAGES": "C", "ANTHROPIC_KEY": "nope", "AWS_SECRET_ACCESS_KEY": "nope",
                      "SSH_AUTH_SOCK": "/s", "BELLHOP_CLASSIFIER": "0"]
        let env = SmartCommandEnvironment.make(parent: parent, home: "/fallback", temporaryDirectory: "/fallback/tmp/")
        #expect(env == ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": "/Users/me", "TMPDIR": "/var/tmp/x/",
                        "LANG": "fr_FR.UTF-8", "LC_ALL": "C", "LC_CTYPE": "UTF-8", "BELLHOP_CLASSIFIER": "1"])
    }

    @Test func theLocaleVariablesAreOnlyPassedWhenSetAndTheRestFallBack() {
        let env = SmartCommandEnvironment.make(parent: [:], home: "/h", temporaryDirectory: "/t/")
        #expect(env == ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": "/h", "TMPDIR": "/t/",
                        "BELLHOP_CLASSIFIER": "1"])
        #expect(env["LANG"] == nil)
        let empty = SmartCommandEnvironment.make(parent: ["LANG": "", "LC_ALL": "", "HOME": "", "TMPDIR": ""], home: "/h", temporaryDirectory: "/t/")
        #expect(empty == env)
    }

    @Test func theLiveParentReadsOnlyTheInheritedNames() {
        #expect(Set(SmartCommandEnvironment.liveParent().keys).isSubset(of: ["HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"]))
        #expect(SmartCommandEnvironment.inherited == ["HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"])
    }

    @Test func theRequestIsOneObjectWithTheContractKeys() async throws {
        let (_, runner) = try await classify(exited(#"{"text":"x"}"#), model: "llama3.2")
        let input = try #require(runner.calls.first).input
        let object = try #require(try JSONSerialization.jsonObject(with: input) as? NSDictionary)
        let expected: NSDictionary = [
            "bellhop_classifier": 1, "task": "title", "agent": "claude", "model": "llama3.2",
            "instructions": SmartText.instructions(for: .title),
            "limits": ["max_chars": 60, "max_words": 8],
            "input": ["first_prompt": "can you look at why the island takes a moment to open when I hover",
                      "latest_prompt": "also make the close animation match"],
        ]
        #expect(object == expected)
    }

    @Test func theModelKeyIsAbsentWhenThereIsNoModelText() async throws {
        for model in [nil, ""] as [String?] {
            let (_, runner) = try await classify(exited(#"{"text":"x"}"#), model: model)
            let input = try #require(runner.calls.first).input
            let object = try #require(try JSONSerialization.jsonObject(with: input) as? [String: Any])
            #expect(object["model"] == nil)
        }
    }

    @Test func eachTaskCarriesItsOwnNameLimitsAndInput() async throws {
        let summary = try await classify(exited(#"{"text":"x"}"#), request: summaryRequest).1.calls[0].input
        let turn = try await classify(exited(#"{"text":"x"}"#), request: turnRequest).1.calls[0].input
        let summaryObject = try #require(try JSONSerialization.jsonObject(with: summary) as? [String: Any])
        let turnObject = try #require(try JSONSerialization.jsonObject(with: turn) as? [String: Any])
        #expect(summaryObject["task"] as? String == "summary")
        #expect(turnObject["task"] as? String == "turn_summary")
        #expect(turnObject["agent"] as? String == "codex")
        #expect((summaryObject["limits"] as? NSDictionary) == ["max_chars": 120])
        #expect(summaryObject["instructions"] as? String == SmartText.instructions(for: .summary))
        #expect(turnObject["instructions"] as? String == SmartText.instructions(for: .turnSummary))
        let input = try #require(summaryObject["input"] as? [String: Any])
        #expect(input["options"] as? [String] == ["Shorten dwell", "Pre-warm layout", "Both"])
        #expect(input["question_count"] as? Int == 1)
    }

    @Test func aMissingNonExecutableOrDirectoryFileNeverReachesTheRunner() async throws {
        let scratch = try Scratch()
        let plain = try scratch.script("#!/bin/sh\n", name: "plain.sh", executable: false)
        let directory = scratch.file("folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for url in [scratch.file("absent.sh"), plain, directory] {
            let runner = FakeRunner(exited(#"{"text":"x"}"#))
            let result = await CommandClassifier(executable: url, model: nil, runner: runner).classify(titleRequest)
            #expect(result == .failure(.commandMissing), "\(url.lastPathComponent)")
            #expect(runner.calls.isEmpty)
        }
    }
}

// MARK: - Custom command: real scripts through the real runner

// One at a time: a burst of fresh scripts starting together slows the first run of other suites' fake
// programs past their own one-second timeouts (PullRequestWatcherProcessTests failed in every full run).
@Suite(.serialized)
struct SmartCommandProcessTests {
    private func run(_ file: URL, model: String? = nil, timeout: TimeInterval = 20, killGrace: TimeInterval = 0.2,
                     parent: [String: String] = [:], request: SmartRequest = titleRequest) async throws -> Result<String, SmartFailure> {
        let classifier = CommandClassifier(executable: file, model: model, timeout: timeout,
                                           runner: ProcessCommandRunner(killGrace: killGrace), parentEnvironment: parent)
        return try #require(await bounded { await classifier.classify(request) })
    }

    @Test func aScriptThatEchoesAValidReplyWorks() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '{\"text\":\"Speed up island hover\"}'\n")
        #expect(try await run(file) == .success("Speed up island hover"))
    }

    @Test func theScriptReceivesExactlyOneJSONObjectThenEndOfFile() async throws {
        let scratch = try Scratch()
        let received = scratch.file("stdin.json")
        let file = try scratch.script("#!/bin/sh\ncat > '\(received.path)'\nprintf '{\"text\":\"ok\"}'\n")
        #expect(try await run(file, model: "llama3.2") == .success("ok"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: received)) as? [String: Any])
        #expect(object["bellhop_classifier"] as? Int == 1)
        #expect(object["task"] as? String == "title")
        #expect(object["model"] as? String == "llama3.2")
        #expect(object["instructions"] as? String == SmartText.instructions(for: .title))
        #expect((object["input"] as? [String: String])?["first_prompt"] == "can you look at why the island takes a moment to open when I hover")
    }

    @Test func theScriptSeesOnlyTheAllowlistedEnvironment() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("""
            #!/bin/sh
            cat >/dev/null
            names=$(env | cut -d= -f1 | sort | tr '\\n' ' ')
            printf '{"text":"%s"}' "$names"
            """)
        let parent = ["LANG": "de_DE.UTF-8", "LC_ALL": "de_DE.UTF-8", "ANTHROPIC_KEY": "planted", "AWS_SECRET_ACCESS_KEY": "planted",
                      "GITHUB_TOKEN": "planted", "BELLHOP_HOME": "/planted", "CODEX_HOME": "/planted", "LC_MESSAGES": "planted"]
        guard case .success(let names) = try await run(file, parent: parent) else { Issue.record("script failed"); return }
        // The shell itself adds PWD, SHLVL and underscore; nothing else may appear.
        let seen = Set(names.split(separator: " ").map(String.init)).subtracting(["PWD", "SHLVL", "_", "OLDPWD", "__CF_USER_TEXT_ENCODING"])
        #expect(seen == ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "BELLHOP_CLASSIFIER"])
    }

    @Test func theScriptGetsNoArgumentsAndAFreshWorkingDirectoryThatIsRemoved() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '{\"text\":\"%s|%s\"}' \"$#\" \"$(pwd -P)\"\n")
        guard case .success(let text) = try await run(file) else { Issue.record("script failed"); return }
        let parts = text.split(separator: "|").map(String.init)
        #expect(parts.first == "0")
        let directory = try #require(parts.last)
        #expect(directory.contains("bellhop-classifier-"))
        #expect(!FileManager.default.fileExists(atPath: directory))
    }

    @Test func aPathWithSpacesAndQuotesRunsAsOneFileNotACommandLine() async throws {
        let scratch = try Scratch()
        let folder = scratch.file("it's a \"quoted\" dir; echo hacked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '{\"text\":\"ran\"}'\n", name: "my script $(x).sh", in: folder)
        #expect(try await run(file) == .success("ran"))
    }

    @Test func stderrIsDiscardedAndNeverMixedIntoTheReply() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\necho 'secret diagnostics' >&2\nprintf '{\"text\":\"clean\"}'\n")
        #expect(try await run(file) == .success("clean"))
    }

    @Test func aNonZeroExitFails() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '{\"text\":\"fine\"}'\nexit 3\n")
        #expect(try await run(file) == .failure(.commandFailed))
    }

    @Test func anErrorKeyFails() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '{\"error\":\"model not pulled\"}'\n")
        #expect(try await run(file) == .failure(.commandError("model not pulled")))
    }

    @Test(arguments: ["echo hello", "printf '{\"text\":5}'", "printf '{\"text\":\"a\"}{\"text\":\"b\"}'", "printf ''"])
    func outputThatIsNotTheReplyIsABadReply(_ command: String) async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\n\(command)\n")
        #expect(try await run(file) == .failure(.badReply))
    }

    @Test func outputOverSixteenKilobytesIsAFailure() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nhead -c 17000 /dev/zero | tr '\\0' a\n")
        #expect(try await run(file) == .failure(.tooMuchOutput))
    }

    @Test func aScriptThatNeverStopsWritingIsKilled() async throws {
        let scratch = try Scratch()
        let pidFile = scratch.file("pid")
        let file = try scratch.script("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec yes aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n")
        #expect(try await run(file) == .failure(.tooMuchOutput))
        try expectGone(pidFile)
    }

    @Test func exactlySixteenKilobytesIsStillAccepted() async throws {
        let scratch = try Scratch()
        let head = #"{"text":""#
        let tail = #""}"#
        let filler = String(repeating: "x", count: 16 * 1_024 - head.utf8.count - tail.utf8.count)
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '%s' '\(head)\(filler)\(tail)'\n")
        #expect(try await run(file) == .success(filler))
    }

    /// A classifier whose deadline the test fires itself, once the script says it is running.
    private func classifier(for file: URL, deadline: DeadlineBox, killGrace: TimeInterval = 0.3) -> CommandClassifier {
        CommandClassifier(executable: file, model: nil, timeout: 600,
                          runner: ProcessCommandRunner(killGrace: killGrace, scheduler: deadline.schedule), parentEnvironment: [:])
    }

    @Test func aScriptThatNeverExitsIsKilledWhenItsDeadlineFiresAndLeavesNoProcess() async throws {
        let scratch = try Scratch()
        let pidFile = scratch.file("pid")
        let file = try scratch.script("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 600\n")
        let deadline = DeadlineBox()
        let classifier = classifier(for: file, deadline: deadline)
        let task = Task { await classifier.classify(titleRequest) }
        let running = await bounded { await waitForLine(in: pidFile) }
        try #require(running == true)
        deadline.fire()
        #expect(try #require(await bounded { await task.value }) == .failure(.timedOut))
        try expectGone(pidFile)
    }

    @Test func aDeadlineThatFiresAfterTheScriptFinishedChangesNothing() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nprintf '{\"text\":\"done\"}'\n")
        let deadline = DeadlineBox()
        let classifier = classifier(for: file, deadline: deadline)
        #expect(try #require(await bounded { await classifier.classify(titleRequest) }) == .success("done"))
        deadline.fire()
    }

    @Test func aTimeoutStopsTheWholeGroupNotJustTheScript() async throws {
        let scratch = try Scratch()
        let pidFile = scratch.file("pid")
        let backgroundFile = scratch.file("bgpid")
        // The background sleep is a second process that outlives a kill of the script alone.
        let file = try scratch.script("#!/bin/sh\nsleep 60 &\necho $! > '\(backgroundFile.path)'\necho $$ > '\(pidFile.path)'\nsleep 60\n")
        let deadline = DeadlineBox()
        let classifier = classifier(for: file, deadline: deadline)
        let task = Task { await classifier.classify(titleRequest) }
        let running = await bounded { await waitForLine(in: pidFile) }
        try #require(running == true)
        deadline.fire()
        #expect(try #require(await bounded { await task.value }) == .failure(.timedOut))
        try expectGone(pidFile)
        let background = try pid(in: backgroundFile)
        let gone = await bounded { await waitUntilGone(background) }
        #expect(gone == true, "the background process \(background) is still running")
    }

    @Test func aScriptThatLeavesABackgroundProcessBehindHasItKilledWhenItExits() async throws {
        let scratch = try Scratch()
        let backgroundFile = scratch.file("bgpid")
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\nsleep 60 &\necho $! > '\(backgroundFile.path)'\nprintf '{\"text\":\"ok\"}'\n")
        #expect(try await run(file) == .success("ok"))
        let background = try pid(in: backgroundFile)
        let gone = await bounded { await waitUntilGone(background) }
        #expect(gone == true, "the background process \(background) is still running")
    }

    @Test func cancellingTheCallerStopsAScriptThatIgnoresTermAfterTheGrace() async throws {
        let scratch = try Scratch()
        let pidFile = scratch.file("pid")
        let file = try scratch.script("#!/bin/sh\ntrap '' TERM\necho $$ > '\(pidFile.path)'\nwhile :; do sleep 1; done\n")
        let classifier = CommandClassifier(executable: file, model: nil, timeout: 600,
                                           runner: ProcessCommandRunner(killGrace: 0.3), parentEnvironment: [:])
        let task = Task { await classifier.classify(titleRequest) }
        // Wait for the script to say it is running (its trap is set before it writes), then cancel.
        let running = await bounded { await waitForLine(in: pidFile) }
        try #require(running == true)
        task.cancel()
        #expect(try #require(await bounded { await task.value }) == .failure(.commandFailed))
        try expectGone(pidFile)
    }

    @Test func aCallerCancelledBeforeItStartsNeverLeavesAChild() async throws {
        let scratch = try Scratch()
        let pidFile = scratch.file("pid")
        let file = try scratch.script("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 600\n")
        let classifier = CommandClassifier(executable: file, model: nil, timeout: 600,
                                           runner: ProcessCommandRunner(killGrace: 0.3), parentEnvironment: [:])
        let task = Task { () -> Result<String, SmartFailure> in
            while !Task.isCancelled { await Task.yield() }
            return await classifier.classify(titleRequest)
        }
        task.cancel()
        #expect(try #require(await bounded { await task.value }) == .failure(.commandFailed))
        if FileManager.default.fileExists(atPath: pidFile.path) { try expectGone(pidFile) }
    }

    /// A tiny C program that reports what a child inherits: how many signals are blocked, and how many
    /// of the ones a script should be able to receive are ignored.
    private static let signalProbe = """
        #include <signal.h>
        #include <stdio.h>
        int main(void) {
            sigset_t set; sigprocmask(SIG_BLOCK, NULL, &set);
            int blocked = 0, ignored = 0;
            int watched[] = {SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGCHLD};
            for (int i = 1; i < 32; i++) if (sigismember(&set, i) == 1) blocked++;
            for (int i = 0; i < 5; i++) { struct sigaction a; if (sigaction(watched[i], NULL, &a) == 0 && a.sa_handler == SIG_IGN) ignored++; }
            printf("mask=%d ignored=%d", blocked, ignored);
            return 0;
        }
        """

    private static let clang: String? = ["/usr/bin/clang", "/Library/Developer/CommandLineTools/usr/bin/clang"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test(.enabled(if: SmartCommandProcessTests.clang != nil, "needs clang to build the probe"))
    func theChildStartsWithAnEmptySignalMaskAndDefaultDispositionsWhateverThreadSpawnedIt() async throws {
        let scratch = try Scratch()
        let source = scratch.file("probe.c")
        let program = scratch.file("probe")
        try Data(Self.signalProbe.utf8).write(to: source)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: try #require(Self.clang))
        build.arguments = [source.path, "-o", program.path]
        build.standardError = FileHandle.nullDevice
        try build.run()
        build.waitUntilExit()
        try #require(build.terminationStatus == 0)

        // Spawned from a thread of our own that has the signals blocked, as a worker thread can. The
        // spawn is synchronous on that thread, which unblocks again before it ends; nothing process-wide
        // changes.
        let outcome = try #require(await bounded {
            await withCheckedContinuation { (continuation: CheckedContinuation<SmartCommandOutcome, Never>) in
                let thread = Thread {
                    var blocked = sigset_t()
                    sigemptyset(&blocked)
                    for signal in [SIGTERM, SIGINT, SIGHUP] { sigaddset(&blocked, signal) }
                    pthread_sigmask(SIG_BLOCK, &blocked, nil)
                    ProcessCommandRunner().start(executable: program, input: Data(), environment: ["PATH": "/usr/bin:/bin"],
                                                 timeout: 20, maxOutput: 1_024) { continuation.resume(returning: $0) }
                    pthread_sigmask(SIG_UNBLOCK, &blocked, nil)
                }
                thread.start()
            }
        })
        #expect(outcome == .exited(status: 0, output: Data("mask=0 ignored=0".utf8)))
    }

    @Test func cancellingTheCallerStopsTheWholeGroupNotJustTheScript() async throws {
        let scratch = try Scratch()
        let pidFile = scratch.file("pid")
        let backgroundFile = scratch.file("bgpid")
        let file = try scratch.script("#!/bin/sh\nsleep 60 &\necho $! > '\(backgroundFile.path)'\necho $$ > '\(pidFile.path)'\nsleep 60\n")
        let classifier = CommandClassifier(executable: file, model: nil, timeout: 600,
                                           runner: ProcessCommandRunner(killGrace: 0.3), parentEnvironment: [:])
        let task = Task { await classifier.classify(titleRequest) }
        let running = await bounded { await waitForLine(in: pidFile) }
        try #require(running == true)
        task.cancel()
        #expect(try #require(await bounded { await task.value }) == .failure(.commandFailed))
        try expectGone(pidFile)
        let background = try pid(in: backgroundFile)
        #expect(await bounded { await waitUntilGone(background) } == true, "the background process \(background) is still running")
    }

    @Test func anOverflowStopsTheWholeGroupNotJustTheScript() async throws {
        let scratch = try Scratch()
        let backgroundFile = scratch.file("bgpid")
        let file = try scratch.script("#!/bin/sh\nsleep 60 &\necho $! > '\(backgroundFile.path)'\nexec yes aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n")
        #expect(try await run(file) == .failure(.tooMuchOutput))
        let background = try pid(in: backgroundFile)
        #expect(await bounded { await waitUntilGone(background) } == true, "the background process \(background) is still running")
    }

    @Test func aScriptThatExitsWithoutReadingAHugeRequestDoesNotCrashOrHang() async throws {
        let scratch = try Scratch()
        let file = try scratch.script("#!/bin/sh\nprintf '{\"text\":\"early\"}'\n")
        let huge = Data(repeating: 0x61, count: 4 * 1_024 * 1_024)
        let outcome = try #require(await bounded {
            await ProcessCommandRunner().run(executable: file, input: huge, environment: ["PATH": "/usr/bin:/bin"], timeout: 20, maxOutput: 16_384)
        })
        #expect(outcome == .exited(status: 0, output: Data(#"{"text":"early"}"#.utf8)))
    }

    @Test func aMissingNonExecutableOrBrokenInterpreterFileIsCommandMissing() async throws {
        let scratch = try Scratch()
        let plain = try scratch.script("#!/bin/sh\nexit 0\n", name: "plain.sh", executable: false)
        let broken = try scratch.script("#!/no/such/interpreter\n", name: "broken.sh")
        for url in [scratch.file("absent.sh"), plain, broken] {
            #expect(try await run(url) == .failure(.commandMissing), "\(url.lastPathComponent)")
        }
    }

    @Test func eachCallRunsAFreshChild() async throws {
        let scratch = try Scratch()
        let counter = scratch.file("count")
        let file = try scratch.script("#!/bin/sh\ncat >/dev/null\necho x >> '\(counter.path)'\nprintf '{\"text\":\"ok\"}'\n")
        for _ in 0..<2 { #expect(try await run(file) == .success("ok")) }
        let lines = try String(contentsOf: counter, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
    }

    private func pid(in file: URL) throws -> Int32 {
        let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return try #require(Int32(text))
    }

    /// True once no process has that pid. A killed orphan is reaped by launchd a moment later.
    private func waitUntilGone(_ pid: Int32) async -> Bool {
        while kill(pid, 0) == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        return true
    }

    /// True once the script has written its pid and a newline.
    private func waitForLine(in file: URL) async -> Bool {
        while !((try? String(contentsOf: file, encoding: .utf8))?.hasSuffix("\n") ?? false) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    /// The script wrote its pid first; once the run has returned that process must be gone.
    private func expectGone(_ pidFile: URL, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(text), sourceLocation: sourceLocation)
        let alive = kill(pid, 0) == 0
        #expect(!alive, "process \(pid) is still running", sourceLocation: sourceLocation)
    }
}

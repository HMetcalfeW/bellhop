import Darwin
import Foundation
import Security

// The two providers behind smart titles: the Claude API and a command the user chose. A
// classifier returns the model's text as it came off the wire; the caller applies
// `SmartText.accept`, the one place replies are judged.
// Nothing here logs, stores or shows a response body: a failure is one of the cases below.

enum SmartFailure: Error, Equatable {
    case keyRejected, modelNotFound, modelRejected, rateLimited, server, timedOut, transport,
         badReply, refused, truncated, commandMissing, commandFailed, tooMuchOutput
    /// The Keychain did not give the key up, as when it is locked. A later read can work, so no hard stop.
    case keyUnreadable
    /// The read was refused. Asking again could bring macOS's prompt back, so it stops.
    case keyAccessDenied
    /// The command's own `error` string, cut to 60 characters. For the Test row only; never stored.
    case commandError(String)

    /// Repeating the request cannot help; cleared by a new key, model or command, or a passing test.
    var isHardStop: Bool {
        switch self {
        case .keyRejected, .keyAccessDenied, .modelNotFound, .modelRejected, .commandMissing: return true
        default: return false
        }
    }

    /// What a Keychain read that threw means.
    static func keyRead(_ error: Error) -> SmartFailure {
        switch error as? KeychainError {
        case .status(errSecUserCanceled)?, .status(errSecAuthFailed)?: return .keyAccessDenied
        default: return .keyUnreadable
        }
    }
}

protocol SmartClassifier {
    func classify(_ request: SmartRequest) async -> Result<String, SmartFailure>
}

/// The only way the Claude provider touches the network. Tests inject a fake.
protocol SmartHTTP {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

// MARK: - Claude API

enum ClaudeAPI {
    static let host = "api.anthropic.com"
    static let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    static let modelsURL = URL(string: "https://api.anthropic.com/v1/models?limit=100")!
    /// One constant, so a change of API version is one line.
    static let version = "2026-10-21"
    static let defaultModel = "claude-haiku-5-5"
    static let maxTokens = 512
    static let requestTimeout: TimeInterval = 10
    static let listTimeout: TimeInterval = 10

    /// A key goes into a header: printable ASCII without spaces, so nothing in it can add a header line.
    static func isHeaderSafe(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    static func headers(key: String) -> [String: String] {
        ["x-api-key": key, "anthropic-version": version, "content-type": "application/json"]
    }

    /// Maps a non-200 status to the failure that names it. The body is never read.
    static func failure(forStatus status: Int) -> SmartFailure {
        switch status {
        case 401, 403: return .keyRejected
        case 404: return .modelNotFound
        case 400: return .modelRejected
        case 429: return .rateLimited
        case 500...599: return .server
        default: return .badReply
        }
    }

    static func failure(for error: Error) -> SmartFailure {
        (error as? URLError)?.code == .timedOut ? .timedOut : .transport
    }
}

struct ClaudeClassifier: SmartClassifier {
    let model: String
    let key: String?
    let http: SmartHTTP
    let timeout: TimeInterval

    init(model: String = ClaudeAPI.defaultModel, key: String?, http: SmartHTTP,
         timeout: TimeInterval = ClaudeAPI.requestTimeout) {
        self.model = model
        self.key = key
        self.http = http
        self.timeout = timeout
    }

    func classify(_ request: SmartRequest) async -> Result<String, SmartFailure> {
        var urlRequest = URLRequest(url: ClaudeAPI.messagesURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                    timeoutInterval: timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = Self.body(model: model, request: request)
        guard let secret = key, ClaudeAPI.isHeaderSafe(secret) else { return .failure(.keyRejected) }
        for (name, value) in ClaudeAPI.headers(key: secret) { urlRequest.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, response) = try await http.send(urlRequest)
            return Self.read(data, status: response.statusCode, task: request.task)
        } catch {
            return .failure(ClaudeAPI.failure(for: error))
        }
    }

    // MARK: Request

    /// The JSON key the schema asks for: `title` for a title, `summary` for both summaries.
    static func replyKey(for task: SmartTask) -> String { task == .title ? "title" : "summary" }

    /// One shape for every model. No thinking field (a model without it thinks adaptively, and one
    /// that cannot switch it off still works), no sampling settings, and the last message is the
    /// user's, so there is no prefill.
    static func body(model: String, request: SmartRequest) -> Data {
        let key = replyKey(for: request.task)
        let schema: [String: Any] = [
            "type": "object",
            "properties": [key: ["type": "string"]],
            "required": [key],
            "additionalProperties": false,
        ]
        let object: [String: Any] = [
            "model": model,
            "max_tokens": ClaudeAPI.maxTokens,
            "system": SmartText.instructions(for: request.task),
            "messages": [["role": "user", "content": SmartText.canonicalJSON(request.input)]],
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema]],
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    // MARK: Reply

    /// The status picks the failure; a 200 is read only after `stop_reason` is checked, because a
    /// refusal or a cut-off reply has content that must not be used.
    static func read(_ data: Data, status: Int, task: SmartTask) -> Result<String, SmartFailure> {
        guard status == 200 else { return .failure(ClaudeAPI.failure(forStatus: status)) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stop = object["stop_reason"] as? String else { return .failure(.badReply) }
        switch stop {
        case "end_turn": break
        case "refusal": return .failure(.refused)
        case "max_tokens": return .failure(.truncated)
        default: return .failure(.badReply)
        }
        // With adaptive thinking a thinking block can come first; the answer is the first text block.
        let blocks = object["content"] as? [[String: Any]] ?? []
        guard let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String,
              let reply = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let line = reply[replyKey(for: task)] as? String else { return .failure(.badReply) }
        return .success(line)
    }
}

struct ClaudeModel: Equatable {
    let id: String
    let name: String
    let created: Date
}

enum ClaudeModels {
    /// The models this key can use for Bellhop's one request shape, newest first. It reads one page
    /// and ignores `has_more`. Sends the key and nothing else; no session data.
    static func list(key: String, http: SmartHTTP) async -> Result<[ClaudeModel], SmartFailure> {
        guard ClaudeAPI.isHeaderSafe(key) else { return .failure(.keyRejected) }
        var request = URLRequest(url: ClaudeAPI.modelsURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: ClaudeAPI.listTimeout)
        request.httpMethod = "GET"
        for (name, value) in ClaudeAPI.headers(key: key) where name != "content-type" {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (data, response) = try await http.send(request)
            return parse(data, status: response.statusCode)
        } catch {
            return .failure(ClaudeAPI.failure(for: error))
        }
    }

    static func parse(_ data: Data, status: Int) -> Result<[ClaudeModel], SmartFailure> {
        guard status == 200 else { return .failure(ClaudeAPI.failure(forStatus: status)) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = object["data"] as? [[String: Any]] else { return .failure(.badReply) }
        let models = entries.compactMap(model(from:)).sorted { $0.created > $1.created }
        return .success(models)
    }

    /// Active models whose capabilities say they take structured output and low effort. An entry
    /// with null or missing capabilities is left out: Bellhop cannot tell that it accepts its request.
    private static func model(from entry: [String: Any]) -> ClaudeModel? {
        guard let id = entry["id"] as? String, !id.isEmpty,
              entry["lifecycle"] as? String == "active",
              let capabilities = entry["capabilities"] as? [String: Any],
              supported(capabilities["structured_outputs"]),
              supported((capabilities["effort"] as? [String: Any])?["low"]) else { return nil }
        let name = (entry["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        let created = (entry["created_at"] as? String).flatMap(date(from:)) ?? .distantPast
        return ClaudeModel(id: id, name: name, created: created)
    }

    private static func supported(_ capability: Any?) -> Bool {
        (capability as? [String: Any])?["supported"] as? Bool == true
    }

    private static func date(from text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

// MARK: - The live transport

/// Refuses every redirect: one could carry the key to another host.
private final class SmartRedirectRefuser: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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

/// An ephemeral session per request: no cookies, cache or stored credentials, redirects refused,
/// and only the one host. It is the only code here that opens a connection.
struct LiveSmartHTTP: SmartHTTP {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, url.scheme == "https", url.host == ClaudeAPI.host else {
            throw URLError(.unsupportedURL)
        }
        var request = request
        request.setValue("Bellhop", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let refuser = SmartRedirectRefuser()
        let configuration = NtfyTransport.makeConfiguration(
            base: .ephemeral, timeout: request.timeoutInterval, total: request.timeoutInterval)
        let session = URLSession(configuration: configuration, delegate: refuser, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard !refuser.refused, let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

// MARK: - Custom command

enum SmartCommandOutcome: Equatable {
    case exited(status: Int32, output: Data)
    case timedOut
    case outputTooLarge
    case launchFailed
    /// The caller's task was cancelled: the child was stopped like a timeout, and the result is not wanted.
    case cancelled
}

protocol SmartCommandRunning {
    func run(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
             maxOutput: Int) async -> SmartCommandOutcome
}

/// What a command child may see: a fixed `PATH`, `HOME` and `TMPDIR`; `LANG`, `LC_ALL`
/// and `LC_CTYPE` when set; and `BELLHOP_CLASSIFIER=1`. Nothing else is inherited.
enum SmartCommandEnvironment {
    static let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    /// The parent's variables that are read, each through `getenv`.
    static let inherited = ["HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"]

    /// `parent` holds what `liveParent` read. `home` and `temporaryDirectory` stand in when the
    /// parent has none. `LANG`, `LC_ALL` and `LC_CTYPE` are passed only when the parent has them.
    static func make(parent: [String: String], home: String, temporaryDirectory: String) -> [String: String] {
        func set(_ key: String) -> String? { parent[key].flatMap { $0.isEmpty ? nil : $0 } }
        var env = ["PATH": path, "BELLHOP_CLASSIFIER": "1",
                   "HOME": set("HOME") ?? home, "TMPDIR": set("TMPDIR") ?? temporaryDirectory]
        for key in ["LANG", "LC_ALL", "LC_CTYPE"] { if let value = set(key) { env[key] = value } }
        return env
    }

    /// The variables above, through `getenv`: no other variable of this process is ever read.
    static func liveParent() -> [String: String] {
        var parent: [String: String] = [:]
        for key in inherited { if let value = getenv(key) { parent[key] = String(cString: value) } }
        return parent
    }
}

struct CommandClassifier: SmartClassifier {
    static let timeout: TimeInterval = 20
    static let maxOutput = 16 * 1_024
    static let errorLimit = 60

    let executable: URL
    let model: String?
    let timeout: TimeInterval
    let runner: SmartCommandRunning
    let parentEnvironment: [String: String]

    init(executable: URL, model: String?, timeout: TimeInterval = CommandClassifier.timeout,
         runner: SmartCommandRunning = ProcessCommandRunner(),
         parentEnvironment: [String: String] = SmartCommandEnvironment.liveParent()) {
        self.executable = executable
        self.model = model
        self.timeout = timeout
        self.runner = runner
        self.parentEnvironment = parentEnvironment
    }

    func classify(_ request: SmartRequest) async -> Result<String, SmartFailure> {
        guard Self.isRunnable(executable) else { return .failure(.commandMissing) }
        let environment = SmartCommandEnvironment.make(
            parent: parentEnvironment, home: NSHomeDirectory(), temporaryDirectory: NSTemporaryDirectory())
        let outcome = await runner.run(
            executable: executable, input: Self.requestJSON(model: model, request: request),
            environment: environment, timeout: timeout, maxOutput: Self.maxOutput)
        switch outcome {
        case .launchFailed: return .failure(.commandMissing)
        case .timedOut: return .failure(.timedOut)
        case .cancelled: return .failure(.commandFailed)
        case .outputTooLarge: return .failure(.tooMuchOutput)
        case .exited(let status, let output):
            guard status == 0 else { return .failure(.commandFailed) }
            return Self.read(output)
        }
    }

    /// Checked at each run: the file exists, is a regular file and is executable.
    static func isRunnable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: url.path)
    }

    // MARK: Contract v1

    /// The one JSON object on stdin.
    static func requestJSON(model: String?, request: SmartRequest) -> Data {
        let limits = SmartText.limits(for: request.task)
        var bounds: [String: Any] = ["max_chars": limits.maxChars]
        if let words = limits.maxWords { bounds["max_words"] = words }
        var object: [String: Any] = [
            "bellhop_classifier": 1,
            "task": request.task.rawValue,
            "agent": request.agent,
            "instructions": SmartText.instructions(for: request.task),
            "limits": bounds,
            "input": request.input.mapValues(\.jsonObject),
        ]
        if let model, !model.isEmpty { object["model"] = model }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// One JSON object with a string `text` (empty means no result). A non-empty string `error`
    /// makes the run a failure.
    static func read(_ output: Data) -> Result<String, SmartFailure> {
        guard let object = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any] else {
            return .failure(.badReply)
        }
        if let message = object["error"] as? String, !message.isEmpty {
            return .failure(.commandError(String(message.prefix(errorLimit))))
        }
        guard let text = object["text"] as? String else { return .failure(.badReply) }
        return .success(text)
    }
}

// MARK: - Running the command

/// Schedules `fire` to run after `seconds`. The default is a real timer; a test passes one that
/// hands `fire` back, so it can end the wait itself instead of sleeping.
typealias SmartDeadlineScheduler = (_ seconds: TimeInterval, _ fire: @escaping () -> Void) -> Void

/// Runs the file directly: no shell, no arguments, a fresh temporary working directory, the given
/// environment and nothing else. It starts in its own process group, so a timeout, a cancel or an
/// output overflow stops the whole group, background children included: SIGTERM, then SIGKILL
/// after `killGrace`. stdin gets the request and then end of file; stdout is read up to a cap;
/// stderr goes to the null device.
struct ProcessCommandRunner: SmartCommandRunning {
    let killGrace: TimeInterval
    let scheduler: SmartDeadlineScheduler

    init(killGrace: TimeInterval = 2,
         scheduler: @escaping SmartDeadlineScheduler = { seconds, fire in
             DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: fire)
         }) {
        self.killGrace = killGrace
        self.scheduler = scheduler
    }

    private func makeJob(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
                         maxOutput: Int) -> SmartCommandJob {
        SmartCommandJob(executable: executable, input: input, environment: environment, timeout: timeout,
                        maxOutput: maxOutput, killGrace: killGrace, scheduler: scheduler)
    }

    func run(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
             maxOutput: Int) async -> SmartCommandOutcome {
        let job = makeJob(executable: executable, input: input, environment: environment, timeout: timeout, maxOutput: maxOutput)
        // Cancelling the caller's task stops the group the way a timeout does, so none outlives its caller.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in job.start { continuation.resume(returning: $0) } }
        } onCancel: { job.cancel() }
    }

    /// Starts the command on the calling thread, with no suspension point in between, and reports
    /// through `completion`. `run` is this plus cancellation; a test uses it to spawn from a thread whose
    /// signal state it has set.
    func start(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
               maxOutput: Int, completion: @escaping (SmartCommandOutcome) -> Void) {
        makeJob(executable: executable, input: input, environment: environment, timeout: timeout, maxOutput: maxOutput)
            .start(completion)
    }
}

private final class SmartCommandJob: @unchecked Sendable {
    private let executable: URL
    private let input: Data
    private let environment: [String: String]
    private let timeout: TimeInterval
    private let maxOutput: Int
    private let killGrace: TimeInterval
    private let scheduler: SmartDeadlineScheduler

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "bellhop.smart.command")
    private let writer = DispatchQueue(label: "bellhop.smart.command.stdin")
    private var pid: pid_t = 0
    private var readFD: Int32 = -1
    private var reader: DispatchSourceRead?
    private var exitWatch: DispatchSourceProcess?
    private var output = Data()
    private var overflowed = false
    private var timedOut = false
    private var cancelled = false
    private var drained = false
    /// The leader has been reaped: its pid, which names the group, may be reused from now on.
    private var reaped = false
    private var workDirectory: URL?

    init(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
         maxOutput: Int, killGrace: TimeInterval, scheduler: @escaping SmartDeadlineScheduler) {
        self.executable = executable
        self.input = input
        self.environment = environment
        self.timeout = timeout
        self.maxOutput = maxOutput
        self.killGrace = killGrace
        self.scheduler = scheduler
    }

    func start(_ completion: @escaping (SmartCommandOutcome) -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bellhop-classifier-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return completion(.launchFailed)
        }
        workDirectory = directory
        var toChild: [Int32] = [-1, -1]
        var fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { return abandon(completion) }
        guard pipe(&fromChild) == 0 else {
            close(toChild[0]); close(toChild[1])
            return abandon(completion)
        }
        for descriptor in toChild + fromChild { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        guard let started = spawn(stdin: toChild[0], stdout: fromChild[1], directory: directory) else {
            for descriptor in toChild + fromChild { close(descriptor) }
            return abandon(completion)
        }
        // The parent's copies of the child's ends must close, or the pipes never report end of file.
        close(toChild[0])
        close(fromChild[1])
        lock.withLock { pid = started }
        readFD = fromChild[0]
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)
        _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)

        let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        source.setEventHandler { [weak self] in self?.pump() }
        let descriptor = readFD
        source.setCancelHandler { close(descriptor) }
        reader = source
        source.resume()

        // Strong on purpose: nothing else holds the job while its child runs; `finish` lets it go.
        let watch = DispatchSource.makeProcessSource(identifier: started, eventMask: .exit, queue: queue)
        watch.setEventHandler { self.finish(completion) }
        exitWatch = watch
        watch.resume()

        let writeFD = toChild[1]
        writer.async { [self] in feed(to: writeFD) }
        if lock.withLock({ cancelled }) { stop() }
        scheduler(timeout) { [weak self] in self?.expire() }
    }

    private func abandon(_ completion: (SmartCommandOutcome) -> Void) {
        cleanUp()
        completion(.launchFailed)
    }

    /// posix_spawn into a new process group (group id 0 means the child's own pid), with only the
    /// two pipes and the null device as its descriptors. nil when it could not start.
    private func spawn(stdin: Int32, stdout: Int32, directory: URL) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        // The child must not inherit this thread's signal state: a worker thread can block SIGTERM, and
        // a script that does not reset it would then never see the stop. Empty mask, default dispositions.
        var mask = sigset_t()
        sigemptyset(&mask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGCHLD] { sigaddset(&defaults, signal) }
        guard posix_spawn_file_actions_adddup2(&actions, stdin, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, 1) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, directory.path) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setsigmask(&attributes, &mask) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                           | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) == 0
        else { return nil }

        let path = strdup(executable.path)
        let variables = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { free(path); variables.forEach { free($0) } }
        var arguments: [UnsafeMutablePointer<CChar>?] = [path, nil]
        var variablePointers = variables + [nil]
        var child: pid_t = 0
        guard posix_spawn(&child, executable.path, &actions, &attributes, &arguments, &variablePointers) == 0 else { return nil }
        return child
    }

    /// Writes the request, then closes stdin. A child that exits without reading gives EPIPE; that is fine.
    private func feed(to descriptor: Int32) {
        input.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count, let base = buffer.baseAddress {
                let n = write(descriptor, base + offset, buffer.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0, errno == EINTR { continue }
                break
            }
        }
        close(descriptor)
    }

    /// Reads whatever is there without blocking, and kills the group once it passes the cap.
    private func pump() {
        lock.lock()
        defer { lock.unlock() }
        guard !drained else { return }
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let n = read(readFD, &chunk, chunk.count)
            if n > 0 {
                output.append(chunk, count: n)
                guard output.count > maxOutput else { continue }
                overflowed = true
                stopReading()
                signalGroup(SIGKILL)
                return
            }
            if n < 0, errno == EINTR { continue }
            if n == 0 { stopReading() }
            return
        }
    }

    /// Called with the lock held.
    private func stopReading() {
        guard !drained else { return }
        drained = true
        reader?.cancel()
    }

    /// Called with the lock held. Safe only while the leader is not reaped: its pid is then still ours.
    private func signalGroup(_ signal: Int32) {
        guard pid > 0, !reaped else { return }
        kill(-pid, signal)
    }

    func cancel() {
        lock.withLock { cancelled = true }
        stop()
    }

    private func expire() {
        let live = lock.withLock { () -> Bool in
            guard pid > 0, !reaped else { return false }
            timedOut = true
            return true
        }
        if live { stop() }
    }

    /// SIGTERM to the whole group now, SIGKILL after the grace if anything is left.
    private func stop() {
        lock.withLock { signalGroup(SIGTERM) }
        queue.asyncAfter(deadline: .now() + killGrace) { [self] in lock.withLock { signalGroup(SIGKILL) } }
    }

    /// The leader exited. Whatever else is in its group is killed, so none outlives the call.
    private func finish(_ completion: (SmartCommandOutcome) -> Void) {
        // Stragglers die, and the group is marked gone, before the leader is reaped: from then on no
        // late cancel or deadline may signal a pid that is about to be reused.
        lock.withLock {
            signalGroup(SIGKILL)
            reaped = true
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        pump()
        let outcome: SmartCommandOutcome = lock.withLock {
            stopReading()
            exitWatch?.cancel()
            if timedOut { return .timedOut }
            if cancelled { return .cancelled }
            if overflowed { return .outputTooLarge }
            let exited = (status & 0x7F) == 0
            return .exited(status: exited ? (status >> 8) & 0xFF : 128 + (status & 0x7F), output: output)
        }
        cleanUp()
        completion(outcome)
    }

    private func cleanUp() {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }
}

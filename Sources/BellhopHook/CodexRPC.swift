import BellhopSupport
import Darwin
import Foundation

/// One entry of `hooks/list` that Codex reports for hooks.json.
struct CodexHook {
    let key: String
    let event: String
    let command: String
    let source: String
    let currentHash: String
    let trustStatus: String

    /// Only the exact commands this install writes are trusted (the fast path and the phone-approval
    /// entry); a lookalike or planted entry is not.
    var isOurs: Bool {
        source == "user" && (command == Installer.command(arguments: "codex")
            || command == Installer.command(arguments: CodexInstaller.awaitArgument))
    }
    var isTrusted: Bool { trustStatus == "trusted" }

    /// An entry in the bare form 0.1.0 wrote (this program's path, no guard). Counted only to say
    /// whether such hooks are trusted; `trustOurs` never trusts one.
    var isOursBare: Bool {
        source == "user" && (command == Installer.bareCommand(arguments: "codex")
            || command == Installer.bareCommand(arguments: CodexInstaller.awaitArgument))
    }

    /// An entry `uninstall-all` takes out: the exact commands above, or the same program from
    /// another app path or in the bare form 0.1.0 wrote (what `Installer.strippingOurs` removes).
    var isOursToRemove: Bool {
        source == "user" && Installer.isOurCommand(command, arguments: "codex", awaitArgument: CodexInstaller.awaitArgument)
    }
}

enum CodexRPCError: Error, CustomStringConvertible {
    case spawn(String)
    case timeout(String)
    case closed
    case server(String)
    case malformed(String)
    case backup
    case notTrusted
    case tooLarge
    /// A `config/batchWrite` refusal. Codex names the reason in `config_write_error_code`; its message
    /// can quote the file it parsed, so callers branch on the code and never print the message.
    case configWrite(code: String, message: String)

    var description: String {
        switch self {
        case .spawn(let m): return "could not start codex app-server: \(m)"
        case .timeout(let m): return "timed out waiting for \(m)"
        case .closed: return "codex app-server closed the connection"
        case .server(let m): return "codex app-server error: \(m)"
        case .malformed(let m): return "unexpected reply: \(m)"
        case .backup: return "could not back up config.toml"
        case .notTrusted: return "hooks are still untrusted after the trust write"
        case .tooLarge: return "codex app-server reply is over \(CodexRPC.replyCap) bytes"
        case .configWrite(_, let m): return "codex app-server error: \(m)"
        }
    }
}

/// A minimal client for `codex app-server`: newline-delimited JSON-RPC over stdio.
/// Replies are matched by id; notifications and server requests are skipped. Every
/// read has a deadline and the child is always terminated.
final class CodexRPC {
    static let perCall: TimeInterval = 10
    static let overall: TimeInterval = 20
    /// The most one call may take in from the child, and the most an unfinished line may hold. A child
    /// that floods stdout is stopped here instead of growing the buffer until the deadline.
    static let replyCap = 2 * 1024 * 1024

    private let process = Process()
    private let toChild = Pipe()
    private let fromChild = Pipe()
    private var buffer = Data()
    private var receivedThisCall = 0
    private var nextID = 0
    private let hardDeadline: ContinuousClock.Instant
    private let isCancelled: (() -> Bool)?
    /// A reply line that is not a JSON object fails the call at once instead of being skipped. Skipping
    /// suits notifications, but a reply Foundation cannot parse (a number such as `1e400`) would
    /// otherwise leave the caller waiting out the deadline for it.
    var rejectsUnparseableLines = false

    init(codex: URL, home: URL, overall: TimeInterval = CodexRPC.overall, isCancelled: (() -> Bool)? = nil) throws {
        signal(SIGPIPE, SIG_IGN)
        hardDeadline = .now + .seconds(overall)
        self.isCancelled = isCancelled
        process.executableURL = codex
        process.arguments = ["app-server"]
        process.environment = ChildEnvironment.codexAppServer(
            from: ProcessInfo.processInfo.environment, codexHome: home.path)
        process.currentDirectoryURL = home
        process.standardInput = toChild
        process.standardOutput = fromChild
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw CodexRPCError.spawn("\(error)") }
    }

    /// Stops the child, with a forced stop if it ignores SIGTERM.
    func close(grace: Duration = .seconds(2)) {
        try? toChild.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        let limit = ContinuousClock.now + grace
        while process.isRunning && .now < limit { usleep(20_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    private func send(_ object: [String: Any]) throws {
        guard isCancelled?() != true else { throw CodexRPCError.closed }
        guard var data = try? JSONSerialization.data(withJSONObject: object) else {
            throw CodexRPCError.malformed("could not encode request")
        }
        data.append(0x0A)
        let fd = toChild.fileHandleForWriting.fileDescriptor
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { throw CodexRPCError.closed }
                off += n
            }
        }
    }

    private func readLine(until deadline: ContinuousClock.Instant, waitingFor what: String) throws -> Data {
        let fd = fromChild.fileHandleForReading.fileDescriptor
        let pollLimit: Duration = isCancelled == nil ? .seconds(60) : .milliseconds(100)
        while true {
            guard isCancelled?() != true else { throw CodexRPCError.closed }
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return Data(line)
            }
            let remaining = deadline - .now
            guard remaining > .zero else { throw CodexRPCError.timeout(what) }
            let ms = Int32(min(remaining, pollLimit) / .milliseconds(1))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, ms)
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 && isCancelled != nil { continue }
            if ready == 0 || ready < 0 { throw CodexRPCError.timeout(what) }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw CodexRPCError.closed }
            receivedThisCall += n
            buffer.append(contentsOf: chunk[0..<n])
            if receivedThisCall > Self.replyCap || buffer.count > Self.replyCap { throw CodexRPCError.tooLarge }
        }
    }

    /// Sends a request and returns its `result`, skipping everything that is not its reply.
    func call(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        try call(method, anyParams: params)
    }

    /// `params` is any JSON value: a method the schema gives `null` parameters takes `NSNull()`.
    func call(_ method: String, anyParams params: Any) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        receivedThisCall = 0
        try send(["id": id, "method": method, "params": params])
        let deadline = min(.now + .seconds(Self.perCall), hardDeadline)
        while true {
            let line = try readLine(until: deadline, waitingFor: method)
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                if rejectsUnparseableLines && !line.isEmpty { throw CodexRPCError.malformed("\(method): a line that is not JSON") }
                continue
            }
            guard obj["method"] == nil, (obj["id"] as? Int) == id else { continue }
            if let err = obj["error"] as? [String: Any] {
                if let code = (err["data"] as? [String: Any])?["config_write_error_code"] as? String {
                    throw CodexRPCError.configWrite(code: code, message: err["message"] as? String ?? "\(err)")
                }
                throw CodexRPCError.server(err["message"] as? String ?? "\(err)")
            }
            guard let result = obj["result"] as? [String: Any] else { throw CodexRPCError.malformed(method) }
            return result
        }
    }

    func notify(_ method: String) throws { try send(["method": method]) }

    func handshake() throws {
        _ = try call("initialize", ["clientInfo": ["name": "bellhop", "version": "1"]])
        try notify("initialized")
    }

    /// Every hook Codex sees for `home`'s hooks.json, parsed.
    func listHooks(home: URL) throws -> [CodexHook] {
        let result = try call("hooks/list", ["cwds": [home.path]])
        guard let data = result["data"] as? [[String: Any]] else { throw CodexRPCError.malformed("hooks/list") }
        let hooks = (data.first?["hooks"] as? [[String: Any]]) ?? []
        return hooks.compactMap { h in
            guard let key = h["key"] as? String, let hash = h["currentHash"] as? String else { return nil }
            return CodexHook(
                key: key,
                event: h["eventName"] as? String ?? "",
                command: h["command"] as? String ?? "",
                source: h["source"] as? String ?? "",
                currentHash: hash,
                trustStatus: h["trustStatus"] as? String ?? "")
        }
    }

    /// Every model `model/list` returns for the signed-in account, following `nextCursor`. Hidden
    /// models are not asked for. A server that keeps paging past `maxModelPages` is malformed.
    static let maxModelPages = 10

    func listModels() throws -> [[String: Any]] {
        var models: [[String: Any]] = []
        var cursor: String?
        for _ in 0..<Self.maxModelPages {
            var params: [String: Any] = ["limit": 100, "includeHidden": false]
            if let cursor { params["cursor"] = cursor }
            let result = try call("model/list", params)
            guard let page = result["data"] as? [[String: Any]] else { throw CodexRPCError.malformed("model/list") }
            models += page
            guard let next = result["nextCursor"] as? String, !next.isEmpty else { return models }
            cursor = next
        }
        throw CodexRPCError.malformed("model/list paged past \(Self.maxModelPages) pages")
    }

    /// `config/read` with every layer, for `cwd`'s project layers when a folder is given.
    func readConfig(cwd: String?) throws -> [String: Any] {
        var params: [String: Any] = ["includeLayers": true]
        if let cwd { params["cwd"] = cwd }
        return try call("config/read", params)
    }

    /// Every profile `permissionProfile/list` returns for `cwd`, following `nextCursor`. A server that
    /// keeps paging past `maxProfilePages` is malformed.
    static let maxProfilePages = 10

    func listProfiles(cwd: String?) throws -> [[String: Any]] {
        var profiles: [[String: Any]] = []
        var cursor: String?
        for _ in 0..<Self.maxProfilePages {
            var params: [String: Any] = [:]
            if let cwd { params["cwd"] = cwd }
            if let cursor { params["cursor"] = cursor }
            let result = try call("permissionProfile/list", params)
            guard let page = result["data"] as? [[String: Any]] else { throw CodexRPCError.malformed("permissionProfile/list") }
            profiles += page
            guard let next = result["nextCursor"] as? String, !next.isEmpty else { return profiles }
            cursor = next
        }
        throw CodexRPCError.malformed("permissionProfile/list paged past \(Self.maxProfilePages) pages")
    }

    /// The `configRequirements/read` result whole. The caller keeps only the allow-lists.
    func readRequirements() throws -> [String: Any] {
        try call("configRequirements/read", anyParams: NSNull())
    }

    /// One `config/batchWrite` of ordinary keys to the user's `config.toml`, refused by Codex unless
    /// the file is still at `expectedVersion`. No file path is sent, so Codex can only write its own
    /// user layer; a reply is returned whole and the caller reads what it needs.
    func writeConfig(edits: [[String: Any]], expectedVersion: String, reload: Bool) throws -> [String: Any] {
        try call("config/batchWrite", ["edits": edits, "expectedVersion": expectedVersion, "reloadUserConfig": reload])
    }

    // MARK: Whole operations

    /// The account's models, within `overall` seconds for the whole exchange.
    static func modelList(codex: URL, home: URL, overall: TimeInterval) throws -> [[String: Any]] {
        let rpc = try CodexRPC(codex: codex, home: home, overall: overall)
        defer { rpc.close() }
        try rpc.handshake()
        return try rpc.listModels()
    }

    /// Bellhop's hooks as Codex sees them, with their trust status (`bare`: the 0.1.0 form instead).
    static func ourHooks(codex: URL, home: URL, bare: Bool = false) throws -> [CodexHook] {
        let rpc = try CodexRPC(codex: codex, home: home)
        defer { rpc.close() }
        try rpc.handshake()
        return try rpc.listHooks(home: home).filter(bare ? \.isOursBare : \.isOurs)
    }

    /// Trusts every Bellhop hook that is not trusted yet, through `config/batchWrite`
    /// (config.toml is never edited by hand), then re-lists and checks. config.toml is
    /// backed up first. Returns Bellhop's hooks as re-listed.
    static func trustOurs(codex: URL, home: URL, config: URL) throws -> [CodexHook] {
        let rpc = try CodexRPC(codex: codex, home: home)
        defer { rpc.close() }
        try rpc.handshake()
        let ours = try rpc.listHooks(home: home).filter(\.isOurs)
        let pending = ours.filter { !$0.isTrusted }
        if pending.isEmpty { return ours }

        if FileManager.default.fileExists(atPath: config.path), !ConfigFile.backUp(config) {
            throw CodexRPCError.backup
        }
        let edits: [[String: Any]] = pending.map {
            [
                "keyPath": "hooks.state",
                "mergeStrategy": "upsert",
                "value": [$0.key: ["trusted_hash": $0.currentHash]],
            ]
        }
        _ = try rpc.call("config/batchWrite", ["edits": edits, "reloadUserConfig": true])

        let after = try rpc.listHooks(home: home).filter(\.isOurs)
        guard !after.isEmpty, after.allSatisfy(\.isTrusted) else { throw CodexRPCError.notTrusted }
        return after
    }

    /// Changes config.toml's `hooks.state` through `config/batchWrite` (config.toml is never edited
    /// by hand) after a backup: the `plan`'s keys are deleted first, then its carried hashes written.
    /// A key is a quoted path segment because it holds dots and slashes.
    static func apply(_ plan: TrustPlan, codex: URL, home: URL, config: URL) throws {
        if plan.isEmpty { return }
        if FileManager.default.fileExists(atPath: config.path), !ConfigFile.backUp(config) {
            throw CodexRPCError.backup
        }
        let rpc = try CodexRPC(codex: codex, home: home)
        defer { rpc.close() }
        try rpc.handshake()
        var edits: [[String: Any]] = plan.forget.map {
            let quoted = $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return ["keyPath": "hooks.state.\"\(quoted)\"", "mergeStrategy": "replace", "value": NSNull()]
        }
        edits += plan.carry.map {
            ["keyPath": "hooks.state", "mergeStrategy": "upsert", "value": [$0.key: ["trusted_hash": $0.hash]]]
        }
        _ = try rpc.call("config/batchWrite", ["edits": edits, "reloadUserConfig": true])
    }

    /// Every hook Codex lists for `home`, ours or not, as the plan needs them.
    static func allHooks(codex: URL, home: URL) throws -> [CodexHook] {
        let rpc = try CodexRPC(codex: codex, home: home)
        defer { rpc.close() }
        try rpc.handshake()
        return try rpc.listHooks(home: home)
    }
}

/// What to change in `hooks.state` when entries leave hooks.json, so that nothing the user had
/// trusted loses its trust and nothing is trusted that was not. Codex keys trust by position, so a
/// hook of the user's that sat after a removed one gets a new key: the same trusted hash is written
/// under it (only if it was trusted, and its hash is unchanged), and the old key is deleted.
struct TrustPlan {
    /// Keys to delete: the removed hooks' (when asked), and every key a surviving hook left or took.
    private(set) var forget: [String] = []
    /// Trust to write under a surviving hook's new key.
    private(set) var carry: [(key: String, hash: String)] = []
    /// Surviving hooks that could not be matched before and after: nothing is carried for them.
    private(set) var unmatched: [CodexHook] = []
    /// How many removed hooks had their trust forgotten.
    private(set) var removedCount = 0

    var isEmpty: Bool { forget.isEmpty && carry.isEmpty }

    /// `before` and `after` are Codex's lists around the change; `isRemoved` selects what left. The
    /// survivors are matched event by event in order, by their content hash.
    init(before: [CodexHook], after: [CodexHook], isRemoved: (CodexHook) -> Bool, forgetRemoved: Bool) {
        let removed = before.filter(isRemoved)
        removedCount = removed.count
        if forgetRemoved { forget = removed.map(\.key) }
        let kept = Dictionary(grouping: before.filter { !isRemoved($0) }, by: \.event)
        let now = Dictionary(grouping: after.filter { !isRemoved($0) }, by: \.event)
        for event in Set(kept.keys).union(now.keys).sorted() {
            let old = kept[event] ?? [], new = now[event] ?? []
            guard old.count == new.count, zip(old, new).allSatisfy({ $0.currentHash == $1.currentHash }) else {
                unmatched += old
                continue
            }
            for (was, is_) in zip(old, new) where was.key != is_.key {
                forget += [was.key, is_.key]
                if was.isTrusted { carry.append((is_.key, was.currentHash)) }
            }
        }
        var seen = Set<String>()
        forget = forget.filter { seen.insert($0).inserted }
    }
}

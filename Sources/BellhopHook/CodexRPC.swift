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

    var description: String {
        switch self {
        case .spawn(let m): return "could not start codex app-server: \(m)"
        case .timeout(let m): return "timed out waiting for \(m)"
        case .closed: return "codex app-server closed the connection"
        case .server(let m): return "codex app-server error: \(m)"
        case .malformed(let m): return "unexpected reply: \(m)"
        case .backup: return "could not back up config.toml"
        case .notTrusted: return "hooks are still untrusted after the trust write"
        }
    }
}

/// A minimal client for `codex app-server`: newline-delimited JSON-RPC over stdio.
/// Replies are matched by id; notifications and server requests are skipped. Every
/// read has a deadline and the child is always terminated.
final class CodexRPC {
    static let perCall: TimeInterval = 10
    static let overall: TimeInterval = 20

    private let process = Process()
    private let toChild = Pipe()
    private let fromChild = Pipe()
    private var buffer = Data()
    private var nextID = 0
    private let hardDeadline: Date

    init(codex: URL, home: URL, overall: TimeInterval = CodexRPC.overall) throws {
        signal(SIGPIPE, SIG_IGN)
        hardDeadline = Date().addingTimeInterval(overall)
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

    /// Stops the child, with a hard kill if it ignores SIGTERM.
    func close() {
        try? toChild.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        let limit = Date().addingTimeInterval(2)
        while process.isRunning && Date() < limit { usleep(20_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    private func send(_ object: [String: Any]) throws {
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

    private func readLine(until deadline: Date, waitingFor what: String) throws -> Data {
        let fd = fromChild.fileHandleForReading.fileDescriptor
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return Data(line)
            }
            let ms = Int32(max(0, min(deadline.timeIntervalSinceNow, 60) * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, ms)
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 || ready < 0 { throw CodexRPCError.timeout(what) }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw CodexRPCError.closed }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    /// Sends a request and returns its `result`, skipping everything that is not its reply.
    func call(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        try send(["id": id, "method": method, "params": params])
        let deadline = min(Date().addingTimeInterval(Self.perCall), hardDeadline)
        while true {
            let line = try readLine(until: deadline, waitingFor: method)
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  obj["method"] == nil, (obj["id"] as? Int) == id
            else { continue }
            if let err = obj["error"] as? [String: Any] {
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

    // MARK: Whole operations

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

        if FileManager.default.fileExists(atPath: config.path), !Installer.backUp(config) {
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

    /// The keys of every Bellhop hook Codex lists for `home`, whatever app path or command form wrote it.
    static func keysToRemove(codex: URL, home: URL) throws -> [String] {
        let rpc = try CodexRPC(codex: codex, home: home)
        defer { rpc.close() }
        try rpc.handshake()
        return try rpc.listHooks(home: home).filter(\.isOursToRemove).map(\.key)
    }

    /// Deletes the trust entries for `keys` from config.toml's `hooks.state`, through
    /// `config/batchWrite` (config.toml is never edited by hand) after a backup. A key is a quoted
    /// path segment because it holds dots and slashes.
    static func forgetTrust(keys: [String], codex: URL, home: URL, config: URL) throws {
        if keys.isEmpty { return }
        if FileManager.default.fileExists(atPath: config.path), !Installer.backUp(config) {
            throw CodexRPCError.backup
        }
        let rpc = try CodexRPC(codex: codex, home: home)
        defer { rpc.close() }
        try rpc.handshake()
        let edits: [[String: Any]] = keys.map {
            let quoted = $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return ["keyPath": "hooks.state.\"\(quoted)\"", "mergeStrategy": "replace", "value": NSNull()]
        }
        _ = try rpc.call("config/batchWrite", ["edits": edits, "reloadUserConfig": true])
    }
}

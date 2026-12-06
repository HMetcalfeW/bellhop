import Darwin
import Foundation

/// Adds or removes Bellhop's entries in `$CODEX_HOME/hooks.json`, has Codex trust them
/// (unreviewed hooks silently never run), and reports one status code for both.
///
///   0 trusted, no stale host   1 not (fully) installed   2 untrusted or modified
///   3 trusted, a running host needs a restart   4 trust unknown (no codex, RPC failed)   5 error
enum CodexInstaller {
    /// Codex's cap on how long Interrupt and SessionEnd hooks may take.
    static let events: [(name: String, timeout: Int)] = [
        ("SessionStart", 5), ("UserPromptSubmit", 5), ("PreToolUse", 5), ("PermissionRequest", 5),
        ("PostToolUse", 5), ("Stop", 5), ("SubagentStart", 5), ("SubagentStop", 5),
        ("Interrupt", 3), ("SessionEnd", 3),
    ]

    /// The phone-approval entry (3.7): its own PermissionRequest hook, kept apart from the fast path.
    static let awaitArgument = "codex-await"
    static let awaitTimeout = 140

    // MARK: Paths

    static var codexHome: URL {
        if let h = ProcessInfo.processInfo.environment["CODEX_HOME"], !h.isEmpty {
            return URL(fileURLWithPath: h, isDirectory: true)
        }
        return Installer.home.appendingPathComponent(".codex", isDirectory: true)
    }

    static var hooksURL: URL { codexHome.appendingPathComponent("hooks.json") }
    static var configURL: URL { codexHome.appendingPathComponent("config.toml") }

    /// Where a CLI install lands. A GUI-launched app has no shell PATH, so these are explicit.
    static let systemBinDirs = ["/opt/homebrew/bin", "/usr/local/bin"]

    /// The first executable codex: `$BELLHOP_CODEX`, the system and home bin directories, then the
    /// newest bundled codex of the VS Code and Cursor extensions. A copy of
    /// `CodexLocator.resolve` in the Bellhop target (this one is a separate executable and
    /// cannot import it); keep the two in step. The source is logged to stderr.
    static func findCodex() -> URL? {
        let env = ProcessInfo.processInfo.environment
        // A redirected BELLHOP_HOME is a sandboxed run: keep the machine's own installs out of it.
        let system = (env["BELLHOP_HOME"] ?? "").isEmpty ? systemBinDirs : []
        guard let found = locateCodex(environment: env, home: Installer.home, systemBinDirs: system) else { return nil }
        FileHandle.standardError.write(Data("bellhop-hook: using codex \(found.url.path) (\(found.source))\n".utf8))
        return found.url
    }

    static func locateCodex(
        environment: [String: String], home: URL, systemBinDirs: [String],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> (url: URL, source: String)? {
        if let custom = environment["BELLHOP_CODEX"], !custom.isEmpty, isExecutable(custom) {
            return (URL(fileURLWithPath: custom), "BELLHOP_CODEX")
        }
        let dirs = systemBinDirs + [".local/bin", ".npm-global/bin", ".bun/bin"].map { home.appendingPathComponent($0).path }
        for dir in dirs {
            let path = (dir as NSString).appendingPathComponent("codex")
            if isExecutable(path) { return (URL(fileURLWithPath: path), dir) }
        }
        for (name, path) in [("VS Code extension", ".vscode/extensions"), ("Cursor extension", ".cursor/extensions")] {
            if let url = bundledCodex(in: home.appendingPathComponent(path, isDirectory: true)) { return (url, name) }
        }
        return nil
    }

    /// The newest `openai.chatgpt-*` extension's bundled codex, if it is executable.
    static func bundledCodex(in extensions: URL) -> URL? {
        let fm = FileManager.default
        let prefix = "openai.chatgpt-"
        let dirs = ((try? fm.contentsOfDirectory(atPath: extensions.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }
            .sorted { versionLess(String($0.dropFirst(prefix.count)), String($1.dropFirst(prefix.count))) }
        for dir in dirs.reversed() {
            let bin = extensions.appendingPathComponent(dir).appendingPathComponent("bin", isDirectory: true)
            for arch in ((try? fm.contentsOfDirectory(atPath: bin.path)) ?? []).sorted() {
                let candidate = bin.appendingPathComponent(arch).appendingPathComponent("codex")
                if fm.isExecutableFile(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    /// Numeric comparison of the leading dotted number ("26.1201.41126-darwin-arm64"), name order as tiebreak.
    static func versionLess(_ a: String, _ b: String) -> Bool {
        func numbers(_ s: String) -> [Int] {
            s.prefix { $0.isNumber || $0 == "." }.split(separator: ".").compactMap { Int($0) }
        }
        let (x, y) = (numbers(a), numbers(b))
        for i in 0..<max(x.count, y.count) {
            let (p, q) = (i < x.count ? x[i] : 0, i < y.count ? y[i] : 0)
            if p != q { return p < q }
        }
        return a < b
    }

    // MARK: hooks.json

    /// nil when the file exists but is not a JSON object; an absent or empty file is `[:]`.
    static func load() -> [String: Any]? {
        guard let data = try? Data(contentsOf: hooksURL) else { return [:] }
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func installedCount(_ doc: [String: Any]) -> Int {
        Installer.installedEvents(in: doc["hooks"] as? [String: Any] ?? [:], among: events.map(\.name), arguments: "codex", exact: true).count
    }

    /// Writes `doc` unless it already equals what is on disk; backs the old file up first.
    /// Returns false (after printing why) when the write could not be done.
    private static func write(_ doc: [String: Any], over existing: [String: Any]) -> Bool {
        if NSDictionary(dictionary: doc).isEqual(to: existing) { return true }
        let fm = FileManager.default
        let target = Installer.resolvedTarget(hooksURL)
        if fm.fileExists(atPath: target.path) {
            guard Installer.backUp(target) else {
                print("Could not back up \(target.path); not touching it.")
                return false
            }
        }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: doc, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])
            try data.write(to: target, options: .atomic)
            return true
        } catch {
            print("Could not write \(hooksURL.path): \(error)")
            return false
        }
    }

    // MARK: Commands

    static func install() -> Int32 {
        guard let existing = load() else { return unparseable() }
        var doc = existing
        let stripped = Installer.strippingOurs(existing["hooks"] as? [String: Any] ?? [:], arguments: "codex")
        let appended = Installer.appendingOurs(to: stripped, events: events, command: Installer.command(arguments: "codex"))
        // An existing phone-approval entry stays, last, so re-adding our group does not move it.
        doc["hooks"] = Installer.movingAwaitLast(appended, argument: awaitArgument)
        guard write(doc, over: existing) else { return 5 }
        print("Installed Bellhop hooks for \(events.count) Codex events → \(Installer.hookPath)")

        guard let codex = findCodex() else { return report(.failure(TrustFailure(reason: "codex not found"))) }
        do {
            return report(.success(try CodexRPC.trustOurs(codex: codex, home: codexHome, config: configURL)))
        } catch {
            return report(.failure(TrustFailure(reason: "\(error)")))
        }
    }

    static func uninstall() -> Int32 {
        guard let existing = load() else { return unparseable() }
        let hooks = existing["hooks"] as? [String: Any] ?? [:]
        let stripped = Installer.strippingOurs(hooks, arguments: "codex", awaitArgument: awaitArgument)
        if NSDictionary(dictionary: stripped).isEqual(to: hooks) {
            print("No Bellhop hooks in \(hooksURL.path)")
            return 0
        }
        var doc = existing
        doc["hooks"] = stripped
        guard write(doc, over: existing) else { return 5 }
        print("Removed Bellhop hooks from \(hooksURL.path)")
        return 0
    }

    /// `bellhop-hook approve-install codex`: adds the `codex-await` entry (timeout 140), then has
    /// Codex trust it with the fast-path hooks. Exit codes as for `codex-install`.
    static func approveInstall() -> Int32 {
        guard let existing = load() else { return unparseable() }
        var doc = existing
        doc["hooks"] = Installer.approvalHooks(
            existing["hooks"] as? [String: Any] ?? [:], argument: awaitArgument, timeout: awaitTimeout, install: true)
        guard write(doc, over: existing) else { return 5 }
        print("Installed the phone approval hook for Codex → \(Installer.hookPath)")

        guard let codex = findCodex() else { return approveReport(.failure(TrustFailure(reason: "codex not found"))) }
        do {
            return approveReport(.success(try trustApproval(codex: codex)))
        } catch {
            return approveReport(.failure(TrustFailure(reason: "\(error)")))
        }
    }

    /// `bellhop-hook approve-uninstall codex`: removes only the `codex-await` entry.
    static func approveUninstall() -> Int32 {
        guard let existing = load() else { return unparseable() }
        let hooks = existing["hooks"] as? [String: Any] ?? [:]
        let stripped = Installer.approvalHooks(hooks, argument: awaitArgument, timeout: awaitTimeout, install: false)
        if NSDictionary(dictionary: stripped).isEqual(to: hooks) {
            print("No phone approval hook in \(hooksURL.path)")
            return 0
        }
        var doc = existing
        doc["hooks"] = stripped
        guard write(doc, over: existing) else { return 5 }
        print("Removed the phone approval hook from \(hooksURL.path)")
        return 0
    }

    /// Trusts what is not trusted yet among the fast-path hooks and the approval hook, the way
    /// `CodexRPC.trustOurs` does for the fast path alone, and returns the approval hooks as
    /// re-listed (never empty).
    static func trustApproval(codex: URL) throws -> [CodexHook] {
        let rpc = try CodexRPC(codex: codex, home: codexHome)
        defer { rpc.close() }
        try rpc.handshake()
        let approval = Installer.command(arguments: awaitArgument)
        func ours(_ hooks: [CodexHook]) -> [CodexHook] {
            hooks.filter { $0.isOurs || ($0.source == "user" && $0.command == approval) }
        }
        let listed = ours(try rpc.listHooks(home: codexHome))
        let pending = listed.filter { !$0.isTrusted }
        if !pending.isEmpty {
            if FileManager.default.fileExists(atPath: configURL.path), !Installer.backUp(configURL) {
                throw CodexRPCError.backup
            }
            let edits: [[String: Any]] = pending.map {
                ["keyPath": "hooks.state", "mergeStrategy": "upsert", "value": [$0.key: ["trusted_hash": $0.currentHash]]]
            }
            _ = try rpc.call("config/batchWrite", ["edits": edits, "reloadUserConfig": true])
        }
        let after = ours(try rpc.listHooks(home: codexHome))
        let granted = after.filter { $0.command == approval }
        guard !granted.isEmpty, after.allSatisfy(\.isTrusted) else { throw CodexRPCError.notTrusted }
        return granted
    }

    /// The exit code `evaluate` gives (2 untrusted, 3 restart a running host, 4 trust unknown,
    /// 0 trusted) with a line about the approval hook alone.
    static func approveReport(_ trust: Result<[CodexHook], TrustFailure>) -> Int32 {
        let (code, line): (Int32, String)
        switch trust {
        case .failure(let f):
            (code, line) = (4, "Codex phone approval hook installed; trust unknown (\(f.reason))")
        case .success(let hooks) where hooks.isEmpty || !hooks.allSatisfy(\.isTrusted):
            (code, line) = (2, "Codex phone approval hook installed, untrusted; run bellhop-hook approve-install codex")
        case .success:
            if hasStaleHost() {
                (code, line) = (3, "Codex phone approval hook installed, trusted; restart Codex (VS Code or terminal sessions)")
            } else {
                (code, line) = (0, "Codex phone approval hook installed, trusted")
            }
        }
        print(line)
        return code
    }

    static func status() -> Int32 {
        guard let doc = load() else { return unparseable() }
        guard installedCount(doc) == events.count else { return report(nil) }
        guard let codex = findCodex() else { return report(.failure(TrustFailure(reason: "codex not found"))) }
        do {
            return report(.success(try CodexRPC.ourHooks(codex: codex, home: codexHome)))
        } catch {
            return report(.failure(TrustFailure(reason: "\(error)")))
        }
    }

    private static func unparseable() -> Int32 {
        print("Could not parse \(hooksURL.path); not touching it.")
        return 5
    }

    // MARK: Status

    /// `trust` is nil when the hooks are not (all) installed; otherwise Codex's view of them.
    static func report(_ trust: Result<[CodexHook], TrustFailure>?) -> Int32 {
        let (code, line) = evaluate(trust, staleHost: { hasStaleHost() })
        print(line)
        return code
    }

    struct TrustFailure: Error { let reason: String }

    static func evaluate(
        _ trust: Result<[CodexHook], TrustFailure>?, staleHost: () -> Bool
    ) -> (Int32, String) {
        let n = events.count
        guard let trust else {
            let doc = load() ?? [:]
            return (1, "Codex hooks: \(installedCount(doc))/\(n) events installed")
        }
        switch trust {
        case .failure(let f):
            return (4, "Codex hooks: \(n)/\(n) events installed; trust unknown (\(f.reason))")
        case .success(let ours):
            if ours.isEmpty || !ours.allSatisfy(\.isTrusted) {
                return (2, "Codex hooks: \(n)/\(n) events installed, untrusted; run bellhop-hook codex-install")
            }
            if staleHost() {
                return (3, "Codex hooks: \(n)/\(n) events installed, trusted; restart Codex (VS Code or terminal sessions)")
            }
            return (0, "Codex hooks: \(n)/\(n) events installed, trusted")
        }
    }

    // MARK: Stale host

    /// A same-user `codex` process using our CODEX_HOME that started before hooks.json last changed
    /// has not read the hooks yet: the user must restart it. The VS Code extension's app-server and
    /// a terminal `codex` are both processes named codex, so one check covers both hosts.
    static func hasStaleHost() -> Bool {
        guard let mtime = (try? FileManager.default.attributesOfItem(atPath: hooksURL.path))?[.modificationDate] as? Date
        else { return false }
        let ours = resolved(codexHome.path)
        let realDefault = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        return codexProcesses().contains { proc in
            guard proc.started < mtime else { return false }
            let env = processEnvironment(pid: proc.pid)
            guard let env else { return false }
            let theirs = (env["CODEX_HOME"]).flatMap { $0.isEmpty ? nil : $0 } ?? realDefault
            return resolved(theirs) == ours
        }
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    struct HostProcess { let pid: pid_t; let started: Date }

    static func codexProcesses() -> [HostProcess] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let count = size / MemoryLayout<kinfo_proc>.stride + 16
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return [] }
        return procs.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { p in
            var comm = p.kp_proc.p_comm
            let name = withUnsafeBytes(of: &comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name == "codex" else { return nil }
            let t = p.kp_proc.p_un.__p_starttime
            return HostProcess(pid: p.kp_proc.p_pid, started: Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1e6))
        }
    }

    /// The environment of another same-user process, from KERN_PROCARGS2: argc, exec path,
    /// NUL padding, argv, then the environment strings.
    static func processEnvironment(pid: pid_t) -> [String: String]? {
        var maxArgs: Int32 = 0
        var len = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.argmax", &maxArgs, &len, nil, 0) == 0, maxArgs > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: Int(maxArgs))
        var size = buf.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, u_int(mib.count), &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var strings = buf[MemoryLayout<Int32>.size..<size].split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        // strings[0] is the exec path; blanks are the padding after it.
        strings.removeFirst()
        while strings.first == "" { strings.removeFirst() }
        guard strings.count > argc else { return [:] }
        var env: [String: String] = [:]
        for s in strings.dropFirst(argc) {
            guard let eq = s.firstIndex(of: "=") else { continue }
            env[String(s[s.startIndex..<eq])] = String(s[s.index(after: eq)...])
        }
        return env
    }
}

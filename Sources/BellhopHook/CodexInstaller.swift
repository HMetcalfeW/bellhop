import BellhopSupport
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

    /// The first executable codex, by `CodexLocator`'s order, without the machine's own installs
    /// when `BELLHOP_HOME` redirects the home. The source is logged to stderr.
    static func findCodex() -> URL? {
        let env = ProcessInfo.processInfo.environment
        guard let found = CodexLocator.resolve(environment: env, home: Installer.home,
                                               systemBinDirs: CodexLocator.systemBinDirs(forHook: env)) else { return nil }
        FileHandle.standardError.write(Data("bellhop-hook: using codex \(found.url.path) (\(found.source))\n".utf8))
        return found.url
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
        // Bellhop's entries are rewritten where they stand, so a hook of the user's after one keeps
        // its position and its trust. An event with none gets a new group at the end.
        let set = Installer.settingOurs(
            in: existing["hooks"] as? [String: Any] ?? [:], events: events, command: Installer.command(arguments: "codex"),
            arguments: "codex")
        // An existing phone-approval entry stays where it is, last in an event that just got a group.
        let refreshed = Installer.refreshingApproval(set.hooks, argument: awaitArgument, timeout: awaitTimeout)
        doc["hooks"] = Installer.movingAwaitLast(refreshed, argument: awaitArgument, in: set.appended)
        // A duplicate entry of ours that is dropped, or an await group moved last, can still move a
        // hook of the user's: its trust is carried to the new position (see `settleTrust`).
        let removing: (Any) -> Bool = { Installer.isOurs($0, arguments: "codex", awaitArgument: awaitArgument) }
        let moved = Installer.movedHooks(from: existing["hooks"] as? [String: Any] ?? [:],
                                         to: doc["hooks"] as? [String: Any] ?? [:], removing: removing)
        let codex = findCodex()
        let before = moved.isEmpty ? nil : codex.flatMap { try? CodexRPC.allHooks(codex: $0, home: codexHome) }
        guard write(doc, over: existing) else { return 5 }
        print("Installed Bellhop hooks for \(events.count) Codex events → \(Installer.hookPath)")
        if !moved.isEmpty {
            settleTrust(moved: moved, before: before, codex: codex, isRemoved: \.isOursToRemove, forgetRemoved: false)
        }

        guard let codex else { return report(.failure(TrustFailure(reason: "codex not found"))) }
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
        return writeRemoval(existing, stripped, forgetRemoved: false, done: "Removed Bellhop hooks from \(hooksURL.path)",
                            removing: { Installer.isOurs($0, arguments: "codex", awaitArgument: awaitArgument) },
                            isRemoved: \.isOursToRemove)
    }

    /// The Codex part of `bellhop-hook uninstall-all`: takes Bellhop's entries out of hooks.json
    /// (the phone-approval entry too, whatever app path wrote them), then asks Codex to forget its
    /// trust of them. The keys are read before the file changes, because afterwards the hooks are
    /// gone from Codex's list. Without a codex to ask, the hooks still go and the trust entries stay
    /// in config.toml, where nothing refers to them. 0 when hooks.json is clean, 5 when it is not.
    static func uninstallAll() -> Int32 {
        guard let existing = load() else { return unparseable() }
        let hooks = existing["hooks"] as? [String: Any] ?? [:]
        let stripped = Installer.strippingOurs(hooks, arguments: "codex", awaitArgument: awaitArgument)
        if NSDictionary(dictionary: stripped).isEqual(to: hooks) {
            print("No Bellhop hooks in \(hooksURL.path)")
            return 0
        }
        return writeRemoval(existing, stripped, forgetRemoved: true, done: "Removed Bellhop hooks from \(hooksURL.path)",
                            removing: { Installer.isOurs($0, arguments: "codex", awaitArgument: awaitArgument) },
                            isRemoved: \.isOursToRemove)
    }

    /// Writes hooks.json without the entries `removing` selects, then keeps Codex's trust right.
    /// Codex keys trust by position, so a hook of the user's after a removed one gets a new key and
    /// would read as modified: its trust, if it had any, is written under the new key and the old
    /// key is deleted; a hook that was not trusted stays untrusted. `forgetRemoved` also deletes the
    /// trust of the removed hooks. Codex is asked only when one of those two applies. Whatever it
    /// cannot do is said, with the hooks that will need a review. 0, or 5 when hooks.json is not writable.
    private static func writeRemoval(
        _ existing: [String: Any], _ stripped: [String: Any], forgetRemoved: Bool, done: String,
        removing: (Any) -> Bool, isRemoved: (CodexHook) -> Bool
    ) -> Int32 {
        let moved = Installer.movedHooks(from: existing["hooks"] as? [String: Any] ?? [:], to: stripped, removing: removing)
        let needsCodex = forgetRemoved || !moved.isEmpty
        let codex = needsCodex ? findCodex() : nil
        let before = codex.flatMap { try? CodexRPC.allHooks(codex: $0, home: codexHome) }
        var doc = existing
        doc["hooks"] = stripped
        guard write(doc, over: existing) else { return 5 }
        print(done)
        guard needsCodex else { return 0 }

        settleTrust(moved: moved, before: before, codex: codex, isRemoved: isRemoved, forgetRemoved: forgetRemoved)
        return 0
    }

    /// After hooks.json changed: carries the trust of the user's hooks that moved to their new keys
    /// (and forgets the removed hooks' trust when asked) in one `config/batchWrite`. `before` is
    /// Codex's list from before the write; without it or without codex, says so and names the hooks
    /// that will need a review.
    private static func settleTrust(
        moved: [(event: String, command: String)], before: [CodexHook]?, codex: URL?,
        isRemoved: (CodexHook) -> Bool, forgetRemoved: Bool
    ) {
        guard let codex, let before else {
            print("Codex's trust was left in \(configURL.path): codex was not found or did not answer")
            reportReview(moved.map { ($0.event, $0.command) })
            return
        }
        do {
            let plan = TrustPlan(before: before, after: try CodexRPC.allHooks(codex: codex, home: codexHome),
                                 isRemoved: isRemoved, forgetRemoved: forgetRemoved)
            try CodexRPC.apply(plan, codex: codex, home: codexHome, config: configURL)
            if forgetRemoved { print("Removed Codex's trust of \(plan.removedCount) Bellhop hooks from \(configURL.path)") }
            if !plan.carry.isEmpty { print("Kept Codex's trust of \(plan.carry.count) of your hooks that moved") }
            reportReview(plan.unmatched.map { ($0.event, $0.command) })
        } catch {
            print("Codex's trust was left in \(configURL.path): \(error)")
            reportReview(moved.map { ($0.event, $0.command) })
        }
    }

    /// Says which hooks of the user's Codex will ask to review again, because their trust could not be carried.
    private static func reportReview(_ hooks: [(event: String, command: String)]) {
        guard !hooks.isEmpty else { return }
        print("Codex will ask you to review \(hooks.count) of your hooks again, because they moved:")
        for hook in hooks.prefix(5) {
            let text = hook.command.count > 60 ? String(hook.command.prefix(60)) + "…" : hook.command
            print("  \(hook.event): \(text)")
        }
        if hooks.count > 5 { print("  and \(hooks.count - 5) more") }
    }

    /// `bellhop-hook approve-install codex`: adds the `codex-await` entry (timeout 140), then has
    /// Codex trust it (`CodexRPC.trustOurs` covers it and the fast-path hooks). Exit codes as for `codex-install`.
    static func approveInstall() -> Int32 {
        guard let existing = load() else { return unparseable() }
        var doc = existing
        doc["hooks"] = Installer.approvalHooks(
            existing["hooks"] as? [String: Any] ?? [:], argument: awaitArgument, timeout: awaitTimeout, install: true)
        guard write(doc, over: existing) else { return 5 }
        print("Installed the phone approval hook for Codex → \(Installer.hookPath)")

        guard let codex = findCodex() else { return approveReport(.failure(TrustFailure(reason: "codex not found"))) }
        do {
            return approveReport(.success(try CodexRPC.trustOurs(codex: codex, home: codexHome, config: configURL)))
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
        return writeRemoval(existing, stripped, forgetRemoved: false,
                            done: "Removed the phone approval hook from \(hooksURL.path)",
                            removing: { Installer.isAwaitEntry($0, argument: awaitArgument) },
                            isRemoved: { Installer.isAwaitEntry(["command": $0.command], argument: awaitArgument) })
    }

    /// The exit code `evaluate` gives (2 untrusted, 3 restart a running host, 4 trust unknown,
    /// 0 trusted) with a line about the approval hook alone.
    static func approveReport(_ trust: Result<[CodexHook], TrustFailure>) -> Int32 {
        let (code, line): (Int32, String)
        switch trust {
        case .failure(let f):
            (code, line) = (4, "Codex phone approval hook installed; trust unknown (\(f.reason))")
        case .success(let hooks) where !hooks.contains(where: { $0.command == Installer.command(arguments: awaitArgument) })
            || !hooks.allSatisfy(\.isTrusted):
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
        // Entries in 0.1.0's bare form, all ten, are installed and (if Codex trusted them) working:
        // judged by their own trust, and marked outdated.
        let outdated = Installer.isOutdated(doc["hooks"] as? [String: Any] ?? [:], among: events.map(\.name), arguments: "codex")
        guard installedCount(doc) == events.count || outdated else { return report(nil) }
        guard let codex = findCodex() else { return report(.failure(TrustFailure(reason: "codex not found")), outdated: outdated) }
        do {
            return report(.success(try CodexRPC.ourHooks(codex: codex, home: codexHome, bare: outdated)), outdated: outdated)
        } catch {
            return report(.failure(TrustFailure(reason: "\(error)")), outdated: outdated)
        }
    }

    private static func unparseable() -> Int32 {
        print("Could not parse \(hooksURL.path); not touching it.")
        return 5
    }

    // MARK: Status

    /// `trust` is nil when the hooks are not (all) installed; otherwise Codex's view of them.
    static func report(_ trust: Result<[CodexHook], TrustFailure>?, outdated: Bool = false) -> Int32 {
        let (code, line) = evaluate(trust, staleHost: { hasStaleHost() }, outdated: outdated)
        print(line)
        return code
    }

    struct TrustFailure: Error { let reason: String }

    /// `outdated` adds `, outdated` to the line (the exit code is the trust's own), so a caller that
    /// reads the text can tell 0.1.0's entries from current ones.
    static func evaluate(
        _ trust: Result<[CodexHook], TrustFailure>?, staleHost: () -> Bool, outdated: Bool = false
    ) -> (Int32, String) {
        let n = events.count
        let tag = outdated ? ", outdated" : ""
        guard let trust else {
            let doc = load() ?? [:]
            return (1, "Codex hooks: \(installedCount(doc))/\(n) events installed")
        }
        switch trust {
        case .failure(let f):
            return (4, "Codex hooks: \(n)/\(n) events installed\(tag); trust unknown (\(f.reason))")
        case .success(let ours):
            if ours.isEmpty || !ours.allSatisfy(\.isTrusted) {
                return (2, "Codex hooks: \(n)/\(n) events installed, untrusted\(tag); run bellhop-hook codex-install")
            }
            if staleHost() {
                return (3, "Codex hooks: \(n)/\(n) events installed, trusted\(tag); restart Codex (VS Code or terminal sessions)")
            }
            return (0, "Codex hooks: \(n)/\(n) events installed, trusted\(tag)")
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
            guard let env = ProcessTree.environment(of: proc.pid, keys: ["CODEX_HOME"]) else { return false }
            let theirs = (env["CODEX_HOME"]).flatMap { $0.isEmpty ? nil : $0 } ?? realDefault
            return resolved(theirs) == ours
        }
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    struct HostProcess { let pid: pid_t; let started: Date }

    static func codexProcesses() -> [HostProcess] {
        ProcessTree.kernelProcesses(uid: getuid()).compactMap { p in
            guard ProcessTree.name(of: p) == "codex" else { return nil }
            let t = p.kp_proc.p_starttime
            return HostProcess(pid: p.kp_proc.p_pid, started: Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1e6))
        }
    }
}

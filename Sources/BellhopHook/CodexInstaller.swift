import BellhopSupport
import Darwin
import Foundation

/// Adds or removes Bellhop's entries in `$CODEX_HOME/hooks.json`, has Codex trust them
/// (unreviewed hooks silently never run), and reports one status code for both.
///
///   0 trusted, no stale host   1 not (fully) installed   2 untrusted or modified
///   3 trusted, a running host needs a restart   4 trust unknown (no codex, RPC failed)   5 error
enum CodexInstaller {
    /// Codex caps how long Interrupt and SessionEnd hooks may take, hence their shorter timeout.
    static let events: [(name: String, timeout: Int)] = [
        ("SessionStart", 5), ("UserPromptSubmit", 5), ("PreToolUse", 5), ("PermissionRequest", 5),
        ("PostToolUse", 5), ("Stop", 5), ("SubagentStart", 5), ("SubagentStop", 5),
        ("Interrupt", 3), ("SessionEnd", 3),
    ]

    /// The phone-approval entry: its own PermissionRequest hook, kept apart from the fast path.
    static let awaitArgument = "codex-await"

    // MARK: Paths

    static var codexHome: URL {
        if let h = ProcessInfo.processInfo.environment["CODEX_HOME"], !h.isEmpty {
            return URL(fileURLWithPath: h, isDirectory: true)
        }
        return Installer.home.appendingPathComponent(".codex", isDirectory: true)
    }

    static var hooksURL: URL { codexHome.appendingPathComponent("hooks.json") }
    static var configURL: URL { codexHome.appendingPathComponent("config.toml") }

    /// `CodexLocator`'s order. With `BELLHOP_HOME` set, the machine's own installs are left out.
    static func findCodex() -> URL? {
        let env = ProcessInfo.processInfo.environment
        guard let found = CodexLocator.resolve(environment: env, home: Installer.home,
                                               systemBinDirs: CodexLocator.systemBinDirs(forHook: env)) else { return nil }
        FileHandle.standardError.write(Data("bellhop-hook: using codex \(found.url.path) (\(found.source))\n".utf8))
        return found.url
    }

    // MARK: hooks.json

    /// Nil when the file is there but cannot be read as a JSON object; an absent or empty file is `[:]`.
    static func load() -> [String: Any]? { ConfigFile.loadObject(at: hooksURL) }

    static func installedCount(_ doc: [String: Any]) -> Int {
        Installer.installedEvents(in: doc["hooks"] as? [String: Any] ?? [:], among: events.map(\.name), arguments: "codex", exact: true).count
    }

    /// Skips an unchanged `doc` and backs up first. False, after printing why, when it cannot write.
    private static func write(_ doc: [String: Any], over existing: [String: Any]) -> Bool {
        if NSDictionary(dictionary: doc).isEqual(to: existing) { return true }
        guard let failure = ConfigFile.writeObject(
            doc, to: hooksURL, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys], backup: .required)
        else { return true }
        print(failure.message(for: hooksURL))
        return false
    }

    // MARK: Commands

    static func install() -> Int32 {
        guard let existing = load() else { return unparseable() }
        var doc = existing
        // Rewritten in place, so a user's hook after ours keeps its position and therefore its trust.
        let set = Installer.settingOurs(
            in: existing["hooks"] as? [String: Any] ?? [:], events: events, command: Installer.command(arguments: "codex"),
            arguments: "codex")
        // Refresh the approval entry in place, then keep it after any group this run appended.
        let refreshed = Installer.refreshingApproval(set.hooks, argument: awaitArgument, timeout: DecisionWire.codex.hookTimeout)
        doc["hooks"] = Installer.movingAwaitLast(refreshed, argument: awaitArgument, in: set.appended)
        // Dropping a duplicate or moving the await group can still move a user hook, so carry its trust.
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

    static func uninstall() -> Int32 { removeOurs(forgetRemoved: false) }

    /// Removes Bellhop's entries (any app path, approval too) and has Codex forget their trust, reading the
    /// keys first, because Codex stops listing a hook once it leaves the file. Without a codex the hooks still
    /// go and the unused trust stays in config.toml. 0 when hooks.json is clean, else 5. Invalid JSON is left
    /// alone, and is a 5 only when it mentions `bellhop-hook`.
    static func uninstallAll() -> Int32 { removeOurs(forgetRemoved: true) }

    private static func removeOurs(forgetRemoved: Bool) -> Int32 {
        if Installer.existsUnreadable(hooksURL) {
            print("Could not read \(hooksURL.path); not touching it.")
            return 5
        }
        guard let existing = load() else {
            return forgetRemoved ? Installer.unparseableInUninstallAll(hooksURL, failure: 5) : unparseable()
        }
        let hooks = existing["hooks"] as? [String: Any] ?? [:]
        let stripped = Installer.strippingOurs(hooks, arguments: "codex", awaitArgument: awaitArgument)
        if NSDictionary(dictionary: stripped).isEqual(to: hooks) {
            print("No Bellhop hooks in \(hooksURL.path)")
            return 0
        }
        return writeRemoval(existing, stripped, forgetRemoved: forgetRemoved,
                            done: "Removed Bellhop hooks from \(hooksURL.path)",
                            removing: { Installer.isOurs($0, arguments: "codex", awaitArgument: awaitArgument) },
                            isRemoved: \.isOursToRemove)
    }

    /// Codex keys trust by position, so a user hook after a removed one gets a new key. Its trust, if any,
    /// moves there and the old key is deleted, and an untrusted hook stays untrusted. `forgetRemoved` also
    /// drops the removed hooks' trust. Codex is asked only when a user hook moves or `forgetRemoved` is
    /// set, and a failure names the moved hooks to review. 0, or 5 when hooks.json is not writable.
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

    /// Call after hooks.json changed, with `before` listed before the write. Moves and forgets trust in one
    /// `config/batchWrite`. Without `before` or codex, names the hooks that need a review.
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

    private static func reportReview(_ hooks: [(event: String, command: String)]) {
        guard !hooks.isEmpty else { return }
        print("Codex will ask you to review \(hooks.count) of your hooks again, because they moved:")
        for hook in hooks.prefix(5) {
            let text = hook.command.count > 60 ? String(hook.command.prefix(60)) + "…" : hook.command
            print("  \(hook.event): \(text)")
        }
        if hooks.count > 5 { print("  and \(hooks.count - 5) more") }
    }

    /// `approve-install codex`. `CodexRPC.trustOurs` trusts the fast-path hooks too. Exits as `codex-install`.
    static func approveInstall() -> Int32 {
        guard let existing = load() else { return unparseable() }
        var doc = existing
        doc["hooks"] = Installer.approvalHooks(
            existing["hooks"] as? [String: Any] ?? [:], argument: awaitArgument, timeout: DecisionWire.codex.hookTimeout, install: true)
        guard write(doc, over: existing) else { return 5 }
        print("Installed the approval hook for Codex → \(Installer.hookPath)")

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
        let stripped = Installer.approvalHooks(hooks, argument: awaitArgument, timeout: DecisionWire.codex.hookTimeout, install: false)
        if NSDictionary(dictionary: stripped).isEqual(to: hooks) {
            print("No approval hook in \(hooksURL.path)")
            return 0
        }
        return writeRemoval(existing, stripped, forgetRemoved: false,
                            done: "Removed the approval hook from \(hooksURL.path)",
                            removing: { Installer.isAwaitEntry($0, argument: awaitArgument) },
                            isRemoved: { Installer.isAwaitEntry(["command": $0.command], argument: awaitArgument) })
    }

    /// `evaluate`'s exit codes, with a line about the approval hook alone.
    static func approveReport(_ trust: Result<[CodexHook], TrustFailure>) -> Int32 {
        let (code, line): (Int32, String)
        switch trust {
        case .failure(let f):
            (code, line) = (4, "Codex approval hook installed; trust unknown (\(f.reason))")
        case .success(let hooks) where !hooks.contains(where: { $0.command == Installer.command(arguments: awaitArgument) })
            || !hooks.allSatisfy(\.isTrusted):
            (code, line) = (2, "Codex approval hook installed, untrusted; run bellhop-hook approve-install codex")
        case .success:
            if hasStaleHost() {
                (code, line) = (3, "Codex approval hook installed, trusted; restart Codex (VS Code or terminal sessions)")
            } else {
                (code, line) = (0, "Codex approval hook installed, trusted")
            }
        }
        print(line)
        return code
    }

    static func status() -> Int32 {
        guard let doc = load() else { return unparseable() }
        // A full set of 0.1.0's bare entries, with no current one, counts as installed: judged by its own trust
        // and marked outdated.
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

    /// `outdated` adds `, outdated` to the line, not to the exit code, to mark 0.1.0's entries.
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

    /// A same-user `codex` on our CODEX_HOME that started before hooks.json changed has not read it
    /// and needs a restart. The VS Code app-server and a `codex` in a terminal are both processes
    /// named codex, so one check covers both.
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

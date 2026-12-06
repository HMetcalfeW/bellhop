import Foundation

/// Adds or removes Bellhop's entries in ~/.claude/settings.json, leaving every
/// other setting and hook alone. A backup is written before any change.
enum Installer {
    static let events = [
        "SessionStart", "SessionEnd", "UserPromptSubmit",
        "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
        "Notification", "Stop", "StopFailure", "Interrupt",
        "SubagentStart", "SubagentStop",
    ]

    /// The user's home. `BELLHOP_HOME` overrides it (tests; `homeDirectoryForCurrentUser` ignores $HOME).
    static var home: URL {
        if let h = ProcessInfo.processInfo.environment["BELLHOP_HOME"], !h.isEmpty {
            return URL(fileURLWithPath: h, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static var settingsURL: URL {
        home.appendingPathComponent(".claude/settings.json")
    }

    static var hookPath: String {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return exe.resolvingSymlinksInPath().path
    }

    /// How long the agent waits for the phone-approval hook (3.7): the entry timeout, a little over
    /// the 300 s expiry.
    static let awaitTimeout = 320

    /// A hook entry Bellhop wrote: its command is exactly the one `command()` builds now, or is
    /// an older install's (see `isOurCommand`). A command that merely mentions the name is not.
    static func isOurs(_ hook: Any, arguments: String = "", awaitArgument: String? = nil) -> Bool {
        guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
        return isOurCommand(command, arguments: arguments, awaitArgument: awaitArgument)
    }

    /// Exactly `command(arguments:)` for this binary, or a single-quoted absolute path ending in
    /// `/bellhop-hook` followed by nothing or exactly ` codex`, which is how an install from another
    /// app path looks. With `awaitArgument`, the phone-approval entry (` await` or ` codex-await`)
    /// counts too. Anything else (a lookalike, a pipeline, a comment) is somebody else's.
    static func isOurCommand(_ command: String, arguments: String = "", awaitArgument: String? = nil) -> Bool {
        if command == Installer.command(arguments: arguments) { return true }
        if let awaitArgument, command == Installer.command(arguments: awaitArgument) { return true }
        guard let rest = suffixAfterOurPath(command) else { return false }
        return rest.isEmpty || rest == " codex" || rest == awaitArgument.map { " " + $0 }
    }

    /// What follows the single-quoted absolute path ending in `/bellhop-hook` at the start of
    /// `command`; nil when the command does not start with one.
    static func suffixAfterOurPath(_ command: String) -> String? {
        guard command.hasPrefix("'") else { return nil }
        var path = ""
        var rest = command.dropFirst()
        while let quote = rest.firstIndex(of: "'") {
            path += rest[rest.startIndex..<quote]
            rest = rest[rest.index(after: quote)...]
            guard rest.hasPrefix("\\''") else {
                return path.hasPrefix("/") && path.hasSuffix("/bellhop-hook") ? String(rest) : nil
            }
            path += "'"
            rest = rest.dropFirst(3)
        }
        return nil
    }

    /// The phone-approval entry: this binary's `await` command or another install's, by the same
    /// strict rule as `isOurCommand`. `argument` is `await` (Claude) or `codex-await` (Codex).
    static func isAwaitEntry(_ hook: Any, argument: String) -> Bool {
        guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
        return command == Installer.command(arguments: argument) || suffixAfterOurPath(command) == " " + argument
    }

    /// `url` with any symlinks followed, including a dangling one, so a write lands on the file the
    /// link points at and leaves the link in place.
    static func resolvedTarget(_ url: URL) -> URL {
        let fm = FileManager.default
        var current = url
        for _ in 0..<32 {
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: current.path) else { break }
            current = dest.hasPrefix("/")
                ? URL(fileURLWithPath: dest)
                : current.deletingLastPathComponent().appendingPathComponent(dest)
        }
        return current.standardizedFileURL
    }

    static func load() -> [String: Any]? {
        guard let data = try? Data(contentsOf: settingsURL) else { return [:] }
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func status() -> Int32 {
        guard let settings = load() else {
            print("Could not parse \(settingsURL.path)")
            return 1
        }
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        let installed = installedEvents(in: hooks, among: events, exact: true)
        print("Bellhop hooks: \(installed.count)/\(events.count) events installed")
        return installed.count == events.count ? 0 : 1
    }

    // MARK: Shared with CodexInstaller

    /// The hook command: the single-quoted absolute path, then any arguments.
    static func command(arguments: String = "") -> String {
        let quoted = "'" + hookPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return arguments.isEmpty ? quoted : quoted + " " + arguments
    }

    /// `hooks` without any Bellhop entries; every other hook and group is kept as it was.
    static func strippingOurs(_ hooks: [String: Any], arguments: String = "", awaitArgument: String? = nil) -> [String: Any] {
        strippingHooks(hooks) { isOurs($0, arguments: arguments, awaitArgument: awaitArgument) }
    }

    /// `hooks` without the hooks `match` selects; a group left empty goes too, every other group
    /// is kept as it was.
    static func strippingHooks(_ hooks: [String: Any], where match: (Any) -> Bool) -> [String: Any] {
        var hooks = hooks
        for (name, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            var kept: [Any] = []
            for group in groups {
                guard var g = group as? [String: Any], let list = g["hooks"] as? [Any] else {
                    kept.append(group)
                    continue
                }
                let rest = list.filter { !match($0) }
                if rest.isEmpty { continue }
                g["hooks"] = rest
                kept.append(g)
            }
            hooks[name] = kept.isEmpty ? nil : kept
        }
        return hooks
    }

    /// Appends one Bellhop group per event, after whatever groups the event already has.
    static func appendingOurs(
        to hooks: [String: Any], events: [(name: String, timeout: Int)], command: String
    ) -> [String: Any] {
        var hooks = hooks
        for event in events {
            var groups = hooks[event.name] as? [Any] ?? []
            groups.append(["hooks": [["type": "command", "command": command, "timeout": event.timeout]]])
            hooks[event.name] = groups
        }
        return hooks
    }

    /// The events in `names` that have a Bellhop hook. With `exact`, only a hook whose command is
    /// the one this binary would install counts, so an entry left by another app path is not
    /// reported as installed (install and uninstall still treat it as ours and replace it).
    static func installedEvents(in hooks: [String: Any], among names: [String], arguments: String = "",
                                exact: Bool = false) -> [String] {
        let current = command(arguments: arguments)
        func counts(_ hook: Any) -> Bool {
            guard exact else { return isOurs(hook, arguments: arguments) }
            return (hook as? [String: Any])?["command"] as? String == current
        }
        return names.filter { name in
            (hooks[name] as? [Any] ?? []).contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains(where: counts)
            }
        }
    }

    /// Copies `url` (the file a symlink points at, not the link) to `<name>.bellhop-backup-<stamp>`
    /// beside it, never overwriting an earlier backup.
    @discardableResult
    static func backUp(_ url: URL) -> Bool {
        let fm = FileManager.default
        let url = resolvedTarget(url)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let base = url.lastPathComponent + ".bellhop-backup-" + stamp
        var backup = url.deletingLastPathComponent().appendingPathComponent(base)
        var n = 1
        while fm.fileExists(atPath: backup.path) {
            n += 1
            backup = url.deletingLastPathComponent().appendingPathComponent("\(base)-\(n)")
        }
        return (try? fm.copyItem(at: url, to: backup)) != nil
    }

    static func run(install: Bool) -> Int32 {
        guard var settings = load() else {
            print("Could not parse \(settingsURL.path); not touching it.")
            return 1
        }
        let fm = FileManager.default
        let target = resolvedTarget(settingsURL)
        if fm.fileExists(atPath: target.path) {
            backUp(target)
        } else {
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        // Take out any earlier Bellhop entries, keeping everything else.
        var hooks = strippingOurs(settings["hooks"] as? [String: Any] ?? [:], awaitArgument: install ? nil : "await")

        if install {
            hooks = appendingOurs(to: hooks, events: events.map { ($0, 5) }, command: command())
        }

        settings["hooks"] = hooks.isEmpty ? nil : hooks

        do {
            try writeSettings(settings, to: target)
        } catch {
            print("Could not write \(settingsURL.path): \(error)")
            return 1
        }
        print(install
            ? "Installed Bellhop hooks for \(events.count) events → \(hookPath)\nNew Claude Code sessions will check in; restart running ones."
            : "Removed Bellhop hooks from \(settingsURL.path)")
        return 0
    }

    static func writeSettings(_ settings: [String: Any], to target: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: target, options: .atomic)
    }

    // MARK: Phone approval (the `await` entry)

    /// True when `hooks` holds exactly one `argument` entry, on PermissionRequest, with this
    /// binary's exact command and `timeout`: nothing to change.
    static func awaitUpToDate(_ hooks: [String: Any], argument: String, timeout: Int) -> Bool {
        var found: [(event: String, hook: [String: Any])] = []
        for (name, value) in hooks {
            for group in value as? [Any] ?? [] {
                for hook in (group as? [String: Any])?["hooks"] as? [Any] ?? [] where isAwaitEntry(hook, argument: argument) {
                    found.append((name, hook as? [String: Any] ?? [:]))
                }
            }
        }
        guard found.count == 1, let entry = found.first else { return false }
        return entry.event == "PermissionRequest" && entry.hook["command"] as? String == command(arguments: argument)
            && entry.hook["timeout"] as? Int == timeout
    }

    /// `hooks` with the one `argument` entry added (install) or removed. Nothing else changes: the
    /// fast-path entries and the user's hooks stay as they were. When the entry is already right,
    /// `hooks` comes back untouched, so a repeat run changes no bytes.
    static func approvalHooks(_ hooks: [String: Any], argument: String, timeout: Int, install: Bool) -> [String: Any] {
        if install && awaitUpToDate(hooks, argument: argument, timeout: timeout) { return hooks }
        let stripped = strippingHooks(hooks) { isAwaitEntry($0, argument: argument) }
        guard install else { return stripped }
        return appendingOurs(to: stripped, events: [("PermissionRequest", timeout)], command: command(arguments: argument))
    }

    /// `hooks` with every group made only of `argument` entries moved after the event's other
    /// groups, so an install of the fast path that re-appends its own group leaves the entry's
    /// position (which Codex's trust may be keyed on) where it was.
    static func movingAwaitLast(_ hooks: [String: Any], argument: String) -> [String: Any] {
        var hooks = hooks
        for (name, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            func onlyAwait(_ group: Any) -> Bool {
                guard let list = (group as? [String: Any])?["hooks"] as? [Any], !list.isEmpty else { return false }
                return list.allSatisfy { isAwaitEntry($0, argument: argument) }
            }
            hooks[name] = groups.filter { !onlyAwait($0) } + groups.filter(onlyAwait)
        }
        return hooks
    }

    /// `bellhop-hook approve-install|approve-uninstall claude|codex`.
    static func approve(install: Bool, agent: String) -> Int32 {
        switch agent {
        case "claude": return approveClaude(install: install)
        case "codex": return install ? CodexInstaller.approveInstall() : CodexInstaller.approveUninstall()
        default:
            print("usage: bellhop-hook \(install ? "approve-install" : "approve-uninstall") claude|codex")
            return 1
        }
    }

    private static func approveClaude(install: Bool) -> Int32 {
        guard var settings = load() else {
            print("Could not parse \(settingsURL.path); not touching it.")
            return 1
        }
        let existing = settings["hooks"] as? [String: Any] ?? [:]
        let wanted = approvalHooks(existing, argument: "await", timeout: awaitTimeout, install: install)
        if NSDictionary(dictionary: wanted).isEqual(to: existing) {
            print(install ? "Phone approval hook already installed in \(settingsURL.path)"
                          : "No phone approval hook in \(settingsURL.path)")
            return 0
        }
        let fm = FileManager.default
        let target = resolvedTarget(settingsURL)
        if fm.fileExists(atPath: target.path) {
            guard backUp(target) else {
                print("Could not back up \(target.path); not touching it.")
                return 1
            }
        } else {
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        settings["hooks"] = wanted.isEmpty ? nil : wanted
        do {
            try writeSettings(settings, to: target)
        } catch {
            print("Could not write \(settingsURL.path): \(error)")
            return 1
        }
        print(install ? "Installed the phone approval hook → \(hookPath)" : "Removed the phone approval hook from \(settingsURL.path)")
        return 0
    }
}

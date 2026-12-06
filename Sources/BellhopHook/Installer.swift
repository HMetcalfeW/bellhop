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

    /// A hook entry Bellhop wrote: its command is exactly the one `command()` builds now, or is
    /// an older install's (see `isOurCommand`). A command that merely mentions the name is not.
    static func isOurs(_ hook: Any, arguments: String = "") -> Bool {
        guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
        return isOurCommand(command, arguments: arguments)
    }

    /// Exactly `command(arguments:)` for this binary, or a single-quoted absolute path ending in
    /// `/bellhop-hook` followed by nothing or exactly ` codex`, which is how an install from another
    /// app path looks. Anything else (a lookalike, a pipeline, a comment) is somebody else's.
    static func isOurCommand(_ command: String, arguments: String = "") -> Bool {
        if command == Installer.command(arguments: arguments) { return true }
        guard command.hasPrefix("'") else { return false }
        var path = ""
        var rest = command.dropFirst()
        while let quote = rest.firstIndex(of: "'") {
            path += rest[rest.startIndex..<quote]
            rest = rest[rest.index(after: quote)...]
            guard rest.hasPrefix("\\''") else {
                return path.hasPrefix("/") && path.hasSuffix("/bellhop-hook") && (rest.isEmpty || rest == " codex")
            }
            path += "'"
            rest = rest.dropFirst(3)
        }
        return false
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
    static func strippingOurs(_ hooks: [String: Any], arguments: String = "") -> [String: Any] {
        var hooks = hooks
        for (name, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            var kept: [Any] = []
            for group in groups {
                guard var g = group as? [String: Any], let list = g["hooks"] as? [Any] else {
                    kept.append(group)
                    continue
                }
                let rest = list.filter { !isOurs($0, arguments: arguments) }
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
        var hooks = strippingOurs(settings["hooks"] as? [String: Any] ?? [:])

        if install {
            hooks = appendingOurs(to: hooks, events: events.map { ($0, 5) }, command: command())
        }

        settings["hooks"] = hooks.isEmpty ? nil : hooks

        do {
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes])
            try data.write(to: target, options: .atomic)
        } catch {
            print("Could not write \(settingsURL.path): \(error)")
            return 1
        }
        print(install
            ? "Installed Bellhop hooks for \(events.count) events → \(hookPath)\nNew Claude Code sessions will check in; restart running ones."
            : "Removed Bellhop hooks from \(settingsURL.path)")
        return 0
    }
}

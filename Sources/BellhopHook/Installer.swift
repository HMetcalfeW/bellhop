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

    static func isOurs(_ hook: Any) -> Bool {
        ((hook as? [String: Any])?["command"] as? String)?.contains("bellhop-hook") == true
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
        let installed = installedEvents(in: hooks, among: events)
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
    static func strippingOurs(_ hooks: [String: Any]) -> [String: Any] {
        var hooks = hooks
        for (name, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            var kept: [Any] = []
            for group in groups {
                guard var g = group as? [String: Any], let list = g["hooks"] as? [Any] else {
                    kept.append(group)
                    continue
                }
                let rest = list.filter { !isOurs($0) }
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

    /// The events in `names` that have a Bellhop hook.
    static func installedEvents(in hooks: [String: Any], among names: [String]) -> [String] {
        names.filter { name in
            (hooks[name] as? [Any] ?? []).contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains(where: isOurs)
            }
        }
    }

    /// Copies `url` to `<name>.bellhop-backup-<stamp>` beside it, never overwriting an earlier backup.
    @discardableResult
    static func backUp(_ url: URL) -> Bool {
        let fm = FileManager.default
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
        if fm.fileExists(atPath: settingsURL.path) {
            backUp(settingsURL)
        } else {
            try? fm.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        // Take out any earlier Bellhop entries, keeping everything else.
        var hooks = strippingOurs(settings["hooks"] as? [String: Any] ?? [:])

        if install {
            hooks = appendingOurs(to: hooks, events: events.map { ($0, 5) }, command: command())
        }

        settings["hooks"] = hooks.isEmpty ? nil : hooks

        do {
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes])
            try data.write(to: settingsURL, options: .atomic)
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

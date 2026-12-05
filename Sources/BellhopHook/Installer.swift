import Foundation

/// Adds or removes Bellhop's entries in ~/.claude/settings.json, leaving every
/// other setting and hook alone. A backup is written before any change.
enum Installer {
    static let events = [
        "SessionStart", "SessionEnd", "UserPromptSubmit",
        "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
        "Notification", "Stop", "StopFailure", "Interrupt",
    ]

    static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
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
        let installed = events.filter { name in
            (hooks[name] as? [Any] ?? []).contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains(where: isOurs)
            }
        }
        print("Bellhop hooks: \(installed.count)/\(events.count) events installed")
        return installed.count == events.count ? 0 : 1
    }

    static func run(install: Bool) -> Int32 {
        guard var settings = load() else {
            print("Could not parse \(settingsURL.path); not touching it.")
            return 1
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: settingsURL.path) {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let backup = settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.bellhop-backup-\(stamp)")
            try? fm.copyItem(at: settingsURL, to: backup)
        } else {
            try? fm.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        var hooks = settings["hooks"] as? [String: Any] ?? [:]

        // Take out any earlier Bellhop entries, keeping everything else.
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

        if install {
            let command = "'" + hookPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
            for name in events {
                var groups = hooks[name] as? [Any] ?? []
                groups.append(["hooks": [["type": "command", "command": command, "timeout": 5]]])
                hooks[name] = groups
            }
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

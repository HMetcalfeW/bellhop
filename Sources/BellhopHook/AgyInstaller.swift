import BellhopSupport
import Foundation

/// Adds or removes Bellhop's named hook, `"bellhop"`, in `~/.gemini/config/hooks.json`, the file
/// Antigravity CLI reads for the user. Every other hook and key stays as it was, and a backup is
/// written before any change. A project's `.agents/hooks.json` is never touched.
///
/// Status codes: 0 installed as this binary writes it, 1 not installed (no such name, or the name is
/// somebody else's), 2 Bellhop's but different (needs repair), 5 hooks.json is not valid JSON (a file that cannot be read counts as absent).
enum AgyInstaller {
    static let hookName = "bellhop"

    /// `PreToolUse` is left out on purpose: Antigravity reads its reply as a decision that defaults to
    /// allow, so a hook registered there could skip the agent's own approval prompt. `PostInvocation`
    /// is left out because it fires on every model call and Bellhop would drop it.
    static var canonical: [String: Any] {
        let handler: [String: Any] = ["type": "command", "command": Installer.command(arguments: "agy"), "timeout": 5]
        return [
            "SessionStart": [handler],
            "PreInvocation": [handler],
            "Stop": [handler],
            "PostToolUse": [["matcher": "*", "hooks": [handler]]],
        ]
    }

    static var hooksURL: URL { Installer.home.appendingPathComponent(".gemini/config/hooks.json") }

    /// nil when the file exists but is not a JSON object; an absent or empty file is `[:]`.
    static func load() -> [String: Any]? { ConfigFile.loadObject(at: hooksURL) }

    // MARK: Ownership

    /// A named hook is Bellhop's when it has at least one handler and every handler runs this
    /// program (this app path or another's, by the same strict rule as every installer). Handlers
    /// sit directly in an event's list (`SessionStart`) or inside a group (`PostToolUse`); anything
    /// else under the name counts as a handler that is not ours.
    static func isOurs(_ entry: Any?) -> Bool {
        guard let entry = entry as? [String: Any] else { return false }
        var handlers: [Any] = []
        for (key, value) in entry where key != "enabled" {
            guard let list = value as? [Any] else {
                handlers.append(value)
                continue
            }
            for item in list {
                if let group = item as? [String: Any], let inner = group["hooks"] as? [Any] {
                    handlers.append(contentsOf: inner)
                } else {
                    handlers.append(item)
                }
            }
        }
        return !handlers.isEmpty && handlers.allSatisfy { Installer.isOurs($0, arguments: "agy") }
    }

    // MARK: Commands

    static func install() -> Int32 {
        guard let existing = load() else { return unparseable() }
        if let taken = existing[hookName], !isOurs(taken) {
            print("A hook named \"\(hookName)\" is already in \(hooksURL.path) and is not Bellhop's; not touching it.")
            return 5
        }
        var doc = existing
        doc[hookName] = canonical
        guard write(doc, over: existing) else { return 5 }
        print("Installed Bellhop's Antigravity hook → \(Installer.hookPath)\nNew agy sessions will check in; restart running ones.")
        return 0
    }

    static func uninstall() -> Int32 {
        guard let existing = load() else { return unparseable() }
        guard let entry = existing[hookName], isOurs(entry) else {
            print("No Bellhop hooks in \(hooksURL.path)")
            return 0
        }
        var doc = existing
        doc[hookName] = nil
        guard write(doc, over: existing) else { return 5 }
        print("Removed Bellhop hooks from \(hooksURL.path)")
        return 0
    }

    static func status() -> Int32 {
        guard let doc = load() else { return unparseable() }
        guard let entry = doc[hookName], isOurs(entry) else {
            print("Antigravity hook: not installed")
            return 1
        }
        guard NSDictionary(dictionary: entry as? [String: Any] ?? [:]).isEqual(to: canonical) else {
            print("Antigravity hook: installed but different; run bellhop-hook agy-install")
            return 2
        }
        print("Antigravity hook: installed")
        return 0
    }

    private static func unparseable() -> Int32 {
        print("Could not parse \(hooksURL.path); not touching it.")
        return 5
    }

    /// Writes `doc` unless it already equals what is on disk; backs the old file up first.
    /// Returns false (after printing why) when the write could not be done.
    private static func write(_ doc: [String: Any], over existing: [String: Any]) -> Bool {
        if NSDictionary(dictionary: doc).isEqual(to: existing) { return true }
        guard let failure = ConfigFile.writeObject(
            doc, to: hooksURL, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys], backup: .required)
        else { return true }
        print(failure.message(for: hooksURL))
        return false
    }
}

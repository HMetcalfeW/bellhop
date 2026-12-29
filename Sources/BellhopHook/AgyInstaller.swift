import BellhopSupport
import Foundation

/// Adds or removes the `"bellhop"` hook in `~/.gemini/config/hooks.json`. Other hooks and keys stay, a
/// backup comes first, and a project's `.agents/hooks.json` is never touched.
///
/// Status: 0 installed as this binary writes it, 1 not installed (no such name, or someone else's),
/// 2 ours but different, 5 could not read, parse or change (an unreadable or unparseable file is left
/// alone), 6 (`agy-install` only) the name is someone else's, which no repair can change.
enum AgyInstaller {
    static let hookName = "bellhop"

    /// No `PreToolUse`: Antigravity reads its reply as a decision that defaults to allow, which
    /// could skip its approval prompt. No `PostInvocation`: it fires on every model call and
    /// Bellhop would drop it.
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

    /// nil when the file cannot be read or is not a JSON object; an absent or empty file is `[:]`.
    static func load() -> [String: Any]? { ConfigFile.loadObject(at: hooksURL) }

    private struct Stop: Error { let status: Int32 }

    /// An unreadable or unparseable file stops with 5. `lenient` (`uninstall-all`) instead ends with 0 for an
    /// unparseable file that never mentions the hook binary.
    private static func loadDocument(lenient: Bool = false) -> Result<[String: Any], Stop> {
        if Installer.existsUnreadable(hooksURL) {
            print("Could not read \(hooksURL.path); not touching it.")
            return .failure(Stop(status: 5))
        }
        if let doc = load() { return .success(doc) }
        guard lenient else {
            print("Could not parse \(hooksURL.path); not touching it.")
            return .failure(Stop(status: 5))
        }
        return .failure(Stop(status: Installer.unparseableInUninstallAll(hooksURL, failure: 5)))
    }

    // MARK: Ownership

    /// Ours when it has a handler and every one passes `Installer.isOurs`. Handlers sit in an event's
    /// list or in a group. Apart from `enabled`, anything else under the name counts as somebody else's.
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
        let existing: [String: Any]
        switch loadDocument() {
        case .failure(let stop): return stop.status
        case .success(let doc): existing = doc
        }
        if let taken = existing[hookName], !isOurs(taken) {
            print("A hook named \"\(hookName)\" is already in \(hooksURL.path) and is not Bellhop's; not touching it.")
            return 6
        }
        var doc = existing
        doc[hookName] = canonical
        guard write(doc, over: existing) else { return 5 }
        print("Installed Bellhop's Antigravity hook → \(Installer.hookPath)\nNew agy sessions will check in; restart running ones.")
        return 0
    }

    /// `lenient` is `uninstall-all`'s rule for a file that is not valid JSON (see `loadDocument`).
    static func uninstall(lenient: Bool = false) -> Int32 {
        let existing: [String: Any]
        switch loadDocument(lenient: lenient) {
        case .failure(let stop): return stop.status
        case .success(let doc): existing = doc
        }
        guard let entry = existing[hookName], isOurs(entry) else {
            print("No Bellhop hooks in \(hooksURL.path)")
            return 0
        }
        var doc = existing
        doc[hookName] = nil
        if doc.isEmpty, !isSymbolicLink(hooksURL) { return removeEmptyFile() }
        guard write(doc, over: existing) else { return 5 }
        print("Removed Bellhop hooks from \(hooksURL.path)")
        return 0
    }

    static func status() -> Int32 {
        let doc: [String: Any]
        switch loadDocument() {
        case .failure(let stop): return stop.status
        case .success(let loaded): doc = loaded
        }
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

    /// Removes a file that held only our entry, with no backup since it would hold nothing else. Never
    /// a symlink, because that would delete the user's link: the caller writes `{}` through it instead.
    private static func removeEmptyFile() -> Int32 {
        do {
            try FileManager.default.removeItem(at: hooksURL)
        } catch {
            print("Could not remove \(hooksURL.path): \(error)")
            return 5
        }
        print("Removed Bellhop hooks from \(hooksURL.path); nothing else was in it, so the file is gone")
        return 0
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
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
}

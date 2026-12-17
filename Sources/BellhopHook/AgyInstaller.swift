import BellhopSupport
import Foundation

/// Adds or removes Bellhop's named hook, `"bellhop"`, in `~/.gemini/config/hooks.json`, the file
/// Antigravity CLI reads for the user. Every other hook and key stays as it was, and a backup is
/// written before any change. A project's `.agents/hooks.json` is never touched.
///
/// Status codes: 0 installed as this binary writes it, 1 not installed (no such name, or the name is
/// somebody else's), 2 Bellhop's but different (needs repair), 5 hooks.json is not valid JSON or
/// exists but cannot be read (nothing is touched), 6 (`agy-install` only) the name `"bellhop"` is
/// somebody else's, which no repair can change.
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

    /// nil when the file exists but is not a JSON object; an absent or empty file is `[:]`. A file
    /// that exists but cannot be read also comes back as `[:]` here; the commands check for that
    /// first (`loadDocument`), because acting on it would treat a hook that is there as absent.
    static func load() -> [String: Any]? { ConfigFile.loadObject(at: hooksURL) }

    /// Why a command stopped before reading a document, and the exit status it ends with.
    private struct Stop: Error { let status: Int32 }

    /// The document in hooks.json for a command to work on. An unparseable or unreadable file stops
    /// the command (5), printing why. With `lenient` (`uninstall-all`), an unparseable file that never
    /// mentions the hook binary is left alone and the command ends with 0.
    private static func loadDocument(lenient: Bool = false) -> Result<[String: Any], Stop> {
        if FileManager.default.fileExists(atPath: hooksURL.path), (try? Data(contentsOf: hooksURL)) == nil {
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

    /// A file that held only Bellhop's entry goes entirely: an empty `{}` left behind, with a backup of
    /// a file that held nothing of the user's, is clutter. No backup is made first, because the
    /// copy would hold only Bellhop's own entry. A symlink is never removed (that would delete
    /// the link, or the file it points at); the caller writes an empty object through it instead.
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

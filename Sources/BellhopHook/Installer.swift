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

    /// Exactly `command(arguments:)` for this binary (or the bare form 0.1.0 wrote), or a
    /// single-quoted absolute path ending in `/bellhop-hook`, bare or in the guarded form, followed
    /// by nothing or exactly ` codex`, which is how an install from another app path looks. With
    /// `awaitArgument`, the phone-approval entry (` await` or ` codex-await`) counts too. Anything
    /// else (a lookalike, a pipeline, a comment) is somebody else's.
    static func isOurCommand(_ command: String, arguments: String = "", awaitArgument: String? = nil) -> Bool {
        if isThisBinary(command, arguments: arguments) { return true }
        if let awaitArgument, isThisBinary(command, arguments: awaitArgument) { return true }
        guard let rest = suffixAfterOurPath(command) else { return false }
        return rest.isEmpty || rest == " codex" || rest == awaitArgument.map { " " + $0 }
    }

    /// `command` is what this binary writes for `arguments`, in the guarded form or the bare one.
    private static func isThisBinary(_ command: String, arguments: String) -> Bool {
        command == Installer.command(arguments: arguments) || command == bareCommand(arguments: arguments)
    }

    /// The text before the program in the guarded form, and between its two copies of the path.
    private static let guardOpen = "[ ! -x "
    private static let guardMiddle = " ] || exec "

    /// What follows the single-quoted absolute path ending in `/bellhop-hook` that `command` runs,
    /// in the guarded form or the bare one; nil when it does not start with one.
    static func suffixAfterOurPath(_ command: String) -> String? {
        guard command.hasPrefix(guardOpen) else {
            guard let (path, rest) = parseQuoted(command[...]), isOurBinary(path) else { return nil }
            return String(rest)
        }
        guard let (path, afterGuard) = parseQuoted(command.dropFirst(guardOpen.count)), isOurBinary(path),
              afterGuard.hasPrefix(guardMiddle),
              let (again, rest) = parseQuoted(afterGuard.dropFirst(guardMiddle.count)), again == path
        else { return nil }
        return String(rest)
    }

    private static func isOurBinary(_ path: String) -> Bool { path.hasPrefix("/") && path.hasSuffix("/bellhop-hook") }

    /// The path inside the single quotes at the start of `text` (with `'\''` standing for one
    /// quote), and what follows the closing quote.
    private static func parseQuoted(_ text: Substring) -> (path: String, rest: Substring)? {
        guard text.hasPrefix("'") else { return nil }
        var path = ""
        var rest = text.dropFirst()
        while let quote = rest.firstIndex(of: "'") {
            path += rest[rest.startIndex..<quote]
            rest = rest[rest.index(after: quote)...]
            guard rest.hasPrefix("\\''") else { return (path, rest) }
            path += "'"
            rest = rest.dropFirst(3)
        }
        return nil
    }

    /// The phone-approval entry: this binary's `await` command or another install's, by the same
    /// strict rule as `isOurCommand`. `argument` is `await` (Claude) or `codex-await` (Codex).
    static func isAwaitEntry(_ hook: Any, argument: String) -> Bool {
        guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
        return isThisBinary(command, arguments: argument) || suffixAfterOurPath(command) == " " + argument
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
        // 0.1.0's bare entries, every event of them, still work while this program is there: they
        // count as installed, with a second line saying they are outdated. Anything less than all of
        // them, or a mix with current entries, is reported by what is current, as before.
        let outdated = isOutdated(hooks, among: events)
        let installed = outdated ? events : installedEvents(in: hooks, among: events, exact: true)
        print("Bellhop hooks: \(installed.count)/\(events.count) events installed")
        if outdated { print(outdatedLine) }
        return installed.count == events.count ? 0 : 1
    }

    /// The line `status` and `codex-status` add when every entry is in the bare form 0.1.0 wrote.
    /// `bellhop-hook install` (`codex-install`) replaces them with the guarded form.
    static let outdatedLine = "Bellhop hooks: outdated (the entries still work; bellhop-hook install updates them)"

    /// Every event in `names` has a bare entry of this program and none has a current one.
    static func isOutdated(_ hooks: [String: Any], among names: [String], arguments: String = "") -> Bool {
        installedEvents(in: hooks, among: names, arguments: arguments, exact: true).isEmpty
            && installedEvents(in: hooks, among: names, arguments: arguments, exact: true, bare: true).count == names.count
    }

    // MARK: Shared with CodexInstaller

    /// The hook command. If the program is gone (the app was uninstalled), the guard makes it do
    /// nothing, exit 0 with no output, so a removed Bellhop cannot break the agent's hooks or status
    /// line. Otherwise `exec` makes it the program itself, so stdin, stdout and the exit status are
    /// the program's own.
    static func command(arguments: String = "") -> String {
        let quoted = quotedHookPath
        let run = arguments.isEmpty ? quoted : quoted + " " + arguments
        return guardOpen + quoted + guardMiddle + run
    }

    /// The command 0.1.0 wrote: the single-quoted absolute path, then any arguments. Still
    /// recognised as Bellhop's so an upgrade replaces it.
    static func bareCommand(arguments: String = "") -> String {
        arguments.isEmpty ? quotedHookPath : quotedHookPath + " " + arguments
    }

    private static var quotedHookPath: String {
        "'" + hookPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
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

    /// `hooks` with `command` set as the entry `matching` selects, for each of `events`: an entry
    /// that is already there is rewritten where it stands (same group, same place in it), so nothing
    /// after it moves. Codex keys its trust by position, and a moved hook of the user's would be
    /// untrusted. Only an event with no entry gets a new group, appended after the others. A second
    /// entry in the same event is dropped, and an entry in an event not in `events` is removed.
    /// `appended` names the events that got a new group.
    static func settingEntries(
        in hooks: [String: Any], events: [(name: String, timeout: Int)], command: String,
        matching: (Any) -> Bool
    ) -> (hooks: [String: Any], appended: [String]) {
        let names = Set(events.map(\.name))
        var result = strippingHooks(hooks.filter { !names.contains($0.key) }, where: matching)
        var appended: [String] = []
        for event in events {
            var found = false
            var groups: [Any] = []
            for group in hooks[event.name] as? [Any] ?? [] {
                guard var g = group as? [String: Any], let list = g["hooks"] as? [Any] else {
                    groups.append(group)
                    continue
                }
                var kept: [Any] = []
                for hook in list {
                    guard matching(hook) else {
                        kept.append(hook)
                        continue
                    }
                    if found { continue }
                    found = true
                    var entry = hook as? [String: Any] ?? [:]
                    entry["type"] = "command"
                    entry["command"] = command
                    entry["timeout"] = event.timeout
                    kept.append(entry)
                }
                if kept.isEmpty { continue }
                g["hooks"] = kept
                groups.append(g)
            }
            if !found {
                groups.append(["hooks": [["type": "command", "command": command, "timeout": event.timeout]]])
                appended.append(event.name)
            }
            result[event.name] = groups
        }
        return (result, appended)
    }

    /// Bellhop's fast-path entry for each of `events`, set in place (see `settingEntries`).
    static func settingOurs(
        in hooks: [String: Any], events: [(name: String, timeout: Int)], command: String, arguments: String = ""
    ) -> (hooks: [String: Any], appended: [String]) {
        settingEntries(in: hooks, events: events, command: command) { isOurs($0, arguments: arguments) }
    }

    /// The hooks of the user's, those `removing` does not select (on either side: an install rewrites
    /// Bellhop's entries instead of removing them), that change place when `after` replaces `before`: a group or hook that sat after a removed one moves up, and Codex, which
    /// keys its trust by position, sees a new hook. Matched event by event in file order.
    static func movedHooks(
        from before: [String: Any], to after: [String: Any], removing: (Any) -> Bool
    ) -> [(event: String, command: String)] {
        func positions(_ groups: [Any], keeping: (Any) -> Bool) -> [(group: Int, hook: Int, command: String)] {
            var found: [(Int, Int, String)] = []
            for (g, group) in groups.enumerated() {
                for (h, hook) in ((group as? [String: Any])?["hooks"] as? [Any] ?? []).enumerated() where keeping(hook) {
                    found.append((g, h, (hook as? [String: Any])?["command"] as? String ?? ""))
                }
            }
            return found
        }
        var moved: [(event: String, command: String)] = []
        for (event, value) in before.sorted(by: { $0.key < $1.key }) {
            let old = positions(value as? [Any] ?? []) { !removing($0) }
            let new = positions(after[event] as? [Any] ?? []) { !removing($0) }
            for (a, b) in zip(old, new) where a.group != b.group || a.hook != b.hook {
                moved.append((event, a.command))
            }
        }
        return moved
    }

    /// The events in `names` that have a Bellhop hook. With `exact`, only a hook whose command is
    /// the one this binary would install counts, so an entry left by another app path is not
    /// reported as installed (install and uninstall still treat it as ours and replace it). With
    /// `bare` as well, only the bare form of this binary's command counts.
    static func installedEvents(in hooks: [String: Any], among names: [String], arguments: String = "",
                                exact: Bool = false, bare: Bool = false) -> [String] {
        let current = bare ? bareCommand(arguments: arguments) : command(arguments: arguments)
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
        guard (try? fm.copyItem(at: url, to: backup)) != nil else { return false }
        pruneBackups(of: url, keeping: backup)
        return true
    }

    /// How many `<name>.bellhop-backup-*` files of one config file are kept.
    static let backupsKept = 3

    /// Deletes all but the newest `backupsKept` of Bellhop's own backups of `url`, never `keeping`
    /// (the one just made). Only regular files named exactly `<name>.bellhop-backup-<stamp>` or
    /// `<stamp>-<n>`, as `backUp` writes them, are touched: a file that merely looks similar, a
    /// symlink, a directory or another file's backup stays.
    private static func pruneBackups(of url: URL, keeping: URL) {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".bellhop-backup-"
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path),
              let pattern = try? NSRegularExpression(pattern: "^(\\d{4}-\\d{2}-\\d{2}T\\d{6}Z)(?:-([2-9]|[1-9]\\d+))?\\z") else { return }
        var backups: [(name: String, stamp: String, n: Int)] = []
        for name in names where name.hasPrefix(prefix) {
            let rest = String(name.dropFirst(prefix.count))
            let whole = NSRange(rest.startIndex..., in: rest)
            guard let match = pattern.firstMatch(in: rest, range: whole),
                  let stamp = Range(match.range(at: 1), in: rest).map({ String(rest[$0]) }),
                  (try? fm.attributesOfItem(atPath: directory.appendingPathComponent(name).path))?[.type] as? FileAttributeType == .typeRegular
            else { continue }
            let n = Range(match.range(at: 2), in: rest).flatMap { Int(rest[$0]) } ?? 1
            backups.append((name, stamp, n))
        }
        let newestFirst = backups.sorted { ($0.stamp, $0.n) > ($1.stamp, $1.n) }
        var kept = Set([keeping.lastPathComponent])
        for backup in newestFirst where kept.count < backupsKept { kept.insert(backup.name) }
        for backup in newestFirst where !kept.contains(backup.name) {
            try? fm.removeItem(at: directory.appendingPathComponent(backup.name))
        }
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

        // Uninstall takes out Bellhop's entries, keeping everything else; install rewrites them in place.
        var hooks = install ? settings["hooks"] as? [String: Any] ?? [:]
            : strippingOurs(settings["hooks"] as? [String: Any] ?? [:], awaitArgument: "await")

        if install {
            hooks = settingOurs(in: hooks, events: events.map { ($0, 5) }, command: command()).hooks
            hooks = refreshingApproval(hooks, argument: "await", timeout: awaitTimeout)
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

    /// `bellhop-hook uninstall-all`: everything Bellhop wrote outside its own folder, for the Homebrew
    /// cask to run before the program goes. Claude's hooks (the phone-approval entry too), Bellhop's
    /// usage status line when it is Bellhop's, and Codex's hooks with their trust. The user's own
    /// hooks, status line and settings stay. 0 when nothing went wrong, 1 when a file could not be
    /// read or written (what was done is still done); every step prints one line.
    static func uninstallAll() -> Int32 {
        let steps = [removeClaudeHooks(), removeStatusLine(), CodexInstaller.uninstallAll()]
        return steps.contains { $0 != 0 } ? 1 : 0
    }

    private static func removeClaudeHooks() -> Int32 {
        guard var settings = load() else {
            print("Could not parse \(settingsURL.path); not touching it.")
            return 1
        }
        let existing = settings["hooks"] as? [String: Any] ?? [:]
        let stripped = strippingOurs(existing, awaitArgument: "await")
        if NSDictionary(dictionary: stripped).isEqual(to: existing) {
            print("No Bellhop hooks in \(settingsURL.path)")
            return 0
        }
        let target = resolvedTarget(settingsURL)
        guard backUp(target) else {
            print("Could not back up \(target.path); not touching it.")
            return 1
        }
        settings["hooks"] = stripped.isEmpty ? nil : stripped
        do {
            try writeSettings(settings, to: target)
        } catch {
            print("Could not write \(settingsURL.path): \(error)")
            return 1
        }
        print("Removed Bellhop hooks from \(settingsURL.path)")
        return 0
    }

    private static func removeStatusLine() -> Int32 {
        switch ClaudeStatusLine.status() {
        case .absent:
            return 0
        case .custom:
            print("Left the status line in \(settingsURL.path): it is not Bellhop's")
            return 0
        case .unavailable:
            print("Could not read \(settingsURL.path) to check the status line")
            return 1
        case .installed:
            guard ClaudeStatusLine.configure(install: false) == 0 else {
                print("Could not remove Bellhop's status line from \(settingsURL.path)")
                return 1
            }
            print("Removed Bellhop's status line from \(settingsURL.path)")
            return 0
        }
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

    /// `hooks` with an existing phone-approval entry brought up to this binary's current command, so
    /// an upgrade does not leave one in the old, unguarded form (or from another app path). Nothing
    /// changes when there is no such entry, or when every one already has the current command.
    static func refreshingApproval(_ hooks: [String: Any], argument: String, timeout: Int) -> [String: Any] {
        let current = command(arguments: argument)
        let stale = hooks.values.contains { value in
            (value as? [Any] ?? []).contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains { hook in
                    isAwaitEntry(hook, argument: argument) && (hook as? [String: Any])?["command"] as? String != current
                }
            }
        }
        return stale ? approvalHooks(hooks, argument: argument, timeout: timeout, install: true) : hooks
    }

    /// `hooks` with the one `argument` entry added (install; an existing one is rewritten in place)
    /// or removed. Nothing else changes: the fast-path entries and the user's hooks stay as they
    /// were. When the entry is already right, `hooks` comes back untouched, so a repeat run changes
    /// no bytes.
    static func approvalHooks(_ hooks: [String: Any], argument: String, timeout: Int, install: Bool) -> [String: Any] {
        if install && awaitUpToDate(hooks, argument: argument, timeout: timeout) { return hooks }
        guard install else { return strippingHooks(hooks) { isAwaitEntry($0, argument: argument) } }
        return settingEntries(in: hooks, events: [("PermissionRequest", timeout)], command: command(arguments: argument)) {
            isAwaitEntry($0, argument: argument)
        }.hooks
    }

    /// `hooks` with every group made only of `argument` entries moved after the other groups of
    /// the events in `events`: those that just got a new fast-path group of their own, which must
    /// not land after the entry. Anywhere else a group stays where it is, because Codex's trust is
    /// keyed on position.
    static func movingAwaitLast(_ hooks: [String: Any], argument: String, in events: [String]) -> [String: Any] {
        var hooks = hooks
        for name in events {
            guard let groups = hooks[name] as? [Any] else { continue }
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

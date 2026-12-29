import BellhopSupport
import Darwin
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

    /// A hook entry Bellhop wrote. A command that only mentions the name is not one (`isOurCommand`).
    static func isOurs(_ hook: Any, arguments: String = "", awaitArgument: String? = nil) -> Bool {
        guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
        return isOurCommand(command, arguments: arguments, awaitArgument: awaitArgument)
    }

    /// This binary's command, or one an install at another app path wrote: a quoted absolute path ending
    /// in `/bellhop-hook`, then nothing or a known agent argument. `awaitArgument` also accepts the
    /// phone-approval entry. Anything else, such as a lookalike or a pipeline, belongs to someone else.
    static func isOurCommand(_ command: String, arguments: String = "", awaitArgument: String? = nil) -> Bool {
        if isThisBinary(command, arguments: arguments) { return true }
        if let awaitArgument, isThisBinary(command, arguments: awaitArgument) { return true }
        guard let rest = suffixAfterOurPath(command) else { return false }
        return rest.isEmpty || rest == " codex" || rest == " agy" || rest == awaitArgument.map { " " + $0 }
    }

    private static func isThisBinary(_ command: String, arguments: String) -> Bool {
        command == Installer.command(arguments: arguments) || command == bareCommand(arguments: arguments)
    }

    private static let guardOpen = "[ ! -x "
    private static let guardMiddle = " ] || exec "

    /// What follows the quoted absolute `/bellhop-hook` path `command` starts with, guarded or bare. Nil when it
    /// does not start with one.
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

    /// `'\''` stands for one quote inside the quoted path.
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

    /// The phone-approval entry, ours or another install's, matched as strictly as `isOurCommand`.
    /// `argument` is `await` (Claude) or `codex-await` (Codex).
    static func isAwaitEntry(_ hook: Any, argument: String) -> Bool {
        guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
        return isThisBinary(command, arguments: argument) || suffixAfterOurPath(command) == " " + argument
    }

    static func load() -> [String: Any]? { ConfigFile.loadObject(at: settingsURL) }

    /// True for any open failure but `ENOENT` (permission denied, a symlink loop, a parent that is
    /// not a folder) and for anything that is not a regular file. A file that is absent or only
    /// fails to parse is false.
    static func existsUnreadable(_ url: URL) -> Bool {
        let (fd, openErrno): (Int32, Int32) = url.path.withCString { path in
            let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            return (fd, fd < 0 ? errno : 0)
        }
        guard fd >= 0 else { return openErrno != ENOENT }
        defer { Darwin.close(fd) }
        var info = stat()
        return fstat(fd, &info) != 0 || (info.st_mode & S_IFMT) != S_IFREG
    }

    /// Call only after `existsUnreadable`: a read that fails here counts as no mention.
    static func mentionsHook(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return data.range(of: Data("bellhop-hook".utf8)) != nil
    }

    /// `uninstall-all` on a config it could not load: an unreadable file fails, and an unparsable one
    /// fails only when it mentions `bellhop-hook`. A user's file with comments in it must not break the cask's
    /// uninstall.
    static func unparseableInUninstallAll(_ url: URL, failure: Int32) -> Int32 {
        if existsUnreadable(url) {
            print("Could not read \(url.path); not touching it.")
            return failure
        }
        if mentionsHook(at: url) {
            print("Could not parse \(url.path); not touching it, and it mentions bellhop-hook.")
            return failure
        }
        print("Left \(url.path) alone: it is not valid JSON and does not mention bellhop-hook")
        return 0
    }

    static func status() -> Int32 {
        guard let settings = load() else {
            print("Could not parse \(settingsURL.path)")
            return 1
        }
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        // 0.1.0's bare entries still work. When every event has one and none is current, they count as
        // installed, with a second line saying they are outdated. Otherwise only current entries count.
        let outdated = isOutdated(hooks, among: events)
        let installed = outdated ? events : installedEvents(in: hooks, among: events, exact: true)
        print("Bellhop hooks: \(installed.count)/\(events.count) events installed")
        if outdated { print(outdatedLine) }
        return installed.count == events.count ? 0 : 1
    }

    static let outdatedLine = "Bellhop hooks: outdated (the entries still work; bellhop-hook install updates them)"

    /// Every event in `names` has a bare entry of this program and none has a current one.
    static func isOutdated(_ hooks: [String: Any], among names: [String], arguments: String = "") -> Bool {
        installedEvents(in: hooks, among: names, arguments: arguments, exact: true).isEmpty
            && installedEvents(in: hooks, among: names, arguments: arguments, exact: true, bare: true).count == names.count
    }

    // MARK: Shared with CodexInstaller

    /// The hook command. The guard makes it a silent exit 0 once the app is gone, so a removed Bellhop
    /// cannot break an agent's hooks or status line. `exec` keeps stdin, stdout and the exit status.
    static func command(arguments: String = "") -> String {
        let quoted = quotedHookPath
        let run = arguments.isEmpty ? quoted : quoted + " " + arguments
        return guardOpen + quoted + guardMiddle + run
    }

    /// The form 0.1.0 wrote, still recognised so an upgrade replaces it.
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

    /// Removes the hooks `match` selects. A group left empty is dropped, as is an event with no groups left.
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

    /// Sets `command` on the entry `matching` selects, for each of `events`. An existing entry is
    /// rewritten where it stands, because Codex keys trust by position and would distrust a user hook
    /// that moved. An event without one gets a new last group, and its name is in `appended`. A second
    /// matching entry in an event is dropped, as is a matching entry in an event not in `events`. Hooks
    /// that do not match are kept.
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

    /// The hooks that change position from `before` to `after`, without those `removing` picks: all of Bellhop's,
    /// or only the approval entry when just that is removed. Codex keys trust by position, so it sees a moved hook
    /// as new. Matched per event, in file order.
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

    /// The events in `names` with a Bellhop hook. `exact` counts only this binary's command, so another
    /// app path's entry is not reported as installed (install and uninstall still treat it as ours).
    /// With `exact` and `bare`, only the bare form counts.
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

    static func run(install: Bool) -> Int32 {
        guard var settings = load() else {
            print("Could not parse \(settingsURL.path); not touching it.")
            return 1
        }

        var hooks = install ? settings["hooks"] as? [String: Any] ?? [:]
            : strippingOurs(settings["hooks"] as? [String: Any] ?? [:], awaitArgument: "await")

        if install {
            hooks = settingOurs(in: hooks, events: events.map { ($0, 5) }, command: command()).hooks
            hooks = refreshingApproval(hooks, argument: "await", timeout: DecisionWire.claude.hookTimeout)
        }

        settings["hooks"] = hooks.isEmpty ? nil : hooks

        guard save(settings, backup: .required) else { return 1 }
        print(install
            ? "Installed Bellhop hooks for \(events.count) events → \(hookPath)\nNew Claude Code sessions will check in; restart running ones."
            : "Removed Bellhop hooks from \(settingsURL.path)")
        return 0
    }

    /// `bellhop-hook uninstall-all`, run by the Homebrew cask before the program goes. Removes Bellhop's hooks
    /// from the three agents, its usage status lines, Codex's trust of its hooks and the cost consent. The
    /// user's hooks and status lines stay, as do backups and changes made in Agent settings. 1 when a file
    /// could not be read or written (other steps still run). For a file that is not valid JSON, see
    /// `unparseableInUninstallAll`.
    static func uninstallAll() -> Int32 {
        let costConsent = ClaudeStatusLine.removeCostConsent()
        if !costConsent {
            print("Could not remove Claude estimated-cost consent. Check Bellhop's usage folder permissions.")
        }
        let hooks = removeClaudeHooks()
        // The status line lives in the same file; a file that did not parse was already reported on.
        let statusLine = load() == nil ? 0 : removeStatusLine()
        let steps = [hooks, statusLine, CodexInstaller.uninstallAll(), AgyInstaller.uninstall(lenient: true),
                     removeAgyStatusLine()]
        return !costConsent || steps.contains { $0 != 0 } ? 1 : 0
    }

    private static func removeClaudeHooks() -> Int32 {
        guard var settings = load() else { return unparseableInUninstallAll(settingsURL, failure: 1) }
        let existing = settings["hooks"] as? [String: Any] ?? [:]
        let stripped = strippingOurs(existing, awaitArgument: "await")
        if NSDictionary(dictionary: stripped).isEqual(to: existing) {
            print("No Bellhop hooks in \(settingsURL.path)")
            return 0
        }
        settings["hooks"] = stripped.isEmpty ? nil : stripped
        guard save(settings, backup: .required) else { return 1 }
        print("Removed Bellhop hooks from \(settingsURL.path)")
        return 0
    }

    private static func removeStatusLine() -> Int32 {
        removeStatusLine(ClaudeStatusLine.status(), at: settingsURL, remove: { ClaudeStatusLine.configure(install: false) }) {
            print("Could not read \(settingsURL.path) to check the status line")
            return 1
        }
    }

    /// Antigravity's settings may not be JSON, so `unparseableInUninstallAll` judges a file it cannot load.
    private static func removeAgyStatusLine() -> Int32 {
        let url = AgyStatusLine.settingsURL
        return removeStatusLine(AgyStatusLine.status(), at: url, remove: { AgyStatusLine.configure(install: false) }) {
            unparseableInUninstallAll(url, failure: 1)
        }
    }

    /// Takes out a usage status line only when it is Bellhop's; `unavailable` answers for a file that could not be read.
    private static func removeStatusLine(_ status: StatusLineState, at url: URL, remove: () -> Int32,
                                         unavailable: () -> Int32) -> Int32 {
        switch status {
        case .absent:
            return 0
        case .custom:
            print("Left the status line in \(url.path): it is not Bellhop's")
            return 0
        case .unavailable:
            return unavailable()
        case .installed:
            guard remove() == 0 else {
                print("Could not remove Bellhop's status line from \(url.path)")
                return 1
            }
            print("Removed Bellhop's status line from \(url.path)")
            return 0
        }
    }

    private static func save(_ settings: [String: Any], backup: ConfigFile.BackupPolicy) -> Bool {
        guard let failure = ConfigFile.writeObject(
            settings, to: settingsURL, options: [.prettyPrinted, .withoutEscapingSlashes], backup: backup)
        else { return true }
        print(failure.message(for: settingsURL))
        return false
    }

    // MARK: Phone approval (the `await` entry)

    /// Exactly one `argument` entry, on PermissionRequest, with this binary's command and `timeout`.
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

    /// Brings an existing phone-approval entry up to the current command, so an upgrade leaves none
    /// unguarded or pointing at another app path. Never adds one.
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

    /// Adds (rewriting in place) or removes the `argument` entry and nothing else. An entry already right
    /// leaves `hooks` untouched, so a repeat run changes no bytes.
    static func approvalHooks(_ hooks: [String: Any], argument: String, timeout: Int, install: Bool) -> [String: Any] {
        if install && awaitUpToDate(hooks, argument: argument, timeout: timeout) { return hooks }
        guard install else { return strippingHooks(hooks) { isAwaitEntry($0, argument: argument) } }
        return settingEntries(in: hooks, events: [("PermissionRequest", timeout)], command: command(arguments: argument)) {
            isAwaitEntry($0, argument: argument)
        }.hooks
    }

    /// In `events`, which just got a new fast-path group, moves approval-only groups after it. Elsewhere
    /// nothing moves, because Codex keys trust on position.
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
        let wanted = approvalHooks(existing, argument: "await", timeout: DecisionWire.claude.hookTimeout, install: install)
        if NSDictionary(dictionary: wanted).isEqual(to: existing) {
            print(install ? "Approval hook already installed in \(settingsURL.path)"
                          : "No approval hook in \(settingsURL.path)")
            return 0
        }
        settings["hooks"] = wanted.isEmpty ? nil : wanted
        guard save(settings, backup: .required) else { return 1 }
        print(install ? "Installed the approval hook → \(hookPath)" : "Removed the approval hook from \(settingsURL.path)")
        return 0
    }
}

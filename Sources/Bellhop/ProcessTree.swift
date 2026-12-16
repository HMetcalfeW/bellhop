import BellhopSupport
import Foundation

/// Decides whether a background shell is still running, from its session's descendant processes.
/// Claude Code runs a command as `zsh -c "... eval '<command>' ..."`, a child of the session
/// process that lives as long as the command, so the command text appears in that argv.
enum ShellLiveness {
    /// Consecutive ticks a shell may be absent before it is dropped.
    static let missLimit = 2
    private static let minProbe = 4
    private static let stop: Set<Character> = ["'", "\"", "\\", "$", "`"]

    /// The longest prefix of the command's first line without a quote, backslash, `$` or backtick
    /// (the wrapper escapes those, so past them the text no longer matches). Nil when it is
    /// shorter than four characters: too weak to tell shells apart.
    static func probe(_ command: String) -> String? {
        let line = command.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        let prefix = String(line.prefix { !stop.contains($0) })
        return prefix.trimmingCharacters(in: .whitespaces).count < minProbe ? nil : prefix
    }

    /// A subagent that may have launched a shell nobody announced. `startedAt` only when known for certain.
    struct Owner: Equatable {
        var id: String
        var startedAt: Date?
    }

    /// The one owner that could have launched a process started at `startedAt` (nil: unknown), else
    /// nil. An agent that started after the process cannot have launched it, and a guess between two
    /// candidates would be a coin toss.
    static func owner(among owners: [Owner], startedAt: Date?) -> String? {
        let eligible = owners.filter { owner in
            guard let started = startedAt, let agentStart = owner.startedAt else { return true }
            return agentStart <= started
        }
        return eligible.count == 1 ? eligible.first?.id : nil
    }

    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The whole command Claude Code runs a Bash command as: the text between `eval '` and
    /// `' < /dev/null` in its wrapper shell, unquoted. Nil for any other process. The wrapper sources
    /// a file from Claude's `shell-snapshots` folder, which is what tells it apart from a shell the
    /// command itself started.
    static func claudeScript(_ commandLine: String) -> String? {
        guard commandLine.contains("/shell-snapshots/snapshot-"),
              let open = commandLine.range(of: "eval '"),
              let close = commandLine.range(of: "' < /dev/null", options: .backwards),
              open.upperBound <= close.lowerBound else { return nil }
        let quoted = commandLine[open.upperBound..<close.lowerBound]
        let text = trimmed(quoted.replacingOccurrences(of: "'\"'\"'", with: "'").replacingOccurrences(of: "'\\''", with: "'"))
        return text.isEmpty ? nil : text
    }

    /// The first line of `claudeScript`, as `AgentSession.summarize` shows a command.
    static func claudeCommand(_ commandLine: String) -> String? {
        claudeScript(commandLine)?.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)
    }

    /// Whether `commandLine` (a process's argv) runs `shell`. A Claude command shell runs it only when
    /// its whole script is the shell's (`matchText`), whatever the text; any other process, when the
    /// shell's probe appears in it.
    static func runs(_ shell: BackgroundShell, _ commandLine: String) -> Bool {
        if let script = claudeScript(commandLine) { return script == shell.matchText }
        return probe(shell.command).map { commandLine.contains($0) } == true
    }

    /// Background shells found running that no hook announced: a turn ended, so a Claude command
    /// shell still under the session is background work, unless it is a running subagent's last
    /// `foreground` Bash call (whole text). Only one started within `within` of `now` and that no `known` shell
    /// already covers. Each is put down to its `owner(among:startedAt:)`, and holds only with one.
    static func discover(_ processes: [ProcessTree.Descendant], known: [BackgroundShell], owners: [Owner],
                         foreground: Set<String> = [], now: Date, within: TimeInterval) -> [BackgroundShell] {
        var found: [BackgroundShell] = []
        for process in processes.sorted(by: { $0.started < $1.started }) {
            guard now.timeIntervalSince(process.started) <= within,
                  let script = claudeScript(process.command), let command = claudeCommand(process.command),
                  !foreground.contains(script) else { continue }
            // A subshell the command forks carries the same argv, so one command is one shell.
            guard !(known + found).contains(where: { runs($0, process.command) }) else { continue }
            let owner = owner(among: owners, startedAt: process.started)
            found.append(BackgroundShell(id: "pid:\(process.pid)", command: command, script: script,
                                         startedAt: process.started, agentID: owner, discovered: true, holds: owner != nil))
        }
        return found
    }

    /// One tick: shells some process runs (`runs`) reset their miss count; absent ones count up
    /// and go at `missLimit`.
    static func step(shells: [BackgroundShell], misses: [String: Int],
                     commands: [String]) -> (shells: [BackgroundShell], misses: [String: Int]) {
        var kept: [BackgroundShell] = []
        var next: [String: Int] = [:]
        for shell in shells {
            if commands.contains(where: { runs(shell, $0) }) {
                kept.append(shell)
                continue
            }
            let missed = (misses[shell.id] ?? 0) + 1
            guard missed < missLimit else { continue }
            kept.append(shell)
            next[shell.id] = missed
        }
        return (kept, next)
    }
}

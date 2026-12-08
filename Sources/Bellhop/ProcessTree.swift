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

    /// One tick: shells whose probe is in `commands` reset their miss count; absent ones count up
    /// and go at `missLimit`; shells without a probe are never dropped.
    static func step(shells: [BackgroundShell], misses: [String: Int],
                     commands: [String]) -> (shells: [BackgroundShell], misses: [String: Int]) {
        var kept: [BackgroundShell] = []
        var next: [String: Int] = [:]
        for shell in shells {
            guard let probe = probe(shell.command) else {
                kept.append(shell)
                continue
            }
            if commands.contains(where: { $0.contains(probe) }) {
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

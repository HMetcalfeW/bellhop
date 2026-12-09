import Darwin
import Foundation

/// Reads the process table with `sysctl`. No subprocess, no signal.
enum ProcessTree {
    /// A process under a session: its argv joined with single spaces, and when it started.
    struct Descendant: Equatable {
        var pid: Int32 = 0
        var command: String
        var started: Date = .distantPast
    }

    /// Every descendant of `pid` whose argv can be read, from one read of the process table.
    static func descendantProcesses(of pid: Int32) -> [Descendant] {
        let procs = kernelProcesses()
        let parents = Dictionary(procs.map { ($0.kp_proc.p_pid, $0.kp_eproc.e_ppid) }, uniquingKeysWith: { first, _ in first })
        let starts = Dictionary(procs.map { ($0.kp_proc.p_pid, startTime($0)) }, uniquingKeysWith: { first, _ in first })
        return descendants(of: pid, parents: parents).compactMap { child in
            arguments(of: child).map {
                Descendant(pid: child, command: $0.joined(separator: " "), started: starts[child] ?? .distantPast)
            }
        }
    }

    private static func startTime(_ proc: kinfo_proc) -> Date {
        let t = proc.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000)
    }

    /// Every transitive child of `root` (not `root` itself), given a pid -> ppid table.
    static func descendants(of root: Int32, parents: [Int32: Int32]) -> [Int32] {
        let children = Dictionary(grouping: parents.keys, by: { parents[$0] ?? 0 })
        var found: [Int32] = []
        var seen: Set<Int32> = [root]
        var queue = [root]
        while let next = queue.popLast() {
            for child in children[next] ?? [] where seen.insert(child).inserted {
                found.append(child)
                queue.append(child)
            }
        }
        return found
    }

    /// pid -> ppid for every process (`KERN_PROC_ALL`).
    static func parentTable() -> [Int32: Int32] {
        Dictionary(kernelProcesses().map { ($0.kp_proc.p_pid, $0.kp_eproc.e_ppid) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Every process the kernel lists (`KERN_PROC_ALL`); empty when the read fails.
    static func kernelProcesses() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        for _ in 0..<4 {  // the table can grow between the size query and the read
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
            var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
            size = procs.count * MemoryLayout<kinfo_proc>.stride
            guard sysctl(&mib, UInt32(mib.count), &procs, &size, nil, 0) == 0 else {
                if errno == ENOMEM { continue }
                return []
            }
            return Array(procs.prefix(size / MemoryLayout<kinfo_proc>.stride))
        }
        return []
    }

    /// The parents of `pid`, nearest first (not `pid` itself), given a pid -> ppid table.
    /// Stops at pid 0 or 1 and on a cycle.
    static func ancestors(of pid: Int32, parents: [Int32: Int32]) -> [Int32] {
        var found: [Int32] = []
        var seen: Set<Int32> = [pid]
        var next = parents[pid] ?? 0
        while next > 1, seen.insert(next).inserted {
            found.append(next)
            next = parents[next] ?? 0
        }
        return found
    }

    /// The working directory of a process; nil when it is gone or not ours to read.
    static func currentDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// The values of the `keys` that a process has in its environment (`KERN_PROCARGS2`); nil when
    /// it is gone or not ours to read. Only these keys are ever decoded: the rest of the
    /// environment (tokens, API keys) is skipped as raw bytes and never becomes a string.
    static func environment(of pid: Int32, keys: Set<String>) -> [String: String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return parseEnvironment(Array(buffer.prefix(size)), keys: keys)
    }

    /// argv of a process (`KERN_PROCARGS2`); nil when it is gone or not ours to read.
    static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return parseArguments(Array(buffer.prefix(size)))
    }

    /// Layout: Int32 argc, the executable path, NUL padding, then argc NUL-terminated strings
    /// (the environment follows and is ignored).
    static func parseArguments(_ raw: [UInt8]) -> [String]? {
        guard raw.count > MemoryLayout<Int32>.size else { return nil }
        let argc = raw.prefix(MemoryLayout<Int32>.size).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var i = MemoryLayout<Int32>.size
        while i < raw.count, raw[i] != 0 { i += 1 }  // executable path
        while i < raw.count, raw[i] == 0 { i += 1 }  // padding
        var args: [String] = []
        while args.count < Int(argc), i < raw.count {
            var end = i
            while end < raw.count, raw[end] != 0 { end += 1 }
            args.append(String(decoding: raw[i..<end], as: UTF8.self))
            i = end + 1
        }
        return args
    }

    /// The `KEY=value` strings that follow the argv in the same buffer, reduced to the `keys`
    /// asked for. A key is decoded to compare it; a value is decoded only when its key is wanted.
    static func parseEnvironment(_ raw: [UInt8], keys: Set<String>) -> [String: String]? {
        guard raw.count > MemoryLayout<Int32>.size else { return nil }
        let argc = raw.prefix(MemoryLayout<Int32>.size).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var i = MemoryLayout<Int32>.size
        while i < raw.count, raw[i] != 0 { i += 1 }
        while i < raw.count, raw[i] == 0 { i += 1 }
        for _ in 0..<Int(argc) {
            while i < raw.count, raw[i] != 0 { i += 1 }
            i += 1
        }
        var env: [String: String] = [:]
        while i < raw.count, raw[i] != 0 {
            var end = i
            while end < raw.count, raw[end] != 0 { end += 1 }
            if let eq = raw[i..<end].firstIndex(of: UInt8(ascii: "=")) {
                let key = String(decoding: raw[i..<eq], as: UTF8.self)
                if keys.contains(key) { env[key] = String(decoding: raw[(eq + 1)..<end], as: UTF8.self) }
            }
            i = end + 1
        }
        return env
    }

    /// The paths of the files a process has open (`PROC_PIDLISTFDS`, then each vnode's path);
    /// empty when it is gone or not ours to read. Sockets, pipes and the like have no path.
    static func openFilePaths(of pid: Int32) -> [String] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return [] }
        return fds.prefix(Int(got) / stride).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
            let path = withUnsafePointer(to: &info.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            return path.isEmpty ? nil : path
        }
    }
}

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

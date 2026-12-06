import AppKit
import Darwin
import Foundation

/// Finds the terminal a Codex session's TUI runs in. Codex hooks fire inside a shared app-server
/// daemon, so a hook envelope carries the daemon's pid, no tty and the daemon's environment:
/// none of it says where the session lives. The TUI is a separate `codex` process with a tty,
/// found here by its argv (`codex resume <id>`), by holding the thread's rollout file open, or,
/// for a live CLI session only, by working directory and by when it started against when the
/// thread was created. Read-only: nothing is signalled.
enum CodexTerminals {
    /// One `codex` process, as far as matching needs it.
    struct Proc: Equatable {
        var pid: Int32
        var comm = "codex"
        /// "ttys005"; empty for a process without a terminal.
        var tty: String
        var started: Date
        var argv: [String]
        var cwd: String
        /// Paths of the files the process has open; only a rollout's name is ever looked at.
        var openFiles: [String] = []
    }

    /// What a lookup may rely on.
    enum Lookup: Equatable {
        /// A session that is running now, with the origin its rollout gave. Exact proof first; for
        /// a CLI session also the cwd and start-time heuristic, and the one TUI left in its directory.
        case live(CodexOrigin)
        /// A jump to a live session: exact proof and, for a CLI session, the start-time window. The
        /// caller settles what is left with `candidates`, because a TUI that holds no rollout fd
        /// (`/new`, the resume picker, a slow first prompt) is told only by where it runs.
        case jump(CodexOrigin)
        /// A past thread: only exact proof (argv or an open rollout) may focus a TUI, because
        /// the thread is usually closed and a guess lands on an unrelated live TUI.
        case proofOnly
    }

    /// Where a session's TUI runs.
    struct Terminal: Equatable {
        var pid: Int32
        var tty: String
        /// The GUI app that hosts the TUI, from its own ancestry or environment; nil when unknown.
        var bundle: String?
        /// The TUI's own environment, only the keys the jump needs (tmux, wezterm, kitty).
        var env: [String: String] = [:]
    }

    /// Everything `locate` reads from the machine, so tests can feed fixtures.
    struct Sources {
        var processes: () -> [Proc]
        var parents: () -> [Int32: Int32]
        /// The bundle id of the GUI app with this pid, nil for anything else.
        var appBundle: (_ pid: Int32) -> String?
        var environment: (_ pid: Int32) -> [String: String]?

        static let live = Sources(
            processes: { liveProcesses() },
            parents: { ProcessTree.parentTable() },
            appBundle: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
            environment: { ProcessTree.environment(of: $0, keys: Set(envKeys)) }
        )
    }

    /// How long before a thread's creation its TUI may have started. A TUI starts, then makes
    /// the thread on the first prompt; a TUI much older than that made some other thread.
    static let startWindow: TimeInterval = 10
    /// How long after the thread's creation a TUI may have started and still be its TUI: the
    /// clocks of the two timestamps differ slightly.
    static let startSlack: TimeInterval = 5
    static let envKeys = ["TMUX", "TMUX_PANE", "WEZTERM_PANE", "KITTY_WINDOW_ID", "TERM_PROGRAM", "__CFBundleIdentifier"]

    /// The terminal running the TUI of this thread, or nil when no TUI can be tied to it.
    static func locate(threadID: String, cwd: String, lookup: Lookup, sources: Sources = .live) -> Terminal? {
        guard let tui = pick(threadID: threadID, cwd: cwd, lookup: lookup, from: sources.processes()) else { return nil }
        return terminal(of: tui, sources: sources)
    }

    /// Every TUI that could be this thread's, for the jump that exact proof and the start window
    /// could not settle: the ones in its directory whose argv does not name another thread.
    static func candidateTerminals(threadID: String, cwd: String, sources: Sources = .live) -> [Terminal] {
        candidates(threadID: threadID, cwd: cwd, from: sources.processes()).map { terminal(of: $0, sources: sources) }
    }

    static func candidates(threadID: String, cwd: String, from processes: [Proc]) -> [Proc] {
        let id = threadID.lowercased()
        let here = normalized(cwd)
        return processes.filter(isTUI).filter {
            normalized($0.cwd) == here && !$0.argv.contains(where: { names(otherThanThread: id, in: $0) })
        }
    }

    private static func terminal(of tui: Proc, sources: Sources) -> Terminal {
        let env = sources.environment(tui.pid) ?? [:]
        let ancestors = ProcessTree.ancestors(of: tui.pid, parents: sources.parents())
        let bundle = ancestors.lazy.compactMap { sources.appBundle($0) }.first ?? env["__CFBundleIdentifier"]
        return Terminal(pid: tui.pid, tty: tui.tty, bundle: bundle, env: env.filter { envKeys.contains($0.key) })
    }

    // MARK: Matching

    /// The TUI process for a thread. Exact proof first: the one whose argv names the thread, then
    /// the one holding the thread's rollout file open. Only a live CLI session goes on to guess:
    /// the TUI in its directory that started within `startWindow` before the thread was created
    /// (or `startSlack` after), else, for a lookup that allows it, the one TUI left in that directory. Anything else gets nil,
    /// because a wrong tab is worse than falling back to the app.
    static func pick(threadID: String, cwd: String, lookup: Lookup, from processes: [Proc]) -> Proc? {
        let id = threadID.lowercased()
        let tuis = processes.filter(isTUI)
        if let named = newest(tuis.filter { $0.argv.contains { $0.lowercased() == id } }) { return named }
        if let holder = newest(tuis.filter { holdsRollout($0, thread: id) }) { return holder }
        let loneAllowed: Bool
        switch lookup {
        case .live(.cli): loneAllowed = true
        case .jump(.cli): loneAllowed = false
        default: return nil
        }
        let candidates = Self.candidates(threadID: id, cwd: cwd, from: processes)
        if let created = creationTime(ofThread: id) {
            let earliest = created.addingTimeInterval(-startWindow)
            let latest = created.addingTimeInterval(startSlack)
            if let match = newest(candidates.filter { $0.started >= earliest && $0.started <= latest }) { return match }
        }
        return loneAllowed && candidates.count == 1 ? candidates[0] : nil
    }

    private static func newest(_ procs: [Proc]) -> Proc? {
        procs.max { $0.started < $1.started }
    }

    /// Codex names a rollout `rollout-<timestamp>-<thread id>.jsonl`, so an open file with that
    /// name is the thread's own rollout.
    static func holdsRollout(_ p: Proc, thread id: String) -> Bool {
        p.openFiles.contains { path in
            let name = (path as NSString).lastPathComponent.lowercased()
            return name.hasPrefix("rollout-") && name.hasSuffix("-\(id).jsonl")
        }
    }

    /// A `codex` process with a terminal that is not the app-server or its daemon.
    static func isTUI(_ p: Proc) -> Bool {
        p.comm == "codex" && !p.tty.isEmpty
            && !p.argv.contains { $0 == "app-server" || $0 == "daemon" || $0.hasPrefix("--listen") }
    }

    /// The first 48 bits of a UUIDv7 are its creation time in Unix milliseconds. Nil for any other id.
    static func creationTime(ofThread id: String) -> Date? {
        let hex = Array(id.replacingOccurrences(of: "-", with: ""))
        guard hex.count == 32, hex[12] == "7", let ms = UInt64(String(hex[..<12]), radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    private static func names(otherThanThread id: String, in arg: String) -> Bool {
        isUUID(arg) && arg.lowercased() != id
    }

    private static func isUUID(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12] && parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    private static func normalized(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    // MARK: The live process table

    /// Every `codex` process that has a terminal. argv and directory are read only for those.
    static func liveProcesses() -> [Proc] {
        ProcessTree.kernelProcesses().compactMap { info in
            guard commName(info) == "codex", let tty = ttyName(info), let argv = ProcessTree.arguments(of: info.kp_proc.p_pid)
            else { return nil }
            let pid = info.kp_proc.p_pid
            let start = info.kp_proc.p_starttime
            return Proc(pid: pid, tty: tty,
                        started: Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000),
                        argv: argv, cwd: ProcessTree.currentDirectory(of: pid) ?? "",
                        openFiles: ProcessTree.openFilePaths(of: pid))
        }
    }

    private static func commName(_ info: kinfo_proc) -> String {
        var comm = info.kp_proc.p_comm
        return withUnsafePointer(to: &comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
        }
    }

    /// "ttys005" for the controlling terminal; nil when the process has none.
    private static func ttyName(_ info: kinfo_proc) -> String? {
        let dev = info.kp_eproc.e_tdev
        guard dev != -1, let name = devname(dev, mode_t(S_IFCHR)) else { return nil }
        return String(cString: name)
    }
}

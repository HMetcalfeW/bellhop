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
        /// False when the process is in the table but its argv could not be read, so it cannot
        /// be matched to a thread. It still exists, and a pinned TUI that is one never counts as gone.
        var describable = true

        var identity: Identity { Identity(pid: pid, started: started) }
    }

    /// One exact process: a pid alone is reused, so the start time is part of it.
    struct Identity: Hashable {
        var pid: Int32
        var started: Date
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
        /// Every `codex` process with a terminal; nil when the process table could not be read,
        /// which says nothing about whether a TUI exists.
        var processes: () -> [Proc]?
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
    /// How long after a thread's creation a TUI may have started and still be taken, by the
    /// lone-TUI guess, as the thread's TUI when deciding whether the thread is alive.
    static let livenessStartLimit: TimeInterval = 10
    static let envKeys = ["TMUX", "TMUX_PANE", "WEZTERM_PANE", "KITTY_WINDOW_ID", "TERM_PROGRAM", "__CFBundleIdentifier"]

    /// The terminal running the TUI of this thread, or nil when no TUI can be tied to it.
    static func locate(threadID: String, cwd: String, lookup: Lookup, sources: Sources = .live) -> Terminal? {
        guard let processes = sources.processes(),
              let tui = pick(threadID: threadID, cwd: cwd, lookup: lookup, from: processes) else { return nil }
        return terminal(of: tui, sources: sources)
    }

    /// What runs in a thread's directory once exact proof and the start window have found nothing.
    struct Nearby: Equatable {
        /// TUIs whose argv does not name another thread: any of them could be the thread's.
        var candidates: [Terminal]
        /// TUIs whose argv names another thread. One started as `codex resume A` may have moved on
        /// to this thread (`/new`, the picker), so they rule nothing out.
        var namingOthers: Int
    }

    /// The TUIs in the thread's directory, for the jump that exact proof and the start window
    /// could not settle. Nil when the process table could not be read, which says nothing about
    /// whether any exist.
    static func nearbyTerminals(threadID: String, cwd: String, sources: Sources = .live) -> Nearby? {
        sources.processes().map { processes in
            let here = candidates(threadID: threadID, cwd: cwd, from: processes)
            let inDirectory = processes.filter(isTUI).filter { normalized($0.cwd) == normalized(cwd) }
            return Nearby(candidates: here.map { terminal(of: $0, sources: sources) },
                          namingOthers: inDirectory.count - here.count)
        }
    }

    static func candidates(threadID: String, cwd: String, from processes: [Proc]) -> [Proc] {
        sameDirectory(threadID.lowercased(), cwd: cwd, in: processes.filter(isTUI))
    }

    private static func terminal(of tui: Proc, sources: Sources) -> Terminal {
        let env = sources.environment(tui.pid) ?? [:]
        let ancestors = ProcessTree.ancestors(of: tui.pid, parents: sources.parents())
        let bundle = ancestors.lazy.compactMap { sources.appBundle($0) }.first ?? env["__CFBundleIdentifier"]
        return Terminal(pid: tui.pid, tty: tui.tty, bundle: bundle, env: env.filter { envKeys.contains($0.key) })
    }

    /// A thread whose TUI is being looked for.
    struct Probe: Equatable {
        var id: String
        /// The directory the thread's TUI was launched in.
        var cwd: String
        /// Other directories its TUI may be in, so a wrong `cwd` never hides a live TUI.
        var alsoIn: [String] = []
        var origin: CodexOrigin
        /// The TUI an earlier sweep matched to this thread; from then on it is the only evidence.
        var pinned: Identity?
        /// Whether this is the thread's first sighting and it is fresh (see `creator`): only then
        /// may the sweep name who created it.
        var fresh = false
        /// The TUI an earlier sweep found to be the only one that could have created this thread.
        /// Held per thread in memory only, so a restart forgets it.
        var creator: Identity?
    }

    /// What one sweep learned about one thread.
    enum Verdict: Equatable {
        /// A TUI was matched with certainty now: pin it. `exact` is proof (argv or rollout); else
        /// it was the one TUI in the directory that started when the thread was created.
        case matched(Identity, exact: Bool)
        /// The pinned process is still in the table.
        case alive
        /// A guess says a TUI is there (see `Match.lone`): alive this sweep, but never pinned.
        case seen
        /// The pinned process is not in a readable table, and no exact proof names another TUI.
        case gone
        /// Never pinned and no TUI matches.
        case unmatched
    }

    /// One look at the process table, answered for every probe.
    struct Sweep: Equatable {
        var verdicts: [String: Verdict]
        /// Threads whose pinned or matched process is the only TUI across their directories,
        /// and agrees with the current supersession evidence.
        var soleTUI: Set<String>
        /// The TUI the thread's own evidence names, for deciding whether it replaced an older
        /// thread: a unique exact claimant or, if there is no claim, every TUI's cwd is readable
        /// and no TUI sits outside the thread's directories, the only TUI across them. `/new` can
        /// leave the old id in its argv. A TUI elsewhere whose argv names nothing here (plain
        /// `codex`, or a picker `codex resume`) could have resumed this thread with no rollout
        /// file open, and Codex reports the original cwd after a resume from another directory,
        /// so that TUI may be the thread's real one: the evidence is ambiguous and names nothing.
        /// Removing a live row is worse than keeping a stale one, so there is no tie-break on
        /// start time: a TUI started before or after the thread's creation can resume it.
        ///
        /// The exception is a thread whose creator is known: a new thread takes the cwd of the TUI
        /// that made it (or its `-C/--cd`), and only a resume keeps an older one. When a fresh
        /// thread had exactly one TUI that could have made it (`creator`), that TUI is the evidence
        /// and a TUI elsewhere cannot have made the thread, so it no longer makes it ambiguous.
        /// That says nothing about the OLDER thread, which a TUI elsewhere may have picker-resumed:
        /// the caller checks `earliestOutside` for it. A thread is fresh only on its first
        /// sighting, so after a restart no creator is known and the ambiguity stands.
        var supersessionTUI: [String: Identity]
        /// The creators found this sweep for probes that had none, for the caller to keep.
        var creators: [String: Identity] = [:]
        /// Per thread, when the earliest TUI outside its directories (or with an unreadable cwd)
        /// started. Absent when there is none. Such a TUI may hold the thread without naming it, so
        /// as the older thread of a creator-made supersession it must not predate the thread's
        /// last update: resuming it would have updated it.
        var earliestOutside: [String: Date] = [:]
    }

    /// How a thread was tied to a TUI when deciding whether it is alive.
    enum Match: Equatable {
        /// Its argv names the thread, or it holds the thread's rollout open.
        case exact(Proc)
        /// The one TUI in the thread's directory that started within `startWindow` before the
        /// thread's creation (or `startSlack` after).
        case window(Proc)
        /// The only TUI in the directory, started no later than `livenessStartLimit` after the
        /// thread's creation, with no lower bound (a `/new` in an old TUI). A guess: it keeps a
        /// session alive for this sweep but never pins.
        case lone(Proc)
    }

    /// One read of the process table, answered for every probe. Nil when the table could not be
    /// read, so a failed read never counts as every TUI having gone. A pinned thread is alive while
    /// that exact process (pid and start time) is listed, whatever its argv shows now; the
    /// heuristic is never run again for it, only exact proof (the thread resumed in a new TUI).
    /// An unpinned thread is matched by `livenessMatch`.
    static func sweep(_ probes: [Probe], sources: Sources = .live) -> Sweep? {
        guard let processes = sources.processes() else { return nil }
        let present = Set(processes.map(\.identity))
        let tuis = processes.filter(isTUI)
        // Global on purpose: a TUI whose cwd could not be read may be in any thread's directory, so
        // no thread's "only TUI in its directory" can be trusted while one exists. A TUI with a
        // known cwd elsewhere cannot change `onlyTUI`, so scoping this further would not help.
        let allCwdsKnown = tuis.allSatisfy { !$0.cwd.isEmpty }
        var verdicts: [String: Verdict] = [:]
        var sole: Set<String> = []
        var supersessionTUI: [String: Identity] = [:]
        var creators: [String: Identity] = [:]
        var earliestOutside: [String: Date] = [:]
        for probe in probes {
            let (verdict, tied) = judge(probe, present: present, tuis: tuis)
            verdicts[probe.id] = verdict
            let directories = [probe.cwd] + probe.alsoIn
            let only = onlyTUI(inDirectories: directories, of: tuis)
            earliestOutside[probe.id] = tuis.filter { outside(directories, $0) }.map(\.started).min()
            let claims = exactClaimants(probe.id.lowercased(), in: tuis)
            // As the older thread, `only` is the whole question; as the newer one it must also be
            // the sole candidate on the machine (`hasTUI(outside:)`).
            var evidence: Identity?
            if claims.count == 1 {
                evidence = claims.first
            } else if claims.isEmpty, allCwdsKnown {
                evidence = only
            }
            let creator = probe.creator ?? (probe.fresh ? soleCreator(in: directories, among: tuis) : nil)
            if probe.creator == nil, let creator { creators[probe.id] = creator }
            if claims.isEmpty, let creator, present.contains(creator) {
                supersessionTUI[probe.id] = creator
            } else if claims.isEmpty, hasTUI(outside: directories, in: tuis) {
                supersessionTUI[probe.id] = nil
            } else {
                supersessionTUI[probe.id] = evidence
            }
            if let tied, tied == only, tied == evidence { sole.insert(probe.id) }
        }
        return Sweep(verdicts: verdicts, soleTUI: sole, supersessionTUI: supersessionTUI, creators: creators,
                     earliestOutside: earliestOutside)
    }

    /// The verdict for one probe, and the process it is now tied to, if any.
    private static func judge(_ probe: Probe, present: Set<Identity>, tuis: [Proc]) -> (Verdict, Identity?) {
        if let pin = probe.pinned {
            if present.contains(pin) { return (.alive, pin) }
            // Its process is gone; only exact proof (resumed in another TUI) names a new one.
            guard let named = exactProof(probe.id.lowercased(), in: tuis) else { return (.gone, nil) }
            return (.matched(named.identity, exact: true), named.identity)
        }
        switch livenessMatch(threadID: probe.id, cwd: probe.cwd, alsoIn: probe.alsoIn, origin: probe.origin, from: tuis) {
        case .exact(let p)?: return (.matched(p.identity, exact: true), p.identity)
        case .window(let p)?: return (.matched(p.identity, exact: false), p.identity)
        case .lone?: return (.seen, nil)
        case nil: return (.unmatched, nil)
        }
    }

    /// Whether some TUI is outside these directories, or has no readable cwd. With no claim in its
    /// argv or open files, that TUI may be where the thread really runs.
    private static func hasTUI(outside cwds: [String], in tuis: [Proc]) -> Bool {
        tuis.contains { outside(cwds, $0) }
    }

    private static func outside(_ cwds: [String], _ tui: Proc) -> Bool {
        !Set(cwds.map(normalized)).contains(normalized(tui.cwd))
    }

    /// The one TUI that could have created a thread now first seen in these directories: a TUI
    /// whose cwd is in them, whose cwd cannot be read, whose `-C/--cd` points into them, or that
    /// was started as `codex resume` (with or without a thread id) wherever it is: a resume can
    /// choose "Use session directory" for a thread in them and then `/new`, which makes the new
    /// thread there. Nil when none or several could have, because then the creator cannot be told.
    private static func soleCreator(in cwds: [String], among tuis: [Proc]) -> Identity? {
        let here = Set(cwds.map(normalized))
        let candidates = tuis.filter { tui in
            tui.cwd.isEmpty || here.contains(normalized(tui.cwd)) || isResume(tui)
                || launchDirectory(of: tui).map { here.contains(normalized($0)) } == true
        }
        return candidates.count == 1 ? candidates[0].identity : nil
    }

    /// Whether the TUI was started as `codex resume ...`, whatever follows (a thread id, the
    /// picker, `--last`). Read as `launchDirectory` reads argv: by scanning it, not by parsing
    /// options, so it errs toward counting a TUI, which only keeps a row.
    private static func isResume(_ tui: Proc) -> Bool {
        tui.argv.dropFirst().contains("resume")
    }

    /// The directory a TUI's `-C <dir>`, `-C<dir>`, `--cd <dir>` or `--cd=<dir>` argument names,
    /// made absolute against its cwd. A new thread takes this directory, not the TUI's own cwd.
    private static func launchDirectory(of tui: Proc) -> String? {
        var dir: String?
        for (i, arg) in tui.argv.enumerated() {
            if arg == "-C" || arg == "--cd" {
                dir = i + 1 < tui.argv.count ? tui.argv[i + 1] : nil
            } else if arg.hasPrefix("--cd=") {
                dir = String(arg.dropFirst(5))
            } else if arg.hasPrefix("-C"), arg.count > 2 {
                dir = String(arg.dropFirst(2).drop { $0 == "=" })
            }
        }
        guard let dir, !dir.isEmpty else { return nil }
        return dir.hasPrefix("/") ? dir : (tui.cwd as NSString).appendingPathComponent(dir)
    }

    private static func onlyTUI(inDirectories cwds: [String], of tuis: [Proc]) -> Identity? {
        let here = Set(cwds.map(normalized))
        let inDirectories = tuis.filter { here.contains(normalized($0.cwd)) }
        return inDirectories.count == 1 ? inDirectories[0].identity : nil
    }

    // MARK: Matching

    /// The TUI process for a thread. Exact proof first: the one whose argv names the thread, then
    /// the one holding the thread's rollout file open. Only a live CLI session goes on to guess:
    /// the TUI in its directory that started within `startWindow` before the thread was created
    /// (or `startSlack` after), else, for a lookup that allows it, the one TUI left in that directory.
    /// Anything else gets nil, because a wrong tab is worse than falling back to the app. For a
    /// jump; whether a session is still alive is decided by the stricter `livenessMatch`.
    static func pick(threadID: String, cwd: String, lookup: Lookup, from processes: [Proc]) -> Proc? {
        let id = threadID.lowercased()
        let tuis = processes.filter(isTUI)
        if let proven = exactProof(id, in: tuis) { return proven }
        let loneAllowed: Bool
        switch lookup {
        case .live(.cli): loneAllowed = true
        case .jump(.cli): loneAllowed = false
        default: return nil
        }
        let candidates = sameDirectory(id, cwd: cwd, in: tuis)
        if let created = creationTime(ofThread: id) {
            let earliest = created.addingTimeInterval(-startWindow)
            let latest = created.addingTimeInterval(startSlack)
            if let match = newest(candidates.filter { $0.started >= earliest && $0.started <= latest }) { return match }
        }
        return loneAllowed && candidates.count == 1 ? candidates[0] : nil
    }

    /// How a live thread is tied to a TUI for the "is it still running" check, where a wrong tie
    /// either keeps a dead session for good or, once pinned, removes a live one when the wrong TUI
    /// closes. So it is stricter than a jump: exact proof; else, for a CLI thread with a
    /// UUIDv7 id, the one TUI in its directory that started in the creation window (two or more in
    /// the window cannot be told apart: no match); else the lone-TUI guess.
    static func livenessMatch(threadID: String, cwd: String, alsoIn: [String] = [], origin: CodexOrigin,
                              from tuis: [Proc]) -> Match? {
        let id = threadID.lowercased()
        if let proven = exactProof(id, in: tuis) { return .exact(proven) }
        guard origin == .cli, let created = creationTime(ofThread: id) else { return nil }
        let here = sameDirectory(id, cwds: [cwd] + alsoIn, in: tuis)
        let earliest = created.addingTimeInterval(-startWindow)
        let latest = created.addingTimeInterval(startSlack)
        let inWindow = here.filter { $0.started >= earliest && $0.started <= latest }
        if inWindow.count > 1 { return nil }
        if let only = inWindow.first { return .window(only) }
        guard here.count == 1, here[0].started <= created.addingTimeInterval(livenessStartLimit) else { return nil }
        return .lone(here[0])
    }

    /// The TUI whose argv names the thread, else the one holding its rollout file open.
    private static func exactProof(_ id: String, in tuis: [Proc]) -> Proc? {
        newest(tuis.filter { namesThread(id, in: $0) })
            ?? newest(tuis.filter { holdsRollout($0, thread: id) })
    }

    /// Supersession removes a row, so conflicting argv or rollout claims cannot be ranked.
    private static func exactClaimants(_ id: String, in tuis: [Proc]) -> Set<Identity> {
        Set(tuis.lazy.filter { namesThread(id, in: $0) || holdsRollout($0, thread: id) }.map(\.identity))
    }

    private static func namesThread(_ id: String, in tui: Proc) -> Bool {
        tui.argv.contains { $0.lowercased() == id }
    }

    /// The TUIs in the directory whose argv does not name some other thread.
    private static func sameDirectory(_ id: String, cwd: String, in tuis: [Proc]) -> [Proc] {
        sameDirectory(id, cwds: [cwd], in: tuis)
    }

    private static func sameDirectory(_ id: String, cwds: [String], in tuis: [Proc]) -> [Proc] {
        let here = Set(cwds.map(normalized))
        return tuis.filter { here.contains(normalized($0.cwd)) && !$0.argv.contains(where: { names(otherThanThread: id, in: $0) }) }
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
        p.comm == "codex" && p.describable && !p.tty.isEmpty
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

    static func normalized(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    // MARK: The live process table

    /// Every `codex` process. argv and directory are read only for those with a terminal; one
    /// whose argv cannot be read is listed as not `describable`, so it still counts as existing.
    static func liveProcesses() -> [Proc]? {
        let table = ProcessTree.kernelProcesses()
        guard !table.isEmpty else { return nil }
        return table.compactMap { info in
            guard commName(info) == "codex" else { return nil }
            let pid = info.kp_proc.p_pid
            let start = info.kp_proc.p_starttime
            let started = Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
            guard let tty = ttyName(info), let argv = ProcessTree.arguments(of: pid) else {
                return Proc(pid: pid, tty: "", started: started, argv: [], cwd: "", describable: false)
            }
            return Proc(pid: pid, tty: tty, started: started, argv: argv, cwd: ProcessTree.currentDirectory(of: pid) ?? "",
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

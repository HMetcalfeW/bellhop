import AppKit
import BellhopSupport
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
        /// False when the list of open files could not be read in full, so an empty `openFiles` says
        /// nothing about which rollout the process holds.
        var openFilesReadable = true
        /// False when the process is in the table but its argv could not be read, so it cannot
        /// be matched to a thread. It still exists, and a pinned TUI that is one never counts as gone.
        var describable = true
        /// Exact kernel `p_starttime` (`tv_sec`, `tv_usec`); derived from `started` in date-only fixtures.
        var startedExact: ProcessTree.KernelStartTime? = nil

        var exactStartTime: ProcessTree.KernelStartTime {
            startedExact ?? ProcessTree.KernelStartTime(approximating: started)
        }

        var identity: Identity { Identity(pid: pid, startedExact: exactStartTime) }
    }

    /// One exact process: a pid alone is reused, so the exact microsecond kernel start time is part of it.
    struct Identity: Hashable, Sendable {
        var pid: Int32
        var startedExact: ProcessTree.KernelStartTime

        var started: Date {
            get { startedExact.date }
            set { startedExact = ProcessTree.KernelStartTime(approximating: newValue) }
        }

        init(pid: Int32, startedExact: ProcessTree.KernelStartTime) {
            self.pid = pid
            self.startedExact = startedExact
        }

        init(pid: Int32, started: Date) {
            self.pid = pid
            self.startedExact = ProcessTree.KernelStartTime(approximating: started)
        }
    }

    /// Where a session's TUI runs.
    struct Terminal: Equatable {
        var pid: Int32
        var tty: String
        /// The GUI app that hosts the TUI, from its own ancestry or environment; nil when unknown.
        var bundle: String?
        /// The TUI's own environment, only the keys the jump needs (tmux, wezterm, kitty).
        var env: [String: String] = [:]
        /// Exact process identity of the matched TUI when resolved from a process record.
        var identity: Identity? = nil
    }

    /// Everything terminal matching reads from the machine, so tests can feed fixtures.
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

    enum JumpMatch: Equatable {
        case found(Terminal, evidence: JumpEvidence)
        case ambiguous(Int)
        case metadataPending
        case missing
        case unjudged
    }

    enum JumpEvidence: String {
        case exact
        case window = "start-window"
        case lone = "only-tui-in-directory"
    }

    /// What the store knows about a thread that the process table cannot say. The default says
    /// nothing, so a caller with no store keeps the plain matching.
    struct JumpHints: Equatable {
        /// TUIs that are pinned to a newer thread than this one. The old id can still sit in such a
        /// TUI's argv (`/new` or `/resume` inside it keeps it), but the TUI no longer shows this thread.
        var movedOn: Set<Identity> = []
        /// TUIs pinned to some other live thread. One that names another thread in its argv and is
        /// pinned there is that thread's own, so it casts no doubt on a plain TUI beside it.
        var occupied: Set<Identity> = []
        /// Whether the lone-TUI guess may name `loneTUI`. False once the store holds a record of the
        /// one TUI that was alone in the thread's directory when the thread was last seen there, and
        /// the TUI now alone is another: that one is a stranger that arrived after the thread's own closed.
        var restrictLone = false
        var loneTUI: Identity?

        func allowsLone(_ tui: Identity) -> Bool { !restrictLone || loneTUI == tui }
    }

    /// Compare every plausible TUI from one process snapshot before choosing a tab.
    static func jumpMatch(for session: AgentSession, hints: JumpHints = JumpHints(),
                          sources: Sources = .live) -> JumpMatch {
        guard let processes = sources.processes() else { return session.jumpMetadataPending ? .metadataPending : .unjudged }
        let id = session.id.lowercased()
        let tuis = distinctTUIs(in: processes)
        if let exact = exactJumpMatch(id, in: tuis, movedOn: hints.movedOn, sources: sources) { return exact }
        if session.jumpMetadataPending { return .metadataPending }
        guard session.origin == .cli, session.originator?.lowercased().contains("exec") != true else { return .unjudged }

        let nearby = possiblyIn([session.tuiCwd] + session.otherTuiCwds, among: tuis)
        let candidates = nearby.filter { !namesAnotherThread(than: id, in: $0) }
        let inWindow = startMatches(creationTime(ofThread: id), in: candidates)
        if inWindow.count > 1 { return .ambiguous(inWindow.count) }
        if let match = inWindow.first {
            return match.cwd.isEmpty ? .ambiguous(1) : .found(terminal(of: match, sources: sources), evidence: .window)
        }
        guard session.originator != nil else { return .unjudged }
        // Alone means no other TUI here that could be this thread's: one that names another thread may
        // be this thread's own, moved on by /new or the picker, so the plain TUI beside it is not
        // evidence of anything. Unless that TUI is known to hold the other thread.
        let rivals = nearby.filter { !(namesAnotherThread(than: id, in: $0) && hints.occupied.contains($0.identity)) }
        if rivals.count == 1, let match = rivals.first, !namesAnotherThread(than: id, in: match), !match.cwd.isEmpty,
           hints.allowsLone(match.identity) {
            return .found(terminal(of: match, sources: sources), evidence: .lone)
        }
        // A TUI started on another thread could have moved on through /new or the resume picker.
        return nearby.isEmpty ? .missing : .ambiguous(nearby.count)
    }

    /// A history resume may reuse a terminal only when it can prove which thread it holds.
    static func proofMatch(threadID: String, hints: JumpHints = JumpHints(), sources: Sources = .live) -> JumpMatch {
        guard let processes = sources.processes() else { return .unjudged }
        return exactJumpMatch(threadID.lowercased(), in: distinctTUIs(in: processes), movedOn: hints.movedOn,
                              sources: sources) ?? .missing
    }

    /// What `exactTUI` found.
    enum ExactTUI: Equatable {
        /// The one TUI that provably holds the thread.
        case one(Proc)
        /// No TUI holds it, or the only one that names it is known to hold another thread.
        case none
        /// More than one names it, so none can be told apart.
        case many
        /// The process table could not be read.
        case unreadable
    }

    /// The one TUI that provably holds a thread RIGHT NOW, for deciding which process to stop. Stricter
    /// than a jump, which may guess by directory and start time. It needs all of: exactly one TUI whose
    /// argv names the thread or that holds its rollout open; no word from the store that the TUI moved
    /// on (`/new` or `/resume` keeps the old id in argv) or belongs to another row; and that TUI holds
    /// this thread's rollout open and no other's. Neither argv nor the store's pin proves it: both stay
    /// as they were when a TUI moves to another thread. A process that cannot be read makes the answer
    /// unreadable, whichever it is: a TUI whose open files or argv could not be read might be the real
    /// holder. The daemon and app-server are never TUIs (`isTUI`).
    static func exactTUI(threadID: String, hints: JumpHints = JumpHints(), sources: Sources = .live) -> ExactTUI {
        let id = threadID.lowercased()
        guard isUUID(id) else { return .none }
        guard let processes = sources.processes() else { return .unreadable }
        let tuis = distinctTUIs(in: processes)
        if tuis.contains(where: { !$0.openFilesReadable }) { return .unreadable }
        if processes.contains(where: { $0.comm == "codex" && !$0.describable && !$0.tty.isEmpty }) { return .unreadable }
        let claimants = exactClaimants(id, in: tuis)
        if claimants.count > 1 { return .many }
        guard let tui = claimants.first, !hints.movedOn.contains(tui.identity),
              !hints.occupied.contains(tui.identity), holdsOnlyRollout(of: id, in: tui.openFiles) else { return .none }
        return .one(tui)
    }

    /// Whether the open files include this thread's rollout and no other thread's. A rollout whose name
    /// carries no readable thread id counts as another's.
    static func holdsOnlyRollout(of id: String, in files: [String]) -> Bool {
        let id = id.lowercased()
        var holdsOwn = false
        for path in files {
            let name = (path as NSString).lastPathComponent.lowercased()
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { continue }
            let owner = String(name.dropLast(".jsonl".count).suffix(36))
            guard isUUID(owner), owner == id else { return false }
            holdsOwn = true
        }
        return holdsOwn
    }

    private static func exactJumpMatch(_ id: String, in tuis: [Proc], movedOn: Set<Identity>,
                                       sources: Sources) -> JumpMatch? {
        let exact = exactClaimants(id, in: tuis)
        if exact.count > 1 { return .ambiguous(exact.count) }
        guard let claimant = exact.first else { return nil }
        // A stale claim is not a wrong tab to pick but no tab to pick: say it could not be found.
        if movedOn.contains(claimant.identity) { return .ambiguous(1) }
        return .found(terminal(of: claimant, sources: sources), evidence: .exact)
    }

    static func distinctTUIs(in processes: [Proc]) -> [Proc] {
        var seen: Set<Identity> = []
        return processes.filter { isTUI($0) && seen.insert($0.identity).inserted }
    }

    private static func terminal(of tui: Proc, sources: Sources) -> Terminal {
        let env = sources.environment(tui.pid) ?? [:]
        let ancestors = ProcessTree.ancestors(of: tui.pid, parents: sources.parents())
        let bundle = ancestors.lazy.compactMap { sources.appBundle($0) }.first ?? env["__CFBundleIdentifier"]
        return Terminal(pid: tui.pid, tty: tui.tty, bundle: bundle,
                        env: env.filter { envKeys.contains($0.key) },
                        identity: tui.identity)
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
        /// Directory inference or conflicting evidence suggests a TUI could still hold the thread.
        /// Keep the row this sweep without changing its pin.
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
        /// Per thread that has no pin, the one TUI that is alone in its directories and names no
        /// other thread: the TUI a jump's lone-TUI guess would take. The store keeps the first one
        /// it sees, so a later stranger in the same directory is told apart from it.
        var loneTUI: [String: Identity] = [:]
    }

    /// One read of the process table, answered for every probe. Nil when the table could not be
    /// read, so a failed read never counts as every TUI having gone. A pinned thread is alive while
    /// that exact process (pid and start time) is listed, whatever its argv shows now; the
    /// heuristic is never run again for it, only exact proof (the thread resumed in a new TUI).
    /// An unpinned thread can also be matched by directory and start time.
    static func sweep(_ probes: [Probe], sources: Sources = .live) -> Sweep? {
        sources.processes().map { sweep(probes, processes: $0) }
    }

    /// `sweep(_:sources:)` over a process table that was already read, so one read can answer
    /// both the liveness check and the discovery of TUIs that have no row yet.
    static func sweep(_ probes: [Probe], processes: [Proc]) -> Sweep {
        let present = Set(processes.map(\.identity))
        let tuis = distinctTUIs(in: processes)
        // Global on purpose: a TUI whose cwd could not be read may be in any thread's directory, so
        // no thread's "only TUI in its directory" can be trusted while one exists. A TUI with a
        // known cwd elsewhere cannot change `onlyTUI`, so scoping this further would not help.
        let allCwdsKnown = tuis.allSatisfy { !$0.cwd.isEmpty }
        var verdicts: [String: Verdict] = [:]
        var sole: Set<String> = []
        var supersessionTUI: [String: Identity] = [:]
        var creators: [String: Identity] = [:]
        var earliestOutside: [String: Date] = [:]
        var loneTUI: [String: Identity] = [:]
        // The threads each TUI is known to hold, by a pin that is still listed or by its one exact claim.
        var holders: [Identity: Set<String>] = [:]
        for probe in probes {
            if let pin = probe.pinned, present.contains(pin) { holders[pin, default: []].insert(probe.id) }
            let claims = exactClaimants(probe.id.lowercased(), in: tuis)
            if claims.count == 1 { holders[claims[0].identity, default: []].insert(probe.id) }
        }
        for probe in probes {
            let claims = exactClaimants(probe.id.lowercased(), in: tuis)
            let (verdict, tied) = judge(probe, present: present, tuis: tuis, claims: claims)
            verdicts[probe.id] = verdict
            let directories = [probe.cwd] + probe.alsoIn
            let only = onlyTUI(inDirectories: directories, of: tuis)
            earliestOutside[probe.id] = tuis.filter { outside(directories, $0) }.map(\.started).min()
            if probe.pinned == nil, probe.origin == .cli, claims.isEmpty,
               let lone = loneCandidate(of: probe, in: tuis, holders: holders) { loneTUI[probe.id] = lone }
            // As the older thread, `only` is the whole question; as the newer one it must also be
            // the sole candidate on the machine (`hasTUI(outside:)`).
            var evidence: Identity?
            if claims.count == 1 {
                evidence = claims.first?.identity
            } else if claims.isEmpty, allCwdsKnown {
                evidence = only
            }
            let creator = probe.creator ?? (probe.fresh && claims.count < 2 ? soleCreator(in: directories, among: tuis) : nil)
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
                     earliestOutside: earliestOutside, loneTUI: loneTUI)
    }

    /// The TUI `jumpMatch` would take by the lone-TUI guess: the only one possibly in the thread's
    /// directories, with a readable directory, naming no other thread. A TUI that names another
    /// thread and is held by another probe's thread is that thread's own and does not count as a
    /// rival (the same rule as `JumpHints.occupied`).
    private static func loneCandidate(of probe: Probe, in tuis: [Proc], holders: [Identity: Set<String>]) -> Identity? {
        let id = probe.id.lowercased()
        let rivals = possiblyIn([probe.cwd] + probe.alsoIn, among: tuis).filter { tui in
            let heldByAnother = holders[tui.identity]?.contains { $0 != probe.id } == true
            return !(namesAnotherThread(than: id, in: tui) && heldByAnother)
        }
        guard rivals.count == 1, let tui = rivals.first, !tui.cwd.isEmpty, !namesAnotherThread(than: id, in: tui)
        else { return nil }
        return tui.identity
    }

    /// The verdict for one probe, and the process it is now tied to, if any.
    private static func judge(_ probe: Probe, present: Set<Identity>, tuis: [Proc], claims: [Proc]) -> (Verdict, Identity?) {
        if let pin = probe.pinned, present.contains(pin) { return (.alive, pin) }
        if claims.count > 1 { return (.seen, nil) }
        if let named = claims.first {
            return (.matched(named.identity, exact: true), named.identity)
        }
        if probe.pinned != nil { return (.gone, nil) }
        return livenessFromDirectory(probe, in: tuis)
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
    static func launchDirectory(of tui: Proc) -> String? {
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

    /// A unique known directory and start window can establish a pin. Older TUIs in the
    /// directory can keep a thread alive without establishing its identity.
    private static func livenessFromDirectory(_ probe: Probe, in tuis: [Proc]) -> (Verdict, Identity?) {
        let id = probe.id.lowercased()
        guard probe.origin == .cli, let created = creationTime(ofThread: id) else { return (.unmatched, nil) }
        let candidates = possiblyIn([probe.cwd] + probe.alsoIn, among: tuis).filter { !namesAnotherThread(than: id, in: $0) }
        let inWindow = startMatches(created, in: candidates)
        if inWindow.contains(where: { $0.cwd.isEmpty }) { return (.seen, nil) }
        if inWindow.count > 1 { return (.unmatched, nil) }
        if let only = inWindow.first { return (.matched(only.identity, exact: false), only.identity) }
        guard candidates.count == 1, candidates[0].started <= created.addingTimeInterval(livenessStartLimit) else {
            return (.unmatched, nil)
        }
        return (.seen, nil)
    }

    private static func startMatches(_ created: Date?, in candidates: [Proc]) -> [Proc] {
        guard let created else { return [] }
        let earliest = created.addingTimeInterval(-startWindow)
        let latest = created.addingTimeInterval(startSlack)
        return candidates.filter { $0.started >= earliest && $0.started <= latest }
    }

    /// Callers supply one record per process identity so each TUI has a single claim.
    private static func exactClaimants(_ id: String, in tuis: [Proc]) -> [Proc] {
        tuis.filter { claimsThread(id, in: $0) }
    }

    private static func claimsThread(_ id: String, in tui: Proc) -> Bool {
        namesThread(id, in: tui) || holdsRollout(tui, thread: id)
    }

    private static func namesThread(_ id: String, in tui: Proc) -> Bool {
        tui.argv.contains { $0.lowercased() == id }
    }

    private static func namesAnotherThread(than id: String, in tui: Proc) -> Bool {
        tui.argv.contains { names(otherThanThread: id, in: $0) }
    }

    /// An unreadable cwd could lie in any of the thread's directories.
    private static func possiblyIn(_ directories: [String], among tuis: [Proc]) -> [Proc] {
        let here = Set(directories.filter { !$0.isEmpty }.map(normalized))
        return tuis.filter { $0.cwd.isEmpty || here.contains(normalized($0.cwd)) }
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

    static func isUUID(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12]
            && parts.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isHexDigit } }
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
            guard ProcessTree.name(of: info) == "codex",
                  let startedExact = ProcessTree.kernelStartTime(of: info) else { return nil }
            let pid = info.kp_proc.p_pid
            let started = startedExact.date
            // A process with a terminal whose argv cannot be read keeps its terminal, so a stop can tell it
            // from the shared host that has none: it might be the real holder of a thread.
            let tty = ttyName(info)
            guard let tty, let argv = ProcessTree.arguments(of: pid) else {
                return Proc(pid: pid, tty: tty ?? "", started: started, argv: [], cwd: "", describable: false,
                            startedExact: startedExact)
            }
            let files = ProcessTree.checkedOpenFilePaths(of: pid)
            return Proc(pid: pid, tty: tty, started: started, argv: argv, cwd: ProcessTree.currentDirectory(of: pid) ?? "",
                        openFiles: files ?? ProcessTree.openFilePaths(of: pid), openFilesReadable: files != nil,
                        startedExact: startedExact)
        }
    }

    /// "ttys005" for the controlling terminal; nil when the process has none.
    private static func ttyName(_ info: kinfo_proc) -> String? {
        let name = SessionStop.deviceName(info.kp_eproc.e_tdev)
        return name.isEmpty ? nil : name
    }
}

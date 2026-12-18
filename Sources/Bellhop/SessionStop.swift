import AppKit
import BellhopSupport
import Darwin
import Foundation

// Stops one session's process: a termination request to one pid, and nothing else. The signal is
// sent in `SessionStopIO.live` and nowhere else in the app, and `scripts/check-banned.sh` fails on
// any other signal call in this file. Tests go through a fake `SessionStopIO` and signal nothing.

/// Whether a running process is an agent's own interactive program, from its command name and argv.
/// Pure, so the shapes are tested on fixture strings, hostile ones included.
///
/// The fixtures are the shapes `ps -o pid,comm,args -p <pid>` prints for a native install, a Node
/// install and a Codex TUI, written from what `CodexTerminals` and the hook already parse. Real
/// output from the owner's machine is an owner check (it has not been captured yet), so every rule
/// here errs toward refusing: a shape that is not listed is not stopped.
enum AgentProcess {
    /// Interpreters a Claude Code install can run under: `node <script>` for an npm install.
    private static let runtimes: Set<String> = ["node", "nodejs", "bun", "deno"]
    /// Never an agent, whatever argv says: a shell that merely mentions the agent's name.
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "nu", "pwsh", "elvish"]
    /// The CLI scripts inside the npm package.
    private static let claudeScripts: Set<String> = ["cli.js", "cli.mjs", "cli.cjs"]
    /// Claude invocations that are not a session: helpers and print mode.
    private static let claudeHelpers: Set<String> = [
        "mcp", "doctor", "update", "upgrade", "install", "config", "migrate-installer", "setup-token", "plugin",
        "plugins", "api-key", "-p", "--print",
    ]
    /// Codex invocations that are not the interactive TUI.
    private static let codexNonTUI: Set<String> = [
        "exec", "e", "review", "mcp", "mcp-server", "proto", "p", "sandbox", "debug", "apply", "a", "login",
        "logout", "cloud", "cloud-tasks", "app-server", "daemon", "completion", "features", "help",
        "generate-ts", "generate-json-schema", "responses-api-proxy", "stdio-to-uds",
    ]

    /// Whether the process is the given agent's own program (never a daemon or a helper).
    /// An agent Bellhop does not stop has no arm, so it never matches.
    static func matches(agent: AgentID, comm: String, argv: [String]) -> Bool {
        switch agent {
        case .claude: isClaude(comm: comm, argv: argv)
        case .codex: isCodexTUI(comm: comm, argv: argv)
        default: false
        }
    }

    /// An interactive Claude Code session, and only that. The command name and argv's first element
    /// must agree. Native: `claude`, or the versioned binary `.../claude/versions/<version>` and
    /// nothing under it. Under a runtime: the runtime's first non-option argument must be the package's
    /// CLI script (`.../@anthropic-ai/claude-code/cli.js`) or the npm shim `.../bin/claude`, and no
    /// helper subcommand or print flag may follow.
    static func isClaude(comm: String, argv: [String]) -> Bool {
        let name = baseName(comm)
        guard let first = argv.first, !name.isEmpty, !shells.contains(name), baseName(first) == name else { return false }
        var rest = Array(argv.dropFirst())
        if runtimes.contains(name) {
            guard let entry = rest.firstIndex(where: { !$0.hasPrefix("-") }), isClaudeEntry(rest[entry]) else { return false }
            rest = Array(rest.dropFirst(entry + 1))
        } else {
            guard name == "claude" || isVersionedBinary(first) else { return false }
        }
        return !rest.contains { claudeHelpers.contains($0) || $0.hasPrefix("--print=") }
    }

    /// A Codex TUI: the `codex` program with the same name in argv's first element, never a
    /// non-interactive subcommand, its app-server or its daemon (the terminal is the caller's check).
    static func isCodexTUI(comm: String, argv: [String]) -> Bool {
        guard baseName(comm) == "codex", let first = argv.first, baseName(first) == "codex" else { return false }
        return !argv.dropFirst().contains { codexNonTUI.contains($0) || $0.hasPrefix("--listen") }
    }

    private static func baseName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    /// Exactly `.../claude/versions/<version>`: the native install's binary.
    private static func isVersionedBinary(_ path: String) -> Bool {
        let parts = components(path)
        guard parts.count >= 3 else { return false }
        return parts[parts.count - 3] == "claude" && parts[parts.count - 2] == "versions" && !parts[parts.count - 1].isEmpty
    }

    /// The package's CLI script, or the shim npm puts in a `bin` folder.
    private static func isClaudeEntry(_ path: String) -> Bool {
        let parts = components(path)
        guard let last = parts.last else { return false }
        if last == "claude" { return parts.count >= 2 && parts[parts.count - 2] == "bin" }
        guard claudeScripts.contains(last), let at = parts.lastIndex(of: "claude-code"), at > 0 else { return false }
        return parts[at - 1] == "@anthropic-ai" && at == parts.count - 2
    }
}

/// One process as the identity check reads it. `argv` is nil when the kernel would not give it.
struct ProcessFacts: Equatable {
    var pid: Int32
    var comm: String
    var started: Date
    /// "ttys005" for the controlling terminal; empty when it has none.
    var tty: String
    var argv: [String]?
}

/// Everything identity resolution reads from the machine, so a test feeds a table of its own.
struct StopSources {
    /// One process by pid; nil when it is gone.
    var process: (Int32) -> ProcessFacts?
    var codex: CodexTerminals.Sources

    static let live = StopSources(process: { SessionStop.liveFacts(of: $0) }, codex: .live)
}

/// What a restart asks before it stops anything.
struct StopPreflightIO {
    var codexBinary: () -> URL?
    /// The status of asking whether Bellhop may send Terminal Apple events, without prompting.
    var automationStatus: () -> OSStatus

    static let live = StopPreflightIO(
        codexBinary: { Jumper.liveCodexBinary() },
        automationStatus: { SessionStop.liveAutomationStatus() }
    )
}

enum SessionStop {
    /// How often the poll looks for the exit, and how long it waits in all. Claude may run its
    /// session-end hook and shut down its MCP servers before it exits.
    static let pollInterval: TimeInterval = 0.25
    static let exitTimeout: TimeInterval = 8
    /// The target's start time and the later readings of it come from one kernel field, so only float
    /// rounding separates them.
    static let sameStartTolerance: TimeInterval = 0.001
    /// `errAEEventNotPermitted`: the owner turned Automation for Terminal off.
    static let automationDeniedStatus: OSStatus = -1743

    // MARK: Preflight

    /// The reason a restart could not finish, found before anything is stopped; nil when it can. A
    /// stop whose resume cannot work is the worst outcome, so the resume's needs are checked first.
    /// "Not determined" and "Terminal not running" pass: the system asks at resume time, and the
    /// owner can answer.
    static func preflight(session: AgentSession, io: StopPreflightIO) -> JumpIssue? {
        guard Jumper.validID(session.id) else { return .invalidSessionID }
        let agent = AgentID(rawValue: session.agent)
        guard agent == .claude || agent == .codex else { return .resumeUnsupported }
        if agent == .codex, io.codexBinary() == nil { return .codexCommandMissing }
        if io.automationStatus() == automationDeniedStatus { return .automationDenied }
        return nil
    }

    // MARK: The stop

    /// Stops the request's process, once, and says how it ended. `recheck` runs on the main thread,
    /// in the same turn as the signal, with the process that was resolved: it says whether the session
    /// is still idle, unchanged and still that process's; false is `refused(.changed)`. The process
    /// table is read off the main thread (`offMain`) and the outcome is delivered on it (`onMain`); a
    /// test passes both as direct calls. `hold` keeps the app awake from the click to the outcome, so
    /// App Nap cannot suspend it between the last check and the signal; it returns what ends the hold.
    /// Nothing here escalates: a process that does not exit is reported and left alone.
    static func stop(_ request: StopRequest, io: SessionStopIO, recheck: @escaping (StopTarget) -> Bool,
                     offMain: @escaping (@escaping () -> Void) -> Void = { work in
                         DispatchQueue.global(qos: .userInitiated).async { work() }
                     },
                     onMain: @escaping (@escaping () -> Void) -> Void = { work in
                         DispatchQueue.main.async { work() }
                     },
                     hold: () -> () -> Void = SessionStop.holdAwake,
                     completion: @escaping (StopOutcome) -> Void) {
        let release = hold()
        let finish: (StopOutcome) -> Void = { outcome in
            release()
            completion(outcome)
        }
        offMain {
            let resolution = io.resolve(request)
            onMain {
                switch resolution {
                case .refused(let reason): finish(.refused(reason))
                case .target(let target): sendTerm(to: target, io: io, recheck: recheck, completion: finish)
                }
            }
        }
    }

    /// Keeps the app out of App Nap while a stop is under way. It does not hold the Mac awake.
    static func holdAwake() -> () -> Void {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "Restarting an agent session")
        return { ProcessInfo.processInfo.endActivity(activity) }
    }

    /// Steps 3 to 6: look again, send the one request, wait for the exit.
    private static func sendTerm(to target: StopTarget, io: SessionStopIO, recheck: (StopTarget) -> Bool,
                                completion: @escaping (StopOutcome) -> Void) {
        guard recheck(target) else { return completion(.refused(.changed)) }
        // It exited between the table read and now: no signal, and the caller goes on to resume.
        guard io.isSame(target) else { return completion(.alreadyGone) }
        switch io.signalTerm(target) {
        case .gone: completion(.alreadyGone)
        case .denied: completion(.denied)
        case .sent: awaitExit(of: target, io: io, ticks: 0, completion: completion)
        }
    }

    /// Looks every `pollInterval` until the process is gone or `exitTimeout` has passed, counting
    /// ticks instead of reading a clock so a test steps time by hand. A reused pid reads as gone.
    private static func awaitExit(of target: StopTarget, io: SessionStopIO, ticks: Int,
                                  completion: @escaping (StopOutcome) -> Void) {
        io.after(pollInterval) {
            guard io.isSame(target) else { return completion(.exited) }
            let next = ticks + 1
            if Double(next) * pollInterval >= exitTimeout { return completion(.didNotExit) }
            awaitExit(of: target, io: io, ticks: next, completion: completion)
        }
    }

    // MARK: Identity

    /// The one process that is provably the request's, or a refusal. Reads `sources` and nothing
    /// else, and signals nothing. A guess never qualifies: every failure is `unverified`. `ownPID` is
    /// Bellhop's own process, which is never a target.
    static func resolve(_ request: StopRequest, sources: StopSources, ownPID: Int32 = getpid()) -> StopResolution {
        switch request.agent {
        case .claude: return resolveClaude(request, sources: sources, ownPID: ownPID)
        case .codex: return resolveCodex(request, sources: sources, ownPID: ownPID)
        default: return .refused(.unverified)
        }
    }

    /// The pid and start time the hook recorded, the agent's own program, and the session's terminal.
    private static func resolveClaude(_ request: StopRequest, sources: StopSources, ownPID: Int32) -> StopResolution {
        guard mayTerm(request.pid, own: ownPID), let recorded = request.pidStart, let tty = request.tty,
              let facts = sources.process(request.pid), facts.pid == request.pid, let argv = facts.argv,
              abs(facts.started.timeIntervalSince(recorded)) <= Liveness.startTolerance,
              AgentProcess.matches(agent: .claude, comm: facts.comm, argv: argv),
              sameTTY(facts.tty, tty)
        else { return .refused(.unverified) }
        return .target(StopTarget(pid: facts.pid, started: facts.started, comm: facts.comm, tty: facts.tty))
    }

    /// The one TUI that provably holds the thread (`CodexTerminals.exactTUI`: its rollout open, or the
    /// store's pin on it), is the pin when the row has one, and is the bound pid and terminal when the
    /// row is bound. Then the kernel is asked about that pid, and the target takes its start time from
    /// that answer, so the later checks compare like with like.
    private static func resolveCodex(_ request: StopRequest, sources: StopSources, ownPID: Int32) -> StopResolution {
        guard let thread = request.thread, CodexTerminals.isUUID(thread),
              case .one(let tui) = CodexTerminals.exactTUI(threadID: thread, hints: request.hints, pin: request.pin,
                                                          sources: sources.codex),
              mayTerm(tui.pid, own: ownPID), request.pin == nil || request.pin == tui.identity,
              AgentProcess.matches(agent: .codex, comm: tui.comm, argv: tui.argv)
        else { return .refused(.unverified) }
        if request.tuiBound {
            guard request.pin == tui.identity, request.pid == tui.pid, let tty = request.tty, sameTTY(tui.tty, tty)
            else { return .refused(.unverified) }
        }
        guard let facts = sources.process(tui.pid), facts.pid == tui.pid, let argv = facts.argv,
              abs(facts.started.timeIntervalSince(tui.started)) <= Liveness.startTolerance,
              AgentProcess.matches(agent: .codex, comm: facts.comm, argv: argv), sameTTY(facts.tty, tui.tty)
        else { return .refused(.unverified) }
        return .target(StopTarget(pid: facts.pid, started: facts.started, comm: facts.comm, tty: facts.tty))
    }

    /// A pid that may be the target of a stop: an ordinary other process, never 0 or a negative number
    /// (a process group, or everything), 1, or Bellhop itself.
    static func mayTerm(_ pid: Int32, own: Int32 = getpid()) -> Bool { pid > 1 && pid != own }

    /// A real terminal device name: "ttys005" or "/dev/ttys005". The "?", "??" and "-" that stand for
    /// no terminal, and an empty name, are never one, so two processes without a terminal never match.
    static func ttyName(_ tty: String) -> String? {
        let name = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
        guard name.hasPrefix("tty"), name.count > 3,
              name.dropFirst(3).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return name
    }

    private static func sameTTY(_ a: String, _ b: String) -> Bool {
        guard let left = ttyName(a), let right = ttyName(b) else { return false }
        return left == right
    }

    // MARK: The machine

    /// What the kernel said about one pid.
    enum KernelLookup {
        case found(kinfo_proc)
        /// There is no such process.
        case gone
        /// The read itself failed, or came back short: it says nothing about the process.
        case failed
    }

    static func readKernel(_ pid: Int32) -> KernelLookup {
        guard pid > 0 else { return .gone }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return .failed }
        if size == 0 { return .gone }
        guard size == MemoryLayout<kinfo_proc>.stride else { return .failed }
        return info.kp_proc.p_pid == pid ? .found(info) : .gone
    }

    private static func startTime(_ info: kinfo_proc) -> Date {
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }

    /// The name of a terminal device, from a buffer of its own: `devname` keeps one for the whole
    /// process, and this runs off the main thread. Empty for no terminal.
    private static func deviceName(_ dev: dev_t) -> String {
        guard dev != -1 else { return "" }
        var buffer = [CChar](repeating: 0, count: 64)
        guard devname_r(dev, mode_t(S_IFCHR), &buffer, Int32(buffer.count)) != nil else { return "" }
        return String(cString: buffer)
    }

    /// The process as the kernel shows it now, with its argv read between two readings of the process
    /// itself: a process that was replaced while argv was read is not returned. Another user's
    /// process and a zombie are not either.
    static func liveFacts(of pid: Int32, read: (Int32) -> KernelLookup = SessionStop.readKernel,
                          arguments: (Int32) -> [String]? = { ProcessTree.arguments(of: $0) },
                          uid: uid_t = getuid()) -> ProcessFacts? {
        guard case .found(let info) = read(pid), info.kp_proc.p_stat != SZOMB, info.kp_eproc.e_ucred.cr_uid == uid
        else { return nil }
        let argv = arguments(pid)
        guard case .found(let again) = read(pid), startTime(again) == startTime(info),
              ProcessTree.name(of: again) == ProcessTree.name(of: info) else { return nil }
        return ProcessFacts(pid: pid, comm: ProcessTree.name(of: info), started: startTime(info),
                            tty: deviceName(info.kp_eproc.e_tdev), argv: argv)
    }

    /// What one last look at the target says.
    enum Gate: Equatable {
        /// The same process: pid, start time, command name and terminal all agree.
        case same
        /// Not running, or running as another process (a reused pid), or an exited process the parent
        /// has not yet reaped.
        case gone
        /// Something is there that cannot be told to be the target: the read failed, or the pid now
        /// shows another command or terminal, or belongs to another user.
        case unsure
    }

    static func gate(_ target: StopTarget, _ lookup: KernelLookup, uid: uid_t = getuid()) -> Gate {
        switch lookup {
        case .gone: return .gone
        case .failed: return .unsure
        case .found(let info):
            if info.kp_proc.p_stat == SZOMB { return .gone }
            if abs(startTime(info).timeIntervalSince(target.started)) > sameStartTolerance { return .gone }
            guard info.kp_eproc.e_ucred.cr_uid == uid else { return .unsure }
            if !target.comm.isEmpty, ProcessTree.name(of: info) != target.comm { return .unsure }
            if !target.tty.isEmpty, deviceName(info.kp_eproc.e_tdev) != target.tty { return .unsure }
            return .same
        }
    }

    /// Whether the target is still running. Only a process that is certainly gone reads as not: a
    /// reading that fails or cannot be matched keeps the wait going, never a resume.
    static func liveIsSame(_ target: StopTarget, read: (Int32) -> KernelLookup = SessionStop.readKernel) -> Bool {
        gate(target, read(target.pid)) != .gone
    }

    enum SignalDecision: Equatable {
        case send
        /// Already gone: nothing to send, and the caller goes on.
        case gone
        case refuse
    }

    /// The last look before the signal, and the only thing that can say yes: an ordinary other process
    /// that is still the target. Pure over its lookup, so a test can ask it about any pid without sending
    /// anything.
    static func decide(_ target: StopTarget, read: (Int32) -> KernelLookup = SessionStop.readKernel,
                       own: Int32 = getpid()) -> SignalDecision {
        guard mayTerm(target.pid, own: own) else { return .refuse }
        switch gate(target, read(target.pid)) {
        case .same: return .send
        case .gone: return .gone
        case .unsure: return .refuse
        }
    }

    /// The one request: decide, then a single termination request to the one pid.
    static func liveSignal(_ target: StopTarget) -> SignalResult {
        switch decide(target) {
        case .gone: return .gone
        case .refuse: return .denied
        case .send: break
        }
        let pid = target.pid
        if kill(pid, SIGTERM) == 0 { return .sent }
        return errno == ESRCH ? .gone : .denied
    }

    /// Asks the system, without prompting, whether Bellhop may send Terminal Apple events. The
    /// status is noErr when allowed, -1743 when denied, -1744 when not yet asked and -600 when
    /// Terminal is not running.
    static func liveAutomationStatus() -> OSStatus {
        let descriptor = NSAppleEventDescriptor(bundleIdentifier: Jumper.terminalBundle)
        // The call reads the descriptor's storage, which lives only as long as the descriptor.
        return withExtendedLifetime(descriptor) {
            guard let target = descriptor.aeDesc else { return noErr }
            return AEDeterminePermissionToAutomateTarget(target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)
        }
    }
}

extension SessionStopIO {
    /// The live seam: the process table read, the one signal and the poll's identity check.
    static let live = SessionStopIO(
        resolve: { SessionStop.resolve($0, sources: .live) },
        signalTerm: { SessionStop.liveSignal($0) },
        isSame: { SessionStop.liveIsSame($0) },
        after: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    )
}

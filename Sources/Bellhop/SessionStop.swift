import AppKit
import BellhopSupport
import Darwin
import Foundation

// Stops one session's process: a termination request to one pid, and nothing else. The signal is
// sent in `SessionStopIO.live` and nowhere else in the app, and `scripts/check-banned.sh` fails on
// any other signal call in this file. Tests go through a fake `SessionStopIO` and signal nothing.

/// Whether a running process is an agent's own, from its command name and argv. Pure, so the
/// shapes are tested on fixture strings.
///
/// The fixtures are the shapes `ps -o pid,comm,args -p <pid>` prints for a native install, a Node
/// install and a Codex TUI, written from what `CodexTerminals` and the hook already parse. Real
/// output from the owner's machine is an owner check (it has not been captured yet).
enum AgentProcess {
    /// Interpreters a Claude Code install can run under: `node <script>` for an npm install.
    private static let runtimes: Set<String> = ["node", "nodejs", "bun", "deno"]
    /// Never an agent, whatever argv says: a shell that merely mentions the agent's name.
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh"]

    /// Whether the process is the given agent's own program (never a daemon or a helper).
    /// An agent Bellhop does not stop has no arm, so it never matches.
    static func matches(agent: AgentID, comm: String, argv: [String]) -> Bool {
        switch agent {
        case .claude: isClaude(comm: comm, argv: argv)
        case .codex: isCodexTUI(comm: comm, argv: argv)
        default: false
        }
    }

    /// Claude Code, native or under a Node runtime. A native install can show a version number as
    /// its command name, so argv's first element counts too: `claude`, or the versioned binary's
    /// path (`.../claude/versions/<version>`). A Node install runs a script named `claude`, or one
    /// inside the `@anthropic-ai/claude-code` package.
    static func isClaude(comm: String, argv: [String]) -> Bool {
        let name = baseName(comm)
        guard !shells.contains(name), let first = argv.first else { return false }
        if name == "claude" || baseName(first) == "claude" || inNativeInstall(first) { return true }
        guard runtimes.contains(name) || runtimes.contains(baseName(first)) else { return false }
        return argv.dropFirst().prefix(2).contains { baseName($0) == "claude" || inClaudePackage($0) }
    }

    /// A Codex TUI: the `codex` program, never its app-server or daemon (the same rule as
    /// `CodexTerminals.isTUI`, without the terminal, which the caller checks).
    static func isCodexTUI(comm: String, argv: [String]) -> Bool {
        guard baseName(comm) == "codex", !argv.isEmpty else { return false }
        return !argv.contains { $0 == "app-server" || $0 == "daemon" || $0.hasPrefix("--listen") }
    }

    private static func baseName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// A path inside the native install's folder: `.../claude/versions/<version>`.
    private static func inNativeInstall(_ arg: String) -> Bool {
        let parts = arg.split(separator: "/").map(String.init)
        guard let at = parts.firstIndex(of: "claude") else { return false }
        return parts.dropFirst(at + 1).first == "versions" && parts.count > at + 2
    }

    /// A path through the npm package: `.../@anthropic-ai/claude-code/...`.
    private static func inClaudePackage(_ arg: String) -> Bool {
        let parts = arg.split(separator: "/").map(String.init)
        guard let at = parts.firstIndex(of: "@anthropic-ai") else { return false }
        return parts.dropFirst(at + 1).first == "claude-code"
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
    /// A reading of a start time the kernel gave twice differs only by float rounding.
    private static let sameStartTolerance: TimeInterval = 0.001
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

    /// Stops the request's process, once, and says how it ended. `recheck` runs on the main
    /// thread, in the same turn as the signal, and says whether the session is still idle and
    /// unchanged; false is `refused(.changed)`. The process table is read off the main thread
    /// (`offMain`) and the outcome is delivered on it (`onMain`); a test passes both as direct calls.
    /// Nothing here escalates: a process that does not exit is reported and left alone.
    static func stop(_ request: StopRequest, io: SessionStopIO, recheck: @escaping () -> Bool,
                     offMain: @escaping (@escaping () -> Void) -> Void = { work in
                         DispatchQueue.global(qos: .userInitiated).async { work() }
                     },
                     onMain: @escaping (@escaping () -> Void) -> Void = { work in
                         DispatchQueue.main.async { work() }
                     },
                     completion: @escaping (StopOutcome) -> Void) {
        offMain {
            let resolution = io.resolve(request)
            onMain {
                switch resolution {
                case .refused(let reason): completion(.refused(reason))
                case .target(let target): sendTerm(to: target, io: io, recheck: recheck, completion: completion)
                }
            }
        }
    }

    /// Steps 3 to 6: look again, send the one request, wait for the exit.
    private static func sendTerm(to target: StopTarget, io: SessionStopIO, recheck: () -> Bool,
                                completion: @escaping (StopOutcome) -> Void) {
        guard recheck() else { return completion(.refused(.changed)) }
        // It exited between the table read and now: no signal, and the caller goes on to resume.
        guard io.isSame(target) else { return completion(.alreadyGone) }
        switch io.signalTerm(target.pid) {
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
    /// else, and signals nothing. A guess never qualifies: every failure is `unverified`.
    static func resolve(_ request: StopRequest, sources: StopSources) -> StopResolution {
        switch request.agent {
        case .claude: return resolveClaude(request, sources: sources)
        case .codex: return resolveCodex(request, sources: sources)
        default: return .refused(.unverified)
        }
    }

    /// The pid and start time the hook recorded, the agent's own program, and the session's terminal.
    private static func resolveClaude(_ request: StopRequest, sources: StopSources) -> StopResolution {
        guard request.pid > 0, let recorded = request.pidStart, let tty = request.tty, !tty.isEmpty,
              let facts = sources.process(request.pid), facts.pid == request.pid, let argv = facts.argv,
              abs(facts.started.timeIntervalSince(recorded)) <= Liveness.startTolerance,
              AgentProcess.matches(agent: .claude, comm: facts.comm, argv: argv),
              sameTTY(facts.tty, tty)
        else { return .refused(.unverified) }
        return .target(StopTarget(pid: facts.pid, started: facts.started))
    }

    /// The one TUI that provably holds the thread (`CodexTerminals.exactTUI`), and agrees with
    /// what the store pinned and bound.
    private static func resolveCodex(_ request: StopRequest, sources: StopSources) -> StopResolution {
        guard let thread = request.thread, !thread.isEmpty,
              case .one(let tui) = CodexTerminals.exactTUI(threadID: thread, hints: request.hints, sources: sources.codex),
              AgentProcess.matches(agent: .codex, comm: tui.comm, argv: tui.argv),
              request.pin.map({ $0 == tui.identity }) ?? true
        else { return .refused(.unverified) }
        if request.tuiBound {
            guard let tty = request.tty, sameTTY(tui.tty, tty), request.pid <= 0 || request.pid == tui.pid
            else { return .refused(.unverified) }
        }
        return .target(StopTarget(pid: tui.pid, started: tui.started))
    }

    /// Compares "ttys005" with "/dev/ttys005" and the like. An empty terminal never matches.
    private static func sameTTY(_ a: String, _ b: String) -> Bool {
        func name(_ s: String) -> String { s.hasPrefix("/dev/") ? String(s.dropFirst(5)) : s }
        return !name(a).isEmpty && name(a) == name(b)
    }

    // MARK: The machine

    /// The kernel's record of one pid, nil when there is none.
    private static func kernelInfo(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else {
            return nil
        }
        return info
    }

    private static func startTime(_ info: kinfo_proc) -> Date {
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }

    static func liveFacts(of pid: Int32) -> ProcessFacts? {
        guard let info = kernelInfo(pid), info.kp_proc.p_stat != SZOMB else { return nil }
        let dev = info.kp_eproc.e_tdev
        let tty = dev == -1 ? "" : devname(dev, mode_t(S_IFCHR)).map { String(cString: $0) } ?? ""
        return ProcessFacts(pid: pid, comm: ProcessTree.name(of: info), started: startTime(info), tty: tty,
                            argv: ProcessTree.arguments(of: pid))
    }

    /// Whether the target is still running. A process that has exited but not been reaped by its
    /// parent still has a table entry, and counts as gone.
    static func liveIsSame(_ target: StopTarget) -> Bool {
        guard let info = kernelInfo(target.pid), info.kp_proc.p_stat != SZOMB else { return false }
        return abs(startTime(info).timeIntervalSince(target.started)) <= sameStartTolerance
    }

    /// Asks the system, without prompting, whether Bellhop may send Terminal Apple events. The
    /// status is noErr when allowed, -1743 when denied, -1744 when not yet asked and -600 when
    /// Terminal is not running.
    static func liveAutomationStatus() -> OSStatus {
        guard let target = NSAppleEventDescriptor(bundleIdentifier: Jumper.terminalBundle).aeDesc else { return noErr }
        return AEDeterminePermissionToAutomateTarget(target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)
    }
}

extension SessionStopIO {
    /// The only place in the app that signals a process. The one request is a termination request,
    /// and a pid that is not an ordinary other process of the owner's (0, 1, negative or Bellhop
    /// itself) is refused before it can name a process group or everything.
    static let live = SessionStopIO(
        resolve: { SessionStop.resolve($0, sources: .live) },
        signalTerm: { pid in
            guard pid > 1, pid != getpid() else { return .denied }
            if kill(pid, SIGTERM) == 0 { return .sent }
            return errno == ESRCH ? .gone : .denied
        },
        isSame: { SessionStop.liveIsSame($0) },
        after: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    )
}

import AppKit
import BellhopSupport
import Darwin
import Foundation
import os

// Stops one session's process: one termination request to one pid. `SessionStop.liveSignal` is the only
// place in the app that sends it, `scripts/check-banned.sh` fails on any other signal call it recognises in
// this file, and tests use a fake `SessionStopIO` that signals nothing.

/// Whether a process is an agent's own interactive program. The command name proves nothing: a native Claude
/// Code install shows its version (`2.1.339`), and its helpers share that name with another argv[0]. So the
/// kernel's resolved path says which program it is and argv whether it is a session. The Node or Bun install
/// and Codex TUI shapes are documented ones, not captured, so every rule errs toward refusing.
enum AgentProcess {
    /// Interpreters a Claude Code install can run under: `node <script>` for an npm install.
    private static let runtimes: Set<String> = ["node", "nodejs", "bun", "deno"]
    /// Never an agent, whatever argv says: a shell that merely mentions the agent's name.
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "nu", "pwsh", "elvish"]
    /// The CLI scripts inside the npm package.
    private static let claudeScripts: Set<String> = ["cli.js", "cli.mjs", "cli.cjs"]
    /// Homebrew Cask release binaries have longer names, but the process list only includes processes whose
    /// kernel name is `codex`, so no other name can be reached and none is accepted.
    private static let codexBinaries: Set<String> = ["codex"]
    /// Claude subcommands that are not a session.
    private static let claudeSubcommands: Set<String> = [
        "mcp", "doctor", "update", "upgrade", "install", "config", "migrate-installer", "setup-token", "plugin",
        "plugins", "api-key",
    ]
    /// Claude options that take the next argument as their value.
    private static let claudeValueFlags: Set<String> = [
        "--model", "--resume", "-r", "--session-id", "--add-dir", "--allowedTools", "--allowed-tools",
        "--disallowedTools", "--disallowed-tools", "--append-system-prompt", "--system-prompt", "--settings",
        "--mcp-config", "--effort", "--fallback-model", "--output-format", "--input-format", "--agent", "--agents",
        "--name", "-n", "--max-turns", "--plugin-dir", "--setting-sources", "--betas", "--permission-prompt-tool",
    ]
    /// Codex subcommands that are not the interactive TUI. `resume` and `fork` are the TUI's own.
    private static let codexSubcommands: Set<String> = [
        "exec", "e", "review", "mcp", "proto", "p", "sandbox", "debug", "apply", "a", "login", "logout", "cloud",
        "cloud-tasks", "completion", "features", "help", "generate-ts", "generate-json-schema",
        "responses-api-proxy", "stdio-to-uds",
    ]
    /// Codex options that take the next argument as their value.
    private static let codexValueFlags: Set<String> = [
        "-c", "--config", "-m", "--model", "-p", "--profile", "-C", "--cd", "-s", "--sandbox", "-a",
        "--ask-for-approval", "-i", "--image", "--local-provider", "--add-dir", "--color",
    ]

    /// Whether the process is the given agent's own program (never a daemon or a helper).
    /// An agent Bellhop does not stop has no arm, so it never matches.
    static func matches(agent: AgentID, comm: String, path: String, argv: [String], tty: String) -> Bool {
        switch agent {
        case .claude: isClaude(comm: comm, path: path, argv: argv, tty: tty)
        case .codex: isCodexTUI(path: path, argv: argv, tty: tty)
        default: false
        }
    }

    /// An interactive Claude Code session on a real terminal, never a shell, helper or print run. Native:
    /// path `.../claude/versions/<version>` and argv[0] `claude`. Under a runtime: the path is the runtime,
    /// and argv shows the package's CLI script or the npm shim `.../bin/claude`, or the process title is
    /// `claude`.
    static func isClaude(comm: String, path: String, argv: [String], tty: String) -> Bool {
        guard SessionStop.ttyName(tty) != nil, let first = argv.first, !path.isEmpty else { return false }
        let exe = baseName(path)
        guard !shells.contains(exe), !shells.contains(baseName(comm)) else { return false }
        var rest = Array(argv.dropFirst())
        if isVersionedBinary(path) {
            guard baseName(first) == "claude" else { return false }
        } else {
            guard runtimes.contains(exe) else { return false }
            if baseName(first) != "claude" {
                guard baseName(first) == exe,
                      let entry = rest.firstIndex(where: { !$0.hasPrefix("-") }), isClaudeEntry(rest[entry])
                else { return false }
                rest = Array(rest.dropFirst(entry + 1))
            }
        }
        if rest.contains(where: isNonInteractiveFlag) { return false }
        return !hasSubcommand(rest, valueFlags: claudeValueFlags, subcommands: claudeSubcommands)
    }

    /// Options that make a run headless or an SDK host: print mode (also inside combined short options such
    /// as `-cp`), the stream formats and the SDK url.
    private static func isNonInteractiveFlag(_ arg: String) -> Bool {
        let longOnes = ["--print", "--input-format", "--output-format", "--sdk-url"]
        if longOnes.contains(arg) || longOnes.contains(where: { arg.hasPrefix($0 + "=") }) { return true }
        return arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.count > 1 && arg.dropFirst().contains("p")
    }

    /// A Codex TUI: on a real terminal, the Codex binary by its resolved path and in argv[0], never a
    /// non-interactive subcommand, its app-server, its MCP server or its daemon.
    static func isCodexTUI(path: String, argv: [String], tty: String) -> Bool {
        guard SessionStop.ttyName(tty) != nil, codexBinaries.contains(baseName(path)), let first = argv.first,
              codexBinaries.contains(baseName(first)) else { return false }
        let rest = Array(argv.dropFirst())
        if rest.contains(where: { $0 == "app-server" || $0 == "daemon" || $0 == "mcp-server" || $0.hasPrefix("--listen") }) {
            return false
        }
        return !hasSubcommand(rest, valueFlags: codexValueFlags, subcommands: codexSubcommands)
    }

    /// A subcommand is the first argument that is neither an option nor an option's value, so the
    /// `debug` in `--profile debug` is not one. An unknown option's value cannot be told from a subcommand, so
    /// after an unknown option a later subcommand word counts too.
    private static func hasSubcommand(_ args: [String], valueFlags: Set<String>, subcommands: Set<String>) -> Bool {
        var skipNext = false
        var unknownOption = false
        var sawPositional = false
        for arg in args {
            if skipNext {
                skipNext = false
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                if valueFlags.contains(arg) { skipNext = true } else if !arg.contains("=") { unknownOption = true }
                continue
            }
            if (!sawPositional || unknownOption) && subcommands.contains(arg) { return true }
            sawPositional = true
        }
        return false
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
    /// The executable the kernel resolved the process to (`proc_pidpath`); empty when it would not say.
    var path: String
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

    /// Why a restart could not finish, or nil. The resume's needs are checked before anything is stopped,
    /// since a stop with no resume is the worst outcome. "Not determined" and "Terminal not running" pass:
    /// the system asks at resume time, and the owner can answer.
    static func preflight(session: AgentSession, io: StopPreflightIO) -> JumpIssue? {
        guard Jumper.validID(session.id) else { return .invalidSessionID }
        let agent = AgentID(rawValue: session.agent)
        guard agent == .claude || agent == .codex else { return .resumeUnsupported }
        if agent == .codex, io.codexBinary() == nil { return .codexCommandMissing }
        if io.automationStatus() == automationDeniedStatus { return .automationDenied }
        return nil
    }

    // MARK: The stop

    /// Stops the request's process, once. The process table is read off the main thread (`offMain`) and the
    /// outcome is delivered on it (`onMain`). A test passes both as direct calls.
    ///
    /// `recheck` says whether the session is still idle, unchanged and still the resolved process's. False
    /// is `refused(.changed)`. It is synchronous and shares one `onMain` block with the identity look and
    /// the signal, with no hop between, so the session cannot change after its answer.
    ///
    /// `hold` keeps the app awake from click to outcome, so App Nap cannot suspend it between the last check
    /// and the signal, and returns what ends the hold. Nothing here escalates: a process that does not exit
    /// is reported and left alone. `log` gets every attempt and outcome, by session prefix, program kind, pid
    /// and result only.
    static func stop(_ request: StopRequest, io: SessionStopIO, recheck: @escaping (StopTarget) -> Bool,
                     offMain: @escaping (@escaping () -> Void) -> Void = { work in
                         DispatchQueue.global(qos: .userInitiated).async { work() }
                     },
                     onMain: @escaping (@escaping () -> Void) -> Void = { work in
                         DispatchQueue.main.async { work() }
                     },
                     hold: () -> () -> Void = SessionStop.holdAwake,
                     log: @escaping (String) -> Void = SessionStopLog.notice,
                     completion: @escaping (StopOutcome) -> Void) {
        let release = hold()
        log(SessionStopLog.attempt(request))
        let finish: (StopOutcome) -> Void = { outcome in
            release()
            log(SessionStopLog.result(request, outcome))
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

    private static func sendTerm(to target: StopTarget, io: SessionStopIO, recheck: (StopTarget) -> Bool,
                                completion: @escaping (StopOutcome) -> Void) {
        guard recheck(target) else { return completion(.refused(.changed)) }
        // It exited between the table read and now: no signal, and the caller goes on to resume.
        guard io.isSame(target) else { return completion(.alreadyGone) }
        switch io.signalTerm(target) {
        case .gone: completion(.alreadyGone)
        case .denied: completion(.denied)
        case .refused: completion(.refused(.unverified))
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

    /// The one process provably the request's, or a refusal. Reads only `sources` and signals nothing. A
    /// guess never qualifies: every failure is `unverified`. `ownPID` (Bellhop) is never a target.
    static func resolve(_ request: StopRequest, sources: StopSources, ownPID: Int32 = getpid()) -> StopResolution {
        switch request.agent {
        case .claude: return resolveClaude(request, sources: sources, ownPID: ownPID)
        case .codex: return resolveCodex(request, sources: sources, ownPID: ownPID)
        default: return .refused(.unverified)
        }
    }

    /// The pid and start time the hook recorded, the agent's own program, and the session's terminal.
    private static func resolveClaude(_ request: StopRequest, sources: StopSources, ownPID: Int32) -> StopResolution {
        guard request.entrypoint == nil || request.entrypoint == "cli" else { return .refused(.unverified) }
        guard mayTerm(request.pid, own: ownPID), let recorded = request.pidStart, let tty = request.tty,
              let facts = sources.process(request.pid), facts.pid == request.pid, let argv = facts.argv,
              abs(facts.started.timeIntervalSince(recorded)) <= Liveness.startTolerance,
              AgentProcess.matches(agent: .claude, comm: facts.comm, path: facts.path, argv: argv, tty: facts.tty),
              sameTTY(facts.tty, tty)
        else { return .refused(.unverified) }
        return .target(StopTarget(pid: facts.pid, started: facts.started, comm: facts.comm, tty: facts.tty,
                                  path: facts.path, proof: .claude))
    }

    /// The TUI must hold the thread right now (`CodexTerminals.exactTUI`: rollout open, no other possible
    /// holder, not another row's or moved on), be the row's pin if it has one, and be the bound pid and
    /// terminal if the row is bound. The target takes its start time from the kernel's answer for that pid,
    /// so later checks compare like with like, and carries the thread, which is proved again at the signal.
    private static func resolveCodex(_ request: StopRequest, sources: StopSources, ownPID: Int32) -> StopResolution {
        guard let thread = request.thread, CodexTerminals.isUUID(thread),
              case .one(let tui) = CodexTerminals.exactTUI(threadID: thread, hints: request.hints, sources: sources.codex),
              mayTerm(tui.pid, own: ownPID), request.pin == nil || request.pin == tui.identity
        else { return .refused(.unverified) }
        if request.tuiBound {
            guard request.pin == tui.identity, request.pid == tui.pid, let tty = request.tty, sameTTY(tui.tty, tty)
            else { return .refused(.unverified) }
        }
        guard let facts = sources.process(tui.pid), facts.pid == tui.pid, let argv = facts.argv,
              abs(facts.started.timeIntervalSince(tui.started)) <= Liveness.startTolerance,
              AgentProcess.matches(agent: .codex, comm: facts.comm, path: facts.path, argv: argv, tty: facts.tty),
              sameTTY(facts.tty, tui.tty)
        else { return .refused(.unverified) }
        return .target(StopTarget(pid: facts.pid, started: facts.started, comm: facts.comm, tty: facts.tty,
                                  path: facts.path, proof: .codex(thread: thread.lowercased())))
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
    static func deviceName(_ dev: dev_t) -> String {
        guard dev != -1 else { return "" }
        var buffer = [CChar](repeating: 0, count: 64)
        guard devname_r(dev, mode_t(S_IFCHR), &buffer, Int32(buffer.count)) != nil else { return "" }
        return String(cString: buffer)
    }

    /// The executable the kernel resolved a pid to (`proc_pidpath`), nil when it will not say.
    static func processPath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    /// The process as the kernel shows it now. argv and path are read between two readings of the process,
    /// so one replaced meanwhile is not returned. Nor is another user's process or a zombie.
    static func liveFacts(of pid: Int32, read: (Int32) -> KernelLookup = SessionStop.readKernel,
                          arguments: (Int32) -> [String]? = { ProcessTree.arguments(of: $0) },
                          path: (Int32) -> String? = SessionStop.processPath,
                          uid: uid_t = getuid()) -> ProcessFacts? {
        guard case .found(let info) = read(pid), info.kp_proc.p_stat != SZOMB, info.kp_eproc.e_ucred.cr_uid == uid
        else { return nil }
        let argv = arguments(pid)
        let executable = path(pid) ?? ""
        guard case .found(let again) = read(pid), startTime(again) == startTime(info),
              ProcessTree.name(of: again) == ProcessTree.name(of: info) else { return nil }
        return ProcessFacts(pid: pid, comm: ProcessTree.name(of: info), path: executable, started: startTime(info),
                            tty: deviceName(info.kp_eproc.e_tdev), argv: argv)
    }

    /// What one last look at the target says.
    enum Gate: Equatable {
        /// The same process: pid, start time, user, command name, terminal and executable path all agree.
        case same
        /// Not running, or running as another process (a reused pid), or an exited process the parent
        /// has not yet reaped.
        case gone
        /// Something is there, but Bellhop cannot tell that it is the target: the read failed, or the pid now shows
        /// another command, terminal, path or user, or the target has no command name, path or real terminal
        /// on record.
        case unsure
    }

    static func gate(_ target: StopTarget, _ lookup: KernelLookup, uid: uid_t = getuid(),
                     ttyOf: (dev_t) -> String = SessionStop.deviceName,
                     pathOf: (Int32) -> String? = SessionStop.processPath) -> Gate {
        switch lookup {
        case .gone: return .gone
        case .failed: return .unsure
        case .found(let info):
            if info.kp_proc.p_stat == SZOMB { return .gone }
            if abs(startTime(info).timeIntervalSince(target.started)) > sameStartTolerance { return .gone }
            guard info.kp_eproc.e_ucred.cr_uid == uid, !target.comm.isEmpty, !target.path.isEmpty,
                  ttyName(target.tty) != nil, ProcessTree.name(of: info) == target.comm,
                  ttyOf(info.kp_eproc.e_tdev) == target.tty, pathOf(target.pid) == target.path
            else { return .unsure }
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
    /// that is still the target and, for a Codex TUI, still holds that thread's rollout and no other.
    /// Pure over its lookups, so a test can ask it about any pid without sending anything.
    static func decide(_ target: StopTarget, read: (Int32) -> KernelLookup = SessionStop.readKernel,
                       ttyOf: (dev_t) -> String = SessionStop.deviceName,
                       pathOf: (Int32) -> String? = SessionStop.processPath,
                       openFiles: (Int32) -> [String]? = { ProcessTree.checkedOpenFilePaths(of: $0) },
                       own: Int32 = getpid()) -> SignalDecision {
        guard mayTerm(target.pid, own: own) else { return .refuse }
        switch gate(target, read(target.pid), ttyOf: ttyOf, pathOf: pathOf) {
        case .gone: return .gone
        case .unsure: return .refuse
        case .same: break
        }
        switch target.proof {
        case .claude: break
        case .codex(let thread):
            guard let files = openFiles(target.pid), CodexTerminals.holdsOnlyRollout(of: thread, in: files) else { return .refuse }
        }
        return .send
    }

    static func result(for decision: SignalDecision) -> SignalResult? {
        switch decision {
        case .gone: return .gone
        case .refuse: return .refused
        case .send: return nil
        }
    }

    static func result(ofKill returned: Int32, errno code: Int32) -> SignalResult {
        if returned == 0 { return .sent }
        return code == ESRCH ? .gone : .denied
    }

    /// A refusal here is Bellhop's own, not the system's.
    static func liveSignal(_ target: StopTarget) -> SignalResult {
        if let early = result(for: decide(target)) { return early }
        let pid = target.pid
        let sent = kill(pid, Darwin.SIGTERM)
        return result(ofKill: sent, errno: errno)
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

/// The audit trail of stops: every attempt and every outcome, by session prefix, program kind, pid and result.
/// Never a path, an argument, a terminal, a thread or a setting value.
enum SessionStopLog {
    static let logger = Logger(subsystem: "dev.bellhop.app", category: "restart")

    static func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    private static func who(_ request: StopRequest) -> String {
        "session=\(request.sessionID.prefix(8)) kind=\(request.agent.rawValue) pid=\(request.pid)"
    }

    static func attempt(_ request: StopRequest) -> String { "stop attempt \(who(request))" }

    static func result(_ request: StopRequest, _ outcome: StopOutcome) -> String {
        "stop result \(who(request)) outcome=\(describe(outcome))"
    }

    /// A restart that was refused before a stop began.
    static func refusal(sessionID: String, agent: String, reason: String) -> String {
        "restart refused session=\(sessionID.prefix(8)) kind=\(agent) reason=\(reason)"
    }

    static func describe(_ outcome: StopOutcome) -> String {
        switch outcome {
        case .exited: "exited"
        case .alreadyGone: "alreadyGone"
        case .refused(.unverified): "refused-unverified"
        case .refused(.changed): "refused-changed"
        case .didNotExit: "didNotExit"
        case .denied: "denied"
        }
    }
}

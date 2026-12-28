import AppKit
import BellhopSupport
import Darwin
import os

/// The jump's diagnostic trail: `.notice`, so it persists and `log show` finds it later. Session
/// ids, ttys and bundle ids may go in; scripts, titles, prompts and environment values may not.
enum JumpLog {
    static let logger = Logger(subsystem: "dev.bellhop.app", category: "jump")

    static func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    /// A target by kind, with a session id where it has one; a settings control's payload is left out.
    static func describe(_ target: IslandTarget?) -> String {
        switch target {
        case nil: "none"
        case .open?: "open"
        case .shareIslandCounts?: "shareIslandCounts"
        case .restoreIslandDetails?: "restoreIslandDetails"
        case .jump(let id)?: "jump(\(id))"
        case .reviewPeek(let id, _)?: "reviewPeek(\(id))"
        case .sessionDetails?: "sessionDetails"
        case .agentTree?: "agentTree"
        case .agentNode?: "agentNode"
        case .resume(let id)?: "resume(\(id))"
        case .setup?: "setup"
        case .showMore?: "showMore"
        case .historyToggle?: "historyToggle"
        case .find?: "find"
        case .findQuestions?: "findQuestions"
        case .question?: "question"
        case .openUsage?: "openUsage"
        case .openMacResources?: "openMacResources"
        case .usageCostDetails?: "usageCostDetails"
        case .usage?: "usageControl"
        case .navigationBack?: "navigationBack"
        case .dismiss(let id)?: "dismiss(\(id))"
        case .settings?: "settings"
        case .newTask?: "newTask"
        case .retryJump?: "retryJump"
        case .resumeClosedSession?: "resumeClosedSession"
        case .automationSettings?: "automationSettings"
        case .dismissJumpRecovery?: "dismissJumpRecovery"
        case .notice?: "notice"
        case .signalsDisclosure?: "signalsDisclosure"
        case .returnBriefSession?: "returnBriefSession"
        case .returnBriefSignal?: "returnBriefSignal"
        case .returnBriefQuestion?: "returnBriefQuestion"
        case .returnBriefAllQuestions?: "returnBriefAllQuestions"
        case .returnBriefCost?: "returnBriefCost"
        case .backToReturnBrief?: "backToReturnBrief"
        case .openSignals?: "openSignals"
        case .dismissReturnBrief?: "dismissReturnBrief"
        case .externalNotice(let action, _)?:
            switch action {
            case .open(let source, _, _): "externalNotice(open,\(source))"
            case .toggleDetail(let source, _): "externalNotice(toggleDetail,\(source))"
            case .dismiss(let source, _): "externalNotice(dismiss,\(source))"
            }
        case .approval?: "approval"
        case .approvalCard?: "approvalCard"
        case .approvalSessionDetails?: "approvalSessionDetails"
        case .approvalSessionDismiss?: "approvalSessionDismiss"
        }
    }

    static func describe(_ action: ClickAction) -> String {
        switch action {
        case .none: "none"
        case .expand: "expand"
        case .perform(let t): "perform(\(describe(t)))"
        }
    }
}

/// Tracks the subprocess handles of one jump attempt so a newer jump can cancel them without
/// affecting concurrent sibling commands of the same jump.
final class JumpCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [Run.Handle] = []
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func track(_ handle: Run.Handle) {
        let stopImmediately: Bool = lock.withLock {
            if cancelled { return true }
            handles.append(handle)
            return false
        }
        if stopImmediately { handle.cancel() }
    }

    func cancel() {
        let active: [Run.Handle] = lock.withLock {
            guard !cancelled else { return [] }
            cancelled = true
            let current = handles
            handles = []
            return current
        }
        for handle in active { handle.cancel() }
    }
}

/// Everything Jumper does to the outside world, so tests can record it instead of doing it.
/// None of these calls may block the caller: the close animation runs on the same thread.
struct JumpIO {
    var run: (_ executable: String, _ args: [String], _ completion: ((Int32, String) -> Void)?) -> Void
    var isExecutable: (_ path: String) -> Bool
    /// Opens a URL with its default handler; the completion says whether it was handed over.
    var openURL: (_ url: URL, _ completion: @escaping (Bool) -> Void) -> Void
    var openApp: (_ bundle: String, _ urls: [URL], _ completion: ((Bool) -> Void)?) -> Void
    var terminalRunning: () -> Bool
    var codexBinary: () -> URL?
    var gitRoot: (_ cwd: String) -> URL?
    var log: (_ message: String) -> Void
    /// The process table is read off the main queue and results are delivered on it.
    var findLiveCodex: (_ session: AgentSession, _ completion: @escaping (CodexTerminals.JumpMatch) -> Void) -> Void
        = { _, completion in completion(.unjudged) }
    var findCodexByProof: (_ threadID: String, _ completion: @escaping (CodexTerminals.JumpMatch) -> Void) -> Void
        = { _, completion in completion(.missing) }
    /// The same two lookups with what the store knows about the thread (`CodexTerminals.JumpHints`).
    /// Unset, the plain ones above answer, so a caller or test with no store is unchanged.
    var findLiveCodexHinted: ((_ session: AgentSession, _ hints: CodexTerminals.JumpHints,
                               _ completion: @escaping (CodexTerminals.JumpMatch) -> Void) -> Void)?
    var findCodexByProofHinted: ((_ threadID: String, _ hints: CodexTerminals.JumpHints,
                                  _ completion: @escaping (CodexTerminals.JumpMatch) -> Void) -> Void)?
    /// Where the route taken is recorded.
    var trace: (_ message: String) -> Void = { JumpLog.notice($0) }
    /// When set, runs a command with a `Run.Handle` so a superseded jump can end it early.
    /// Unset, `run` is used directly.
    var runWithHandle: ((_ executable: String, _ args: [String], _ handle: Run.Handle?,
                         _ completion: ((Int32, String) -> Void)?) -> Void)?
    /// Cancellation scope for one jump attempt; nil when unscoped.
    var cancellation: JumpCancellation?

    static func live(timeout: TimeInterval = Jumper.commandTimeout,
                     killGrace: TimeInterval = Run.defaultKillGrace,
                     schedule: Run.Schedule? = nil,
                     environment: @escaping () -> [String: String] = { Jumper.childEnvironment() }) -> JumpIO {
        let runCommand: (String, [String], Run.Handle?, ((Int32, String) -> Void)?) -> Void = { exe, args, handle, done in
            Run.detached(exe, args, environment: environment(), timeout: timeout, killGrace: killGrace,
                         handle: handle, schedule: schedule, completion: done)
        }
        return JumpIO(
            run: { runCommand($0, $1, nil, $2) },
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
            openURL: { url, completion in
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.open(url, configuration: config) { _, error in
                    DispatchQueue.main.async { completion(error == nil) }
                }
            },
            openApp: { bundle, urls, completion in
                let workspace = NSWorkspace.shared
                guard let app = workspace.urlForApplication(withBundleIdentifier: bundle) else {
                    completion?(false)
                    return
                }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                let finish: (NSRunningApplication?, Error?) -> Void = { _, error in
                    DispatchQueue.main.async { completion?(error == nil) }
                }
                if urls.isEmpty {
                    workspace.openApplication(at: app, configuration: config, completionHandler: finish)
                } else {
                    workspace.open(urls, withApplicationAt: app, configuration: config, completionHandler: finish)
                }
            },
            terminalRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: Jumper.terminalBundle).isEmpty },
            codexBinary: { Jumper.liveCodexBinary() },
            gitRoot: { Git.root(for: $0) },
            log: { NSLog("Bellhop: %@", $0) },
            findLiveCodex: { session, completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    let found = CodexTerminals.jumpMatch(for: session)
                    DispatchQueue.main.async { completion(found) }
                }
            },
            findCodexByProof: { id, completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    let found = CodexTerminals.proofMatch(threadID: id)
                    DispatchQueue.main.async { completion(found) }
                }
            },
            findLiveCodexHinted: { session, hints, completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    let found = CodexTerminals.jumpMatch(for: session, hints: hints)
                    DispatchQueue.main.async { completion(found) }
                }
            },
            findCodexByProofHinted: { id, hints, completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    let found = CodexTerminals.proofMatch(threadID: id, hints: hints)
                    DispatchQueue.main.async { completion(found) }
                }
            },
            runWithHandle: runCommand
        )
    }

    static let live = JumpIO.live()

    /// Returns a copy whose subprocesses register with `scope` so cancelling `scope` stops them.
    func scoped(to scope: JumpCancellation) -> JumpIO {
        var copy = self
        copy.cancellation = scope
        return copy
    }

    func execute(_ executable: String, _ args: [String], completion: ((Int32, String) -> Void)?) {
        if cancellation?.isCancelled == true {
            DispatchQueue.main.async { completion?(-1, "") }
            return
        }
        guard let runWithHandle else {
            run(executable, args, completion)
            return
        }
        let handle = cancellation.map { scope -> Run.Handle in
            let h = Run.Handle()
            scope.track(h)
            return h
        }
        runWithHandle(executable, args, handle, completion)
    }

    func lookUpLiveCodex(_ session: AgentSession, hints: CodexTerminals.JumpHints,
                         _ completion: @escaping (CodexTerminals.JumpMatch) -> Void) {
        if let findLiveCodexHinted { findLiveCodexHinted(session, hints, completion) } else { findLiveCodex(session, completion) }
    }

    func lookUpCodexProof(_ id: String, hints: CodexTerminals.JumpHints,
                          _ completion: @escaping (CodexTerminals.JumpMatch) -> Void) {
        if let findCodexByProofHinted { findCodexByProofHinted(id, hints, completion) } else { findCodexByProof(id, completion) }
    }
}

enum JumpIssue: Equatable {
    case automationDenied
    case tabUnavailable
    case tabVerificationTimedOut
    case paneUnavailable
    case threadUnavailable
    case appUnavailable
    case codexTerminalClosed
    case codexNoTerminal
    case codexTabNotFound
    case codexCommandMissing
    case invalidSessionID
    case terminalLaunchFailed
    case resumeUnsupported
    case unsafePath

    var message: String {
        switch self {
        case .automationDenied: "Allow Bellhop to control your terminal in Automation settings."
        case .tabUnavailable: "Bellhop couldn’t select this session’s terminal tab."
        case .tabVerificationTimedOut: "Bellhop activated your terminal, but couldn’t confirm the selected tab."
        case .paneUnavailable: "Bellhop couldn’t select this session’s terminal pane."
        case .threadUnavailable: "Bellhop couldn’t open this Codex thread in VS Code."
        case .appUnavailable: "Bellhop couldn’t open an app for this session."
        case .codexTerminalClosed: "This Codex session’s terminal is closed."
        case .codexNoTerminal: "This Codex run has no terminal Bellhop can open."
        case .codexTabNotFound: "Couldn’t find this Codex session’s tab."
        case .codexCommandMissing: "Couldn’t find the codex command."
        case .invalidSessionID: "This session’s ID is invalid."
        case .terminalLaunchFailed: "Bellhop couldn’t send the resume command to Terminal."
        case .resumeUnsupported: "Bellhop can’t resume this agent’s sessions."
        case .unsafePath: "Bellhop won’t resume a session whose folder or codex path has a control character."
        }
    }
}

/// Outcome of a strict (`allowAppOnlyFallback: false`) jump attempt.
enum StrictJumpResult: Equatable {
    /// Exact tab, pane, or VS Code thread was verified and brought forward.
    case activated
    /// AppleScript may have activated the terminal app before verification timed out or osascript exited indeterminately.
    case postActivationTimeout(JumpIssue)
    /// Destination was unavailable before any foreground app activation occurred, and not invalidated.
    case unavailable(JumpIssue)
    /// Attempt was cancelled or invalidated before or during execution; zero side effects may follow.
    case invalidated

    var issue: JumpIssue? {
        switch self {
        case .activated, .invalidated: nil
        case .postActivationTimeout(let issue), .unavailable(let issue): issue
        }
    }
}

/// Classification of a strict AppleScript TTY-selection run.
enum StrictScriptOutcome: Equatable {
    case verified
    case postActivationTimeout
    case automationDenied
    case missing
}

/// How a resume reaches Terminal. There is no new-tab plan: that needs Accessibility.
enum ResumePlan: Equatable {
    /// Terminal is not running: launch it and reuse the window it opens, so launching does not
    /// leave a second, empty one behind.
    case firstWindow
    /// Terminal is already running: open a new window.
    case newWindow
}

/// Brings the window (and, where the terminal allows it, the exact tab) of a session forward.
/// Every external action goes through `Run.detached` or `NSWorkspace`, so a jump never stalls
/// the caller; the controller starts the close spring first and calls in on the next turn.
enum Jumper {
    static let terminalBundle = "com.apple.Terminal"
    static let osascript = "/usr/bin/osascript"
    /// How long a jump helper (`osascript`, `tmux`, `wezterm`, `kitty`) may run before being stopped.
    static let commandTimeout: TimeInterval = 10
    /// The only parent environment keys jump helpers receive; secrets in the app's environment are dropped.
    static let childEnvironmentKeys = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR",
        "LANG", "LC_ALL", "LC_CTYPE", "TERM",
        "TMUX", "TMUX_TMPDIR", "WEZTERM_UNIX_SOCKET", "KITTY_LISTEN_ON", "XDG_RUNTIME_DIR",
    ]
    static let editors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
        "com.todesktop.230313mzl4w4u92",  // Cursor
        "com.exafunction.windsurf", "dev.zed.Zed",
    ]
    static let weztermPaths = ["/opt/homebrew/bin/wezterm", "/usr/local/bin/wezterm", "/Applications/WezTerm.app/Contents/MacOS/wezterm"]
    static let kittyPaths = ["/Applications/kitty.app/Contents/MacOS/kitty", "/opt/homebrew/bin/kitty"]
    static let tmuxPaths = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]

    static func childEnvironment(from parent: [String: String]) -> [String: String] {
        var env: [String: String] = [:]
        for key in childEnvironmentKeys {
            if let value = parent[key] { env[key] = value }
        }
        return env
    }

    /// Reads only the allowlisted keys through `getenv`, never copying unrelated environment values.
    static func childEnvironment() -> [String: String] {
        var env: [String: String] = [:]
        for key in childEnvironmentKeys {
            if let value = getenv(key) { env[key] = String(cString: value) }
        }
        return env
    }

    static var defaultExtensions: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vscode/extensions", isDirectory: true)
    }

    // MARK: Jump

    static func jump(
        to s: AgentSession,
        hints: CodexTerminals.JumpHints = CodexTerminals.JumpHints(),
        allowAppOnlyFallback: Bool = true,
        isStillValid: @escaping () -> Bool = { true },
        isDestinationValid: @escaping (
            _ resolvedPID: Int32?,
            _ resolvedStart: ProcessTree.KernelStartTime?,
            _ codexTerminal: CodexTerminals.Terminal?
        ) -> Bool = { _, _, _ in true },
        io: JumpIO = .live,
        completion: @escaping (JumpIssue?) -> Void = { _ in }
    ) {
        if !allowAppOnlyFallback {
            jumpStrict(
                to: s,
                hints: hints,
                isStillValid: isStillValid,
                isDestinationValid: isDestinationValid,
                io: io
            ) { result in
                completion(result.issue)
            }
            return
        }
        guard s.agent == CodexHistory.agent, s.origin != .vscode else {
            jumpToApp(s, io: io, completion: completion)
            return
        }
        // The hook envelope of a Codex session describes the app-server daemon, not the TUI, so
        // the TUI is looked up first; the envelope is only a fallback.
        io.trace("jump session=\(s.id) agent=codex origin=\(s.origin): looking for its TUI")
        io.lookUpLiveCodex(s, hints: hints) { match in
            guard io.cancellation?.isCancelled != true else { completion(nil); return }
            switch match {
            case .found(let found, let evidence):
                io.trace("jump session=\(s.id): route=codex-tui pid=\(found.pid) tty=\(found.tty) bundle=\(found.bundle ?? "none") match=\(evidence.rawValue)")
                let target = terminalSession(for: s.id, cwd: s.cwd, found: found)
                focusTerminal(of: target, io: io, completion: completion)
            case .ambiguous(let count):
                io.trace("jump session=\(s.id): route=codex-tui-ambiguous candidates=\(count)")
                completion(.codexTabNotFound)
            case .metadataPending:
                io.trace("jump session=\(s.id): route=codex-tui-metadata-pending")
                completion(.codexTabNotFound)
            case .missing:
                // A CLI session whose TUI is gone has no tab to go to, and the app's own tab would be
                // some other thread's: offer to reopen it instead of activating the app.
                io.trace("jump session=\(s.id): route=codex-tui-missing")
                completion(.codexTerminalClosed)
            case .unjudged:
                io.trace("jump session=\(s.id): no TUI found, using the session's own terminal")
                jumpToApp(s, io: io, completion: completion)
            }
        }
    }

    /// Strict external jump requiring exact destination proof, zero app-only fallback across all
    /// terminal routes, and freshness re-verification right before every deferred side effect.
    static func jumpStrict(
        to s: AgentSession,
        hints: CodexTerminals.JumpHints = CodexTerminals.JumpHints(),
        isStillValid: @escaping () -> Bool = { true },
        isDestinationValid: @escaping (
            _ resolvedPID: Int32?,
            _ resolvedStart: ProcessTree.KernelStartTime?,
            _ codexTerminal: CodexTerminals.Terminal?
        ) -> Bool = { _, _, _ in true },
        io: JumpIO = .live,
        completion: @escaping (StrictJumpResult) -> Void
    ) {
        let onceLock = NSLock()
        var finished = false
        let finishOnce: (StrictJumpResult) -> Void = { result in
            let shouldFire: Bool = onceLock.withLock {
                guard !finished else { return false }
                finished = true
                return true
            }
            if shouldFire { completion(result) }
        }

        guard io.cancellation?.isCancelled != true, isStillValid() else {
            finishOnce(.invalidated)
            return
        }

        if opensInVSCode(s) {
            jumpToVSCodeStrict(s, isStillValid: isStillValid, isDestinationValid: isDestinationValid, io: io, completion: finishOnce)
            return
        }

        if s.agent == CodexHistory.agent {
            io.trace("jump session=\(s.id) agent=codex origin=\(s.origin): strict proof lookup")
            io.lookUpCodexProof(s.id, hints: hints) { match in
                guard io.cancellation?.isCancelled != true, isStillValid() else {
                    finishOnce(.invalidated)
                    return
                }
                switch match {
                case .found(let found, let evidence):
                    guard evidence == .exact else {
                        io.trace("jump session=\(s.id): strict codex jump rejected non-exact match=\(evidence.rawValue)")
                        finishOnce(.unavailable(.codexTabNotFound))
                        return
                    }
                    guard found.pid > 0,
                          let identity = found.identity,
                          identity.pid == found.pid else {
                        io.trace("jump session=\(s.id): strict codex jump rejected missing exact identity")
                        finishOnce(.unavailable(.codexTabNotFound))
                        return
                    }
                    let exactStart = identity.startedExact
                    guard isDestinationValid(found.pid, exactStart, found) else {
                        io.trace("jump session=\(s.id): strict codex jump rejected destination validation")
                        finishOnce(.unavailable(.codexTabNotFound))
                        return
                    }
                    io.trace("jump session=\(s.id): strict route=codex-tui pid=\(found.pid) tty=\(found.tty) bundle=\(found.bundle ?? "none") match=exact")
                    let target = terminalSession(for: s.id, cwd: s.cwd, found: found)
                    let canProceed = {
                        io.cancellation?.isCancelled != true
                            && isStillValid()
                            && isDestinationValid(found.pid, exactStart, found)
                    }
                    focusTerminalStrict(of: target, canProceed: canProceed, io: io, completion: finishOnce)
                case .ambiguous(let count):
                    io.trace("jump session=\(s.id): strict route=codex-tui-ambiguous candidates=\(count)")
                    finishOnce(.unavailable(.codexTabNotFound))
                case .metadataPending:
                    io.trace("jump session=\(s.id): strict route=codex-tui-metadata-pending")
                    finishOnce(.unavailable(.codexTabNotFound))
                case .missing:
                    io.trace("jump session=\(s.id): strict route=codex-tui-missing")
                    finishOnce(.unavailable(.codexTerminalClosed))
                case .unjudged:
                    if opensInVSCode(s) {
                        jumpToVSCodeStrict(s, isStillValid: isStillValid, isDestinationValid: isDestinationValid, io: io, completion: finishOnce)
                        return
                    }
                    guard let route = s.routeEvidence, route.provenance == .hookDirect else {
                        io.trace("jump session=\(s.id): strict codex unjudged rejected without hookDirect route evidence")
                        finishOnce(.unavailable(.codexNoTerminal))
                        return
                    }
                    guard isDestinationValid(route.pid, route.startedExact, nil) else {
                        io.trace("jump session=\(s.id): strict codex hookDirect destination invalid")
                        finishOnce(.unavailable(.codexNoTerminal))
                        return
                    }
                    let target = strictRouteSession(from: s, route: route)
                    let canProceed = {
                        io.cancellation?.isCancelled != true
                            && isStillValid()
                            && isDestinationValid(route.pid, route.startedExact, nil)
                    }
                    focusTerminalStrict(of: target, canProceed: canProceed, io: io, completion: finishOnce)
                }
            }
            return
        }

        guard let route = s.routeEvidence, route.provenance == .hookDirect else {
            io.trace("jump session=\(s.id): strict jump rejected without hookDirect route evidence")
            finishOnce(.unavailable(.tabUnavailable))
            return
        }
        guard isDestinationValid(route.pid, route.startedExact, nil) else {
            io.trace("jump session=\(s.id): strict jump rejected destination validation")
            finishOnce(.unavailable(.tabUnavailable))
            return
        }
        let target = strictRouteSession(from: s, route: route)
        let canProceed = {
            io.cancellation?.isCancelled != true
                && isStillValid()
                && isDestinationValid(route.pid, route.startedExact, nil)
        }
        focusTerminalStrict(of: target, canProceed: canProceed, io: io, completion: finishOnce)
    }

    private static func strictRouteSession(from session: AgentSession, route: TerminalRouteEvidence) -> AgentSession {
        var copy = AgentSession(id: session.id, at: session.startedAt)
        copy.agent = session.agent
        copy.cwd = session.cwd
        copy.originator = session.originator
        copy.launchCwd = session.launchCwd
        copy.pid = route.pid
        copy.tty = route.tty
        copy.env = route.env
        copy.routeEvidence = route
        return copy
    }

    private static func jumpToVSCodeStrict(
        _ s: AgentSession,
        isStillValid: @escaping () -> Bool,
        isDestinationValid: @escaping (Int32?, ProcessTree.KernelStartTime?, CodexTerminals.Terminal?) -> Bool,
        io: JumpIO,
        completion: @escaping (StrictJumpResult) -> Void
    ) {
        guard isDestinationValid(nil, nil, nil) else {
            completion(.unavailable(.threadUnavailable))
            return
        }
        let urls = codexURLs(cwd: s.cwd, id: s.id)
        guard let threadURL = urls.thread else {
            completion(.unavailable(.threadUnavailable))
            return
        }
        let canProceed = {
            io.cancellation?.isCancelled != true
                && isStillValid()
                && isDestinationValid(nil, nil, nil)
        }
        guard canProceed() else {
            completion(.invalidated)
            return
        }
        io.trace("jump session=\(s.id): strict route=vscode-url")
        let openThread = {
            guard canProceed() else {
                completion(.invalidated)
                return
            }
            io.openURL(threadURL) { opened in
                guard canProceed() else {
                    completion(.invalidated)
                    return
                }
                completion(opened ? .activated : .unavailable(.threadUnavailable))
            }
        }
        guard let folderURL = urls.folder else {
            openThread()
            return
        }
        io.openURL(folderURL) { _ in
            openThread()
        }
    }

    /// The Resume action of the "terminal is closed" notice. The lookup runs again first: a TUI that
    /// has appeared since is focused, because resuming would start a second one on the same thread.
    /// Several candidate TUIs cannot be told apart, so nothing is resumed: the caller is told to say so.
    static func resumeClosed(_ s: AgentSession, hints: CodexTerminals.JumpHints = CodexTerminals.JumpHints(),
                             io: JumpIO = .live, completion: @escaping (JumpIssue?) -> Void = { _ in }) {
        guard validID(s.id) else {
            io.log("not resuming a session with a bad id")
            return completion(.invalidSessionID)
        }
        io.lookUpLiveCodex(s, hints: hints) { match in
            guard io.cancellation?.isCancelled != true else { completion(nil); return }
            switch match {
            case .found(let found, _):
                io.trace("resume session=\(s.id): route=codex-tui pid=\(found.pid) tty=\(found.tty)")
                focusTerminal(of: terminalSession(for: s.id, cwd: s.cwd, found: found), io: io, completion: completion)
            case .ambiguous, .metadataPending, .unjudged:
                // Not provably closed (or the process table was unreadable): never start a second TUI.
                io.trace("resume session=\(s.id): route=codex-tui-ambiguous, not resuming")
                completion(.codexTabNotFound)
            case .missing:
                io.trace("resume session=\(s.id): no TUI holds this thread, resuming")
                let entry = HistoryEntry(id: s.id, agent: s.agent, cwd: s.tuiCwd, title: s.title ?? "", lastActive: s.updatedAt,
                                         origin: s.origin, originator: s.originator)
                resumeCodex(entry, io: io, completion: completion)
            }
        }
    }

    /// A stand-in session whose terminal fields come from the TUI, never from a hook envelope.
    static func terminalSession(for id: String, cwd: String, found: CodexTerminals.Terminal) -> AgentSession {
        var s = AgentSession(id: id, at: Date())
        s.agent = CodexHistory.agent
        s.cwd = cwd
        s.pid = found.pid
        s.tty = found.tty
        s.env = found.env
        if let bundle = found.bundle { s.env["__CFBundleIdentifier"] = bundle }
        return s
    }

    private static func jumpToApp(_ s: AgentSession, io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        if opensInVSCode(s) {
            io.trace("jump session=\(s.id): route=vscode-url")
            openCodexThread(cwd: s.cwd, id: s.id, io: io) { opened in
                completion(opened ? nil : .threadUnavailable)
            }
            return
        }
        // A Codex run with no terminal and an origin Bellhop cannot place (a one-shot `codex exec`
        // another tool started, or an originator not read yet) has nowhere to go: guessing the IDE
        // would open it for a run that never was there.
        if s.agent == CodexHistory.agent, s.origin == .unknown, !s.hasTerminal {
            io.trace("jump session=\(s.id): route=none, a Codex run with no terminal and no VS Code evidence")
            completion(.codexNoTerminal)
            return
        }
        focusTerminal(of: s, io: io, completion: completion)
    }

    private static func focusTerminal(of s: AgentSession, io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        var bundle = s.env["__CFBundleIdentifier"] ?? bundleID(forTermProgram: s.env["TERM_PROGRAM"])
        if bundle == nil, s.agent == CodexHistory.agent, s.origin == .cli { bundle = terminalBundle }
        guard s.env["TMUX"] != nil else {
            focusHost(of: s, bundle: bundle, inTmux: false, io: io, completion: completion)
            return
        }

        // The selected tmux pane must also be visible in its host. Both operations report on main.
        var tmuxFocused: Bool?
        var hostFinished = bundle == nil
        var hostIssue: JumpIssue?
        func finishIfReady() {
            guard let tmuxFocused, hostFinished else { return }
            // A pane that was not selected is only a miss when no app came forward either.
            let broughtForward = bundle != nil && hostIssue == nil
            let issue = tmuxFocused || broughtForward ? hostIssue : (hostIssue ?? .paneUnavailable)
            io.trace("jump session=\(s.id): tmux focused=\(tmuxFocused) host=\(hostIssue.map { "\($0)" } ?? "ok") issue=\(issue.map { "\($0)" } ?? "none")")
            completion(issue)
        }
        focusTmux(s, io: io) { focused in
            tmuxFocused = focused
            finishIfReady()
        }
        if let bundle {
            focusHost(of: s, bundle: bundle, inTmux: true, io: io) { issue in
                hostIssue = issue
                hostFinished = true
                finishIfReady()
            }
        }
    }

    private static func focusHost(of s: AgentSession, bundle: String?, inTmux: Bool, io: JumpIO,
                                  completion: @escaping (JumpIssue?) -> Void) {
        let tty = s.tty.flatMap { t in
            !t.isEmpty && t.allSatisfy { $0.isLetter || $0.isNumber } ? t : nil
        }
        io.trace("jump session=\(s.id) bundle=\(bundle ?? "none") tty=\(tty ?? "none") tmux=\(inTmux)")
        // Bringing the app forward is a success: only an app that cannot come forward is reported.
        let fallback: (@escaping (JumpIssue?) -> Void) -> Void = { done in
            bringAppForward(of: s, bundle: bundle, io: io) { opened in done(opened ? nil : .appUnavailable) }
        }

        switch bundle {
        case "com.apple.Terminal", "com.googlecode.iterm2":
            guard !inTmux, let tty else {
                // A Claude session with no terminal is headless (`claude -p` from a tool): no Terminal tab
                // holds it, and bringing Terminal forward would show whichever tab is in front as if it were this one.
                if !inTmux, bundle == terminalBundle, s.agent != CodexHistory.agent, !s.hasTerminal {
                    io.trace("jump session=\(s.id): route=terminal-no-tty, no tab to select")
                    completion(.tabUnavailable)
                    return
                }
                // No tty to select a tab by: the app is all there is to focus.
                fallback(completion)
                return
            }
            let terminal = bundle == terminalBundle
            let script = terminal ? terminalScript(tty) : itermScript(tty)
            let route = terminal ? "terminal-script" : "iterm-script"
            runScript(script, route: route, session: s.id, io: io) { issue in
                guard let issue else { return completion(nil) }
                guard io.cancellation?.isCancelled != true else { return completion(issue) }
                // The tab was not selected; the app still comes forward, and the notice reports the miss.
                fallback { _ in completion(issue) }
            }
        case "com.github.wez.wezterm":
            let args = s.env["WEZTERM_PANE"].map { pane in
                io.trace("jump session=\(s.id): route=wezterm pane=\(pane)")
                return ["cli", "activate-pane", "--pane-id", pane]
            }
            focusHostPane(of: s, bundle: bundle, executables: weztermPaths, args: args, io: io, completion: completion)
        case "net.kovidgoyal.kitty":
            let args = s.env["KITTY_WINDOW_ID"].map { id in
                io.trace("jump session=\(s.id): route=kitty window=\(id)")
                return ["@", "focus-window", "--match", "id:\(id)"]
            }
            focusHostPane(of: s, bundle: bundle, executables: kittyPaths, args: args, io: io, completion: completion)
        default:
            fallback(completion)
        }
    }

    /// The pane CLI selects the pane inside the app, so the app comes forward first and the CLI's
    /// own result is what counts. A missing pane variable or CLI, or a CLI that fails (kitty with
    /// remote control off), leaves the app in front: that is traced, not reported.
    private static func focusHostPane(of s: AgentSession, bundle: String?, executables: [String], args: [String]?,
                                      io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        bringAppForward(of: s, bundle: bundle, io: io) { opened in
            guard io.cancellation?.isCancelled != true else { return completion(nil) }
            // Try the pane even if app activation failed: its CLI can still select an open pane.
            guard let args, let bin = executables.first(where: io.isExecutable) else {
                io.trace("jump session=\(s.id): pane CLI unavailable, app opened=\(opened)")
                completion(opened ? nil : .appUnavailable)
                return
            }
            io.execute(bin, args) { code, _ in
                io.trace("jump session=\(s.id): pane CLI exit=\(code) app opened=\(opened)")
                completion(opened || code == 0 ? nil : .appUnavailable)
            }
        }
    }

    /// Strict terminal focus (`allowAppOnlyFallback: false`) across all 5 terminal routes:
    /// 1. `TMUX`: validates the host bundle first, focuses tmux stopping on the first failure,
    ///    and raises the host app only if tmux succeeds.
    /// 2. WezTerm / kitty: requires pane env var + CLI binary + exit 0 before raising the host app.
    /// 3. `!inTmux` missing `tty`: returns `.tabUnavailable` with zero app activation.
    /// 4. Unsupported/unknown host bundle: returns `.tabUnavailable` with zero tmux or app mutation.
    /// 5. AppleScript (`Terminal.app` / `iTerm2`): selects TTY without calling `activate` on miss,
    ///    distinguishing confirmed pre-activation misses from post-activation or indeterminate exits
    ///    with zero Swift `bringAppForward` fallback.
    private static func focusTerminalStrict(
        of s: AgentSession,
        canProceed: @escaping () -> Bool,
        io: JumpIO,
        completion: @escaping (StrictJumpResult) -> Void
    ) {
        guard canProceed() else {
            completion(.invalidated)
            return
        }
        let bundle = s.env["__CFBundleIdentifier"] ?? bundleID(forTermProgram: s.env["TERM_PROGRAM"])
        guard let bundle, isSupportedStrictTerminalHost(bundle) else {
            io.trace("jump session=\(s.id): strict route=unsupported-host bundle=\(bundle ?? "none")")
            completion(.unavailable(.tabUnavailable))
            return
        }
        guard s.env["TMUX"] != nil else {
            focusHostStrict(of: s, bundle: bundle, inTmux: false, canProceed: canProceed, io: io, completion: completion)
            return
        }

        focusTmux(s, canProceed: canProceed, stopOnFailure: true, io: io) { focused in
            guard canProceed() else {
                completion(.invalidated)
                return
            }
            guard focused else {
                io.trace("jump session=\(s.id): strict tmux focus failed, skipping host activation")
                completion(.unavailable(.paneUnavailable))
                return
            }
            focusHostStrict(of: s, bundle: bundle, inTmux: true, canProceed: canProceed, io: io, completion: completion)
        }
    }

    private static func isSupportedStrictTerminalHost(_ bundle: String) -> Bool {
        switch bundle {
        case "com.apple.Terminal", "com.googlecode.iterm2", "com.github.wez.wezterm", "net.kovidgoyal.kitty":
            true
        default:
            false
        }
    }

    private static func focusHostStrict(
        of s: AgentSession,
        bundle: String,
        inTmux: Bool,
        canProceed: @escaping () -> Bool,
        io: JumpIO,
        completion: @escaping (StrictJumpResult) -> Void
    ) {
        guard canProceed() else {
            completion(.invalidated)
            return
        }
        let tty = s.tty.flatMap { t in
            !t.isEmpty && t.allSatisfy { $0.isLetter || $0.isNumber } ? t : nil
        }
        io.trace("jump session=\(s.id): strict bundle=\(bundle) tty=\(tty ?? "none") tmux=\(inTmux)")

        switch bundle {
        case "com.apple.Terminal", "com.googlecode.iterm2":
            if inTmux {
                // `focusTmux` already selected the verified tmux pane; raise the terminal host app.
                guard canProceed() else {
                    completion(.invalidated)
                    return
                }
                bringAppForward(of: s, bundle: bundle, io: io) { opened in
                    guard canProceed() else {
                        completion(.invalidated)
                        return
                    }
                    completion(opened ? .activated : .unavailable(.appUnavailable))
                }
                return
            }
            guard let tty else {
                io.trace("jump session=\(s.id): strict route=no-tty, no tab to select")
                completion(.unavailable(.tabUnavailable))
                return
            }
            let terminal = bundle == terminalBundle
            let script = terminal
                ? terminalScript(tty, allowAppOnlyFallback: false)
                : itermScript(tty, allowAppOnlyFallback: false)
            let route = terminal ? "terminal-script-strict" : "iterm-script-strict"
            runStrictScript(script, route: route, session: s.id, io: io) { outcome in
                guard canProceed() else {
                    completion(.invalidated)
                    return
                }
                switch outcome {
                case .verified:
                    completion(.activated)
                case .postActivationTimeout:
                    completion(.postActivationTimeout(.tabVerificationTimedOut))
                case .automationDenied:
                    completion(.unavailable(.automationDenied))
                case .missing:
                    completion(.unavailable(.tabUnavailable))
                }
            }
        case "com.github.wez.wezterm":
            let args = s.env["WEZTERM_PANE"].flatMap { pane -> [String]? in
                guard !pane.isEmpty else { return nil }
                io.trace("jump session=\(s.id): strict route=wezterm pane=\(pane)")
                return ["cli", "activate-pane", "--pane-id", pane]
            }
            focusHostPaneStrict(of: s, bundle: bundle, executables: weztermPaths, args: args,
                                canProceed: canProceed, io: io, completion: completion)
        case "net.kovidgoyal.kitty":
            let args = s.env["KITTY_WINDOW_ID"].flatMap { id -> [String]? in
                guard !id.isEmpty else { return nil }
                io.trace("jump session=\(s.id): strict route=kitty window=\(id)")
                return ["@", "focus-window", "--match", "id:\(id)"]
            }
            focusHostPaneStrict(of: s, bundle: bundle, executables: kittyPaths, args: args,
                                canProceed: canProceed, io: io, completion: completion)
        default:
            io.trace("jump session=\(s.id): strict route=unsupported-host bundle=\(bundle)")
            completion(.unavailable(.tabUnavailable))
        }
    }

    private static func focusHostPaneStrict(
        of s: AgentSession,
        bundle: String?,
        executables: [String],
        args: [String]?,
        canProceed: @escaping () -> Bool,
        io: JumpIO,
        completion: @escaping (StrictJumpResult) -> Void
    ) {
        guard canProceed() else {
            completion(.invalidated)
            return
        }
        guard let args, let bin = executables.first(where: io.isExecutable) else {
            io.trace("jump session=\(s.id): strict pane CLI or pane env unavailable, skipping app activation")
            completion(.unavailable(.paneUnavailable))
            return
        }
        io.execute(bin, args) { code, _ in
            guard canProceed() else {
                completion(.invalidated)
                return
            }
            guard code == 0 else {
                io.trace("jump session=\(s.id): strict pane CLI exit=\(code), skipping app activation")
                completion(.unavailable(.paneUnavailable))
                return
            }
            bringAppForward(of: s, bundle: bundle, io: io) { opened in
                guard canProceed() else {
                    completion(.invalidated)
                    return
                }
                completion(opened ? .activated : .unavailable(.appUnavailable))
            }
        }
    }

    private static func bringAppForward(of s: AgentSession, bundle: String?, io: JumpIO,
                                        completion: @escaping (Bool) -> Void) {
        io.trace("jump session=\(s.id): route=fallback-app bundle=\(bundle ?? "none")")
        focusApp(bundle: bundle, cwd: s.cwd, io: io, completion: completion)
    }

    /// Editors get their workspace folder (that focuses the window that already has it); any
    /// other app is just brought forward.
    private static func focusApp(bundle: String?, cwd: String, io: JumpIO, completion: ((Bool) -> Void)? = nil) {
        guard let bundle else {
            io.trace("focus: no app bundle known, nothing to bring forward")
            completion?(false)
            return
        }
        guard editors.contains(bundle) else {
            io.trace("focus: route=open-app bundle=\(bundle)")
            io.openApp(bundle, [], completion)
            return
        }
        io.trace("focus: route=vscode-workspace bundle=\(bundle)")
        let folder = io.gitRoot(cwd) ?? URL(fileURLWithPath: cwd)
        io.openApp(bundle, [folder], completion)
    }

    /// A Codex session belongs in VS Code only when its rollout says so. Having no terminal is not
    /// evidence: headless `codex exec` runs have none either.
    private static func opensInVSCode(_ s: AgentSession) -> Bool {
        s.agent == CodexHistory.agent && s.origin == .vscode
    }

    static func bundleID(forTermProgram term: String?) -> String? {
        switch term {
        case "Apple_Terminal": "com.apple.Terminal"
        case "iTerm.app": "com.googlecode.iterm2"
        case "vscode": "com.microsoft.VSCode"
        case "WezTerm": "com.github.wez.wezterm"
        case "ghostty": "com.mitchellh.ghostty"
        case "WarpTerminal": "dev.warp.Warp-Stable"
        default: nil
        }
    }

    // MARK: Resume

    /// Reopens a past session in a shell: always a new Terminal window running the agent's own resume
    /// command, never an IDE, whatever the thread's origin. (A live VS Code thread is different: `jump(to:)`
    /// opens it there because it really is open there.) A thread the IDE still has open gets a second client
    /// on its rollout. Codex first looks for a TUI that provably holds the thread and focuses it instead,
    /// because resuming would start a second one; with no codex binary there is nothing to run, and the
    /// notice says so rather than guessing at VS Code.
    static func resume(_ h: HistoryEntry, hints: CodexTerminals.JumpHints = CodexTerminals.JumpHints(), io: JumpIO = .live,
                       completion: @escaping (JumpIssue?) -> Void = { _ in }) {
        guard validID(h.id) else {
            io.log("not resuming a session with a bad id")
            return completion(.invalidSessionID)
        }
        let agent = AgentID(rawValue: h.agent)
        guard agent == .codex else {
            // Claude, and any later agent in `resumeLaunch`; the rest is not resumable.
            guard let launch = resumeLaunch(agent, codex: nil) else {
                io.log("not resuming a session of an agent Bellhop cannot resume")
                return completion(.resumeUnsupported)
            }
            resumeInTerminal(terminalCommand(cwd: h.cwd, launch: launch, id: h.id), io: io, completion: completion)
            return
        }
        // A thread that is still open in a terminal is focused, not resumed a second time, but only
        // on exact proof that a TUI holds it: a closed thread must never focus an unrelated TUI.
        io.lookUpCodexProof(h.id, hints: hints) { match in
            guard io.cancellation?.isCancelled != true else { completion(nil); return }
            switch match {
            case .missing:
                io.trace("resume session=\(h.id): no TUI holds this thread, resuming")
                resumeCodex(h, io: io, completion: completion)
            case .found(let found, _):
                io.trace("resume session=\(h.id): route=codex-tui pid=\(found.pid) tty=\(found.tty)")
                focusTerminal(of: terminalSession(for: h.id, cwd: h.cwd, found: found), io: io, completion: completion)
            case .ambiguous, .metadataPending, .unjudged:
                io.trace("resume session=\(h.id): route=codex-tui-unresolved")
                completion(.codexTabNotFound)
            }
        }
    }

    /// The command that resumes a session of `agent` (the session id follows it), or nil when Bellhop
    /// cannot resume that agent. Codex needs the binary Bellhop found; nil there is the same answer.
    static func resumeLaunch(_ agent: AgentID, codex: URL?) -> String? {
        switch agent {
        case .claude: "claude --resume"
        case .codex: codex.map(codexLaunch)
        default: nil
        }
    }

    private static func codexLaunch(_ codex: URL) -> String { "\(shellQuote(codex.path)) resume" }

    private static func resumeCodex(_ h: HistoryEntry, io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        guard let codex = io.codexBinary() else {
            io.log("cannot resume Codex thread: no codex binary found (set BELLHOP_CODEX)")
            return completion(.codexCommandMissing)
        }
        resumeInTerminal(codexResumeCommand(cwd: h.cwd, id: h.id, codex: codex), io: io, completion: completion)
    }

    /// `cd -- '<dir>' && '<codex>' resume <id>`
    static func codexResumeCommand(cwd: String, id: String, codex: URL) -> String {
        terminalCommand(cwd: cwd, launch: codexLaunch(codex), id: id)
    }

    private static func resumeInTerminal(_ command: String, io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        // The command is typed into Terminal's line editor, so a control character in the directory or
        // the codex path (a newline, Ctrl-C, Ctrl-U, ESC) would act as a keystroke, not as part of a name.
        guard isTypeable(command) else {
            io.log("not resuming: the directory or command path holds a control character")
            return completion(.unsafePath)
        }
        let plan = resumePlan(terminalRunning: io.terminalRunning())
        io.trace("resume: route=terminal-window plan=\(plan)")
        io.execute(osascript, ["-e", resumeScript(plan, command: command)]) { code, output in
            // Terminal reports delivery of the command, before the interactive shell runs it.
            guard code != 0 else { return completion(nil) }
            io.log("Terminal resume failed (\(code)): \(output)")
            completion(output.contains("(-1743)") ? .automationDenied : .terminalLaunchFailed)
        }
    }

    static func resumePlan(terminalRunning: Bool) -> ResumePlan {
        terminalRunning ? .newWindow : .firstWindow
    }

    /// Session ids are UUIDs: ASCII hex digits and dashes, and never a leading dash, which a command
    /// would read as an option. Anything else never reaches a shell or a URL.
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix("-") && id.allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == "-") }
    }

    /// False when `text` holds a control character (C0, DEL, C1, which includes U+0085) or a line or
    /// paragraph separator (U+2028, U+2029): the line editor acts on each as a keystroke or a line end.
    /// Space, NBSP and ordinary text of any script are allowed.
    static func isTypeable(_ text: String) -> Bool {
        let refused: Set<Unicode.GeneralCategory> = [.control, .lineSeparator, .paragraphSeparator]
        return !text.unicodeScalars.contains { refused.contains($0.properties.generalCategory) }
    }

    /// `cd -- '<dir>' && <launch> <id>`; an empty cwd means the home directory. A relative directory is
    /// written `./<dir>`: `--` keeps a leading dash from being an option, but `cd -` still means $OLDPWD.
    static func terminalCommand(cwd: String, launch: String, id: String) -> String {
        let dir = cwd.isEmpty ? NSHomeDirectory() : (cwd.hasPrefix("/") ? cwd : "./" + cwd)
        return "cd -- \(shellQuote(dir)) && \(launch) \(id)"
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func resumeScript(_ plan: ResumePlan, command: String) -> String {
        let cmd = appleScriptEscape(command)
        switch plan {
        case .newWindow:
            return """
            tell application "Terminal"
              do script "\(cmd)"
              activate
            end tell
            """
        case .firstWindow:
            // Terminal opens its own window on launch; wait up to 3 s for it, and use it unless
            // something is already running in it.
            return """
            tell application "Terminal"
              activate
              set waited to 0
              repeat while (count of windows) is 0 and waited < 30
                delay 0.1
                set waited to waited + 1
              end repeat
              if (count of windows) > 0 and not (busy of selected tab of window 1) then
                do script "\(cmd)" in window 1
              else
                do script "\(cmd)"
              end if
            end tell
            """
        }
    }

    // MARK: Codex in VS Code

    /// `vscode://file<cwd>` focuses the window that has the folder; the second URL opens the thread.
    /// Either is nil when it cannot be built safely.
    static func codexURLs(cwd: String, id: String) -> (folder: URL?, thread: URL?) {
        let folder = cwd.hasPrefix("/")
            ? cwd.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed).flatMap { URL(string: "vscode://file" + $0) }
            : nil
        let thread = validID(id) ? URL(string: "vscode://openai.chatgpt/local/\(id)") : nil
        return (folder, thread)
    }

    /// The folder first, then, once the editor has taken it, the thread.
    static func openCodexThread(cwd: String, id: String, io: JumpIO, completion: @escaping (Bool) -> Void = { _ in }) {
        let urls = codexURLs(cwd: cwd, id: id)
        let thread = {
            guard let url = urls.thread else { completion(false); return }
            io.openURL(url, completion)
        }
        guard let folder = urls.folder else {
            thread()
            return
        }
        io.openURL(folder) { _ in
            guard io.cancellation?.isCancelled != true else { completion(false); return }
            thread()
        }
    }

    /// The shared lookup, logging which rule found the binary.
    static func liveCodexBinary() -> URL? {
        guard let found = CodexLocator.resolve() else { return nil }
        NSLog("Bellhop: using codex at %@ (%@)", found.url.path, found.source)
        return found.url
    }

    static func codexBinary(extensions: URL) -> URL? { CodexLocator.bundled(in: extensions) }

    static func versionLess(_ a: String, _ b: String) -> Bool { CodexLocator.versionLess(a, b) }

    // MARK: AppleScript

    static func terminalScript(_ tty: String, allowAppOnlyFallback: Bool = true) -> String {
        guard allowAppOnlyFallback else {
            return """
            if not (application "/System/Applications/Utilities/Terminal.app" is running) then return "missing"
            tell application "/System/Applications/Utilities/Terminal.app"
              repeat with w in windows
                set windowID to id of w
                set targetWindow to window id windowID
                repeat with tabNumber from 1 to (count of tabs of targetWindow)
                  if tty of tab tabNumber of targetWindow is "/dev/\(tty)" then
                    set selected tab of targetWindow to tab tabNumber of targetWindow
                    if tty of selected tab of targetWindow is not "/dev/\(tty)" then return "missing"
                    activate
                    if miniaturized of targetWindow then set miniaturized of targetWindow to false
                    set frontmost of targetWindow to true
                    repeat 10 times
                      if frontmost and frontmost of targetWindow and not (miniaturized of targetWindow) then
                        if tty of selected tab of targetWindow is "/dev/\(tty)" then return "verified"
                      end if
                      delay 0.05
                    end repeat
                    return "unverified"
                  end if
                end repeat
              end repeat
            end tell
            return "missing"
            """
        }
        return """
        tell application "/System/Applications/Utilities/Terminal.app"
          repeat with w in windows
            set windowID to id of w
            set targetWindow to window id windowID
            repeat with tabNumber from 1 to (count of tabs of targetWindow)
              if tty of tab tabNumber of targetWindow is "/dev/\(tty)" then
                activate
                if miniaturized of targetWindow then set miniaturized of targetWindow to false
                set frontmost of targetWindow to true
                if tty of tab tabNumber of targetWindow is not "/dev/\(tty)" then return false
                set selected tab of targetWindow to tab tabNumber of targetWindow
                repeat 10 times
                  if frontmost and frontmost of targetWindow and not (miniaturized of targetWindow) then
                    if tty of selected tab of targetWindow is "/dev/\(tty)" then return true
                  end if
                  delay 0.05
                end repeat
                return false
              end if
            end repeat
          end repeat
        end tell
        return false
        """
    }

    static func itermScript(_ tty: String, allowAppOnlyFallback: Bool = true) -> String {
        guard allowAppOnlyFallback else {
            return """
            if not (application "iTerm2" is running) then return "missing"
            tell application "iTerm2"
              repeat with w in windows
                repeat with t in tabs of w
                  repeat with s in sessions of t
                    if tty of s is "/dev/\(tty)" then
                      tell w to select
                      tell t to select
                      tell s to select
                      activate
                      repeat 10 times
                        if frontmost and (exists current window) then
                          if not (miniaturized of current window) then
                            if tty of current session of current window is "/dev/\(tty)" then return "verified"
                          end if
                        end if
                        delay 0.05
                      end repeat
                      return "unverified"
                    end if
                  end repeat
                end repeat
              end repeat
            end tell
            return "missing"
            """
        }
        return """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is "/dev/\(tty)" then
                  tell w to select
                  tell t to select
                  tell s to select
                  activate
                  repeat 10 times
                    if frontmost and (exists current window) then
                      if not (miniaturized of current window) then
                        if tty of current session of current window is "/dev/\(tty)" then return true
                      end if
                    end if
                    delay 0.05
                  end repeat
                  return false
                end if
              end repeat
            end repeat
          end repeat
        end tell
        return false
        """
    }

    static func strictScriptOutcome(code: Int32, output: String) -> StrictScriptOutcome {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if code == 0, trimmed == "verified" || trimmed == "true" {
            return .verified
        }
        if code == 0, trimmed == "missing" {
            return .missing
        }
        if code != 0, output.contains("(-1743)") {
            return .automationDenied
        }
        return .postActivationTimeout
    }

    static func runStrictScript(
        _ source: String,
        route: String,
        session: String,
        io: JumpIO,
        completion: @escaping (StrictScriptOutcome) -> Void
    ) {
        io.execute(osascript, ["-e", source]) { code, output in
            let outcome = strictScriptOutcome(code: code, output: output)
            io.trace("jump session=\(session): route=\(route) exit=\(code) output=\"\(traceText(output))\" outcome=\(outcome) fallback=false")
            completion(outcome)
        }
    }

    /// Runs a script that ends in `return true|false` through osascript and reports nil when it said
    /// true, else a miss or an Automation denial. Every caller falls back to the app when it did
    /// not, so the trace says so. The script itself is never logged, and the output only briefly:
    /// an error can quote part of it.
    static func runScript(_ source: String, route: String, session: String, io: JumpIO,
                          completion: @escaping (JumpIssue?) -> Void) {
        io.execute(osascript, ["-e", source]) { code, output in
            let found = scriptFound(code: code, output: output)
            io.trace("jump session=\(session): route=\(route) exit=\(code) output=\"\(traceText(output))\" found=\(found) fallback=\(!found)")
            if found { completion(nil); return }
            completion(code != 0 && output.contains("(-1743)") ? .automationDenied : .tabUnavailable)
        }
    }

    /// The first 120 characters of a process's output on one line.
    static func traceText(_ output: String) -> String {
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).joined(separator: " ")
        return String(line.prefix(120))
    }

    static func scriptFound(code: Int32, output: String) -> Bool {
        code == 0 && output.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    // MARK: tmux and other CLIs

    private static func focusTmux(_ s: AgentSession, canProceed: @escaping () -> Bool = { true },
                                  stopOnFailure: Bool = false,
                                  io: JumpIO, completion: @escaping (Bool) -> Void) {
        guard let pane = s.env["TMUX_PANE"], !pane.isEmpty,
              let socket = s.env["TMUX"]?.split(separator: ",").first, !socket.isEmpty,
              let bin = tmuxPaths.first(where: io.isExecutable)
        else {
            io.trace("jump session=\(s.id): route=tmux skipped, no pane, socket or tmux binary")
            completion(false)
            return
        }
        io.trace("jump session=\(s.id): route=tmux pane=\(pane)")
        let commands = [["switch-client", "-t", pane], ["select-window", "-t", pane], ["select-pane", "-t", pane]]
        runInOrder(bin, commands.map { ["-S", String(socket)] + $0 }[...], session: s.id,
                   canProceed: canProceed, stopOnFailure: stopOnFailure, io: io, completion: completion)
    }

    /// Each command starts when the one before it has finished, without waiting on any thread.
    private static func runInOrder(_ bin: String, _ commands: ArraySlice<[String]>, session: String,
                                   canProceed: @escaping () -> Bool = { true },
                                   stopOnFailure: Bool = false,
                                   io: JumpIO, succeeded: Bool = true, completion: @escaping (Bool) -> Void) {
        guard io.cancellation?.isCancelled != true, canProceed() else { completion(false); return }
        guard let next = commands.first else { completion(succeeded); return }
        io.execute(bin, next) { code, _ in
            // The tmux subcommand follows the `-S <socket>` pair.
            io.trace("jump session=\(session): tmux \(next.dropFirst(2).first ?? "?") exit=\(code)")
            if stopOnFailure, code != 0 {
                completion(false)
                return
            }
            runInOrder(bin, commands.dropFirst(), session: session, canProceed: canProceed,
                       stopOnFailure: stopOnFailure, io: io,
                       succeeded: succeeded && code == 0, completion: completion)
        }
    }
}

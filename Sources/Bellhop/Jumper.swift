import AppKit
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
        case .jump(let id)?: "jump(\(id))"
        case .resume(let id)?: "resume(\(id))"
        case .installHooks?: "installHooks"
        case .showMore?: "showMore"
        case .historyToggle?: "historyToggle"
        case .find?: "find"
        case .dismiss(let id)?: "dismiss(\(id))"
        case .settings?: "settings"
        case .newTask?: "newTask"
        case .retryJump?: "retryJump"
        case .resumeClosedSession?: "resumeClosedSession"
        case .automationSettings?: "automationSettings"
        case .dismissJumpRecovery?: "dismissJumpRecovery"
        case .notice?: "notice"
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

/// Everything Jumper does to the outside world, so tests can record it instead of doing it.
/// None of these calls may block the caller: the close animation runs on the same thread.
struct JumpIO {
    var run: (_ executable: String, _ args: [String], _ completion: ((Int32, String) -> Void)?) -> Void
    var isExecutable: (_ path: String) -> Bool
    /// Opens a URL with its default handler; the completion says whether it was handed over.
    var openURL: (_ url: URL, _ completion: @escaping (Bool) -> Void) -> Void
    var hasHandler: (_ scheme: String) -> Bool
    var openApp: (_ bundle: String, _ urls: [URL], _ completion: ((Bool) -> Void)?) -> Void
    var terminalRunning: () -> Bool
    var codexBinary: () -> URL?
    var gitRoot: (_ cwd: String) -> URL?
    var log: (_ message: String) -> Void
    /// Finds the terminal running a Codex thread's TUI. The completion runs on the main queue,
    /// after the process table has been read off it. Without a lookup there is never a match.
    var locateCodex: (_ threadID: String, _ cwd: String, _ lookup: CodexTerminals.Lookup,
                      _ completion: @escaping (CodexTerminals.Terminal?) -> Void) -> Void
        = { _, _, _, completion in completion(nil) }
    /// The TUIs in a session's directory; nil when the process table could not be read. Same
    /// threading as `locateCodex`; without it there are none.
    var codexNearby: (_ threadID: String, _ cwd: String,
                      _ completion: @escaping (CodexTerminals.Nearby?) -> Void) -> Void
        = { _, _, completion in completion(CodexTerminals.Nearby(candidates: [], namingOthers: 0)) }
    /// Where the route taken is recorded.
    var trace: (_ message: String) -> Void = { JumpLog.notice($0) }

    static let live = JumpIO(
        run: { Run.detached($0, $1, completion: $2) },
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
        openURL: { url, completion in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(url, configuration: config) { _, error in
                DispatchQueue.main.async { completion(error == nil) }
            }
        },
        hasHandler: { scheme in
            URL(string: "\(scheme)://").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) } != nil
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
        locateCodex: { id, cwd, lookup, completion in
            DispatchQueue.global(qos: .userInitiated).async {
                let found = CodexTerminals.locate(threadID: id, cwd: cwd, lookup: lookup)
                DispatchQueue.main.async { completion(found) }
            }
        },
        codexNearby: { id, cwd, completion in
            DispatchQueue.global(qos: .userInitiated).async {
                let found = CodexTerminals.nearbyTerminals(threadID: id, cwd: cwd)
                DispatchQueue.main.async { completion(found) }
            }
        }
    )
}

enum JumpIssue: Equatable {
    case automationDenied
    case tabUnavailable
    case paneUnavailable
    case threadUnavailable
    case appUnavailable
    case codexTerminalClosed
    case codexTabNotFound
    case codexCommandMissing
    case invalidSessionID
    case terminalLaunchFailed

    var message: String {
        switch self {
        case .automationDenied: "Allow Bellhop to control your terminal in Automation settings."
        case .tabUnavailable: "Bellhop couldn’t select this session’s terminal tab."
        case .paneUnavailable: "Bellhop couldn’t select this session’s terminal pane."
        case .threadUnavailable: "Bellhop couldn’t open this Codex thread in VS Code."
        case .appUnavailable: "Bellhop couldn’t open an app for this session."
        case .codexTerminalClosed: "This Codex session’s terminal is closed."
        case .codexTabNotFound: "Couldn’t find this Codex session’s tab."
        case .codexCommandMissing: "Couldn’t find the codex command."
        case .invalidSessionID: "This session’s ID is invalid."
        case .terminalLaunchFailed: "Bellhop couldn’t send the resume command to Terminal."
        }
    }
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
    static let editors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
        "com.todesktop.230313mzl4w4u92",  // Cursor
        "com.exafunction.windsurf", "dev.zed.Zed",
    ]
    static let weztermPaths = ["/opt/homebrew/bin/wezterm", "/usr/local/bin/wezterm", "/Applications/WezTerm.app/Contents/MacOS/wezterm"]
    static let kittyPaths = ["/Applications/kitty.app/Contents/MacOS/kitty", "/opt/homebrew/bin/kitty"]
    static let tmuxPaths = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]

    static var defaultExtensions: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vscode/extensions", isDirectory: true)
    }

    // MARK: Jump

    static func jump(to s: AgentSession, io: JumpIO = .live,
                     completion: @escaping (JumpIssue?) -> Void = { _ in }) {
        guard s.agent == CodexHistory.agent, s.origin != .vscode else {
            jumpToApp(s, io: io, completion: completion)
            return
        }
        // The hook envelope of a Codex session describes the app-server daemon, not the TUI, so
        // the TUI is looked up first; the envelope is only a fallback.
        io.trace("jump session=\(s.id) agent=codex origin=\(s.origin): looking for its TUI")
        findTUI(for: s, io: io) { match in
            switch match {
            case .found(let found, let how):
                io.trace("jump session=\(s.id): route=codex-tui pid=\(found.pid) tty=\(found.tty) bundle=\(found.bundle ?? "none")\(how)")
                let target = terminalSession(for: s.id, cwd: s.cwd, found: found)
                focusTerminal(of: target, io: io, completion: completion)
            case .several(let count):
                io.trace("jump session=\(s.id): route=codex-tui-ambiguous candidates=\(count)")
                completion(.codexTabNotFound)
            case .none:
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

    private enum TUIMatch {
        /// `how` says which rule found it, for the trace.
        case found(CodexTerminals.Terminal, how: String)
        case several(Int)
        case none
        /// No TUI found, and nothing known about the session that makes that mean anything.
        case unjudged
    }

    /// Exact proof or the start window first; then the TUIs left in the session's directory: one is
    /// its own, several (or only ones that name other threads) cannot be told apart, and no codex
    /// TUI at all means its terminal is closed. Only a CLI
    /// session with a recorded originator is judged that way; for any other a miss is just a miss.
    /// The directory is the one the TUI was launched in; the event's, which follows the agent
    /// elsewhere, is tried after it, and closed is only said when neither has a TUI.
    private static func findTUI(for s: AgentSession, io: JumpIO, completion: @escaping (TUIMatch) -> Void) {
        let directories = [s.tuiCwd] + s.otherTuiCwds
        locate(s, in: directories[...], io: io) { found in
            if let found { return completion(.found(found, how: "")) }
            guard judgesMissingTUI(s) else { return completion(.unjudged) }
            nearby(s, in: directories[...], io: io, gathered: CodexTerminals.Nearby(candidates: [], namingOthers: 0)) { nearby in
                guard let nearby else { return completion(.unjudged) }
                switch nearby.candidates.count {
                case 1: completion(.found(nearby.candidates[0], how: " match=only-tui-in-directory"))
                case 0 where nearby.namingOthers == 0: completion(.none)
                // TUIs that name other threads may have moved on to this one: not provably closed.
                case 0: completion(.several(nearby.namingOthers))
                default: completion(.several(nearby.candidates.count))
                }
            }
        }
    }

    private static func locate(_ s: AgentSession, in directories: ArraySlice<String>, io: JumpIO,
                               completion: @escaping (CodexTerminals.Terminal?) -> Void) {
        guard let directory = directories.first else { return completion(nil) }
        io.locateCodex(s.id, directory, .jump(s.origin)) { found in
            if found != nil { return completion(found) }
            locate(s, in: directories.dropFirst(), io: io, completion: completion)
        }
    }

    /// The TUIs of every directory together; nil when any table read failed.
    private static func nearby(_ s: AgentSession, in directories: ArraySlice<String>, io: JumpIO,
                               gathered: CodexTerminals.Nearby, completion: @escaping (CodexTerminals.Nearby?) -> Void) {
        guard let directory = directories.first else { return completion(gathered) }
        io.codexNearby(s.id, directory) { found in
            guard let found else { return completion(nil) }
            var merged = gathered
            merged.candidates += found.candidates.filter { new in !gathered.candidates.contains { $0.pid == new.pid } }
            merged.namingOthers += found.namingOthers
            nearby(s, in: directories.dropFirst(), io: io, gathered: merged, completion: completion)
        }
    }

    private static func judgesMissingTUI(_ s: AgentSession) -> Bool {
        s.originator != nil && s.origin == .cli && !isExec(s)
    }

    /// The Resume action of the "terminal is closed" notice. The lookup runs again first: a TUI that
    /// has appeared since is focused, because resuming would start a second one on the same thread.
    /// Several candidate TUIs cannot be told apart, so nothing is resumed: the caller is told to say so.
    static func resumeClosed(_ s: AgentSession, io: JumpIO = .live, completion: @escaping (JumpIssue?) -> Void = { _ in }) {
        guard validID(s.id) else {
            io.log("not resuming a session with a bad id")
            return completion(.codexTabNotFound)
        }
        findTUI(for: s, io: io) { match in
            switch match {
            case .found(let found, _):
                io.trace("resume session=\(s.id): route=codex-tui pid=\(found.pid) tty=\(found.tty)")
                focusTerminal(of: terminalSession(for: s.id, cwd: s.cwd, found: found), io: io, completion: completion)
            case .several, .unjudged:
                // Not provably closed (or the process table was unreadable): never start a second TUI.
                io.trace("resume session=\(s.id): route=codex-tui-ambiguous, not resuming")
                completion(.codexTabNotFound)
            case .none:
                io.trace("resume session=\(s.id): no TUI holds this thread, resuming")
                let entry = HistoryEntry(id: s.id, agent: s.agent, cwd: s.tuiCwd, title: s.title ?? "", lastActive: s.updatedAt,
                                         origin: s.origin, originator: s.originator)
                resumeCodex(entry, io: io, completion: completion)
            }
        }
    }

    /// `codex exec` runs without a TUI, so a missing TUI says nothing about its terminal.
    private static func isExec(_ s: AgentSession) -> Bool {
        s.originator?.lowercased().contains("exec") == true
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
        if opensInVSCode(s, io: io) {
            io.trace("jump session=\(s.id): route=vscode-url")
            openCodexThread(cwd: s.cwd, id: s.id, io: io) { opened in
                completion(opened ? nil : .threadUnavailable)
            }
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
                // No tty to select a tab by: the app is all there is to focus.
                fallback(completion)
                return
            }
            let terminal = bundle == terminalBundle
            let script = terminal ? terminalScript(tty) : itermScript(tty)
            let route = terminal ? "terminal-script" : "iterm-script"
            runScript(script, route: route, session: s.id, io: io) { issue in
                guard let issue else { return completion(nil) }
                // The tab was not selected; the app still comes forward, and the notice reports the miss.
                fallback { _ in }
                completion(issue)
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
            // Try the pane even if app activation failed: its CLI can still select an open pane.
            guard let args, let bin = executables.first(where: io.isExecutable) else {
                io.trace("jump session=\(s.id): pane CLI unavailable, app opened=\(opened)")
                completion(opened ? nil : .appUnavailable)
                return
            }
            io.run(bin, args) { code, _ in
                io.trace("jump session=\(s.id): pane CLI exit=\(code) app opened=\(opened)")
                completion(opened || code == 0 ? nil : .appUnavailable)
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

    /// A Codex session belongs in VS Code when its rollout says so, or when it has no terminal
    /// and nothing says otherwise while VS Code can handle `vscode://`. A CLI session takes the
    /// terminal path even without a tty.
    private static func opensInVSCode(_ s: AgentSession, io: JumpIO) -> Bool {
        guard s.agent == CodexHistory.agent else { return false }
        switch s.origin {
        case .vscode: return true
        case .cli: return false
        case .unknown: return (s.tty ?? "").isEmpty && io.hasHandler("vscode")
        }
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

    /// Reopens a past session: Claude in Terminal via `claude --resume`. Codex goes back to where
    /// the thread began: the VS Code extension for a VS Code thread, `codex resume` in Terminal
    /// for a CLI one. With no recorded origin it resumes in Terminal whenever a codex binary is
    /// found, and uses `vscode://` only when there is none and something handles it.
    static func resume(_ h: HistoryEntry, io: JumpIO = .live,
                       completion: @escaping (JumpIssue?) -> Void = { _ in }) {
        guard validID(h.id) else {
            io.log("not resuming a session with a bad id")
            return completion(.invalidSessionID)
        }
        if h.agent == CodexHistory.agent, h.origin != .vscode {
            // A thread that is still open in a terminal is focused, not resumed a second time, but only
            // on exact proof that a TUI holds it: a closed thread must never focus an unrelated TUI.
            io.locateCodex(h.id, h.cwd, .proofOnly) { found in
                guard let found else {
                    io.trace("resume session=\(h.id): no TUI holds this thread, resuming")
                    return resumeCodex(h, io: io, completion: completion)
                }
                io.trace("resume session=\(h.id): route=codex-tui pid=\(found.pid) tty=\(found.tty)")
                focusTerminal(of: terminalSession(for: h.id, cwd: h.cwd, found: found), io: io, completion: completion)
            }
        } else if h.agent == CodexHistory.agent {
            resumeCodex(h, io: io, completion: completion)
        } else {
            let command = terminalCommand(cwd: h.cwd, launch: "claude --resume", id: h.id)
            resumeInTerminal(command, io: io, completion: completion)
        }
    }

    private static func resumeCodex(_ h: HistoryEntry, io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        let codex = h.origin == .vscode ? nil : io.codexBinary()
        if h.origin == .vscode || (h.origin == .unknown && codex == nil && io.hasHandler("vscode")) {
            openCodexThread(cwd: h.cwd, id: h.id, io: io) { opened in
                completion(opened ? nil : .threadUnavailable)
            }
        } else if let codex {
            resumeInTerminal(codexResumeCommand(cwd: h.cwd, id: h.id, codex: codex), io: io, completion: completion)
        } else {
            io.log("cannot resume Codex thread: no codex binary found (set BELLHOP_CODEX)")
            completion(.codexCommandMissing)
        }
    }

    /// `cd '<dir>' && '<codex>' resume <id>`
    static func codexResumeCommand(cwd: String, id: String, codex: URL) -> String {
        terminalCommand(cwd: cwd, launch: "\(shellQuote(codex.path)) resume", id: id)
    }

    private static func resumeInTerminal(_ command: String, io: JumpIO, completion: @escaping (JumpIssue?) -> Void) {
        let plan = resumePlan(terminalRunning: io.terminalRunning())
        io.trace("resume: route=terminal-window plan=\(plan)")
        io.run(osascript, ["-e", resumeScript(plan, command: command)]) { code, output in
            // Terminal reports delivery of the command, before the interactive shell runs it.
            guard code != 0 else { return completion(nil) }
            io.log("Terminal resume failed (\(code)): \(output)")
            completion(output.contains("(-1743)") ? .automationDenied : .terminalLaunchFailed)
        }
    }

    static func resumePlan(terminalRunning: Bool) -> ResumePlan {
        terminalRunning ? .newWindow : .firstWindow
    }

    /// Session ids are UUIDs: hex digits and dashes only. Anything else never reaches a shell or a URL.
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// `cd '<dir>' && <launch> <id>`; an empty cwd means the home directory.
    static func terminalCommand(cwd: String, launch: String, id: String) -> String {
        let dir = cwd.isEmpty ? NSHomeDirectory() : cwd
        return "cd \(shellQuote(dir)) && \(launch) \(id)"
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
        io.openURL(folder) { _ in thread() }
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

    static func terminalScript(_ tty: String) -> String {
        """
        tell application "Terminal"
          repeat with w in windows
            repeat with t in tabs of w
              if tty of t is "/dev/\(tty)" then
                if miniaturized of w then set miniaturized of w to false
                set selected tab of w to t
                set index of w to 1
                activate
                return true
              end if
            end repeat
          end repeat
        end tell
        return false
        """
    }

    static func itermScript(_ tty: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is "/dev/\(tty)" then
                  tell w to select
                  tell t to select
                  tell s to select
                  activate
                  return true
                end if
              end repeat
            end repeat
          end repeat
        end tell
        return false
        """
    }

    /// Runs a script that ends in `return true|false` through osascript and reports nil when it said
    /// true, else a miss or an Automation denial. Every caller falls back to the app when it did
    /// not, so the trace says so. The script itself is never logged, and the output only briefly:
    /// an error can quote part of it.
    static func runScript(_ source: String, route: String, session: String, io: JumpIO,
                          completion: @escaping (JumpIssue?) -> Void) {
        io.run(osascript, ["-e", source]) { code, output in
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

    private static func focusTmux(_ s: AgentSession, io: JumpIO, completion: @escaping (Bool) -> Void) {
        guard let pane = s.env["TMUX_PANE"], let socket = s.env["TMUX"]?.split(separator: ",").first,
              let bin = tmuxPaths.first(where: io.isExecutable)
        else {
            io.trace("jump session=\(s.id): route=tmux skipped, no pane, socket or tmux binary")
            completion(false)
            return
        }
        io.trace("jump session=\(s.id): route=tmux pane=\(pane)")
        let commands = [["switch-client", "-t", pane], ["select-window", "-t", pane], ["select-pane", "-t", pane]]
        runInOrder(bin, commands.map { ["-S", String(socket)] + $0 }[...], session: s.id, io: io, completion: completion)
    }

    /// Each command starts when the one before it has finished, without waiting on any thread.
    private static func runInOrder(_ bin: String, _ commands: ArraySlice<[String]>, session: String, io: JumpIO,
                                   succeeded: Bool = true, completion: @escaping (Bool) -> Void) {
        guard let next = commands.first else { completion(succeeded); return }
        io.run(bin, next) { code, _ in
            // The tmux subcommand follows the `-S <socket>` pair.
            io.trace("jump session=\(session): tmux \(next.dropFirst(2).first ?? "?") exit=\(code)")
            runInOrder(bin, commands.dropFirst(), session: session, io: io,
                       succeeded: succeeded && code == 0, completion: completion)
        }
    }
}

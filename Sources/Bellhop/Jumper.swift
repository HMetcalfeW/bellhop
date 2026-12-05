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
        case .dismiss(let id)?: "dismiss(\(id))"
        case .settings?: "settings"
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
    var openApp: (_ bundle: String, _ urls: [URL]) -> Void
    var terminalRunning: () -> Bool
    var codexBinary: () -> URL?
    var gitRoot: (_ cwd: String) -> URL?
    var log: (_ message: String) -> Void
    /// Finds the terminal running a Codex thread's TUI. The completion runs on the main queue,
    /// after the process table has been read off it. Without a lookup there is never a match.
    var locateCodex: (_ threadID: String, _ cwd: String, _ lookup: CodexTerminals.Lookup,
                      _ completion: @escaping (CodexTerminals.Terminal?) -> Void) -> Void
        = { _, _, _, completion in completion(nil) }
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
        openApp: { bundle, urls in
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            if urls.isEmpty {
                NSWorkspace.shared.openApplication(at: app, configuration: config)
            } else {
                NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: config)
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
        }
    )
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

    static func jump(to s: AgentSession, io: JumpIO = .live) {
        guard s.agent == CodexHistory.agent, s.origin != .vscode else {
            jumpToApp(s, io: io)
            return
        }
        // The hook envelope of a Codex session describes the app-server daemon, not the TUI, so
        // the TUI is looked up first; the envelope is only a fallback.
        io.trace("jump session=\(s.id) agent=codex origin=\(s.origin): looking for its TUI")
        io.locateCodex(s.id, s.cwd, .live(s.origin)) { found in
            guard let found else {
                io.trace("jump session=\(s.id): no TUI found, using the session's own terminal")
                return jumpToApp(s, io: io)
            }
            io.trace("jump session=\(s.id): route=codex-tui pid=\(found.pid) tty=\(found.tty) bundle=\(found.bundle ?? "none")")
            focusTerminal(of: terminalSession(for: s.id, cwd: s.cwd, found: found), io: io)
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

    private static func jumpToApp(_ s: AgentSession, io: JumpIO) {
        if opensInVSCode(s, io: io) {
            io.trace("jump session=\(s.id): route=vscode-url")
            openCodexThread(cwd: s.cwd, id: s.id, io: io)
            return
        }
        focusTerminal(of: s, io: io)
    }

    private static func focusTerminal(of s: AgentSession, io: JumpIO) {
        var bundle = s.env["__CFBundleIdentifier"] ?? bundleID(forTermProgram: s.env["TERM_PROGRAM"])
        if bundle == nil, s.agent == CodexHistory.agent, s.origin == .cli { bundle = terminalBundle }
        let inTmux = s.env["TMUX"] != nil
        if inTmux { focusTmux(s, io: io) }

        let tty = s.tty.flatMap { t in !t.isEmpty && t.allSatisfy { $0.isLetter || $0.isNumber } ? t : nil }
        io.trace("jump session=\(s.id) bundle=\(bundle ?? "none") tty=\(tty ?? "none") tmux=\(inTmux)")
        let fallback = {
            io.trace("jump session=\(s.id): route=fallback-app bundle=\(bundle ?? "none")")
            focusApp(bundle: bundle, cwd: s.cwd, io: io)
        }

        switch bundle {
        case "com.apple.Terminal":
            if !inTmux, let tty {
                runScript(terminalScript(tty), route: "terminal-script", session: s.id, io: io) { found in if !found { fallback() } }
                return
            }
        case "com.googlecode.iterm2":
            if !inTmux, let tty {
                runScript(itermScript(tty), route: "iterm-script", session: s.id, io: io) { found in if !found { fallback() } }
                return
            }
        case "com.github.wez.wezterm":
            if let pane = s.env["WEZTERM_PANE"] {
                io.trace("jump session=\(s.id): route=wezterm pane=\(pane)")
                runFirst(weztermPaths, ["cli", "activate-pane", "--pane-id", pane], io: io)
            }
        case "net.kovidgoyal.kitty":
            if let id = s.env["KITTY_WINDOW_ID"] {
                io.trace("jump session=\(s.id): route=kitty window=\(id)")
                runFirst(kittyPaths, ["@", "focus-window", "--match", "id:\(id)"], io: io)
            }
        default:
            break
        }
        fallback()
    }

    /// Editors get their workspace folder (that focuses the window that already has it); any
    /// other app is just brought forward.
    static func focusApp(bundle: String?, cwd: String, io: JumpIO) {
        guard let bundle else {
            io.trace("focus: no app bundle known, nothing to bring forward")
            return
        }
        guard editors.contains(bundle) else {
            io.trace("focus: route=open-app bundle=\(bundle)")
            io.openApp(bundle, [])
            return
        }
        io.trace("focus: route=vscode-workspace bundle=\(bundle)")
        let folder = io.gitRoot(cwd) ?? URL(fileURLWithPath: cwd)
        io.openApp(bundle, [folder])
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
    static func resume(_ h: HistoryEntry, io: JumpIO = .live) {
        guard validID(h.id) else {
            io.log("not resuming a session with a bad id")
            return
        }
        if h.agent == CodexHistory.agent, h.origin != .vscode {
            // A thread that is still open in a terminal is focused, not resumed a second time, but only
        // on exact proof that a TUI holds it: a closed thread must never focus an unrelated TUI.
            io.locateCodex(h.id, h.cwd, .proofOnly) { found in
                guard let found else {
                    io.trace("resume session=\(h.id): no TUI holds this thread, resuming")
                    return resumeCodex(h, io: io)
                }
                io.trace("resume session=\(h.id): route=codex-tui pid=\(found.pid) tty=\(found.tty)")
                focusTerminal(of: terminalSession(for: h.id, cwd: h.cwd, found: found), io: io)
            }
        } else if h.agent == CodexHistory.agent {
            resumeCodex(h, io: io)
        } else {
            let command = terminalCommand(cwd: h.cwd, launch: "claude --resume", id: h.id)
            resumeInTerminal(command, io: io)
        }
    }

    private static func resumeCodex(_ h: HistoryEntry, io: JumpIO) {
        if h.origin == .vscode {
            openCodexThread(cwd: h.cwd, id: h.id, io: io)
        } else if let codex = io.codexBinary() {
            resumeInTerminal(codexResumeCommand(cwd: h.cwd, id: h.id, codex: codex), io: io)
        } else if h.origin == .unknown, io.hasHandler("vscode") {
            openCodexThread(cwd: h.cwd, id: h.id, io: io)
        } else {
            io.log("cannot resume Codex thread: no codex binary found (set BELLHOP_CODEX)")
        }
    }

    /// `cd '<dir>' && '<codex>' resume <id>`
    static func codexResumeCommand(cwd: String, id: String, codex: URL) -> String {
        terminalCommand(cwd: cwd, launch: "\(shellQuote(codex.path)) resume", id: id)
    }

    private static func resumeInTerminal(_ command: String, io: JumpIO) {
        let plan = resumePlan(terminalRunning: io.terminalRunning())
        io.trace("resume: route=terminal-window plan=\(plan)")
        io.run(osascript, ["-e", resumeScript(plan, command: command)]) { code, output in
            if code != 0 { io.log("Terminal resume failed (\(code)): \(output)") }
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
    static func openCodexThread(cwd: String, id: String, io: JumpIO) {
        let urls = codexURLs(cwd: cwd, id: id)
        let thread = { if let url = urls.thread { io.openURL(url) { _ in } } }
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

    /// Runs a script that ends in `return true|false` through osascript and reports whether it said
    /// true. Every caller falls back to the app when it did not, so the trace says so. The script
    /// itself is never logged, and the output only briefly: an error can quote part of it.
    static func runScript(_ source: String, route: String, session: String, io: JumpIO,
                          completion: @escaping (Bool) -> Void) {
        io.run(osascript, ["-e", source]) { code, output in
            let found = scriptFound(code: code, output: output)
            io.trace("jump session=\(session): route=\(route) exit=\(code) output=\"\(traceText(output))\" found=\(found) fallback=\(!found)")
            completion(found)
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

    static func focusTmux(_ s: AgentSession, io: JumpIO) {
        guard let pane = s.env["TMUX_PANE"], let socket = s.env["TMUX"]?.split(separator: ",").first,
              let bin = tmuxPaths.first(where: io.isExecutable)
        else {
            io.trace("jump session=\(s.id): route=tmux skipped, no pane, socket or tmux binary")
            return
        }
        io.trace("jump session=\(s.id): route=tmux pane=\(pane)")
        let commands = [["switch-client", "-t", pane], ["select-window", "-t", pane], ["select-pane", "-t", pane]]
        runInOrder(bin, commands.map { ["-S", String(socket)] + $0 }[...], io: io)
    }

    /// Each command starts when the one before it has finished, without waiting on any thread.
    private static func runInOrder(_ bin: String, _ commands: ArraySlice<[String]>, io: JumpIO) {
        guard let next = commands.first else { return }
        io.run(bin, next) { _, _ in runInOrder(bin, commands.dropFirst(), io: io) }
    }

    private static func runFirst(_ candidates: [String], _ args: [String], io: JumpIO) {
        guard let bin = candidates.first(where: io.isExecutable) else { return }
        io.run(bin, args, nil)
    }
}

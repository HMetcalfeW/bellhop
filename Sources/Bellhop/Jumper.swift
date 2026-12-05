import AppKit

/// Brings the window (and, where the terminal allows it, the exact tab) of a session forward.
enum Jumper {
    static let editors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
        "com.todesktop.230313mzl4w4u92",  // Cursor
        "com.exafunction.windsurf", "dev.zed.Zed",
    ]

    static func jump(to s: AgentSession) {
        let bundle = s.env["__CFBundleIdentifier"] ?? bundleID(forTermProgram: s.env["TERM_PROGRAM"])
        let inTmux = s.env["TMUX"] != nil
        if inTmux { focusTmux(s) }

        let tty = s.tty.flatMap { t in t.allSatisfy { $0.isLetter || $0.isNumber } ? t : nil }

        switch bundle {
        case "com.apple.Terminal":
            if !inTmux, let tty, runAppleScript(terminalScript(tty)) { return }
        case "com.googlecode.iterm2":
            if !inTmux, let tty, runAppleScript(itermScript(tty)) { return }
        case "com.github.wez.wezterm":
            if let pane = s.env["WEZTERM_PANE"] {
                run(["/opt/homebrew/bin/wezterm", "/usr/local/bin/wezterm", "/Applications/WezTerm.app/Contents/MacOS/wezterm"],
                    ["cli", "activate-pane", "--pane-id", pane])
            }
        case "net.kovidgoyal.kitty":
            if let id = s.env["KITTY_WINDOW_ID"] {
                run(["/Applications/kitty.app/Contents/MacOS/kitty", "/opt/homebrew/bin/kitty"],
                    ["@", "focus-window", "--match", "id:\(id)"])
            }
        default:
            break
        }

        if let bundle, editors.contains(bundle) {
            // Opening the workspace folder focuses the window that already has it.
            let folder = Git.root(for: s.cwd) ?? URL(fileURLWithPath: s.cwd)
            open(bundle: bundle, urls: [folder])
            return
        }
        if let bundle { open(bundle: bundle, urls: []) }
    }

    /// Reopens a past session in Terminal.app via `claude --resume`.
    static func resume(_ h: HistoryEntry) {
        guard !h.id.isEmpty, h.id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return }
        let dir = h.cwd.isEmpty ? NSHomeDirectory() : h.cwd
        let quoted = "'" + dir.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "cd \(quoted) && claude --resume \(h.id)"
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        _ = runAppleScript("""
        tell application "Terminal"
          do script "\(escaped)"
          activate
        end tell
        """)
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

    static func open(bundle: String, urls: [URL]) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if urls.isEmpty {
            NSWorkspace.shared.openApplication(at: app, configuration: config)
        } else {
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: config)
        }
    }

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

    static func runAppleScript(_ source: String) -> Bool {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Bellhop: AppleScript failed: \(error)") }
        return result?.booleanValue ?? false
    }

    // MARK: tmux

    static func focusTmux(_ s: AgentSession) {
        guard let pane = s.env["TMUX_PANE"], let socket = s.env["TMUX"]?.split(separator: ",").first else { return }
        let bins = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        for cmd in [["switch-client", "-t", pane], ["select-window", "-t", pane], ["select-pane", "-t", pane]] {
            run(bins, ["-S", String(socket)] + cmd)
        }
    }

    @discardableResult
    static func run(_ candidates: [String], _ args: [String]) -> Bool {
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }
}

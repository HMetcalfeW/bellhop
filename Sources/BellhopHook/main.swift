// bellhop-hook — the tiny binary Claude Code runs for every hook event.
//
// It reads the hook's JSON from stdin, adds what Bellhop needs to find the
// session again (the agent's pid, its tty, and which terminal it lives in),
// and hands it to the Bellhop app over a Unix socket. It never prints to
// stdout and always exits 0, so it can't change what Claude does.

import BellhopSupport
import Darwin
import Foundation

let supportDir = Installer.home.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
let socketPath = supportDir.appendingPathComponent("bellhop.sock").path
let spoolDir = supportDir.appendingPathComponent("sessions", isDirectory: true)

// MARK: - Subcommands

let args = CommandLine.arguments
var agentName = "claude"
if args.count > 1 {
    switch args[1] {
    case "codex": agentName = "codex"  // hook mode, for Codex's hooks
    case "launch": exit(TaskCommand.run(args.dropFirst(2)))
    case "statusline": exit(ClaudeStatusLine.capture())
    case "statusline-status": exit(ClaudeStatusLine.status().rawValue)
    case "statusline-install": exit(ClaudeStatusLine.configure(install: true))
    case "statusline-uninstall": exit(ClaudeStatusLine.configure(install: false))
    case "codex-install": exit(CodexInstaller.install())
    case "codex-uninstall": exit(CodexInstaller.uninstall())
    case "codex-status": exit(CodexInstaller.status())
    case "codex-models": exit(CodexModels.run())
    case "harness-config": exit(HarnessConfig.run(args.dropFirst(2)))
    case "install": exit(Installer.run(install: true))
    case "uninstall": exit(Installer.run(install: false))
    case "uninstall-all": exit(Installer.uninstallAll())
    case "status": exit(Installer.status())
    case "await": Await.run(agent: "claude")
    case "codex-await": Await.run(agent: "codex")
    case "approve-install": exit(Installer.approve(install: true, agent: args.count > 2 ? args[2] : ""))
    case "approve-uninstall": exit(Installer.approve(install: false, agent: args.count > 2 ? args[2] : ""))
    case "help", "--help", "-h":
        print("""
        bellhop-hook: forwards Claude Code hook events to Bellhop.

          bellhop-hook install          add Bellhop's hooks to ~/.claude/settings.json
          bellhop-hook uninstall        remove them
          bellhop-hook status           say whether they're installed (exit 0 when all are). Entries
                                        in 0.1.0's bare form count as installed and add a line
                                        "Bellhop hooks: outdated ..."; install updates them
          bellhop-hook uninstall-all    remove everything Bellhop added to Claude Code and Codex:
                                        the hooks, Codex's trust of them, and Bellhop's usage
                                        status line; your own hooks and settings stay

          bellhop-hook statusline-install    enable Bellhop usage when no other status line is set
          bellhop-hook statusline-uninstall  remove the status line Bellhop installed

          bellhop-hook codex-install    add Bellhop's hooks to $CODEX_HOME/hooks.json (default ~/.codex)
                                        and have Codex trust them
          bellhop-hook codex-uninstall  remove them
          bellhop-hook codex-status     exit 0 trusted, 1 not installed, 2 untrusted,
                                        3 trusted; restart Codex (VS Code or terminal sessions), 4 trust unknown,
                                        5 hooks.json unreadable. Entries in 0.1.0's bare form are judged
                                        by their own trust, and the line says ", outdated"
          bellhop-hook codex-models     print the models Codex offers as one JSON line: the account's
                                        list from `codex app-server`, else the catalog built into
                                        Codex. Exit 4 and nothing on stdout when neither answers
          bellhop-hook harness-config read <claude|codex> [--cwd <folder>] [--models]
                                        print one JSON snapshot of the settings the Agents page shows:
                                        Claude's settings files, or Codex's config through its app-server
                                        (--models adds Codex's model list). Only the catalog's keys are
                                        printed. Exit 2 bad arguments, 3 settings.json is not JSON, 4 no
                                        Codex, 5 Codex gave no usable answer, 6 settings.json unreadable

        With no arguments it reads one hook event on stdin, the way Claude Code calls it.
        With the argument `codex` it does the same for Codex.
        """)
        exit(0)
    default:
        break
    }
}

// MARK: - Hook mode

// A stuck hook must never hold Claude up.
signal(SIGALRM) { _ in _exit(0) }
signal(SIGPIPE, SIG_IGN)
alarm(3)

let input = FileHandle.standardInput.readDataToEndOfFile()
guard var payload = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { exit(0) }

func clip(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }

/// A final message keeps its beginning and its end, because an agent asks its question at the end. The app
/// finds the join by its length and its offset (`LastMessageTail`), so these numbers are shared with it.
func headAndTail(_ s: String) -> String {
    s.count > 4000 ? String(s.prefix(1500)) + " … " + String(s.suffix(2500)) : s
}

func trim(_ v: Any, depth: Int = 0) -> Any {
    switch v {
    case let s as String: return clip(s, 1500)
    case let d as [String: Any]: return depth > 4 ? "…" : d.mapValues { trim($0, depth: depth + 1) }
    case let a as [Any]: return Array(a.prefix(20)).map { trim($0, depth: depth + 1) }
    default: return v
    }
}

// Tool output can be megabytes; Bellhop doesn't need it.
payload.removeValue(forKey: "tool_response")
if let ti = payload["tool_input"] { payload["tool_input"] = trim(ti) }
for key in ["last_assistant_message", "prompt", "message", "error"] {
    guard let s = payload[key] as? String else { continue }
    payload[key] = key == "last_assistant_message" ? headAndTail(s) : clip(s, 4000)
}

// MARK: Which process and terminal is this?

let agent = ProcessTree.firstNonShell(from: getppid())

var agentPid = agent?.pid ?? 0
if let override = ProcessInfo.processInfo.environment["BELLHOP_PID"], let p = Int32(override) {
    agentPid = p  // used by scripts/demo.sh
}

// When that process started: a pid alone is reused, so Bellhop compares this before it trusts the
// pid is still the same session. Read for the pid actually reported, override included.
let agentStarted = agentPid > 0 ? ProcessTree.entry(of: agentPid)?.started : nil

var tty = ""
if let p = agent, p.tdev != -1, let name = devname(p.tdev, S_IFCHR) {
    let s = String(cString: name)
    if s != "??" { tty = s }
}

let envKeys = [
    "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "__CFBundleIdentifier", "ITERM_SESSION_ID",
    "TMUX", "TMUX_PANE", "WEZTERM_PANE", "KITTY_WINDOW_ID", "GHOSTTY_RESOURCES_DIR",
    "CLAUDE_CODE_ENTRYPOINT",
]
let processEnv = ProcessInfo.processInfo.environment
var env: [String: String] = [:]
for k in envKeys { if let v = processEnv[k], !v.isEmpty { env[k] = v } }

var envelope: [String: Any] = [
    "v": 1,
    "agent": agentName,
    "pid": Int(agentPid),
    "tty": tty,
    "ts": Date().timeIntervalSince1970,
    "env": env,
    "event": payload,
]
if let agentStarted { envelope["pid_started"] = agentStarted }
if processEnv["BELLHOP_DEMO"] == "1" { envelope["synthetic"] = true }
// Set only on the agents Bellhop's own classifier command starts: those sessions are not the user's.
if processEnv["BELLHOP_CLASSIFIER"] == "1" { envelope["classifier"] = true }
guard let data = try? JSONSerialization.data(withJSONObject: envelope) else { exit(0) }

// MARK: Spool (so Bellhop knows about sessions that started while it was closed)

let sessionID = payload["session_id"] as? String ?? ""
let safeID = !sessionID.isEmpty && sessionID.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
if safeID {
    let file = spoolDir.appendingPathComponent("\(sessionID).json")
    if payload["hook_event_name"] as? String == "SessionEnd" {
        try? FileManager.default.removeItem(at: file)
    } else {
        try? FileManager.default.createDirectory(at: spoolDir, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

// MARK: Send

func send(_ data: Data) {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
    }
    guard ok == 0 else { return }  // Bellhop isn't running: fine.
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let n = write(fd, raw.baseAddress! + off, raw.count - off)
            if n <= 0 { break }
            off += n
        }
    }
}

send(data)
exit(0)

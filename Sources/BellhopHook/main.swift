// bellhop-hook — the tiny binary Claude Code, Codex and Antigravity run for every hook event.
//
// It reads the hook's JSON from stdin, adds what Bellhop needs to find the
// session again (the agent's pid, its tty, and which terminal it lives in),
// and hands it to the Bellhop app over a Unix socket. It always exits 0, so
// it can't change what the agent does. It prints nothing, except the reply
// Antigravity expects on stdout (`HookDialect.reply`, which never decides anything).

import BellhopSupport
import Darwin
import Foundation

let supportDir = Installer.home.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
let socketPath = supportDir.appendingPathComponent("bellhop.sock").path
let spoolDir = supportDir.appendingPathComponent("sessions", isDirectory: true)

// MARK: - Subcommands

let args = CommandLine.arguments
var hookAgent = AgentID.claude
if args.count > 1 {
    switch args[1] {
    case "codex": hookAgent = .codex  // hook mode, for Codex's hooks
    case "agy": hookAgent = .agy  // hook mode, for Antigravity's hooks
    case "launch": exit(TaskCommand.run(args.dropFirst(2)))
    case "statusline": exit(ClaudeStatusLine.capture())
    case "statusline-status": exit(ClaudeStatusLine.status().rawValue)
    case "statusline-install": exit(ClaudeStatusLine.configure(install: true))
    case "statusline-uninstall": exit(ClaudeStatusLine.configure(install: false))
    case "agy-statusline": exit(AgyStatusLine.capture())
    case "agy-statusline-status": exit(AgyStatusLine.status().rawValue)
    case "agy-statusline-install": exit(AgyStatusLine.configure(install: true))
    case "agy-statusline-uninstall": exit(AgyStatusLine.configure(install: false))
    case "codex-install": exit(CodexInstaller.install())
    case "codex-uninstall": exit(CodexInstaller.uninstall())
    case "codex-status": exit(CodexInstaller.status())
    case "codex-models": exit(CodexModels.run())
    case "codex-usage": exit(CodexUsageCommand.run(args.dropFirst(2)))
    case "agy-install": exit(AgyInstaller.install())
    case "agy-uninstall": exit(AgyInstaller.uninstall())
    case "agy-status": exit(AgyInstaller.status())
    case "harness-config": exit(HarnessConfig.run(args.dropFirst(2)))
    case "install": exit(Installer.run(install: true))
    case "uninstall": exit(Installer.run(install: false))
    case "uninstall-all": exit(Installer.uninstallAll())
    case "status": exit(Installer.status())
    case "await": Await.run(agent: .claude)
    case "codex-await": Await.run(agent: .codex)
    case "approve-install": exit(Installer.approve(install: true, agent: args.count > 2 ? args[2] : ""))
    case "approve-uninstall": exit(Installer.approve(install: false, agent: args.count > 2 ? args[2] : ""))
    case "notify": exit(ExternalNotify.run(args.dropFirst(2)))
    #if DEBUG
    case "--probe-isolated-test-overrides":
        print("BELLHOP_DEBUG_TEST_OVERRIDES=1")
        fflush(stdout)
        exit(0)
    #endif
    case "help", "--help", "-h":
        print("""
        bellhop-hook: forwards Claude Code hook events to Bellhop.

          bellhop-hook install          add Bellhop's hooks to ~/.claude/settings.json
          bellhop-hook uninstall        remove them
          bellhop-hook status           say whether they're installed (exit 0 when all are). Entries
                                        in 0.1.0's bare form count as installed and add a line
                                        "Bellhop hooks: outdated ..."; install updates them
          bellhop-hook uninstall-all    remove everything Bellhop added to Claude Code, Codex and
                                        Antigravity: the hooks, Codex's trust of them, and Bellhop's
                                        usage status line; your own hooks and settings stay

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
          bellhop-hook agy-install      add Bellhop's named hook "bellhop" to ~/.gemini/config/hooks.json.
                                        Exit 5 hooks.json could not be read, parsed or changed, 6 the name
                                        "bellhop" is somebody else's
          bellhop-hook agy-uninstall    remove it (only when it is Bellhop's); the file goes too when
                                        nothing else was in it
          bellhop-hook agy-status       exit 0 installed, 1 not installed, 2 installed but different
                                        (needs repair), 5 hooks.json unreadable
          bellhop-hook agy-statusline-install    enable Bellhop usage in Antigravity when no other status
                                        line is set (~/.gemini/antigravity-cli/settings.json)
          bellhop-hook agy-statusline-uninstall  remove the status line Bellhop installed
          bellhop-hook agy-statusline-status     exit 0 installed, 1 not installed, 2 another status line
                                        is set, 3 settings.json unreadable or not JSON
          bellhop-hook harness-config read <claude|codex> [--cwd <folder>] [--models]
                                        print one JSON snapshot of the settings the Agents page shows:
                                        Claude's settings files, or Codex's config through its app-server
                                        (--models adds Codex's model list). Only the catalog's keys are
                                        printed. Exit 2 bad arguments, 3 settings.json is not JSON, 4 no
                                        Codex, 5 Codex gave no usable answer, 6 settings.json unreadable
          bellhop-hook harness-config write '<request>'
                                        apply one guarded settings change (a JSON request, the
                                        snapshot's version echoed back) and print one JSON result.
                                        Claude's settings.json is edited as text after a backup;
                                        Codex's config goes through its app-server. Exit 0 written,
                                        1 refused or failed (the result says which), 2 bad arguments
          bellhop-hook notify --source NAME (--clear | --id ID --kind KIND [--urgency LEVEL] --title TEXT [...]) [--timeout 2]
                                        publish a single-notice external snapshot to Bellhop's
                                        external.sock. Each --source owns a level-triggered snapshot
                                        (1 notice per --source replaces prior notices from that
                                        source; --clear sends notices: []; --source doorman is
                                        reserved). Run `bellhop-hook notify --help` for all flags.
                                        Exit 0 accepted, 1 error or rejected, 124 timeout

        With no arguments it reads one hook event on stdin, the way Claude Code calls it.
        With the argument `codex` it does the same for Codex, with `agy` for Antigravity.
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
guard let payload = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { exit(0) }
guard let dialect = HookDialect.of(hookAgent) else { exit(0) }

// Antigravity parses the hook's stdout, so its reply goes out before anything can drop the event.
if let reply = dialect.reply(to: payload) {
    print(reply)
    fflush(stdout)
}
guard let hookEvent = dialect.eventWithQuestionEllipses(from: payload) else { exit(0) }
let event = hookEvent.event

// MARK: Which process and terminal is this?

let processEnv = ProcessInfo.processInfo.environment
let walkedAgent = ProcessTree.firstNonShell(from: getppid())

var agentPid = walkedAgent?.pid ?? 0
var pidOverridden = false
if let override = processEnv["BELLHOP_PID"], !override.isEmpty {
    pidOverridden = true
    agentPid = Int32(override) ?? 0  // used by scripts/demo.sh
}

// Read start time and controlling terminal from the reported pid itself so an override never pairs
// one process's pid with an ancestor's tty, and omit start fields when the pid is gone or a zombie.
let agentEntry = agentPid > 0 ? ProcessTree.entry(of: agentPid) : nil

var tty = ""
if let p = agentEntry, p.tdev != -1, let name = devname(p.tdev, S_IFCHR) {
    let s = String(cString: name)
    if s != "??" { tty = s }
}

let envKeys = [
    "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "__CFBundleIdentifier", "ITERM_SESSION_ID",
    "TMUX", "TMUX_PANE", "WEZTERM_PANE", "KITTY_WINDOW_ID", "GHOSTTY_RESOURCES_DIR",
    "CLAUDE_CODE_ENTRYPOINT",
]
var env: [String: String] = [:]
for k in envKeys { if let v = processEnv[k], !v.isEmpty { env[k] = v } }

var envelope: [String: Any] = [
    "v": 1,
    "agent": hookAgent.rawValue,
    "pid": Int(agentPid),
    "pid_overridden": pidOverridden,
    "tty": tty,
    "ts": Date().timeIntervalSince1970,
    "env": env,
    "event": event,
]
if hookEvent.wholeEllipses != 0 { envelope[HookDialect.wholeQuestionEllipsesKey] = hookEvent.wholeEllipses }
if let agentEntry {
    envelope["pid_started"] = agentEntry.started
    envelope["pid_started_sec"] = NSNumber(value: agentEntry.startedExact.tvSec)
    envelope["pid_started_usec"] = NSNumber(value: agentEntry.startedExact.tvUsec)
}
if processEnv["BELLHOP_DEMO"] == "1" { envelope["synthetic"] = true }
// Set only on the agents Bellhop's own classifier command starts: those sessions are not the user's.
if processEnv["BELLHOP_CLASSIFIER"] == "1" { envelope["classifier"] = true }
guard let data = try? JSONSerialization.data(withJSONObject: envelope) else { exit(0) }

// MARK: Spool (so Bellhop knows about sessions that started while it was closed)

// Codex's hosted workers can share the root's session ID. Save child events separately.
if hookAgent == .codex {
    try? CodexSpool.save(envelope, in: spoolDir, home: CodexInstaller.codexHome)
} else {
    switch HookDialect.spool(for: event) {
    case .write(let name):
        try? FileManager.default.createDirectory(at: spoolDir, withIntermediateDirectories: true)
        try? data.write(to: spoolDir.appendingPathComponent(name), options: .atomic)
    case .remove(let name):
        try? FileManager.default.removeItem(at: spoolDir.appendingPathComponent(name))
    case .skip:
        break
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

    guard let addr = UnixSocketAddress(path: socketPath) else { return }
    guard addr.connect(fd) == 0 else { return }  // Bellhop isn't running: fine.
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

import BellhopSupport
import Darwin
import Foundation

/// What the app knows about Bellhop's Codex hooks, from the exit code of `bellhop-hook codex-status`.
enum CodexHookState: Equatable {
    case unknown, notInstalled, active, untrusted, needsReload, trustUnknown, error

    /// 0 trusted, 1 not installed, 2 untrusted, 3 trusted but a host needs a reload, 4 trust
    /// unknown (no codex, RPC failed), 5 hooks.json unparseable or unwritable. Anything else
    /// (a crash, the binary missing) is an error.
    init(exitCode: Int32) {
        switch exitCode {
        case 0: self = .active
        case 1: self = .notInstalled
        case 2: self = .untrusted
        case 3: self = .needsReload
        case 4: self = .trustUnknown
        default: self = .error
        }
    }

    /// Whether `codex-status` marked the line `, outdated`: 0.1.0's entries, which still work.
    static func isOutdated(output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("Codex hooks:") && line.contains(", outdated")
        }
    }

    /// The disabled status line at the top of the Codex block of the menu.
    var menuStatus: String {
        let detail: String
        switch self {
        case .unknown: detail = "checking..."
        case .notInstalled: detail = "not installed"
        case .active: detail = "active"
        case .untrusted: detail = "untrusted - reinstall"
        case .needsReload: detail = "restart Codex"
        case .trustUnknown: detail = "trust unknown"
        case .error: detail = "error"
        }
        return "Codex hooks: \(detail)"
    }

    /// Whether Bellhop's entries are in hooks.json, so "Remove" makes sense and "Install" reads "Reinstall".
    var installed: Bool {
        switch self {
        case .active, .untrusted, .needsReload, .trustUnknown: true
        case .unknown, .notInstalled, .error: false
        }
    }

    var installTitle: String { installed ? "Reinstall Codex Hooks" : "Install Codex Hooks" }
}

/// Runs the hook binary's Codex subcommands off the main thread and keeps the last result.
/// Everything is reported on `queue`; call it from there (the main queue in the app).
final class CodexHooks {
    typealias Runner = (_ executable: String, _ args: [String], _ completion: @escaping (Int32, String) -> Void) -> Void

    /// `codex-status` starts `codex app-server`, so a result is reused for this long.
    static let refreshInterval: TimeInterval = 5 * 60

    /// Outer deadline for `bellhop-hook codex-*`: exceeds `codex app-server`'s 20 s RPC deadline
    /// plus its close grace so the helper can close its child cleanly before being stopped.
    static let commandTimeout: TimeInterval = 25

    /// The parent environment keys `bellhop-hook codex-*` reads directly or forwards to `codex app-server`.
    static let childEnvironmentKeys = ChildEnvironment.codexAppServerKeys + [
        "BELLHOP_HOME", "CODEX_HOME", "BELLHOP_CODEX",
    ]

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

    static func liveRunner(timeout: TimeInterval = commandTimeout,
                           killGrace: TimeInterval = Run.defaultKillGrace,
                           schedule: Run.Schedule? = nil,
                           environment: @escaping () -> [String: String] = { childEnvironment() }) -> Runner {
        { executable, args, completion in
            Run.detached(executable, args, environment: environment(), timeout: timeout, killGrace: killGrace,
                         schedule: schedule, completion: completion)
        }
    }

    private(set) var state: CodexHookState = .unknown
    /// The last status said the hooks are in 0.1.0's form. They count as installed; this only lets
    /// Settings offer an Update.
    private(set) var outdated = false
    /// Called after `state` changes.
    var onChange: (() -> Void)?
    /// Called once when an install or uninstall command ends, whatever state it leaves.
    var onFinish: (() -> Void)?

    private let runner: Runner
    private let binary: String
    private let hooksURL: () -> URL
    private let now: () -> Date
    /// Bumped by every operation, so a slow older reply cannot overwrite a newer state.
    private var generation = 0
    /// When the last status check started, or the last install or uninstall answered.
    private var lastRefresh: Date?
    /// What the free pre-check saw at the last refresh; nil before one, or after an install answered.
    private var mentionedAtLastCheck: Bool?
    /// Installs and uninstalls in flight; a refresh would bump `generation` and discard their result.
    private var operations = 0

    init(binary: String = Paths.hookBinary.path,
         hooksURL: @escaping () -> URL = { CodexHooks.defaultHooksURL() },
         runner: @escaping Runner = CodexHooks.liveRunner(),
         now: @escaping () -> Date = Date.init) {
        self.binary = binary
        self.hooksURL = hooksURL
        self.runner = runner
        self.now = now
    }

    /// `($CODEX_HOME or ~/.codex)/hooks.json`
    static func defaultHooksURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let custom = environment["CODEX_HOME"] ?? ""
        let dir = custom.isEmpty
            ? home.appendingPathComponent(".codex", isDirectory: true)
            : URL(fileURLWithPath: custom, isDirectory: true)
        return dir.appendingPathComponent("hooks.json")
    }

    /// The cheap check that spares spawning anything: does hooks.json mention our binary at all?
    static func mentionsHook(at url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains("bellhop-hook")
    }

    /// Re-checks the hooks. Does nothing while an install or uninstall runs, and reuses the last
    /// status check when it is under `refreshInterval` old unless `force`, or unless the file
    /// pre-check now disagrees with the state: the file had no hooks last time (so the state is
    /// "not installed") and mentions ours now. A file that mentions our binary but still reports
    /// "not installed" (an entry from another app path) stays throttled. The pre-check is free and
    /// always runs.
    func refresh(force: Bool = false) {
        guard operations == 0 else { return }
        guard Self.mentionsHook(at: hooksURL()) else {
            mentionedAtLastCheck = false
            publish(.notInstalled, outdated: false, ifCurrent: begin())
            return
        }
        let appeared = mentionedAtLastCheck == false
        mentionedAtLastCheck = true
        if !force, !appeared, let last = lastRefresh, now().timeIntervalSince(last) < Self.refreshInterval {
            return
        }
        let mine = begin()
        lastRefresh = now()
        runner(binary, ["codex-status"]) { [weak self] code, output in
            self?.publish(CodexHookState(exitCode: code), outdated: CodexHookState.isOutdated(output: output), ifCurrent: mine)
        }
    }

    /// `codex-install` writes the hooks, has Codex trust them, and exits with the status code.
    func install(onConfigured: (() -> Void)? = nil) {
        let mine = begin()
        operations += 1
        runner(binary, ["codex-install"]) { [weak self] code, output in
            guard let self else { return }
            self.operations -= 1
            self.lastRefresh = self.now()  // the exit code is a full status check
            self.mentionedAtLastCheck = nil
            let state = CodexHookState(exitCode: code)
            if state.installed { onConfigured?() }
            self.publish(state, outdated: CodexHookState.isOutdated(output: output), ifCurrent: mine)
            self.onFinish?()
        }
    }

    /// `codex-uninstall` exits 0 on success and 5 on error; on success the file is re-checked.
    func uninstall(onConfigured: (() -> Void)? = nil) {
        let mine = begin()
        operations += 1
        runner(binary, ["codex-uninstall"]) { [weak self] code, _ in
            guard let self else { return }
            self.operations -= 1
            if code == 0 {
                onConfigured?()
                self.refresh(force: true)
            } else {
                self.publish(.error, outdated: false, ifCurrent: mine)
            }
            self.onFinish?()
        }
    }

    private func begin() -> Int {
        generation += 1
        return generation
    }

    private func publish(_ new: CodexHookState, outdated newOutdated: Bool, ifCurrent token: Int) {
        guard token == generation, new != state || newOutdated != outdated else { return }
        state = new
        outdated = newOutdated
        onChange?()
    }
}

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

    private(set) var state: CodexHookState = .unknown
    /// Called after `state` changes.
    var onChange: (() -> Void)?

    private let runner: Runner
    private let binary: String
    private let hooksURL: () -> URL
    /// Bumped by every operation, so a slow older reply cannot overwrite a newer state.
    private var generation = 0

    init(binary: String = Paths.hookBinary.path,
         hooksURL: @escaping () -> URL = { CodexHooks.defaultHooksURL() },
         runner: @escaping Runner = { Run.detached($0, $1, completion: $2) }) {
        self.binary = binary
        self.hooksURL = hooksURL
        self.runner = runner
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

    func refresh() {
        let mine = begin()
        guard Self.mentionsHook(at: hooksURL()) else {
            publish(.notInstalled, ifCurrent: mine)
            return
        }
        runner(binary, ["codex-status"]) { [weak self] code, _ in
            self?.publish(CodexHookState(exitCode: code), ifCurrent: mine)
        }
    }

    /// `codex-install` writes the hooks, has Codex trust them, and exits with the status code.
    func install() {
        let mine = begin()
        runner(binary, ["codex-install"]) { [weak self] code, _ in
            self?.publish(CodexHookState(exitCode: code), ifCurrent: mine)
        }
    }

    /// `codex-uninstall` exits 0 on success and 5 on error; on success the file is re-checked.
    func uninstall() {
        let mine = begin()
        runner(binary, ["codex-uninstall"]) { [weak self] code, _ in
            guard let self else { return }
            guard code == 0 else {
                self.publish(.error, ifCurrent: mine)
                return
            }
            self.refresh()
        }
    }

    private func begin() -> Int {
        generation += 1
        return generation
    }

    private func publish(_ new: CodexHookState, ifCurrent token: Int) {
        guard token == generation, new != state else { return }
        state = new
        onChange?()
    }
}

import Foundation

/// Runs one agent's hook commands and holds the last state. Called and calling back on the main queue.
protocol HookDriving: AnyObject {
    var state: HookState { get }
    /// Called after `state` changes.
    var onChange: (() -> Void)? { get set }
    /// Called once when an install or removal ends, whatever state it leaves.
    var onFinish: (() -> Void)? { get set }
    func refresh(force: Bool)
    /// `onConfigured` runs when the command has changed the agent's file, before the state settles.
    func run(_ command: HookCommand, onConfigured: @escaping () -> Void)
}

/// The subcommands of an agent whose hooks are plain `bellhop-hook` calls, and how to read them.
struct HookCommands {
    var status: String
    var install: String
    var uninstall: String
    /// The state a `status` answer means.
    var read: (_ code: Int32, _ output: String, _ previous: HookState) -> HookState
    /// The state after an install or removal exited non-zero.
    var failed: (_ code: Int32, _ output: String, _ previous: HookState) -> HookState
    /// A failed command's answer is one `status` cannot give, so it must not be overwritten by a
    /// status read already in flight.
    var failureOutlivesStatus: Bool

    static let claude = HookCommands(
        status: "status", install: "install", uninstall: "uninstall",
        read: { code, output, previous in HookState.claude(output: output, exitCode: code, previous: previous) },
        failed: { _, output, previous in previous.afterUpdateFailure(output: output) },
        failureOutlivesStatus: false)

    static let agy = HookCommands(
        status: "agy-status", install: "agy-install", uninstall: "agy-uninstall",
        read: { code, _, _ in HookState.agy(exitCode: code) },
        failed: { code, _, _ in HookState.agyFailure(exitCode: code) },
        failureOutlivesStatus: true)
}

/// Drives an agent whose hooks are `HookCommands` run through one runner.
final class CommandHookDriver: HookDriving {
    typealias Runner = (_ command: String, _ completion: @escaping (Int32, String) -> Void) -> Void

    private(set) var state = HookState()
    var onChange: (() -> Void)?
    var onFinish: (() -> Void)?

    private let commands: HookCommands
    private let runner: Runner
    /// Bumped by each `status` request, so only the latest answer is applied.
    private var epoch = 0
    /// Set when an install or removal has finished and its fresh status is on the way: whichever
    /// status answer arrives next ends the command, even if a later read superseded the first.
    private var endsRunning = false

    init(_ commands: HookCommands, run: @escaping Runner) {
        self.commands = commands
        self.runner = run
    }

    /// These reads are cheap, so `force` changes nothing.
    func refresh(force: Bool) {
        read(thenEnd: false)
    }

    func run(_ command: HookCommand, onConfigured: @escaping () -> Void) {
        let name = command == .installing ? commands.install : commands.uninstall
        runner(name) { [weak self] code, output in
            guard let self else { return }
            guard code == 0 else {
                if self.commands.failureOutlivesStatus {
                    self.epoch += 1
                    self.endsRunning = false
                }
                self.settle(self.commands.failed(code, output, self.state))
                self.onFinish?()
                return
            }
            onConfigured()
            self.read(thenEnd: true)
        }
    }

    private func read(thenEnd: Bool) {
        epoch += 1
        let mine = epoch
        if thenEnd { endsRunning = true }
        runner(commands.status) { [weak self] code, output in
            guard let self, self.epoch == mine else { return }
            let ends = self.endsRunning
            self.endsRunning = false
            self.settle(self.commands.read(code, output, self.state))
            if ends { self.onFinish?() }
        }
    }

    private func settle(_ new: HookState) {
        guard new != state else { return }
        state = new
        onChange?()
    }
}

// MARK: - Claude

extension HookState {
    /// Parses `Bellhop hooks: n/m events installed`. The exit code is deliberately ignored when the
    /// line parses: `status` exits 1 for "some but not all", which is a count, not a failure. Output
    /// that does not parse (including the installer's `Could not parse ...settings.json`) is a read
    /// failure; `previous` supplies the count to carry.
    static func claude(output: String, exitCode: Int32, previous: HookState = HookState()) -> HookState {
        let outdated = claudeOutdated(output: output)
        guard let (count, total) = claudeCount(in: output) else {
            return HookState(condition: .failed(.read), lastCount: previous.lastCount, outdated: outdated,
                             connectFailure: ConnectFailure(output: output))
        }
        var state = counted(count, of: total)
        state.outdated = outdated
        return state
    }

    /// The state after an install or uninstall exited non-zero, keeping what was last read.
    func afterUpdateFailure(output: String) -> HookState {
        HookState(condition: .failed(.update), lastCount: lastCount, outdated: outdated,
                  connectFailure: ConnectFailure(output: output))
    }

    /// Whether `status` said the entries are in the bare form 0.1.0 wrote: they count as installed
    /// (the line above reads 13/13) and still work, but would break if Bellhop were deleted. A line
    /// of its own, so nothing that reads the count changes.
    static func claudeOutdated(output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("Bellhop hooks: outdated")
        }
    }

    private static let claudePrefix = "Bellhop hooks: "
    private static let claudeSuffix = " events installed"

    private static func claudeCount(in output: String) -> (Int, Int)? {
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix(claudePrefix), text.hasSuffix(claudeSuffix) else { continue }
            let fraction = text.dropFirst(claudePrefix.count).dropLast(claudeSuffix.count)
            let parts = fraction.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let n = digits(parts[0]), let of = digits(parts[1]), of > 0, n <= of else { return nil }
            return (n, of)
        }
        return nil
    }

    private static func digits(_ text: Substring) -> Int? {
        text.isEmpty || !text.allSatisfy({ $0 >= "0" && $0 <= "9" }) ? nil : Int(text)
    }
}

// MARK: - Antigravity

extension HookState {
    /// The exit code of `bellhop-hook agy-status`: 0 installed as this build writes it, 1 not
    /// installed (no such hook, or the name is someone else's), 2 Bellhop's but different (a missing
    /// event, another app path, switched off), 5 hooks.json unreadable. Anything else (a crash, the
    /// binary missing) is a read failure.
    static func agy(exitCode: Int32) -> HookState {
        switch exitCode {
        case 0: HookState(condition: .installed)
        case 1: HookState(condition: .notInstalled)
        case 2: HookState(condition: .partial)
        default: HookState(condition: .failed(.read))
        }
    }

    /// The state after `agy-install` or `agy-uninstall` exited with `exitCode` other than 0: 6 is the
    /// name `"bellhop"` taken by a hook that is not Bellhop's (only an install answers this;
    /// `agy-status` reports that file as not installed), anything else (5 unreadable or not JSON, a
    /// crash, the binary missing) is a read failure.
    static func agyFailure(exitCode: Int32) -> HookState {
        HookState(condition: exitCode == 6 ? .nameTaken : .failed(.read))
    }
}

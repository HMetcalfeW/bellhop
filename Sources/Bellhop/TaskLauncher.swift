import AppKit
import BellhopSupport
import Darwin

enum TaskLauncher {
    typealias Deliver = (String, @escaping (Int32, String) -> Void) -> Void
    typealias Runner = (String, [String], @escaping (Int32, String) -> Void) -> Void

    /// How long after "started" a CLI that exits is still counted as a failed launch.
    static let settle: TimeInterval = 1

    /// How long `osascript` may take to hand the launch command to Terminal.
    static let openTerminalTimeout: TimeInterval = 15

    /// The only parent environment keys `osascript` receives; unrelated variables are dropped.
    static let terminalEnvironmentKeys = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
    ]

    static func terminalEnvironment(from parent: [String: String]) -> [String: String] {
        var env: [String: String] = [:]
        for key in terminalEnvironmentKeys {
            if let value = parent[key] { env[key] = value }
        }
        return env
    }

    /// Reads only the allowlisted keys through `getenv`, never copying unrelated environment values.
    static func terminalEnvironment() -> [String: String] {
        var env: [String: String] = [:]
        for key in terminalEnvironmentKeys {
            if let value = getenv(key) { env[key] = String(cString: value) }
        }
        return env
    }

    static func liveRunner(timeout: TimeInterval = openTerminalTimeout,
                           killGrace: TimeInterval = Run.defaultKillGrace,
                           schedule: Run.Schedule? = nil,
                           environment: @escaping () -> [String: String] = { terminalEnvironment() }) -> Runner {
        { exe, args, done in
            Run.detached(exe, args, environment: environment(), timeout: timeout, killGrace: killGrace,
                         schedule: schedule, completion: done)
        }
    }

    static var directory: URL { Paths.support.appendingPathComponent("launch", isDirectory: true) }

    static func command(hook: URL, id: UUID) -> String {
        "\(Jumper.shellQuote(hook.path)) launch \(id.uuidString)"
    }

    static func start(_ spec: TaskLaunch, completion: @escaping (String?) -> Void) {
        start(spec, destination: .default, completion: completion)
    }

    static func start(_ spec: TaskLaunch, destination: TerminalDestination, driver: TerminalDriver = .live(),
                      hook: URL = Paths.hookBinary, directory: URL = TaskLauncher.directory,
                      timeout: TimeInterval = openTerminalTimeout, settle: TimeInterval = TaskLauncher.settle,
                      now: @escaping () -> Date = Date.init, completion: @escaping (String?) -> Void) {
        start(spec, hook: hook, directory: directory, timeout: timeout, settle: settle, now: now,
              delivery: { driver.deliver($0, to: destination, completion: $1) }, completion: completion)
    }

    /// `now` is the clock the timeout and the settle window run on, so a test moves it by hand instead of waiting.
    static func start(_ spec: TaskLaunch, hook: URL, directory: URL, timeout: TimeInterval,
                      settle: TimeInterval = TaskLauncher.settle, now: @escaping () -> Date = Date.init,
                      deliver: Deliver, completion: @escaping (String?) -> Void) {
        start(spec, hook: hook, directory: directory, timeout: timeout, settle: settle, now: now,
              delivery: { command, reply in
                  deliver(command) { reply(TerminalDriver.processError(status: $0, output: $1)) }
              }, completion: completion)
    }

    private static func start(_ spec: TaskLaunch, hook: URL, directory: URL, timeout: TimeInterval,
                              settle: TimeInterval, now: @escaping () -> Date,
                              delivery: (String, @escaping (TerminalDestinationError?) -> Void) -> Void,
                              completion: @escaping (String?) -> Void) {
        guard FileManager.default.isExecutableFile(atPath: hook.path) else {
            completion("The Bellhop launcher is missing. Reinstall Bellhop and try again.")
            return
        }
        let id: UUID
        do {
            id = try spec.publish(in: directory)
        } catch {
            completion("Could not prepare the launch. Check the selected folder and try again.")
            return
        }
        let launch = PendingLaunch(id: id, directory: directory, harness: spec.harness,
                                   deadline: now().addingTimeInterval(timeout), settle: settle, now: now,
                                   completion: completion)
        delivery(command(hook: hook, id: id)) { [weak launch] error in
            launch?.terminalFinished(error)
        }
        launch.poll()
    }

    /// `run` is the one place a process starts, so a test can record it instead of opening Terminal.
    static func openTerminal(_ command: String, running: Bool = !NSRunningApplication
                                .runningApplications(withBundleIdentifier: Jumper.terminalBundle).isEmpty,
                             executable: String = Jumper.osascript,
                             run: Runner = liveRunner(),
                             completion: @escaping (Int32, String) -> Void) {
        // The command is typed into Terminal's line editor: a control character in the launcher's path
        // would act as a keystroke. The path is not logged, since it is the text that is refused.
        guard Jumper.isTypeable(command) else {
            NSLog("Bellhop: not opening Terminal: the launcher path holds a control character")
            completion(1, "")
            return
        }
        let script = Jumper.resumeScript(Jumper.resumePlan(terminalRunning: running), command: command)
        run(executable, ["-e", script], completion)
    }

    private final class PendingLaunch {
        let id: UUID
        let directory: URL
        let harness: TaskHarness
        let deadline: Date
        let settle: TimeInterval
        let now: () -> Date
        var completion: ((String?) -> Void)?
        /// Set when "started" arrives: until then the CLI may still exit, and that is a failed launch.
        var settleEnd: Date?

        init(id: UUID, directory: URL, harness: TaskHarness, deadline: Date, settle: TimeInterval,
             now: @escaping () -> Date, completion: @escaping (String?) -> Void) {
            self.id = id
            self.directory = directory
            self.harness = harness
            self.deadline = deadline
            self.settle = settle
            self.now = now
            self.completion = completion
        }

        func terminalFinished(_ error: TerminalDestinationError?) {
            // Terminal can fail while activating a window after handing off the command.
            // If the helper already claimed it, only its acknowledgement can settle the launch.
            guard completion != nil, let error, TaskLaunch.revoke(id, in: directory) else { return }
            finish(error.message)
        }

        func poll() {
            guard completion != nil else { return }
            if settleEnd == nil, let receipt = TaskLaunch.takeReceipt(for: id, in: directory) {
                guard receipt == .started else { return finish(message(for: receipt)) }
                settleEnd = now().addingTimeInterval(settle)
            }
            if let settleEnd {
                if TaskLaunch.takeExit(for: id, in: directory) != nil {
                    finish("\(harness.name) exited right away. Check Terminal.")
                } else if now() >= settleEnd {
                    finish(nil)
                } else {
                    let wait = min(0.1, max(0, settleEnd.timeIntervalSince(now())))
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.poll() }
                }
            } else if now() >= deadline {
                let revoked = TaskLaunch.revoke(id, in: directory)
                if let receipt = TaskLaunch.takeReceipt(for: id, in: directory) {
                    // "started" that lands as the timeout ends still gets its settle window.
                    guard receipt == .started else { return finish(message(for: receipt)) }
                    settleEnd = now().addingTimeInterval(settle)
                    poll()
                } else {
                    finish(revoked ? "Terminal didn’t start the launcher in time. Try again."
                           : "Couldn’t confirm \(harness.name) started. Check Terminal before trying again.")
                }
            } else {
                let wait = min(0.1, max(0, deadline.timeIntervalSince(now())))
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.poll() }
            }
        }

        private func finish(_ message: String?) {
            let reply = completion
            completion = nil
            TaskLaunch.discard(id, in: directory)
            reply?(message)
        }

        private func message(for receipt: TaskLaunch.Receipt) -> String? {
            switch receipt {
            case .started: nil
            case .folder: "The selected folder is unavailable. Choose another folder."
            case .prompt: "The prompt is invalid. Check it and try again."
            case .request: "The launch request expired or could not be read. Try again."
            case .missingCLI: "\(harness.name) CLI not found. Install it or add it to Terminal’s PATH."
            case .executable: "Could not start \(harness.name). Check the CLI installation in Terminal."
            }
        }
    }
}

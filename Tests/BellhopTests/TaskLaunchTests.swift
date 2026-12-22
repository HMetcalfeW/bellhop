import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct TaskLaunchTests {
    init() { _ = TestEnv.support }

    @Test func privateHandoffIsRemovedBeforeItCanBeReused() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "Keep \"quotes\"\nand $(one argument)")
        let id = try spec.publish(in: launch)
        let file = launch.appendingPathComponent("\(id.uuidString).json")
        #expect(permissions(launch) == 0o700)
        #expect(permissions(file) == 0o600)
        #expect(try TaskLaunch.consume(id, in: launch) == spec)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(throws: TaskLaunch.Failure.unavailable) { try TaskLaunch.consume(id, in: launch) }
        let hook = dir.appendingPathComponent("a 'quoted' Bellhop/bellhop-hook")
        let command = TaskLauncher.command(hook: hook, id: id)
        #expect(command == "\(Jumper.shellQuote(hook.path)) launch \(id.uuidString)")
        #expect(!command.contains(spec.prompt))
    }

    @Test(arguments: ["\n", "\r", "\u{03}", "\u{15}", "\u{1B}", "\u{7F}", "\u{85}", "\u{2028}", "\u{2029}"])
    func aControlCharacterInTheLauncherPathNeverReachesTerminal(_ control: String) {
        let hook = URL(fileURLWithPath: "/Applications/Bell\(control)hop/bellhop-hook")
        var ran: [[String]] = []
        var results: [(Int32, String)] = []
        TaskLauncher.openTerminal(TaskLauncher.command(hook: hook, id: UUID()), running: true,
                                  run: { _, args, _ in ran.append(args) }, completion: { results.append(($0, $1)) })
        #expect(ran.isEmpty)
        #expect(results.count == 1)
        #expect(results.first?.0 != 0)
        #expect(results.first?.1 == "")
    }

    @Test func aPlainLauncherPathUsesTerminalsScriptingCommand() {
        let hook = URL(fileURLWithPath: "/Applications/Bell hop's/bellhop-hook")
        var ran: [(exe: String, args: [String])] = []
        TaskLauncher.openTerminal(TaskLauncher.command(hook: hook, id: UUID()), running: true,
                                  run: { exe, args, _ in ran.append((exe, args)) }, completion: { _, _ in })
        #expect(ran.count == 1)
        #expect(ran.first?.exe == "/usr/bin/osascript")
        #expect(ran.first?.args.last?.contains("do script") == true)
    }

    @Test func terminalEnvironmentKeepsAllowlistedKeysAndDropsSecrets() {
        let parent: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "HOME": "/Users/example",
            "USER": "example",
            "LOGNAME": "example",
            "TMPDIR": "/var/folders/x/T/",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LC_CTYPE": "UTF-8",
            "AWS_SECRET_ACCESS_KEY": "secret-aws",
            "GITHUB_TOKEN": "ghp_secret",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "OPENAI_API_KEY": "sk-openai-secret",
            "SSH_AUTH_SOCK": "/tmp/ssh.sock",
            "TMUX": "/tmp/tmux.sock,1,0",
        ]
        let filtered = TaskLauncher.terminalEnvironment(from: parent)
        for key in TaskLauncher.terminalEnvironmentKeys {
            #expect(filtered[key] == parent[key], "\(key) should pass through")
        }
        for secret in ["AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "SSH_AUTH_SOCK", "TMUX"] {
            #expect(filtered[secret] == nil, "\(secret) must not reach osascript")
        }
        #expect(TaskLauncher.terminalEnvironment(from: [:]).isEmpty)
        #expect(TaskLauncher.terminalEnvironment(from: ["PATH": "/usr/bin"]) == ["PATH": "/usr/bin"])
        #expect(Set(TaskLauncher.terminalEnvironment().keys).isSubset(of: Set(TaskLauncher.terminalEnvironmentKeys)))
    }

    @Test func openTerminalLiveRunnerStripsUnlistedEnvironmentAndTimesOutHungProcess() async throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-open-terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeScript(_ name: String, _ body: String) throws -> String {
            let url = dir.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }

        let envScript = try makeScript("env.sh", "exec /usr/bin/env")
        let hungScript = try makeScript("hung.sh", "exec /bin/sleep 600")
        let parent = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/example",
            "LANG": "en_US.UTF-8",
            "AWS_SECRET_ACCESS_KEY": "secret-aws",
            "GITHUB_TOKEN": "ghp_secret",
        ]
        let neverFires = Run.Schedule { _, _ in }

        let envResult: (Int32, String) = await withCheckedContinuation { cont in
            TaskLauncher.openTerminal(
                "echo ok", running: true, executable: envScript,
                run: TaskLauncher.liveRunner(schedule: neverFires, environment: { TaskLauncher.terminalEnvironment(from: parent) })
            ) { cont.resume(returning: ($0, $1)) }
        }
        #expect(envResult.0 == 0)
        #expect(envResult.1.contains("PATH=/usr/bin:/bin"))
        #expect(envResult.1.contains("LANG=en_US.UTF-8"))
        #expect(!envResult.1.contains("AWS_SECRET_ACCESS_KEY"))
        #expect(!envResult.1.contains("GITHUB_TOKEN"))
        #expect(!envResult.1.contains("secret-aws"))

        final class Armed: @unchecked Sendable {
            private let lock = NSLock()
            private var value: (TimeInterval, DispatchWorkItem)?
            func set(_ seconds: TimeInterval, _ work: DispatchWorkItem) { lock.withLock { value = (seconds, work) } }
            func get() -> (TimeInterval, DispatchWorkItem)? { lock.withLock { value } }
        }
        let armed = Armed()
        let schedule = Run.Schedule { seconds, work in armed.set(seconds, work) }
        let (statuses, sink) = AsyncStream.makeStream(of: Int32.self)
        TaskLauncher.openTerminal("echo ok", running: true, executable: hungScript,
                                  run: TaskLauncher.liveRunner(schedule: schedule)) { code, _ in
            sink.yield(code)
            sink.finish()
        }
        let (seconds, work) = try #require(armed.get(), "Expected openTerminal liveRunner to arm a deadline.")
        #expect(seconds == TaskLauncher.openTerminalTimeout)
        work.perform()
        var hungCode: Int32?
        for await value in statuses { hungCode = value; break }
        #expect(hungCode == SIGTERM)
    }

    @Test func expiredRequestIsConsumedAndSymlinkDirectoryRefused() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let now = Date()
        let spec = TaskLaunch(harness: .codex, cwd: dir.path, prompt: "hello", now: now)
        let id = try spec.publish(in: launch)
        #expect(throws: TaskLaunch.Failure.expired) {
            try TaskLaunch.consume(id, in: launch, now: now.addingTimeInterval(121))
        }
        #expect(throws: TaskLaunch.Failure.unavailable) { try TaskLaunch.consume(id, in: launch, now: now) }
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: launch)
        #expect(throws: TaskLaunch.Failure.unavailable) { try spec.publish(in: link) }
    }

    @Test func receiptCanOnlyBeWrittenOnceAndCannotBeRecreated() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "A private draft")
        let launch = dir.appendingPathComponent("launch")
        let id = try spec.publish(in: launch)
        let receipt = launch.appendingPathComponent("\(id.uuidString).receipt")
        #expect(permissions(receipt) == 0o600)
        #expect(TaskLaunch.takeReceipt(for: id, in: launch) == nil)
        _ = try TaskLaunch.consume(id, in: launch)
        TaskLaunch.acknowledge(.started, for: id, in: launch)
        TaskLaunch.acknowledge(.folder, for: id, in: launch)
        #expect(try String(contentsOf: receipt, encoding: .utf8) == "started")
        #expect(TaskLaunch.takeReceipt(for: id, in: launch) == .started)
        TaskLaunch.acknowledge(.started, for: id, in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path) == ["\(id.uuidString).exit"])
        TaskLaunch.discard(id, in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @Test func receiptRejectsSymlinksAndUnsafeModesAndExpiresWithRequest() throws {
        let dir = try scratch()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hello")
        let launch = dir.appendingPathComponent("launch")
        let id = try spec.publish(in: launch)
        let receipt = launch.appendingPathComponent("\(id.uuidString).receipt")
        let outside = dir.appendingPathComponent("outside")
        try fm.moveItem(at: receipt, to: outside)
        try fm.createSymbolicLink(at: receipt, withDestinationURL: outside)
        TaskLaunch.acknowledge(.started, for: id, in: launch)
        #expect(try Data(contentsOf: outside).isEmpty)
        try Data("started".utf8).write(to: outside)
        #expect(TaskLaunch.takeReceipt(for: id, in: launch) == nil)
        try fm.removeItem(at: receipt)
        try fm.copyItem(at: outside, to: receipt)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: receipt.path)
        #expect(TaskLaunch.takeReceipt(for: id, in: launch) == nil)
        TaskLaunch.removeExpired(in: launch, now: Date().addingTimeInterval(TaskLaunch.lifetime + 5))
        #expect(try fm.contentsOfDirectory(atPath: launch.path).isEmpty)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "started")
    }

    @MainActor @Test func terminalDeliveryWaitsForTheStartupReceipt() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .codex, cwd: dir.path, prompt: "hello")
        var finished = false
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(spec, in: launch, clock: clock) { id, deliveryFinished in
                deliveryFinished(0, "")
                DispatchQueue.main.async {
                    #expect(!finished)
                    #expect((try? TaskLaunch.consume(id, in: launch)) == spec)
                    TaskLaunch.acknowledge(.started, for: id, in: launch)
                    clock.passSettleWindow(for: id, in: launch)
                }
            } completion: { message in
                finished = true
                done.resume(returning: message)
            }
        }
        #expect(message == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test(arguments: [TaskLaunch.Receipt.folder, .prompt, .request, .missingCLI, .executable])
    func failedStartupKeepsDraftAndCleansSpool(receipt: TaskLaunch.Receipt) async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let model = NewTaskModel()
        model.finishChoosing(dir)
        model.select(.codex)
        model.prompt = "Keep the draft"
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            model.launch { spec, _, reply in
                start(spec, in: launch) { id, deliveryFinished in
                    _ = try? TaskLaunch.consume(id, in: launch)
                    TaskLaunch.acknowledge(receipt, for: id, in: launch)
                    deliveryFinished(1, "Terminal could not activate after dispatch")
                } completion: { message in
                    reply(message)
                    done.resume()
                }
            } didLaunch: { Issue.record("A failed launch closed the task form.") }
        }
        switch receipt {
        case .folder: #expect(model.message?.contains("folder is unavailable") == true)
        case .prompt: #expect(model.message?.contains("prompt is invalid") == true)
        case .request: #expect(model.message?.contains("request expired") == true)
        case .missingCLI: #expect(model.message?.contains("Codex CLI not found") == true)
        case .executable: #expect(model.message?.contains("Could not start Codex") == true)
        case .started: Issue.record("Expected a failure receipt.")
        }
        #expect(model.prompt == "Keep the draft")
        #expect(!model.launching)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test(arguments: [false, true])
    func missingReceiptTimesOutAndRevokesTheRequest(claimed: Bool) async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hello")
        var request: UUID?
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(spec, in: launch, clock: clock) { id, _ in
                request = id
                if claimed { _ = try? TaskLaunch.consume(id, in: launch) }
                clock.advance(3)
            } completion: { done.resume(returning: $0) }
        }
        #expect(message?.contains(claimed ? "Couldn’t confirm Claude started" : "launcher in time") == true)
        let id = try #require(request)
        #expect(throws: TaskLaunch.Failure.unavailable) { try TaskLaunch.consume(id, in: launch) }
        TaskLaunch.acknowledge(.started, for: id, in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test func aLaunchTimesOutOnItsClockNotTheWallClock() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hello")
        // The clock stands still, so a 10 ms timeout cannot pass while the receipt is on its way.
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(spec, in: launch, timeout: 0.01, clock: clock) { id, _ in
                _ = try? TaskLaunch.consume(id, in: launch)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    TaskLaunch.acknowledge(.started, for: id, in: launch)
                    clock.passSettleWindow(for: id, in: launch)
                }
            } completion: { done.resume(returning: $0) }
        }
        #expect(message == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test(arguments: [
        (Int32(1), "Not authorized to send Apple events. (-1743)", "Allow Bellhop to control Terminal in Automation settings."),
        (Int32(1), "Terminal is unavailable (-17430); diagnostic code -1743", "Could not open Terminal. Check that Terminal is available and try again."),
        (SIGTERM, "", "Terminal didn’t start the launcher in time. Try again."),
        (SIGKILL, "", "Terminal didn’t start the launcher in time. Try again."),
        (Int32(1), "execution error: AppleEvent timed out. (-1712)", "Terminal didn’t start the launcher in time. Try again."),
    ])
    func terminalDispatchFailureRevokesRequest(status: Int32, output: String, expected: String) async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hello")
        let message: String? = await withCheckedContinuation { done in
            start(spec, in: launch) { id, deliveryFinished in
                deliveryFinished(status, output)
                #expect(throws: TaskLaunch.Failure.unavailable) { try TaskLaunch.consume(id, in: launch) }
            } completion: { done.resume(returning: $0) }
        }
        #expect(message == expected)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @Test func missingAndDuplicateHistoryFoldersAreFiltered() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let past = dir.appendingPathComponent("old checkout")
        try FileManager.default.createDirectory(at: past, withIntermediateDirectories: false)
        let alias = dir.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: past)
        var live = session()
        live.cwd = dir.path
        let history = [past, alias, dir, dir.appendingPathComponent("missing")].enumerated().map { index, url in
            HistoryEntry(id: "\(index)", cwd: url.path, title: "Fixture", lastActive: at(Double(10 - index)))
        }
        #expect(NewTaskModel.recentFolders(sessions: [live], history: history) == [dir.path, past.path])
    }

    @Test func launchUsesManualHarnessAndFolderAndKeepsDraftOnFailure() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = NewTaskModel()
        var requests: [TaskLaunch] = []
        var completion: ((String?) -> Void)?
        var successes = 0
        func start(_ spec: TaskLaunch, destination: TerminalDestination, reply: @escaping (String?) -> Void) {
            requests.append(spec)
            completion = reply
        }
        model.launch(using: start) { successes += 1 }
        #expect(requests.isEmpty && model.message != nil)
        #expect(model.beginChoosing())
        #expect(!model.beginChoosing())
        model.finishChoosing(dir)
        model.select(.codex)
        model.prompt = "--sandbox"
        model.launch(using: start) { successes += 1 }
        #expect(requests.isEmpty && model.message?.contains("dash") == true)
        model.prompt = "hello"
        model.launch(using: start) { successes += 1 }
        model.launch(using: start) { successes += 1 }
        #expect(requests.map(\.arguments) == [["codex", " hello"]])
        #expect(requests.first?.cwd == dir.path)
        #expect(model.holdsOpen)
        let firstCompletion = completion
        completion?("Terminal failed")
        #expect(model.prompt == "hello" && model.message == "Terminal failed" && !model.holdsOpen)
        model.launch(using: start) { successes += 1 }
        firstCompletion?(nil)
        #expect(model.prompt == "hello" && model.launching && successes == 0)
        completion?(nil)
        #expect(model.prompt.isEmpty && successes == 1)
    }

    @Test func acknowledgementPreservesEditsMadeWhileLaunching() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = NewTaskModel()
        model.finishChoosing(dir)
        model.prompt = "Original draft"
        var completion: ((String?) -> Void)?
        model.launch { _, _, reply in completion = reply } didLaunch: {
            Issue.record("The edited draft should stay open.")
        }
        model.prompt = "Edited draft"
        completion?(nil)
        #expect(model.prompt == "Edited draft" && !model.launching)
    }

    @Test func usageStripAndNewTaskFitWithinPanel() {
        let ui = IslandUI()
        let sessions = (0..<30).map { session("\($0)") }
        let original = Metrics.bodySize(.expanded, ui, sessions, [])
        let now = Date()
        ui.taskUsage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support,
                                 claudeStatus: .absent, agyStatus: .absent, showCodex: false)
        #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == original.height, "all providers disabled")

        let withoutAgy = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: .installed)
        ui.taskUsage = withoutAgy
        #expect(withoutAgy.stripLines(now: now) == [.claude, .codex])
        #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == original.height + UsageStrip.height,
                "Claude and Codex reserve the strip while waiting for readings")

        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support,
                              claudeStatus: .installed, agyStatus: .installed)
        ui.taskUsage = usage
        #expect(usage.stripLines(now: now) == [.claude, .codex, .agy])
        #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == original.height + UsageStrip.height,
                "Antigravity fits in the same strip while waiting for readings")
        let window = LimitWindow(minutes: 300, used: 10, reset: nil)!
        for source in UsageSource.allCases {
            usage.record(UsageReading(windows: [window], seenAt: now), for: source)
        }
        #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == original.height + UsageStrip.height)
        let size = Metrics.panelSize(notch: ui.notch)
        for newTask in [false, true] {
            ui.newTaskOpen = newTask
            let frame = Metrics.windowSize(for: Metrics.frameSize(.expanded, ui, sessions, []), .expanded)
            #expect(frame.height <= size.height)
            #expect(frame.width <= size.width)
        }
    }

    @MainActor @Test func expandedIslandOpensTheFormAndRoutesItsLaunch() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let usage = TaskUsage(codexRoot: dir, support: dir, hook: dir.appendingPathComponent("unused-hook"))
        let controller = IslandController(store: SessionStore(), history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: usage)
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.ui.taskUsage = usage
        controller.ui.newTaskModel = controller.newTaskModel
        controller.ui.mode = .expanded
        controller.scheduleClose = { _, _ in }
        controller.perform(.newTask(.open))
        #expect(controller.ui.newTaskOpen)
        controller.newTaskModel.focus(true)
        #expect(controller.keyGoesToField(keyCode: KeyPolicy.returnKey))
        #expect(!controller.keyGoesToField(keyCode: KeyPolicy.escape))
        controller.perform(.newTask(.selectHarness(.codex)))
        controller.newTaskModel.finishChoosing(dir)
        controller.newTaskModel.prompt = "Check the changes"
        var request: TaskLaunch?
        controller.startTask = { spec, _, done in
            request = spec
            done(nil)
        }
        controller.perform(.newTask(.launch))
        #expect(request?.arguments == ["codex", "Check the changes"])
        #expect(request?.cwd == dir.path)
        #expect(controller.ui.mode == .collapsed && !controller.ui.newTaskOpen)
    }

    private func scratch() throws -> URL {
        let dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    private func permissions(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int
    }

    private func start(_ spec: TaskLaunch, in directory: URL, timeout: TimeInterval = 2,
                       clock: LaunchClock = LaunchClock(),
                       deliver: (UUID, @escaping (Int32, String) -> Void) -> Void,
                       completion: @escaping (String?) -> Void) {
        TaskLauncher.start(spec, hook: URL(fileURLWithPath: "/usr/bin/true"), directory: directory, timeout: timeout,
                           now: clock.now) {
            command, finished in
            guard let id = command.split(separator: " ").last.flatMap({ UUID(uuidString: String($0)) }) else {
                Issue.record("The Terminal command did not contain a request UUID.")
                finished(-1, "")
                return
            }
            deliver(id, finished)
        } completion: { completion($0) }
    }
}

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
        func start(_ spec: TaskLaunch, reply: @escaping (String?) -> Void) {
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
        completion?("Terminal failed")
        #expect(model.prompt == "hello" && model.message == "Terminal failed" && !model.holdsOpen)
        model.launch(using: start) { successes += 1 }
        completion?(nil)
        #expect(model.prompt.isEmpty && successes == 1)
    }

    @Test func usageStripAndNewTaskFitWithinPanel() {
        let ui = IslandUI()
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: .installed)
        let sessions = (0..<30).map { session("\($0)") }
        let original = Metrics.bodySize(.expanded, ui, sessions, [])
        ui.taskUsage = usage
        #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == original.height, "no data, no strip")
        for harness in TaskHarness.allCases {
            let window = LimitWindow(minutes: 300, used: 10, reset: nil)!
            usage.record(UsageReading(windows: [window], seenAt: Date()), for: harness)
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
        let usage = TaskUsage(codexRoot: dir, support: dir)
        let controller = IslandController(store: SessionStore(), history: HistoryStore(preview: []), taskUsage: usage)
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
        controller.startTask = { spec, done in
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
}

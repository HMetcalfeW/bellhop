import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// A clock a test moves by hand. Frozen, a launch never times out or settles however loaded the machine is.
final class LaunchClock: @unchecked Sendable {
    private(set) var date = Date(timeIntervalSince1970: 1_000_000)
    private(set) var reads = 0
    func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
    var now: () -> Date { { [self] in reads += 1; return date } }

    /// Runs `action` on the main queue once `condition` holds; it waits on state, not on a deadline.
    func when(_ condition: @escaping () -> Bool, then action: @escaping () -> Void) {
        guard !condition() else { return action() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { self.when(condition, then: action) }
    }

    /// Moves the clock past the settle window once the launcher has taken the `started` receipt, so the
    /// window it opens is already over. Advancing earlier would open the window in the future.
    func passSettleWindow(for id: UUID, in directory: URL) {
        let receipt = directory.appendingPathComponent("\(id.uuidString).receipt")
        when({ !FileManager.default.fileExists(atPath: receipt.path) }) { self.advance(TaskLauncher.settle + 1) }
    }
}

@Suite struct TaskLaunchChoiceTests {
    init() { _ = TestEnv.support }

    private static let forbidden: Set<String> = [
        "--dangerously-skip-permissions", "--permission-mode", "--dangerously-bypass-approvals-and-sandbox",
        "-a", "--ask-for-approval", "-s", "--sandbox", "-p", "--profile", "--full-auto",
    ]

    // MARK: the command

    struct CommandCase {
        let harness: TaskHarness
        let model: String?
        let effort: String?
        let prompt: String
        let expected: [String]
    }

    static let commands: [CommandCase] = [
        CommandCase(harness: .claude, model: nil, effort: nil, prompt: "", expected: ["claude"]),
        CommandCase(harness: .claude, model: "opus", effort: nil, prompt: "", expected: ["claude", "--model", "opus"]),
        CommandCase(harness: .claude, model: nil, effort: "high", prompt: "", expected: ["claude", "--effort", "high"]),
        CommandCase(harness: .claude, model: "opus", effort: "high", prompt: "fix it",
                    expected: ["claude", "--model", "opus", "--effort", "high", "fix it"]),
        CommandCase(harness: .claude, model: "opus[1m]", effort: "max", prompt: "hello",
                    expected: ["claude", "--model", "opus[1m]", "--effort", "max", " hello"]),
        CommandCase(harness: .claude, model: nil, effort: nil, prompt: "fix it", expected: ["claude", "fix it"]),
        CommandCase(harness: .codex, model: nil, effort: nil, prompt: "", expected: ["codex"]),
        CommandCase(harness: .codex, model: "gpt-6.2-sol", effort: nil, prompt: "",
                    expected: ["codex", "-m", "gpt-6.2-sol"]),
        CommandCase(harness: .codex, model: nil, effort: "high", prompt: "",
                    expected: ["codex", "-c", "model_reasoning_effort=\"high\""]),
        CommandCase(harness: .codex, model: "gpt-6.2-sol", effort: "ultra", prompt: "fix it",
                    expected: ["codex", "-m", "gpt-6.2-sol", "-c", "model_reasoning_effort=\"ultra\"", "fix it"]),
        CommandCase(harness: .codex, model: "gpt-6.2-sol", effort: "low", prompt: "delete",
                    expected: ["codex", "-m", "gpt-6.2-sol", "-c", "model_reasoning_effort=\"low\"", " delete"]),
        CommandCase(harness: .codex, model: nil, effort: nil, prompt: "hello", expected: ["codex", " hello"]),
    ]

    @Test(arguments: commands)
    func theCommandCarriesExactlyTheChoice(_ item: CommandCase) throws {
        let spec = TaskLaunch(harness: item.harness, cwd: "/", prompt: item.prompt, model: item.model, effort: item.effort)
        try spec.validate()
        #expect(spec.arguments == item.expected)
    }

    @Test func aRequestWithoutAChoiceKeepsTheOldCommandAndStillDecodes() throws {
        let old = #"{"v":1,"harness":"codex","cwd":"/","prompt":"hello","created":\#(Date().timeIntervalSince1970)}"#
        let spec = try JSONDecoder().decode(TaskLaunch.self, from: Data(old.utf8))
        try spec.validate()
        #expect(spec.model == nil && spec.effort == nil)
        #expect(spec.arguments == ["codex", " hello"])
        let encoded = try String(decoding: JSONEncoder().encode(spec), as: UTF8.self)
        #expect(!encoded.contains("model") && !encoded.contains("effort"))
    }

    @Test func theChoiceSurvivesThePrivateHandoff() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "go", model: "sonnet", effort: "xhigh")
        let id = try spec.publish(in: launch)
        let taken = try TaskLaunch.consume(id, in: launch)
        #expect(taken == spec)
        #expect(taken.arguments == ["claude", "--model", "sonnet", "--effort", "xhigh", " go"])
    }

    // MARK: no forbidden flag

    private static let models: [String?] = [
        nil, "opus", "sonnet", "haiku", "fable", "claude-opus-5-5", "opus[1m]", "gpt-6.2-sol", "arn:aws:bedrock/x@1",
        "-p", "--profile", "--sandbox", "-a", "a b", "x\"y", "x;y", "$(id)", "x\ny", "é", "",
        String(repeating: "m", count: 129), "m --full-auto",
    ]
    private static let efforts: [String?] = [
        nil, "low", "medium", "high", "xhigh", "max", "ultra", "-s", "--sandbox", "high\"", "high\nx",
        "x\"\napproval_policy=\"never", "HIGH", "", String(repeating: "e", count: 17),
    ]

    @Test func noValidRequestEverNamesAForbiddenOptionOrAnUnexpectedOne() {
        var checked = 0
        for harness in TaskHarness.allCases {
            for model in Self.models {
                for effort in Self.efforts {
                    for prompt in ["", "hello", "fix the build", "--model x"] {
                        let spec = TaskLaunch(harness: harness, cwd: "/", prompt: prompt, model: model, effort: effort)
                        guard (try? spec.validate()) != nil else { continue }
                        checked += 1
                        let arguments = spec.arguments
                        #expect(arguments.first == harness.rawValue)
                        #expect(Self.forbidden.isDisjoint(with: arguments), "\(arguments)")
                        let options = arguments.dropFirst().enumerated().filter { $0.element.hasPrefix("-") }
                            .map(\.element)
                        let allowed: Set<String> = harness == .claude ? ["--model", "--effort"] : ["-m", "-c"]
                        #expect(Set(options).isSubset(of: allowed), "\(arguments)")
                        #expect(options.count == (model == nil ? 0 : 1) + (effort == nil ? 0 : 1))
                        let overrides = arguments.indices.filter { arguments[$0] == "-c" }
                        #expect(overrides.count <= 1)
                        for index in overrides {
                            #expect(arguments[index + 1].hasPrefix("model_reasoning_effort=\""))
                            #expect(arguments[index + 1].filter { $0 == "=" }.count == 1)
                        }
                    }
                }
            }
        }
        #expect(checked > 100, "the matrix must reach the valid requests")
    }

    // MARK: validation

    @Test(arguments: ["opus", "claude-opus-5-5", "opus[1m]", "gpt-6.2-sol", "o3", "anthropic.claude-v2:1",
                      "vertex/claude@20250101", "0", String(repeating: "m", count: 128)])
    func ordinaryModelIDsAreAccepted(_ id: String) {
        #expect(TaskLaunch.isModelID(id))
    }

    @Test(arguments: ["", "-opus", "--model", "-p", " opus", "opus ", "op us", "opus\n", "opus\t", "o\"pus", "o'pus",
                      "opus;ls", "$(id)", "`id`", "opus|x", "opus&x", "opus\\", "café", "opus\u{0}", ".opus", "_opus",
                      "[opus]", String(repeating: "m", count: 129)])
    func hostileModelIDsAreRefused(_ id: String) throws {
        #expect(!TaskLaunch.isModelID(id))
        let spec = TaskLaunch(harness: .claude, cwd: "/", prompt: "hello", model: id)
        #expect(throws: TaskLaunch.Failure.choice) { try spec.validate() }
    }

    @Test(arguments: ["low", "medium", "high", "xhigh", "max"])
    func claudeEffortsAreTheFiveNamedLevels(_ effort: String) {
        #expect(TaskLaunch.isEffort(effort, for: .claude))
        #expect(TaskLaunch.isEffort(effort, for: .codex))
    }

    @Test(arguments: [TaskHarness.claude, .codex])
    func hostileEffortsAreRefused(_ harness: TaskHarness) throws {
        for effort in ["", "High", "HIGH", "hi gh", "high\n", "high\"", "high\"\napproval_policy=\"never", "high=1",
                       "-s", "high1", "hïgh", String(repeating: "e", count: 17)] {
            #expect(!TaskLaunch.isEffort(effort, for: harness), "\(effort.debugDescription)")
            let spec = TaskLaunch(harness: harness, cwd: "/", prompt: "hello", effort: effort)
            #expect(throws: TaskLaunch.Failure.choice) { try spec.validate() }
        }
    }

    @Test func claudeRefusesAnEffortItDoesNotNameButCodexTakesItsOwnWords() {
        #expect(!TaskLaunch.isEffort("ultra", for: .claude))
        #expect(!TaskLaunch.isEffort("extreme", for: .claude))
        #expect(TaskLaunch.isEffort("ultra", for: .codex))
        #expect(TaskLaunch.isEffort(String(repeating: "e", count: 16), for: .codex))
    }

    @Test func aBadChoiceDoesNotHideAnEarlierFailure() {
        let folder = TaskLaunch(harness: .claude, cwd: "relative", prompt: "hi", model: "-x")
        #expect(throws: TaskLaunch.Failure.folder) { try folder.validate() }
        let prompt = TaskLaunch(harness: .claude, cwd: "/", prompt: "-hi", model: "-x")
        #expect(throws: TaskLaunch.Failure.prompt) { try prompt.validate() }
    }

    @Test func aBadChoiceIsNeverPublished() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .codex, cwd: dir.path, prompt: "hi", effort: "high\"")
        #expect(throws: TaskLaunch.Failure.choice) { try spec.publish(in: launch) }
        #expect(!FileManager.default.fileExists(atPath: launch.path)
                || ((try? FileManager.default.contentsOfDirectory(atPath: launch.path)) ?? []).isEmpty)
    }

    // MARK: the exit channel

    @Test func theExitFileIsReservedAtPublishAndWrittenOnce() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let id = try TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi").publish(in: launch)
        let exit = launch.appendingPathComponent("\(id.uuidString).exit")
        #expect(permissions(exit) == 0o600)
        #expect(try Data(contentsOf: exit).isEmpty)
        #expect(TaskLaunch.takeExit(for: id, in: launch) == nil, "an empty file is no status")
        TaskLaunch.acknowledgeExit(3, for: id, in: launch)
        TaskLaunch.acknowledgeExit(9, for: id, in: launch)
        #expect(try String(contentsOf: exit, encoding: .utf8) == "3")
        #expect(TaskLaunch.takeExit(for: id, in: launch) == 3)
        #expect(!FileManager.default.fileExists(atPath: exit.path))
        #expect(TaskLaunch.takeExit(for: id, in: launch) == nil)
    }

    @Test func anExitStatusNeverCreatesTheFile() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let id = try TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi").publish(in: launch)
        TaskLaunch.discard(id, in: launch)
        TaskLaunch.acknowledgeExit(1, for: id, in: launch)
        TaskLaunch.acknowledge(.started, for: id, in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
        #expect(TaskLaunch.takeExit(for: id, in: launch) == nil)
    }

    @Test func theExitFileRefusesSymlinksLooseModesAndJunk() throws {
        let dir = try scratch()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let id = try TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi").publish(in: launch)
        let exit = launch.appendingPathComponent("\(id.uuidString).exit")
        let outside = dir.appendingPathComponent("outside")
        try fm.moveItem(at: exit, to: outside)
        try fm.createSymbolicLink(at: exit, withDestinationURL: outside)
        TaskLaunch.acknowledgeExit(3, for: id, in: launch)
        #expect(try Data(contentsOf: outside).isEmpty, "a symlink is never written through")
        try Data("3".utf8).write(to: outside)
        #expect(TaskLaunch.takeExit(for: id, in: launch) == nil, "a symlink is never read")
        try fm.removeItem(at: exit)
        try fm.copyItem(at: outside, to: exit)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: exit.path)
        #expect(TaskLaunch.takeExit(for: id, in: launch) == nil, "a loose mode is refused")
        TaskLaunch.acknowledgeExit(4, for: id, in: launch)
        #expect(try String(contentsOf: exit, encoding: .utf8) == "3", "a non-empty file is not overwritten")
        for junk in ["-1", "3x", " 3", "99999999999", "three"] {
            try Data(junk.utf8).write(to: exit)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: exit.path)
            #expect(TaskLaunch.takeExit(for: id, in: launch) == nil, "\(junk)")
        }
    }

    @Test func discardAndExpiryRemoveTheExitFile() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi")
        let first = try spec.publish(in: launch)
        TaskLaunch.discard(first, in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
        _ = try spec.publish(in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).count == 3)
        TaskLaunch.removeExpired(in: launch, now: Date().addingTimeInterval(TaskLaunch.lifetime - 30))
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).count == 3)
        TaskLaunch.removeExpired(in: launch, now: Date().addingTimeInterval(TaskLaunch.lifetime + 5))
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    // MARK: the launcher's settle window

    @MainActor @Test func startedThenQuietThroughTheWindowSucceeds() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi"), in: launch, clock: clock) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
                clock.passSettleWindow(for: id, in: launch)
            } completion: { done.resume(returning: $0) }
        }
        #expect(message == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test(arguments: [TaskHarness.claude, .codex])
    func startedThenAnExitInsideTheWindowFailsNamingTheHarness(_ harness: TaskHarness) async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: harness, cwd: dir.path, prompt: "hi", model: "nope"), in: launch,
                  clock: clock) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
                TaskLaunch.acknowledgeExit(2, for: id, in: launch)
                // Without exit detection the window would simply end, and the test fails on the message.
                clock.passSettleWindow(for: id, in: launch)
            } completion: { done.resume(returning: $0) }
        }
        #expect(message == "\(harness.name) exited right away. Check Terminal.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test func anExitThatLandsLaterInTheWindowStillFails() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .codex, cwd: dir.path, prompt: "hi"), in: launch, clock: clock) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
                let receipt = launch.appendingPathComponent("\(id.uuidString).receipt")
                clock.when({ !FileManager.default.fileExists(atPath: receipt.path) }) {
                    // The launcher is inside its window; the exit arrives, then the window closes.
                    TaskLaunch.acknowledgeExit(1, for: id, in: launch)
                    clock.advance(TaskLauncher.settle + 1)
                }
            } completion: { done.resume(returning: $0) }
        }
        #expect(message == "Codex exited right away. Check Terminal.")
    }

    @MainActor @Test func aFrozenClockLeavesAStartedLaunchPending() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let clock = LaunchClock()
        var finished = false
        var pendingWhileFrozen = false
        let message: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi"), in: launch, clock: clock) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
                let receipt = launch.appendingPathComponent("\(id.uuidString).receipt")
                clock.when({ finished || !FileManager.default.fileExists(atPath: receipt.path) }) {
                    let polls = clock.reads + 3
                    // Three more looks at the frozen clock: the launcher has polled and is still waiting.
                    clock.when({ finished || clock.reads >= polls }) {
                        pendingWhileFrozen = !finished
                        clock.advance(TaskLauncher.settle + 1)
                    }
                }
            } completion: {
                finished = true
                done.resume(returning: $0)
            }
        }
        #expect(pendingWhileFrozen)
        #expect(message == nil)
    }

    @MainActor @Test func aSettleOfZeroRestoresTheOldBehaviourButStillSeesAnExit() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let quiet: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi"), in: launch, settle: 0) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
            } completion: { done.resume(returning: $0) }
        }
        #expect(quiet == nil)
        let exited: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi"), in: launch, settle: 0) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
                TaskLaunch.acknowledgeExit(1, for: id, in: launch)
            } completion: { done.resume(returning: $0) }
        }
        #expect(exited == "Claude exited right away. Check Terminal.")
    }

    @MainActor @Test func anExitAfterTheLaunchWasSettledFindsNoFileAndWritesNothing() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        var request: UUID?
        let clock = LaunchClock()
        let message: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .claude, cwd: dir.path, prompt: "hi"), in: launch, clock: clock) { id in
                request = id
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.started, for: id, in: launch)
                clock.passSettleWindow(for: id, in: launch)
            } completion: { done.resume(returning: $0) }
        }
        #expect(message == nil)
        TaskLaunch.acknowledgeExit(1, for: try #require(request), in: launch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launch.path).isEmpty)
    }

    @MainActor @Test func aFailureReceiptStillEndsTheLaunchAtOnce() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let launch = dir.appendingPathComponent("launch")
        let message: String? = await withCheckedContinuation { done in
            start(TaskLaunch(harness: .codex, cwd: dir.path, prompt: "hi"), in: launch) { id in
                _ = try? TaskLaunch.consume(id, in: launch)
                TaskLaunch.acknowledge(.request, for: id, in: launch)
            } completion: { done.resume(returning: $0) }
        }
        #expect(message?.contains("request expired") == true)
    }

    // MARK: helpers

    private func scratch() throws -> URL {
        let dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    private func permissions(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int
    }

    @MainActor
    private func start(_ spec: TaskLaunch, in directory: URL, settle: TimeInterval = TaskLauncher.settle,
                       clock: LaunchClock = LaunchClock(), deliver: @escaping (UUID) -> Void,
                       completion: @escaping (String?) -> Void) {
        TaskLauncher.start(spec, hook: URL(fileURLWithPath: "/usr/bin/true"), directory: directory, timeout: 2,
                           settle: settle, now: clock.now) { command, _ in
            guard let id = command.split(separator: " ").last.flatMap({ UUID(uuidString: String($0)) }) else {
                Issue.record("The Terminal command did not contain a request UUID.")
                return
            }
            deliver(id)
        } completion: { completion($0) }
    }
}

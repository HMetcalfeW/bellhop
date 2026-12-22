import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct TerminalDestinationTests {
    init() { _ = TestEnv.support }

    @Test(arguments: TerminalDestination.App.allCases)
    func installedAppsAdvertiseOnlyVerifiedOptions(app: TerminalDestination.App) {
        let absent = driver(isInstalled: { _ in false }).capabilities(for: app)
        #expect(absent == TerminalCapabilities(installation: .unavailable, window: .unavailable,
                                               tab: .unavailable, profiles: .unavailable))
        let pending = driver(verified: false).capabilities(for: app)
        #expect(pending.installation == .supported)
        #expect(pending.window == (app == .appleTerminal ? .supported : .unverified))
        #expect(pending.tab == .unverified)
        #expect(pending.profiles == .unverified)
        let verified = driver().capabilities(for: app)
        #expect(verified.profiles == (app == .appleTerminal ? .supported : .unverified))
    }

    @Test func discoveryPreservesUnusualNamesAndOmitsAmbiguousOrInvalidNames() throws {
        let unusual = "-\"Ocean's\\Blue\"\n藍 🌊"
        let fixture = [unusual, "Basic", "Duplicate", "Duplicate", "", "nul\0", "Café", "Café"]
        let encoded = try JSONEncoder().encode(fixture)
        var calls = 0
        let driver = driver(run: { executable, args, reply in
            calls += 1
            #expect(executable == Jumper.osascript)
            #expect(args == ["-e", TerminalDriver.profileNamesScript])
            reply(0, String(decoding: encoded, as: UTF8.self) + "\n")
        })
        var profiles: Result<[String], TerminalDestinationError>?
        driver.discoverProfiles(for: .appleTerminal) { profiles = $0 }
        #expect(profiles == .success([unusual, "Basic"]))
        #expect(calls == 1)
    }

    @Test func discoveryReportsPermissionRefusalAndMalformedResults() {
        let denied = driver(run: { _, _, reply in reply(1, "Not authorized to send Apple events to Terminal. (-1743)") })
        let malformed = driver(run: { _, _, reply in reply(0, "Terminal diagnostic\n[\"Basic\"]") })
        let quit = driver(run: { _, _, reply in reply(0, "bellhop-terminal-not-running\n") })
        let cases: [(TerminalDriver, TerminalDestinationError)] = [
            (denied, .automationDenied), (malformed, .terminalFailed), (quit, .terminalNotRunning),
        ]
        for (driver, error) in cases {
            var result: Result<[String], TerminalDestinationError>?
            driver.discoverProfiles(for: .appleTerminal) { result = $0 }
            #expect(result == .failure(error))
        }
    }

    @Test func coldProfileOperationsRefuseBeforeStartingTerminal() {
        let driver = TerminalDriver(isInstalled: { $0 == .appleTerminal }, terminalRunning: { false },
                                    profileWindowsVerified: true) { _, _, _ in
            Issue.record("A cold profile operation tried to start Terminal")
        }
        var profiles: Result<[String], TerminalDestinationError>?
        driver.discoverProfiles(for: .appleTerminal) { profiles = $0 }
        #expect(profiles == .failure(.terminalNotRunning))

        var deliveries: [TerminalDestinationError?] = []
        driver.deliver("launcher", to: profileWindow("Basic")) { deliveries.append($0) }
        #expect(deliveries == [.terminalNotRunning])
        #expect(TerminalDestinationError.terminalNotRunning.message == "Open Terminal and try again.")
    }

    @Test func unavailableAndUnverifiedChoicesNeverDispatch() {
        let missing = driver(isInstalled: { $0 == .appleTerminal })
        let pending = driver(verified: false)
        let cases: [(TerminalDriver, TerminalDestination, TerminalDestinationError)] = [
            (missing, TerminalDestination(app: .iTerm2, location: .window, profile: nil), .appUnavailable(.iTerm2)),
            (pending, TerminalDestination(app: .ghostty, location: .window, profile: nil), .unverified(.ghostty)),
            (pending, TerminalDestination(app: .appleTerminal, location: .tab, profile: nil), .unverified(.appleTerminal)),
            (pending, profileWindow("Basic"), .unverified(.appleTerminal)),
            (driver(), profileWindow("\0"), .profileUnavailable),
        ]
        for (driver, destination, error) in cases {
            var replies: [TerminalDestinationError?] = []
            driver.deliver("unused", to: destination) { replies.append($0) }
            #expect(replies == [error])
        }

        var missingProfiles: Result<[String], TerminalDestinationError>?
        var pendingProfiles: Result<[String], TerminalDestinationError>?
        missing.discoverProfiles(for: .iTerm2) { missingProfiles = $0 }
        pending.discoverProfiles(for: .appleTerminal) { pendingProfiles = $0 }
        #expect(missingProfiles == .failure(.appUnavailable(.iTerm2)))
        #expect(pendingProfiles == .failure(.unverified(.appleTerminal)))
    }

    @Test(arguments: [false, true], [Int32(0), SIGTERM])
    func baselineUsesTheExistingTerminalWindowPlan(running: Bool, status: Int32) {
        let command = TaskLauncher.command(hook: URL(fileURLWithPath: "/a 'quoted'/hook"), id: UUID())
        var calls = 0
        let driver = TerminalDriver(isInstalled: { $0 == .appleTerminal }, terminalRunning: { running },
                                    profileWindowsVerified: false) { executable, args, reply in
            calls += 1
            #expect(executable == Jumper.osascript)
            #expect(args == ["-e", Jumper.resumeScript(Jumper.resumePlan(terminalRunning: running), command: command)])
            reply(status, "")
        }
        var replies: [TerminalDestinationError?] = []
        driver.deliver(command, to: .default) { replies.append($0) }
        #expect(replies == [status == 0 ? nil : .timedOut])
        #expect(calls == 1)
    }

    @MainActor @Test func concurrentProfileWindowsUseSeparateRequestsAfterAmbiguousDelivery() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = folder.appendingPathComponent("launch")
        let hook = URL(fileURLWithPath: "/usr/bin/true")
        let profiles = ["-\"Ocean's\\Blue\"\n藍 🌊", "Homebrew"]
        let specs = profiles.enumerated().map { TaskLaunch(harness: .codex, cwd: folder.path, prompt: "Draft \($0.offset)") }
        var calls: [([String], (Int32, String) -> Void)] = []
        let driver = driver(run: { _, args, reply in calls.append((args, reply)) })
        var messages: [String?] = []
        var ids: [UUID] = []
        let clock = LaunchClock()
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            for (spec, profile) in zip(specs, profiles) {
                TaskLauncher.start(spec, destination: profileWindow(profile), driver: driver,
                                   hook: hook, directory: spool, timeout: 2, settle: 0, now: clock.now) { message in
                    messages.append(message)
                    if messages.count == specs.count { finished.resume() }
                }
            }
            #expect(calls.count == 2)
            for ((args, reply), (spec, profile)) in zip(calls, zip(specs, profiles)) {
                #expect(Array(args.prefix(4)) == ["-e", TerminalDriver.profileWindowScript, "--", profile])
                #expect(args.count == 5)
                #expect(!args.joined().contains(spec.prompt))
                guard let id = launchID(args) else { Issue.record("Expected launch UUID"); continue }
                ids.append(id)
                #expect(args.last == TaskLauncher.command(hook: hook, id: id))
                #expect((try? TaskLaunch.consume(id, in: spool)) == spec)
                if profile == profiles[0] { reply(1, "Terminal could not activate after dispatch") }
                else { reply(0, "bellhop-dispatched\n") }
                TaskLaunch.acknowledge(.started, for: id, in: spool)
            }
            clock.advance(3)
        }
        #expect(messages == [nil, nil])
        #expect(Set(ids).count == 2)
        #expect(calls.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).isEmpty)
    }

    @Test func profileScriptsCheckThatTerminalIsRunningBeforeSendingEvents() throws {
        let guardLine = "if not running then return \"bellhop-terminal-not-running\""
        let discovery = TerminalDriver.profileNamesScript.components(separatedBy: guardLine)
        try #require(discovery.count == 2)
        #expect(!discovery[0].contains("every settings set"))
        #expect(discovery[1].contains("every settings set"))

        let launch = TerminalDriver.profileWindowScript.components(separatedBy: guardLine)
        try #require(launch.count == 3)
        #expect(!launch[0].contains("every settings set"))
        #expect(launch[1].contains("every settings set"))
        #expect(launch[2].contains("set createdTab to do script \"\""))
    }

    @Test func profileScriptRequiresTheOriginalWindowAndItsOnlyIdleTabBeforeSettingAndDispatching() throws {
        let script = TerminalDriver.profileWindowScript
        let gate = "if targetTab is missing value then return \"bellhop-window-unavailable\""
        let phases = script.components(separatedBy: gate)
        try #require(phases.count == 3)
        #expect(phases[0].contains("set knownWindowIDs to (get id of every window)"))
        #expect(phases[0].contains("set createdTab to do script \"\"\n"))
        #expect(phases[0].contains("set createdTTY to tty of createdTab"))
        #expect(phases[0].contains("set currentWindowIDs to (get id of every window)"))
        #expect(phases[0].contains("set createdWindowID to my newWindowID(knownWindowIDs, currentWindowIDs)"))
        #expect(phases[0].contains("if createdWindowID is missing value then return \"bellhop-window-unavailable\""))
        #expect(phases[0].contains("my readyTab(createdWindowID, createdTTY, 30)"))
        #expect(phases[1].contains("set current settings of targetTab to chosenSettings"))
        #expect(phases[1].contains("my textID(name of current settings of targetTab) is not requestedID"))
        #expect(phases[1].contains("my readyTab(createdWindowID, createdTTY, 0)"))
        #expect(phases[2].contains("do script launchCommand in targetTab"))
        let validation = try #require(phases[2].components(separatedBy: "on readyTab(").last)
        #expect(validation.contains("if not (exists window id windowID) then return missing value"))
        #expect(validation.contains("if (count of tabs of window id windowID) is not 1 then return missing value"))
        #expect(validation.contains("a reference to tab 1 of window id windowID"))
        #expect(validation.contains("if (tty of targetTab) is not originalTTY then return missing value"))
        #expect(validation.contains("if not (busy of targetTab) then return targetTab"))
        #expect(script.components(separatedBy: "do script launchCommand").count == 2)
        #expect(!script.contains("close "))
        #expect(!script.contains("default settings"))
        #expect(!script.contains("System Events"))
    }

    @Test func profileScriptFindsOneNewIntegerWindowIDFromSnapshots() async throws {
        let script = TerminalDriver.profileWindowScript
        let start = try #require(script.range(of: "\non newWindowID("))
        let handlers = script[start.lowerBound...]
        try #require(!handlers.contains("application"))
        let cases: [(before: String, after: String, expected: String)] = [
            ("{10, 20}", "{30, 20, 10}", "30"),
            ("{}", "{30}", "30"),
            ("{}", "30", "30"),
            ("10", "{10, 30}", "30"),
            ("{10, 20}", "{20, 10}", "missing value"),
            ("{10}", "{}", "missing value"),
            ("{10}", "{10, 30, 40}", "missing value"),
            ("{10}", "{10, 30, 30}", "missing value"),
            ("{10}", "{10, \"30\"}", "missing value"),
            ("{\"10\"}", "{10, 30}", "missing value"),
            ("{10, missing value}", "{10, 30}", "missing value"),
            ("missing value", "{30}", "missing value"),
        ]
        let calls = cases.map { "my newWindowID(\($0.before), \($0.after))" }.joined(separator: ", ")
        let fixture = """
        using terms from application "/System/Applications/Utilities/Terminal.app"
            on run
                return {\(calls)}
            end run
        end using terms from
        \(handlers)
        """
        let run = TaskLauncher.liveRunner(schedule: Run.Schedule { _, _ in })
        let (status, output): (Int32, String) = await withCheckedContinuation { done in
            run(Jumper.osascript, ["-s", "s", "-e", fixture]) { done.resume(returning: ($0, $1)) }
        }
        try #require(status == 0, "\(output)")
        let expected = "{\(cases.map(\.expected).joined(separator: ", "))}"
        #expect(output.trimmingCharacters(in: .newlines) == expected)
    }

    @MainActor @Test(arguments: [TerminalDestinationError.profileUnavailable, .terminalNotRunning,
                                 .windowUnavailable, .automationDenied, .timedOut])
    func failedProfileLaunchRevokesTheRequestWithoutFallback(_ error: TerminalDestinationError) throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = folder.appendingPathComponent("launch")
        let spec = TaskLaunch(harness: .codex, cwd: folder.path, prompt: "Keep this draft")
        var calls = 0
        var id: UUID?
        let driver = driver(run: { _, args, reply in
            calls += 1
            id = launchID(args)
            switch error {
            case .profileUnavailable: reply(0, "bellhop-profile-unavailable\n")
            case .terminalNotRunning: reply(0, "bellhop-terminal-not-running\n")
            case .windowUnavailable: reply(0, "bellhop-window-unavailable\n")
            case .automationDenied: reply(1, "Not authorized to send Apple events to Terminal. (-1743)")
            case .timedOut: reply(SIGTERM, "")
            default: Issue.record("Unexpected fixture error")
            }
        })
        var replies: [String?] = []
        TaskLauncher.start(spec, destination: profileWindow("Removed"), driver: driver,
                           hook: URL(fileURLWithPath: "/usr/bin/true"), directory: spool) { replies.append($0) }
        #expect(replies == [error.message])
        #expect(calls == 1)
        let request = try #require(id)
        #expect(throws: TaskLaunch.Failure.unavailable) { try TaskLaunch.consume(request, in: spool) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).isEmpty)
    }

    private func driver(isInstalled: @escaping (TerminalDestination.App) -> Bool = { _ in true },
                        verified: Bool = true,
                        run: @escaping TaskLauncher.Runner = { _, _, _ in Issue.record("Unexpected dispatch") }) -> TerminalDriver {
        TerminalDriver(isInstalled: isInstalled, terminalRunning: { true }, profileWindowsVerified: verified, run: run)
    }

    private func profileWindow(_ name: String) -> TerminalDestination {
        TerminalDestination(app: .appleTerminal, location: .window, profile: name)
    }

    private func launchID(_ args: [String]) -> UUID? {
        args.last?.split(separator: " ").last.flatMap { UUID(uuidString: String($0)) }
    }

    private func scratch() throws -> URL {
        let folder = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-terminal-destination-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}

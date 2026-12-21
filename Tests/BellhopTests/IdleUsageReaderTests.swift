import BellhopSupport
import Darwin
import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct IdleUsageReaderTests {
    private let now = Date(timeIntervalSince1970: 1_893_456_000)  // 2030-01-01T00:00:00Z

    private func fixture() throws -> URL {
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        return home
    }

    @discardableResult
    private func script(_ name: String, in home: URL, _ body: String) throws -> URL {
        let binary = home.appendingPathComponent(".local/bin").appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return binary
    }

    // The fake CLI's success never depends on how soon the host schedules its process.
    private func config(_ home: URL, claudeConfigDir: String? = nil,
                        schedule: Run.Schedule = Run.Schedule { _, _ in }) -> IdleUsageReader.Configuration {
        let date = now
        var parent = ["PATH": home.path, "CODEX_HOME": home.path, "BELLHOP_HOME": home.path,
                      "BELLHOP_CODEX": home.appendingPathComponent("codex").path,
                      "ANTHROPIC_API_KEY": "fixture", "GEMINI_API_KEY": "fixture"]
        parent["CLAUDE_CONFIG_DIR"] = claudeConfigDir
        return .init(home: home, parent: parent, systemBinDirs: [], now: { date }, schedule: schedule)
    }

    @Test func normalCodexUsageKeepsSystemInstallsDiscoverable() {
        let login = URL(fileURLWithPath: "/fixture/login-home", isDirectory: true)
        for parent in [[:], ["BELLHOP_HOME": ""]] {
            let config = IdleUsageReader.Configuration.live(home: login, parent: parent)
            let environment = config.environment(for: .codex)
            #expect(environment["HOME"] == login.path)
            #expect(environment["BELLHOP_HOME"] == nil)
            #expect(environment[CodexLocator.overrideVariable] == nil)
            #expect(CodexLocator.systemBinDirs(forHook: environment) == CodexLocator.systemBinDirs)
        }
    }

    @Test func anExplicitRedirectKeepsIdleCLIsInTheChosenHome() {
        let login = URL(fileURLWithPath: "/fixture/login-home", isDirectory: true)
        let redirected = URL(fileURLWithPath: "/fixture/redirected-home", isDirectory: true)
        let config = IdleUsageReader.Configuration.live(home: login, parent: ["BELLHOP_HOME": redirected.path])
        let codex = config.environment(for: .codex)
        #expect(codex["HOME"] == redirected.path)
        #expect(codex["BELLHOP_HOME"] == redirected.path)
        #expect(codex["CODEX_HOME"] == redirected.appendingPathComponent(".codex").path)
        #expect(CodexLocator.systemBinDirs(forHook: codex).isEmpty)
        #expect(config.binDirs == CodexLocator.homeBinDirs.map { redirected.appendingPathComponent($0).path })
        #expect(config.environment(for: .agy)["HOME"] == redirected.path)
        #expect(config.environment(for: .claude)["HOME"] == redirected.path)
    }

    private func read(_ source: UsageSource, hook: URL, config: IdleUsageReader.Configuration) async -> UsageReading? {
        await reply(source, hook: hook, config: config)?.quota
    }

    private func reply(_ source: UsageSource, hook: URL, config: IdleUsageReader.Configuration,
                       includeDetails: Bool = false) async -> IdleUsageReply? {
        await withCheckedContinuation { continuation in
            IdleUsageReader.read(source, hook: hook, includingCodexDetails: includeDetails, configuration: { config }) { reading in
                #expect(Thread.isMainThread)
                continuation.resume(returning: reading)
            }
        }
    }

    private func agyOutput(_ buckets: String) -> String {
        """
        {"status":"SUCCESS","account":"fixture-account","plan":"fixture-plan","command":{"name":"usage","data":{
          "groups":[{"name":"fixture-models","buckets":[\(buckets)]}]
        }}}
        """
    }

    private var currentBuckets: String {
        """
        {"id":"gemini-weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
        {"id":"3p-5h","remaining_fraction":0,"reset_time":"2030-01-01T02:00:00Z"},
        {"id":"gemini-5h","remaining_fraction":0.55,"reset_time":"2030-01-01T02:00:00.500Z"}
        """
    }

    @Test func agyRunsTheVersionedQuotaCommandAndDiscardsMetadata() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        try script("agy", in: home, """
        [ "$PWD" = / ] && [ ! -t 0 ] && [ -z "${GEMINI_API_KEY+x}" ] || exit 4
        [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = true ] || exit 5
        if [ "$#" = 1 ] && [ "$1" = --version ]; then printf '1.5.22\\n'; exit; fi
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 6
        printf 'discarded diagnostic\\n' >&2
        printf '%s\\n' '\(agyOutput(currentBuckets))'
        """)
        let reading = try #require(await read(.agy, hook: home, config: config(home)))
        #expect(reading.seenAt == now)
        #expect(reading.windows.map(\.minutes) == [300, 10_080])
        #expect(reading.windows.map(\.used) == [45, 0])
        #expect(reading.windows.map(\.resetsAt) == [now.addingTimeInterval(7_200.5), nil])
        let retained = try String(decoding: JSONEncoder().encode(reading), as: UTF8.self)
        #expect(!retained.contains("fixture-"))
    }

    @Test(arguments: ["false", "true", "\"1\"", "-0.1", "1.1", "null"])
    func agyRejectsInvalidFractions(_ fraction: String) {
        let bucket = """
        {"id":"gemini-5h","remaining_fraction":\(fraction),"reset_time":"2030-01-01T02:00:00Z"}
        """
        #expect(AgyUsage.standaloneReading(from: Data(agyOutput(bucket).utf8), now: now) == nil)
    }

    @Test(arguments: ["", ",\"reset_time\":null", ",\"reset_time\":false", ",\"reset_time\":\"invalid\"",
                      ",\"reset_time\":\"2029-12-31T23:59:59Z\"", ",\"reset_time\":0"])
    func agyRejectsMissingInvalidAndExpiredResetsForUsedWindows(_ reset: String) {
        let bucket = """
        {"id":"gemini-5h","remaining_fraction":0.5\(reset)}
        """
        #expect(AgyUsage.standaloneReading(from: Data(agyOutput(bucket).utf8), now: now) == nil)
    }

    @Test func agyAcceptsNumericZeroOnlyForUnusedWindowsAndRejectsOtherBuckets() throws {
        let unused = #"{"id":"gemini-5h","remaining_fraction":1,"reset_time":0}"#
        let unusedData = Data(agyOutput(unused).utf8)
        let reading = try #require(AgyUsage.standaloneReading(from: unusedData, now: now))
        #expect(reading.windows.map(\.resetsAt) == [nil])
        #expect(AgyUsage.standaloneReading(from: Data(agyOutput(unused + "," + unused).utf8), now: now) == nil)
        let unrelated = unused.replacingOccurrences(of: "gemini-5h", with: "3p-5h")
        #expect(AgyUsage.standaloneReading(from: Data(agyOutput(unrelated).utf8), now: now) == nil)
        let failed = agyOutput(unused).replacingOccurrences(of: "SUCCESS", with: "ERROR")
        #expect(AgyUsage.standaloneReading(from: Data(failed.utf8), now: now) == nil)
    }

    @Test func claudeRunsOnlyTheFixedNoninteractiveUsageCommand() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        try script("claude", in: home, #"""
        [ "$PWD" = / ] && [ ! -t 0 ] && [ -z "${ANTHROPIC_API_KEY+x}" ] || exit 4
        [ "$DISABLE_AUTOUPDATER" = 1 ] || exit 5
        if [ "$#" = 1 ] && [ "$1" = --version ]; then printf '2.1.353 (Claude Code)\n'; exit; fi
        [ "$#" = 10 ] && [ "$1" = --print ] && [ "$2" = /usage ] && [ "$3" = --output-format ] &&
        [ "$4" = json ] && [ "$5" = --no-session-persistence ] && [ "$6" = --strict-mcp-config ] &&
        [ "$7" = --setting-sources ] && [ -z "$8" ] && [ "$9" = --tools ] && [ -z "${10}" ] || exit 6
        printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"num_turns":0,"total_cost_usd":0,"result":"Current session: 8% used\nCurrent week (all models): 85% used"}'
        """#)
        let reading = try #require(await read(.claude, hook: home, config: config(home)))
        #expect(reading.windows.map(\.minutes) == [300, 10_080])
        #expect(reading.windows.map(\.used) == [8, 85])
    }

    @Test func claudeRequiresTheProfileCheckedByTheStatusLineInstaller() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let standard = home.appendingPathComponent(".claude")
        let alternate = home.appendingPathComponent("alternate")
        for profile in [standard, alternate] {
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        }
        let launched = home.appendingPathComponent("claude-was-launched").path
        try script("claude", in: home, #"""
        touch "$HOME/claude-was-launched"
        [ -z "${CLAUDE_CONFIG_DIR+x}" ] || exit 4
        if [ "$1" = --version ]; then printf '2.1.353 (Claude Code)\n'; exit; fi
        printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"num_turns":0,"total_cost_usd":0,"result":"Current session: 8% used\nCurrent week (all models): 85% used"}'
        """#)
        for unsupported in [alternate.path, ".claude"] {
            #expect(await read(.claude, hook: home, config: config(home, claudeConfigDir: unsupported)) == nil)
            #expect(!FileManager.default.fileExists(atPath: launched), "even the version probe must be skipped")
        }
        let reading = await read(.claude, hook: home, config: config(home, claudeConfigDir: standard.path))
        #expect(reading?.windows.map(\.used) == [8, 85])
        #expect(FileManager.default.fileExists(atPath: launched))
    }

    @Test(arguments: ["1.5.21", "something 1.5.22", "1.5.22-preview", "", "1.5.9999999999999999999999"])
    func unsupportedAgyNeverReceivesTheQuotaCommand(_ version: String) async throws {
        try await checkUnsupportedVersion(version, source: .agy)
    }

    @Test func unsupportedClaudeNeverReceivesTheQuotaCommand() async throws {
        try await checkUnsupportedVersion("2.1.352 (Claude Code)", source: .claude)
    }

    private func checkUnsupportedVersion(_ version: String, source: UsageSource) async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        try script(source.rawValue, in: home, """
        if [ "$#" = 1 ] && [ "$1" = --version ]; then printf '%s\\n' '\(version)'; exit; fi
        touch "$HOME/usage-was-called"
        """)
        #expect(await read(source, hook: home, config: config(home)) == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("usage-was-called").path))
    }

    @Test func missingAndUnlaunchableCommandsCompleteOnMain() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(await read(.agy, hook: home, config: config(home)) == nil)
        #expect(await read(.claude, hook: home, config: config(home)) == nil)
        #expect(await read(.codex, hook: home.appendingPathComponent("missing"), config: config(home)) == nil)
        try script("agy", in: home, "exit 3")
        #expect(await read(.agy, hook: home, config: config(home)) == nil)
    }

    @Test func codexUsesItsHookAndDoesNotRefreshAStaleReading() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let window = try #require(LimitWindow(minutes: 300, used: 31, reset: now.timeIntervalSince1970 + 60))
        for seenAt in [now, now.addingTimeInterval(-901)] {
            let expected = UsageReading(windows: [window], seenAt: seenAt)
            let json = try String(decoding: JSONEncoder().encode(expected), as: UTF8.self)
            let hook = try script("hook", in: home, """
            [ "$PWD" = / ] && [ ! -t 0 ] && [ "$CODEX_HOME" = "$HOME" ] || exit 4
            [ "$BELLHOP_CODEX" = "$HOME/codex" ] && [ "$#" = 1 ] && [ "$1" = codex-usage ] || exit 5
            printf '%s\\n' '\(json)'
            """)
            let reading = await read(.codex, hook: hook, config: config(home))
            #expect(reading == (seenAt == now ? expected : nil))
        }
    }

    @Test func codexKeepsAnExhaustedWindowAlongsideAnAvailableWindow() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let reset = now.timeIntervalSince1970 + 60
        let exhausted = try #require(LimitWindow(minutes: 300, used: 101, reset: reset))
        let available = try #require(LimitWindow(minutes: 10_080, used: 20, reset: reset))
        let expected = UsageReading(windows: [exhausted, available], seenAt: now)
        let json = try String(decoding: JSONEncoder().encode(expected), as: UTF8.self)
        let hook = try script("hook", in: home, "printf '%s\\n' '\(json)'")
        #expect(await read(.codex, hook: hook, config: config(home)) == expected)
    }

    @Test func codexHelperReceivesTheSeparateOptInAndTheAppRevalidatesItsReply() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let window = try #require(LimitWindow(minutes: 300, used: 31, reset: nil))
        let quota = UsageReading(windows: [window], seenAt: now)
        let detail = try #require(CodexAccountDetails(snapshot: ["planType": "plus",
            "credits": ["unlimited": false, "hasCredits": false, "balance": "0.00"]]))
        let json = try String(decoding: JSONEncoder().encode(IdleUsageReply(quota: quota, codexDetails: detail)), as: UTF8.self)
        let hook = try script("hook", in: home, """
        [ "$BELLHOP_HOME" = "$HOME" ] && [ "$1" = codex-usage ] || exit 4
        case "$#" in
            1) ;;
            2) [ "$2" = --provider-details ] || exit 5; touch "$HOME/provider-details-requested";;
            *) exit 6;;
        esac
        printf '%s\\n' '\(json)'
        """)
        let without = try #require(await reply(.codex, hook: hook, config: config(home)))
        #expect(without.quota == quota && without.codexDetails == nil)
        let requested = home.appendingPathComponent("provider-details-requested").path
        #expect(!FileManager.default.fileExists(atPath: requested))
        let withDetails = try #require(await reply(.codex, hook: hook, config: config(home), includeDetails: true))
        #expect(withDetails.quota == quota && withDetails.codexDetails?.creditBalance == "0")
        #expect(FileManager.default.fileExists(atPath: requested))

        let invalidJSON = json.replacingOccurrences(of: "\"Plus\"", with: "\"fixture@example.test\"")
        try script("hook", in: home, "printf '%s\\n' '\(invalidJSON)'")
        let invalid = try #require(await reply(.codex, hook: hook, config: config(home), includeDetails: true))
        #expect(invalid.codexDetails?.plan == nil && invalid.codexDetails?.creditBalance == "0")
    }

    @Test func refusesAnOversizedReplyAndIgnoresProjectSearchPath() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let valid = agyOutput(currentBuckets)
        let fake = try script("agy", in: home, """
        if [ "$1" = --version ]; then printf '1.5.32\\n'; exit; fi
        printf '%s' '\(valid)'
        head -c 65536 /dev/zero | tr '\\0' ' '
        """)
        #expect(await read(.agy, hook: home, config: config(home)) == nil)
        let marker = home.appendingPathComponent("path-was-used")
        let pathBinary = home.appendingPathComponent("agy")
        let markerScript = try script("marker", in: home, "touch '\(marker.path)'")
        try FileManager.default.moveItem(at: markerScript, to: pathBinary)
        try FileManager.default.removeItem(at: fake)
        #expect(await read(.agy, hook: home, config: config(home)) == nil)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func cancellationFinishesOnlyItsOwnRequest() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let fifo = home.appendingPathComponent("release")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let fifoFD = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try #require(fifoFD >= 0)
        let release = FileHandle(fileDescriptor: fifoFD, closeOnDealloc: true)
        defer {
            try? release.write(contentsOf: Data("release\n".utf8))
            try? FileManager.default.removeItem(at: fifo)
            try? release.close()
        }
        let hook = try script("hook", in: home, """
        trap ': > "$HOME/stopped"; exit 0' TERM
        : > "$HOME/ready"
        IFS= read -r _ <> "$HOME/release"
        """)
        let ready = home.appendingPathComponent("ready").path
        let stopped = home.appendingPathComponent("stopped").path
        let finished = AsyncStream.makeStream(of: UsageReading?.self)
        let changes = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let directoryFD = open(home.path, O_EVTONLY | O_CLOEXEC)
        try #require(directoryFD >= 0)
        let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directoryFD, eventMask: .write)
        watch.setRegistrationHandler { changes.continuation.yield(()) }
        watch.setEventHandler { changes.continuation.yield(()) }
        watch.setCancelHandler { close(directoryFD) }
        watch.resume()
        defer { watch.cancel() }
        var completed = false
        let cancel = try #require(IdleUsageReader.read(.codex, hook: hook, configuration: { config(home) }) {
            #expect(Thread.isMainThread)
            #expect(FileManager.default.fileExists(atPath: stopped), "the reply releases the source after the child exits")
            completed = true
            changes.continuation.finish()
            finished.continuation.yield($0?.quota)
            finished.continuation.finish()
        })
        var events = changes.stream.makeAsyncIterator()
        while !completed && !FileManager.default.fileExists(atPath: ready) {
            guard await events.next() != nil else { break }
        }
        try #require(!completed && FileManager.default.fileExists(atPath: ready))
        cancel()
        cancel()
        var results = [UsageReading?]()
        for await reading in finished.stream { results.append(reading) }
        #expect(results == [nil])
        let other = try script("agy", in: home, """
        if [ "$1" = --version ]; then printf '1.5.32\\n'; exit; fi
        printf '%s\\n' '\(agyOutput(currentBuckets))'
        """)
        #expect(await read(.agy, hook: other, config: config(home)) != nil)
    }

    @Test func cancellationDuringTheVersionProbeDoesNotLaunchUsageAndAllowsARetry() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        try script("agy", in: home, """
        if [ "$1" = --version ]; then printf '1.5.32\\n'; exit; fi
        touch "$HOME/usage-was-called"
        printf '%s\\n' '\(agyOutput(currentBuckets))'
        """)
        let lock = NSLock()
        var cancelProbe: (() -> Void)?
        let finished = AsyncStream.makeStream(of: UsageReading?.self)
        let schedule = Run.Schedule { seconds, _ in
            #expect(seconds == 3, "only the version probe should start")
            lock.withLock { cancelProbe }?()
        }
        lock.withLock {
            cancelProbe = IdleUsageReader.read(.agy, hook: home, configuration: { config(home, schedule: schedule) }) {
                finished.continuation.yield($0?.quota)
                finished.continuation.finish()
            }
        }
        try #require(lock.withLock { cancelProbe } != nil)
        var iterator = finished.stream.makeAsyncIterator()
        let result = try #require(await iterator.next())
        #expect(result == nil)
        let called = home.appendingPathComponent("usage-was-called").path
        #expect(!FileManager.default.fileExists(atPath: called))
        #expect(await read(.agy, hook: home, config: config(home)) != nil)
        #expect(FileManager.default.fileExists(atPath: called))
    }

    @Test func theArmedDeadlineEndsAStalledRequest() async throws {
        let home = try fixture()
        defer { try? FileManager.default.removeItem(at: home) }
        let hook = try script("hook", in: home, "exec /bin/sleep 600")
        let schedule = Run.Schedule { seconds, deadline in
            #expect(seconds == IdleUsageTiming.readerSeconds)
            deadline.perform()
        }
        #expect(await read(.codex, hook: hook, config: config(home, schedule: schedule)) == nil)
    }

    @Test func theCodexHookHasTimeToShutDownBeforeTheReaderDeadline() {
        let codexDeadline = Duration.seconds(IdleUsageTiming.codexSeconds)
        let readerDeadline = Duration.seconds(IdleUsageTiming.readerSeconds)
        #expect(codexDeadline + IdleUsageTiming.shutdownGrace < readerDeadline)
    }
}

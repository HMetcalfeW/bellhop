import BellhopSupport
import Foundation

enum IdleUsageReader {
    private static let worker = DispatchQueue(label: "bellhop.usage.idle", qos: .utility)
    private static let directory = URL(fileURLWithPath: "/", isDirectory: true)
    private static let maxOutput = 64 * 1024

    struct Configuration {
        let home: URL
        let parent: [String: String]
        var systemBinDirs = CodexLocator.systemBinDirs
        var now: () -> Date = Date.init
        var schedule: Run.Schedule?

        var binDirs: [String] { systemBinDirs + CodexLocator.homeBinDirs.map { home.appendingPathComponent($0).path } }

        static func live(home: URL, parent: [String: String]) -> Self {
            let redirected = parent["BELLHOP_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            return Configuration(home: redirected ?? home, parent: parent,
                                 systemBinDirs: CodexLocator.systemBinDirs(forHook: parent))
        }

        /// The status-line installer only checks the default Claude profile for consent.
        var usesDefaultClaudeProfile: Bool {
            guard let requested = parent["CLAUDE_CONFIG_DIR"], !requested.isEmpty else { return true }
            guard requested.hasPrefix("/") else { return false }
            let selected = URL(fileURLWithPath: requested, isDirectory: true).resolvingSymlinksInPath()
            let standard = home.appendingPathComponent(".claude", isDirectory: true).resolvingSymlinksInPath()
            return selected.path == standard.path
        }

        func environment(for source: UsageSource) -> [String: String] {
            let keys = ["TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"]
            var environment = parent.filter { keys.contains($0.key) }
            environment["HOME"] = home.path
            environment["PATH"] = (binDirs + ["/usr/bin", "/bin"]).joined(separator: ":")
            switch source {
            case .agy:
                environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            case .claude:
                environment["DISABLE_AUTOUPDATER"] = "1"
            case .codex:
                let codexHome = parent["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
                    ?? home.appendingPathComponent(".codex").path
                environment = ChildEnvironment.codexAppServer(from: environment, codexHome: codexHome)
                // A redirected hook home excludes system Codex installs.
                if parent["BELLHOP_HOME"]?.isEmpty == false {
                    environment["BELLHOP_HOME"] = home.path
                }
                if let override = parent[CodexLocator.overrideVariable], override.hasPrefix("/") {
                    environment[CodexLocator.overrideVariable] = override
                }
            }
            return environment
        }
    }

    private struct CLI {
        let binary: String
        let minimum: [Int]
        let versionSuffix: String
        let arguments: [String]
        let reading: (Data, Date) -> UsageReading?

        static let agy = CLI(binary: "agy", minimum: [1, 5, 22], versionSuffix: "",
                             arguments: ["usage", "--json"], reading: AgyUsage.standaloneReading(from:now:))

        static let claude = CLI(binary: "claude", minimum: [2, 1, 353], versionSuffix: " (Claude Code)",
                                arguments: ["--print", "/usage", "--output-format", "json", "--no-session-persistence",
                                            "--strict-mcp-config", "--setting-sources", "", "--tools", ""],
                                reading: ClaudeUsageReport.reading(from:now:))
    }

    /// Completes on main, including when the source is unavailable or the request was cancelled.
    @discardableResult
    static func read(_ source: UsageSource, hook: URL, includingCodexDetails: Bool,
                     completion: @escaping (IdleUsageReply?) -> Void) -> (() -> Void)? {
        read(source, hook: hook, includingCodexDetails: includingCodexDetails, configuration: {
            Configuration.live(home: FileManager.default.homeDirectoryForCurrentUser,
                               parent: ProcessInfo.processInfo.environment)
        }, completion: completion)
    }

    @discardableResult
    static func read(_ source: UsageSource, hook: URL, includingCodexDetails: Bool = false,
                     configuration: @escaping () -> Configuration,
                     completion: @escaping (IdleUsageReply?) -> Void) -> (() -> Void)? {
        let request = Request(completion)
        worker.async {
            let config = configuration()
            switch source {
            case .codex:
                let arguments = includingCodexDetails ? ["codex-usage", "--provider-details"] : ["codex-usage"]
                run(hook.path, arguments, source: source, config: config, request: request) { output in
                    request.finish(output.flatMap { codexReading($0, now: config.now(), includingDetails: includingCodexDetails) })
                }
            case .agy:
                readCLI(.agy, source: source, config: config, request: request)
            case .claude:
                guard config.usesDefaultClaudeProfile else { request.finish(nil); return }
                readCLI(.claude, source: source, config: config, request: request)
            }
        }
        return { request.cancel() }
    }

    private static func readCLI(_ cli: CLI, source: UsageSource, config: Configuration, request: Request) {
        let installed = config.binDirs.lazy.map {
            URL(fileURLWithPath: $0).appendingPathComponent(cli.binary).resolvingSymlinksInPath()
        }
        guard let executable = installed.first(where: {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && FileManager.default.isExecutableFile(atPath: $0.path)
        }) else {
            request.finish(nil)
            return
        }
        // An older CLI might interpret an unsupported command as a prompt.
        run(executable.path, ["--version"], source: source, config: config, request: request, versionCheck: true) { version in
            guard let version, supportsUsage(version, cli: cli) else { request.finish(nil); return }
            run(executable.path, cli.arguments, source: source, config: config, request: request) { output in
                let reading = output.flatMap { cli.reading(Data($0.utf8), config.now()) }
                request.finish(reading.map { IdleUsageReply(quota: $0) })
            }
        }
    }

    private static func run(_ executable: String, _ arguments: [String], source: UsageSource,
                            config: Configuration, request: Request, versionCheck: Bool = false,
                            completion: @escaping (String?) -> Void) {
        let handle = Run.Handle()
        guard request.prepare(handle) else { request.finish(nil); return }
        let timeout = versionCheck ? 3 : IdleUsageTiming.readerSeconds
        Run.detached(executable, arguments, queue: worker, environment: config.environment(for: source),
                     directory: directory, timeout: timeout, handle: handle, discardStderr: true,
                     outputLimit: versionCheck ? 256 : maxOutput, schedule: config.schedule) { code, output in
            completion(code == 0 ? output : nil)
        }
    }

    private static func supportsUsage(_ text: String, cli: CLI) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = !cli.versionSuffix.isEmpty && trimmed.hasSuffix(cli.versionSuffix)
            ? String(trimmed.dropLast(cli.versionSuffix.count)) : trimmed
        let parts = number.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return false }
        let version = parts.compactMap { Int($0) }
        return version.count == 3 && !version.lexicographicallyPrecedes(cli.minimum)
    }

    private static func codexReading(_ output: String, now: Date, includingDetails: Bool) -> IdleUsageReply? {
        guard let reply = try? JSONDecoder().decode(IdleUsageReply.self, from: Data(output.utf8)) else { return nil }
        let reading = reply.quota
        guard (-60...15 * 60).contains(now.timeIntervalSince(reading.seenAt)) else { return nil }
        let windows = reading.windows.filter { window in
            window.used.isFinite && window.used >= 0 && (window.resetsAt.map { $0 > now } ?? true)
        }
        guard !windows.isEmpty else { return nil }
        return IdleUsageReply(quota: UsageReading(windows: windows, seenAt: reading.seenAt),
                              codexDetails: includingDetails ? reply.codexDetails : nil)
    }

    private final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((IdleUsageReply?) -> Void)?
        private var handle: Run.Handle?
        private var cancelled = false

        init(_ completion: @escaping (IdleUsageReply?) -> Void) { self.completion = completion }

        func prepare(_ handle: Run.Handle) -> Bool {
            lock.withLock {
                guard !cancelled, completion != nil else { return false }
                self.handle = handle
                return true
            }
        }

        func cancel() {
            let active = lock.withLock {
                cancelled = true
                return handle
            }
            // The next request may start when this reply arrives, so wait for the child to exit.
            if let active { worker.async { active.cancel() } }
            else { finish(nil) }
        }

        func finish(_ reading: IdleUsageReply?) {
            DispatchQueue.main.async {
                let (callback, result) = self.lock.withLock {
                    let callback = self.completion
                    self.completion = nil
                    self.handle = nil
                    return (callback, self.cancelled ? nil : reading)
                }
                callback?(result)
            }
        }
    }
}

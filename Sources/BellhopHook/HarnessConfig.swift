import BellhopSupport
import Darwin
import Foundation

/// `bellhop-hook harness-config read <claude|codex> [--cwd <absolute folder>] [--models]`: one
/// versioned JSON snapshot of a harness's settings, for the app's Agents page. `write` is
/// `HarnessConfigWrite`.
///
/// The files and replies this reads hold secrets (a Claude `env` block, a hook command, a Codex MCP
/// server's `env` and headers, instructions, provider tables). The projections in `BellhopSupport`
/// keep only the keys the catalog names, and nothing here prints anything but their snapshot. A reply
/// or a file's text never reaches a log line or a message: every failure is a fixed phrase.
///
///   stdout  the snapshot (exit 0); nothing otherwise
///   stderr  one line when the exit is not 0
///   exit    0 printed (a Codex home folder that does not exist is a snapshot with no config file,
///           and Codex is not started); 2 bad arguments or `--cwd`; 3 Claude's settings.json is not JSON;
///           4 no Codex program; 5 Codex did not start, answer in time or answer in a shape the
///           projection knows (or the snapshot is over 1 MB); 6 Claude's settings.json cannot be read
///           (or the snapshot is over 1 MB)
enum HarnessConfig {
    static let badArguments: Int32 = 2
    static let notJSON: Int32 = 3
    static let noCodex: Int32 = 4
    static let noAnswer: Int32 = 5
    static let unreadable: Int32 = 6

    /// The whole Codex exchange, handshake included.
    static let codexLimit: TimeInterval = 12
    /// A project's folder and a path the app can send are bounded alike.
    static let maxCwdBytes = 1024
    /// Folder entries looked at for names. The projection keeps at most 500 once sorted.
    static let maxFileNames = 1000

    static func run(_ arguments: ArraySlice<String>) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        if arguments.first == "write" { return HarnessConfigWrite.run(arguments.dropFirst()) }
        guard arguments.first == "read" else {
            return fail(badArguments, "usage: harness-config read <claude|codex> [--cwd <folder>] [--models] | write '<request>'")
        }
        switch parse(arguments.dropFirst()) {
        case .failure(let refusal):
            return fail(badArguments, refusal.message)
        case .success(let request):
            switch request.harness {
            case .claude: return readClaude(request)
            case .codex: return readCodex(request)
            }
        }
    }

    // MARK: Arguments

    struct Request {
        let harness: Harness
        /// What the caller wrote, which the snapshot repeats so the app finds its own request again.
        let cwd: String?
        /// `cwd` with its links followed: what is read and what Codex is given.
        let folder: String?
        let models: Bool
    }

    struct Refusal: Error, Equatable { let message: String }

    static func parse(_ arguments: ArraySlice<String>) -> Result<Request, Refusal> {
        guard let name = arguments.first, let harness = Harness(rawValue: name) else {
            return .failure(Refusal(message: "unknown harness; use claude or codex"))
        }
        var cwd: String?
        var models = false
        var rest = Array(arguments.dropFirst())[...]
        while let option = rest.popFirst() {
            switch option {
            case "--cwd":
                guard cwd == nil, let value = rest.popFirst() else { return .failure(Refusal(message: "--cwd needs one folder, once")) }
                cwd = value
            case "--models":
                guard !models else { return .failure(Refusal(message: "--models given twice")) }
                models = true
            default:
                return .failure(Refusal(message: "unknown option"))
            }
        }
        guard let cwd else { return .success(Request(harness: harness, cwd: nil, folder: nil, models: models)) }
        guard let folder = resolvedFolder(cwd) else { return .failure(Refusal(message: "--cwd is not an absolute path of an existing folder")) }
        return .success(Request(harness: harness, cwd: cwd, folder: folder, models: models))
    }

    /// The folder's real path, or nil: not absolute, over 1,024 bytes, holding a NUL or a line
    /// break, missing, or not a directory once links are followed.
    static func resolvedFolder(_ cwd: String) -> String? {
        guard cwd.hasPrefix("/"), cwd.utf8.count <= maxCwdBytes,
              !cwd.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else { return nil }
        guard let real = realpath(cwd, nil) else { return nil }
        defer { free(real) }
        var info = stat()
        guard stat(real, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return String(cString: real)
    }

    // MARK: Claude

    enum FileRead { case missing, unreadable, bytes(Data) }

    /// What a Claude read found: the snapshot, and the user file's bytes the snapshot's version is
    /// the hash of, so a write can compare against the very bytes it was shown.
    struct ClaudeLoad {
        let snapshot: HarnessSnapshot
        /// Every settings file's bytes, highest precedence first.
        let layers: [(layer: HarnessLayer, data: Data?)]
        let userData: Data?
        /// "ok", "missing" or "invalid".
        let userState: String
        /// The user's file with links followed: where a write lands.
        let userTarget: URL
    }

    static func readClaude(_ request: Request) -> Int32 {
        guard let load = loadClaude(request) else { return fail(unreadable, "the settings file cannot be read") }
        if load.userState == "invalid" { return fail(notJSON, "the settings file is not valid JSON") }
        return emit(load.snapshot, tooLargeExit: unreadable)
    }

    /// Nil when the user's file exists and cannot be read.
    static func loadClaude(_ request: Request) -> ClaudeLoad? {
        let claudeDir = Installer.home.appendingPathComponent(".claude", isDirectory: true)
        // Highest precedence first; the user's file is always last. `shown` is the path the app is told.
        var paths: [(layer: HarnessLayer, url: URL, shown: String)] = []
        let userAgents = claudeDir.appendingPathComponent("agents")
        var fileNames: [String: [String]] = ["user": names(in: userAgents, suffix: ".md")]
        let userShown = claudeDir.appendingPathComponent("settings.json")
        let userFile = ConfigFile.resolvedTarget(userShown)
        if let folder = request.folder {
            let project = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude", isDirectory: true)
            for (layer, name) in [(HarnessLayer.local, "settings.local.json"), (.project, "settings.json")] {
                let file = project.appendingPathComponent(name)
                // With the home folder as `--cwd`, the project's file is the user's own: one file is one layer.
                if identity(of: file) != identity(of: userFile) { paths.append((layer, file, file.path)) }
            }
            let projectAgents = project.appendingPathComponent("agents")
            if identity(of: projectAgents) != identity(of: userAgents) {
                fileNames["project"] = names(in: projectAgents, suffix: ".md")
            }
        }
        paths.append((.user, userFile, userShown.path))
        let userIndex = paths.count - 1

        var layers: [(layer: HarnessLayer, data: Data?)] = []
        var unreadableLayers: Set<Int> = []
        for (index, entry) in paths.enumerated() {
            switch readSettings(entry.url) {
            case .missing:
                layers.append((entry.layer, nil))
            case .unreadable:
                if index == userIndex { return nil }
                unreadableLayers.insert(index)
                layers.append((entry.layer, nil))
            case .bytes(let data):
                layers.append((entry.layer, data))
            }
        }
        let (readings, states) = ClaudeSettingsProjection.readings(layers: layers, fileNames: fileNames)

        let files = paths.enumerated().map { index, entry in
            HarnessFile(layer: entry.layer, path: entry.shown, state: unreadableLayers.contains(index) ? "unreadable" : states[index])
        }
        let snapshot = HarnessSnapshot(
            harness: .claude, version: ClaudeSettingsProjection.version(of: layers[userIndex].data), cwd: request.cwd,
            files: files, readings: readings, blind: ["managed", "shellEnvironment", "settingsFlag"])
        return ClaudeLoad(snapshot: snapshot, layers: layers, userData: layers[userIndex].data,
                          userState: states[userIndex], userTarget: userFile)
    }

    /// Opened without blocking and read once: a project's file can be a FIFO, and a blocking open
    /// or read would hang the hook for good. Only a regular file of at most 1 MB is read.
    static func readSettings(_ url: URL) -> FileRead {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .unreadable }
        defer { close(fd) }
        let limit = HarnessContract.maxSnapshotBytes
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit else { return .unreadable }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while data.count <= limit {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { return .unreadable }
            if n == 0 { return .bytes(data) }
            data.append(contentsOf: chunk[0..<n])
        }
        return .unreadable
    }

    /// What a path names once links are followed, to tell whether two paths are one file. A path that
    /// is not there is its folder's real path and its own name, so two missing paths can still match.
    private static func identity(of url: URL) -> String {
        if let real = realpath(url.path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        let parent = url.deletingLastPathComponent().path
        guard let real = realpath(parent, nil) else { return url.path }
        defer { free(real) }
        return String(cString: real) + "/" + url.lastPathComponent
    }

    /// File names in `directory` ending in `suffix`. Only the directory is listed; no file is opened.
    /// At most `maxFileNames` entries are looked at, matching or not, so a folder with millions of
    /// other files is not walked to its end.
    private static func names(in directory: URL, suffix: String) -> [String] {
        guard let dir = opendir(directory.path) else { return [] }
        defer { closedir(dir) }
        var found: [String] = []
        var looked = 0
        while looked < maxFileNames, let entry = readdir(dir) {
            looked += 1
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name.hasSuffix(suffix) { found.append(name) }
        }
        return found
    }

    // MARK: Codex

    static func readCodex(_ request: Request) -> Int32 {
        guard let codex = locateCodex() else { return fail(noCodex, "no codex program found") }
        let home = CodexInstaller.codexHome
        // Starting the app-server makes the home and its databases, and the user only opened a page.
        if isMissing(home.path) {
            return emit(CodexConfigProjection.notSetUp(userFile: home.appendingPathComponent("config.toml").path, cwd: request.cwd),
                        tooLargeExit: noAnswer)
        }
        let rpc: CodexRPC
        do { rpc = try CodexRPC(codex: codex, home: home, overall: codexLimit) } catch { return fail(noAnswer, "could not start codex app-server") }
        defer { rpc.close() }
        // A line that is not JSON (a number Foundation cannot hold, such as 1e400) fails the read at
        // once. Skipped, it would leave the call waiting for a reply that never parses.
        rpc.rejectsUnparseableLines = true

        let config: [String: Any]
        do {
            try rpc.handshake()
            config = try rpc.readConfig(cwd: request.folder)
        } catch {
            return fail(noAnswer, reason(error))
        }
        // The calls that stay on this machine come first. `model/list` may go online and take the
        // rest of the time, so it runs last and only when the page asked for it.
        let profiles = optional("permissionProfile/list") { try rpc.listProfiles(cwd: request.folder) } ?? []
        let requirements = optional("configRequirements/read") { try rpc.readRequirements() }
        let models = request.models ? optional("model/list") { try rpc.listModels() } ?? [] : []

        let fileNames = codexFileNames(home: home)
        guard let snapshot = CodexConfigProjection.snapshot(
            configRead: config, models: models, profiles: profiles, requirements: requirements,
            fileNames: fileNames, cwd: request.cwd, fileExists: { !isMissing($0) })
        else { return fail(noAnswer, "codex app-server answered in a shape this version does not read") }
        return emit(snapshot, tooLargeExit: noAnswer)
    }

    /// True only when the path is known not to exist (a dangling link included). A path that cannot
    /// be checked for another reason, such as a folder with no search permission, is not missing.
    static func isMissing(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    /// The names the catalog's `fileNames` rows ask for, from the Codex home.
    private static func codexFileNames(home: URL) -> [String: [String]] {
        var found: [String: [String]] = [:]
        for row in HarnessCatalog.all where row.harness == .codex {
            guard case .fileNames(let directory, let suffix) = row.read else { continue }
            found[directory] = names(in: home.appendingPathComponent(directory, isDirectory: true), suffix: suffix)
        }
        return found
    }

    /// A call whose failure leaves its part of the snapshot empty and the read standing.
    private static func optional<T>(_ method: String, _ call: () throws -> T) -> T? {
        do { return try call() } catch {
            note("\(method) failed (\(reason(error)))")
            return nil
        }
    }

    /// The first executable codex, as `CodexInstaller.findCodex` finds it, without its stderr line:
    /// a failed read prints one line only.
    static func locateCodex() -> URL? {
        let env = ProcessInfo.processInfo.environment
        return CodexLocator.resolve(environment: env, home: Installer.home,
                                    systemBinDirs: CodexLocator.systemBinDirs(forHook: env))?.url
    }

    /// A fixed phrase per failure. A server's own message is not used: it is a reply body.
    static func reason(_ error: Error) -> String {
        switch error as? CodexRPCError {
        case .spawn?: return "could not start codex app-server"
        case .timeout?: return "codex app-server did not answer in time"
        case .closed?: return "codex app-server closed the connection"
        case .server?: return "codex app-server returned an error"
        case .tooLarge?: return "codex app-server reply is too large"
        case .malformed?: return "codex app-server sent a reply this version does not read"
        case .configWrite?: return "codex app-server refused the write"
        default: return "codex app-server failed"
        }
    }

    // MARK: Output

    private static func emit(_ snapshot: HarnessSnapshot, tooLargeExit: Int32) -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(snapshot), data.count <= HarnessContract.maxSnapshotBytes else {
            return fail(tooLargeExit, "the snapshot is over 1 MB")
        }
        data.append(0x0A)
        // `write(contentsOf:)` throws on a closed pipe where `write(_:)` raises.
        try? FileHandle.standardOutput.write(contentsOf: data)
        return 0
    }

    static func fail(_ code: Int32, _ message: String) -> Int32 {
        note(message)
        return code
    }

    static func note(_ message: String) {
        FileHandle.standardError.write(Data("bellhop-hook harness-config: \(message)\n".utf8))
    }
}

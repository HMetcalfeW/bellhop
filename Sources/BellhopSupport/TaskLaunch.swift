import Darwin
import Foundation

public enum TaskHarness: String, Codable, CaseIterable {
    case claude, codex

    public var descriptor: AgentDescriptor {
        switch self {
        case .claude: .claude
        case .codex: .codex
        }
    }

    public var name: String { descriptor.shortName }
}

public struct TaskLaunch: Codable, Equatable {
    public static let lifetime: TimeInterval = 120
    public static let promptLimit = 8_000
    private static let byteLimit = 64 * 1024
    private static let receiptByteLimit = 32
    private static let exitByteLimit = 8
    private static let modelLimit = 128
    private static let codexEffortLimit = 16
    private static let claudeEfforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]

    private let v: Int
    public let harness: TaskHarness
    public let cwd: String
    public let prompt: String
    /// The model for `--model` or `-m`; nil passes no flag and lets the CLI choose.
    public let model: String?
    /// The effort for `--effort` or `-c model_reasoning_effort`; nil passes no flag.
    public let effort: String?
    private let created: TimeInterval

    public init(harness: TaskHarness, cwd: String, prompt: String, model: String? = nil, effort: String? = nil,
                now: Date = Date()) {
        v = 1
        self.harness = harness
        self.cwd = cwd
        self.prompt = prompt
        self.model = model
        self.effort = effort
        created = now.timeIntervalSince1970
    }

    public enum Failure: Error, Equatable { case folder, prompt, choice, storage, expired, invalid, unavailable }

    public enum Receipt: String, Sendable {
        case started, folder, prompt, request, missingCLI, executable
    }

    public static func existingDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    /// 1 to 128 ASCII characters; a letter or digit first, then letters, digits or `. _ - : / @ [ ]`.
    /// A leading dash, whitespace, a quote or a control character can never reach a command line.
    public static func isModelID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...modelLimit).contains(bytes.count), let first = bytes.first, ASCIIName.isAlphanumeric(first) else { return false }
        return bytes.allSatisfy { ASCIIName.isAlphanumeric($0) || ".-_:/@[]".utf8.contains($0) }
    }

    /// Claude takes one of its five named levels. Codex's values come from its own catalog and vary by
    /// model, so any 1 to 16 lowercase letters pass; that character set also keeps the TOML quoting safe.
    public static func isEffort(_ value: String, for harness: TaskHarness) -> Bool {
        switch harness {
        case .claude: claudeEfforts.contains(value)
        case .codex: (1...codexEffortLimit).contains(value.utf8.count) && value.utf8.allSatisfy { (0x61...0x7a).contains($0) }
        }
    }

    public func validate(now: Date = Date()) throws {
        let age = now.timeIntervalSince1970 - created
        guard v == 1, age >= -5, age <= Self.lifetime else { throw Failure.expired }
        guard Self.existingDirectory(cwd) else { throw Failure.folder }
        guard prompt.count <= Self.promptLimit, prompt.utf8.count <= Self.promptLimit * 4,
              !prompt.utf8.contains(0), !prompt.hasPrefix("-") else { throw Failure.prompt }
        if let model, !Self.isModelID(model) { throw Failure.choice }
        if let effort, !Self.isEffort(effort, for: harness) { throw Failure.choice }
    }

    /// The one place a command is built. Each element is its own `argv` entry for `posix_spawn`;
    /// nothing here passes through a shell. The only options are `--model` and `--effort` for Claude,
    /// and `-m` and one `-c model_reasoning_effort=...` for Codex.
    public var arguments: [String] {
        var result = [harness.rawValue]
        if let model {
            switch harness {
            case .claude: result += ["--model", model]
            case .codex: result += ["-m", model]
            }
        }
        if let effort {
            switch harness {
            case .claude: result += ["--effort", effort]
            case .codex: result += ["-c", "model_reasoning_effort=\"\(effort)\""]
            }
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return result }
        // Both CLIs read a bare word as a subcommand (`claude purge`, `codex delete`, ...), and their
        // lists grow with every release. A leading space keeps any single word a prompt.
        return result + [prompt.contains(where: \.isWhitespace) ? prompt : " " + prompt]
    }

    public func publish(in directory: URL) throws -> UUID {
        try validate()
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.byteLimit else { throw Failure.prompt }
        let dir = try Self.openDirectory(directory, create: true)
        defer { close(dir) }
        let id = UUID()
        // Reserve the acknowledgements before exposing the request. After the app removes them,
        // a delayed helper cannot recreate them.
        let reserved = [Self.receiptFilename(id), Self.exitFilename(id)]
        var created: [String] = []
        do {
            for name in reserved {
                let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure.storage }
                close(fd)
                created.append(name)
            }
            try Self.writeRequest(data, in: dir, id: id)
        } catch {
            created.forEach { unlinkat(dir, $0, 0) }
            throw error
        }
        return id
    }

    private static func writeRequest(_ data: Data, in dir: Int32, id: UUID) throws {
        let name = Self.filename(id)
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.storage }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
        } catch {
            unlinkat(dir, name, 0)
            throw Failure.storage
        }
    }

    public static func consume(_ id: UUID, in directory: URL, now: Date = Date()) throws -> Self {
        let dir = try openDirectory(directory)
        defer { close(dir) }
        let name = filename(id)
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
        guard let info = privateFileInfo(fd), info.st_size <= byteLimit else { throw Failure.unavailable }
        // Lock the inode while consuming it so concurrent opens cannot both launch. A caller
        // that opened before the unlink can still get the lock later, but its link count is zero.
        guard unlinkat(dir, name, 0) == 0 else { throw Failure.unavailable }
        // After unlinking, this caller owns any validation failure and can acknowledge it.
        guard let data = try? file.read(upToCount: byteLimit + 1), data.count <= byteLimit,
              let spec = try? JSONDecoder().decode(Self.self, from: data) else { throw Failure.invalid }
        try spec.validate(now: now)
        return spec
    }

    public static func acknowledge(_ receipt: Receipt, for id: UUID, in directory: URL) {
        writeOnce(Data(receipt.rawValue.utf8), to: receiptFilename(id), in: directory)
    }

    public static func takeReceipt(for id: UUID, in directory: URL) -> Receipt? {
        takeOnce(receiptFilename(id), limit: receiptByteLimit, in: directory) {
            Receipt(rawValue: String(decoding: $0, as: UTF8.self))
        }
    }

    /// Records a non-zero exit status of the CLI, once, in the file `publish` reserved. After the app
    /// has discarded the launch there is no file, and nothing is created.
    public static func acknowledgeExit(_ status: Int32, for id: UUID, in directory: URL) {
        writeOnce(Data(String(status).utf8), to: exitFilename(id), in: directory)
    }

    public static func takeExit(for id: UUID, in directory: URL) -> Int32? {
        takeOnce(exitFilename(id), limit: exitByteLimit, in: directory) { data in
            let text = String(decoding: data, as: UTF8.self)
            return text.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int32(text) : nil
        }
    }

    /// Writes into a file that already exists, is empty and is private to this user, never creating it.
    private static func writeOnce(_ contents: Data, to name: String, in directory: URL) {
        guard let dir = try? openDirectory(directory) else { return }
        defer { close(dir) }
        let fd = openat(dir, name, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard privateFileInfo(fd)?.st_size == 0, flock(fd, LOCK_EX) == 0,
              privateFileInfo(fd)?.st_size == 0 else { return }
        try? file.write(contentsOf: contents)
    }

    private static func takeOnce<T>(_ name: String, limit: Int, in directory: URL, parse: (Data) -> T?) -> T? {
        guard let dir = try? openDirectory(directory) else { return nil }
        defer { close(dir) }
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, let info = privateFileInfo(fd),
              info.st_size > 0, info.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1),
              let value = parse(data),
              unlinkat(dir, name, 0) == 0 else { return nil }
        return value
    }

    @discardableResult
    public static func revoke(_ id: UUID, in directory: URL) -> Bool {
        guard let dir = try? openDirectory(directory) else { return false }
        defer { close(dir) }
        return unlinkat(dir, filename(id), 0) == 0
    }

    public static func discard(_ id: UUID, in directory: URL) {
        guard let dir = try? openDirectory(directory) else { return }
        defer { close(dir) }
        unlinkat(dir, filename(id), 0)
        unlinkat(dir, receiptFilename(id), 0)
        unlinkat(dir, exitFilename(id), 0)
    }

    public static func removeExpired(in directory: URL, now: Date = Date()) {
        guard let dir = try? openDirectory(directory) else { return }
        defer { close(dir) }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in files where isLaunchFile(name) {
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > lifetime else { continue }
            unlinkat(dir, name, 0)
        }
    }

    private static func isLaunchFile(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, ["json", "receipt", "exit"].contains(parts[1]) else { return false }
        return UUID(uuidString: String(parts[0])) != nil
    }

    private static func filename(_ id: UUID) -> String { "\(id.uuidString).json" }
    private static func receiptFilename(_ id: UUID) -> String { "\(id.uuidString).receipt" }
    private static func exitFilename(_ id: UUID) -> String { "\(id.uuidString).exit" }

    private static func privateFileInfo(_ fd: Int32) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600 else { return nil }
        return info
    }

    private static func openDirectory(_ directory: URL, create: Bool = false) throws -> Int32 {
        if create, mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw Failure.storage }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(dir)
            throw Failure.storage
        }
        return dir
    }
}

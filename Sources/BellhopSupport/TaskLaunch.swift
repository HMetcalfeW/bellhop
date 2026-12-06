import Darwin
import Foundation

public enum TaskHarness: String, Codable, CaseIterable {
    case claude, codex

    public var name: String { self == .claude ? "Claude" : "Codex" }
}

public struct TaskLaunch: Codable, Equatable {
    public static let lifetime: TimeInterval = 120
    public static let promptLimit = 8_000
    private static let byteLimit = 64 * 1024

    private let v: Int
    public let harness: TaskHarness
    public let cwd: String
    public let prompt: String
    private let created: TimeInterval

    public init(harness: TaskHarness, cwd: String, prompt: String, now: Date = Date()) {
        v = 1
        self.harness = harness
        self.cwd = cwd
        self.prompt = prompt
        created = now.timeIntervalSince1970
    }

    public enum Failure: Error, Equatable { case folder, prompt, storage, expired, unavailable }

    public static func existingDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    public func validate(now: Date = Date()) throws {
        let age = now.timeIntervalSince1970 - created
        guard v == 1, age >= -5, age <= Self.lifetime else { throw Failure.expired }
        guard Self.existingDirectory(cwd) else { throw Failure.folder }
        guard prompt.count <= Self.promptLimit, prompt.utf8.count <= Self.promptLimit * 4,
              !prompt.utf8.contains(0), !prompt.hasPrefix("-") else { throw Failure.prompt }
    }

    public var arguments: [String] {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [harness.rawValue] }
        // Both CLIs accept subcommands as a bare word. A leading space keeps the word in the prompt.
        let literal = Self.subcommands[harness]?.contains(prompt) == true ? " " + prompt : prompt
        return [harness.rawValue, literal]
    }

    private static let subcommands: [TaskHarness: Set<String>] = [
        .claude: ["agents", "auth", "auto-mode", "doctor", "help", "install", "mcp", "plugin", "plugins",
                  "rc", "remote-control", "setup-token", "update", "upgrade"],
        .codex: ["a", "agents", "app", "app-server", "apply", "cloud", "completion", "debug", "doctor", "e",
                 "exec", "features", "fork", "help", "login", "logout", "mcp", "mcp-server", "resume", "review",
                 "sandbox", "update"],
    ]

    public func publish(in directory: URL) throws -> UUID {
        try validate()
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.byteLimit else { throw Failure.prompt }
        let dir = try Self.openDirectory(directory, create: true)
        defer { close(dir) }
        let id = UUID()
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
        return id
    }

    public static func consume(_ id: UUID, in directory: URL, now: Date = Date()) throws -> Self {
        let dir = try openDirectory(directory)
        defer { close(dir) }
        let name = filename(id)
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              info.st_size <= byteLimit else { throw Failure.unavailable }
        // Lock the inode while consuming it so concurrent opens cannot both launch. A caller
        // that opened before the unlink can still get the lock later, but its link count is zero.
        guard unlinkat(dir, name, 0) == 0 else { throw Failure.unavailable }
        guard let data = try file.read(upToCount: byteLimit + 1), data.count <= byteLimit,
              let spec = try? JSONDecoder().decode(Self.self, from: data) else { throw Failure.unavailable }
        try spec.validate(now: now)
        return spec
    }

    public static func discard(_ id: UUID, in directory: URL) {
        guard let dir = try? openDirectory(directory) else { return }
        defer { close(dir) }
        unlinkat(dir, filename(id), 0)
    }

    public static func removeExpired(in directory: URL, now: Date = Date()) {
        guard let dir = try? openDirectory(directory) else { return }
        defer { close(dir) }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in files where name.hasSuffix(".json") && UUID(uuidString: String(name.dropLast(5))) != nil {
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > lifetime else { continue }
            unlinkat(dir, name, 0)
        }
    }

    private static func filename(_ id: UUID) -> String { "\(id.uuidString).json" }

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

import Darwin
import Foundation

public enum IdleUsageTiming {
    public static let readerSeconds: TimeInterval = 15
    public static let codexSeconds: TimeInterval = 12
    public static let shutdownGrace = Duration.milliseconds(250)
}

public struct LimitWindow: Codable, Equatable {
    public let minutes: Int?
    public let used: Double
    public let resetsAt: Date?

    public init?(minutes: Int?, used: Double, reset: Double?) {
        guard used.isFinite, used >= 0 else { return nil }
        self.minutes = minutes.flatMap { $0 > 0 ? $0 : nil }
        self.used = used
        resetsAt = reset.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }
}

public struct UsageReading: Codable, Equatable {
    public let windows: [LimitWindow]
    public let seenAt: Date

    public init(windows: [LimitWindow], seenAt: Date) {
        self.windows = windows.sorted { ($0.minutes ?? Int.max) < ($1.minutes ?? Int.max) }
        self.seenAt = seenAt
    }

    public static func readClaude(in directory: URL) -> Self? {
        read(file: "claude.json", disabled: claudeDisabled(in: directory), in: directory)
    }

    public static func claudeDisabled(in directory: URL) -> URL {
        directory.appendingPathComponent("claude-disabled")
    }

    public static func readAgy(in directory: URL) -> Self? {
        read(file: "agy.json", disabled: agyDisabled(in: directory), in: directory)
    }

    public static func agyDisabled(in directory: URL) -> URL {
        directory.appendingPathComponent("agy-disabled")
    }

    /// Nil when the marker exists, or for a symlink, a non-regular or over-4 KB file, one with group or
    /// other permissions, or one another user owns. None of this stops another process of this user,
    /// which can write a file that passes.
    private static func read(file: String, disabled: URL, in directory: URL) -> Self? {
        let url = directory.appendingPathComponent(file)
        guard !FileManager.default.fileExists(atPath: disabled.path) else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, info.st_size <= 4096,
              let data = try? handle.read(upToCount: 4097), data.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

import Darwin
import Foundation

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
        let url = directory.appendingPathComponent("claude.json")
        guard !FileManager.default.fileExists(atPath: claudeDisabled(in: directory).path) else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, info.st_size <= 4096,
              let data = try? file.read(upToCount: 4097), data.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public static func claudeDisabled(in directory: URL) -> URL {
        directory.appendingPathComponent("claude-disabled")
    }
}

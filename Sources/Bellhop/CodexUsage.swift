import BellhopSupport
import Darwin
import Foundation

/// Reads only the bounded tail of recent local rollout files. Hook paths are treated as untrusted.
enum CodexUsage {
    static let tailLimit = 64 * 1024
    static var sessions: URL {
        CodexHistory.defaultDB.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true)
    }

    static func latest(in root: URL) -> UsageReading? {
        let root = root.resolvingSymlinksInPath()
        var candidates: [URL] = []
        search: for year in children(of: root, digits: 4) {
            for month in children(of: year, digits: 2) {
                for day in children(of: month, digits: 2) {
                    candidates += children(of: day).filter { $0.lastPathComponent.hasPrefix("rollout-") }.prefix(12)
                    if candidates.count >= 12 { break search }
                }
            }
        }
        return candidates.prefix(12).compactMap { read(path: $0.path, in: root) }.max { $0.seenAt < $1.seenAt }
    }

    private static func children(of dir: URL, digits: Int? = nil) -> [URL] {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        return entries.filter { url in
            guard let digits else { return url.pathExtension == "jsonl" }
            let name = url.lastPathComponent
            let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return name.utf8.count == digits && name.utf8.allSatisfy { (48...57).contains($0) }
                && info?.isDirectory == true && info?.isSymbolicLink == false
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func read(path: String, in root: URL) -> UsageReading? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let root = root.resolvingSymlinksInPath().path
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard file.pathExtension == "jsonl", file.path.hasPrefix(root + "/") else { return nil }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        let start = UInt64(max(0, info.st_size - Int64(tailLimit)))
        do {
            try handle.seek(toOffset: start)
            guard let data = try handle.read(upToCount: tailLimit) else { return nil }
            return parse(data, truncatedHead: start > 0)
        } catch {
            return nil
        }
    }

    static func parse(_ data: Data, truncatedHead: Bool) -> UsageReading? {
        var lines = data.split(separator: 10, omittingEmptySubsequences: false)
        // The first and final pieces can be partial JSON records.
        if !lines.isEmpty { lines.removeLast() }
        if truncatedHead && !lines.isEmpty { lines.removeFirst() }
        let decoder = JSONDecoder()
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        return lines.reversed().lazy.compactMap { line -> UsageReading? in
            guard let row = try? decoder.decode(Event.self, from: Data(line)), row.type == "event_msg",
                  row.payload.type == "token_count", let limits = row.payload.rate_limits,
                  limits.limit_id == nil || limits.limit_id == "codex",
                  let seenAt = clock.date(from: row.timestamp) ?? whole.date(from: row.timestamp) else { return nil }
            let windows = [limits.primary, limits.secondary].compactMap { $0?.window }
            return windows.isEmpty ? nil : UsageReading(windows: windows, seenAt: seenAt)
        }.first
    }

    private struct Event: Decodable {
        let timestamp: String
        let type: String
        let payload: Payload
    }

    private struct Payload: Decodable {
        let type: String
        let rate_limits: Limits?
    }

    private struct Limits: Decodable {
        let limit_id: String?
        let primary: Window?
        let secondary: Window?
    }

    private struct Window: Decodable {
        let used_percent: Double
        let window_minutes: Int?
        let resets_at: Double?

        var window: LimitWindow? { LimitWindow(minutes: window_minutes, used: used_percent, reset: resets_at) }
    }
}

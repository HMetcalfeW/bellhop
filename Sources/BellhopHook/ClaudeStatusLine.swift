import BellhopSupport
import CoreFoundation
import Darwin
import Foundation

enum ClaudeStatusLine {
    enum Status: Int32 { case installed, absent, custom, unavailable }

    private static var command: String { Installer.command(arguments: "statusline") }
    private static var usageDirectory: URL { supportDir.appendingPathComponent("usage", isDirectory: true) }

    static func capture() -> Int32 {
        signal(SIGALRM) { _ in _exit(0) }
        alarm(2)
        let now = Date()
        let disabled = UsageReading.claudeDisabled(in: usageDirectory)
        guard !FileManager.default.fileExists(atPath: disabled.path),
              let data = readInput(), let reading = reading(from: data, now: now) else { return 0 }
        if record(reading) {
            send(Data("{\"kind\":\"usage\",\"agent\":\"claude\"}".utf8))
        }
        let parts = reading.windows.map { window in
            let name = window.minutes == 300 ? "5h" : "week"
            return "\(name) \(String(format: "%.0f", window.used))% used"
        }
        print(parts.joined(separator: " · "))
        return 0
    }

    private static func readInput() -> Data? {
        let limit = 64 * 1024
        var input = Data()
        do {
            while let chunk = try FileHandle.standardInput.read(upToCount: 4096), !chunk.isEmpty {
                input.append(chunk)
                if input.count > limit { return nil }
            }
            return input
        } catch {
            return nil
        }
    }

    private static func reading(from data: Data, now: Date) -> UsageReading? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let limits = json["rate_limits"] as? [String: Any] else { return nil }
        let windows = [("five_hour", 300), ("seven_day", 10_080)].compactMap { key, minutes -> LimitWindow? in
            guard let limit = limits[key] as? [String: Any], let used = number(limit["used_percentage"]) else { return nil }
            return LimitWindow(minutes: minutes, used: used, reset: number(limit["resets_at"]))
        }
        return windows.isEmpty ? nil : UsageReading(windows: windows, seenAt: now)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func record(_ reading: UsageReading) -> Bool {
        let fm = FileManager.default
        let dir = usageDirectory
        do {
            try prepareUsageDirectory()
            if let old = UsageReading.readClaude(in: dir), old.windows == reading.windows,
               abs(reading.seenAt.timeIntervalSince(old.seenAt)) < 60 { return false }
            let target = dir.appendingPathComponent("claude.json")
            let temporary = dir.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: temporary) }
            let data = try JSONEncoder().encode(reading)
            guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { return false }
            guard !fm.fileExists(atPath: UsageReading.claudeDisabled(in: dir).path) else { return false }
            return rename(temporary.path, target.path) == 0
        } catch {
            return false
        }
    }

    private static func prepareUsageDirectory() throws {
        let dir = usageDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    static func status() -> Status { settings().map { state(of: $0) } ?? .unavailable }

    private static func settings() -> [String: Any]? {
        let target = ConfigFile.resolvedTarget(Installer.settingsURL)
        guard FileManager.default.fileExists(atPath: target.path) else { return [:] }
        guard let data = try? Data(contentsOf: target) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func state(of settings: [String: Any]) -> Status {
        guard let value = settings["statusLine"] else { return .absent }
        guard let line = value as? [String: String], line.count == 2, line["type"] == "command",
              Installer.isOurs(line, arguments: "statusline") else { return .custom }
        return .installed
    }

    static func configure(install: Bool) -> Int32 {
        guard var settings = settings() else { return Status.unavailable.rawValue }
        let state = state(of: settings)
        guard state == .absent || state == .installed else { return state.rawValue }
        if !install && state == .absent { return 0 }
        let fm = FileManager.default
        let disabled = UsageReading.claudeDisabled(in: usageDirectory)
        if install, (settings["statusLine"] as? [String: String])?["command"] == command {
            do {
                if fm.fileExists(atPath: disabled.path) {
                    try prepareUsageDirectory()
                    try fm.removeItem(at: disabled)
                }
                return 0
            } catch {
                return Status.unavailable.rawValue
            }
        }
        let target = ConfigFile.resolvedTarget(Installer.settingsURL)
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path), !ConfigFile.backUp(target) { return Status.unavailable.rawValue }
            settings["statusLine"] = install ? ["type": "command", "command": command] : nil
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes])
            try prepareUsageDirectory()
            if !install { try Data().write(to: disabled, options: .atomic) }
            do {
                try data.write(to: target, options: .atomic)
            } catch {
                if !install { try? fm.removeItem(at: disabled) }
                throw error
            }
            if install {
                if fm.fileExists(atPath: disabled.path) { try fm.removeItem(at: disabled) }
            } else {
                try? fm.removeItem(at: usageDirectory.appendingPathComponent("claude.json"))
            }
            return 0
        } catch {
            return Status.unavailable.rawValue
        }
    }
}

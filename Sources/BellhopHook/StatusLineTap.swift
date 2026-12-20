import BellhopSupport
import CoreFoundation
import Darwin
import Foundation

enum StatusLineState: Int32 { case installed, absent, custom, unavailable }

/// What Claude Code's and Antigravity's usage status lines share: the capture that records a usage
/// reading, and the install, status and uninstall of the `statusLine` key in the agent's settings
/// file. A settings file is the user's: only that key changes, a backup comes first, and another
/// status line is never replaced.
struct StatusLineTap {
    /// The hook subcommand the status line runs, and the agent name in the usage ping and file name.
    let argument: String
    let agent: String
    let settingsURL: URL
    /// Boolean members the status line value carries besides `type` and `command`.
    let flags: [String: Bool]
    let disabled: (URL) -> URL
    let read: (URL) -> UsageReading?
    let parse: (Data, Date) -> UsageReading?
    /// What the capture prints for a reading; nil prints nothing.
    let render: (UsageReading) -> String?
    var additionalUsage: ((Data, Date, URL, Bool) -> Data?)? = nil

    private var command: String { Installer.command(arguments: argument) }
    private var usageDirectory: URL { supportDir.appendingPathComponent("usage", isDirectory: true) }

    // MARK: Capture

    func capture() -> Int32 {
        signal(SIGALRM) { _ in _exit(0) }
        alarm(2)
        let now = Date()
        guard !FileManager.default.fileExists(atPath: disabled(usageDirectory).path),
              let data = readInput() else { return 0 }
        let reading = parse(data, now)
        let quotaChanged = reading.map(record) ?? false
        if let envelope = additionalUsage?(data, now, usageDirectory, quotaChanged) {
            send(envelope)
        } else if quotaChanged {
            send(Data("{\"kind\":\"usage\",\"agent\":\"\(agent)\"}".utf8))
        }
        if let reading, let text = render(reading) { print(text) }
        return 0
    }

    private func readInput() -> Data? {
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

    private func record(_ reading: UsageReading) -> Bool {
        let fm = FileManager.default
        let dir = usageDirectory
        do {
            try prepareUsageDirectory()
            if let old = read(dir), old.windows == reading.windows,
               abs(reading.seenAt.timeIntervalSince(old.seenAt)) < 60 { return false }
            let target = dir.appendingPathComponent("\(agent).json")
            let temporary = dir.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: temporary) }
            let data = try JSONEncoder().encode(reading)
            guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { return false }
            guard !fm.fileExists(atPath: disabled(dir).path) else { return false }
            return rename(temporary.path, target.path) == 0
        } catch {
            return false
        }
    }

    private func prepareUsageDirectory() throws {
        let dir = usageDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    // MARK: Install

    func status() -> StatusLineState { settings().map { state(of: $0) } ?? .unavailable }

    /// An absent file is `[:]`; nil when the file cannot be read or is not a JSON object.
    private func settings() -> [String: Any]? {
        let target = ConfigFile.resolvedTarget(settingsURL)
        guard FileManager.default.fileExists(atPath: target.path) else { return [:] }
        guard let data = try? Data(contentsOf: target) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func state(of settings: [String: Any]) -> StatusLineState {
        guard let value = settings["statusLine"] else { return .absent }
        return isOurs(value) ? .installed : .custom
    }

    /// Exactly the members `type`, `command` and `flags`, with the command this program writes.
    private func isOurs(_ value: Any) -> Bool {
        guard let line = value as? [String: Any], line.count == 2 + flags.count, line["type"] as? String == "command",
              Installer.isOurs(line, arguments: argument) else { return false }
        return flags.allSatisfy { key, expected in
            guard let flag = line[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
            return flag.boolValue == expected
        }
    }

    private var statusLine: [String: Any] {
        var line: [String: Any] = ["type": "command", "command": command]
        for (key, value) in flags { line[key] = value }
        return line
    }

    func configure(install: Bool) -> Int32 {
        guard var settings = settings() else { return StatusLineState.unavailable.rawValue }
        let state = state(of: settings)
        guard state == .absent || state == .installed else { return state.rawValue }
        if !install && state == .absent { return 0 }
        let fm = FileManager.default
        let marker = disabled(usageDirectory)
        if install, (settings["statusLine"] as? [String: Any])?["command"] as? String == command {
            do {
                if fm.fileExists(atPath: marker.path) {
                    try prepareUsageDirectory()
                    try fm.removeItem(at: marker)
                }
                return 0
            } catch {
                return StatusLineState.unavailable.rawValue
            }
        }
        let target = ConfigFile.resolvedTarget(settingsURL)
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path), !ConfigFile.backUp(target) { return StatusLineState.unavailable.rawValue }
            settings["statusLine"] = install ? statusLine : nil
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes])
            try prepareUsageDirectory()
            if !install { try Data().write(to: marker, options: .atomic) }
            do {
                try data.write(to: target, options: .atomic)
            } catch {
                if !install { try? fm.removeItem(at: marker) }
                throw error
            }
            if install {
                if fm.fileExists(atPath: marker.path) { try fm.removeItem(at: marker) }
            } else {
                try? fm.removeItem(at: usageDirectory.appendingPathComponent("\(agent).json"))
            }
            return 0
        } catch {
            return StatusLineState.unavailable.rawValue
        }
    }
}

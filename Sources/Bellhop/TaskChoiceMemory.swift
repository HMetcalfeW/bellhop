import BellhopSupport
import Foundation

/// The model and effort last launched with; nil is Default.
struct TaskChoice: Codable, Equatable { var model: String?; var effort: String? }

/// What New Task remembers per harness: one JSON file, mode 0600, written atomically.
///
///     {"v": 1, "choices": {"claude": {"model": "opus", "effort": "high"}, "codex": {"model": "gpt-6.2-sol"}}}
struct TaskChoiceMemory {
    private static let version = 1
    private static let byteLimit = 64 * 1024

    private struct Stored: Codable {
        var v: Int
        var choices: [String: TaskChoice]
    }

    let file: URL

    init(file: URL) { self.file = file }

    /// Empty when the file is missing, unreadable or not version 1. The values are not validated
    /// here; the form checks them against the launch rules.
    func load() -> [TaskHarness: TaskChoice] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.byteLimit + 1), data.count <= Self.byteLimit,
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.v == Self.version else { return [:] }
        var result: [TaskHarness: TaskChoice] = [:]
        for (key, choice) in stored.choices {
            if let harness = TaskHarness(rawValue: key) { result[harness] = choice }
        }
        return result
    }

    /// Keeps the other harness's entry. Best effort: a write that fails leaves the old file.
    func save(_ choice: TaskChoice, for harness: TaskHarness) {
        var choices = load().reduce(into: [String: TaskChoice]()) { $0[$1.key.rawValue] = $1.value }
        choices[harness.rawValue] = choice
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Stored(v: Self.version, choices: choices)) else { return }
        write(data)
    }

    /// Creates a private temp file beside the target and renames it over, so the target is never
    /// partly written and never has looser permissions than 0600.
    private func write(_ data: Data) {
        let fm = FileManager.default
        let dir = file.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = dir.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temp.path, file.path) != 0 { try? fm.removeItem(at: temp) }
    }
}

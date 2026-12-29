import Darwin
import Foundation

/// Rewrites someone else's JSON config (Claude's `settings.json`, Codex's `hooks.json`). With `.required`
/// nothing is replaced before a copy exists. A symlink is written through, so the link stays.
public enum ConfigFile {
    /// How many `<name>.bellhop-backup-*` files of one config file are kept.
    public static let backupsKept = 3
    private static let maxFileBytes = 16 * 1024 * 1024

    /// Follows symlinks, dangling ones too, so a write lands on the target and the link stays.
    public static func resolvedTarget(_ url: URL) -> URL {
        let fm = FileManager.default
        var current = url
        for _ in 0..<32 {
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: current.path) else { break }
            current = dest.hasPrefix("/")
                ? URL(fileURLWithPath: dest)
                : current.deletingLastPathComponent().appendingPathComponent(dest)
        }
        return current.standardizedFileURL
    }

    /// Nil unless it is a regular, readable file holding a JSON object. An absent or empty file is `[:]`.
    public static func loadObject(at url: URL) -> [String: Any]? {
        let (fd, openErrno): (Int32, Int32) = url.path.withCString { path in
            let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            return (fd, fd < 0 ? errno : 0)
        }
        guard fd >= 0 else { return openErrno == ENOENT ? [:] : nil }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= maxFileBytes
        else { return nil }

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if data.count + n > maxFileBytes { return nil }
            data.append(contentsOf: chunk[0..<n])
        }

        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Copies the link's target to `<name>.bellhop-backup-<stamp>`, never overwriting. If the name turns
    /// out taken (unlisted folder, case-insensitive match, another process), the next higher one is tried.
    @discardableResult
    public static func backUp(_ url: URL, at date: Date = Date()) -> Bool {
        let fm = FileManager.default
        let url = resolvedTarget(url)
        let directory = url.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "")
        let existing = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        var file = BackupNames.next(existing: existing, name: url.lastPathComponent, stamp: stamp)
        for _ in 0..<8 {
            let backup = directory.appendingPathComponent(file)
            if (try? fm.copyItem(at: url, to: backup)) != nil {
                pruneBackups(of: url, keeping: backup)
                return true
            }
            // `attributesOfItem` does not follow a symlink, so a dangling link in the way counts as taken.
            guard (try? fm.attributesOfItem(atPath: backup.path)) != nil,
                  let higher = BackupNames.following(file, of: url.lastPathComponent) else { return false }
            file = higher
        }
        return false
    }

    /// Keeps the newest `backupsKept` backups, and always the one at `keeping`. Only regular files named exactly as
    /// `backUp` names this file's backups are deleted. Lookalikes, symlinks, folders and other files' backups stay.
    private static func pruneBackups(of url: URL, keeping: URL) {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let regular = names.filter {
            (try? fm.attributesOfItem(atPath: directory.appendingPathComponent($0).path))?[.type] as? FileAttributeType == .typeRegular
        }
        let newestFirst = BackupNames.newestFirst(regular, name: url.lastPathComponent)
        var kept = Set([keeping.lastPathComponent])
        for backup in newestFirst where kept.count < backupsKept { kept.insert(backup) }
        for backup in newestFirst where !kept.contains(backup) {
            try? fm.removeItem(at: directory.appendingPathComponent(backup))
        }
    }

    /// Whether a failed backup stops a write.
    public enum BackupPolicy {
        case required
        case bestEffort
    }

    public enum WriteFailure: Error {
        /// The existing file at this (symlink-resolved) path could not be backed up.
        case backup(URL)
        case write(Error)

        /// The line to show for a failure of the file `url` (as the user named it, not resolved).
        public func message(for url: URL) -> String {
            switch self {
            case .backup(let target): "Could not back up \(target.path); not touching it."
            case .write(let error): "Could not write \(url.path): \(error)"
            }
        }
    }

    /// Atomic, through a symlink, after a backup. Creates the folder if absent. Nil on success.
    public static func writeObject(
        _ object: [String: Any], to url: URL, options: JSONSerialization.WritingOptions, backup: BackupPolicy
    ) -> WriteFailure? {
        let fm = FileManager.default
        let target = resolvedTarget(url)
        if fm.fileExists(atPath: target.path), !backUp(target), backup == .required {
            return .backup(target)
        }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: object, options: options)
            try data.write(to: target, options: .atomic)
            return nil
        } catch {
            return .write(error)
        }
    }
}

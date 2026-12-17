import Darwin
import Foundation

/// Reading, backing up and rewriting a JSON config file that belongs to someone else (Claude's
/// `settings.json`, Codex's `hooks.json`): the file the user edits is never replaced before a copy
/// of it exists, and a symlinked file is written through, so the link stays.
public enum ConfigFile {
    /// How many `<name>.bellhop-backup-*` files of one config file are kept.
    public static let backupsKept = 3
    /// Upper bound on bytes read from a config file to guard against unbounded reads.
    private static let maxFileBytes = 16 * 1024 * 1024

    /// `url` with any symlinks followed, including a dangling one, so a write lands on the file the
    /// link points at and leaves the link in place.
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

    /// The JSON object in the file at `url`. Nil when the file cannot be opened, is not a regular
    /// file, cannot be read, or is not a JSON object; an absent or empty file is `[:]`.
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

    /// Copies `url` (the file a symlink points at, not the link) to `<name>.bellhop-backup-<stamp>`
    /// beside it, never overwriting an earlier backup. The name comes from `BackupNames.next`; if
    /// that name turns out to be taken (a directory that could not be listed, a case-insensitive
    /// match, another process choosing it at the same moment), the next higher one is tried.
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

    /// Deletes all but the newest `backupsKept` of Bellhop's own backups of `url`, never `keeping`
    /// (the one just made). Only regular files named exactly `<name>.bellhop-backup-<stamp>` or
    /// `<stamp>-<n>`, as `backUp` writes them, are touched: a file that merely looks similar, a
    /// symlink, a directory or another file's backup stays.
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
        /// The file is not touched unless its backup succeeded.
        case required
        /// The write goes ahead whether or not the backup succeeded.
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

    /// Writes `object` as JSON to `url` atomically, through a symlink, after backing up the file
    /// that is there (if any) and creating its folder (if absent). nil on success.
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

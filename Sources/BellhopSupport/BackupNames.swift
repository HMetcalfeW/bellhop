import Foundation

/// The names of Bellhop's config backups: `<name>.bellhop-backup-<stamp>` for the first one in a
/// second and `<name>.bellhop-backup-<stamp>-<n>` (n >= 2) for each later one. Pure, so the naming
/// and the ranking can be tested without a clock or a directory.
public enum BackupNames {
    public struct Parsed: Equatable {
        public let stamp: String
        public let n: Int
    }

    private static func prefix(of name: String) -> String { name + ".bellhop-backup-" }

    private static let pattern = try! NSRegularExpression(
        pattern: "^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z)(?:-([2-9]|[1-9][0-9]+))?\\z")

    /// What follows the prefix, if it is exactly a stamp or a stamp and a suffix that Bellhop writes.
    /// The unsuffixed name is n = 1. A suffix that does not fit an `Int`, or whose successor does
    /// not, is not a Bellhop name.
    public static func parse(_ rest: String) -> Parsed? {
        guard let match = pattern.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
              let stamp = Range(match.range(at: 1), in: rest).map({ String(rest[$0]) })
        else { return nil }
        guard let digits = Range(match.range(at: 2), in: rest).map({ String(rest[$0]) }) else {
            return Parsed(stamp: stamp, n: 1)
        }
        guard let n = Int(digits), n < Int.max else { return nil }
        return Parsed(stamp: stamp, n: n)
    }

    /// The file name for a new backup of `name` made in the second `stamp`, given the names in the
    /// directory. It is one past the highest suffix already used in that second, so a newer backup
    /// never ranks below an older one, even after pruning removed the unsuffixed name.
    public static func next(existing: [String], name: String, stamp: String) -> String {
        let prefix = prefix(of: name)
        let highest = existing
            .compactMap { $0.hasPrefix(prefix) ? parse(String($0.dropFirst(prefix.count))) : nil }
            .filter { $0.stamp == stamp }
            .map(\.n).max() ?? 0
        let n = highest + 1
        return prefix + stamp + (n == 1 ? "" : "-\(n)")
    }

    /// The next higher name in the same second as `file`, a backup of `name`, for when `file` turned out
    /// to be taken after all; nil when `file` is not a Bellhop backup name of `name`.
    public static func following(_ file: String, of name: String) -> String? {
        let prefix = prefix(of: name)
        guard file.hasPrefix(prefix), let parsed = parse(String(file.dropFirst(prefix.count))) else { return nil }
        return prefix + parsed.stamp + "-\(parsed.n + 1)"
    }

    /// The names that are Bellhop backups of `name`, newest first: by stamp, then by suffix.
    public static func newestFirst(_ existing: [String], name: String) -> [String] {
        let prefix = prefix(of: name)
        return existing
            .compactMap { file in
                (file.hasPrefix(prefix) ? parse(String(file.dropFirst(prefix.count))) : nil).map { (file, $0) }
            }
            .sorted { ($0.1.stamp, $0.1.n) > ($1.1.stamp, $1.1.n) }
            .map(\.0)
    }
}

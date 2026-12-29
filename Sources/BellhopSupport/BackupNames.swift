import Foundation

/// Config backup names: `<name>.bellhop-backup-<stamp>` for the first in a second, then `-<n>` from 2.
public enum BackupNames {
    public struct Parsed: Equatable {
        public let stamp: String
        public let n: Int
    }

    private static func prefix(of name: String) -> String { name + ".bellhop-backup-" }

    private static let pattern = try! NSRegularExpression(
        pattern: "^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z)(?:-([2-9]|[1-9][0-9]+))?\\z")

    /// `rest` follows the prefix. No suffix means n = 1. A suffix so large that `Int`
    /// cannot hold the next number is not ours.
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

    /// One past the highest suffix used in `stamp`'s second, so a newer backup never ranks below an
    /// older one, even after pruning removed the unsuffixed name.
    public static func next(existing: [String], name: String, stamp: String) -> String {
        let prefix = prefix(of: name)
        let highest = existing
            .compactMap { $0.hasPrefix(prefix) ? parse(String($0.dropFirst(prefix.count))) : nil }
            .filter { $0.stamp == stamp }
            .map(\.n).max() ?? 0
        let n = highest + 1
        return prefix + stamp + (n == 1 ? "" : "-\(n)")
    }

    /// For when `file` turned out to be taken. Nil when it is not a backup name of `name`.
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

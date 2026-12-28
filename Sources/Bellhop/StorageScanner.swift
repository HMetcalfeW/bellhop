import Darwin
import Foundation

struct StorageDirectoryIdentity: Codable, Equatable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    var isValid: Bool { inode != 0 && (0..<1_000_000_000).contains(birthNanoseconds) }
}

struct StorageSelection: Codable, Equatable, Sendable {
    let path: String
    let identity: StorageDirectoryIdentity

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    static let maximumCount = 8

    static func allowed(_ path: String, home: String) -> Bool {
        StoragePath.isAbsolute(path) && path != "/" && !StoragePath.contains(path, home)
    }

    static func conflict(_ first: String, _ second: String) -> Bool {
        StoragePath.contains(first, second) || StoragePath.contains(second, first)
    }
}

struct StorageMeasurement: Codable, Equatable, Sendable {
    let directory: StorageSelection
    let bytes: Int64
}

struct StorageScanResult: Sendable {
    let rows: [StorageMeasurement]
    let incomplete: Bool
}

enum StoragePath {
    static func local(_ url: URL) -> String? {
        guard url.isFileURL, url.host?.isEmpty != false, isAbsolute(url.path) else { return nil }
        return url.path
    }

    static func isAbsolute(_ path: String) -> Bool {
        guard path.utf8.first == 47, path.utf8.count < Int(MAXPATHLEN), !path.utf8.contains(0) else { return false }
        if path == "/" { return true }
        return path.unicodeScalars.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && String($0) != "." && String($0) != ".." }
    }

    static func contains(_ parent: String, _ path: String) -> Bool {
        parent == path || parent == "/" || path.unicodeScalars.starts(with: (parent + "/").unicodeScalars)
    }

    static func parent(_ path: String) -> String {
        let scalars = path.unicodeScalars
        let end = scalars.lastIndex(of: "/") ?? scalars.startIndex
        return end == scalars.startIndex ? "/" : String(scalars[..<end])
    }

    static func openDirectory(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
    }

    static func openMetadata(_ path: String) -> Int32 {
        open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    static func directoryInfo(_ path: String) -> stat? {
        let fd = openMetadata(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 ? info : nil
    }

    static func identity(_ path: String) -> StorageDirectoryIdentity? {
        guard let info = directoryInfo(path), isMaterialized(info) else { return nil }
        return StorageDirectoryIdentity(info)
    }

    static func isMaterialized(_ info: stat) -> Bool {
        info.st_flags & UInt32(SF_DATALESS) == 0
    }

    static func ancestors(of path: String) -> Set<StorageDirectoryIdentity> {
        var result: Set<StorageDirectoryIdentity> = []
        var cursor = path
        while cursor != "/" {
            cursor = parent(cursor)
            if let identity = identity(cursor) { result.insert(identity) }
        }
        return result
    }

    static func resolvedHome(_ url: URL) -> String? {
        guard let path = local(url), let address = realpath(path, nil) else { return nil }
        defer { free(address) }
        return String(validatingCString: address)
    }
}

struct StorageScanner: Sendable {
    struct Limits: Sendable {
        var entries = 200_000
        var seconds: Duration = .seconds(6)
        var depth = 48
        var children = 32
    }

    static let maximumChildren = 32
    var limits = Limits()

    func pin(_ url: URL, home: URL, excluding selected: [StorageSelection]) -> StorageSelection? {
        guard let path = StoragePath.local(url), let originalHome = StoragePath.local(home),
              let resolvedHome = StoragePath.resolvedHome(home),
              StorageSelection.allowed(path, home: originalHome), StorageSelection.allowed(path, home: resolvedHome),
              !selected.contains(where: { StorageSelection.conflict($0.path, path) }) else { return nil }
        let fd = StoragePath.openMetadata(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.isLocalFolder(fd, path: path, info: info),
              faccessat(fd, ".", R_OK | X_OK, AT_EACCESS) == 0 else { return nil }
        let identity = StorageDirectoryIdentity(info)
        let ancestors = StoragePath.ancestors(of: path)
        // Identity checks cover alternate spellings on case-insensitive volumes and macOS firmlinks.
        guard identity.isValid, identity != StoragePath.identity(resolvedHome),
              !StoragePath.ancestors(of: resolvedHome).contains(identity),
              !selected.contains(where: {
                  $0.identity == identity || ancestors.contains($0.identity)
                      || StoragePath.ancestors(of: $0.path).contains(identity)
              }) else { return nil }
        return StorageSelection(path: path, identity: identity)
    }

    func availableRoots(_ roots: [StorageSelection], home: URL) -> [StorageSelection] {
        roots.filter { root in
            !Task.isCancelled && pin(root.url, home: home, excluding: roots.filter { $0 != root }) == root
        }
    }

    func isCurrent(_ root: StorageSelection) -> Bool {
        let fd = StoragePath.openMetadata(root.path)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && StorageDirectoryIdentity(info) == root.identity
            && Self.isLocalFolder(fd, path: root.path, info: info)
            && faccessat(fd, ".", R_OK | X_OK, AT_EACCESS) == 0
    }

    func scan(_ roots: [StorageSelection]) -> StorageScanResult {
        let selected = roots.prefix(StorageSelection.maximumCount)
        guard !selected.isEmpty else { return StorageScanResult(rows: [], incomplete: false) }
        var result: [StorageMeasurement] = []
        var incomplete = roots.count > selected.count
        for root in selected {
            var walk = Walk(depth: limits.depth, retainedChildren: min(limits.children, Self.maximumChildren),
                            remaining: limits.entries / selected.count,
                            deadline: .now + limits.seconds / selected.count)
            let covered = scan(root, walk: &walk)
            result.append(contentsOf: walk.rows)
            incomplete = incomplete || !covered
        }
        return StorageScanResult(rows: result, incomplete: incomplete)
    }

    private func scan(_ root: StorageSelection, walk: inout Walk) -> Bool {
        guard walk.hasTime, isCurrent(root) else { return false }
        let fd = StoragePath.openDirectory(root.path)
        guard fd >= 0 else { return false }
        var info = stat()
        guard fstat(fd, &info) == 0, StorageDirectoryIdentity(info) == root.identity,
              Self.isLocalFolder(fd, path: root.path, info: info) else {
            close(fd)
            return false
        }
        let total = Total()
        let complete = walk.directory(fd, entry: info, path: root.path, level: 0, root: total, child: nil)
        guard !Task.isCancelled, isCurrent(root) else {
            walk.rows.removeAll()
            return false
        }
        if complete { walk.rows.append(StorageMeasurement(directory: root, bytes: total.bytes)) }
        return complete
    }

    private static func isLocalFolder(_ fd: Int32, path: String, info: stat) -> Bool {
        var volume = statfs()
        return path != "/" && StoragePath.isMaterialized(info)
            && fstatfs(fd, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
            && StoragePath.identity(StoragePath.parent(path))?.device == info.st_dev
    }

    static func allocatedBytes(_ blocks: Int64) -> Int64? {
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: 512)
        return blocks >= 0 && !overflow ? bytes : nil
    }

    private final class Total {
        var bytes: Int64 = 0
        private var files: Set<UInt64> = []

        func add(_ info: stat) -> Bool {
            guard files.insert(info.st_ino).inserted else { return true }
            guard let size = StorageScanner.allocatedBytes(info.st_blocks) else { return false }
            let (next, overflow) = bytes.addingReportingOverflow(size)
            guard !overflow else { return false }
            bytes = next
            return true
        }
    }

    private struct Walk {
        let depth: Int
        let retainedChildren: Int
        var remaining: Int
        let deadline: ContinuousClock.Instant
        var rows: [StorageMeasurement] = []

        init(depth: Int, retainedChildren: Int, remaining: Int, deadline: ContinuousClock.Instant) {
            self.depth = depth
            self.retainedChildren = retainedChildren
            self.remaining = remaining
            self.deadline = deadline
        }

        var hasTime: Bool { !Task.isCancelled && ContinuousClock.now < deadline }

        mutating func directory(_ fd: Int32, entry: stat, path: String, level: Int, root: Total, child: Total?) -> Bool {
            guard let stream = fdopendir(fd) else {
                close(fd)
                return false
            }
            defer { closedir(stream) }
            var complete = true
            while hasTime {
                errno = 0
                guard let next = readdir(stream) else {
                    return complete && errno == 0 && Self.unchanged(fd, since: entry)
                }
                let name = Self.name(next)
                if name == "." || name == ".." { continue }
                guard remaining > 0 else { return false }
                remaining -= 1
                guard let name else {
                    complete = false
                    continue
                }
                complete = item(fd, name: name, entry: entry, path: path, level: level, root: root, child: child) && complete
            }
            return false
        }

        private mutating func item(_ fd: Int32, name: String, entry: stat, path: String, level: Int,
                                   root: Total, child: Total?) -> Bool {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == entry.st_dev else { return false }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else { return true }
            // File Provider placeholders can be on local APFS. Do not enumerate a dataless directory.
            guard StoragePath.isMaterialized(info) else { return false }
            if kind == S_IFDIR {
                return subdirectory(fd, name: name, path: path, level: level, info: info, root: root, child: child)
            }
            let rootComplete = root.add(info)
            let childComplete = child?.add(info) ?? true
            return rootComplete && childComplete
        }

        private mutating func subdirectory(_ fd: Int32, name: String, path: String, level: Int, info: stat,
                                           root: Total, child: Total?) -> Bool {
            guard level < depth else { return false }
            let nextPath = path + "/" + name
            guard nextPath.utf8.count < Int(MAXPATHLEN) else { return false }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard next >= 0 else { return false }
            let identity = StorageDirectoryIdentity(info)
            var opened = stat()
            guard fstat(next, &opened) == 0, StorageDirectoryIdentity(opened) == identity,
                  StoragePath.isMaterialized(opened) else {
                close(next)
                return false
            }
            let subtotal = child ?? Total()
            guard directory(next, entry: opened, path: nextPath, level: level + 1, root: root, child: subtotal),
                  fstatat(fd, name, &opened, AT_SYMLINK_NOFOLLOW) == 0,
                  StorageDirectoryIdentity(opened) == identity else { return false }
            if level == 0 {
                let selection = StorageSelection(path: nextPath, identity: identity)
                retain(StorageMeasurement(directory: selection, bytes: subtotal.bytes))
            }
            return true
        }

        private mutating func retain(_ row: StorageMeasurement) {
            guard !rows.contains(where: { $0.directory.path == row.directory.path }) else { return }
            let index = rows.firstIndex {
                $0.bytes < row.bytes || ($0.bytes == row.bytes && row.directory.path < $0.directory.path)
            } ?? rows.endIndex
            guard index < retainedChildren else { return }
            if rows.count == retainedChildren { rows.removeLast() }
            rows.insert(row, at: index)
        }

        private static func name(_ entry: UnsafeMutablePointer<dirent>) -> String? {
            let capacity = Int(entry.pointee.d_namlen) + 1
            return withUnsafePointer(to: &entry.pointee.d_name) { name in
                name.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(validatingCString: $0)
                }
            }
        }

        private static func unchanged(_ fd: Int32, since before: stat) -> Bool {
            var after = stat()
            return fstat(fd, &after) == 0 && after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
                && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        }
    }
}

import Darwin
import Foundation
import os

struct StorageHistory: Codable, Equatable, Sendable {
    struct Sample: Codable, Equatable, Sendable {
        let checkedAt: Date
        let rows: [StorageMeasurement]
        let incomplete: Bool
    }

    var version = 1
    var enabled = false
    var roots: [StorageSelection] = []
    var samples: [Sample] = []
    var lastAttempt: Date?

    func isValid(home: String) -> Bool {
        guard version == 1, roots.count <= StorageSelection.maximumCount, samples.count <= 2,
              lastAttempt.map(Self.validDate) != false,
              enabled || (roots.isEmpty && samples.isEmpty && lastAttempt == nil) else { return false }
        for (index, root) in roots.enumerated() {
            guard root.identity.isValid, StorageSelection.allowed(root.path, home: home),
                  !roots.prefix(index).contains(where: {
                      $0.identity == root.identity || StorageSelection.conflict($0.path, root.path)
                  }) else { return false }
        }
        if samples.count == 2, samples[0].checkedAt >= samples[1].checkedAt { return false }
        return samples.allSatisfy(isValidSample)
    }

    static func validDate(_ date: Date) -> Bool { (Date.distantPast...Date.distantFuture).contains(date) }

    private func isValidSample(_ sample: Sample) -> Bool {
        let limit = roots.count * (1 + StorageScanner.maximumChildren)
        guard !roots.isEmpty, Self.validDate(sample.checkedAt),
              sample.rows.count <= limit else { return false }
        var paths: Set<String> = []
        var children: [String: Int] = [:]
        for row in sample.rows {
            let directory = row.directory
            guard row.bytes >= 0, directory.identity.isValid, StoragePath.isAbsolute(directory.path),
                  paths.insert(directory.path).inserted else { return false }
            if let root = roots.first(where: { $0.path == directory.path }) {
                guard root.identity == directory.identity else { return false }
                continue
            }
            let parent = StoragePath.parent(directory.path)
            guard roots.contains(where: { $0.path == parent && $0.identity.device == directory.identity.device }) else {
                return false
            }
            children[parent, default: 0] += 1
            guard children[parent, default: 0] <= StorageScanner.maximumChildren else { return false }
        }
        return sample.incomplete || roots.allSatisfy { paths.contains($0.path) }
    }

    func hasAttemptToday(_ now: Date, calendar: Calendar) -> Bool {
        [lastAttempt, samples.last?.checkedAt].contains { date in
            date.map { calendar.isDate($0, inSameDayAs: now) } ?? false
        }
    }

    mutating func record(_ result: StorageScanResult, checkedAt: Date, calendar: Calendar) {
        let prior = samples.last {
            $0.checkedAt < checkedAt && !calendar.isDate($0.checkedAt, inSameDayAs: checkedAt)
        }
        samples = prior.map { [$0] } ?? []
        samples.append(Sample(checkedAt: checkedAt, rows: result.rows, incomplete: result.incomplete))
    }

    func report(now: Date, calendar: Calendar, excluding invalidPaths: Set<String> = []) -> StorageReport? {
        guard let latest = samples.last, Self.validDate(latest.checkedAt) else { return nil }
        let prior = lastAttempt.map { $0 <= latest.checkedAt } == false
            ? nil : comparableSample(to: latest, now: now, calendar: calendar)
        let previousRows = Dictionary(uniqueKeysWithValues: (prior?.rows ?? []).map { ($0.directory.path, $0) })
        let measured = latest.rows.filter { row in
            let path = row.directory.path
            return !invalidPaths.contains(path) && !invalidPaths.contains(StoragePath.parent(path))
        }
        guard !measured.isEmpty else { return nil }
        // A root's own row exists only when its whole tree was measured. A retained child is insufficient.
        let currentRows = Dictionary(uniqueKeysWithValues: measured.map { ($0.directory.path, $0) })
        let currentRoots = roots.filter { currentRows[$0.path]?.directory == $0 }
        let comparableRoots = Set(currentRoots.filter { previousRows[$0.path]?.directory == $0 }.map(\.path))
        let rows = measured.map { row in
            let path = row.directory.path
            let previous = previousRows[path]
            let comparable = comparableRoots.contains(path) || comparableRoots.contains(StoragePath.parent(path))
            let change = comparable && previous?.directory == row.directory ? previous.map { row.bytes - $0.bytes } : nil
            return StorageRow(url: row.directory.url, bytes: row.bytes, change: change)
        }
        return StorageReport(checkedAt: latest.checkedAt, rows: rows, incomplete: latest.incomplete || currentRoots.count != roots.count,
                             previousCheckedAt: rows.contains { $0.change != nil } ? prior?.checkedAt : nil)
    }

    private func comparableSample(to latest: Sample, now: Date, calendar: Calendar) -> Sample? {
        guard samples.count == 2, Self.validDate(now), latest.checkedAt <= now else { return nil }
        let prior = samples[0]
        let elapsed = latest.checkedAt.timeIntervalSince(prior.checkedAt)
        guard (12 * 3600...36 * 3600).contains(elapsed),
              let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: latest.checkedAt)),
              calendar.isDate(prior.checkedAt, inSameDayAs: yesterday) else { return nil }
        return prior
    }
}

struct StorageHistoryStore: Sendable {
    struct UnsupportedSupportPath: Error {}

    private static let filename = "StorageWatch.json"
    private static let pending = "StorageWatch.json.pending"
    private static let revocation = "StorageWatch.revoked"
    private static let maximumSize = 4 * 1024 * 1024
    let support: URL

    func load(home: URL) throws -> StorageHistory {
        try restore(home: home).history
    }

    func restore(home: URL, retainingGuard: Bool = false) throws
        -> (history: StorageHistory, needsClearRetry: Bool, comparisonInvalidated: Bool, marker: RevocationGuard?) {
        guard let dir = try openSupport(create: false) else { return (StorageHistory(), false, false, nil) }
        defer { close(dir) }
        var marker = stat()
        let markerExists = fstatat(dir, Self.revocation, &marker, AT_SYMLINK_NOFOLLOW) == 0
        if markerExists {
            guard Self.privateGuardFile(marker) else { throw CocoaError(.fileReadCorruptFile) }
            if marker.st_size != 0 {
                let stored = try? load(home: home, from: dir)
                let needsClear = stored?.enabled != false
                let guardFile = retainingGuard && needsClear ? try retainGuard(in: dir) : nil
                return (StorageHistory(), needsClear, false, guardFile)
            }
        } else if errno != ENOENT {
            throw CocoaError(.fileReadUnknown)
        }
        let history = try load(home: home, from: dir)
        // A save may have failed before it could create the pending entry.
        var pending = stat()
        let pendingIsAbsent = fstatat(dir, Self.pending, &pending, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        let comparisonInvalidated = !pendingIsAbsent || faccessat(dir, ".", W_OK | X_OK, AT_EACCESS) != 0
        let guardFile = retainingGuard && history.enabled ? try retainGuard(in: dir, missing: !markerExists) : nil
        return (history, false, comparisonInvalidated, guardFile)
    }

    private func load(home: URL, from dir: Int32) throws -> StorageHistory {
        var entry = stat()
        guard fstatat(dir, Self.filename, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return StorageHistory() }
            throw CocoaError(.fileReadUnknown)
        }
        guard Self.privateStateFile(entry) else { throw CocoaError(.fileReadCorruptFile) }
        let fd = openat(dir, Self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, Self.privateStateFile(info),
              info.st_dev == entry.st_dev, info.st_ino == entry.st_ino,
              let bytes = try handle.read(upToCount: Self.maximumSize + 1), bytes.count == Int(info.st_size),
              let path = StoragePath.local(home) else { throw CocoaError(.fileReadCorruptFile) }
        let history = try JSONDecoder().decode(StorageHistory.self, from: bytes)
        guard history.isValid(home: path) else { throw CocoaError(.fileReadCorruptFile) }
        return history
    }

    private static func privateGuardFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o777 == 0o600
            && info.st_uid == geteuid() && info.st_nlink == 1
    }

    private static func privateStateFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o777 == 0o600 && info.st_uid == geteuid()
            && info.st_nlink == 1 && (1...Self.maximumSize).contains(Int(info.st_size))
    }

    func save(_ history: StorageHistory, mayCommit: () -> Bool = { true }) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let bytes = try encoder.encode(history)
        guard bytes.count <= Self.maximumSize, let dir = try openSupport(create: true) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { close(dir) }
        guard unlinkat(dir, Self.pending, 0) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        let fd = openat(dir, Self.pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = unlinkat(dir, Self.pending, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
        guard mayCommit() else { throw CancellationError() }
        guard renameat(dir, Self.pending, dir, Self.filename) == 0, fsync(dir) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func clear() throws {
        guard let dir = try openSupport(create: false) else { return }
        defer { close(dir) }
        try clear(in: dir)
    }

    private func clear(in dir: Int32) throws {
        let pendingRemoved = unlinkat(dir, Self.pending, 0) == 0 || errno == ENOENT
        let historyRemoved = unlinkat(dir, Self.filename, 0) == 0 || errno == ENOENT
        guard pendingRemoved, historyRemoved, fsync(dir) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    // Keep this descriptor open while enabled. Directory permissions can block unlink and rename
    // while the already-open private file can still durably veto the old consent record.
    final class RevocationGuard: Sendable {
        private let directory: Int32
        private let file: Int32
        private let mayCreate: Bool
        private let pendingDirectorySync: OSAllocatedUnfairLock<(@Sendable (Int32) -> Bool)?>

        fileprivate init(directory: Int32, file: Int32, mayCreate: Bool = false,
                         syncDirectory: (@Sendable (Int32) -> Bool)? = nil) {
            self.directory = directory
            self.file = file
            self.mayCreate = mayCreate
            pendingDirectorySync = OSAllocatedUnfairLock(initialState: syncDirectory)
        }

        deinit {
            if file >= 0 { close(file) }
            close(directory)
        }

        func openingMissingGuard(in store: StorageHistoryStore,
                                 syncDirectory: @escaping @Sendable (Int32) -> Bool = { fsync($0) == 0 })
            -> RevocationGuard {
            guard mayCreate, sharesSupport(with: store) else { return self }
            let copy = fcntl(directory, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { return self }
            // A marker that appeared since restore cannot authorize this saved watch list.
            guard let opened = try? StorageHistoryStore.openGuardFile(in: copy, creationFlags: O_CREAT | O_EXCL) else {
                close(copy)
                return self
            }
            // Keep the exclusively created marker even if this first sync fails.
            let marker = RevocationGuard(directory: copy, file: opened, syncDirectory: syncDirectory)
            _ = marker.syncDirectoryIfNeeded()
            return marker
        }

        func syncDirectoryIfNeeded() -> Bool {
            pendingDirectorySync.withLock { pending in
                guard let synchronize = pending else { return true }
                guard synchronize(directory) else { return false }
                pending = nil
                return true
            }
        }

        func revoke() -> Bool {
            var marker: UInt8 = 1
            var info = stat()
            guard fstat(file, &info) == 0, StorageHistoryStore.privateGuardFile(info),
                  pwrite(file, &marker, 1, 0) == 1, fsync(file) == 0 else { return false }
            return syncDirectoryIfNeeded() && matchesFile(in: directory)
        }

        func permit() throws {
            var info = stat()
            guard fstat(file, &info) == 0, StorageHistoryStore.privateGuardFile(info),
                  info.st_size == 0 || (ftruncate(file, 0) == 0 && fsync(file) == 0) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }

        func matches(_ store: StorageHistoryStore, requiringPermit: Bool = false) -> Bool {
            guard let dir = try? store.openSupport(create: false) else { return false }
            defer { close(dir) }
            return matchesSupport(in: dir) && matchesFile(in: dir, requiringPermit: requiringPermit)
        }

        func savedHistory(home: URL, in store: StorageHistoryStore) -> StorageHistory? {
            guard let dir = try? store.openSupport(create: false) else { return nil }
            defer { close(dir) }
            guard matchesSupport(in: dir), let history = try? store.load(home: home, from: dir) else { return nil }
            if matchesFile(in: dir, requiringPermit: true) { return history }

            var entry = stat()
            guard mayCreate, fstatat(dir, StorageHistoryStore.revocation, &entry, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { return nil }
            return history
        }

        private func matchesFile(in dir: Int32, requiringPermit: Bool = false) -> Bool {
            var current = stat()
            var open = stat()
            return fstatat(dir, StorageHistoryStore.revocation, &current, AT_SYMLINK_NOFOLLOW) == 0
                && fstat(file, &open) == 0 && StorageHistoryStore.privateGuardFile(current)
                && current.st_dev == open.st_dev && current.st_ino == open.st_ino
                && (!requiringPermit || current.st_size == 0)
        }

        func sharesSupport(with store: StorageHistoryStore) -> Bool {
            guard let dir = try? store.openSupport(create: false) else { return false }
            defer { close(dir) }
            return matchesSupport(in: dir)
        }

        private func matchesSupport(in dir: Int32) -> Bool {
            var current = stat()
            var open = stat()
            return fstat(dir, &current) == 0 && fstat(directory, &open) == 0
                && current.st_dev == open.st_dev && current.st_ino == open.st_ino
        }
    }

    func openGuard(replacingInvalid: Bool = false) throws -> RevocationGuard {
        guard let dir = try openSupport(create: true) else { throw CocoaError(.fileWriteUnknown) }
        do {
            if replacingInvalid { try removeInvalidGuard(in: dir) }
            let file = try Self.openGuardFile(in: dir, creationFlags: O_CREAT)
            guard fsync(dir) == 0 else {
                close(file)
                throw CocoaError(.fileWriteUnknown)
            }
            return RevocationGuard(directory: dir, file: file)
        } catch {
            close(dir)
            throw error
        }
    }

    private func retainGuard(in dir: Int32, missing: Bool = false) throws -> RevocationGuard {
        // Keep the directory that held the restored consent even when its guard cannot be opened.
        let copy = fcntl(dir, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw CocoaError(.fileReadUnknown) }
        let file = missing ? -1 : (try? Self.openGuardFile(in: dir)) ?? -1
        return RevocationGuard(directory: copy, file: file, mayCreate: missing)
    }

    private static func openGuardFile(in dir: Int32, creationFlags: Int32 = 0) throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | creationFlags
        let file = openat(dir, revocation, flags, 0o600)
        var info = stat()
        guard file >= 0, fstat(file, &info) == 0, privateGuardFile(info) else {
            if file >= 0 { close(file) }
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    private func removeInvalidGuard(in dir: Int32) throws {
        var info = stat()
        guard fstatat(dir, Self.revocation, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw CocoaError(.fileWriteUnknown)
        }
        guard !Self.privateGuardFile(info) else { return }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFLNK else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Clear the old consent durably before removing the invalid entry that vetoes its restore.
        try clear(in: dir)
        guard unlinkat(dir, Self.revocation, 0) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func openSupport(create: Bool) throws -> Int32? {
        guard let path = StoragePath.local(support), path != "/" else { throw CocoaError(.fileNoSuchFile) }
        let existing = StoragePath.openDirectory(path)
        if existing >= 0 { return existing }
        if errno == ENOTDIR || errno == ELOOP { throw UnsupportedSupportPath() }
        guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        guard create else { return nil }
        let parent = StoragePath.openDirectory(StoragePath.parent(path))
        guard parent >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(parent) }
        let name = support.lastPathComponent
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        return fd
    }
}

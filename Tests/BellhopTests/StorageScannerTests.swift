import Darwin
import Foundation
import Testing
@testable import Bellhop

@Suite struct StorageScannerTests {
    @Test func identifiesDatalessObjectsFromStatFlags() {
        var info = stat()
        #expect(StoragePath.isMaterialized(info))
        info.st_flags = UInt32(SF_DATALESS)
        #expect(!StoragePath.isMaterialized(info))
    }

    @Test func pinsOnlyLocalDirectoriesAndRejectsOverlapsAndLinks() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let folder = try fixture.directory("Work")
        let child = try fixture.directory("Work/Child")
        let unrelated = try fixture.directory("Work-other")
        let link = fixture.home.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let alias = folder.appendingPathComponent("Alias")
        try Data().write(to: alias)
        let scanner = StorageScanner()
        let pinned = try fixture.pin(folder)
        #expect(scanner.pin(child, home: fixture.home, excluding: [pinned]) == nil)
        #expect(scanner.pin(folder, home: fixture.home, excluding: [pinned]) == nil)
        #expect(scanner.pin(folder, home: fixture.home, excluding: [try fixture.pin(child)]) == nil)
        #expect(scanner.pin(unrelated, home: fixture.home, excluding: [pinned]) != nil)
        for excluded in [fixture.home, fixture.base, URL(fileURLWithPath: "/"), link,
                         link.appendingPathComponent("Child"), alias,
                         try #require(URL(string: "file://example.invalid/folder"))] {
            #expect(scanner.pin(excluded, home: fixture.home, excluding: []) == nil)
        }
        let alternate = fixture.home.appendingPathComponent("work")
        if FileManager.default.fileExists(atPath: alternate.path) {
            #expect(scanner.pin(alternate.appendingPathComponent("Child"), home: fixture.home, excluding: [pinned]) == nil)
        }
    }

    @Test func splitsPathsAtSlashesBeforeLeadingCombiningMarks() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let child = try fixture.directory("Root/\u{301}child")
        let selection = try fixture.pin(root)
        #expect(StoragePath.isAbsolute(child.path))
        #expect(!StoragePath.isAbsolute(root.path + "//\u{301}child"))
        #expect(StoragePath.parent(child.path) == root.path)
        #expect(StoragePath.contains(root.path, child.path))
        #expect(StorageScanner().pin(child, home: fixture.home, excluding: [selection]) == nil)
        let result = StorageScanner().scan([selection])
        var history = StorageHistory(enabled: true, roots: [selection])
        history.record(result, checkedAt: StorageHistoryTests.day, calendar: StorageHistoryTests.calendar)
        #expect(history.isValid(home: fixture.home.path))
        #expect(result.rows.contains { $0.directory.url == child })
    }

    @Test func restoresOnlyPinnedRootsOutsideResolvedHomeAndOtherSelections() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Root"))
        let child = try fixture.pin(fixture.directory("Root/Child"))
        let unrelated = try fixture.pin(fixture.directory("Unrelated"))
        let homeAlias = fixture.base.appendingPathComponent("HomeAlias")
        try FileManager.default.createSymbolicLink(at: homeAlias, withDestinationURL: root.url)
        let scanner = StorageScanner()
        #expect(scanner.availableRoots([root, child, unrelated], home: homeAlias) == [unrelated])
        #expect(scanner.availableRoots([root, unrelated], home: homeAlias) == [unrelated])
    }

    @Test func measuresAllocatedBytesAndCountsHardLinksOncePerIndependentDirectory() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let folder = try fixture.directory("Work")
        let first = try fixture.directory("Work/First")
        let second = try fixture.directory("Work/Second")
        _ = try fixture.directory("Work/Second/Nested")
        let original = try fixture.file("Work/First/data")
        try FileManager.default.linkItem(at: original, to: first.appendingPathComponent("same"))
        try FileManager.default.linkItem(at: original, to: second.appendingPathComponent("Nested/same"))
        let sparse = second.appendingPathComponent("sparse")
        let fd = open(sparse.path, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(ftruncate(fd, 64 * 1024 * 1024) == 0)
        let bytes = try fixture.allocated(original)
        let sparseBytes = try fixture.allocated(sparse)
        let result = StorageScanner().scan([try fixture.pin(folder)])
        #expect(!result.incomplete)
        #expect(Dictionary(uniqueKeysWithValues: result.rows.map { ($0.directory.path, $0.bytes) }) == [
            folder.path: bytes + sparseBytes, first.path: bytes, second.path: bytes + sparseBytes,
        ])
        #expect(sparseBytes < 64 * 1024 * 1024)
        #expect(StorageScanner.allocatedBytes(Int64.max) == nil)
        #expect(StorageScanner.allocatedBytes(-1) == nil)
    }

    @Test func skipsLinksAndSpecialFilesWithoutDiscardingTheTotal() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Work")
        let child = try fixture.directory("Work/Child")
        let elsewhere = try fixture.directory("Elsewhere")
        _ = try fixture.file("Elsewhere/data")
        let data = try fixture.file("Work/Child/data")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("internal"), withDestinationURL: child)
        try FileManager.default.createSymbolicLink(at: child.appendingPathComponent("loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("external"), withDestinationURL: elsewhere)
        try #require(mkfifo(child.appendingPathComponent("fifo").path, 0o600) == 0)
        let result = StorageScanner().scan([try fixture.pin(root)])
        let bytes = try fixture.allocated(data)
        #expect(!result.incomplete)
        #expect(Dictionary(uniqueKeysWithValues: result.rows.map { ($0.directory.path, $0.bytes) }) == [
            root.path: bytes, child.path: bytes,
        ])
    }

    @Test func keepsCompleteSiblingsWhenAnotherSubtreeIsUnreadable() throws {
        guard geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Work")
        let good = try fixture.directory("Work/Good")
        let inaccessible = try fixture.directory("Work/Bad/Unreadable")
        let data = try fixture.file("Work/Good/data")
        try #require(chmod(inaccessible.path, 0) == 0)
        defer { _ = chmod(inaccessible.path, 0o700) }
        let result = StorageScanner().scan([try fixture.pin(root)])
        #expect(result.incomplete)
        #expect(result.rows == [StorageMeasurement(directory: try fixture.pin(good), bytes: try fixture.allocated(data))])
    }

    @Test func preservesRootTotalsAndDailyGrowthForCachesWithManyChildren() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let cache = try fixture.directory("Caches")
        let pinned = try fixture.pin(cache)
        let names = (0..<45).map { String(format: "Item-%02d", $0) }
        var sizes: [String: Int64] = [:]
        for name in names {
            _ = try fixture.directory("Caches/\(name)")
            sizes[name] = try fixture.allocated(fixture.file("Caches/\(name)/data"))
        }
        // Give a late directory more allocated bytes without changing the root's entries.
        let order = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        let largest = try #require(order.dropFirst(StorageScanner.maximumChildren).last)
        sizes[largest, default: 0] += try fixture.allocated(fixture.file("Caches/\(largest)/second"))
        let scanner = StorageScanner()
        let baseline = scanner.scan([pinned])
        let rootBytes = sizes.values.reduce(0, +)
        let childRows = baseline.rows.filter { $0.directory != pinned }
        let ranked = names.sorted {
            let first = sizes[$0, default: 0]
            let second = sizes[$1, default: 0]
            return first == second ? $0 < $1 : first > second
        }
        #expect(!baseline.incomplete)
        #expect(childRows.first?.directory.url.lastPathComponent == largest)
        #expect(childRows.map { $0.directory.url.lastPathComponent } == Array(ranked.prefix(StorageScanner.maximumChildren)))
        #expect(baseline.rows.first { $0.directory == pinned }?.bytes == rootBytes)

        let extraLargest = try fixture.allocated(fixture.file("Caches/\(largest)/third"))
        let omitted = try #require(ranked.last)
        let extraOther = try fixture.allocated(fixture.file("Caches/\(omitted)/second"))
        let latest = scanner.scan([pinned])
        var history = StorageHistory(enabled: true, roots: [pinned])
        let yesterday = StorageHistoryTests.day
        let today = yesterday.addingTimeInterval(24 * 3600)
        let calendar = StorageHistoryTests.calendar
        history.record(baseline, checkedAt: yesterday, calendar: calendar)
        history.record(latest, checkedAt: today, calendar: calendar)
        let report = try #require(history.report(now: today, calendar: calendar))
        #expect(!report.incomplete)
        #expect(report.previousCheckedAt == yesterday)
        #expect(report.rows.first { $0.url == cache }?.change == extraLargest + extraOther)
        #expect(report.rows.first { $0.url.lastPathComponent == largest }?.change == extraLargest)
    }

    @Test func boundsDepthEntriesAndTimeAndOnlyCapsRetainedChildren() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let broad = try fixture.directory("Broad")
        let narrow = try fixture.directory("Narrow")
        _ = try fixture.directory("Broad/A/TooDeep")
        _ = try fixture.directory("Broad/B")
        _ = try fixture.directory("Broad/C")
        _ = try fixture.file("Narrow/data")
        let roots = try [fixture.pin(broad), fixture.pin(narrow)]
        let entryLimited = StorageScanner(limits: .init(entries: 4)).scan(roots)
        #expect(entryLimited.incomplete)
        #expect(entryLimited.rows.contains { $0.directory == roots[1] })
        #expect(!entryLimited.rows.contains { $0.directory == roots[0] })
        let depthLimited = StorageScanner(limits: .init(depth: 1)).scan(roots)
        #expect(depthLimited.incomplete)
        #expect(!depthLimited.rows.contains { $0.directory.url.lastPathComponent == "A" })
        let candidatesLimited = StorageScanner(limits: .init(children: 1)).scan(roots)
        #expect(!candidatesLimited.incomplete)
        #expect(candidatesLimited.rows.count == 3)
        #expect(candidatesLimited.rows.contains { $0.directory == roots[0] })
        #expect(candidatesLimited.rows.contains { $0.directory.url.lastPathComponent == "A" })
        let timeLimited = StorageScanner(limits: .init(seconds: .zero)).scan(roots)
        #expect(timeLimited.incomplete)
        #expect(timeLimited.rows.isEmpty)
    }

    @Test func refusesToMeasureAReplacementDirectoryOrAnUnreadableRoot() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Work")
        let pinned = try fixture.pin(root)
        if geteuid() != 0 {
            try #require(chmod(root.path, 0) == 0)
            #expect(StorageScanner().scan([pinned]).incomplete)
            try #require(chmod(root.path, 0o700) == 0)
        }
        try FileManager.default.moveItem(at: root, to: fixture.home.appendingPathComponent("Moved"))
        _ = try fixture.directory("Work")
        let result = StorageScanner().scan([pinned])
        #expect(result.incomplete)
        #expect(result.rows.isEmpty)
    }
}

struct StorageTestFolders {
    let base: URL
    let home: URL
    let support: URL

    init() throws {
        // Foundation can return /var paths for temporary folders even after resolving symlinks.
        base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Bellhop-Storage-\(UUID().uuidString)", isDirectory: true)
        home = base.appendingPathComponent("Home", isDirectory: true)
        support = base.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func directory(_ relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func file(_ relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try Data(repeating: 1, count: 8192).write(to: url)
        return url
    }

    func allocated(_ url: URL) throws -> Int64 {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return try #require(StorageScanner.allocatedBytes(info.st_blocks))
    }

    func pin(_ url: URL) throws -> StorageSelection {
        try #require(StorageScanner().pin(url, home: home, excluding: []))
    }

    func remove() { try? FileManager.default.removeItem(at: base) }
}

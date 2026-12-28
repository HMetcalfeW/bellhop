import Darwin
import Foundation
import Testing
@testable import Bellhop

@Suite struct StorageHistoryTests {
    @Test func comparesMatchingRowsAndRetainsYesterdayAcrossSameDayRefreshes() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Work"))
        let child = try fixture.pin(fixture.directory("Work/Child"))
        let new = try fixture.pin(fixture.directory("Work/New"))
        var history = StorageHistory(enabled: true, roots: [root])
        let yesterday = Self.day
        let today = yesterday.addingTimeInterval(24 * 3600)
        history.record(result([(root, 10), (child, 7)]), checkedAt: yesterday, calendar: Self.calendar)
        history.record(result([(root, 20), (child, 4)]), checkedAt: today, calendar: Self.calendar)
        let refresh = today.addingTimeInterval(3600)
        history.record(result([(root, 25), (child, 2), (new, 9)]), checkedAt: refresh, calendar: Self.calendar)
        let report = try #require(history.report(now: refresh, calendar: Self.calendar))
        #expect(report.previousCheckedAt == yesterday)
        #expect(report.checkedAt == refresh)
        #expect(report.rows.map(\.change) == [15, -5, nil])
        #expect(history.samples.map(\.checkedAt) == [yesterday, refresh])
    }

    @Test(arguments: [11, 12, 36, 37, 48]) func enforcesElapsedTimeAndAdjacentLocalDay(_ hours: Int) throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Work"))
        var history = StorageHistory(enabled: true, roots: [root])
        let prior = Self.day.addingTimeInterval((hours >= 36 ? 0 : 18) * 3600)
        let now = prior.addingTimeInterval(Double(hours) * 3600)
        history.record(result([(root, 10)]), checkedAt: prior, calendar: Self.calendar)
        history.record(result([(root, 20)]), checkedAt: now, calendar: Self.calendar)
        let report = try #require(history.report(now: now, calendar: Self.calendar))
        #expect(report.rows.first?.change == (hours == 12 || hours == 36 ? 10 : nil))
    }

    @Test func timeZoneAndClockChangesPreserveConsentWithoutComparingSameDayReadings() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Work"))
        var history = StorageHistory(enabled: true, roots: [root])
        let yesterday = Self.day.addingTimeInterval(23 * 3600)
        let today = Self.day.addingTimeInterval(36 * 3600)
        history.record(result([(root, 10)]), checkedAt: yesterday, calendar: Self.calendar)
        history.record(result([(root, 20)]), checkedAt: today, calendar: Self.calendar)
        history.lastAttempt = today
        let store = StorageHistoryStore(support: fixture.support)
        try store.save(history)
        let loaded = try store.load(home: fixture.home)
        #expect(loaded.enabled)
        var shifted = Self.calendar
        shifted.timeZone = try #require(TimeZone(secondsFromGMT: 2 * 3600))
        #expect(loaded.report(now: today, calendar: shifted)?.previousCheckedAt == nil)
        #expect(loaded.hasAttemptToday(today.addingTimeInterval(-60), calendar: shifted))
    }

    @Test func excludesPartialFutureAndReplacedRowsFromComparison() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Work"))
        let child = try fixture.pin(fixture.directory("Work/Child"))
        try FileManager.default.moveItem(at: child.url, to: fixture.home.appendingPathComponent("Moved"))
        let replacement = try fixture.pin(fixture.directory("Work/Child"))
        var history = StorageHistory(enabled: true, roots: [root])
        let today = Self.day.addingTimeInterval(24 * 3600)
        history.record(result([(root, 10), (child, 10)]), checkedAt: Self.day, calendar: Self.calendar)
        history.record(result([(root, 20), (replacement, 20)]), checkedAt: today, calendar: Self.calendar)
        #expect(history.report(now: today, calendar: Self.calendar)?.rows.map(\.change) == [10, nil])
        #expect(history.report(now: Self.day, calendar: Self.calendar)?.rows.map(\.change) == [nil, nil])
        history.record(result([(replacement, 20)], incomplete: true), checkedAt: today, calendar: Self.calendar)
        #expect(history.report(now: today, calendar: Self.calendar)?.rows.first?.change == nil)
        history.lastAttempt = today.addingTimeInterval(60)
        #expect(history.report(now: today, calendar: Self.calendar)?.rows.first?.change == nil)
        #expect(history.report(now: today, calendar: Self.calendar)?.checkedAt == today)
        history.record(result([], incomplete: true), checkedAt: today.addingTimeInterval(60), calendar: Self.calendar)
        #expect(history.report(now: today.addingTimeInterval(60), calendar: Self.calendar) == nil)
        let tomorrow = today.addingTimeInterval(24 * 3600)
        history.record(result([(root, 30)]), checkedAt: tomorrow, calendar: Self.calendar)
        #expect(history.report(now: tomorrow, calendar: Self.calendar)?.rows.first?.change == nil)
    }

    @Test func comparesOnlyRootsWithAnExactTotalInBothSamples() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let healthy = try fixture.pin(fixture.directory("Healthy"))
        let healthyChild = try fixture.pin(fixture.directory("Healthy/Child"))
        let priorPartial = try fixture.pin(fixture.directory("PriorPartial"))
        let priorPartialChild = try fixture.pin(fixture.directory("PriorPartial/Child"))
        let latestPartial = try fixture.pin(fixture.directory("LatestPartial"))
        let latestPartialChild = try fixture.pin(fixture.directory("LatestPartial/Child"))
        var history = StorageHistory(enabled: true, roots: [healthy, priorPartial, latestPartial])
        history.record(result([(healthy, 10), (healthyChild, 5), (priorPartialChild, 1), (latestPartial, 4),
                               (latestPartialChild, 1)], incomplete: true), checkedAt: Self.day, calendar: Self.calendar)
        let today = Self.day.addingTimeInterval(24 * 3600)
        history.record(result([(healthy, 20), (healthyChild, 8), (priorPartial, 8), (priorPartialChild, 2),
                               (latestPartialChild, 2)], incomplete: true), checkedAt: today, calendar: Self.calendar)
        let report = try #require(history.report(now: today, calendar: Self.calendar))
        #expect(report.incomplete)
        #expect(report.previousCheckedAt == Self.day)
        #expect(report.rows.map(\.change) == [10, 3, nil, nil, nil])
    }

    @Test func storesOnlyPrivateBoundedVersionedStateAndClearsIt() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Work"))
        let store = StorageHistoryStore(support: fixture.support)
        #expect(try store.load(home: fixture.home) == StorageHistory())
        #expect(!FileManager.default.fileExists(atPath: fixture.support.path))
        var saved = StorageHistory(enabled: true, roots: [root], lastAttempt: Self.day)
        saved.record(result([(root, 10)]), checkedAt: Self.day, calendar: Self.calendar)
        try store.save(saved)
        #expect(try store.load(home: fixture.home) == saved)
        let file = fixture.support.appendingPathComponent("StorageWatch.json")
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        try #require(chmod(file.path, 0o644) == 0)
        #expect(throws: (any Error).self) { try store.load(home: fixture.home) }
        saved.version = 2
        try store.save(saved)
        #expect(throws: (any Error).self) { try store.load(home: fixture.home) }
        let lingering = fixture.support.appendingPathComponent("StorageWatch.json.pending")
        try Data().write(to: lingering)
        try store.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.support.path).isEmpty)
        #expect(try store.load(home: fixture.home) == StorageHistory())
    }

    @Test func rejectsHistoryOutsideItsScopeAndDoesNotFollowSubstitutedFiles() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Root"))
        let other = try fixture.pin(fixture.directory("Other"))
        let store = StorageHistoryStore(support: fixture.support)
        var invalid = StorageHistory(enabled: true, roots: [root])
        invalid.record(result([(root, 10), (other, 30)]), checkedAt: Self.day, calendar: Self.calendar)
        try store.save(invalid)
        #expect(throws: (any Error).self) { try store.load(home: fixture.home) }
        let file = fixture.support.appendingPathComponent("StorageWatch.json")
        let elsewhere = fixture.base.appendingPathComponent("AnotherFile")
        try FileManager.default.moveItem(at: file, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        #expect(throws: (any Error).self) { try store.load(home: fixture.home) }
        try store.clear()
        #expect(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    @Test func restoreDetectsPendingEntryWithoutFollowingIt() throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Root"))
        let store = StorageHistoryStore(support: fixture.support)
        let saved = StorageHistory(enabled: true, roots: [root])
        try store.save(saved)
        #expect(try !store.restore(home: fixture.home).comparisonInvalidated)

        let pending = fixture.support.appendingPathComponent("StorageWatch.json.pending")
        let missing = fixture.base.appendingPathComponent("Missing")
        try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: missing)
        let restored = try store.restore(home: fixture.home)
        #expect(restored.comparisonInvalidated)
        #expect(restored.history == saved)
        #expect(!restored.needsClearRetry)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: pending.path) == missing.path)
    }

    @Test(arguments: [true, false]) func replacesInvalidGuardOnlyAfterClearingOldConsent(_ linked: Bool) throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.pin(fixture.directory("Root"))
        let store = StorageHistoryStore(support: fixture.support)
        try store.save(StorageHistory(enabled: true, roots: [root]))
        let guardFile = fixture.support.appendingPathComponent("StorageWatch.revoked")
        let elsewhere = fixture.base.appendingPathComponent("AnotherFile")
        let contents = Data([1])
        try contents.write(to: elsewhere)
        if linked {
            try FileManager.default.linkItem(at: elsewhere, to: guardFile)
        } else {
            try contents.write(to: guardFile)
            try #require(chmod(guardFile.path, 0o644) == 0)
        }
        #expect(throws: (any Error).self) { try store.load(home: fixture.home) }
        #expect(throws: (any Error).self) { try store.openGuard() }
        let marker = try store.openGuard(replacingInvalid: true)
        #expect(marker.matches(store))
        #expect(try store.load(home: fixture.home) == StorageHistory())
        #expect(try Data(contentsOf: elsewhere) == contents)
    }

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static let day = Date(timeIntervalSince1970: 1_735_689_600) // Midnight UTC at the start of 2025.

    private func result(_ values: [(StorageSelection, Int64)], incomplete: Bool = false) -> StorageScanResult {
        let rows = values.map { StorageMeasurement(directory: $0.0, bytes: $0.1) }
        return StorageScanResult(rows: rows, incomplete: incomplete)
    }
}

import Darwin
import Foundation
import Observation
import os
import Testing
@testable import Bellhop

@MainActor @Suite struct StorageWatchTests {
    @Test func startsInertAndDoesNotPollUntilThereIsConsentAndAChoice() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let state = Clock()
        let watch = state.watch(fixture)
        let root = try fixture.directory("Root")
        await watch.addRoot(root)
        watch.refresh()
        #expect(!watch.enabled)
        #expect(!FileManager.default.fileExists(atPath: fixture.support.path))
        watch.start()
        watch.start()
        #expect(state.eligibilityChecks == 0)
        watch.setEnabled(true)
        #expect(watch.enabled)
        #expect(watch.roots.isEmpty)
        #expect(state.eligibilityChecks == 0)
        await watch.addRoot(root)
        #expect(watch.roots == [root])
        #expect(state.eligibilityChecks == 1)
        watch.removeRoot(root)
        watch.checkAutomatically()
        #expect(state.eligibilityChecks == 1)
        watch.stop()
        watch.stop()
        await watch.waitForPersistence()
    }

    @Test func coalescesRunsAndHonorsManualAndPersistentDailyAttempts() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let state = Clock()
        let watch = state.watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        #expect(!watch.isScanning)
        watch.refresh()
        watch.refresh()
        #expect(watch.isScanning)
        await watch.waitForScan()
        #expect(watch.report?.checkedAt == state.now)
        #expect(watch.report?.rows.map(\.url) == [root])
        watch.stop()
        let restarted = state.watch(fixture)
        state.eligible = true
        restarted.start()
        await restarted.waitForRestore()
        restarted.checkAutomatically()
        #expect(!restarted.isScanning)
        #expect(restarted.report?.checkedAt == state.now)
        state.now.addTimeInterval(24 * 3600)
        restarted.checkAutomatically()
        #expect(restarted.isScanning)
        await restarted.waitForScan()
        #expect(restarted.report?.rows.first?.change == 0)
        restarted.checkAutomatically()
        #expect(!restarted.isScanning)
        restarted.refresh()
        #expect(restarted.isScanning)
        await restarted.waitForScan()
        #expect(restarted.report?.rows.first?.change == 0)
    }

    @Test func revocationSuppressesLateWritesAndClearsConsentRootsAndReports() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let gate = ScanGate()
        let state = Clock()
        let watch = state.watch(fixture, scan: { await gate.scan($0) })
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        watch.refresh()
        try #require(watch.isScanning)
        await gate.waitForScan()
        watch.setEnabled(false)
        #expect(watch.isClearing)
        let clearFinished = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = watch.isClearing } onChange: {
            clearFinished.withLock { $0 = true }
        }
        watch.setEnabled(true)
        #expect(!watch.enabled)
        #expect(!watch.isScanning)
        #expect(watch.roots.isEmpty)
        #expect(watch.report == nil)
        #expect(await watch.revealURL(for: root) == nil)
        await gate.finish()
        await watch.waitForScan()
        await watch.waitForPersistence()
        #expect(!watch.isClearing)
        #expect(clearFinished.withLock { $0 })
        #expect(!watch.enabled)
        let store = StorageHistoryStore(support: fixture.support)
        #expect(try store.load(home: fixture.home) == StorageHistory())
        watch.setEnabled(true)
        await watch.waitForPersistence()
        #expect(try store.load(home: fixture.home).enabled)
    }

    @Test func wakeChecksAgainWithoutAcceptingThePreSleepCompletion() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let gate = ScanGate()
        let state = Clock()
        let watch = state.watch(fixture, scan: { await gate.scan($0) })
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        watch.refresh()
        try #require(watch.isScanning)
        await gate.waitForScan()
        watch.setSleeping(true)
        #expect(!watch.isScanning)
        watch.refresh()
        watch.checkAutomatically()
        await gate.finish()
        await watch.waitForScan()
        #expect(watch.report == nil)
        state.eligible = true
        watch.setSleeping(false)
        #expect(!watch.isScanning)
        watch.setSleeping(true)
        state.now.addTimeInterval(24 * 3600)
        watch.setSleeping(false)
        #expect(watch.isScanning)
        await gate.waitForScan()
        await gate.finish()
        await watch.waitForScan()
        #expect(watch.report?.checkedAt == state.now)
        #expect(watch.report?.previousCheckedAt == nil)
    }

    @Test func folderChangeInvalidatesAnInFlightResultAndQueuesManualRefresh() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let first = try fixture.directory("First")
        let replacement = try fixture.directory("Second")
        let gate = ScanGate()
        let watch = Clock().watch(fixture, scan: { await gate.scan($0) })
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(first)
        let canceledID = try #require(watch.refresh())
        try #require(watch.isScanning)
        await gate.waitForScan()
        watch.removeRoot(first)
        await watch.addRoot(replacement)
        let queuedID = watch.refresh()
        #expect(queuedID != nil && queuedID != canceledID)
        #expect(watch.refresh() == queuedID)
        #expect(watch.report == nil)
        #expect(!watch.isScanning)
        await gate.finish()
        await gate.waitForScan()
        #expect(watch.isScanning)
        #expect(await watch.revealURL(for: first) == nil)
        await gate.finish()
        await watch.waitForScan()
        #expect(watch.finishedScanID == queuedID && watch.finishedScanID != nil)
        #expect(watch.report?.rows.map(\.url) == [replacement])
        #expect(watch.report?.previousCheckedAt == nil)
    }

    @Test(arguments: [true, false])
    func ignoresAnAdditionAfterNewConsentOrANewerChoice(revoke: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let first = try fixture.directory("First")
        let second = try fixture.directory("Second")
        let gate = PinGate()
        let watch = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            eligible: { false }, polls: false, pin: { await gate.pin($0, home: $1, excluding: $2) }))
        watch.start()
        watch.setEnabled(true)
        await gate.pauseNext()
        let pending = Task { await watch.addRoot(first) }
        await gate.waitForPin()
        #expect(watch.roots.isEmpty)

        if revoke {
            watch.setEnabled(false)
            await watch.waitForPersistence()
            watch.setEnabled(true)
        }
        await watch.addRoot(second)
        await gate.finish()
        #expect(await pending.value == nil)
        #expect(watch.roots == [second])
        #expect(watch.issue == nil)
        await watch.waitForPersistence()
        let saved = try StorageHistoryStore(support: fixture.support).load(home: fixture.home)
        #expect(saved.roots.map(\.url) == [second])
    }

    @Test func onlyRevealsCurrentMembershipWithTheRecordedIdentity() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let child = try fixture.directory("Root/Child")
        let nested = try fixture.directory("Root/Child/Nested")
        let watch = Clock().watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        #expect(await watch.revealURL(for: child) == nil)
        watch.refresh()
        await watch.waitForScan()
        #expect(await watch.revealURL(for: root) == root)
        #expect(await watch.revealURL(for: child) == child)
        #expect(await watch.revealURL(for: nested) == nil)
        try FileManager.default.moveItem(at: child, to: fixture.home.appendingPathComponent("Moved"))
        _ = try fixture.directory("Root/Child")
        #expect(await watch.revealURL(for: child) == nil)
        #expect(watch.report?.rows.map(\.url) == [root])
        watch.stop()
        watch.start()
        await watch.waitForRestore()
        #expect(watch.report?.rows.map(\.url) == [root])
        #expect(watch.issue != nil)
        watch.stop()
        try FileManager.default.moveItem(at: root, to: fixture.home.appendingPathComponent("Replaced"))
        _ = try fixture.directory("Root")
        watch.start()
        await watch.waitForRestore()
        #expect(watch.report == nil)
        #expect(await watch.revealURL(for: root) == nil)
        #expect(watch.issue != nil)
    }

    @Test func failedRefreshClearsTheOldResultAndSaveFailuresAreVisible() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let state = Clock()
        let watch = state.watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        watch.refresh()
        await watch.waitForScan()
        #expect(watch.report != nil)
        try FileManager.default.moveItem(at: root, to: fixture.home.appendingPathComponent("Moved"))
        state.now.addTimeInterval(24 * 3600)
        watch.refresh()
        await watch.waitForScan()
        #expect(watch.report == nil)
        #expect(watch.issue != nil)
        watch.setEnabled(false)
        await watch.waitForPersistence()
        try FileManager.default.removeItem(at: fixture.support)
        try Data().write(to: fixture.support)
        watch.setEnabled(true)
        await watch.waitForPersistence()
        #expect(!watch.enabled)
        #expect(watch.issue != nil)
    }

    @Test func retainsOnlyEightExplicitFolderChoices() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let watch = Clock().watch(fixture)
        watch.start()
        watch.setEnabled(true)
        let choices = try (0..<9).map { try fixture.directory("Root\($0)") }
        for choice in choices { await watch.addRoot(choice) }
        #expect(watch.roots == Array(choices.prefix(8)))
        #expect(watch.issue != nil)
        await watch.waitForPersistence()
    }

    @Test func restartingDropsOnlyStaleRowsAndKeepsHealthyGrowth() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let cache = try fixture.directory("Caches")
        let stale = try fixture.directory("Caches/Stale")
        let healthy = try fixture.directory("Healthy")
        let state = Clock()
        let watch = state.watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(cache)
        await watch.addRoot(healthy)
        watch.refresh()
        await watch.waitForScan()
        state.now.addTimeInterval(24 * 3600)
        let extra = try fixture.file("Healthy/data")
        let growth = try fixture.allocated(extra)
        watch.refresh()
        await watch.waitForScan()
        try FileManager.default.removeItem(at: stale)
        watch.stop()
        let restarted = state.watch(fixture)
        restarted.start()
        #expect(restarted.isRestoring)
        await restarted.waitForRestore()
        #expect(!restarted.isRestoring)
        #expect(restarted.report?.rows.map(\.url) == [cache, healthy])
        #expect(restarted.report?.rows.map(\.change) == [0, growth])
        #expect(restarted.report?.previousCheckedAt == StorageHistoryTests.day)
        #expect(restarted.issue?.contains("Check Now") == true)
    }

    @Test(arguments: [false, true])
    func failedScanPersistenceKeepsDatedSizesWithoutPromotingOldGrowth(_ unwritable: Bool) async throws {
        guard !unwritable || geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let additional = try fixture.directory("Additional")
        let state = Clock()
        let watch = state.watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        watch.refresh()
        await watch.waitForScan()
        state.now.addTimeInterval(24 * 3600)
        _ = try fixture.file("Root/data")
        watch.refresh()
        await watch.waitForScan()
        let report = try #require(watch.report)
        #expect(report.rows.first?.change ?? 0 > 0)
        let pending = fixture.support.appendingPathComponent("StorageWatch.json.pending")
        if unwritable {
            try #require(chmod(fixture.support.path, 0o500) == 0)
        } else {
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
        }
        defer { if unwritable { _ = chmod(fixture.support.path, 0o700) } }
        watch.refresh()
        #expect(watch.isScanning)
        #expect(watch.report == report)
        await watch.waitForScan()
        #expect(watch.report?.checkedAt == report.checkedAt)
        #expect(watch.report?.rows.first?.bytes == report.rows.first?.bytes)
        #expect(watch.report?.rows.first?.change == nil)
        #expect(watch.issue != nil)
        if unwritable { #expect(!FileManager.default.fileExists(atPath: pending.path)) }
        await watch.addRoot(additional)
        #expect(watch.roots == [root, additional])
        await watch.waitForPersistence()
        await watch.waitForRestore()
        #expect(watch.roots == [root])
        #expect(watch.report == report.withoutComparison())
        #expect(watch.issue?.contains("Couldn’t save the new folder") == true)
        watch.stop()

        let restarted = state.watch(fixture)
        restarted.start()
        await restarted.waitForRestore()
        #expect(restarted.enabled)
        #expect(restarted.roots == [root])
        #expect(restarted.report == report.withoutComparison())

        if unwritable {
            try #require(chmod(fixture.support.path, 0o700) == 0)
        } else {
            try FileManager.default.removeItem(at: pending)
        }
        restarted.refresh()
        await restarted.waitForScan()
        #expect(restarted.report == report)
        state.now = Date(timeIntervalSinceReferenceDate: .infinity)
        restarted.refresh()
        #expect(!restarted.isScanning)
        #expect(restarted.report?.checkedAt == report.checkedAt)
        #expect(restarted.report?.rows.first?.change == nil)
    }

    @Test(arguments: [false, true])
    func missingGuardRecoversWhenRestoredSupportBecomesWritable(checkFirst: Bool) async throws {
        guard geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let additional = try fixture.directory("Additional")
        let store = StorageHistoryStore(support: fixture.support)
        let saved = try StorageHistory(enabled: true, roots: [fixture.pin(root)])
        try store.save(saved)
        let marker = fixture.support.appendingPathComponent("StorageWatch.revoked")
        try #require(chmod(fixture.support.path, 0o500) == 0)
        defer { _ = chmod(fixture.support.path, 0o700) }
        let clock = Clock()
        let watch = clock.watch(fixture)
        watch.start()
        await watch.waitForPersistence()
        await watch.waitForRestore()
        try #require(watch.enabled && watch.roots == [root])
        try #require(!FileManager.default.fileExists(atPath: marker.path))

        watch.refresh()
        await watch.waitForScan()
        #expect(watch.report == nil)
        #expect(watch.issue?.contains("Couldn’t save") == true)
        #expect(try store.load(home: fixture.home) == saved)

        await watch.addRoot(additional)
        await watch.waitForPersistence()
        await watch.waitForRestore()
        #expect(watch.enabled && watch.roots == [root])
        #expect(!watch.needsClearRetry)
        #expect(watch.issue?.contains("Couldn’t save the new folder") == true)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try store.load(home: fixture.home) == saved)
        try #require(chmod(fixture.support.path, 0o700) == 0)

        if checkFirst {
            watch.refresh()
            await watch.waitForScan()
            #expect(watch.issue == nil)
            #expect(watch.report?.rows.map(\.url) == [root])
            #expect(try store.load(home: fixture.home).samples.last?.checkedAt == clock.now)
        }

        await watch.addRoot(additional)
        await watch.waitForPersistence()
        #expect(watch.issue == nil)
        #expect(watch.enabled && watch.roots == [root, additional])
        let durable = try store.load(home: fixture.home)
        #expect(durable.enabled && durable.roots.map(\.url) == [root, additional])
    }

    @Test func missingGuardCannotRecoverInAReplacementSupportDirectory() async throws {
        guard geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let store = StorageHistoryStore(support: fixture.support)
        let saved = try StorageHistory(enabled: true, roots: [fixture.pin(root)])
        try store.save(saved)
        let moved = fixture.base.appendingPathComponent("MovedSupport")
        try #require(chmod(fixture.support.path, 0o500) == 0)
        defer {
            _ = chmod(moved.path, 0o700)
            _ = chmod(fixture.support.path, 0o700)
        }
        let watch = Clock().watch(fixture)
        watch.start()
        await watch.waitForPersistence()
        await watch.waitForRestore()
        try #require(watch.enabled)
        try FileManager.default.moveItem(at: fixture.support, to: moved)
        try #require(chmod(moved.path, 0o700) == 0)
        try store.save(saved)

        watch.refresh()
        await watch.waitForScan()
        #expect(watch.report == nil)
        #expect(watch.issue?.contains("Couldn’t save") == true)
        for directory in [fixture.support, moved] {
            let marker = directory.appendingPathComponent("StorageWatch.revoked")
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            #expect(try StorageHistoryStore(support: directory).load(home: fixture.home) == saved)
        }
    }

    @Test(arguments: [false, true])
    func recoveredGuardRetriesDirectorySyncBeforeUse(revoking: Bool) throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let store = StorageHistoryStore(support: fixture.support)
        try store.save(StorageHistory(enabled: true))
        let restored = try store.restore(home: fixture.home, retainingGuard: true)
        let retained = try #require(restored.marker)
        let syncAvailable = OSAllocatedUnfairLock(initialState: false)
        let recovered = retained.openingMissingGuard(in: store) { directory in
            syncAvailable.withLock { $0 } && fsync(directory) == 0
        }
        try #require(recovered.matches(store, requiringPermit: true))
        if revoking {
            #expect(!recovered.revoke())
        } else {
            #expect(!recovered.syncDirectoryIfNeeded())
        }

        syncAvailable.withLock { $0 = true }
        let retried = recovered.openingMissingGuard(in: store)
        if revoking {
            #expect(retried.revoke())
            #expect(try store.load(home: fixture.home) == StorageHistory())
        } else {
            #expect(retried.syncDirectoryIfNeeded())
        }
        #expect(recovered.matches(store, requiringPermit: !revoking))
    }

    @Test(arguments: [false, true])
    func ordinarySaveCannotUseARevokedGuard(preopened: Bool) async throws {
        guard preopened || geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let store = StorageHistoryStore(support: fixture.support)
        try store.save(StorageHistory(enabled: true, roots: [fixture.pin(root)]))
        let marker = fixture.support.appendingPathComponent("StorageWatch.revoked")
        if preopened {
            _ = try store.openGuard()
        } else {
            try #require(chmod(fixture.support.path, 0o500) == 0)
        }
        defer { _ = chmod(fixture.support.path, 0o700) }
        let watch = Clock().watch(fixture)
        watch.start()
        await watch.waitForPersistence()
        await watch.waitForRestore()
        try #require(watch.enabled)
        try #require(chmod(fixture.support.path, 0o700) == 0)
        try #require(try store.openGuard().revoke())
        let history = fixture.support.appendingPathComponent("StorageWatch.json")
        let before = try Data(contentsOf: history)

        watch.refresh()
        await watch.waitForScan()
        #expect(watch.report == nil)
        #expect(watch.issue?.contains("Couldn’t save") == true)
        #expect(try Data(contentsOf: history) == before)
        #expect(try Data(contentsOf: marker) == Data([1]))
        #expect(try store.load(home: fixture.home) == StorageHistory())
    }

    @Test(arguments: [false, true]) func failedFinalSaveRevealsOnlyTheDisplayedChildIdentity(_ replacing: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let child = root.appendingPathComponent("Child", isDirectory: true)
        let previousChild = fixture.home.appendingPathComponent("PreviousChild", isDirectory: true)
        if replacing { _ = try fixture.directory("Root/Child") }
        let pending = fixture.support.appendingPathComponent("StorageWatch.json.pending")
        let obstructSave = OSAllocatedUnfairLock(initialState: false)
        let state = Clock()
        let watch = state.watch(fixture, scan: { roots in
            let result = StorageScanner().scan(roots)
            if obstructSave.withLock({ $0 }) {
                do {
                    try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
                } catch {
                    Issue.record("Couldn’t obstruct the final scan save: \(error)")
                }
            }
            return result
        })
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        watch.refresh()
        await watch.waitForScan()
        let store = StorageHistoryStore(support: fixture.support)
        let baseline = try #require(try store.load(home: fixture.home).samples.last)
        if replacing { try FileManager.default.moveItem(at: child, to: previousChild) }
        _ = try fixture.directory("Root/Child")
        let file = try fixture.file("Root/Child/data")
        let size = try fixture.allocated(file)
        state.now.addTimeInterval(24 * 3600)
        obstructSave.withLock { $0 = true }
        watch.refresh()
        await watch.waitForScan()

        let report = try #require(watch.report)
        #expect(report.checkedAt == state.now)
        #expect(report.rows.first { $0.url == child }?.bytes == size)
        #expect(report.previousCheckedAt == nil)
        #expect(watch.issue?.contains("Couldn’t save") == true)
        let persisted = try store.load(home: fixture.home)
        #expect(persisted.samples == [baseline])
        #expect(persisted.lastAttempt == state.now)
        watch.setSleeping(true)
        watch.setSleeping(false)
        #expect(await watch.revealURL(for: child) == child)

        try FileManager.default.moveItem(at: child, to: fixture.home.appendingPathComponent("MeasuredChild"))
        if replacing {
            try FileManager.default.moveItem(at: previousChild, to: child)
        } else {
            _ = try fixture.directory("Root/Child")
        }
        #expect(await watch.revealURL(for: child) == nil)
        #expect(watch.report?.rows.map(\.url) == [root])

        try FileManager.default.removeItem(at: pending)
        obstructSave.withLock { $0 = false }
        watch.refresh()
        await watch.waitForScan()
        #expect(watch.report?.rows.first { $0.url == root }?.change == 0)
        #expect(watch.report?.previousCheckedAt == baseline.checkedAt)
        #expect(await watch.revealURL(for: child) == child)
    }

    @Test(arguments: [true, false]) func preopenedGuardStopsRestartsAfterAnUnwritableClearOrNarrowing(_ optOut: Bool) async throws {
        guard geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let state = Clock()
        let watch = state.watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        await watch.waitForPersistence()
        let store = StorageHistoryStore(support: fixture.support)
        #expect(try store.load(home: fixture.home).enabled)
        try #require(chmod(fixture.support.path, 0o500) == 0)
        defer { _ = chmod(fixture.support.path, 0o700) }
        if optOut { watch.setEnabled(false) } else { watch.removeRoot(root) }
        #expect(watch.roots.isEmpty)
        await watch.waitForPersistence()
        #expect(!watch.enabled)
        #expect(watch.needsClearRetry)
        #expect(watch.issue?.contains("stay off") == true)
        let restarted = state.watch(fixture)
        restarted.start()
        #expect(!restarted.enabled)
        #expect(restarted.needsClearRetry)
        #expect(FileManager.default.fileExists(atPath: fixture.support.appendingPathComponent("StorageWatch.json").path))
        try #require(chmod(fixture.support.path, 0o700) == 0)
        restarted.setEnabled(false)
        await restarted.waitForPersistence()
        #expect(!restarted.needsClearRetry)
        #expect(!FileManager.default.fileExists(atPath: fixture.support.appendingPathComponent("StorageWatch.json").path))
        try #require(try store.load(home: fixture.home) == StorageHistory())
        restarted.setEnabled(true)
        await restarted.waitForPersistence()
        #expect(try store.load(home: fixture.home).enabled)
    }

    @Test func unavailableSupportAndGuardShowsRestartRiskAndAllowsRetry() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let state = Clock()
        let watch = state.watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        await watch.waitForPersistence()
        let moved = fixture.base.appendingPathComponent("MovedSupport")
        try FileManager.default.moveItem(at: fixture.support, to: moved)
        try FileManager.default.removeItem(at: moved.appendingPathComponent("StorageWatch.revoked"))
        try Data().write(to: fixture.support)
        watch.setEnabled(false)
        await watch.waitForPersistence()
        #expect(!watch.enabled)
        #expect(watch.needsClearRetry)
        #expect(watch.issue?.contains("may resume after relaunch") == true)
        let monitoring = MacUsageMonitoring(storage: watch, resources: HostMonitor().watch(), caches: root,
                                            scheduleQuitTask: Self.schedulePersistenceOnly)
        #expect(await !quitAfterConsent(using: monitoring))
        #expect(watch.needsClearRetry)
        try FileManager.default.removeItem(at: fixture.support)
        try FileManager.default.moveItem(at: moved, to: fixture.support)
        let store = StorageHistoryStore(support: fixture.support)
        #expect(try store.load(home: fixture.home).enabled)
        watch.setEnabled(false)
        await watch.waitForPersistence()
        #expect(!watch.needsClearRetry)
        #expect(try store.load(home: fixture.home) == StorageHistory())
        let restarted = state.watch(fixture)
        restarted.start()
        #expect(!restarted.enabled)
        #expect(!restarted.needsClearRetry)
    }

    enum EnableObstruction: CaseIterable { case file, symlink, pendingDirectory }

    @Test(arguments: EnableObstruction.allCases, [false, true])
    func failedEnableWithoutSavedConsentAllowsQuit(_ obstruction: EnableObstruction, _ afterOptOut: Bool) async throws {
        try await assertUncommittedEnableAllowsQuit(obstruction, afterOptOut: afterOptOut, rapidOptOut: false)
    }

    @Test(arguments: EnableObstruction.allCases, [false, true])
    func rapidOptOutWithoutSavedConsentAllowsQuit(_ obstruction: EnableObstruction, _ afterOptOut: Bool) async throws {
        try await assertUncommittedEnableAllowsQuit(obstruction, afterOptOut: afterOptOut, rapidOptOut: true)
    }

    private func assertUncommittedEnableAllowsQuit(_ obstruction: EnableObstruction, afterOptOut: Bool,
                                                  rapidOptOut: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let storage = Clock().watch(fixture)
        let monitoring = MacUsageMonitoring(storage: storage, resources: HostMonitor().watch(), caches: fixture.home,
                                            scheduleQuitTask: Self.schedulePersistenceOnly)
        let unrelated = StorageHistoryStore(support: fixture.base.appendingPathComponent("Unrelated"))
        if afterOptOut {
            monitoring.start()
            monitoring.setEnabled(true)
            await storage.waitForPersistence()
            monitoring.setEnabled(false)
            try #require(await quitAfterConsent(using: monitoring))
            try FileManager.default.removeItem(at: fixture.support)
        }
        switch obstruction {
        case .file:
            try Data().write(to: fixture.support)
        case .symlink:
            try unrelated.save(StorageHistory(enabled: true))
            try FileManager.default.createSymbolicLink(at: fixture.support, withDestinationURL: unrelated.support)
        case .pendingDirectory:
            try FileManager.default.createDirectory(at: fixture.support.appendingPathComponent("StorageWatch.json.pending"),
                                                    withIntermediateDirectories: true)
        }
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        if rapidOptOut { monitoring.setEnabled(false) }
        await storage.waitForPersistence()

        #expect(!storage.enabled)
        #expect(storage.issue == (rapidOptOut ? nil : "Couldn’t save storage monitoring to this Mac. Try again."))
        #expect(!storage.needsClearRetry)
        let outcome = AppDelegate.storageTerminationReply(monitoring: monitoring, reply: { _ in
            Issue.record("Quit should be immediate after an uncommitted enable")
        }, showBlockedQuit: { _ in
            Issue.record("An uncommitted enable should not produce a quit warning")
        })
        #expect(outcome == .terminateNow)
        if obstruction == .symlink { #expect(try unrelated.load(home: fixture.home).enabled) }
        await storage.waitForPersistence()
    }

    @Test(arguments: [false, true])
    func failedEnableWithInaccessibleHistoryStillBlocksQuit(rapidOptOut: Bool) async throws {
        guard geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let store = StorageHistoryStore(support: fixture.support)
        try store.save(StorageHistory(enabled: true))
        try #require(chmod(fixture.support.path, 0o000) == 0)
        defer { _ = chmod(fixture.support.path, 0o700) }
        let storage = Clock().watch(fixture)
        let monitoring = MacUsageMonitoring(storage: storage, resources: HostMonitor().watch(), caches: fixture.home,
                                            scheduleQuitTask: Self.schedulePersistenceOnly)
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        if rapidOptOut { monitoring.setEnabled(false) }
        await storage.waitForPersistence()
        #expect(!storage.enabled)
        #expect(storage.revocationUnconfirmed)
        #expect(await !quitAfterConsent(using: monitoring))
        try #require(chmod(fixture.support.path, 0o700) == 0)
        #expect(try store.load(home: fixture.home).enabled)
        #expect(await quitAfterConsent(using: monitoring))
        #expect(try store.load(home: fixture.home) == StorageHistory())
    }

    @Test(arguments: [true, false]) func failedOptInOrRemovalCancelsHostMonitoring(_ failOptIn: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let storage = Clock().watch(fixture)
        let host = HostMonitor()
        let monitoring = MacUsageMonitoring(storage: storage, resources: host.watch(), caches: root)
        monitoring.start()
        if failOptIn { try Data().write(to: fixture.support) }
        monitoring.setEnabled(true)
        #expect(host.starts == 1)
        #expect(host.cancellations.withLock { $0 } == 0)

        if !failOptIn {
            await monitoring.add(root)
            await storage.waitForPersistence()
            let guardFile = fixture.support.appendingPathComponent("StorageWatch.revoked")
            try FileManager.default.removeItem(at: guardFile)
            monitoring.remove(monitoring.content.target(root))
            #expect(monitoring.content.enabled)
        }

        await storage.waitForPersistence()
        #expect(!monitoring.content.enabled)
        #expect(monitoring.content.roots.isEmpty)
        #expect(host.cancellations.withLock { $0 } == 1)
        monitoring.setSleeping(true)
        monitoring.setSleeping(false)
        #expect(host.starts == 1)
        if !failOptIn {
            let store = StorageHistoryStore(support: fixture.support)
            #expect(try store.load(home: fixture.home) == StorageHistory())
            #expect(monitoring.content.issue?.contains("Monitoring is off") == true)
        }
    }

    @Test func failedAdditionRestoresSavedFoldersAndSizesWithoutStoppingHostMonitoring() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let additional = try fixture.directory("Additional")
        let state = Clock()
        let storage = state.watch(fixture)
        let host = HostMonitor()
        let monitoring = MacUsageMonitoring(storage: storage, resources: host.watch(), caches: additional)
        monitoring.start()
        monitoring.setEnabled(true)
        await monitoring.add(root)
        monitoring.refresh()
        await storage.waitForScan()
        state.now.addTimeInterval(24 * 3600)
        _ = try fixture.file("Root/data")
        monitoring.refresh()
        await storage.waitForScan()
        let report = try #require(monitoring.content.report)
        #expect(report.rows.first?.change ?? 0 > 0)
        let store = StorageHistoryStore(support: fixture.support)
        let saved = try store.load(home: fixture.home)
        try FileManager.default.createDirectory(at: fixture.support.appendingPathComponent("StorageWatch.json.pending"),
                                                withIntermediateDirectories: false)
        await monitoring.add(additional)
        #expect(monitoring.content.roots == [root, additional])
        await storage.waitForPersistence()
        await storage.waitForRestore()
        #expect(monitoring.content.enabled)
        #expect(monitoring.content.roots == [root])
        #expect(monitoring.content.report == report)
        #expect(monitoring.content.issue?.contains("Couldn’t save the new folder") == true)
        #expect(host.starts == 1)
        #expect(host.cancellations.withLock { $0 } == 0)
        #expect(try store.load(home: fixture.home) == saved)
    }

    @Test func failedAdditionCannotBringBackAQueuedRemoval() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let additional = try fixture.directory("Additional")
        let watch = Clock().watch(fixture)
        watch.start()
        watch.setEnabled(true)
        await watch.addRoot(root)
        await watch.waitForPersistence()
        try FileManager.default.createDirectory(at: fixture.support.appendingPathComponent("StorageWatch.json.pending"),
                                                withIntermediateDirectories: false)
        await watch.addRoot(additional)
        watch.removeRoot(root)
        await watch.waitForPersistence()
        #expect(!watch.enabled)
        #expect(watch.roots.isEmpty)
        let store = StorageHistoryStore(support: fixture.support)
        #expect(try store.load(home: fixture.home) == StorageHistory())
    }

    @Test(arguments: [true, false]) func normalQuitWaitsForConsentChangesBeforeAllowingRelaunch(_ optOut: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let clock = Clock()
        let storage = clock.watch(fixture)
        let host = HostMonitor()
        let monitoring = MacUsageMonitoring(storage: storage, resources: host.watch(), caches: root,
                                            scheduleQuitTask: Self.schedulePersistenceOnly)
        monitoring.start()
        monitoring.setEnabled(true)
        await monitoring.add(root)
        await storage.waitForPersistence()
        let store = StorageHistoryStore(support: fixture.support)
        try #require(try store.load(home: fixture.home).enabled)

        if optOut { monitoring.setEnabled(false) } else { monitoring.remove(monitoring.content.target(root)) }
        #expect(host.cancellations.withLock { $0 } == (optOut ? 1 : 0))
        #expect(try store.load(home: fixture.home).roots.count == 1)
        #expect(await quitAfterConsent(using: monitoring))
        monitoring.stop()
        let restarted = clock.watch(fixture)
        restarted.start()
        #expect(restarted.enabled == !optOut)
        #expect(restarted.roots.isEmpty)
        #expect(try store.load(home: fixture.home) == StorageHistory(enabled: !optOut))
    }

    @Test(arguments: [true, false], [true, false])
    func anOldGuardCannotVetoConsentInAReplacementDirectory(_ hasReplacement: Bool, _ restoreWithoutRoots: Bool) async throws {
        guard !hasReplacement || geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let root = try fixture.directory("Root")
        let original = Clock().watch(fixture)
        original.start()
        original.setEnabled(true)
        if !restoreWithoutRoots { await original.addRoot(root) }
        await original.waitForPersistence()
        let storage = restoreWithoutRoots ? Clock().watch(fixture) : original
        if restoreWithoutRoots {
            original.stop()
            storage.start()
            try #require(storage.enabled)
            #expect(storage.roots.isEmpty)
        }
        let monitoring = MacUsageMonitoring(storage: storage, resources: HostMonitor().watch(), caches: root,
                                            scheduleQuitTask: Self.schedulePersistenceOnly)

        let moved = fixture.base.appendingPathComponent("MovedSupport")
        let current = StorageHistoryStore(support: fixture.support)
        let saved = try current.load(home: fixture.home)
        try FileManager.default.moveItem(at: fixture.support, to: moved)
        defer { if hasReplacement { _ = chmod(fixture.support.path, 0o700) } }
        if hasReplacement {
            try current.save(saved)
            _ = try current.openGuard()
            try #require(chmod(fixture.support.path, 0o500) == 0)
        }

        monitoring.setEnabled(false)
        let allowed = await quitAfterConsent(using: monitoring)
        #expect(allowed == !hasReplacement)
        #expect(storage.revocationUnconfirmed == hasReplacement)
        #expect(try current.load(home: fixture.home).enabled == hasReplacement)
        #expect(try StorageHistoryStore(support: moved).load(home: fixture.home) == StorageHistory())
    }

    @Test func aRestoredDirectoryWithoutAGuardCannotBeForgottenWhenItMoves() async throws {
        guard geteuid() != 0 else { return }
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let store = StorageHistoryStore(support: fixture.support)
        try store.save(StorageHistory(enabled: true))
        let original = fixture.base.appendingPathComponent("MovedSupport")
        try #require(chmod(fixture.support.path, 0o500) == 0)
        defer {
            _ = chmod(original.path, 0o700)
            _ = chmod(fixture.support.path, 0o700)
        }
        let storage = Clock().watch(fixture)
        let monitoring = MacUsageMonitoring(storage: storage, resources: HostMonitor().watch(), caches: fixture.home,
                                            scheduleQuitTask: Self.schedulePersistenceOnly)
        monitoring.start()
        defer { monitoring.stop() }
        try #require(storage.enabled)
        try FileManager.default.moveItem(at: fixture.support, to: original)
        monitoring.setEnabled(false)
        #expect(await !quitAfterConsent(using: monitoring))
        #expect(storage.revocationUnconfirmed)
        #expect(try StorageHistoryStore(support: original).load(home: fixture.home).enabled)
        try FileManager.default.moveItem(at: original, to: fixture.support)
        try #require(chmod(fixture.support.path, 0o700) == 0)
        #expect(await quitAfterConsent(using: monitoring))
        #expect(try store.load(home: fixture.home) == StorageHistory())
    }

    // Keep these assertions tied to the persistence result regardless of filesystem latency.
    private static func schedulePersistenceOnly(after delay: Duration?,
                                                operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            guard delay == nil else { return }
            await operation()
        }
    }

    private func quitAfterConsent(using monitoring: MacUsageMonitoring) async -> Bool {
        await withCheckedContinuation { continuation in
            let deferred = monitoring.deferQuitForConsent { continuation.resume(returning: $0) }
            #expect(deferred)
            if !deferred { continuation.resume(returning: false) }
        }
    }

    private final class HostMonitor {
        var starts = 0
        let cancellations = OSAllocatedUnfairLock(initialState: 0)

        @MainActor func watch() -> ResourceWatch {
            ResourceWatch { _ in
                self.starts += 1
                return { [cancellations = self.cancellations] in cancellations.withLock { $0 += 1 } }
            }
        }
    }

    private final class Clock {
        var now = StorageHistoryTests.day
        var eligible = false
        var eligibilityChecks = 0

        @MainActor func watch(_ fixture: StorageTestFolders,
                              scan: @escaping @Sendable ([StorageSelection]) async -> StorageScanResult = {
                                  StorageScanner().scan($0)
                              }) -> StorageWatch {
            let dependencies = StorageWatch.Dependencies(now: { self.now }, calendar: { StorageHistoryTests.calendar },
                                                         eligible: { self.eligibilityChecks += 1; return self.eligible },
                                                         scan: scan, polls: false)
            return StorageWatch(support: fixture.support, home: fixture.home, dependencies: dependencies)
        }
    }

    actor PinGate {
        private var pausesNext = false
        private var pending: CheckedContinuation<Void, Never>?
        private var waiter: CheckedContinuation<Void, Never>?

        func pauseNext() { pausesNext = true }

        func pin(_ url: URL, home: URL, excluding roots: [StorageSelection]) async -> StorageSelection? {
            if pausesNext {
                pausesNext = false
                await withCheckedContinuation { continuation in
                    pending = continuation
                    waiter?.resume()
                    waiter = nil
                }
            }
            return StorageScanner().pin(url, home: home, excluding: roots)
        }

        func waitForPin() async {
            if pending != nil { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func finish() {
            pending?.resume()
            pending = nil
        }
    }

    actor ScanGate {
        private var pending: CheckedContinuation<Void, Never>?
        private var waiter: CheckedContinuation<Void, Never>?

        func scan(_ roots: [StorageSelection]) async -> StorageScanResult {
            await withCheckedContinuation { continuation in
                pending = continuation
                waiter?.resume()
                waiter = nil
            }
            // Like an uninterruptible filesystem call, the fixture returns a result even after cancellation.
            return StorageScanResult(rows: roots.map { StorageMeasurement(directory: $0, bytes: 10) }, incomplete: false)
        }

        func waitForScan() async {
            if pending != nil { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func finish() {
            let scan = pending
            pending = nil
            scan?.resume()
        }
    }
}

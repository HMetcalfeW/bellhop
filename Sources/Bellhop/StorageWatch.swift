import CoreGraphics
import Foundation
import IOKit.ps
import Observation
import os

struct StorageRow: Equatable, Sendable {
    let url: URL
    let bytes: Int64
    let change: Int64?
}

struct StorageReport: Equatable, Sendable {
    let checkedAt: Date
    let rows: [StorageRow]
    let incomplete: Bool
    let previousCheckedAt: Date?

    func withoutComparison() -> StorageReport {
        let sizes = rows.map { StorageRow(url: $0.url, bytes: $0.bytes, change: nil) }
        return StorageReport(checkedAt: checkedAt, rows: sizes, incomplete: incomplete, previousCheckedAt: nil)
    }

    func retainingRows(incomplete missingRoot: Bool, matching isCurrent: (StorageRow) -> Bool) -> StorageReport? {
        let current = rows.filter(isCurrent)
        guard !current.isEmpty else { return nil }
        return StorageReport(checkedAt: checkedAt, rows: current, incomplete: incomplete || missingRoot,
                             previousCheckedAt: current.contains { $0.change != nil } ? previousCheckedAt : nil)
    }
}

@MainActor @Observable
final class StorageWatch {
    struct Dependencies {
        var now: @MainActor () -> Date = { Date() }
        var calendar: @MainActor () -> Calendar = { .autoupdatingCurrent }
        var eligible: @MainActor () -> Bool = { StorageWatch.eligibleForAutomaticCheck() }
        var scan: @Sendable ([StorageSelection]) async -> StorageScanResult = { StorageScanner().scan($0) }
        var polls = true
        var pin: @Sendable (URL, URL, [StorageSelection]) async -> StorageSelection? = { url, home, roots in
            StorageScanner().pin(url, home: home, excluding: roots)
        }
    }

    var enabled: Bool { history.enabled }
    var roots: [URL] { history.roots.map(\.url) }
    var report: StorageReport? { displayed?.report }
    private(set) var isScanning = false
    private(set) var finishedScanID: UUID?
    private(set) var isRestoring = false
    private(set) var isClearing = false
    private(set) var issue: String?
    private(set) var needsClearRetry = false
    @ObservationIgnored private(set) var revocationUnconfirmed = false
    @ObservationIgnored var choicesChanged: (() -> Void)?

    private static let saveIssue = "Couldn’t save storage monitoring to this Mac. Try again."
    private static let addIssue = "Couldn’t save the new folder. Try again."
    private static let coverageIssue = "Some folders couldn’t be fully checked. Try choosing a narrower folder."
    private static let movedIssue = "A selected folder can’t be checked. Try again when it’s available or choose it again."
    private static let childIssue = "A subfolder changed. Check Now to update its size."
    private static let dateIssue = "Check this Mac’s date and time, then try again."

    private let home: URL
    private let store: StorageHistoryStore
    private let dependencies: Dependencies
    private let writer: Writer
    private var history = StorageHistory() {
        didSet {
            if oldValue.enabled != history.enabled || oldValue.roots != history.roots { choicesChanged?() }
        }
    }
    private var displayed: (id: UUID, report: StorageReport, directories: [StorageSelection])?
    @ObservationIgnored private var comparisonInvalidated = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var savedConsentMayExist = true
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var persistenceTask: Task<Void, Never>?
    @ObservationIgnored private var persistenceRevision = UUID()
    @ObservationIgnored private var scope = UUID()
    @ObservationIgnored private var consent = UUID()
    @ObservationIgnored private var latestAddition = UUID()
    @ObservationIgnored private var pendingRemovals = 0
    @ObservationIgnored private var manualAfterRestore = false
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var activeScan: Task<Void, Never>?
    @ObservationIgnored private var acceptedScan: ScanPermit?
    @ObservationIgnored private var queuedManualScan: ScanPermit?

    convenience init(support: URL, home: URL) {
        self.init(support: support, home: home, dependencies: Dependencies())
    }

    init(support: URL, home: URL, dependencies: Dependencies) {
        self.home = home
        store = StorageHistoryStore(support: support)
        writer = Writer(store: store)
        self.dependencies = dependencies
    }

    func start() {
        guard !started else { return }
        started = true
        if !loaded {
            loaded = true
            do {
                let saved = try store.restore(home: home, retainingGuard: true)
                if let marker = saved.marker {
                    enqueuePersistence { watch in await watch.writer.adoptRestoredGuard(marker) }
                }
                comparisonInvalidated = saved.comparisonInvalidated
                savedConsentMayExist = saved.history.enabled || saved.needsClearRetry
                history = saved.history
                if saved.needsClearRetry { applyClearResult(.guarded) }
            } catch {
                if error is StorageHistoryStore.UnsupportedSupportPath { savedConsentMayExist = false }
                issue = "Couldn’t read saved storage monitoring. Turn it on to start again."
            }
        }
        restoreMeasurements()
    }

    private func restoreMeasurements() {
        guard started, !sleeping, hasChoices else { return }
        let saved = history
        let home = home
        let scope = scope
        isRestoring = true
        let work = Task.detached(priority: .utility) {
            let available = StorageScanner().availableRoots(saved.roots, home: home)
            let unavailable = Set(saved.roots.filter { !available.contains($0) }.map(\.path))
            let staleChildren = saved.samples.last?.rows.filter {
                let path = $0.directory.path
                return !Task.isCancelled && !unavailable.contains(path)
                    && !unavailable.contains(StoragePath.parent(path))
                    && !saved.roots.contains($0.directory)
                    && StoragePath.identity(path) != $0.directory.identity
            }.map { $0.directory.path } ?? []
            return (unavailable, Set(staleChildren))
        }
        restoreTask = Task { [weak self] in
            let (unavailable, staleChildren) = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard let self, !Task.isCancelled, self.scope == scope else { return }
            self.restoreTask = nil
            self.isRestoring = false
            let report = saved.report(now: self.dependencies.now(), calendar: self.dependencies.calendar(),
                                      excluding: unavailable.union(staleChildren))
            self.display(report, sample: saved.samples.last)
            if self.issue == nil {
                if !unavailable.isEmpty {
                    self.issue = Self.movedIssue
                } else if !staleChildren.isEmpty {
                    self.issue = Self.childIssue
                } else if saved.samples.last?.incomplete == true {
                    self.issue = Self.coverageIssue
                }
            }
            if self.manualAfterRestore {
                self.manualAfterRestore = false
                self.refresh()
            }
            self.updatePolling()
        }
    }

    private func cancelRestore() {
        restoreTask?.cancel()
        restoreTask = nil
        isRestoring = false
        manualAfterRestore = false
    }

    func stop() {
        guard started else { return }
        started = false
        scope = UUID()
        cancelRestore()
        stopPolling()
        cancelScan()
        displayed = nil
    }

    func setSleeping(_ sleeping: Bool) {
        guard self.sleeping != sleeping else { return }
        self.sleeping = sleeping
        if sleeping {
            scope = UUID()
            cancelRestore()
            stopPolling()
            cancelScan()
        } else if ready, report == nil, !history.samples.isEmpty {
            restoreMeasurements()
        } else {
            updatePolling()
        }
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled {
            if history.enabled || needsClearRetry { revoke() }
        } else if !history.enabled, !needsClearRetry, !isClearing {
            consent = UUID()
            changeChoices(to: StorageHistory(enabled: true), enabling: true)
        }
    }

    @discardableResult
    func addRoot(_ url: URL) async -> String? {
        guard !Task.isCancelled, enabled else { return nil }
        let request = UUID()
        latestAddition = request
        guard history.roots.count < StorageSelection.maximumCount else {
            let message = "Remove a folder before choosing another."
            issue = message
            return message
        }
        let scope = scope
        let home = home
        let roots = history.roots
        let pin = dependencies.pin
        let work = Task.detached(priority: .utility) { await pin(url, home, roots) }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled, self.scope == scope, latestAddition == request else { return nil }
        guard let root = result else {
            let message = "Choose a readable local folder that doesn’t overlap a watched folder. For Home, choose a subfolder."
            issue = message
            return message
        }
        var next = history
        next.roots.append(root)
        next.samples.removeAll()
        changeChoices(to: next, adding: root)
        return nil
    }

    func removeRoot(_ url: URL) {
        guard enabled, let path = StoragePath.local(url), history.roots.contains(where: { $0.path == path }) else { return }
        var next = history
        next.roots.removeAll { $0.path == path }
        next.samples.removeAll()
        changeChoices(to: next)
    }

    func revealURL(for url: URL, accepting: () -> Bool = { true }) async -> URL? {
        guard !Task.isCancelled, accepting(), enabled, let path = StoragePath.local(url),
              let root = history.roots.first(where: { StoragePath.contains($0.path, path) }) else { return nil }
        let selected: StorageSelection?
        if path == root.path {
            selected = root
        } else if report?.rows.contains(where: { $0.url.path == path }) == true {
            selected = displayed?.directories.first { $0.path == path }
        } else {
            selected = nil
        }
        guard let selected else { return nil }
        let scope = scope
        let readingID = displayed?.id
        let home = home
        let otherRoots = history.roots.filter { $0 != root }
        let pin = dependencies.pin
        let work = Task.detached(priority: .utility) {
            let rootIsCurrent = await pin(root.url, home, otherRoots) == root
            let selectedIsCurrent = rootIsCurrent && !Task.isCancelled
                && (path == root.path || StoragePath.identity(path) == selected.identity)
            return (rootIsCurrent, selectedIsCurrent)
        }
        let (rootIsCurrent, selectedIsCurrent) = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled, self.scope == scope, displayed?.id == readingID, accepting() else { return nil }
        guard path == root.path || report?.rows.contains(where: { $0.url.path == path }) == true else { return nil }
        guard selectedIsCurrent else {
            let affected = rootIsCurrent ? path : root.path
            if let remaining = report?.retainingRows(incomplete: !rootIsCurrent, matching: {
                !StoragePath.contains(affected, $0.url.path)
            }) {
                displayed?.report = remaining
            } else {
                displayed = nil
            }
            issue = rootIsCurrent ? Self.childIssue : Self.movedIssue
            return nil
        }
        return selected.url
    }

    @discardableResult
    func refresh() -> UUID? {
        if restoreTask != nil {
            manualAfterRestore = true
            return nil
        }
        guard ready else { return nil }
        if activeScan != nil {
            guard acceptedScan == nil else { return nil }
            let permit = queuedManualScan ?? ScanPermit()
            queuedManualScan = permit
            return permit.id
        }
        beginScan(at: dependencies.now())
        return acceptedScan?.id
    }

    func checkAutomatically() {
        guard ready, activeScan == nil else { return }
        let now = dependencies.now()
        guard StorageHistory.validDate(now), !history.hasAttemptToday(now, calendar: dependencies.calendar()), dependencies.eligible() else { return }
        beginScan(at: now)
    }

    func waitForScan() async {
        await activeScan?.value
    }

    func waitForRestore() async {
        await restoreTask?.value
    }

    func waitForPersistence() async {
        var revision: UUID
        repeat {
            revision = persistenceRevision
            await persistenceTask?.value
        } while revision != persistenceRevision
    }

    func needsConsentWaitOnQuit() -> Bool {
        if revocationUnconfirmed { revoke() }
        return isClearing || pendingRemovals > 0
    }

    private var hasChoices: Bool { enabled && !history.roots.isEmpty }
    private var ready: Bool { started && !sleeping && hasChoices && restoreTask == nil }

    private func updatePolling() {
        guard ready else { stopPolling(); return }
        if dependencies.polls, pollTimer == nil {
            let timer = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                Task { @MainActor in self.checkAutomatically() }
            }
            timer.tolerance = 60
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        }
        checkAutomatically()
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func changeChoices(to next: StorageHistory, enabling: Bool = false, adding: StorageSelection? = nil) {
        scope = UUID()
        cancelRestore()
        cancelScan()
        history = next
        displayed = nil
        issue = nil
        let consent = consent
        let removing = !enabling && adding == nil
        if removing { pendingRemovals += 1 }
        enqueuePersistence { watch in
            defer { if removing { watch.pendingRemovals -= 1 } }
            guard watch.consent == consent else { return }
            do {
                try await watch.writer.save(next, enabling: enabling)
                if enabling { watch.savedConsentMayExist = true }
            } catch {
                let uncommittedEnable = error is Writer.UncommittedEnable
                // A superseded enable may still have committed before the queued clear.
                if enabling, !uncommittedEnable { watch.savedConsentMayExist = true }
                guard watch.consent == consent else { return }
                if enabling, uncommittedEnable, !watch.savedConsentMayExist,
                   await watch.writer.confirmedDisabled(home: watch.home), watch.consent == consent {
                    watch.discardConsent()
                    watch.issue = Self.saveIssue
                } else if let adding,
                   let saved = await watch.writer.savedHistory(home: watch.home), watch.consent == consent,
                   saved.enabled, !saved.roots.contains(adding), saved.roots.allSatisfy(watch.history.roots.contains) {
                    watch.restoreAfterFailedAddition(saved)
                } else if watch.consent == consent {
                    let issue = enabling ? Self.saveIssue :
                        "Couldn’t save the change. Monitoring is off and the watch list was cleared."
                    watch.revoke(saveIssue: issue)
                }
            }
        }
        updatePolling()
    }

    private func restoreAfterFailedAddition(_ saved: StorageHistory) {
        // Discard queued edits derived from the rejected choice before restoring the saved scope.
        consent = UUID()
        scope = UUID()
        cancelRestore()
        cancelScan()
        stopPolling()
        history = saved
        issue = Self.addIssue
        restoreMeasurements()
    }

    private func revoke(saveIssue: String? = nil) {
        guard !isClearing else { return }
        isClearing = true
        discardConsent()
        issue = nil
        enqueuePersistence { watch in
            let result = await watch.writer.clear(home: watch.home, savedConsentMayExist: watch.savedConsentMayExist)
            watch.applyClearResult(result)
            if result == .cleared, let saveIssue { watch.issue = saveIssue }
            watch.isClearing = false
        }
    }

    private func discardConsent() {
        consent = UUID()
        scope = UUID()
        stopPolling()
        cancelRestore()
        cancelScan()
        comparisonInvalidated = false
        history = StorageHistory()
        displayed = nil
    }

    private func applyClearResult(_ result: Writer.ClearResult) {
        savedConsentMayExist = result != .cleared
        needsClearRetry = result != .cleared
        revocationUnconfirmed = result == .unconfirmed
        switch result {
        case .cleared: issue = nil
        case .guarded: issue = "Monitoring will stay off. Saved history couldn’t be cleared. Try clearing it again."
        case .unconfirmed: issue = "Saved monitoring couldn’t be cleared and may resume after relaunch. Try again."
        }
    }

    private func beginScan(at now: Date, permit: ScanPermit = ScanPermit()) {
        finishedScanID = nil
        guard StorageHistory.validDate(now) else {
            discardComparison()
            issue = Self.dateIssue
            return
        }
        issue = nil
        isScanning = true
        acceptedScan = permit
        let scan = dependencies.scan
        let roots = history.roots
        let home = home
        activeScan = Task.detached(priority: .utility) { [weak self] in
            guard await self?.prepareScan(at: now, permit: permit) == true, !Task.isCancelled else {
                await self?.scanEnded(permit)
                return
            }
            let available = StorageScanner().availableRoots(roots, home: home)
            if !Task.isCancelled {
                let result = available.isEmpty ? StorageScanResult(rows: [], incomplete: true) : await scan(available)
                if !Task.isCancelled {
                    let covered = StorageScanResult(rows: result.rows, incomplete: result.incomplete || available != roots)
                    await self?.finishScan(covered, permit: permit)
                }
            }
            await self?.scanEnded(permit)
        }
    }

    private func cancelScan() {
        if acceptedScan != nil { discardComparison() }
        acceptedScan?.cancel()
        acceptedScan = nil
        finishedScanID = nil
        queuedManualScan = nil
        activeScan?.cancel()
        isScanning = false
    }

    private func prepareScan(at now: Date, permit: ScanPermit) async -> Bool {
        var saved = false
        await enqueuePersistence { watch in
            guard watch.accepts(permit) else { return }
            var next = watch.history
            next.lastAttempt = now
            do {
                try await watch.writer.save(next, permit: permit)
                guard watch.accepts(permit) else { return }
                watch.history = next
                saved = true
            } catch {
                guard watch.accepts(permit) else { return }
                watch.discardComparison()
                watch.issue = Self.saveIssue
            }
        }.value
        return saved
    }

    private func finishScan(_ result: StorageScanResult, permit: ScanPermit) async {
        guard accepts(permit) else { return }
        let now = dependencies.now()
        guard StorageHistory.validDate(now), history.lastAttempt.map({ $0 <= now }) != false else {
            discardComparison()
            issue = Self.dateIssue
            return
        }
        let calendar = dependencies.calendar()
        var next = history
        next.record(result, checkedAt: now, calendar: calendar)
        let report = next.report(now: now, calendar: calendar)
        await enqueuePersistence { watch in
            guard watch.accepts(permit) else { return }
            do {
                try await watch.writer.save(next, permit: permit)
                guard watch.accepts(permit) else { return }
                watch.history = next
                watch.comparisonInvalidated = false
                watch.display(report, sample: next.samples.last)
                watch.issue = result.incomplete ? Self.coverageIssue : nil
            } catch {
                guard watch.accepts(permit) else { return }
                watch.comparisonInvalidated = true
                watch.display(report, sample: next.samples.last)
                watch.issue = Self.saveIssue
            }
        }.value
    }

    private func accepts(_ permit: ScanPermit) -> Bool { acceptedScan === permit && ready }

    private func scanEnded(_ permit: ScanPermit) {
        activeScan = nil
        if acceptedScan === permit {
            acceptedScan = nil
            finishedScanID = permit.id
            isScanning = false
            return
        }
        let manual = queuedManualScan
        queuedManualScan = nil
        if let manual, ready {
            beginScan(at: dependencies.now(), permit: manual)
        } else {
            checkAutomatically()
        }
    }

    private func display(_ report: StorageReport?, sample: StorageHistory.Sample?) {
        let report = comparisonInvalidated ? report?.withoutComparison() : report
        displayed = report.map { (UUID(), $0, sample?.rows.map(\.directory) ?? []) }
    }

    private func discardComparison() {
        // A failed save can leave the old comparison on disk for a later restore.
        comparisonInvalidated = true
        if let report { displayed?.report = report.withoutComparison() }
    }

    @discardableResult
    private func enqueuePersistence(_ action: @escaping @MainActor (StorageWatch) async -> Void) -> Task<Void, Never> {
        let prior = persistenceTask
        let task = Task(priority: .utility) { @MainActor [weak self] in
            await prior?.value
            guard let self else { return }
            await action(self)
        }
        persistenceRevision = UUID()
        persistenceTask = task
        return task
    }

    private final class ScanPermit: Sendable {
        let id = UUID()
        private let allowed = OSAllocatedUnfairLock(initialState: true)
        var mayWrite: Bool { allowed.withLock { $0 } }
        func cancel() { allowed.withLock { $0 = false } }
    }

    private actor Writer {
        enum ClearResult { case cleared, guarded, unconfirmed }
        struct UncommittedEnable: Error {}

        private let store: StorageHistoryStore
        private var marker: StorageHistoryStore.RevocationGuard?

        init(store: StorageHistoryStore) { self.store = store }

        func adoptRestoredGuard(_ marker: StorageHistoryStore.RevocationGuard) {
            self.marker = marker.openingMissingGuard(in: store)
        }

        func save(_ history: StorageHistory, enabling: Bool = false, permit: ScanPermit? = nil) throws {
            var mayHaveCommitted = false
            do {
                if enabling, marker?.matches(store) != true {
                    marker = try store.openGuard(replacingInvalid: true)
                } else if !enabling {
                    marker = marker?.openingMissingGuard(in: store)
                }
                guard let marker, marker.syncDirectoryIfNeeded(), marker.matches(store, requiringPermit: !enabling) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try store.save(history) {
                    guard permit?.mayWrite != false else { return false }
                    mayHaveCommitted = true
                    return true
                }
                if enabling { try marker.permit() }
            } catch {
                if enabling, !mayHaveCommitted { throw UncommittedEnable() }
                throw error
            }
        }

        func confirmedDisabled(home: URL) -> Bool {
            do {
                let saved = try store.restore(home: home)
                return !saved.history.enabled && !saved.needsClearRetry
            } catch is StorageHistoryStore.UnsupportedSupportPath {
                return true
            } catch {
                return false
            }
        }

        func savedHistory(home: URL) -> StorageHistory? {
            marker?.savedHistory(home: home, in: store)
        }

        func clear(home: URL, savedConsentMayExist: Bool) -> ClearResult {
            if !savedConsentMayExist, confirmedDisabled(home: home) {
                marker = nil
                return .cleared
            }
            let sameSupport = marker?.sharesSupport(with: store) != false
            let guarded = marker?.revoke() == true
            let clearedCurrent: Bool
            do {
                try store.clear()
                clearedCurrent = true
            } catch {
                // Replacing the old report with a disabled record can succeed even when unlinking fails.
                clearedCurrent = (try? store.save(StorageHistory())) != nil
            }
            if clearedCurrent, sameSupport, marker?.sharesSupport(with: store) != false {
                clearMarker()
                return .cleared
            }
            // A marker in the original directory cannot veto consent in a different directory.
            if guarded, clearedCurrent || marker?.matches(store) == true { return .guarded }
            if sameSupport, let replacement = try? store.openGuard() {
                marker = replacement
                if replacement.revoke() { return .guarded }
            }
            return .unconfirmed
        }

        private func clearMarker() {
            if marker?.matches(store) == true {
                try? marker?.permit()
            } else {
                marker = nil
            }
        }
    }

    private static func eligibleForAutomaticCheck() -> Bool {
        guard let any = CGEventType(rawValue: ~0) else { return false }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        guard idle.isFinite, idle >= 5 * 60,
              let power = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(power)?.takeUnretainedValue() else { return false }
        return (source as String) == kIOPSACPowerValue
    }
}

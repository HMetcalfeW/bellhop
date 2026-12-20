import BellhopSupport
import Foundation
import Observation

/// One active notice stored in `ExternalNoticeStore`, paired with its source, insertion order,
/// and asynchronously resolved `worktree` path.
struct StoredExternalNotice: Equatable, Hashable, Sendable {
    let source: String
    let notice: ExternalNotice
    let receivedOrder: UInt64
    var resolvedWorktree: String?
    var receivedAt: Date? = nil

    var id: String { notice.id }
    var eventID: String { notice.eventID }
    var kind: ExternalNoticeKind { notice.kind }
    var urgency: ExternalNoticeUrgency { notice.urgency }
    var expiresAtUnix: Int64 { notice.expiresAtUnix }
    var behavior: ExternalNoticeBehavior? { notice.behavior }
}

/// Newly committed, alert-eligible external notice that passed rate limits.
struct ExternalAlertEvent: Equatable, Hashable, Sendable {
    let source: String
    let notice: ExternalNotice
    let behavior: ExternalNoticeBehavior
    let generation: UInt64
}

/// Thread-safe, level-triggered external notice state machine publishing a coalesced `@MainActor`
/// snapshot of active notices.
///
/// All mutable tables live behind `lock`, expiry uses a non-decreasing monotonic wall clock,
/// `applySnapshot` validates all capacity constraints atomically before mutating state, and every
/// mutation, UI flush, alert callback, and async `worktree` enrichment is fenced by
/// `listenerGeneration`.
@Observable
final class ExternalNoticeStore: @unchecked Sendable {
    typealias FlushScheduler = (_ delay: TimeInterval, _ fire: @escaping @Sendable () -> Void) -> () -> Void
    typealias MainActorDelivery = (_ work: @escaping @MainActor @Sendable () -> Void) -> Void
    typealias WorktreeResolver = @Sendable (String) -> String

    struct Metrics: Equatable, Sendable {
        let knownSourceCount: Int
        let activeCount: Int
        let dismissedCount: Int
        let alertedCount: Int
        let pendingWorktreeJobs: Int
        let activeWorktreeWorkers: Int
    }

    static let maxSources = ExternalWire.maxSources
    static let maxNoticesPerSnapshot = ExternalWire.maxNoticesPerSnapshot
    static let maxActiveNoticesGlobal = ExternalWire.maxActiveNoticesGlobal
    static let maxDismissedPerSource = ExternalWire.maxDismissedPerSource
    static let maxAlertedPerSource = ExternalWire.maxAlertedPerSource
    static let idleSourceReclaimSeconds: Int64 = 86_400
    static let alertWindowSeconds: Int64 = 60
    static let maxAlertsPerMinuteGlobal = 10
    static let maxAlertsPerMinutePerSource = 6
    static let uiFlushCoalesceInterval: TimeInterval = 0.1
    static let maxWorktreeWorkers = 4
    static let maxWorktreePendingJobs = 24
    static let defaultHousekeepingInterval: TimeInterval = 15

    static func defaultFlushScheduler(
        _ delay: TimeInterval,
        _ fire: @escaping @Sendable () -> Void
    ) -> () -> Void {
        let item = DispatchWorkItem(block: fire)
        if delay <= 0 {
            DispatchQueue.main.async(execute: item)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
        return item.cancel
    }

    static func defaultMainActorDelivery(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                work()
            }
        }
    }

    static func defaultResolveWorktree(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private struct NoticeEventKey: Hashable, Sendable {
        let id: String
        let eventID: String
    }

    private struct WorktreeJobKey: Hashable, Sendable {
        let source: String
        let id: String
    }

    private struct PendingWorktreeJob: Sendable {
        let token: UInt64
        let source: String
        let id: String
        let worktree: String
        let generation: UInt64
    }

    private struct SourceMeta: Sendable {
        var lastActivityUnix: Int64
    }

    private struct FlushRequest {
        let generation: UInt64
        let token: UInt64
    }

    /// Published snapshot of active notices, mutated strictly on `@MainActor`.
    @MainActor private(set) var notices: [StoredExternalNotice] = []

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private let now: @Sendable () -> Int64
    @ObservationIgnored private let scheduleFlush: FlushScheduler
    @ObservationIgnored private let deliverMain: MainActorDelivery
    @ObservationIgnored private let resolveWorktree: WorktreeResolver
    @ObservationIgnored private let worktreeQueue = DispatchQueue(
        label: "bellhop.external.worktree",
        qos: .utility,
        attributes: .concurrent
    )
    @ObservationIgnored private let housekeepingQueue = DispatchQueue(label: "bellhop.external.housekeeping")

    @ObservationIgnored private var listenerGeneration: UInt64 = 0
    @ObservationIgnored private var enabled = false
    @ObservationIgnored private var effectiveNowUnix: Int64?
    @ObservationIgnored private var nextReceivedOrder: UInt64 = 0

    @ObservationIgnored private var knownSources: [String: SourceMeta] = [:]
    @ObservationIgnored private var active: [String: [StoredExternalNotice]] = [:]
    @ObservationIgnored private var dismissed: [String: [NoticeEventKey: Int64]] = [:]
    @ObservationIgnored private var alerted: [String: [NoticeEventKey: Int64]] = [:]

    @ObservationIgnored private var globalAlertTimestamps: [Int64] = []
    @ObservationIgnored private var sourceAlertTimestamps: [String: [Int64]] = [:]

    @ObservationIgnored private var coalescedFlushPending = false
    @ObservationIgnored private var flushToken: UInt64 = 0
    @ObservationIgnored private var cancelCoalescedFlush: (() -> Void)?

    @ObservationIgnored private var nextWorktreeJobToken: UInt64 = 0
    @ObservationIgnored private var activeWorktreeWorkers = 0
    @ObservationIgnored private var inFlightWorktreeJobs: [UInt64: PendingWorktreeJob] = [:]
    @ObservationIgnored private var pendingWorktreeJobs: [WorktreeJobKey: PendingWorktreeJob] = [:]
    @ObservationIgnored private var pendingWorktreeOrder: [WorktreeJobKey] = []

    @ObservationIgnored private var housekeepingTimer: DispatchSourceTimer?
    @ObservationIgnored private var _onAlert: (@Sendable (ExternalAlertEvent) -> Void)?
    @ObservationIgnored private var _onSnapshotSync: (@Sendable @MainActor () -> Void)?

    init(
        now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        scheduleFlush: @escaping FlushScheduler = ExternalNoticeStore.defaultFlushScheduler,
        deliverMain: @escaping MainActorDelivery = ExternalNoticeStore.defaultMainActorDelivery,
        resolveWorktree: @escaping WorktreeResolver = { ExternalNoticeStore.defaultResolveWorktree($0) }
    ) {
        self.now = now
        self.scheduleFlush = scheduleFlush
        self.deliverMain = deliverMain
        self.resolveWorktree = resolveWorktree
    }

    deinit {
        let (timer, cancelFlush): (DispatchSourceTimer?, (() -> Void)?) = lock.withLock {
            let t = housekeepingTimer
            housekeepingTimer = nil
            let c = cancelCoalescedFlush
            cancelCoalescedFlush = nil
            coalescedFlushPending = false
            return (t, c)
        }
        timer?.cancel()
        cancelFlush?()
    }

    /// Alert callback invoked via `deliverMain` (fenced by `listenerGeneration`) for each newly
    /// alerted notice admitted by the alert rate limiter.
    var onAlert: (@Sendable (ExternalAlertEvent) -> Void)? {
        get { lock.withLock { _onAlert } }
        set { lock.withLock { _onAlert = newValue } }
    }

    /// Callback invoked on `@MainActor` whenever an active generation syncs its published snapshot.
    var onSnapshotSync: (@Sendable @MainActor () -> Void)? {
        get { lock.withLock { _onSnapshotSync } }
        set { lock.withLock { _onSnapshotSync = newValue } }
    }

    var currentListenerGeneration: UInt64 {
        lock.withLock { listenerGeneration }
    }

    var isEnabled: Bool {
        lock.withLock { enabled }
    }

    /// Monotonic non-decreasing effective Unix clock used for wire decoding and expiry pruning.
    func currentEffectiveNowUnix() -> Int64 {
        lock.withLock { advanceClockLocked() }
    }

    /// Returns the monotonic effective Unix clock only when the store is enabled and `generation`
    /// matches `listenerGeneration`; otherwise returns `nil` without advancing the clock.
    func effectiveNowIfActive(generation: UInt64) -> Int64? {
        lock.withLock {
            guard enabled, generation == listenerGeneration else { return nil }
            return advanceClockLocked()
        }
    }

    struct ActiveSnapshot {
        let generation: UInt64
        let notices: [StoredExternalNotice]
    }

    /// The display and its actions use the same expiry rule as the sweeper, even between sweeps.
    func activeSnapshot() -> ActiveSnapshot {
        lock.withLock {
            guard enabled else { return ActiveSnapshot(generation: listenerGeneration, notices: []) }
            let now = advanceClockLocked()
            let notices = orderedActiveLocked().filter { $0.expiresAtUnix > now }
            return ActiveSnapshot(generation: listenerGeneration, notices: notices)
        }
    }

    func activeNoticesSnapshot() -> [StoredExternalNotice] { activeSnapshot().notices }

    var briefCursor: (generation: UInt64, order: UInt64) {
        lock.withLock { (listenerGeneration, nextReceivedOrder) }
    }

    /// Thread-safe metrics snapshot for diagnostics and tests.
    var metrics: Metrics {
        lock.withLock {
            Metrics(
                knownSourceCount: knownSources.count,
                activeCount: active.values.reduce(0) { $0 + $1.count },
                dismissedCount: dismissed.values.reduce(0) { $0 + $1.count },
                alertedCount: alerted.values.reduce(0) { $0 + $1.count },
                pendingWorktreeJobs: pendingWorktreeJobs.count,
                activeWorktreeWorkers: activeWorktreeWorkers
            )
        }
    }

    /// Enables ingestion under a fresh listener generation and schedules an immediate `@MainActor`
    /// snapshot sync fenced by the new generation.
    @discardableResult
    func activate() -> UInt64 {
        let (gen, cancelOldFlush): (UInt64, (() -> Void)?) = lock.withLock {
            listenerGeneration &+= 1
            let nextGen = listenerGeneration
            enabled = true
            _ = advanceClockLocked()
            let cancel = clearPendingFlushLocked()
            return (nextGen, cancel)
        }
        cancelOldFlush?()
        scheduleImmediateMainSync(generation: gen)
        return gen
    }

    /// Disables ingestion under a fresh listener generation, immediately clears all in-memory
    /// tables and pending worktree enrichment jobs, and schedules an immediate `@MainActor` clear.
    @discardableResult
    func deactivate() -> UInt64 {
        let (gen, cancelOldFlush): (UInt64, (() -> Void)?) = lock.withLock {
            listenerGeneration &+= 1
            let nextGen = listenerGeneration
            enabled = false
            knownSources.removeAll()
            active.removeAll()
            dismissed.removeAll()
            alerted.removeAll()
            globalAlertTimestamps.removeAll()
            sourceAlertTimestamps.removeAll()
            pendingWorktreeJobs.removeAll()
            pendingWorktreeOrder.removeAll()
            let cancel = clearPendingFlushLocked()
            return (nextGen, cancel)
        }
        cancelOldFlush?()
        scheduleImmediateMainSync(generation: gen)
        return gen
    }

    /// Starts a background periodic expiry sweep while external signals are active.
    func startHousekeeping(interval: TimeInterval = ExternalNoticeStore.defaultHousekeepingInterval) {
        let clamped = max(1, min(interval.isNaN ? Self.defaultHousekeepingInterval : interval, 3_600))
        let existing: DispatchSourceTimer? = lock.withLock {
            let previous = housekeepingTimer
            let timer = DispatchSource.makeTimerSource(queue: housekeepingQueue)
            timer.schedule(deadline: .now() + clamped, repeating: clamped)
            timer.setEventHandler { [weak self] in
                self?.pruneExpired()
            }
            housekeepingTimer = timer
            timer.resume()
            return previous
        }
        existing?.cancel()
    }

    /// Stops the periodic expiry sweep timer, if running.
    func stopHousekeeping() {
        let timer: DispatchSourceTimer? = lock.withLock {
            let t = housekeepingTimer
            housekeepingTimer = nil
            return t
        }
        timer?.cancel()
    }

    /// Handles a non-allocating `ping` frame. Never reserves a `knownSources` slot.
    func handlePing(source: String, generation: UInt64) -> ExternalWireAck {
        let (ack, flushReq): (ExternalWireAck, FlushRequest?) = lock.withLock {
            guard enabled, generation == listenerGeneration else {
                return (.rejected(.disabled), nil)
            }
            let currentNow = advanceClockLocked()
            let activeChanged = pruneLocked(now: currentNow)
            let flush = activeChanged ? reserveCoalescedFlushLocked(generation: generation) : nil
            if knownSources[source] == nil && knownSources.count >= Self.maxSources {
                return (.rejected(.sourceLimit), flush)
            }
            return (.pingOK, flush)
        }
        if let flushReq {
            armCoalescedFlush(flushReq)
        }
        return ack
    }

    /// Applies one level-triggered `snapshot` for `source` with 100% atomic pre-commit capacity
    /// validation before mutating any table.
    func applySnapshot(source: String, notices incoming: [ExternalNotice], generation: UInt64) -> ExternalWireAck {
        let result: (ack: ExternalWireAck, flush: FlushRequest?, alerts: [ExternalAlertEvent], jobs: [PendingWorktreeJob]) =
            lock.withLock {
                guard enabled, generation == listenerGeneration else {
                    return (.rejected(.disabled), nil, [], [])
                }

                let currentNow = advanceClockLocked()
                let prunedActive = pruneLocked(now: currentNow)

                guard incoming.count <= Self.maxNoticesPerSnapshot else {
                    let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                    return (.rejected(.invalidSchema), flush, [], [])
                }

                var seenIDs = Set<String>()
                seenIDs.reserveCapacity(incoming.count)
                for notice in incoming {
                    guard seenIDs.insert(notice.id).inserted else {
                        let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                        return (.rejected(.invalidSchema), flush, [], [])
                    }
                    guard notice.behavior != nil else {
                        let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                        return (.rejected(.invalidPair), flush, [], [])
                    }
                }

                // Filter out expired notices and notices dismissed by the user for this (id, event_id).
                let sourceDismissed = dismissed[source] ?? [:]
                let surviving = incoming.filter { notice in
                    guard notice.expiresAtUnix > currentNow else { return false }
                    let key = NoticeEventKey(id: notice.id, eventID: notice.eventID)
                    return sourceDismissed[key] == nil
                }

                // Empty-snapshot source conservation: do not allocate a knownSources slot for an
                // unknown source whose snapshot has no surviving notices.
                if knownSources[source] == nil && surviving.isEmpty {
                    let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                    return (.snapshotOK(accepted: 0), flush, [], [])
                }

                if knownSources[source] == nil && knownSources.count >= Self.maxSources {
                    let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                    return (.rejected(.sourceLimit), flush, [], [])
                }

                // Atomic pre-commit check #1: global active cap and wire-kind-only eviction.
                let otherActiveCount = active.reduce(0) { sum, entry in
                    entry.key == source ? sum : sum + entry.value.count
                }
                var plannedEvictions: [(source: String, id: String)] = []
                let projectedGlobal = otherActiveCount + surviving.count
                if projectedGlobal > Self.maxActiveNoticesGlobal {
                    let needToEvict = projectedGlobal - Self.maxActiveNoticesGlobal
                    var evictable: [StoredExternalNotice] = []
                    for (otherSource, list) in active where otherSource != source {
                        for item in list where item.notice.isNonActionableForEviction {
                            evictable.append(item)
                        }
                    }
                    guard evictable.count >= needToEvict else {
                        let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                        return (.rejected(.storeFull), flush, [], [])
                    }
                    evictable.sort { lhs, rhs in
                        if lhs.receivedOrder != rhs.receivedOrder {
                            return lhs.receivedOrder < rhs.receivedOrder
                        }
                        if lhs.source != rhs.source { return lhs.source < rhs.source }
                        return lhs.notice.id < rhs.notice.id
                    }
                    plannedEvictions = evictable.prefix(needToEvict).map { ($0.source, $0.notice.id) }
                }

                // Atomic pre-commit check #2: per-source alerted history cap.
                let existingAlerted = alerted[source] ?? [:]
                var newAlerts: [(key: NoticeEventKey, notice: ExternalNotice, behavior: ExternalNoticeBehavior)] = []
                for notice in surviving {
                    guard !notice.reconcile,
                          let behavior = notice.behavior,
                          behavior.alertEligible else { continue }
                    let key = NoticeEventKey(id: notice.id, eventID: notice.eventID)
                    if existingAlerted[key] == nil {
                        newAlerts.append((key, notice, behavior))
                    }
                }
                guard existingAlerted.count + newAlerts.count <= Self.maxAlertedPerSource else {
                    let flush = prunedActive ? reserveCoalescedFlushLocked(generation: generation) : nil
                    return (.rejected(.eventHistoryFull), flush, [], [])
                }

                // Commit phase (infallible after pre-commit checks above).
                if !plannedEvictions.isEmpty {
                    var evictedBySource: [String: Set<String>] = [:]
                    for (evictedSource, evictedID) in plannedEvictions {
                        evictedBySource[evictedSource, default: []].insert(evictedID)
                        removePendingWorktreeJobLocked(source: evictedSource, id: evictedID)
                    }
                    for (evictedSource, ids) in evictedBySource {
                        if var list = active[evictedSource] {
                            list.removeAll { ids.contains($0.notice.id) }
                            if list.isEmpty {
                                active.removeValue(forKey: evictedSource)
                            } else {
                                active[evictedSource] = list
                            }
                        }
                    }
                }

                knownSources[source] = SourceMeta(lastActivityUnix: currentNow)

                let previousList = active[source] ?? []
                let existingByID = Dictionary(uniqueKeysWithValues: previousList.map { ($0.notice.id, $0) })
                let survivingIDs = Set(surviving.map(\.id))

                for oldItem in previousList where !survivingIDs.contains(oldItem.notice.id) {
                    removePendingWorktreeJobLocked(source: source, id: oldItem.notice.id)
                }

                var committedList: [StoredExternalNotice] = []
                committedList.reserveCapacity(surviving.count)
                for notice in surviving {
                    let existing = existingByID[notice.id]
                    let preservedResolved: String?
                    if let existing, !notice.worktree.isEmpty, existing.notice.worktree == notice.worktree {
                        preservedResolved = existing.resolvedWorktree
                    } else {
                        preservedResolved = nil
                    }
                    let order: UInt64
                    let receivedAt: Date?
                    if let existing, existing.notice.eventID == notice.eventID {
                        order = existing.receivedOrder
                        receivedAt = existing.receivedAt
                    } else {
                        nextReceivedOrder &+= 1
                        order = nextReceivedOrder
                        receivedAt = Date(timeIntervalSince1970: TimeInterval(currentNow))
                    }
                    let stored = StoredExternalNotice(
                        source: source,
                        notice: notice,
                        receivedOrder: order,
                        resolvedWorktree: preservedResolved,
                        receivedAt: receivedAt
                    )
                    committedList.append(stored)

                    if notice.worktree.isEmpty || preservedResolved != nil {
                        removePendingWorktreeJobLocked(source: source, id: notice.id)
                    } else {
                        enqueueWorktreeJobLocked(
                            source: source,
                            id: notice.id,
                            worktree: notice.worktree,
                            generation: generation
                        )
                    }
                }

                if committedList.isEmpty {
                    active.removeValue(forKey: source)
                } else {
                    active[source] = committedList
                }

                var updatedAlerted = existingAlerted
                var alertedChanged = false
                for entry in newAlerts {
                    updatedAlerted[entry.key] = entry.notice.expiresAtUnix
                    alertedChanged = true
                }
                for notice in surviving {
                    let key = NoticeEventKey(id: notice.id, eventID: notice.eventID)
                    if let existingExpiry = updatedAlerted[key], existingExpiry < notice.expiresAtUnix {
                        updatedAlerted[key] = notice.expiresAtUnix
                        alertedChanged = true
                    }
                }
                if alertedChanged {
                    alerted[source] = updatedAlerted
                }

                let alertsToDispatch = admitAlertsLocked(
                    source: source,
                    candidates: newAlerts,
                    now: currentNow,
                    generation: generation
                )
                let jobsToLaunch = dequeueWorktreeJobsLocked()

                let stateChanged = prunedActive || !plannedEvictions.isEmpty || committedList != previousList
                let flush = stateChanged ? reserveCoalescedFlushLocked(generation: generation) : nil
                return (.snapshotOK(accepted: committedList.count), flush, alertsToDispatch, jobsToLaunch)
            }

        launchWorktreeJobs(result.jobs)
        if let flush = result.flush {
            armCoalescedFlush(flush)
        }
        dispatchAlerts(result.alerts)
        return result.ack
    }

    /// Removes one active notice on explicit user dismissal and records `(id, event_id)` in
    /// `dismissed[source]` so subsequent snapshots do not re-show it while unexpired. Produces zero
    /// alerts.
    @discardableResult
    func dismiss(source: String, id: String, generation: UInt64? = nil, receivedOrder: UInt64? = nil) -> Bool {
        let (removedNotice, syncGeneration, cancelOldFlush): (Bool, UInt64?, (() -> Void)?) = lock.withLock {
            guard enabled else { return (false, nil, nil) }
            if let generation, generation != listenerGeneration { return (false, nil, nil) }
            let activeGen = listenerGeneration
            let currentNow = advanceClockLocked()
            let prunedActive = pruneLocked(now: currentNow)

            var removed: StoredExternalNotice?
            if var list = active[source], let idx = list.firstIndex(where: {
                $0.id == id && (receivedOrder == nil || $0.receivedOrder == receivedOrder)
            }) {
                removed = list.remove(at: idx)
                if list.isEmpty {
                    active.removeValue(forKey: source)
                } else {
                    active[source] = list
                }
            }

            if let removed {
                if knownSources[source] != nil {
                    knownSources[source] = SourceMeta(lastActivityUnix: currentNow)
                }
                recordDismissalLocked(
                    source: source,
                    key: NoticeEventKey(id: removed.notice.id, eventID: removed.notice.eventID),
                    expiresAtUnix: removed.notice.expiresAtUnix
                )
                removePendingWorktreeJobLocked(source: source, id: id)
                return (true, activeGen, clearPendingFlushLocked())
            }
            return prunedActive ? (false, activeGen, clearPendingFlushLocked()) : (false, nil, nil)
        }

        cancelOldFlush?()
        if let syncGeneration {
            scheduleImmediateMainSync(generation: syncGeneration)
        }
        return removedNotice
    }

    /// Advances the non-decreasing effective clock and prunes expired active, dismissed, and
    /// alerted entries plus idle `>= 24 h` sources.
    func pruneExpired(generation: UInt64? = nil) {
        let flushReq: FlushRequest? = lock.withLock {
            guard enabled else { return nil }
            if let generation, generation != listenerGeneration { return nil }
            let activeGen = listenerGeneration
            let currentNow = advanceClockLocked()
            let activeChanged = pruneLocked(now: currentNow)
            return activeChanged ? reserveCoalescedFlushLocked(generation: activeGen) : nil
        }
        if let flushReq {
            armCoalescedFlush(flushReq)
        }
    }

    /// Applies an off-lock `worktree` symlink resolution result if the generation is still active
    /// and the notice still holds the exact original `worktree` path.
    @discardableResult
    func applyWorktreeResolution(
        source: String,
        id: String,
        originalWorktree: String,
        resolved: String,
        generation: UInt64
    ) -> Bool {
        let (applied, flushReq): (Bool, FlushRequest?) = lock.withLock {
            applyWorktreeResolutionLocked(
                source: source,
                id: id,
                originalWorktree: originalWorktree,
                resolved: resolved,
                generation: generation
            )
        }
        if let flushReq {
            armCoalescedFlush(flushReq)
        }
        return applied
    }

    // MARK: - Lock-protected helpers

    private func advanceClockLocked() -> Int64 {
        let sample = now()
        if let existing = effectiveNowUnix {
            let next = max(existing, sample)
            effectiveNowUnix = next
            return next
        }
        effectiveNowUnix = sample
        return sample
    }

    private func pruneLocked(now currentNow: Int64) -> Bool {
        var activeChanged = false

        var updatedActive: [String: [StoredExternalNotice]] = [:]
        updatedActive.reserveCapacity(active.count)
        for (source, list) in active {
            var kept: [StoredExternalNotice] = []
            kept.reserveCapacity(list.count)
            for item in list {
                if item.notice.expiresAtUnix <= currentNow {
                    activeChanged = true
                    removePendingWorktreeJobLocked(source: source, id: item.notice.id)
                } else {
                    kept.append(item)
                }
            }
            if !kept.isEmpty {
                updatedActive[source] = kept
            }
        }
        active = updatedActive

        var updatedDismissed: [String: [NoticeEventKey: Int64]] = [:]
        for (source, map) in dismissed {
            let kept = map.filter { $0.value > currentNow }
            if !kept.isEmpty {
                updatedDismissed[source] = kept
            }
        }
        dismissed = updatedDismissed

        var updatedAlerted: [String: [NoticeEventKey: Int64]] = [:]
        for (source, map) in alerted {
            let kept = map.filter { $0.value > currentNow }
            if !kept.isEmpty {
                updatedAlerted[source] = kept
            }
        }
        alerted = updatedAlerted

        // Reclaim idle sources with zero active notices for >= 24 hours.
        knownSources = knownSources.filter { source, meta in
            if let list = active[source], !list.isEmpty {
                return true
            }
            let (elapsed, overflow) = currentNow.subtractingReportingOverflow(meta.lastActivityUnix)
            if overflow { return true }
            return elapsed < Self.idleSourceReclaimSeconds
        }

        pruneAlertWindowsLocked(now: currentNow)
        return activeChanged
    }

    private func recordDismissalLocked(source: String, key: NoticeEventKey, expiresAtUnix: Int64) {
        var map = dismissed[source] ?? [:]
        if map[key] == nil && map.count >= Self.maxDismissedPerSource {
            if let oldest = map.min(by: { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value < rhs.value }
                if lhs.key.id != rhs.key.id { return lhs.key.id < rhs.key.id }
                return lhs.key.eventID < rhs.key.eventID
            }) {
                map.removeValue(forKey: oldest.key)
            }
        }
        map[key] = expiresAtUnix
        dismissed[source] = map
    }

    private func pruneAlertWindowsLocked(now currentNow: Int64) {
        globalAlertTimestamps.removeAll { ts in
            let (elapsed, overflow) = currentNow.subtractingReportingOverflow(ts)
            return !overflow && elapsed >= Self.alertWindowSeconds
        }
        var updatedSources: [String: [Int64]] = [:]
        for (source, timestamps) in sourceAlertTimestamps {
            let kept = timestamps.filter { ts in
                let (elapsed, overflow) = currentNow.subtractingReportingOverflow(ts)
                return overflow || elapsed < Self.alertWindowSeconds
            }
            if !kept.isEmpty {
                updatedSources[source] = kept
            }
        }
        sourceAlertTimestamps = updatedSources
    }

    private func admitAlertsLocked(
        source: String,
        candidates: [(key: NoticeEventKey, notice: ExternalNotice, behavior: ExternalNoticeBehavior)],
        now currentNow: Int64,
        generation: UInt64
    ) -> [ExternalAlertEvent] {
        guard !candidates.isEmpty else { return [] }
        pruneAlertWindowsLocked(now: currentNow)
        var emitted: [ExternalAlertEvent] = []
        var sourceWindow = sourceAlertTimestamps[source] ?? []
        for entry in candidates {
            guard globalAlertTimestamps.count < Self.maxAlertsPerMinuteGlobal,
                  sourceWindow.count < Self.maxAlertsPerMinutePerSource else {
                // Exhausting the alert cap suppresses callbacks only; snapshot state is already committed.
                continue
            }
            globalAlertTimestamps.append(currentNow)
            sourceWindow.append(currentNow)
            emitted.append(ExternalAlertEvent(
                source: source,
                notice: entry.notice,
                behavior: entry.behavior,
                generation: generation
            ))
        }
        if !sourceWindow.isEmpty {
            sourceAlertTimestamps[source] = sourceWindow
        }
        return emitted
    }

    private func orderedActiveLocked() -> [StoredExternalNotice] {
        var all: [StoredExternalNotice] = []
        for list in active.values {
            all.append(contentsOf: list)
        }
        all.sort { lhs, rhs in
            if lhs.receivedOrder != rhs.receivedOrder {
                return lhs.receivedOrder < rhs.receivedOrder
            }
            if lhs.source != rhs.source { return lhs.source < rhs.source }
            return lhs.notice.id < rhs.notice.id
        }
        return all
    }

    // MARK: - Coalesced @MainActor flush

    private func clearPendingFlushLocked() -> (() -> Void)? {
        let cancel = cancelCoalescedFlush
        cancelCoalescedFlush = nil
        coalescedFlushPending = false
        flushToken &+= 1
        return cancel
    }

    private func reserveCoalescedFlushLocked(generation: UInt64) -> FlushRequest? {
        guard !coalescedFlushPending else { return nil }
        coalescedFlushPending = true
        flushToken &+= 1
        return FlushRequest(generation: generation, token: flushToken)
    }

    private func armCoalescedFlush(_ request: FlushRequest) {
        let cancel = scheduleFlush(Self.uiFlushCoalesceInterval) { [weak self] in
            self?.fireCoalescedFlush(request)
        }
        let shouldCancelImmediately: Bool = lock.withLock {
            if coalescedFlushPending && flushToken == request.token && listenerGeneration == request.generation {
                cancelCoalescedFlush = cancel
                return false
            }
            return true
        }
        if shouldCancelImmediately {
            cancel()
        }
    }

    private func fireCoalescedFlush(_ request: FlushRequest) {
        let valid: Bool = lock.withLock {
            guard request.generation == listenerGeneration else { return false }
            if flushToken == request.token {
                coalescedFlushPending = false
                cancelCoalescedFlush = nil
            }
            return true
        }
        guard valid else { return }
        scheduleImmediateMainSync(generation: request.generation)
    }

    private func scheduleImmediateMainSync(generation: UInt64) {
        deliverMain { [weak self] in
            self?.applyMainActorSnapshot(generation: generation)
        }
    }

    @MainActor
    private func applyMainActorSnapshot(generation: UInt64) {
        let snapshot: [StoredExternalNotice]? = lock.withLock {
            guard generation == listenerGeneration else { return nil }
            return orderedActiveLocked()
        }
        guard let snapshot else { return }
        if notices != snapshot {
            notices = snapshot
        }
        let syncCallback = lock.withLock { _onSnapshotSync }
        syncCallback?()
    }

    private func dispatchAlerts(_ alerts: [ExternalAlertEvent]) {
        guard !alerts.isEmpty else { return }
        for event in alerts {
            deliverMain { [weak self] in
                guard let self else { return }
                let callback: (@Sendable (ExternalAlertEvent) -> Void)? = self.lock.withLock {
                    guard self.enabled, self.listenerGeneration == event.generation else { return nil }
                    return self._onAlert
                }
                callback?(event)
            }
        }
    }

    // MARK: - Bounded async worktree enrichment

    private func enqueueWorktreeJobLocked(source: String, id: String, worktree: String, generation: UInt64) {
        let key = WorktreeJobKey(source: source, id: id)
        let alreadyInFlight = inFlightWorktreeJobs.values.contains {
            $0.source == source && $0.id == id && $0.worktree == worktree && $0.generation == generation
        }
        if alreadyInFlight {
            removePendingWorktreeJobLocked(source: source, id: id)
            return
        }
        nextWorktreeJobToken &+= 1
        let job = PendingWorktreeJob(
            token: nextWorktreeJobToken,
            source: source,
            id: id,
            worktree: worktree,
            generation: generation
        )
        if pendingWorktreeJobs[key] != nil {
            pendingWorktreeJobs[key] = job
            return
        }
        guard pendingWorktreeJobs.count < Self.maxWorktreePendingJobs else { return }
        pendingWorktreeJobs[key] = job
        pendingWorktreeOrder.append(key)
    }

    private func removePendingWorktreeJobLocked(source: String, id: String) {
        let key = WorktreeJobKey(source: source, id: id)
        if pendingWorktreeJobs.removeValue(forKey: key) != nil {
            pendingWorktreeOrder.removeAll { $0 == key }
        }
    }

    private func dequeueWorktreeJobsLocked() -> [PendingWorktreeJob] {
        guard enabled else { return [] }
        var batch: [PendingWorktreeJob] = []
        while activeWorktreeWorkers < Self.maxWorktreeWorkers && !pendingWorktreeOrder.isEmpty {
            let key = pendingWorktreeOrder.removeFirst()
            guard let job = pendingWorktreeJobs.removeValue(forKey: key) else { continue }
            guard job.generation == listenerGeneration else { continue }
            activeWorktreeWorkers += 1
            inFlightWorktreeJobs[job.token] = job
            batch.append(job)
        }
        return batch
    }

    private func launchWorktreeJobs(_ jobs: [PendingWorktreeJob]) {
        guard !jobs.isEmpty else { return }
        let resolver = resolveWorktree
        for job in jobs {
            worktreeQueue.async { [weak self] in
                let resolved = resolver(job.worktree)
                self?.finishWorktreeWorker(job: job, resolved: resolved)
            }
        }
    }

    private func finishWorktreeWorker(job: PendingWorktreeJob, resolved: String) {
        let (flushReq, nextJobs): (FlushRequest?, [PendingWorktreeJob]) = lock.withLock {
            inFlightWorktreeJobs.removeValue(forKey: job.token)
            activeWorktreeWorkers = max(0, activeWorktreeWorkers - 1)
            let (_, flush) = applyWorktreeResolutionLocked(
                source: job.source,
                id: job.id,
                originalWorktree: job.worktree,
                resolved: resolved,
                generation: job.generation
            )
            let next = dequeueWorktreeJobsLocked()
            return (flush, next)
        }
        launchWorktreeJobs(nextJobs)
        if let flushReq {
            armCoalescedFlush(flushReq)
        }
    }

    private func applyWorktreeResolutionLocked(
        source: String,
        id: String,
        originalWorktree: String,
        resolved: String,
        generation: UInt64
    ) -> (applied: Bool, flush: FlushRequest?) {
        guard enabled, generation == listenerGeneration else { return (false, nil) }
        guard var list = active[source],
              let idx = list.firstIndex(where: { $0.notice.id == id && $0.notice.worktree == originalWorktree }) else {
            return (false, nil)
        }
        let changed = list[idx].resolvedWorktree != resolved
        list[idx].resolvedWorktree = resolved
        active[source] = list
        let flush = changed ? reserveCoalescedFlushLocked(generation: generation) : nil
        return (true, flush)
    }
}

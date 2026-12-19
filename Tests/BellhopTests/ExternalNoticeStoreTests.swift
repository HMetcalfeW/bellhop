import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

private final class AtomicInt64: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int64

    init(_ initial: Int64) { self.stored = initial }

    var value: Int64 {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class AlertRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ExternalAlertEvent] = []

    func record(_ event: ExternalAlertEvent) {
        lock.withLock { stored.append(event) }
    }

    var events: [ExternalAlertEvent] {
        lock.withLock { stored }
    }
}

private final class CapturedFlushes: @unchecked Sendable {
    struct Entry: Sendable {
        let delay: TimeInterval
        let fire: @Sendable () -> Void
        var cancelled = false
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    var scheduler: ExternalNoticeStore.FlushScheduler {
        { [self] delay, fire in
            lock.lock()
            let index = entries.count
            entries.append(Entry(delay: delay, fire: fire))
            lock.unlock()
            return { [self] in
                lock.lock()
                entries[index].cancelled = true
                lock.unlock()
            }
        }
    }

    var count: Int { lock.withLock { entries.count } }

    func isCancelled(at index: Int) -> Bool {
        lock.withLock { entries[index].cancelled }
    }

    func delay(at index: Int) -> TimeInterval {
        lock.withLock { entries[index].delay }
    }

    func fire(at index: Int) {
        let closure: @Sendable () -> Void = lock.withLock { entries[index].fire }
        closure()
    }

    func fireAllPending() {
        let pending: [@Sendable () -> Void] = lock.withLock {
            entries.filter { !$0.cancelled }.map(\.fire)
        }
        for work in pending {
            work()
        }
    }
}

private final class CapturedMainDeliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var works: [@MainActor @Sendable () -> Void] = []

    var deliver: ExternalNoticeStore.MainActorDelivery {
        { [self] work in
            lock.withLock { works.append(work) }
        }
    }

    var count: Int { lock.withLock { works.count } }

    @MainActor
    func drainAll() {
        while true {
            let batch: [@MainActor @Sendable () -> Void] = lock.withLock {
                let copy = works
                works.removeAll()
                return copy
            }
            if batch.isEmpty { break }
            for work in batch {
                work()
            }
        }
    }

    @MainActor
    func run(at index: Int) {
        let work: @MainActor @Sendable () -> Void = lock.withLock { works[index] }
        work()
    }
}

private final class GatedWorktreeResolver: @unchecked Sendable {
    private let cond = NSCondition()
    private var inFlight = 0
    private var peakInFlight = 0
    private var startedPaths: [String] = []
    private var releaseGate = false
    private var resolvedCount = 0

    func resolver() -> ExternalNoticeStore.WorktreeResolver {
        { [self] path in
            cond.lock()
            inFlight += 1
            if inFlight > peakInFlight { peakInFlight = inFlight }
            startedPaths.append(path)
            cond.broadcast()
            while !releaseGate {
                cond.wait()
            }
            inFlight -= 1
            resolvedCount += 1
            cond.broadcast()
            cond.unlock()
            return "/resolved" + path
        }
    }

    var peak: Int { cond.withLock { peakInFlight } }
    var started: [String] { cond.withLock { startedPaths } }
    var completed: Int { cond.withLock { resolvedCount } }

    func waitStarted(atLeast count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while startedPaths.count < count { cond.wait() }
    }

    func waitInFlight(equals count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while inFlight != count { cond.wait() }
    }

    func releaseAll() {
        cond.lock()
        releaseGate = true
        cond.broadcast()
        cond.unlock()
    }

    func waitCompleted(atLeast count: Int) {
        cond.lock()
        defer { cond.unlock() }
        while resolvedCount < count { cond.wait() }
    }
}

private func makeNotice(
    id: String,
    eventID: String = "evt:1",
    kind: ExternalNoticeKind = .readyToMerge,
    urgency: ExternalNoticeUrgency = .attention,
    title: String = "PR update",
    detail: String = "",
    worktree: String = "",
    url: String = "",
    expiresAtUnix: Int64,
    reconcile: Bool = false
) -> ExternalNotice {
    ExternalNotice(
        id: id,
        eventID: eventID,
        kind: kind,
        urgency: urgency,
        title: title,
        detail: detail,
        worktree: worktree,
        url: url,
        expiresAtUnix: expiresAtUnix,
        reconcile: reconcile
    )
}

@Suite struct ExternalNoticeStoreTests {
    private let baseNow: Int64 = 1_766_000_000

    @MainActor
    @Test func omissionRemovesActiveNoticeImmediately() {
        let clock = AtomicInt64(baseNow)
        let flushes = CapturedFlushes()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: flushes.scheduler,
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        let gen = store.activate()
        main.drainAll()

        let n1 = makeNotice(id: "pr:1", eventID: "e1", expiresAtUnix: baseNow + 3_600)
        let n2 = makeNotice(id: "pr:2", eventID: "e2", expiresAtUnix: baseNow + 3_600)
        #expect(store.applySnapshot(source: "doorman", notices: [n1, n2], generation: gen) == .snapshotOK(accepted: 2))
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.map(\.id) == ["pr:1", "pr:2"])

        // Omitting pr:1 removes it immediately while preserving pr:2.
        #expect(store.applySnapshot(source: "doorman", notices: [n2], generation: gen) == .snapshotOK(accepted: 1))
        #expect(store.activeNoticesSnapshot().map(\.id) == ["pr:2"])
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.map(\.id) == ["pr:2"])

        // Empty snapshot removes the remaining card immediately.
        #expect(store.applySnapshot(source: "doorman", notices: [], generation: gen) == .snapshotOK(accepted: 0))
        #expect(store.activeNoticesSnapshot().isEmpty)
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.isEmpty)
    }

    @Test func emptySnapshotOnUnknownSourceAllocatesZeroSourceSlots() {
        let clock = AtomicInt64(baseNow)
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: { _ in },
            resolveWorktree: { $0 }
        )
        let gen = store.activate()

        // Eight distinct unknown sources sending empty snapshots consume zero knownSources slots.
        for idx in 0..<8 {
            let ack = store.applySnapshot(source: "empty_\(idx)", notices: [], generation: gen)
            #expect(ack == .snapshotOK(accepted: 0))
        }
        #expect(store.metrics.knownSourceCount == 0)

        // An unknown source sending only already-expired notices also allocates zero slots.
        let expired = makeNotice(id: "old", eventID: "e1", expiresAtUnix: baseNow)
        #expect(store.applySnapshot(source: "expired_only", notices: [expired], generation: gen) == .snapshotOK(accepted: 0))
        #expect(store.metrics.knownSourceCount == 0)

        // All 8 real source slots remain available.
        for idx in 0..<8 {
            let notice = makeNotice(id: "n_\(idx)", eventID: "e1", expiresAtUnix: baseNow + 3_600)
            #expect(store.applySnapshot(source: "real_\(idx)", notices: [notice], generation: gen) == .snapshotOK(accepted: 1))
        }
        #expect(store.metrics.knownSourceCount == 8)

        // A 9th unknown source with a live notice hits source_limit, while an empty snapshot still succeeds.
        let extra = makeNotice(id: "extra", eventID: "e1", expiresAtUnix: baseNow + 3_600)
        #expect(store.applySnapshot(source: "ninth", notices: [extra], generation: gen) == .rejected(.sourceLimit))
        #expect(store.applySnapshot(source: "ninth", notices: [], generation: gen) == .snapshotOK(accepted: 0))
        #expect(store.metrics.knownSourceCount == 8)
    }

    @Test func pingIsNonAllocatingAndRejectsOnlyWhenEightOtherSourcesFillTable() {
        let clock = AtomicInt64(baseNow)
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: { _ in },
            resolveWorktree: { $0 }
        )

        // Disabled store rejects pings.
        #expect(store.handlePing(source: "probe", generation: 0) == .rejected(.disabled))

        let gen = store.activate()
        for idx in 0..<12 {
            #expect(store.handlePing(source: "probe_\(idx)", generation: gen) == .pingOK)
        }
        #expect(store.metrics.knownSourceCount == 0)

        for idx in 0..<8 {
            let notice = makeNotice(id: "n_\(idx)", eventID: "e1", expiresAtUnix: baseNow + 3_600)
            #expect(store.applySnapshot(source: "src_\(idx)", notices: [notice], generation: gen) == .snapshotOK(accepted: 1))
        }
        #expect(store.metrics.knownSourceCount == 8)

        #expect(store.handlePing(source: "src_0", generation: gen) == .pingOK)
        #expect(store.handlePing(source: "unknown_9", generation: gen) == .rejected(.sourceLimit))
        #expect(store.handlePing(source: "src_0", generation: gen + 1) == .rejected(.disabled))
    }

    @MainActor
    @Test func atomicStoreFullRejectionLeavesAllTablesUnmutated() {
        let clock = AtomicInt64(baseNow)
        let alerts = AlertRecorder()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        store.onAlert = { alerts.record($0) }
        let gen = store.activate()

        let batch1 = (0..<12).map {
            makeNotice(id: "a:\($0)", eventID: "e:\($0)", kind: .readyToMerge, urgency: .attention,
                       expiresAtUnix: baseNow + 3_600, reconcile: true)
        }
        let batch2 = (0..<12).map {
            makeNotice(id: "b:\($0)", eventID: "e:\($0)", kind: .ciFailed, urgency: .error,
                       expiresAtUnix: baseNow + 3_600, reconcile: true)
        }
        #expect(store.applySnapshot(source: "s1", notices: batch1, generation: gen) == .snapshotOK(accepted: 12))
        #expect(store.applySnapshot(source: "s2", notices: batch2, generation: gen) == .snapshotOK(accepted: 12))
        main.drainAll()

        let beforeSnapshot = store.activeNoticesSnapshot()
        let beforeMetrics = store.metrics
        let beforeAlerts = alerts.events.count

        // New third source cannot fit and must not allocate a knownSources slot, mutate active, or fire alerts.
        let overflow = makeNotice(id: "c:0", eventID: "e:0", kind: .conflict, urgency: .error,
                                  expiresAtUnix: baseNow + 3_600, reconcile: false)
        #expect(store.applySnapshot(source: "s3", notices: [overflow], generation: gen) == .rejected(.storeFull))
        main.drainAll()

        #expect(store.activeNoticesSnapshot() == beforeSnapshot)
        #expect(store.metrics == beforeMetrics)
        #expect(alerts.events.count == beforeAlerts)
    }

    @MainActor
    @Test func atomicEventHistoryFullRejectionLeavesActiveAlertedAndOtherSourcesUnmutated() {
        let clock = AtomicInt64(baseNow)
        let alerts = AlertRecorder()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        store.onAlert = { alerts.record($0) }
        let gen = store.activate()

        // Fill alerted["s1"] to exactly 512 unexpired entries.
        var eventSeq = 0
        for batchIndex in 0..<42 {
            let batch = (0..<12).map { i -> ExternalNotice in
                eventSeq += 1
                return makeNotice(id: "n:\(i)", eventID: "e:\(batchIndex):\(eventSeq)",
                                  kind: .readyToMerge, urgency: .attention,
                                  expiresAtUnix: baseNow + 3_600, reconcile: false)
            }
            #expect(store.applySnapshot(source: "s1", notices: batch, generation: gen) == .snapshotOK(accepted: 12))
        }
        let finalEight = (0..<8).map { i -> ExternalNotice in
            eventSeq += 1
            return makeNotice(id: "n:\(i)", eventID: "e:last:\(eventSeq)",
                              kind: .readyToMerge, urgency: .attention,
                              expiresAtUnix: baseNow + 3_600, reconcile: false)
        }
        #expect(store.applySnapshot(source: "s1", notices: finalEight, generation: gen) == .snapshotOK(accepted: 8))
        #expect(store.metrics.alertedCount == ExternalWire.maxAlertedPerSource)

        // Add another source with 12 non-actionable items and a third with 4 actionable items (total 24).
        // If eviction ran before the event_history_full check, s2 would be wrongly mutated.
        let s2Items = (0..<12).map {
            makeNotice(id: "p:\($0)", eventID: "ep:\($0)", kind: .info, urgency: .done, expiresAtUnix: baseNow + 3_600)
        }
        let s3Items = (0..<4).map {
            makeNotice(id: "q:\($0)", eventID: "eq:\($0)", kind: .conflict, urgency: .error,
                       expiresAtUnix: baseNow + 3_600, reconcile: true)
        }
        #expect(store.applySnapshot(source: "s2", notices: s2Items, generation: gen) == .snapshotOK(accepted: 12))
        #expect(store.applySnapshot(source: "s3", notices: s3Items, generation: gen) == .snapshotOK(accepted: 4))
        main.drainAll()

        let beforeSnapshot = store.activeNoticesSnapshot()
        let beforeMetrics = store.metrics
        let beforeAlerts = alerts.events.count

        // Snapshot from s1 with 10 notices (would need 2 evictions from s2 AND adds 1 unseen alert = 513 > 512).
        var rejectedBatch = finalEight
        rejectedBatch.append(makeNotice(id: "n:8", eventID: "e:overflow:513", kind: .readyToMerge, urgency: .attention,
                                        expiresAtUnix: baseNow + 3_600, reconcile: false))
        rejectedBatch.append(makeNotice(id: "n:9", eventID: "e:reconcile", kind: .readyToMerge, urgency: .attention,
                                        expiresAtUnix: baseNow + 3_600, reconcile: true))
        #expect(store.applySnapshot(source: "s1", notices: rejectedBatch, generation: gen) == .rejected(.eventHistoryFull))
        main.drainAll()

        #expect(store.activeNoticesSnapshot() == beforeSnapshot)
        #expect(store.metrics == beforeMetrics)
        #expect(alerts.events.count == beforeAlerts)

        // Reconcile or non-alert-eligible snapshots on s1 still succeed at alerted == 512.
        let silentNotice = makeNotice(id: "n:0", eventID: "e:reconcile-only", kind: .readyToMerge, urgency: .attention,
                                      expiresAtUnix: baseNow + 3_600, reconcile: true)
        #expect(store.applySnapshot(source: "s1", notices: [silentNotice], generation: gen) == .snapshotOK(accepted: 1))
        #expect(store.metrics.alertedCount == ExternalWire.maxAlertedPerSource)
    }

    @Test func wireKindOnlyEvictionNeverEvictsReconcileActionableCardsAndEvictsOldestNonActionableOnly() {
        let clock = AtomicInt64(baseNow)
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: { _ in },
            resolveWorktree: { $0 }
        )
        let gen = store.activate()

        // Twelve reconcile:true actionable cards from doorman cover all 12 actionable wire pairs.
        let doormanPairs: [(ExternalNoticeKind, ExternalNoticeUrgency)] = [
            (.readyToMerge, .attention),
            (.reviewPassed, .done),
            (.changesRequested, .attention),
            (.ciFailed, .error),
            (.conflict, .error),
            (.needsUpdate, .attention),
            (.merged, .done),
            (.mergedDifferentHead, .attention),
            (.incompleteSnapshot, .error),
            (.policyBlocked, .error),
            (.info, .attention),
            (.info, .error),
        ]
        let doormanNotices = doormanPairs.enumerated().map { idx, pair in
            makeNotice(id: "dm:\(idx)", eventID: "e:\(idx)", kind: pair.0, urgency: pair.1,
                       expiresAtUnix: baseNow + 3_600, reconcile: true)
        }
        #expect(store.applySnapshot(source: "doorman", notices: doormanNotices, generation: gen) == .snapshotOK(accepted: 12))

        // Second source holds 9 reconcile:true actionable cards and 3 non-actionable done cards in order.
        var otherNotices: [ExternalNotice] = [
            makeNotice(id: "passive:1", eventID: "e1", kind: .closed, urgency: .done, expiresAtUnix: baseNow + 3_600),
            makeNotice(id: "passive:2", eventID: "e2", kind: .staleHead, urgency: .done, expiresAtUnix: baseNow + 3_600),
            makeNotice(id: "passive:3", eventID: "e3", kind: .info, urgency: .done, expiresAtUnix: baseNow + 3_600),
        ]
        for idx in 0..<9 {
            otherNotices.append(
                makeNotice(id: "act:\(idx)", eventID: "ea:\(idx)", kind: .readyToMerge, urgency: .attention,
                           expiresAtUnix: baseNow + 3_600, reconcile: true)
            )
        }
        #expect(store.applySnapshot(source: "other", notices: otherNotices, generation: gen) == .snapshotOK(accepted: 12))
        #expect(store.metrics.activeCount == 24)

        // Incoming 2 cards from a third source evict the 2 oldest non-actionable cards (passive:1, passive:2).
        let incomingTwo = [
            makeNotice(id: "new:1", eventID: "en:1", kind: .ciFailed, urgency: .error, expiresAtUnix: baseNow + 3_600),
            makeNotice(id: "new:2", eventID: "en:2", kind: .conflict, urgency: .error, expiresAtUnix: baseNow + 3_600),
        ]
        #expect(store.applySnapshot(source: "third", notices: incomingTwo, generation: gen) == .snapshotOK(accepted: 2))

        let remainingIDs = Set(store.activeNoticesSnapshot().map(\.id))
        #expect(remainingIDs.count == 24)
        #expect(!remainingIDs.contains("passive:1"))
        #expect(!remainingIDs.contains("passive:2"))
        #expect(remainingIDs.contains("passive:3"))
        for idx in 0..<12 {
            #expect(remainingIDs.contains("dm:\(idx)"), "reconcile actionable card dm:\(idx) must never be evicted")
        }

        // Requesting 2 more slots when only 1 non-actionable card (passive:3) remains fails atomically without evicting passive:3.
        let needTwoMore = incomingTwo + [
            makeNotice(id: "new:3", eventID: "en:3", kind: .readyToMerge, urgency: .attention, expiresAtUnix: baseNow + 3_600),
            makeNotice(id: "new:4", eventID: "en:4", kind: .readyToMerge, urgency: .attention, expiresAtUnix: baseNow + 3_600),
        ]
        #expect(store.applySnapshot(source: "third", notices: needTwoMore, generation: gen) == .rejected(.storeFull))
        #expect(Set(store.activeNoticesSnapshot().map(\.id)) == remainingIDs)
    }

    @MainActor
    @Test func userDismissalSuppressesSameEventWhileUnexpiredAllowsNewEventOrPostExpiryAndCapsAt256() {
        let clock = AtomicInt64(baseNow)
        let alerts = AlertRecorder()
        let flushes = CapturedFlushes()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: flushes.scheduler,
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        store.onAlert = { alerts.record($0) }
        let gen = store.activate()
        main.drainAll()

        let first = makeNotice(id: "pr:1", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                               expiresAtUnix: baseNow + 100)
        #expect(store.applySnapshot(source: "doorman", notices: [first], generation: gen) == .snapshotOK(accepted: 1))
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.count == 1)
        #expect(alerts.events.count == 1)

        // Dismiss produces zero alerts and removes the card immediately.
        store.dismiss(source: "doorman", id: "pr:1")
        main.drainAll()
        #expect(store.notices.isEmpty)
        #expect(alerts.events.count == 1)

        // Re-sending the same (id, event_id) while unexpired is suppressed with zero alerts.
        #expect(store.applySnapshot(source: "doorman", notices: [first], generation: gen) == .snapshotOK(accepted: 0))
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.isEmpty)
        #expect(alerts.events.count == 1)

        // New event_id for the same id reappears and alerts once.
        let second = makeNotice(id: "pr:1", eventID: "e2", kind: .changesRequested, urgency: .attention,
                                expiresAtUnix: baseNow + 100)
        #expect(store.applySnapshot(source: "doorman", notices: [second], generation: gen) == .snapshotOK(accepted: 1))
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.map(\.eventID) == ["e2"])
        #expect(alerts.events.count == 2)

        // Dismiss e2, advance past expiry so dismissal prunes, then accept a fresh future notice with eventID e2.
        store.dismiss(source: "doorman", id: "pr:1")
        main.drainAll()
        clock.value = baseNow + 100
        let renewed = makeNotice(id: "pr:1", eventID: "e2", kind: .changesRequested, urgency: .attention,
                                 expiresAtUnix: baseNow + 300)
        #expect(store.applySnapshot(source: "doorman", notices: [renewed], generation: gen) == .snapshotOK(accepted: 1))
        flushes.fireAllPending()
        main.drainAll()
        #expect(store.notices.map(\.eventID) == ["e2"])

        // Dismiss table stays capped at 256 unexpired entries, dropping oldest-expiring entries cleanly.
        for i in 0..<260 {
            let item = makeNotice(id: "cap:\(i)", eventID: "ec:\(i)", kind: .info, urgency: .done,
                                  expiresAtUnix: baseNow + 1_000 + Int64(i))
            #expect(store.applySnapshot(source: "cap_src", notices: [item], generation: gen) == .snapshotOK(accepted: 1))
            store.dismiss(source: "cap_src", id: "cap:\(i)")
        }
        #expect(store.metrics.dismissedCount <= ExternalWire.maxDismissedPerSource)
    }

    @MainActor
    @Test func alertingIsAtMostOnceSilentOnReconcileAndDecoupledFromRateCap() {
        let clock = AtomicInt64(baseNow)
        let alerts = AlertRecorder()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        store.onAlert = { alerts.record($0) }
        let gen = store.activate()

        // reconcile:true produces 0 alerts.
        let reconciled = makeNotice(id: "rec:1", eventID: "er:1", kind: .readyToMerge, urgency: .attention,
                                    expiresAtUnix: baseNow + 3_600, reconcile: true)
        #expect(store.applySnapshot(source: "s0", notices: [reconciled], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.isEmpty)

        // Source s1 sends 8 unseen alert-eligible notices: all 8 commit, per-source cap limits alerts to 6/min.
        let s1Batch = (0..<8).map {
            makeNotice(id: "s1:\($0)", eventID: "e:\($0)", kind: .readyToMerge, urgency: .attention,
                       expiresAtUnix: baseNow + 3_600, reconcile: false)
        }
        #expect(store.applySnapshot(source: "s1", notices: s1Batch, generation: gen) == .snapshotOK(accepted: 8))
        main.drainAll()
        #expect(store.activeNoticesSnapshot().filter { $0.source == "s1" }.count == 8)
        #expect(alerts.events.count == 6)

        // Resending the same s1 snapshot fires 0 additional alerts (at-most-once per (id, event_id)).
        #expect(store.applySnapshot(source: "s1", notices: s1Batch, generation: gen) == .snapshotOK(accepted: 8))
        main.drainAll()
        #expect(alerts.events.count == 6)

        // Source s2 sends 6 unseen alert-eligible notices: all 6 commit, global cap (10/min) admits only 4 more.
        let s2Batch = (0..<6).map {
            makeNotice(id: "s2:\($0)", eventID: "e:\($0)", kind: .ciFailed, urgency: .error,
                       expiresAtUnix: baseNow + 3_600, reconcile: false)
        }
        #expect(store.applySnapshot(source: "s2", notices: s2Batch, generation: gen) == .snapshotOK(accepted: 6))
        main.drainAll()
        #expect(store.activeNoticesSnapshot().filter { $0.source == "s2" }.count == 6)
        #expect(alerts.events.count == 10)

        // After 60 seconds, the sliding window opens again for new unseen events.
        clock.value = baseNow + 60
        let fresh = makeNotice(id: "s2:fresh", eventID: "e:fresh", kind: .conflict, urgency: .error,
                               expiresAtUnix: baseNow + 3_600, reconcile: false)
        #expect(store.applySnapshot(source: "s2", notices: [fresh], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 11)
        #expect(alerts.events.last?.notice.id == "s2:fresh")
    }

    @MainActor
    @Test func backwardWallClockRollbackNeverReactivatesOrRealertsExpiredNotice() {
        let clock = AtomicInt64(baseNow)
        let alerts = AlertRecorder()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        store.onAlert = { alerts.record($0) }
        let gen = store.activate()

        let expiring = makeNotice(id: "pr:42", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                                  expiresAtUnix: baseNow + 60, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [expiring], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 1)
        #expect(store.metrics.activeCount == 1)
        #expect(store.metrics.alertedCount == 1)

        // Advance to expiry and prune: both active and alerted entries are removed.
        clock.value = baseNow + 60
        store.pruneExpired(generation: gen)
        #expect(store.metrics.activeCount == 0)
        #expect(store.metrics.alertedCount == 0)

        // Wall clock jumps backward before the original expiry timestamp.
        clock.value = baseNow + 10
        #expect(store.currentEffectiveNowUnix() == baseNow + 60)

        // Replaying the expired notice produces zero activation and zero alerts.
        #expect(store.applySnapshot(source: "doorman", notices: [expiring], generation: gen) == .snapshotOK(accepted: 0))
        main.drainAll()
        #expect(store.metrics.activeCount == 0)
        #expect(alerts.events.count == 1)
    }

    @Test func idleSourceIsReclaimedAfterTwentyFourHoursWithZeroActiveNotices() {
        let clock = AtomicInt64(baseNow)
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: { _ in },
            resolveWorktree: { $0 }
        )
        let gen = store.activate()

        // Register s0 with short-lived notice; s1..s7 stay refreshed so only s0 goes idle for 24h.
        let short = makeNotice(id: "short", eventID: "e1", expiresAtUnix: baseNow + 100)
        #expect(store.applySnapshot(source: "s0", notices: [short], generation: gen) == .snapshotOK(accepted: 1))
        for idx in 1..<8 {
            let notice = makeNotice(id: "keep:\(idx)", eventID: "e1", expiresAtUnix: baseNow + 50_000)
            #expect(store.applySnapshot(source: "s\(idx)", notices: [notice], generation: gen) == .snapshotOK(accepted: 1))
        }
        #expect(store.metrics.knownSourceCount == 8)

        // Refresh s1..s7 halfway so they remain active and non-idle.
        clock.value = baseNow + 43_200
        for idx in 1..<8 {
            let notice = makeNotice(id: "keep:\(idx)", eventID: "e2", expiresAtUnix: baseNow + 100_000)
            #expect(store.applySnapshot(source: "s\(idx)", notices: [notice], generation: gen) == .snapshotOK(accepted: 1))
        }

        // One second short of 24 hours: s0 has 0 active notices but is not yet reclaimed.
        clock.value = baseNow + 86_399
        let newcomer = makeNotice(id: "new:1", eventID: "e1", expiresAtUnix: baseNow + 100_000)
        #expect(store.handlePing(source: "s8", generation: gen) == .rejected(.sourceLimit))
        #expect(store.applySnapshot(source: "s8", notices: [newcomer], generation: gen) == .rejected(.sourceLimit))

        // At exactly 24 hours idle, s0 is reclaimed before source-limit checks.
        clock.value = baseNow + 86_400
        #expect(store.handlePing(source: "s8", generation: gen) == .pingOK)
        #expect(store.applySnapshot(source: "s8", notices: [newcomer], generation: gen) == .snapshotOK(accepted: 1))
        #expect(store.metrics.knownSourceCount == 8)
    }

    @MainActor
    @Test func listenerGenerationFencesSnapshotsFlushesAlertsAndAsyncWorktreeResolution() async throws {
        let clock = AtomicInt64(baseNow)
        let flushes = CapturedFlushes()
        let main = CapturedMainDeliveries()
        let alerts = AlertRecorder()
        let gated = GatedWorktreeResolver()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: flushes.scheduler,
            deliverMain: main.deliver,
            resolveWorktree: gated.resolver()
        )
        store.onAlert = { alerts.record($0) }

        let gen1 = store.activate()
        main.drainAll()

        let n1 = makeNotice(id: "pr:1", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                            worktree: "/work/old", expiresAtUnix: baseNow + 3_600, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [n1], generation: gen1) == .snapshotOK(accepted: 1))
        gated.waitStarted(atLeast: 1)
        #expect(flushes.count == 1)
        #expect(flushes.delay(at: 0) == ExternalNoticeStore.uiFlushCoalesceInterval)

        // Deactivate before gen1's coalesced flush, queued alert, or worktree worker completes.
        let gen2 = store.deactivate()
        #expect(gen2 > gen1)
        #expect(!store.isEnabled)
        #expect(flushes.isCancelled(at: 0))
        #expect(store.metrics.knownSourceCount == 0)
        #expect(store.metrics.activeCount == 0)
        #expect(store.metrics.alertedCount == 0)

        // Firing gen1's captured flush and draining gen1's queued alert must drop both cleanly.
        flushes.fire(at: 0)
        main.drainAll()
        #expect(store.notices.isEmpty)
        #expect(alerts.events.isEmpty)

        // Old generation mutations are rejected.
        #expect(store.applySnapshot(source: "doorman", notices: [n1], generation: gen1) == .rejected(.disabled))
        #expect(store.handlePing(source: "doorman", generation: gen1) == .rejected(.disabled))

        // Activate a new generation with the same (source, id, worktree), then release gen1's worker.
        let gen3 = store.activate()
        #expect(gen3 > gen2)
        let n3 = makeNotice(id: "pr:1", eventID: "e3", kind: .info, urgency: .done,
                            worktree: "/work/new", expiresAtUnix: baseNow + 3_600)
        #expect(store.applySnapshot(source: "doorman", notices: [n3], generation: gen3) == .snapshotOK(accepted: 1))
        #expect(!store.applyWorktreeResolution(source: "doorman", id: "pr:1", originalWorktree: "/work/new",
                                               resolved: "/stale", generation: gen1))

        gated.releaseAll()
        gated.waitCompleted(atLeast: 2)
        try await mainActorWait {
            store.metrics.activeWorktreeWorkers == 0 && store.metrics.pendingWorktreeJobs == 0
        }
        let active = store.activeNoticesSnapshot()
        #expect(active.count == 1)
        #expect(active[0].notice.worktree == "/work/new")
        #expect(active[0].resolvedWorktree == "/resolved/work/new")
    }

    @MainActor
    @Test func worktreeEnrichmentBoundsWorkersAtFourAndCoalescesPendingJobsAtTwentyFour() async throws {
        let clock = AtomicInt64(baseNow)
        let gated = GatedWorktreeResolver()
        let flushes = CapturedFlushes()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: flushes.scheduler,
            deliverMain: main.deliver,
            resolveWorktree: gated.resolver()
        )
        let gen = store.activate()
        main.drainAll()

        // Submit 24 notices with worktrees across two sources: 4 launch on workers, 20 stay pending.
        let s1Notices = (0..<12).map {
            makeNotice(id: "id:\($0)", eventID: "e1", kind: .info, urgency: .done,
                       worktree: "/wt/s1/\($0)", expiresAtUnix: baseNow + 3_600)
        }
        let s2Notices = (0..<12).map {
            makeNotice(id: "id:\($0)", eventID: "e1", kind: .info, urgency: .done,
                       worktree: "/wt/s2/\($0)", expiresAtUnix: baseNow + 3_600)
        }
        #expect(store.applySnapshot(source: "s1", notices: s1Notices, generation: gen) == .snapshotOK(accepted: 12))
        #expect(store.applySnapshot(source: "s2", notices: s2Notices, generation: gen) == .snapshotOK(accepted: 12))

        gated.waitInFlight(equals: 4)
        #expect(gated.peak == 4)
        #expect(store.metrics.activeWorktreeWorkers == 4)
        #expect(store.metrics.pendingWorktreeJobs == 20)

        // Updating the 4 in-flight items with new paths fills the pending queue to its exact 24-job cap.
        let s1V2 = (0..<12).map { idx in
            makeNotice(id: "id:\(idx)", eventID: "e2", kind: .info, urgency: .done,
                       worktree: idx < 4 ? "/wt/s1/v2/\(idx)" : "/wt/s1/\(idx)",
                       expiresAtUnix: baseNow + 3_600)
        }
        #expect(store.applySnapshot(source: "s1", notices: s1V2, generation: gen) == .snapshotOK(accepted: 12))
        #expect(store.metrics.pendingWorktreeJobs == ExternalNoticeStore.maxWorktreePendingJobs)
        #expect(gated.peak == 4)

        // Updating an already-pending (source, id) coalesces in place without growing past 24.
        var s1V3 = s1V2
        s1V3[0] = makeNotice(id: "id:0", eventID: "e3", kind: .info, urgency: .done,
                             worktree: "/wt/s1/coalesced", expiresAtUnix: baseNow + 3_600)
        #expect(store.applySnapshot(source: "s1", notices: s1V3, generation: gen) == .snapshotOK(accepted: 12))
        #expect(store.metrics.pendingWorktreeJobs == ExternalNoticeStore.maxWorktreePendingJobs)

        // Release all workers and wait for full drain.
        gated.releaseAll()
        try await mainActorWait {
            store.metrics.activeWorktreeWorkers == 0 && store.metrics.pendingWorktreeJobs == 0
        }
        #expect(gated.peak <= 4)

        let byKey = Dictionary(uniqueKeysWithValues: store.activeNoticesSnapshot().map { ("\($0.source)|\($0.id)", $0) })
        #expect(byKey["s1|id:0"]?.resolvedWorktree == "/resolved/wt/s1/coalesced")
        #expect(byKey["s1|id:1"]?.resolvedWorktree == "/resolved/wt/s1/v2/1")

        // Also verify default symlink resolution on a real symlink under TestEnv.temporaryDirectory.
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bh-wt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let realTarget = dir.appendingPathComponent("real", isDirectory: true)
        let linkURL = dir.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realTarget)
        let resolved = ExternalNoticeStore.defaultResolveWorktree(linkURL.path)
        #expect(resolved == realTarget.resolvingSymlinksInPath().path)
    }

    @MainActor
    @Test func refreshingAlreadyAlertedActiveNoticeExtendsAlertedExpiryWithoutDuplicateAlerts() {
        let clock = AtomicInt64(baseNow)
        let alerts = AlertRecorder()
        let main = CapturedMainDeliveries()
        let store = ExternalNoticeStore(
            now: { clock.value },
            scheduleFlush: { _, _ in {} },
            deliverMain: main.deliver,
            resolveWorktree: { $0 }
        )
        store.onAlert = { alerts.record($0) }
        let gen = store.activate()

        // Initial delivery at T with TTL 60 s triggers one alert.
        let initial = makeNotice(id: "pr:1", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                                 expiresAtUnix: baseNow + 60, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [initial], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 1)

        // Refresh at T+30 extending expires_at_unix to T+90 keeps alerted entry alive past T+60.
        clock.value = baseNow + 30
        let refresh1 = makeNotice(id: "pr:1", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                                  expiresAtUnix: baseNow + 90, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [refresh1], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 1)

        // Refresh at T+60 (initial expiry reached) extending to T+120 produces zero duplicate alerts.
        clock.value = baseNow + 60
        let refresh2 = makeNotice(id: "pr:1", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                                  expiresAtUnix: baseNow + 120, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [refresh2], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 1)

        // A new event_id on the same id still alerts normally.
        let newEdge = makeNotice(id: "pr:1", eventID: "e2", kind: .ciFailed, urgency: .error,
                                 expiresAtUnix: baseNow + 120, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [newEdge], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 2)

        // Once the extended expiry elapses, both active and alerted prune cleanly and a future event alerts again.
        clock.value = baseNow + 120
        store.pruneExpired(generation: gen)
        #expect(store.metrics.activeCount == 0)
        #expect(store.metrics.alertedCount == 0)

        let postExpiry = makeNotice(id: "pr:1", eventID: "e1", kind: .readyToMerge, urgency: .attention,
                                    expiresAtUnix: baseNow + 180, reconcile: false)
        #expect(store.applySnapshot(source: "doorman", notices: [postExpiry], generation: gen) == .snapshotOK(accepted: 1))
        main.drainAll()
        #expect(alerts.events.count == 3)

        // Extending an existing alerted key also succeeds at full 512 capacity (including with reconcile: true).
        var seq = 0
        for batch in 0..<42 {
            let items = (0..<12).map { i -> ExternalNotice in
                seq += 1
                return makeNotice(id: "f:\(i)", eventID: "ef:\(batch):\(seq)",
                                  kind: .readyToMerge, urgency: .attention,
                                  expiresAtUnix: baseNow + 3_600, reconcile: false)
            }
            #expect(store.applySnapshot(source: "full", notices: items, generation: gen) == .snapshotOK(accepted: 12))
        }
        let lastEight = (0..<8).map { i -> ExternalNotice in
            seq += 1
            return makeNotice(id: "f:\(i)", eventID: "ef:last:\(seq)",
                              kind: .readyToMerge, urgency: .attention,
                              expiresAtUnix: baseNow + 3_600, reconcile: false)
        }
        #expect(store.applySnapshot(source: "full", notices: lastEight, generation: gen) == .snapshotOK(accepted: 8))
        #expect(store.metrics.alertedCount == ExternalWire.maxAlertedPerSource + 1)

        let extendedReconcile = makeNotice(id: lastEight[0].id, eventID: lastEight[0].eventID,
                                           kind: .readyToMerge, urgency: .attention,
                                           expiresAtUnix: baseNow + 7_200, reconcile: true)
        #expect(store.applySnapshot(source: "full", notices: [extendedReconcile], generation: gen) == .snapshotOK(accepted: 1))
        #expect(store.metrics.alertedCount == ExternalWire.maxAlertedPerSource + 1)
    }
}

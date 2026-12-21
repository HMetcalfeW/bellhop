import BellhopSupport
import Foundation
import Observation

@Observable
final class ReturnBrief {
    static let idleThreshold: TimeInterval = 5 * 60

    struct Outcome {
        let id: String
        let failed: Bool
        let at: Date
    }

    struct Inspection {
        let id: String
        let context: UUID
        let openedDetails: Bool

        var opener: IslandTarget { .returnBriefSession(id: id, context: context) }
    }

    private struct Boundary {
        let at: Date
        let receiptOrder: UInt64
        let signals: (generation: UInt64, order: UInt64)

        init(store: SessionStore, external: ExternalNoticeStore) {
            at = store.clock()
            receiptOrder = store.briefReceiptOrder
            signals = external.briefCursor
        }
    }

    private struct Absence {
        let start: Boundary
        let end: Boundary

        func includes(_ event: SessionStore.BriefActivity.Event) -> Bool {
            event.receiptOrder > start.receiptOrder && event.receiptOrder <= end.receiptOrder &&
                event.at >= start.at
        }

        func includes(_ signal: StoredExternalNotice) -> Bool {
            signal.source == ExternalNotifyCLI.reservedSource &&
                signal.receivedOrder > start.signals.order && signal.receivedOrder <= end.signals.order
        }

        func includes(_ question: QuestionIndex.Entry) -> Bool {
            guard let receiptOrder = question.receiptOrder else { return false }
            return includes(.init(receiptOrder: receiptOrder, at: question.at))
        }
    }

    @ObservationIgnored private var lastPresent: Boundary?
    @ObservationIgnored private var awaySince: Boundary?
    @ObservationIgnored private(set) var absenceGeneration: UInt64 = 0
    private var pending: Absence?
    private var presented: Absence?
    private var latestAbsenceStart: Boundary?
    var inspection: Inspection?

    func sample(isAway: Bool, store: SessionStore, external: ExternalNoticeStore) {
        if isAway {
            if awaySince == nil {
                awaySince = lastPresent ?? Boundary(store: store, external: external)
            }
        } else {
            let boundary = Boundary(store: store, external: external)
            if let start = awaySince {
                pending = Absence(start: start, end: boundary)
                latestAbsenceStart = start
                absenceGeneration &+= 1
                awaySince = nil
            }
            lastPresent = boundary
        }
    }

    func willSleep(store: SessionStore, external: ExternalNoticeStore) {
        guard awaySince == nil else { return }
        awaySince = Boundary(store: store, external: external)
    }

    func presentOnOpen() {
        presented = pending
        pending = nil
    }

    func endPresentation() {
        presented = nil
        inspection = nil
    }

    var presentedDuration: TimeInterval? { presented.map { max(0, $0.end.at.timeIntervalSince($0.start.at)) } }

    func presentedQuestions(in index: QuestionIndex) -> [QuestionIndex.Entry] {
        guard let presented else { return [] }
        return index.entries.filter(presented.includes)
    }

    func outcomes(in store: SessionStore) -> [Outcome] {
        guard let presented else { return [] }
        let sessions = store.sessions
        return store.briefActivity.compactMap { id, activity -> Outcome? in
            guard let session = sessions[id], let outcome = activity.outcome, !outcome.awaitingClassification,
                  presented.includes(outcome.event), session.basePhase == (outcome.failed ? .error : .yourTurn) else { return nil }
            return Outcome(id: id, failed: outcome.failed, at: outcome.event.at)
        }.sorted { lhs, rhs in
            if lhs.failed != rhs.failed { return lhs.failed }
            if lhs.at != rhs.at { return lhs.at > rhs.at }
            return lhs.id < rhs.id
        }
    }

    func signals(in snapshot: ExternalNoticeStore.ActiveSnapshot?) -> [StoredExternalNotice] {
        guard let presented, let snapshot, snapshot.generation == presented.end.signals.generation else { return [] }
        return snapshot.notices.reversed().filter(presented.includes)
    }

    func newQuestionIDs(in index: QuestionIndex) -> Set<QuestionIndex.Entry.ID> {
        guard let start = latestAbsenceStart else { return [] }
        // The questions list keeps counting arrivals after return. The briefing has a fixed end.
        return Set(index.entries.compactMap { entry in
            guard let receiptOrder = entry.receiptOrder, receiptOrder > start.receiptOrder, entry.at >= start.at else { return nil }
            return entry.id
        })
    }

}

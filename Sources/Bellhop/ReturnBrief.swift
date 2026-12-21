import BellhopSupport
import Foundation
import Observation

enum ReturnBriefRow: Equatable {
    case ask(String)
    case completed(String)
    case failed(String)
    case signal(StoredExternalNotice)
}

@Observable
final class ReturnBrief {
    static let idleThreshold: TimeInterval = 5 * 60
    private typealias SessionChange = (row: ReturnBriefRow, at: Date, id: String, needsReply: Bool)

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

    func endPresentation() { presented = nil }

    func dismiss() {
        pending = nil
        endPresentation()
    }

    var presentedDuration: TimeInterval? { presented.map { max(0, $0.end.at.timeIntervalSince($0.start.at)) } }

    func presentedQuestions(in index: QuestionIndex) -> [QuestionIndex.Entry] {
        guard let presented else { return [] }
        return index.entries.filter(presented.includes)
    }

    func presentedRows(store: SessionStore, snapshot: ExternalNoticeStore.ActiveSnapshot?) -> [ReturnBriefRow] {
        guard let presented else { return [] }
        return rows(store: store, snapshot: snapshot, absence: presented, includeRequests: false)
    }

    func newQuestionIDs(in index: QuestionIndex) -> Set<QuestionIndex.Entry.ID> {
        guard let start = latestAbsenceStart else { return [] }
        // The questions list keeps counting arrivals after return. The briefing has a fixed end.
        return Set(index.entries.compactMap { entry in
            guard let receiptOrder = entry.receiptOrder, receiptOrder > start.receiptOrder, entry.at >= start.at else { return nil }
            return entry.id
        })
    }

    func rows(store: SessionStore, external: ExternalNoticeStore) -> [ReturnBriefRow] {
        rows(store: store, snapshot: external.activeSnapshot())
    }

    func rows(store: SessionStore, snapshot: ExternalNoticeStore.ActiveSnapshot?) -> [ReturnBriefRow] {
        guard let absence = presented ?? pending else { return [] }
        return rows(store: store, snapshot: snapshot, absence: absence, includeRequests: true)
    }

    private func rows(store: SessionStore, snapshot: ExternalNoticeStore.ActiveSnapshot?,
                      absence: Absence, includeRequests: Bool) -> [ReturnBriefRow] {
        let sessions = store.sessions
        let changes = store.briefActivity.compactMap { id, activity -> SessionChange? in
            guard let session = sessions[id] else { return nil }
            return sessionChange(for: session, activity: activity, absence: absence, includeRequests: includeRequests)
        }.sorted { lhs, rhs in
            if lhs.needsReply != rhs.needsReply { return lhs.needsReply }
            if lhs.at != rhs.at { return lhs.at > rhs.at }
            return lhs.id < rhs.id
        }
        guard let snapshot, snapshot.generation == absence.end.signals.generation else { return changes.map(\.row) }
        return changes.map(\.row) + snapshot.notices.reversed().filter(absence.includes).map(ReturnBriefRow.signal)
    }

    func eventDate(for row: ReturnBriefRow, store: SessionStore) -> Date? {
        switch row {
        case .ask(let id), .completed(let id), .failed(let id):
            guard let absence = presented ?? pending, let session = store.sessions[id], let activity = store.briefActivity[id],
                  let change = sessionChange(for: session, activity: activity, absence: absence,
                                             includeRequests: presented == nil),
                  change.row == row else { return nil }
            return change.at
        case .signal(let signal):
            return signal.receivedAt
        }
    }

    private func sessionChange(for session: AgentSession, activity: SessionStore.BriefActivity,
                               absence: Absence, includeRequests: Bool) -> SessionChange? {
        if includeRequests {
            let request = session.briefRequests.compactMap { activity.requests[$0.id] }
                .filter(absence.includes).map(\.at).max()
            if let request { return (.ask(session.id), request, session.id, true) }
        }
        guard let outcome = activity.outcome, !outcome.awaitingClassification, absence.includes(outcome.event),
              session.basePhase == (outcome.failed ? .error : .yourTurn) else { return nil }
        let row: ReturnBriefRow = outcome.failed ? .failed(session.id) : .completed(session.id)
        return (row, outcome.event.at, session.id, false)
    }
}

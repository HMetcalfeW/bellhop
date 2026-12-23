import BellhopSupport
import Foundation

struct QuestionIndex {
    struct Wording: Equatable {
        private static let limit = 320
        let text: String
        let isClipped: Bool

        init?(_ raw: String, knownWhole: Bool = false) {
            // Judge the whole string before cutting it, so a cut cannot hide part of a secret.
            guard raw.utf8.count <= 16_384 else { return nil }
            let hookClipped = HookDialect.isClippedToolInputString(raw, knownWhole: knownWhole)
            guard let safe = SmartText.sanitize(raw, limit: .max, trailingMarkIsCut: hookClipped),
                  !safe.isEmpty else { return nil }
            text = String(safe.prefix(Self.limit)).trimmingCharacters(in: .whitespaces)
            isClipped = hookClipped || safe.count > Self.limit
        }

        static func capture(_ questions: [Any], wholeEllipses: UInt32) -> [Wording]? {
            guard (1...8).contains(questions.count) else { return nil }
            let items = questions.enumerated().compactMap { (index, question) -> Wording? in
                guard let raw = (question as? [String: Any])?["question"] as? String else { return nil }
                return Wording(raw, knownWhole: wholeEllipses & (1 << index) != 0)
            }
            return items.count == questions.count ? items : nil
        }
    }

    struct Request: Equatable {
        let id: UUID
        let workerID: String?
        let at: Date
        let wording: [Wording]?
        let count: Int
    }

    struct Entry: Identifiable, Equatable {
        struct ID: Hashable {
            let sessionID: String
            let context: UUID?
            let requestID: UUID
            let position: Int
        }

        let id: ID
        var sessionID: String { id.sessionID }
        let workerID: String?
        let at: Date
        let receiptOrder: UInt64?
        let wording: Wording?
        var text: String? { wording?.text }
        var isClipped: Bool { wording?.isClipped == true }
        var originalDisplayText: String? {
            guard let text else { return nil }
            return isClipped && !text.hasSuffix("…") ? text + "…" : text
        }
        let count: Int
        let possiblyStale: Bool
    }

    let entries: [Entry]
    var count: Int { entries.reduce(0) { $0 + $1.count } }
    var sessionCount: Int { Set(entries.map(\.sessionID)).count }

    init(sessions: [AgentSession], context: (String) -> UUID? = { _ in nil }) {
        let indexed = sessions.flatMap { session -> [Entry] in
            let lifetime = context(session.id)
            return session.questionRequests.flatMap { request -> [Entry] in
                let order = session.questionReceiptOrders[request.id]
                let possiblyStale = session.possiblyStaleDetachedApproval ||
                    request.workerID.map { session.possiblyStaleWorkerIDs.contains($0) } == true
                func entry(at position: Int, wording: Wording?, count: Int) -> Entry {
                    let id = Entry.ID(sessionID: session.id, context: lifetime,
                                      requestID: request.id, position: position)
                    return Entry(id: id, workerID: request.workerID, at: request.at,
                                 receiptOrder: order, wording: wording, count: count, possiblyStale: possiblyStale)
                }
                guard let wording = request.wording else { return [entry(at: 0, wording: nil, count: request.count)] }
                return wording.enumerated().map { entry(at: $0.offset, wording: $0.element, count: 1) }
            }
        }
        entries = indexed.sorted { ($0.at, $0.receiptOrder ?? 0) < ($1.at, $1.receiptOrder ?? 0) }
    }
}

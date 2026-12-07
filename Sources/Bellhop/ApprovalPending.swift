import Foundation

// The pending table of the approval path (docs/plans/bellhop-phone-relay.md 3.5, 5.1.5).
// A value type with no I/O and no tasks: every time is a parameter, and every check of a reply is
// `ReplyVerifier.check`. The table only keeps the books around it: single use, expiry, strikes,
// at most one acknowledgement per request id, and the flood window.

struct ApprovalPending {
    /// What the audit log needs about a request, and nothing the phone signed.
    struct Info: Equatable {
        let agent: String
        let tool: String
        let category: String
    }

    private struct Book {
        var info: Info
        var badSignatures = 0
        var acknowledged = false
    }

    /// What one reply line came to. Only `deliver` carries a decision.
    enum Outcome: Equatable {
        /// A verified reply. The entry is already consumed and its acknowledgement (`applied`) is
        /// counted as sent.
        case deliver(rid: String, decision: ReplyDecision)
        /// Refused. Never acknowledged. `rid` is set only for a bad signature on a known request.
        case rejected(RejectReason, rid: String?)
        /// The fifth bad signature for one request. The entry is ended; acknowledge `rejected`.
        case struckOut(rid: String)
        /// The request is already over. `endedNow` is true when this line is what found it expired
        /// (the caller ends its waiter). `acknowledge` is true the first time only.
        case late(rid: String, reason: RejectReason, endedNow: Bool, acknowledge: Bool)
    }

    static let strikeLimit = 5
    static let floodLines = 30
    static let floodWindow: TimeInterval = 10

    private var requests: [String: PendingRequest] = [:]
    private var books: [String: Book] = [:]
    private var arrivals: [TimeInterval] = []

    var isEmpty: Bool { requests.isEmpty }
    var waitingRids: [String] { requests.values.filter { $0.state == .waiting }.map(\.rid).sorted() }
    var hasWaiting: Bool { requests.values.contains { $0.state == .waiting } }

    func isWaiting(_ rid: String) -> Bool { requests[rid]?.state == .waiting }
    func info(_ rid: String) -> Info? { books[rid]?.info }
    func request(_ rid: String) -> PendingRequest? { requests[rid] }

    /// Adds a waiting entry. A `rid` that is already present is refused and the first entry is
    /// left alone.
    mutating func insert(_ request: PendingRequest, info: Info) -> Bool {
        guard requests[request.rid] == nil else { return false }
        var entry = request
        entry.state = .waiting
        requests[request.rid] = entry
        books[request.rid] = Book(info: info)
        return true
    }

    /// Every `rid` that was waiting and is at or past its deadline, once each. They are ended and
    /// consumed, so a later valid reply is `late`.
    mutating func expire(at uptime: TimeInterval) -> [String] {
        let due = requests.values.filter { $0.state == .waiting && uptime >= $0.deadline }.map(\.rid).sorted()
        for rid in due { requests[rid]?.state = .consumed }
        return due
    }

    /// Ends one waiting entry (its waiter went away). Returns whether it was waiting.
    @discardableResult
    mutating func cancel(_ rid: String) -> Bool {
        guard requests[rid]?.state == .waiting else { return false }
        requests[rid]?.state = .consumed
        return true
    }

    /// Ends every waiting entry and returns their `rid`s. The entries stay until `removeAll`.
    mutating func cancelAll() -> [String] {
        let rids = waitingRids
        for rid in rids { requests[rid]?.state = .consumed }
        return rids
    }

    mutating func removeAll() {
        requests.removeAll()
        books.removeAll()
        arrivals.removeAll()
    }

    /// Records one stream line. True when more than 30 lines arrived in the last 10 seconds.
    mutating func noteLine(at uptime: TimeInterval) -> Bool {
        arrivals.removeAll { uptime - $0 >= Self.floodWindow }
        arrivals.append(uptime)
        return arrivals.count > Self.floodLines
    }

    /// Verifies one line with `ReplyVerifier.check` and keeps the books. The caller calls
    /// `expire` first, so a request past its deadline has already been ended.
    mutating func handle(line: Data, config: RelayConfig, clock: RelayClock) -> Outcome {
        switch ReplyVerifier.check(line: line, pending: requests, config: config, clock: clock) {
        case .accept(let rid, let decision):
            requests[rid]?.state = .consumed
            books[rid]?.acknowledged = true
            return .deliver(rid: rid, decision: decision)
        case .reject(.badSig):
            return badSignature(line)
        case .reject(.expired):
            guard let rid = Reply.parse(line: line)?.rid else { return .rejected(.expired, rid: nil) }
            requests[rid]?.state = .consumed
            return .late(rid: rid, reason: .expired, endedNow: true, acknowledge: firstAcknowledgement(rid))
        case .reject(.replay):
            guard let rid = Reply.parse(line: line)?.rid else { return .rejected(.replay, rid: nil) }
            return .late(rid: rid, reason: .replay, endedNow: false, acknowledge: firstAcknowledgement(rid))
        case .reject(let reason):
            return .rejected(reason, rid: nil)
        }
    }

    private mutating func badSignature(_ line: Data) -> Outcome {
        guard let rid = Reply.parse(line: line)?.rid, books[rid] != nil else { return .rejected(.badSig, rid: nil) }
        books[rid]?.badSignatures += 1
        guard (books[rid]?.badSignatures ?? 0) >= Self.strikeLimit else { return .rejected(.badSig, rid: rid) }
        requests[rid]?.state = .consumed
        books[rid]?.acknowledged = true
        return .struckOut(rid: rid)
    }

    private mutating func firstAcknowledgement(_ rid: String) -> Bool {
        guard books[rid]?.acknowledged == false else { return false }
        books[rid]?.acknowledged = true
        return true
    }
}

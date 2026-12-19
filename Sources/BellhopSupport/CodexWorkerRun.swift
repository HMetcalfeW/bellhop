import Foundation

public struct CodexWorkerRun {
    public enum Change {
        case ignored, timing, activity, newRun, stopped
    }

    public struct Snapshot {
        public let sessionHint: String?
        public let startedAt: Date
        package let attention: CodexWorkerAttention?
        fileprivate let turn: String?
        fileprivate let previousTurn: String?
        fileprivate let previousRunAt: Date?
    }

    private static let key = "codex_worker_run"
    private static let progress: Set<String> = ["SubagentStart", "SessionStart", "UserPromptSubmit", "PreToolUse",
                                                "PermissionRequest", "PostToolUse", "PostToolUseFailure"]
    private static let terminal: Set<String> = ["SubagentStop", "SessionEnd", "Interrupt", "Stop", "StopFailure"]

    public private(set) var startedAt: Date?
    private var latest: Date?
    private var turn: String?
    private var previousTurn: String?
    private var previousRunAt: Date?
    private var stopped = false

    public init() {}

    /// An older tool callback can still change requests in this run, without changing its activity.
    public func acceptsEarlierActivity(turn incoming: String?, at time: Date, snapshot: Snapshot?) -> Bool {
        let incoming = incoming.flatMap { $0.isEmpty ? nil : $0 } ?? snapshot?.turn
        guard !stopped, let latest, latest > time, time > (previousRunAt ?? .distantPast) else { return false }
        guard let incoming else { return true }
        return incoming != previousTurn && (turn == nil || incoming == turn)
    }

    @discardableResult
    public mutating func record(_ name: String, turn incoming: String?, at time: Date,
                                snapshot: Snapshot? = nil) -> Change {
        let incoming = incoming.flatMap { $0.isEmpty ? nil : $0 } ?? snapshot?.turn
        let differentTurn = incoming != nil && turn != nil && incoming != turn
        let wasPreviousTurn = incoming != nil && incoming == previousTurn
        if Self.terminal.contains(name) {
            guard time >= (latest ?? .distantPast), name == "SessionEnd" || (!differentTurn && !wasPreviousTurn)
            else { return .ignored }
            stopped = true
            update(incoming, at: time, snapshot: snapshot)
            return .stopped
        }

        guard Self.progress.contains(name), !wasPreviousTurn else { return .ignored }
        if stopped && (time <= (latest ?? .distantPast) || (incoming != nil && incoming == turn)) { return .ignored }
        if let latest, time < latest {
            let earliest = snapshot?.startedAt ?? time
            guard !differentTurn, earliest > (previousRunAt ?? .distantPast) else { return .ignored }
            let earlier = min(startedAt ?? earliest, earliest)
            guard earlier != startedAt else { return .ignored }
            startedAt = earlier
            turn = turn ?? incoming
            return .timing
        }

        let newRun = stopped || differentTurn
        if newRun {
            previousRunAt = latest
            previousTurn = turn
            turn = nil
            startedAt = nil
        }
        stopped = false
        update(incoming, at: time, snapshot: snapshot)
        return newRun ? .newRun : .activity
    }

    private mutating func update(_ incoming: String?, at time: Date, snapshot: Snapshot?) {
        latest = time
        turn = incoming ?? turn
        if let snapshot, let boundary = snapshot.previousRunAt, boundary > (previousRunAt ?? .distantPast) {
            previousRunAt = boundary
            previousTurn = snapshot.previousTurn
            if let startedAt, startedAt < boundary { self.startedAt = nil }
        }
        let earliest = snapshot?.startedAt ?? time
        if earliest >= (previousRunAt ?? .distantPast) {
            startedAt = min(startedAt ?? earliest, earliest)
        }
        if startedAt == nil { startedAt = time }
    }

    public static func snapshot(in envelope: [String: Any]) -> Snapshot? {
        guard let latest = CodexSpool.timestamp(envelope), let fields = envelope[key] as? [String: Any],
              let start = date(fields["started_at"]), start <= latest else { return nil }
        let boundary = date(fields["previous_run_at"]).flatMap { $0 <= start ? $0 : nil }
        return Snapshot(sessionHint: fields["session_hint"] as? String,
                        startedAt: start, attention: CodexWorkerAttention.snapshot(in: fields, through: latest),
                        turn: fields["turn"] as? String,
                        previousTurn: boundary == nil ? nil : fields["previous_turn"] as? String,
                        previousRunAt: boundary)
    }

    func saveSnapshot(in envelope: inout [String: Any], sessionHint: String?, attention: CodexWorkerAttention) throws {
        guard let startedAt else { return }
        var fields: [String: Any] = ["started_at": startedAt.timeIntervalSince1970]
        fields["turn"] = turn
        fields["previous_turn"] = previousTurn
        fields["previous_run_at"] = previousRunAt?.timeIntervalSince1970
        fields["session_hint"] = sessionHint
        try attention.save(in: &fields)
        envelope[Self.key] = fields
    }

    private static func date(_ value: Any?) -> Date? {
        guard let time = (value as? NSNumber)?.doubleValue, time.isFinite else { return nil }
        return Date(timeIntervalSince1970: time)
    }
}

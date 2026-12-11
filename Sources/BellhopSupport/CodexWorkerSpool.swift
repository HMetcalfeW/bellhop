import Foundation

public struct CodexWorkerSpool {
    private static let workerKey = "codex_spooled_worker"
    private let home: URL
    // One hook can consult the same rollout for routing and for the replay session hint.
    private var rollouts: [String: CodexRollout.SubagentMeta?] = [:]

    init(home: URL) { self.home = home }

    mutating func workerID(in envelope: [String: Any]) -> String? {
        guard envelope["agent"] as? String == "codex", let event = envelope["event"] as? [String: Any],
              let session = event["session_id"] as? String, !session.isEmpty else { return nil }
        if let child = event["agent_id"] as? String, !child.isEmpty { return child }
        return inferredWorker(event, session: session)?.id
    }

    private mutating func inferredWorker(_ event: [String: Any], session: String) -> CodexRollout.SubagentMeta? {
        let key = event["hook_event_name"] as? String == "SubagentStop" ? "agent_transcript_path" : "transcript_path"
        guard let path = event[key] as? String else { return nil }
        let meta: CodexRollout.SubagentMeta?
        if let cached = rollouts[path] {
            meta = cached
        } else {
            meta = CodexRollout.subagentMeta(path: path, home: home)
            rollouts.updateValue(meta, forKey: path)
        }
        guard let meta, meta.belongs(to: session) else { return nil }
        return meta
    }

    mutating func sessionHint(in event: [String: Any], session: String, workerID: String) -> String? {
        if session != workerID { return session }
        guard let meta = inferredWorker(event, session: session), meta.id == workerID else { return nil }
        return meta.rootID ?? meta.parentID
    }

    public static func canReplay(_ envelope: [String: Any], at file: URL) -> Bool {
        guard let saved = envelope[workerKey] else { return true }
        guard let id = saved as? String, !id.isEmpty, file.lastPathComponent == "\(id).json",
              envelope["agent"] as? String == "codex", let event = envelope["event"] as? [String: Any]
        else { return false }
        return event["agent_id"] as? String == id
    }

    /// The lock covers the read as well as the replacement because each hook runs in its own process.
    mutating func save(_ envelope: [String: Any], workerID: String, at file: URL,
                       sessionHint: String? = nil, wait: Duration = .milliseconds(25)) throws {
        try CodexSpool.withLock(for: file, wait: wait) {
            guard let next = Hook(envelope) else { return }
            let ends = CodexSpoolEnds(in: file.deletingLastPathComponent(), id: workerID, worker: true)
            let endedAt = ends.timestamp
            let previous = CodexSpool.read(file).flatMap {
                Self.canReplay($0, at: file) && self.workerID(in: $0) == workerID ? $0 : nil
            }
            let last = previous.flatMap(Hook.init)
            if next.name == "SessionEnd" {
                guard last.map({ $0.time <= next.time }) ?? true else { return }
                if last != nil {
                    // If the hook stops before the unlink, replay still sees the terminal event.
                    try CodexSpool.write(Self.canonical(envelope, workerID: workerID), to: file)
                }
                try ends.remember(at: next.time)
                if last != nil { try FileManager.default.removeItem(at: file) }
                return
            }
            guard next.time.timeIntervalSince1970 > endedAt else { return }

            var run = CodexWorkerRun()
            let snapshot = previous.flatMap(CodexWorkerRun.snapshot(in:))
            var attention = snapshot?.attention ?? CodexWorkerAttention()
            if let last {
                run.record(last.name, turn: last.turn, at: last.time, snapshot: snapshot)
                if snapshot?.attention == nil {
                    attention.record(last.name, event: last.event, at: last.time)
                }
            }
            let appliesEarlier = run.acceptsEarlierActivity(turn: next.turn, at: next.time, snapshot: nil)
            let change = run.record(next.name, turn: next.turn, at: next.time)
            let keepsLatest = change == .timing || change == .ignored
            guard change != .ignored || (appliesEarlier && CodexWorkerAttention.events.contains(next.name)) else {
                return
            }
            if change == .newRun || change == .stopped { attention = CodexWorkerAttention() }
            if change != .stopped { attention.record(next.name, event: next.event, at: next.time) }
            var record = keepsLatest ? previous ?? envelope : envelope
            let latest = keepsLatest ? last ?? next : next
            // A later hook on the worker's own session may have no readable rollout.
            var hint = [latest.sessionID, last?.sessionID, snapshot?.sessionHint, next.sessionID, sessionHint]
                .compactMap { $0 }.first { $0 != workerID && !$0.isEmpty }
            if hint == nil, let event = record["event"] as? [String: Any], let session = latest.sessionID,
               let meta = inferredWorker(event, session: session), meta.id == workerID {
                hint = meta.rootID ?? meta.parentID
            }
            try run.saveSnapshot(in: &record, sessionHint: hint, attention: attention)
            try CodexSpool.write(Self.canonical(record, workerID: workerID), to: file)
        }
    }

    private static func canonical(_ envelope: [String: Any], workerID: String) -> [String: Any] {
        var record = envelope
        var event = record["event"] as? [String: Any] ?? [:]
        event["agent_id"] = workerID
        record["event"] = event
        record[workerKey] = workerID
        return record
    }

    private struct Hook {
        let event: [String: Any]
        let name: String
        let sessionID: String?
        let turn: String?
        let time: Date

        init?(_ envelope: [String: Any]) {
            guard let event = envelope["event"] as? [String: Any], let name = event["hook_event_name"] as? String,
                  let time = CodexSpool.timestamp(envelope) else { return nil }
            self.event = event
            self.name = name
            self.sessionID = event["session_id"] as? String
            self.turn = event["turn_id"] as? String
            self.time = time
        }
    }
}

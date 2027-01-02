import BellhopSupport
import Foundation

struct CodexSubagents {
    struct Prompt: Equatable {
        let attention: Attention
        let time: Date
    }

    struct Request: Equatable {
        let id: String
        let time: Date
        let attention: Attention
        let briefIdentity: UUID
        var possiblyStale = false
        var nonPermissionPrompt: Prompt? = nil

        var isOnlyPermission: Bool { attention.isPermission && nonPermissionPrompt == nil }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.time == rhs.time && lhs.attention == rhs.attention &&
                lhs.possiblyStale == rhs.possiblyStale && lhs.nonPermissionPrompt == rhs.nonPermissionPrompt
        }
    }

    private struct Entry {
        var child: Subagent
        var sessionHint: String?
        var persistedRootID: String?
        var run = CodexWorkerRun()
        var attention: AgentSession
        var transferredApprovals: Set<AgentSession.WorkerApprovalKey> = []
        var hasPersistedRole = false

        init(id: String, at time: Date) {
            child = Subagent(id: id, type: "", startedAt: time, lastSeenAt: time, holds: false, background: true)
            attention = AgentSession(id: id, at: time)
        }
    }

    private var entries: [String: Entry] = [:]

    func knows(_ id: String) -> Bool { entries[id] != nil }
    func needsMetadata(_ id: String) -> Bool { entries[id]?.child.parentID == nil }
    func needsModel(_ id: String) -> Bool { entries[id].map { $0.child.model == nil } ?? false }

    /// The worker's model from its thread record. Returns whether the child changed.
    mutating func setModel(_ id: String, _ model: String?) -> Bool {
        guard let model = model.flatMap(ClaudeSubagentMeta.cleanModel), var entry = entries[id],
              entry.child.model != model else { return false }
        entry.child.model = model
        entries[id] = entry
        return true
    }

    mutating func remember(_ meta: CodexRollout.SubagentMeta, at time: Date) {
        guard entries[meta.id] == nil else { return }
        entries[meta.id] = Entry(id: meta.id, at: time)
        enrich(meta.id, with: meta)
    }

    mutating func restoreProvisionalState(from source: CodexSubagents, id: String, sessionHint: String?,
                                          inferred: CodexRollout.SubagentMeta?, after cutoff: Date, wholeHistory: Bool) {
        guard var observed = source.entries[id] else { return }
        if wholeHistory {
            observed.sessionHint = sessionHint
            entries[id] = observed
            if let inferred { enrich(id, with: inferred) }
            return
        }
        guard var entry = entries[id], entry.child.holds, observed.child.holds else { return }
        if let start = observed.run.startedAt, start > cutoff {
            entry.run = observed.run
            entry.child.startedAt = start
        }
        if let suspended = observed.attention.suspendAttention(after: cutoff) {
            _ = entry.attention.restoreAttention(suspended, after: cutoff)
        }
        entries[id] = entry
    }

    mutating func enrich(_ id: String, with meta: CodexRollout.SubagentMeta) {
        guard var entry = entries[id] else { return }
        entry.child.parentID = meta.parentID
        entry.persistedRootID = meta.rootID ?? entry.persistedRootID
        entry.child.taskName = Subagent.meaningful(meta.taskName) ?? entry.child.taskName
        entry.child.nickname = Subagent.meaningful(meta.nickname) ?? entry.child.nickname
        updateRole(&entry.child, with: meta.role)
        if Subagent.meaningful(meta.role) != nil { entry.hasPersistedRole = true }
        entries[id] = entry
    }

    mutating func adoptLegacyWorker(_ legacy: AgentSession.LegacyCodexWorker, id: String, host: String,
                                    after cutoff: Date) {
        guard legacy.child.lastSeenAt > cutoff else { return }
        let start = legacy.child.startedAt > cutoff ? legacy.child.startedAt : legacy.child.lastSeenAt
        var entry = entries[id] ?? Entry(id: id, at: start)
        if entries[id] == nil {
            entry.sessionHint = host
            entry.child.holds = legacy.child.holds
            entry.child.lastSeenAt = legacy.child.lastSeenAt
            entry.child.tool = legacy.child.tool
            _ = entry.run.record("PreToolUse", turn: legacy.child.codexThreadTurn, at: start)
            _ = entry.run.record("PreToolUse", turn: legacy.child.codexThreadTurn, at: legacy.child.lastSeenAt)
        }
        entry.attention.restoreLegacyCodexWorker(legacy.requests, after: cutoff)
        entries[id] = entry
    }

    mutating func record(_ name: String, id: String, sessionID: String, event: [String: Any],
                         meta: CodexRollout.SubagentMeta?, at time: Date,
                         snapshot: CodexWorkerRun.Snapshot?, after cutoff: Date, openedLive: Bool = false) -> Bool {
        var entry = entries[id] ?? Entry(id: id, at: time)
        if entry.child.lastSeenAt <= cutoff {
            entry.run = CodexWorkerRun()
            entry.child.tool = nil
            entry.attention = AgentSession(id: id, at: time)
        }
        let runSnapshot = snapshot.flatMap { $0.startedAt > cutoff ? $0 : nil }
        let turn = event["turn_id"] as? String
        let applyEarlier = entry.run.acceptsEarlierActivity(turn: turn, at: time, snapshot: runSnapshot)
        let change = entry.run.record(name, turn: turn, at: time, snapshot: runSnapshot)
        let current = change != .ignored && change != .timing
        if !entry.hasPersistedRole, current || (applyEarlier && Subagent.meaningful(entry.child.type) == nil) {
            updateRole(&entry.child, with: event["agent_type"] as? String)
        }
        if sessionID != id, entry.sessionHint == nil || (change != .ignored && change != .timing) {
            entry.sessionHint = sessionID
        } else if entry.sessionHint == nil, let hint = snapshot?.sessionHint, hint != id, !hint.isEmpty {
            entry.sessionHint = hint
        }
        defer {
            if change == .newRun || change == .stopped {
                entry.transferredApprovals.removeAll()
            } else if !entry.transferredApprovals.isEmpty {
                let pending = entry.attention.workerApprovalKeys
                let unchanged = entry.transferredApprovals.intersection(pending)
                var unidentified = entry.transferredApprovals.subtracting(unchanged)
                // A duplicate legacy request may add a call ID to the same pending approval.
                let identified = pending.subtracting(unchanged).filter { unidentified.remove($0.withoutID) != nil }
                entry.transferredApprovals = unchanged.union(identified)
            }
            entries[id] = entry
            if let meta { enrich(id, with: meta) }
        }
        if let start = entry.run.startedAt { entry.child.startedAt = start }
        switch change {
        case .ignored, .timing:
            return applyEarlier && entry.attention.applyWorkerAttention(name, event, at: time,
                                                                        saved: snapshot?.attention,
                                                                        after: cutoff, openedLive: openedLive)
        case .stopped:
            entry.child.holds = false
            entry.attention = AgentSession(id: id, at: time, followingEnd: time)
        case .activity, .newRun:
            if change == .newRun {
                entry.child.tool = nil
                entry.attention = AgentSession(id: id, at: time)
            }
            entry.child.holds = true
            let tool = event["tool_name"] as? String ?? ""
            if !tool.isEmpty {
                let input = event["tool_input"] as? [String: Any] ?? [:]
                entry.child.tool = ToolActivity(name: tool, summary: AgentSession.summarize(tool, input))
            }
            _ = entry.attention.applyWorkerAttention(name, event, at: time, saved: snapshot?.attention,
                                                     after: cutoff, openedLive: openedLive)
        }
        entry.child.lastSeenAt = time
        return true
    }

    private func updateRole(_ child: inout Subagent, with role: String?) {
        guard let role, !role.isEmpty else { return }
        if child.type.isEmpty || Subagent.meaningful(role) != nil { child.type = role }
    }

    func requests(for children: [Subagent], since time: Date, after end: Date, asOf observed: Date) -> [Request] {
        children.compactMap { child in
            guard let entry = entries[child.id], var request = request(for: child.id),
                  request.time >= time, request.time > end else { return nil }
            request.nonPermissionPrompt = entry.attention.nonPermissionWorkerPrompt(since: time, after: end)
            if let key = entry.attention.latestWorkerAttention?.key,
               entry.transferredApprovals.contains(key) {
                request.possiblyStale = approvalIsInactive(for: child.id, asOf: observed)
            }
            return request
        }
    }

    func request(for id: String) -> Request? {
        guard let entry = entries[id], entry.child.holds,
              let pending = entry.attention.latestWorkerAttention else { return nil }
        return Request(id: id, time: pending.time, attention: pending.attention, briefIdentity: pending.briefIdentity)
    }

    func hasPendingAttentionSound(_ requestID: UUID?, for id: String, allowLive: Bool,
                                  since start: Date = .distantPast, after end: Date) -> Bool {
        guard let entry = entries[id], entry.child.holds else { return false }
        return entry.attention.hasPendingAttentionSound(requestID, allowLive: allowLive, since: start, after: end)
    }

    func liveAttentionSoundIDs(for id: String, since start: Date, after end: Date,
                               humanOnly: Bool = false) -> Set<UUID> {
        guard let entry = entries[id], entry.child.holds else { return [] }
        return entry.attention.liveAttentionSoundIDs(since: start, after: end, humanOnly: humanOnly)
    }

    mutating func queueAttentionSound(_ request: UUID, for id: String, claim: UUID) -> Bool {
        entries[id]?.attention.queueAttentionSound(request, claim: claim) == true
    }

    func attentionSoundClaims(for id: String) -> [UUID: UUID] {
        entries[id]?.attention.attentionSoundClaims ?? [:]
    }

    func requestsClaimedByAttentionSound(_ claim: UUID) -> [String: Set<UUID>] {
        entries.reduce(into: [:]) { requests, entry in
            let matches = entry.value.attention.attentionSoundClaims.filter { $0.value == claim }
            if !matches.isEmpty { requests[entry.key] = Set(matches.keys) }
        }
    }

    func questions(for id: String) -> [QuestionIndex.Request] {
        guard let entry = entries[id], entry.child.holds else { return [] }
        return entry.attention.localQuestionRequests(workerID: id)
    }

    func questions(for children: [Subagent], since time: Date, after end: Date) -> [QuestionIndex.Request] {
        children.sorted { $0.id < $1.id }.flatMap { child in
            questions(for: child.id).filter { $0.at >= time && $0.at > end }
        }
    }

    func trackedBriefRequests(for id: String) -> [AgentSession.BriefRequest] {
        var requests = questions(for: id).map { AgentSession.BriefRequest(id: $0.id, at: $0.at) }
        if let latest = request(for: id), !requests.contains(where: { $0.id == latest.briefIdentity }) {
            requests.append(.init(id: latest.briefIdentity, at: latest.time))
        }
        return requests
    }

    func approvalIsInactive(for id: String, asOf observed: Date) -> Bool {
        guard let entry = entries[id] else { return false }
        return observed.timeIntervalSince(entry.child.lastSeenAt) > AgentSession.subagentExpiry
    }

    mutating func keepTransferredApprovals(_ id: String, since start: Date, after cutoff: Date) {
        guard let pending = entries[id]?.attention.workerApprovalKeys else { return }
        entries[id]?.transferredApprovals = pending.filter { $0.time >= start && $0.time > cutoff }
    }

    func hasTransferredApproval(_ id: String, since start: Date, after cutoff: Date) -> Bool {
        entries[id]?.transferredApprovals.contains { $0.time >= start && $0.time > cutoff } == true
    }

    mutating func endTransferredApproval(_ id: String, at time: Date) -> Bool {
        guard let entry = entries[id], entry.transferredApprovals.contains(where: { $0.time <= time }) else { return false }
        if entry.child.lastSeenAt > time {
            endWorkerApprovals(id, through: time)
            return true
        }
        return record("SessionEnd", id: id, sessionID: id, event: [:], meta: nil, at: time, snapshot: nil,
                      after: .distantPast)
    }

    /// A permission the worker's own thread raised was answered in Bellhop: drops its oldest one for
    /// `tool` (see `AgentSession.dropAnsweredPermission`). Only this worker's entry is looked at.
    mutating func dropAnsweredPermission(_ id: String, tool: String, at time: Date) -> Bool {
        guard var entry = entries[id],
              entry.attention.dropAnsweredPermission(from: nil, transcriptPath: nil, tool: tool, at: time) != nil
        else { return false }
        entry.transferredApprovals.formIntersection(entry.attention.workerApprovalKeys)
        entries[id] = entry
        return true
    }

    mutating func endWorkerApprovals(_ id: String, through cutoff: Date) {
        guard var entry = entries[id] else { return }
        entry.attention.endWorkerApprovals(through: cutoff)
        entry.transferredApprovals = entry.transferredApprovals.filter { $0.time > cutoff }
        entries[id] = entry
    }

    func root(for id: String, among roots: Set<String>) -> String? {
        var visited: Set<String> = []
        var pending = [id]
        while let start = pending.popLast() {
            var next = start
            var hints: [String] = []
            // Follow rollout ancestry before trying the closest hook session ID. An older
            // hook may name another worker there, so its ancestry also needs checking.
            while visited.insert(next).inserted {
                guard let entry = entries[next] else {
                    if roots.contains(next) { return next }
                    break
                }
                if let root = entry.persistedRootID {
                    return entries[root] == nil && roots.contains(root) ? root : nil
                }
                if let hint = entry.sessionHint { hints.append(hint) }
                guard let parent = entry.child.parentID else { break }
                next = parent
            }
            pending.append(contentsOf: hints.reversed())
        }
        return nil
    }

    func children(of rootID: String, among roots: Set<String>, after end: Date) -> [Subagent] {
        let branch = entries.values.map(\.child).filter {
            $0.holds && $0.lastSeenAt > end && root(for: $0.id, among: roots) == rootID
        }
        let byID = Dictionary(uniqueKeysWithValues: branch.map { ($0.id, $0) })
        var visited: Set<String> = []
        var cyclic: Set<String> = []
        for member in branch {
            var current: Subagent? = member
            var path: [String] = []
            var positions: [String: Int] = [:]
            while let child = current {
                if let cycleStart = positions[child.id] {
                    cyclic.formUnion(path[cycleStart...])
                    break
                }
                guard visited.insert(child.id).inserted else { break }
                positions[child.id] = path.count
                path.append(child.id)
                current = child.parentID.flatMap { byID[$0] }
            }
        }
        let ids = Set(byID.keys)
        return branch.map { child in
            var projected = child
            if cyclic.contains(child.id) || child.parentID.map({ !ids.contains($0) }) == true {
                projected.parentID = nil
            }
            projected.displayIDSuffix = distinctSuffix(for: child.id, among: ids)
            return projected
        }.sorted {
            ($0.startedAt, $0.id) > ($1.startedAt, $1.id)
        }
    }

    private func distinctSuffix(for id: String, among ids: Set<String>) -> String {
        var length = 6
        while length < id.count, ids.contains(where: { $0 != id && $0.suffix(length) == id.suffix(length) }) {
            length += 1
        }
        return String(id.suffix(length))
    }

    mutating func remove(rootID: String, among roots: Set<String>) -> [Subagent] {
        let ids = entries.keys.filter { root(for: $0, among: roots) == rootID }
        return ids.compactMap { entries.removeValue(forKey: $0)?.child }
    }

    mutating func expire(at now: Date, keeping waiting: Set<String>) -> [Subagent] {
        for entry in entries.values where entry.child.holds && !waiting.contains(entry.child.id) {
            let end = entry.child.lastSeenAt.addingTimeInterval(AgentSession.subagentExpiry)
            guard now > end else { continue }
            entries[entry.child.id]?.child.holds = false
            entries[entry.child.id]?.attention = AgentSession(id: entry.child.id, at: end, followingEnd: end)
        }

        // Keep a quiet parent's ancestry while a recent descendant still depends on it.
        var keep: Set<String> = []
        var pending = entries.values.filter {
            waiting.contains($0.child.id) || now.timeIntervalSince($0.child.lastSeenAt) <= AgentSession.subagentExpiry
        }.map(\.child.id)
        while let id = pending.popLast() {
            guard keep.insert(id).inserted, let entry = entries[id] else { continue }
            if let parent = entry.child.parentID { pending.append(parent) }
            if let hint = entry.sessionHint { pending.append(hint) }
        }
        let removed = entries.keys.filter { !keep.contains($0) }
        return removed.compactMap { entries.removeValue(forKey: $0)?.child }
    }
}

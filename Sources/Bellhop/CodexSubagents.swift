import BellhopSupport
import Foundation

struct CodexSubagents {
    struct Request: Equatable {
        let id: String
        let time: Date
        let attention: Attention
    }

    private struct Entry {
        var child: Subagent
        var sessionHint: String?
        var persistedRootID: String?
        var run = CodexWorkerRun()
        var attention: AgentSession
        var hasPersistedRole = false
    }

    private var entries: [String: Entry] = [:]

    func knows(_ id: String) -> Bool { entries[id] != nil }
    func needsMetadata(_ id: String) -> Bool { entries[id]?.child.parentID == nil }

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

    mutating func record(_ name: String, id: String, sessionID: String, event: [String: Any],
                         meta: CodexRollout.SubagentMeta?, at time: Date,
                         snapshot: CodexWorkerRun.Snapshot?) -> Bool {
        var entry = entries[id] ?? Entry(child: Subagent(id: id, type: "", startedAt: time, lastSeenAt: time,
                                                         holds: false, background: true),
                                         attention: AgentSession(id: id, at: time))
        let turn = event["turn_id"] as? String
        let applyEarlier = entry.run.acceptsEarlierActivity(turn: turn, at: time, snapshot: snapshot)
        let change = entry.run.record(name, turn: turn, at: time, snapshot: snapshot)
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
            entries[id] = entry
            if let meta { enrich(id, with: meta) }
        }
        if let start = entry.run.startedAt { entry.child.startedAt = start }
        switch change {
        case .ignored, .timing:
            return applyEarlier && entry.attention.applyWorkerAttention(name, event, at: time)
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
            _ = entry.attention.applyWorkerAttention(name, event, at: time)
        }
        entry.child.lastSeenAt = time
        return true
    }

    private func updateRole(_ child: inout Subagent, with role: String?) {
        guard let role, !role.isEmpty else { return }
        if child.type.isEmpty || Subagent.meaningful(role) != nil { child.type = role }
    }

    func latestRequest(for children: [Subagent], since time: Date, after end: Date) -> Request? {
        children.lazy.filter(\.holds).compactMap { child in
            entries[child.id]?.attention.latestWorkerAttention.map {
                Request(id: child.id, time: $0.time, attention: $0.attention)
            }
        }
            .filter { $0.time >= time && $0.time > end }.max { ($0.time, $0.id) < ($1.time, $1.id) }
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

    mutating func remove(rootID: String, among roots: Set<String>) -> [String] {
        let ids = entries.keys.filter { root(for: $0, among: roots) == rootID }
        for id in ids { entries[id] = nil }
        return ids
    }

    mutating func expire(at now: Date) -> [String] {
        for entry in entries.values where entry.child.holds {
            let end = entry.child.lastSeenAt.addingTimeInterval(AgentSession.subagentExpiry)
            guard now > end else { continue }
            entries[entry.child.id]?.child.holds = false
            entries[entry.child.id]?.attention = AgentSession(id: entry.child.id, at: end, followingEnd: end)
        }

        // Keep a quiet parent's ancestry while a recent descendant still depends on it.
        var keep: Set<String> = []
        var pending = entries.values.filter { now.timeIntervalSince($0.child.lastSeenAt) <= AgentSession.subagentExpiry }
            .map(\.child.id)
        while let id = pending.popLast() {
            guard keep.insert(id).inserted, let entry = entries[id] else { continue }
            if let parent = entry.child.parentID { pending.append(parent) }
            if let hint = entry.sessionHint { pending.append(hint) }
        }
        let removed = entries.keys.filter { !keep.contains($0) }
        for id in removed { entries[id] = nil }
        return removed
    }
}

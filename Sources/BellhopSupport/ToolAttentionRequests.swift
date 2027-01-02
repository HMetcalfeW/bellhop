import CryptoKit
import Foundation

package protocol ToolAttentionContent: Equatable {
    var isPermission: Bool { get }
    var hasDetail: Bool { get }
}

package struct AttentionTool: Hashable, Codable {
    /// Fields only some permission requests carry. Codex adds its `description` (the model's justification)
    /// to the request's `tool_input`, so the request never equals the PreToolUse or PostToolUse input.
    private static let requestOnlyKeys: Set<String> = ["description"]
    // The Codex Bash permission hook includes the escalation mode. Its tool lifecycle hooks report the command.
    private static let codexBashRequestOnlyKeys = requestOnlyKeys.union(["sandbox_permissions"])

    package var id: String?
    package let name: String
    package let inputDigest: String?
    /// The input without `requestOnlyKeys`.
    let coreDigest: String?
    /// The input itself carries a request-only key. Claude's tool events do (Bash, Agent), so its
    /// requests compare whole; only a tool event without the key lets the request's copy be ignored.
    let hasRequestOnlyKeys: Bool
    /// Only used to correlate escalated Codex worker Bash requests with tool lifecycle hooks.
    private let escalatedBashDigest: String?
    package let isRequest: Bool

    package init(_ event: [String: Any], isRequest: Bool = false, codexWorker: Bool = false) {
        id = (event["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        name = event["tool_name"] as? String ?? ""
        let input = event["tool_input"] as? [String: Any]
        inputDigest = input.flatMap(Self.digest)
        hasRequestOnlyKeys = input?.keys.contains { Self.requestOnlyKeys.contains($0) } == true
        coreDigest = hasRequestOnlyKeys
            ? input.flatMap { Self.digest($0.filter { !Self.requestOnlyKeys.contains($0.key) }) }
            : inputDigest
        if codexWorker, isRequest, name == "Bash", let input, input["command"] is String,
           input["sandbox_permissions"] as? String == "require_escalated" {
            escalatedBashDigest = Self.digest(input.filter { !Self.codexBashRequestOnlyKeys.contains($0.key) })
        } else {
            escalatedBashDigest = nil
        }
        self.isRequest = isRequest
    }

    /// Canonical JSON digest shared by relay approvals and worker tool matching.
    package static func digest(_ input: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(withJSONObject: input,
                                                     options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func matchesInput(of other: AttentionTool) -> Bool {
        guard name.isEmpty || other.name.isEmpty || name == other.name else { return false }
        let (mine, theirs) = comparableDigests(with: other)
        if mine == nil || theirs == nil || mine == theirs { return true }
        guard isRequest != other.isRequest else { return false }
        let (request, lifecycle) = isRequest ? (self, other) : (other, self)
        guard let escalatedBashDigest = request.escalatedBashDigest else { return false }
        return escalatedBashDigest == lifecycle.inputDigest
    }

    var isAnonymousWorkerEscalation: Bool { id == nil && escalatedBashDigest != nil }

    /// An unseen start still counts as an owner: a lost start must not leave a finished request on screen.
    func couldBelongToCall(startedAt: Date?, requestedAt: Date) -> Bool {
        guard isAnonymousWorkerEscalation, let startedAt else { return true }
        return startedAt <= requestedAt
    }

    /// Showing raw input requires stronger evidence than correlating a completion.
    func canShowInput(from other: AttentionTool) -> Bool {
        guard name == other.name, id == nil || other.id == nil || id == other.id else { return false }
        let (mine, theirs) = comparableDigests(with: other)
        if let mine, let theirs { return mine == theirs }
        return self == other || (id != nil && id == other.id)
    }

    private func comparableDigests(with other: AttentionTool) -> (String?, String?) {
        let toolSide = isRequest ? other : self
        let ignoreRequestKeys = isRequest != other.isRequest && !toolSide.hasRequestOnlyKeys
        return ignoreRequestKeys ? (coreDigest, other.coreDigest) : (inputDigest, other.inputDigest)
    }
}

package struct PendingAttention<Content: ToolAttentionContent>: Equatable {
    // Tool metadata can be filled in after a request opens.
    package private(set) var briefIdentity = UUID()
    // Sound admission needs to tell an open live wait from a replayed one.
    package private(set) var openedLive = false
    // Prompts sharing a queued chime carry the primary request's ID.
    package var soundClaim: UUID? = nil
    package fileprivate(set) var soundSuppressed = false
    package let agentID: String?
    package var tool: AttentionTool?
    package var attention: Content
    package var at: Date = .distantPast
    package var possibleToolIDs: Set<String>?
    /// The confirmed Codex thread that raised the request.
    package var thread: String?
    /// The directory of the permission hook, even if a later hook moves the session.
    package var permissionCwd: String?
    // A repeated escalation stays hidden until a start proves it can belong to a separate call.
    var repeatedAt: Date?
    fileprivate var repeatedOpenedLive = false

    package init(agentID: String?, tool: AttentionTool? = nil, attention: Content, at: Date = .distantPast,
                 possibleToolIDs: Set<String>? = nil, thread: String? = nil, permissionCwd: String? = nil,
                 briefIdentity: UUID? = nil, repeatedAt: Date? = nil, openedLive: Bool = false,
                 repeatedOpenedLive: Bool = false, soundClaim: UUID? = nil) {
        self.openedLive = openedLive
        self.soundClaim = soundClaim
        self.repeatedOpenedLive = repeatedOpenedLive
        if let briefIdentity { self.briefIdentity = briefIdentity }
        self.agentID = agentID
        self.tool = tool
        self.attention = attention
        self.at = at
        self.possibleToolIDs = possibleToolIDs
        self.thread = thread
        self.permissionCwd = permissionCwd
        self.repeatedAt = repeatedAt
    }

    fileprivate mutating func noteRepeat(at time: Date, openedLive: Bool) {
        guard time >= repeatedAt ?? .distantPast else { return }
        repeatedOpenedLive = openedLive || (repeatedAt == time && repeatedOpenedLive)
        repeatedAt = time
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentID == rhs.agentID && lhs.tool == rhs.tool && lhs.attention == rhs.attention &&
            lhs.at == rhs.at && lhs.possibleToolIDs == rhs.possibleToolIDs && lhs.thread == rhs.thread &&
            lhs.permissionCwd == rhs.permissionCwd && lhs.repeatedAt == rhs.repeatedAt
    }
}

extension PendingAttention: Codable where Content: Codable {
    private enum CodingKeys: String, CodingKey {
        case agentID, tool, attention, at, possibleToolIDs, thread, permissionCwd, repeatedAt
    }
}

package struct AttentionToolEvent: Equatable, Codable {
    package let agentID: String?
    package let tool: AttentionTool
    package let at: Date
    // Keep the observed start on completion receipts after their call leaves the active set.
    var startedAt: Date?
}

/// Matches tools and approvals for live sessions and across independent Codex hook writes.
package struct ToolAttentionRequests<Content: ToolAttentionContent>: Equatable {
    package var pending: [PendingAttention<Content>] = []
    package private(set) var active: [AttentionToolEvent] = []
    package private(set) var finished: [AttentionToolEvent] = []
    package var resetAt: Date = .distantPast
    private var resetByOrigin: [String?: Date] = [:]
    // Keep only the latest start per thread and origin. Older worker snapshots have no proof.
    private var threadStarts: [String: [AttentionToolEvent]]?

    private enum NotificationClear: Hashable {
        case allFrom(String?), permissionFrom(String?), mainPermission

        func clears(_ request: PendingAttention<Content>, at ts: Date) -> Bool {
            guard request.tool == nil else { return false }
            switch self {
            case .allFrom(let origin):
                return request.agentID == origin && request.at <= ts
            case .permissionFrom(let origin):
                return request.agentID == origin && request.attention.isPermission && request.at <= ts
            case .mainPermission:
                return request.agentID == nil && request.attention.isPermission && request.at < ts
            }
        }
    }

    private struct NotificationSoundEvidence: Equatable {
        // Only a replacement row needs evidence about notices it has not adopted yet.
        var cutoffs: [NotificationClear: Date]?
        static func == (lhs: Self, rhs: Self) -> Bool { true }
    }
    private var notificationSoundEvidence = NotificationSoundEvidence()

    package init() {}

    package mutating func trackNotificationSoundClears(_ enabled: Bool) {
        if !enabled {
            notificationSoundEvidence.cutoffs = nil
        } else if notificationSoundEvidence.cutoffs == nil {
            notificationSoundEvidence.cutoffs = [:]
        }
    }

    package func notificationSoundWasCleared(_ request: PendingAttention<Content>) -> Bool {
        guard request.tool == nil, let cutoffs = notificationSoundEvidence.cutoffs else { return false }
        return cutoffs.contains { rule, time in rule.clears(request, at: time) }
    }

    package mutating func apply(_ name: String, tool: AttentionTool, attention: Content?,
                                from agentID: String?, thread: String? = nil, permissionCwd: String? = nil,
                                at ts: Date, openedLive: Bool = false) -> Bool {
        // Hooks can share a timestamp. Within a tie, apply state changes in delivery order.
        guard ts >= resetTime(for: agentID) else { return false }
        if name == "PreToolUse", let thread {
            observeThreadStart(AttentionToolEvent(agentID: agentID, tool: tool, at: ts), in: thread)
        }
        if name != "PermissionRequest" { clearMainPermissionNotification(at: ts) }
        if name == "PostToolUse" || name == "PostToolUseFailure" {
            finishRequest(tool, from: agentID, at: ts)
            return true
        }
        if name == "PreToolUse" {
            guard !wasFinished(tool, from: agentID, after: ts) else { return false }
            noteToolStart(tool, from: agentID, at: ts)
            clearNotificationAttention(from: agentID, at: ts)
            if let attention { raise(attention, for: tool, from: agentID, thread: thread, at: ts, openedLive: openedLive) }
        } else if let attention {
            if tool.id == nil, attention.isPermission {
                noteAnonymousPermission(attention, for: tool, from: agentID, thread: thread,
                                        permissionCwd: permissionCwd, at: ts, openedLive: openedLive)
            } else {
                guard !wasFinished(tool, from: agentID, after: ts) else { return false }
                raise(attention, for: tool, from: agentID, thread: thread, permissionCwd: permissionCwd,
                      at: ts, openedLive: openedLive)
            }
            if let thread, let start = threadStarts?[thread]?.first(where: { $0.agentID == agentID }) {
                clearAnsweredRequests(movedOnBy: start.tool, from: agentID, thread: thread, at: start.at)
            }
        }
        return true
    }

    package func wasFinished(_ tool: AttentionTool, from agentID: String?, after ts: Date) -> Bool {
        finished.contains {
            guard $0.agentID == agentID else { return false }
            // A tied completion identifies the same call only when its ID matches.
            if let id = tool.id { return $0.tool.id == id && $0.at >= ts }
            return $0.at > ts && !tool.name.isEmpty && !$0.tool.name.isEmpty
                && tool.couldBelongToCall(startedAt: $0.startedAt, requestedAt: ts) && tool.matchesInput(of: $0.tool)
        }
    }

    package mutating func noteToolStart(_ tool: AttentionTool, from agentID: String?, at ts: Date) {
        guard let id = tool.id,
              !active.contains(where: { $0.agentID == agentID && $0.tool.id == id && $0.at > ts })
        else { return }
        active.removeAll { $0.agentID == agentID && $0.tool.id == id }
        active.append(AttentionToolEvent(agentID: agentID, tool: tool, at: ts))
        for i in pending.indices {
            let request = pending[i]
            guard request.agentID == agentID, request.at >= ts, request.attention.isPermission,
                  let signature = request.tool, signature.id == nil, signature.matchesInput(of: tool) else { continue }
            pending[i].possibleToolIDs = (request.possibleToolIDs ?? []).union([id])
        }
        recoverRepeatedEscalation(for: tool, from: agentID, startedAt: ts)
    }

    private mutating func recoverRepeatedEscalation(for tool: AttentionTool, from agentID: String?, startedAt: Date) {
        guard tool.inputDigest != nil, let index = pending.lastIndex(where: { request in
            request.agentID == agentID && request.repeatedAt.map { startedAt <= $0 } == true
                && request.tool?.name == tool.name && request.tool?.matchesInput(of: tool) == true
        }), let signature = pending[index].tool, signature.isAnonymousWorkerEscalation,
            let repeatedAt = pending[index].repeatedAt else { return }
        let request = pending[index]
        pending[index].repeatedAt = nil
        pending[index].repeatedOpenedLive = false
        guard !pending.contains(where: { $0.agentID == agentID && $0.tool == signature && $0.at == repeatedAt })
        else { return }
        noteAnonymousPermission(request.attention, for: signature, from: agentID, thread: request.thread,
                                permissionCwd: request.permissionCwd, at: repeatedAt,
                                openedLive: request.repeatedOpenedLive)
    }

    private mutating func noteAnonymousPermission(_ a: Content, for tool: AttentionTool, from agentID: String?,
                                                 thread: String?, permissionCwd: String?, at ts: Date, openedLive: Bool) {
        let candidates = active.compactMap { active -> (id: String, startedAt: Date)? in
            guard active.agentID == agentID, active.at <= ts, !tool.name.isEmpty,
                  let id = active.tool.id, tool.matchesInput(of: active.tool) else { return nil }
            return pending.contains { $0.agentID == agentID && $0.tool?.id == id } ? nil : (id, active.at)
        }
        if candidates.isEmpty {
            if !wasFinished(tool, from: agentID, after: ts) {
                raise(a, for: tool, from: agentID, thread: thread, permissionCwd: permissionCwd,
                      at: ts, openedLive: openedLive)
            }
            return
        }
        let possibleIDs = Set(candidates.map { $0.id })
        let existing = pending.filter { request in
            guard request.agentID == agentID, request.tool == tool else { return false }
            return request.possibleToolIDs != nil || candidates.contains {
                tool.couldBelongToCall(startedAt: $0.startedAt, requestedAt: request.at)
            }
        }
        let allPossibleIDs = existing.reduce(possibleIDs) { $0.union($1.possibleToolIDs ?? []) }
        guard existing.count < allPossibleIDs.count else {
            if tool.isAnonymousWorkerEscalation, !existing.contains(where: { $0.at == ts }),
               let index = pending.lastIndex(where: {
                $0.agentID == agentID && $0.tool == tool && $0.at < ts && $0.thread == thread
                    && $0.permissionCwd == permissionCwd
               }) {
                pending[index].noteRepeat(at: ts, openedLive: openedLive)
            }
            return
        }
        removePermissionNotification(from: agentID, at: ts)
        addRequest(PendingAttention(agentID: agentID, tool: tool, attention: a, at: ts, possibleToolIDs: possibleIDs,
                                    thread: thread, permissionCwd: permissionCwd, openedLive: openedLive))
    }

    package mutating func addRequest(_ request: PendingAttention<Content>) {
        let index = pending.firstIndex { $0.at > request.at } ?? pending.endIndex
        pending.insert(request, at: index)
    }

    package mutating func addRecoveredRequest(_ request: PendingAttention<Content>, suppressSound: Bool) {
        var recovered = request
        if suppressSound { recovered.soundSuppressed = true }
        addRequest(recovered)
    }

    package mutating func suppressPermissionSound(matching request: PendingAttention<Content>) -> Bool {
        // Two reducers may have handled the same hook and assigned it different request IDs.
        guard let index = pending.firstIndex(where: {
            $0.attention.isPermission && ($0.briefIdentity == request.briefIdentity ||
                ($0.agentID == request.agentID && $0.at == request.at && $0.tool == request.tool))
        }) else { return false }
        pending[index].soundSuppressed = true
        return true
    }

    package mutating func suppressSounds(where wasCleared: (PendingAttention<Content>) -> Bool) -> Bool {
        var changed = false
        for index in pending.indices {
            let request = pending[index]
            guard !request.soundSuppressed, wasCleared(request) else { continue }
            pending[index].soundSuppressed = true
            changed = true
        }
        return changed
    }

    private mutating func removePermissionNotification(from agentID: String?, at ts: Date) {
        clearNotifications(.permissionFrom(agentID), at: ts)
    }

    package func matchingRequest(_ tool: AttentionTool, from agentID: String?, through ts: Date,
                                 callStartedAt: Date? = nil) -> Int? {
        if let id = tool.id,
           let exact = pending.firstIndex(where: { $0.agentID == agentID && $0.at <= ts && $0.tool?.id == id }) {
            return exact
        }
        guard tool.id == nil || !tool.name.isEmpty else { return nil }
        let matches = pending.indices.filter { i in
            let request = pending[i]
            guard request.agentID == agentID, request.at <= ts, request.possibleToolIDs == nil,
                  let signature = request.tool,
                  signature.couldBelongToCall(startedAt: callStartedAt, requestedAt: request.at),
                  signature.id == nil || (tool.id == nil && !tool.name.isEmpty) else { return false }
            return tool.matchesInput(of: signature)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private mutating func raise(_ a: Content, for tool: AttentionTool, from agentID: String?,
                                thread: String?, permissionCwd: String? = nil, at ts: Date, openedLive: Bool) {
        removePermissionNotification(from: agentID, at: ts)
        if let index = matchingRequest(tool, from: agentID, through: .distantFuture) {
            if tool.id != nil { pending[index].tool?.id = tool.id }
            // A sparse duplicate adds no detail and must preserve any existing recovery guidance.
            if a.hasDetail, !pending[index].attention.hasDetail { pending[index].attention = a }
            return
        }
        if tool.id == nil, pending.contains(where: {
               $0.agentID == agentID && $0.tool.map { tool.matchesInput(of: $0) } == true
           }) { return }
        addRequest(PendingAttention(agentID: agentID, tool: tool, attention: a, at: ts,
                                    thread: thread, permissionCwd: permissionCwd, openedLive: openedLive))
    }

    package mutating func finishRequest(_ eventTool: AttentionTool, from agentID: String?, at ts: Date,
                                        knownStart: Date? = nil) {
        var tool = eventTool
        if tool.id == nil {
            let matches = active.filter {
                $0.agentID == agentID && $0.at <= ts && tool.matchesInput(of: $0.tool)
            }
            if matches.count == 1 { tool.id = matches.first?.tool.id }
        }
        let previous = finished.firstIndex { $0.agentID == agentID && $0.tool == tool }
        let startedAt = knownStart ?? tool.id.flatMap { id in
            active.first { $0.agentID == agentID && $0.tool.id == id && $0.at <= ts }?.at
        } ?? previous.flatMap { finished[$0].startedAt }
        if let index = matchingRequest(tool, from: agentID, through: ts, callStartedAt: startedAt) {
            pending.remove(at: index)
        }
        clearNotificationAttention(from: agentID, at: ts)
        if let id = tool.id {
            active.removeAll { $0.agentID == agentID && $0.at <= ts && $0.tool.id == id }
            resolvePossibleOwner(id, from: agentID, at: ts)
        }
        let receipt = AttentionToolEvent(agentID: agentID, tool: tool, at: ts, startedAt: startedAt)
        if let index = previous {
            if finished[index].at < ts { finished[index] = receipt }
        } else {
            finished.append(receipt)
        }
    }

    private mutating func resolvePossibleOwner(_ id: String, from agentID: String?, at ts: Date) {
        // A call that finished before a request was made cannot own it.
        for i in pending.indices.reversed() where pending[i].agentID == agentID && pending[i].at > ts
            && pending[i].possibleToolIDs?.contains(id) == true {
            pending[i].possibleToolIDs?.remove(id)
            guard pending[i].possibleToolIDs?.isEmpty == true, let signature = pending[i].tool else { continue }
            if wasFinished(signature, from: agentID, after: pending[i].at) {
                pending.remove(at: i)
            } else {
                pending[i].possibleToolIDs = nil
            }
        }
        let affected = Set(pending.compactMap { pending in
            pending.agentID == agentID && pending.at <= ts && pending.possibleToolIDs?.contains(id) == true
                ? pending.tool : nil
        })
        for signature in affected {
            let indices = pending.indices.filter {
                let p = pending[$0]
                return p.agentID == agentID && p.at <= ts && p.tool == signature && p.possibleToolIDs != nil
            }
            var remaining: Set<String> = []
            var removed: Set<Int> = []
            for index in indices {
                pending[index].possibleToolIDs?.remove(id)
                let possible = pending[index].possibleToolIDs ?? []
                if possible.isEmpty { removed.insert(index) }
                remaining.formUnion(possible)
            }
            // These prompts have identical inputs. Keep at most one prompt per possible live owner.
            let surplus = indices.count - removed.count - remaining.count
            if surplus > 0 { removed.formUnion(indices.filter { !removed.contains($0) }.suffix(surplus)) }
            for index in removed.sorted(by: >) { pending.remove(at: index) }
        }
    }

    private mutating func clearNotificationAttention(from agentID: String?, at ts: Date) {
        clearNotifications(.allFrom(agentID), at: ts)
    }

    /// Claude's permission notification can omit the subagent ID. Later tool activity clears it
    /// even when it came from a different agent.
    private mutating func clearMainPermissionNotification(at ts: Date) {
        clearNotifications(.mainPermission, at: ts)
    }

    private mutating func clearNotifications(_ rule: NotificationClear, at ts: Date) {
        if let cutoffs = notificationSoundEvidence.cutoffs {
            notificationSoundEvidence.cutoffs?[rule] = max(ts, cutoffs[rule] ?? ts)
        }
        pending.removeAll { rule.clears($0, at: ts) }
    }

    /// A later start on the same Codex thread proves it moved past its prior permission, even with the same
    /// input, unless it repeats the start of a call the request already counts as a possible owner.
    private mutating func clearAnsweredRequests(movedOnBy tool: AttentionTool, from agentID: String?,
                                                thread: String, at ts: Date) {
        pending.removeAll { request in
            request.agentID == agentID && request.thread == thread && request.at < ts
                && request.attention.isPermission
                && (!Self.isSameCall(request, as: tool) || request.possibleToolIDs == nil
                    && request.tool?.couldBelongToCall(startedAt: ts, requestedAt: request.at) == false)
        }
    }

    /// Missing call identity is ambiguous. Keep the request if the new tool could still be its call.
    private static func isSameCall(_ request: PendingAttention<Content>, as tool: AttentionTool) -> Bool {
        guard let asked = request.tool else { return true }
        if let id = tool.id {
            if asked.id == id || request.possibleToolIDs?.contains(id) == true { return true }
            if asked.id != nil || request.possibleToolIDs != nil { return false }
        }
        return tool.matchesInput(of: asked)
    }

    private mutating func observeThreadStart(_ event: AttentionToolEvent, in thread: String) {
        guard event.at >= resetTime(for: event.agentID) else { return }
        var starts = threadStarts?[thread] ?? []
        if let index = starts.firstIndex(where: { $0.agentID == event.agentID }) {
            if starts[index].at <= event.at { starts[index] = event }
        } else {
            starts.append(event)
        }
        if threadStarts == nil { threadStarts = [:] }
        threadStarts?[thread] = starts
        clearAnsweredRequests(movedOnBy: event.tool, from: event.agentID, thread: thread, at: event.at)
    }

    private mutating func mergeThreadStarts(_ starts: [String: [AttentionToolEvent]]?) {
        for (thread, events) in starts ?? [:] {
            for event in events { observeThreadStart(event, in: thread) }
        }
    }

    private mutating func removeThreadStarts(where shouldRemove: (AttentionToolEvent) -> Bool) {
        let kept = threadStarts?.mapValues { $0.filter { !shouldRemove($0) } }.filter { !$0.value.isEmpty }
        threadStarts = kept?.isEmpty == false ? kept : nil
    }

    package func resetTime(for agentID: String?) -> Date {
        max(resetAt, resetByOrigin[agentID] ?? .distantPast)
    }

    package mutating func resetAttention(at ts: Date) {
        resetAt = max(resetAt, ts)
        resetByOrigin = resetByOrigin.filter { $0.value > ts }
        pending.removeAll { $0.at <= ts }
        active.removeAll { $0.at <= ts }
        finished.removeAll { $0.at <= ts }
        removeThreadStarts { $0.at <= ts }
    }

    package mutating func clearRequests(from agentID: String?, at ts: Date) {
        guard ts >= resetTime(for: agentID) else { return }
        resetByOrigin[agentID] = ts
        pending.removeAll { $0.agentID == agentID && $0.at <= ts }
        active.removeAll { $0.agentID == agentID && $0.at <= ts }
        finished.removeAll { $0.agentID == agentID && $0.at <= ts }
        removeThreadStarts { $0.agentID == agentID && $0.at <= ts }
    }

    /// Move fallback state to the dedicated worker once its rollout becomes verifiable.
    package mutating func extractRequests(from agentID: String, thread: String?) -> Self {
        var moved = Self()
        moved.resetAt = resetAt
        moved.resetByOrigin[nil] = resetByOrigin.removeValue(forKey: agentID)
        moved.pending = pending.filter { $0.agentID == agentID }.map { request in
            PendingAttention(agentID: nil, tool: request.tool, attention: request.attention, at: request.at,
                             possibleToolIDs: request.possibleToolIDs, thread: request.thread == agentID ? thread : nil,
                             permissionCwd: request.permissionCwd, briefIdentity: request.briefIdentity,
                             repeatedAt: request.repeatedAt, openedLive: request.openedLive,
                             repeatedOpenedLive: request.repeatedOpenedLive, soundClaim: request.soundClaim)
        }
        func takeEvents(_ events: [AttentionToolEvent]) -> [AttentionToolEvent] {
            events.filter { $0.agentID == agentID }.map {
                AttentionToolEvent(agentID: nil, tool: $0.tool, at: $0.at, startedAt: $0.startedAt)
            }
        }
        moved.active = takeEvents(active)
        moved.finished = takeEvents(finished)
        if let thread, let starts = threadStarts?[agentID] { moved.threadStarts = [thread: takeEvents(starts)] }
        pending.removeAll { $0.agentID == agentID }
        active.removeAll { $0.agentID == agentID }
        finished.removeAll { $0.agentID == agentID }
        removeThreadStarts { $0.agentID == agentID }
        return moved
    }

    package mutating func restoreWorker<Stored>(_ saved: ToolAttentionRequests<Stored>, after cutoff: Date,
                                                present: (AttentionTool, Stored) -> Content) {
        var recovered = saved
        recovered.resetAttention(at: cutoff)
        let liveReset = resetTime(for: nil)
        if liveReset > recovered.resetTime(for: nil) { recovered.clearRequests(from: nil, at: liveReset) }
        recovered.mergeWorkerCompletions(finished)
        recovered.mergeThreadStarts(threadStarts)

        let savedReset = saved.resetTime(for: nil)
        if savedReset > max(liveReset, cutoff) { clearRequests(from: nil, at: savedReset) }
        mergeWorkerCompletions(recovered.finished)
        mergeThreadStarts(recovered.threadStarts)
        for event in recovered.active where event.at >= resetTime(for: nil) {
            guard !wasFinished(event.tool, from: nil, after: event.at) else { continue }
            noteToolStart(event.tool, from: nil, at: event.at)
        }

        var unmatched = pending
        for request in recovered.pending {
            guard let tool = request.tool else { continue }
            let attention = present(tool, request.attention)
            if let index = unmatched.firstIndex(where: { $0.tool == tool && $0.at == request.at }) {
                let existing = unmatched.remove(at: index)
                if let index = pending.firstIndex(of: existing) {
                    if attention.hasDetail, !existing.attention.hasDetail { pending[index].attention = attention }
                    pending[index].soundClaim = existing.soundClaim ?? request.soundClaim
                    if let repeatedAt = request.repeatedAt {
                        pending[index].noteRepeat(at: repeatedAt, openedLive: request.repeatedOpenedLive)
                    }
                }
                continue
            }
            // Multiple anonymous prompts can have the same input when several calls are active.
            if request.possibleToolIDs == nil,
               matchingRequest(tool, from: nil, through: .distantFuture) != nil { continue }
            addRequest(PendingAttention(agentID: nil, tool: tool, attention: attention, at: request.at,
                                        possibleToolIDs: request.possibleToolIDs, thread: request.thread,
                                        permissionCwd: request.permissionCwd,
                                        briefIdentity: request.briefIdentity, repeatedAt: request.repeatedAt,
                                        openedLive: request.openedLive, repeatedOpenedLive: request.repeatedOpenedLive,
                                        soundClaim: request.soundClaim))
        }
    }

    private mutating func mergeWorkerCompletions(_ receipts: [AttentionToolEvent]) {
        let reset = resetTime(for: nil)
        if pending.isEmpty, active.isEmpty, finished.isEmpty {
            // A fresh worker can adopt reduced receipts without matching each one against the others.
            finished = receipts.filter { $0.at >= reset }
            return
        }
        for receipt in receipts.sorted(by: { $0.at < $1.at }) where receipt.at >= reset {
            guard !finished.contains(where: { $0.tool == receipt.tool && $0.at >= receipt.at }) else { continue }
            finishRequest(receipt.tool, from: nil, at: receipt.at, knownStart: receipt.startedAt)
        }
    }

    func isWorkerState(through time: Date) -> Bool {
        resetByOrigin.keys.allSatisfy { $0 == nil } && resetTime(for: nil) <= time
            && pending.allSatisfy { request in
                guard request.agentID == nil, let tool = request.tool, request.at <= time else { return false }
                guard let repeatedAt = request.repeatedAt else { return true }
                return tool.isAnonymousWorkerEscalation && request.attention.isPermission
                    && request.at < repeatedAt && repeatedAt <= time
            }
            && active.allSatisfy { $0.agentID == nil && $0.at <= time }
            && finished.allSatisfy { $0.agentID == nil && ($0.startedAt ?? .distantPast) <= $0.at && $0.at <= time }
            && (threadStarts?.values.allSatisfy { starts in
                starts.allSatisfy { $0.agentID == nil && $0.at <= time }
            } ?? true)
    }
}

extension ToolAttentionRequests: Codable where Content: Codable {
    private enum CodingKeys: String, CodingKey {
        case pending, active, finished, resetAt, resetByOrigin, threadStarts
    }
}

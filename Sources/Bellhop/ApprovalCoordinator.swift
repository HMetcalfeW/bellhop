import BellhopSupport
import Foundation
import Observation

// The approval path: one waiting hook, two channels that may answer it. The phone channel sends the request
// encrypted to the paired phone and takes a signed reply (docs/remote/PROTOCOL.md). The local channel lists
// it for the island, which answers through `decideLocally`.
//
// It never opens the Keychain: the record, keys and transport come from `PhoneNotifications.approvalLink`,
// read again for every use. Nothing here allows by default. A waiter gets `.allow` or `.deny` only for a
// verified reply to its own request id or for `decideLocally` on a request in the local list. Every other end
// (timeout, error, flood, too many bad signatures, record change, expiry, the waiter leaving, the session
// moving on) closes it with `nil`, exactly once, unless only the phone channel ended and the island still
// holds it. A reply that fails verification (an unknown id or a replay, say) never allows or denies.

/// True when Bellhop wants approval requests and could not open their socket. The coordinator writes it and
/// the Hooks page reads it. The running app passes `app`. A coordinator creates its own unless it is passed one.
@Observable
final class ApprovalSocketStatus {
    static let app = ApprovalSocketStatus()
    var failed: Bool

    init(failed: Bool = false) { self.failed = failed }
}

@MainActor
final class ApprovalCoordinator {
    static let openTimeout: TimeInterval = 5
    static let linger: TimeInterval = 30
    static let floodBlock: TimeInterval = 300
    static let maxLine = DecisionWire.requestLineCap
    /// The agents Bellhop can hold a decision for: those whose descriptor declares approval timing.
    private static let agents = AgentDescriptor.all.filter { $0.approvalTiming != nil }.map(\.id.rawValue)
    /// How often a Codex request on the phone channel asks whether the user is back.
    static let presencePoll: TimeInterval = 2

    /// What identifies one waiter from the moment its line parses, before either channel sees it.
    private struct Facts {
        let rid: String
        let agent: String
        let sessionID: String
        let agentID: String?
        /// Codex workers can share a session id and omit `agent_id`.
        let legacyThread: String?
        let tool: String
        /// SHA-256 of the whole input; nil for an oversize request, which carries none.
        let digest: String?
        /// The same without `description`, which Codex adds to a request and its tool event omits.
        let matchDigest: String?
        let exp: Int
        let deadline: TimeInterval
    }

    private final class Waiter {
        let finish: (ReplyDecision?) -> Void
        var done = false
        /// Holds a rate-limiter slot, from the moment the phone channel admits it.
        var admitted = false
        /// Set once the waiter is in `waiters`, by either channel.
        var rid: String?
        var facts: Facts!
        /// The request in the island's list, while the local channel holds the waiter.
        var local: LocalRequest?
        /// The request is waiting in the pending table: the phone channel holds the waiter.
        var phone = false
        var started: TimeInterval = 0
        var timer: Task<Void, Never>?

        init(finish: @escaping (ReplyDecision?) -> Void) { self.finish = finish }
    }

    private struct Parsed {
        let agent: String
        let timing: DecisionWire.Timing
        let sessionID: String
        let agentID: String?
        let transcriptPath: String?
        let cwd: String
        let mode: String
        let tool: String
        let toolInput: [String: Any]?
        let oversize: Bool
        /// The request has a `turn_id`, which Codex sends and Claude Code does not. A Codex session
        /// running hooks imported from Claude Code asks as `claude`, so the label alone cannot tell.
        let hasTurnID: Bool
    }

    /// What the policy found out about one request. It touches the file system, so it is computed
    /// off the main queue; `place` is the name of the project folder the policy screened.
    struct Checked {
        let verdict: Eligibility
        let place: String
        let title: String
    }

    typealias Check = @Sendable (ApprovalRequest, ApprovalPolicyConfig, Bool) -> Checked

    /// The inputs of one check and everything needed to carry on once it is back on the main queue.
    /// It crosses queues once each way and is read by one side at a time.
    private final class Pending: @unchecked Sendable {
        let waiter: Waiter
        let parsed: Parsed
        let bucket: String
        let request: ApprovalRequest
        let config: ApprovalPolicyConfig
        let away: Bool

        init(waiter: Waiter, parsed: Parsed, bucket: String, request: ApprovalRequest,
             config: ApprovalPolicyConfig, away: Bool) {
            self.waiter = waiter
            self.parsed = parsed
            self.bucket = bucket
            self.request = request
            self.config = config
            self.away = away
        }
    }

    /// `realpath`, `readlink` and `stat` on agent-supplied paths can block on a slow or hung
    /// mount, and the main queue also serves every reply and the UI.
    private static let checkQueue = DispatchQueue(
        label: "bellhop.approval.policy", qos: .userInitiated, attributes: .concurrent)

    /// Checks allowed to run at once. A check stuck on a hung mount keeps its slot and its thread
    /// until it returns, so without a cap they would pile up blocked threads.
    static let maxChecks = 4

    private let notifications: PhoneNotifications
    private let presence: PresenceSource
    private let clock: RelayClock
    private let sleep: (TimeInterval) async throws -> Void
    private let randomBytes: (Int) -> Data
    private let title: (String) -> String
    private let audit: (RelayAuditEntry) -> Void
    private let setListening: (Bool) -> Bool
    let socketStatus: ApprovalSocketStatus
    private let local: (String) -> Bool
    private let sessionKnown: (String, String) -> Bool
    private let onLocalChange: ([LocalRequest]) -> Void
    private let onLocalDecision: (LocalRequest, ReplyDecision) -> Void
    private let limiter: RateLimiter
    private let check: Check

    private var table = ApprovalPending()
    private var waiters: [String: Waiter] = [:]
    /// Every waiter that has not ended, oldest first, whichever channel holds it (or none yet).
    private var live: [Waiter] = []
    /// Waiters whose eligibility check is still running. The entry marks the phone channel as holding
    /// the waiter (`holdsPhone`), and removing it drops the check's result.
    private var checking: [ObjectIdentifier: Waiter] = [:]
    /// Checks started and not yet returned, whether or not their waiter is still there. Main queue only.
    private var checksInFlight = 0
    private var awaitingOpen: [String: String] = [:]
    private var lastConfig: RelayConfig?
    private var armed = false
    private var listening = false
    private var lastLocal: [String: Bool] = [:]
    private var presenceTask: Task<Void, Never>?
    private var lastAway = false

    private var streamGeneration: UUID?
    private var streamOpen = false
    private var streamTask: Task<Void, Never>?
    private var openTimer: Task<Void, Never>?
    private var lingerTask: Task<Void, Never>?

    init(notifications: PhoneNotifications, presence: PresenceSource, clock: RelayClock,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         randomBytes: @escaping (Int) -> Data = ApprovalCoordinator.systemRandom,
         title: @escaping (String) -> String,
         audit: @escaping (RelayAuditEntry) -> Void,
         setListening: @escaping (Bool) -> Bool,
         socketStatus: ApprovalSocketStatus = ApprovalSocketStatus(),
         local: @escaping (String) -> Bool = { _ in false },
         sessionKnown: @escaping (String, String) -> Bool = { _, _ in false },
         onLocalChange: @escaping ([LocalRequest]) -> Void = { _ in },
         onLocalDecision: @escaping (LocalRequest, ReplyDecision) -> Void = { _, _ in },
         check: @escaping Check = ApprovalCoordinator.systemCheck) {
        self.check = check
        self.local = local
        self.sessionKnown = sessionKnown
        self.onLocalChange = onLocalChange
        self.onLocalDecision = onLocalDecision
        self.notifications = notifications
        self.presence = presence
        self.clock = clock
        self.sleep = sleep
        self.randomBytes = randomBytes
        self.title = title
        self.audit = audit
        self.setListening = setListening
        self.socketStatus = socketStatus
        limiter = RateLimiter(clock: clock)
        for agent in Self.agents { lastLocal[agent] = local(agent) }
    }

    deinit {
        presenceTask?.cancel()
        streamTask?.cancel()
        openTimer?.cancel()
        lingerTask?.cancel()
    }

    nonisolated static let systemCheck: Check = screening(resolve: ApprovalPolicy.resolvePath)

    /// The check over a path resolver, so a test can see every lookup the screening makes.
    nonisolated static func screening(resolve: @escaping (String) -> String?) -> Check {
        { request, config, away in
            let screened = ApprovalPolicy.screen(request: request, config: config, away: away, resolve: resolve)
            guard case .eligible = screened.verdict else {
                return Checked(verdict: screened.verdict, place: "", title: "")
            }
            guard let place = screened.place, let title = screened.title else {
                return Checked(verdict: .no(.badCwd), place: "", title: "")
            }
            return Checked(verdict: screened.verdict, place: place, title: title)
        }
    }

    nonisolated static func systemRandom(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// Works out whether approval is armed and starts following the record. Call once, after the
    /// server that `setListening` drives exists. Calling it again only re-reads the record.
    func start() {
        notifications.onApprovalLinkChange = { [weak self] in self?.linkChanged() }
        linkChanged()
    }

    // MARK: - One request

    /// Takes one waiter's request line. `finish` is called exactly once: with a decision only for
    /// a verified reply to this request or `decideLocally`, otherwise with `nil`. The returned
    /// closure is for the server's "the waiter went away" signal and must be called on the main queue.
    func receive(_ line: Data, finish: @escaping (ReplyDecision?) -> Void) -> () -> Void {
        let waiter = Waiter(finish: finish)
        begin(line, waiter)
        return { [weak self, weak waiter] in
            MainActor.assumeIsolated {
                guard let self, let waiter else { return }
                self.waiterGone(waiter)
            }
        }
    }

    /// Requests registered and not yet ended. For tests.
    var waitingCount: Int { waiters.count }

    /// Eligibility checks that have not returned or been abandoned. For tests.
    var checkingCount: Int { checking.count }

    /// Whether the presence poll for Codex requests on the phone channel is running. For tests.
    var presencePolling: Bool { presenceTask != nil }

    /// The requests the island may answer, oldest first.
    var localRequests: [LocalRequest] { live.compactMap(\.local) }

    /// Both channels see the waiter with the same id and deadline. The local channel takes it or passes
    /// at once. The phone channel's check runs off the main queue, then `checked` continues on the main queue.
    /// The waiter is in `checking` meanwhile, so `endPhone` reaches it and a late result is dropped.
    private func begin(_ line: Data, _ waiter: Waiter) {
        guard let parsed = Self.parse(line) else { return conclude(waiter, nil) }
        waiter.facts = makeFacts(parsed)
        live.append(waiter)
        let local = offerLocally(parsed, waiter)
        // The island's callback may already have answered it.
        guard !waiter.done else { return }
        let phone = offerToPhone(parsed, waiter)
        if !local && !phone { conclude(waiter, nil) }
    }

    private func makeFacts(_ parsed: Parsed) -> Facts {
        let lifetime = parsed.timing.expiry
        let matching = parsed.toolInput.map { $0.filter { $0.key != "description" } }
        let legacyThread = parsed.agent == AgentID.codex.rawValue && parsed.tool == "Bash" && parsed.agentID == nil
            ? CodexWorkerAttention.legacyThreadKey(for: parsed.transcriptPath) : nil
        return Facts(
            rid: Base64URL.encode(randomBytes(16)), agent: parsed.agent, sessionID: parsed.sessionID,
            agentID: parsed.agentID, legacyThread: legacyThread, tool: parsed.tool,
            digest: parsed.toolInput.flatMap { canonicalDigest($0) },
            matchDigest: matching.flatMap { canonicalDigest($0) },
            exp: Int(clock.now.timeIntervalSince1970) + lifetime, deadline: clock.uptime + TimeInterval(lifetime))
    }

    // MARK: - The phone channel

    /// Whether the phone channel took the waiter, or has its check running.
    private func offerToPhone(_ parsed: Parsed, _ waiter: Waiter) -> Bool {
        guard let link = notifications.approvalLink else { return false }
        let bucket = waiter.facts.agent
        guard checksInFlight < Self.maxChecks else {
            skipped(bucket, parsed, "busy")
            return false
        }
        let away = presence.isAway(threshold: TimeInterval(max(1, link.config.awayMinutes)) * 60)
        let request = ApprovalRequest(
            agent: parsed.agent, sessionId: parsed.sessionID, cwd: parsed.cwd, permissionMode: parsed.mode,
            toolName: parsed.tool, toolInput: parsed.toolInput, oversize: parsed.oversize,
            title: title(parsed.sessionID))
        let pending = Pending(waiter: waiter, parsed: parsed, bucket: bucket, request: request,
                              config: ApprovalPolicyConfig(link.config), away: away)
        checking[ObjectIdentifier(waiter)] = waiter
        checksInFlight += 1
        let check = self.check
        Self.checkQueue.async { [weak self] in
            let result = check(pending.request, pending.config, pending.away)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // The slot frees when the check returns, not when its waiter leaves.
                    self?.checksInFlight -= 1
                    self?.checked(result, pending)
                }
            }
        }
        return true
    }

    private func checked(_ result: Checked, _ pending: Pending) {
        let waiter = pending.waiter
        // The waiter ended, or the phone channel gave it up (the record changed or the reply stream ended,
        // say), while the check ran.
        guard checking[ObjectIdentifier(waiter)] != nil, !waiter.done else { return }
        checking[ObjectIdentifier(waiter)] = nil
        // The expiry timer is armed once, by whichever channel registered first. If it fired while
        // the check ran (the island let go meanwhile), nothing would expire an entry added now.
        guard clock.uptime < waiter.facts.deadline else {
            if waiter.local == nil { log(.expired, rid: waiter.facts.rid, waiter: waiter) }
            return phoneDeclined(waiter)
        }
        let request = pending.parsed
        let bucket = pending.bucket
        guard let link = notifications.approvalLink else { return phoneDeclined(waiter) }
        guard case .eligible(let category, let show) = result.verdict else {
            if case .no(let reason) = result.verdict { skipped(bucket, request, reason.rawValue) }
            return phoneDeclined(waiter)
        }
        if let refusal = limiter.admitApproval(session: request.sessionID) {
            skipped(bucket, request, refusal.rawValue, category: category)
            return phoneDeclined(waiter)
        }
        waiter.admitted = true
        guard let sealed = seal(request, bucket: bucket, category: category, show: show, screened: result,
                                link: link, waiter: waiter)
        else { return phoneDeclined(waiter) }
        register(sealed, bucket: bucket, request: request, category: category, link: link, waiter: waiter)
    }

    private struct Sealed {
        let rid: String
        let box: String
        let pending: PendingRequest
    }

    /// A throw (over 2,600 bytes, say) means the phone never gets the request.
    private func seal(_ request: Parsed, bucket: String, category: ApprovalCategory, show: String, screened: Checked,
                      link: ApprovalLink, waiter: Waiter) -> Sealed? {
        guard let input = request.toolInput, let digest = canonicalDigest(input) else { return nil }
        let facts = waiter.facts!
        let detail = RequestDetail(rid: facts.rid, sid: request.sessionID, agent: SoundAgent.label(bucket),
                                   title: screened.title, place: screened.place,
                                   tool: request.tool, cat: category.rawValue, show: show, digest: digest, exp: facts.exp)
        guard let sealed = try? detail.sealed(keys: link.keys) else {
            skipped(bucket, request, IneligibleReason.tooLarge.rawValue, category: category)
            return nil
        }
        let pending = PendingRequest(rid: facts.rid, sid: request.sessionID, digest: digest, exp: facts.exp,
                                     ct: sealed.ct, deadline: facts.deadline)
        return Sealed(rid: facts.rid, box: sealed.box, pending: pending)
    }

    /// The entry, its expiry timer, the reply stream, then the detail and the alert.
    private func register(_ sealed: Sealed, bucket: String, request: Parsed, category: ApprovalCategory,
                          link: ApprovalLink, waiter: Waiter) {
        let info = ApprovalPending.Info(agent: bucket, tool: request.tool, category: category.rawValue)
        // Another waiter may hold this id without a table entry (a local-only one).
        guard waiters[sealed.rid] == nil || waiters[sealed.rid] === waiter,
              table.insert(sealed.pending, info: info) else { return phoneDeclined(waiter) }
        waiter.phone = true
        waiter.started = clock.uptime
        track(waiter)
        lingerTask?.cancel()
        ensureStream(link)
        if streamOpen {
            publishRequest(rid: sealed.rid, box: sealed.box)
        } else {
            awaitingOpen[sealed.rid] = sealed.box
        }
        if bucket == "codex" { ensurePresencePoll() }
    }

    /// The detail, then the alert, then the audit entry. Each step checks that the request is still waiting.
    private func publishRequest(rid: String, box: String) {
        Task { [weak self] in await self?.publishDetailAndAlert(rid: rid, box: box) }
    }

    private func publishDetailAndAlert(rid: String, box: String) async {
        guard table.isWaiting(rid), let link = notifications.approvalLink else { return }
        do {
            try await link.transport.publish(topic: link.keys.dataTopic, json: ["message": box])
        } catch {
            return fail(rid)
        }
        guard table.isWaiting(rid), let sid = table.request(rid)?.sid, let bucket = table.info(rid)?.agent else { return }
        let sent = await notifications.sendApprovalAlert(sessionID: sid, bucket: bucket, requestID: rid)
        guard table.isWaiting(rid) else { return }
        guard sent else { return fail(rid) }
        log(.approvalRequested, rid: rid)
    }

    /// A publish failed: the phone has no request to answer.
    private func fail(_ rid: String) {
        guard table.isWaiting(rid) else { return }
        log(.relayError, rid: rid, reason: "publish_failed")
        declinePhone(rid)
    }

    // MARK: - The local channel

    private func offerLocally(_ parsed: Parsed, _ waiter: Waiter) -> Bool {
        let facts = waiter.facts!
        guard local(facts.agent) else { return false }
        let waitingInSession = live.filter {
            $0.local != nil && $0.facts.agent == facts.agent && $0.facts.sessionID == facts.sessionID
        }.count
        if let reason = LocalApprovalRules.refusal(
            tool: facts.tool, sessionKnown: sessionKnown(facts.agent, facts.sessionID),
            waitingInSession: waitingInSession) {
            audit(.init(.approvalSkipped, agent: facts.agent, sid: String(facts.sessionID.prefix(8)),
                        rid: facts.rid, tool: facts.tool, reason: reason))
            return false
        }
        guard waiters[facts.rid] == nil, table.request(facts.rid) == nil else { return false }
        waiter.local = LocalRequest(
            id: facts.rid, agent: facts.agent, sessionID: facts.sessionID, agentID: facts.agentID,
            transcriptPath: parsed.transcriptPath, tool: facts.tool, cwd: parsed.cwd,
            detail: ApprovalDetail.render(tool: parsed.tool, input: parsed.toolInput, cwd: parsed.cwd,
                                          oversize: parsed.oversize,
                                          agent: parsed.hasTurnID ? nil : AgentID(rawValue: parsed.agent)),
            offeredAt: clock.uptime, inputDigest: facts.digest)
        track(waiter)
        log(.localOffered, rid: facts.rid, waiter: waiter)
        onLocalChange(localRequests)
        return true
    }

    /// The island's answer for a request in the local list. False, and nothing finishes, when the
    /// id is not in the list or the request cannot be allowed (it was not shown whole).
    @discardableResult
    func decideLocally(_ id: String, _ decision: ReplyDecision) -> Bool {
        guard let waiter = waiters[id], !waiter.done, let request = waiter.local else { return false }
        if decision == .allow && !request.canAllow { return false }
        log(.localDecision, rid: id, waiter: waiter, decision: decision.rawValue,
            ms: Int((clock.uptime - request.offeredAt) * 1000))
        conclude(waiter, decision)
        onLocalDecision(request, decision)
        return true
    }

    /// The user went to the terminal: every waiting request of that session, for either agent,
    /// goes back to the agent's own prompt with no decision.
    func handBack(sessionID: String) {
        for waiter in live where waiter.facts.sessionID == sessionID { endUnanswered(waiter, "handed_back") }
    }

    /// Call whenever either agent's switch may have changed. An agent switched off loses its local channel,
    /// and whether to listen is decided again.
    func localSettingChanged() {
        for agent in Self.agents {
            let now = local(agent)
            guard now != lastLocal[agent] else { continue }
            lastLocal[agent] = now
            audit(.init(now ? .localOn : .localOff, agent: agent))
            if !now { closeLocal(agent: agent) }
        }
        updateListening()
    }

    /// Closes only the local channel of that agent's waiters; the phone channel keeps any it holds.
    private func closeLocal(agent: String) {
        var changed = false
        for waiter in live where waiter.local != nil && waiter.facts.agent == agent {
            log(.localAnswer, rid: waiter.facts.rid, waiter: waiter, reason: "switched_off")
            waiter.local = nil
            changed = true
            if !holdsPhone(waiter) { conclude(waiter, nil) }
        }
        if changed { onLocalChange(localRequests) }
    }

    // MARK: - End conditions

    /// A session event the fast path forwarded. It ends waiting requests the event shows were
    /// answered or abandoned, for both channels.
    func sessionMoved(agent: String, sessionID: String, agentID: String?, event: String, tool: String?,
                      input: [String: Any]?, transcriptPath: String? = nil) {
        let session = live.filter { $0.facts.agent == agent && $0.facts.sessionID == sessionID }
        switch event {
        case "PostToolUse", "PostToolUseFailure":
            guard let tool else { return }
            let same = session.filter { $0.facts.agentID == agentID && $0.facts.tool == tool }
            let wanted = input.flatMap { canonicalDigest($0.filter { $0.key != "description" }) }
            if agent == AgentID.codex.rawValue, tool == "Bash" {
                // A parallel command can finish while another still needs permission. The event hook
                // clips long commands, and an oversize waiter may have omitted this very command.
                guard let command = input?["command"] as? String, !command.isEmpty,
                      !HookDialect.isClippedToolInputString(command), let wanted else { return }
                let thread = agentID == nil ? CodexWorkerAttention.legacyThreadKey(for: transcriptPath) : nil
                let possible = same.filter {
                    let requestThread = $0.facts.legacyThread
                    return (requestThread == nil || thread == nil || requestThread == thread)
                        && ($0.facts.matchDigest == nil || $0.facts.matchDigest == wanted)
                }
                guard possible.count == 1, let hit = possible.first,
                      hit.facts.legacyThread == thread, hit.facts.matchDigest == wanted else { return }
                endUnanswered(hit, "session_moved")
            } else if let hit = wanted.flatMap({ wanted in same.first { $0.facts.matchDigest == wanted } }) ?? same.first {
                endUnanswered(hit, "session_moved")
            }
        case "Stop", "StopFailure", "Interrupt", "UserPromptSubmit", "SessionEnd":
            for waiter in session { endUnanswered(waiter, "session_moved") }
        case "SubagentStop":
            guard let agentID else { return }
            for waiter in session where waiter.facts.agentID == agentID { endUnanswered(waiter, "session_moved") }
        default:
            return
        }
    }

    /// A waiter ends with no decision and the reason is written first, while its facts are known.
    private func endUnanswered(_ waiter: Waiter, _ reason: String) {
        guard !waiter.done else { return }
        log(.localAnswer, rid: waiter.facts.rid, waiter: waiter, reason: reason)
        conclude(waiter, nil)
    }

    // MARK: - Ends

    /// Ends one request by id on both channels, whether or not a waiter still holds it.
    private func end(_ rid: String, _ decision: ReplyDecision?) {
        table.cancel(rid)
        awaitingOpen[rid] = nil
        guard let waiter = waiters[rid] else { return }
        conclude(waiter, decision)
    }

    /// The only route to a waiter's `finish`.
    private func conclude(_ waiter: Waiter, _ decision: ReplyDecision?) {
        guard !waiter.done else { return }
        waiter.done = true
        waiter.timer?.cancel()
        waiter.timer = nil
        let wasLocal = waiter.local != nil
        closePhone(waiter)
        waiter.local = nil
        live.removeAll { $0 === waiter }
        if let rid = waiter.rid, waiters[rid] === waiter { waiters[rid] = nil }
        waiter.finish(decision)
        if wasLocal { onLocalChange(localRequests) }
        settleIdle()
    }

    private func holdsPhone(_ waiter: Waiter) -> Bool {
        waiter.phone || checking[ObjectIdentifier(waiter)] != nil
    }

    /// Closes the phone channel of one waiter. Its entry is consumed at once, so a signed reply
    /// that arrives later is late and decides nothing, even while the island still holds the waiter.
    private func closePhone(_ waiter: Waiter) {
        checking[ObjectIdentifier(waiter)] = nil
        if waiter.phone {
            table.cancel(waiter.facts.rid)
            awaitingOpen[waiter.facts.rid] = nil
        }
        waiter.phone = false
        if waiter.admitted {
            waiter.admitted = false
            limiter.finishApproval()
        }
    }

    /// The phone channel is done with the waiter and gave no decision. The waiter ends unless the
    /// island holds it.
    private func phoneDeclined(_ waiter: Waiter) {
        closePhone(waiter)
        if waiter.local == nil {
            conclude(waiter, nil)
        } else {
            settleIdle()
        }
    }

    private func declinePhone(_ rid: String) {
        guard let waiter = waiters[rid] else {
            table.cancel(rid)
            awaitingOpen[rid] = nil
            return
        }
        phoneDeclined(waiter)
    }

    /// Puts a registered waiter in `waiters` and starts its one expiry timer.
    private func track(_ waiter: Waiter) {
        waiter.rid = waiter.facts.rid
        waiters[waiter.facts.rid] = waiter
        guard waiter.timer == nil else { return }
        let deadline = waiter.facts.deadline
        waiter.timer = Task { [weak self] in await self?.expiryTimer(deadline) }
    }

    private func waiterGone(_ waiter: Waiter) {
        guard !waiter.done else { return }
        // Still being checked: nothing was published yet, so it just ends, and the check's result is dropped.
        guard let rid = waiter.rid else { return conclude(waiter, nil) }
        log(.localAnswer, rid: rid, waiter: waiter, reason: "waiter_gone")
        end(rid, nil)
    }

    private func expiryTimer(_ deadline: TimeInterval) async {
        guard await sleepUntil(deadline) else { return }
        expireDue()
    }

    private func expireDue() {
        for rid in table.expire(at: clock.uptime) {
            log(.expired, rid: rid)
            end(rid, nil)
        }
        // A waiter only the island holds has no table entry to expire.
        for waiter in live where waiter.local != nil && clock.uptime >= waiter.facts.deadline {
            log(.expired, rid: waiter.facts.rid, waiter: waiter)
            conclude(waiter, nil)
        }
    }

    /// The phone channel of every waiter closes and the stream and table go. A waiter the island
    /// holds stays.
    private func endPhone() {
        for waiter in live where holdsPhone(waiter) { phoneDeclined(waiter) }
        table.removeAll()
        awaitingOpen.removeAll()
        closeStream()
    }

    // MARK: - Presence

    private var hasCodexOnPhone: Bool { live.contains { $0.facts.agent == "codex" && $0.phone } }

    /// `PresenceSource` only answers `isAway`, so the coordinator asks again while a Codex request
    /// is on the phone. Codex hides its own prompt while a hook waits, so a user back at the Mac
    /// would otherwise watch a prompt that is not there.
    private func ensurePresencePoll() {
        guard presenceTask == nil, hasCodexOnPhone, let link = notifications.approvalLink else { return }
        lastAway = isAway(link)
        presenceTask = Task { [weak self] in await self?.pollPresence() }
    }

    private func isAway(_ link: ApprovalLink) -> Bool {
        presence.isAway(threshold: TimeInterval(max(1, link.config.awayMinutes)) * 60)
    }

    private func pollPresence() async {
        while hasCodexOnPhone {
            guard await sleepUntil(clock.uptime + Self.presencePoll) else { break }
            guard hasCodexOnPhone, let link = notifications.approvalLink else { break }
            let away = isAway(link)
            defer { lastAway = away }
            guard lastAway, !away else { continue }
            for waiter in live where waiter.facts.agent == "codex" && waiter.phone {
                log(.localAnswer, rid: waiter.facts.rid, waiter: waiter, reason: "returned")
                phoneDeclined(waiter)
            }
        }
        presenceTask = nil
    }

    // MARK: - The reply stream

    private func ensureStream(_ link: ApprovalLink) {
        guard streamTask == nil else { return }
        let generation = UUID()
        streamGeneration = generation
        streamOpen = false
        let lines = link.transport.stream(topic: link.keys.replyTopic, since: "30s")
        streamTask = Task { [weak self] in
            do {
                for try await line in lines {
                    guard let self, self.streamGeneration == generation else { return }
                    self.streamLine(line)
                }
                self?.streamFinished(generation)
            } catch {
                self?.streamFinished(generation)
            }
        }
        let openDeadline = clock.uptime + Self.openTimeout
        openTimer = Task { [weak self] in await self?.openCheck(generation, by: openDeadline) }
    }

    private func openCheck(_ generation: UUID, by deadline: TimeInterval) async {
        guard await sleepUntil(deadline) else { return }
        guard streamGeneration == generation, !streamOpen else { return }
        for rid in table.waitingRids { log(.relayError, rid: rid, reason: "stream_not_open") }
        endPhone()
    }

    private func streamFinished(_ generation: UUID) {
        guard streamGeneration == generation else { return }
        for rid in table.waitingRids { log(.relayError, rid: rid, reason: "stream_ended") }
        endPhone()
    }

    private func closeStream() {
        streamTask?.cancel()
        openTimer?.cancel()
        lingerTask?.cancel()
        streamTask = nil
        openTimer = nil
        lingerTask = nil
        streamGeneration = nil
        streamOpen = false
    }

    /// In order: flood count, the `open` line, then verification against a fresh link.
    private func streamLine(_ line: Data) {
        if table.noteLine(at: clock.uptime) { return flood() }
        if NtfyLine.isOpen(line) { return markOpen() }
        guard let link = notifications.approvalLink else { return }
        expireDue()
        apply(table.handle(line: line, config: link.config, clock: clock))
    }

    private func markOpen() {
        guard !streamOpen else { return }
        streamOpen = true
        openTimer?.cancel()
        openTimer = nil
        let ready = awaitingOpen
        awaitingOpen.removeAll()
        for rid in ready.keys.sorted() {
            if let box = ready[rid] { publishRequest(rid: rid, box: box) }
        }
    }

    private func flood() {
        log(.flood)
        limiter.blockApprovals(for: Self.floodBlock)
        endPhone()
    }

    private func apply(_ outcome: ApprovalPending.Outcome) {
        switch outcome {
        case .deliver(let rid, let decision):
            log(.replyAccepted, rid: rid, decision: decision.rawValue)
            let started = waiters[rid]?.started
            end(rid, decision)
            log(.decisionDelivered, rid: rid, decision: decision.rawValue, ms: started.map { Int((clock.uptime - $0) * 1000) })
            acknowledge(rid, .applied)
        case .rejected(let reason, let rid):
            log(.replyRejected, rid: rid, reason: reason.rawValue)
        case .struckOut(let rid):
            log(.replyRejected, rid: rid, reason: RejectReason.badSig.rawValue)
            declinePhone(rid)
            acknowledge(rid, .rejected)
        case .late(let rid, let reason, let endedNow, let acknowledge):
            log(.replyRejected, rid: rid, reason: reason.rawValue)
            if endedNow {
                log(.expired, rid: rid)
                end(rid, nil)
            }
            if acknowledge { self.acknowledge(rid, .late) }
        }
    }

    /// Published after the waiter is answered; a failure is audited and dropped.
    private func acknowledge(_ rid: String, _ result: Ack.Outcome) {
        guard let link = notifications.approvalLink,
              let encoded = try? Ack.make(keys: link.keys, rid: rid, result: result).encoded() else { return }
        let body = String(decoding: encoded, as: UTF8.self)
        Task { [weak self] in
            do {
                try await link.transport.publish(topic: link.keys.dataTopic, json: ["message": body])
            } catch {
                self?.log(.relayError, rid: rid, reason: "ack_failed")
            }
        }
    }

    /// 30 seconds after the last waiting request ends, the stream closes and the table
    /// empties. Until then ended requests stay, so a late reply gets its one `late` acknowledgement.
    private func settleIdle() {
        guard streamTask != nil, !table.hasWaiting else { return }
        lingerTask?.cancel()
        guard let generation = streamGeneration else { return }
        let closeAt = clock.uptime + Self.linger
        lingerTask = Task { [weak self] in await self?.lingerThenClose(generation, at: closeAt) }
    }

    private func lingerThenClose(_ generation: UUID, at deadline: TimeInterval) async {
        guard await sleepUntil(deadline) else { return }
        guard streamGeneration == generation, !table.hasWaiting else { return }
        table.removeAll()
        closeStream()
    }

    // MARK: - The record

    private func linkChanged() {
        let link = notifications.approvalLink
        let isArmed = link.map { Self.armed($0.config) } ?? false
        if link == nil || link?.config != lastConfig { endPhone() }
        lastConfig = link?.config
        armed = isArmed
        updateListening()
    }

    /// The socket listens while phone approval is armed or local approval is on for any agent, so a
    /// default install never listens. A start that fails leaves `listening` false, so the next change
    /// of the pairing or a switch tries again. Nothing retries on a timer.
    private func updateListening() {
        let want = armed || Self.agents.contains { local($0) }
        guard want else {
            guard listening || socketStatus.failed else { return }
            listening = false
            socketStatus.failed = false
            _ = setListening(false)
            return
        }
        guard !listening else { return }
        listening = setListening(true)
        if !listening && !socketStatus.failed { log(.relayError, reason: "listen_failed") }
        socketStatus.failed = !listening
    }

    private static func armed(_ config: RelayConfig) -> Bool {
        agents.contains { config.approvalEnabled(bucket: $0) }
    }

    // MARK: - Helpers

    /// Wakes at `deadline` by `RelayClock.uptime`; the injected `sleep` only provides the wait.
    private func sleepUntil(_ deadline: TimeInterval) async -> Bool {
        while clock.uptime < deadline {
            do { try await sleep(deadline - clock.uptime) } catch { return false }
        }
        return !Task.isCancelled
    }

    private func skipped(_ bucket: String, _ request: Parsed, _ reason: String, category: ApprovalCategory? = nil) {
        audit(.init(.approvalSkipped, agent: bucket, sid: String(request.sessionID.prefix(8)),
                    tool: request.tool, cat: category?.rawValue, reason: reason))
    }

    /// An audit line for a request in the table: ids and labels only, never what it asked.
    /// A request that only the island holds has no table entry, so its own facts stand in.
    private func log(_ event: RelayAuditEvent, rid: String? = nil, waiter: Waiter? = nil, decision: String? = nil,
                     reason: String? = nil, ms: Int? = nil) {
        if let rid, let request = table.request(rid), let info = table.info(rid) {
            return audit(.init(event, agent: info.agent, sid: String(request.sid.prefix(8)), rid: rid, tool: info.tool,
                               cat: info.category, digest: String(request.digest.prefix(8)), decision: decision,
                               reason: reason, ms: ms))
        }
        guard let facts = (waiter ?? rid.flatMap { waiters[$0] })?.facts else {
            return audit(.init(event, rid: rid, decision: decision, reason: reason, ms: ms))
        }
        audit(.init(event, agent: facts.agent, sid: String(facts.sessionID.prefix(8)), rid: facts.rid,
                    tool: facts.tool, digest: facts.digest.map { String($0.prefix(8)) }, decision: decision,
                    reason: reason, ms: ms))
    }

    // MARK: - The waiter's line

    private static func parse(_ line: Data) -> Parsed? {
        guard line.count <= maxLine,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              integer(object["v"]) == 1,
              let agent = object["agent"] as? String, let timing = DecisionWire.timing(for: AgentID(rawValue: agent)),
              let event = object["event"] as? [String: Any],
              let sid = event["session_id"] as? String, validSessionID(sid),
              let cwd = event["cwd"] as? String, !cwd.isEmpty,
              let mode = event["permission_mode"] as? String, !mode.isEmpty,
              let tool = event["tool_name"] as? String, !tool.isEmpty else { return nil }
        let agentID = (event["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let transcriptPath = (event["transcript_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let oversize = boolean(event["oversize"]) == true
        let input = event["tool_input"] as? [String: Any]
        guard oversize || input != nil else { return nil }
        // A request that lost a name cannot be shown or screened whole, so it gets what an oversize one gets.
        let partial = oversize || event["tool_input"].map { losesAName($0) } == true
        return Parsed(agent: agent, timing: timing, sessionID: sid, agentID: agentID, transcriptPath: transcriptPath,
                      cwd: cwd, mode: mode, tool: tool, toolInput: partial ? nil : input, oversize: partial,
                      hasTurnID: event["turn_id"] != nil)
    }

    /// Whether a Swift dictionary made from any object in `value` holds fewer names than the object.
    /// Swift takes canonically equivalent spellings, "K" and the Kelvin sign say, for one name; the
    /// parsed object keeps both.
    private static func losesAName(_ value: Any) -> Bool {
        if let object = value as? NSDictionary {
            if (value as? [String: Any])?.count != object.count { return true }
            return object.allValues.contains { losesAName($0) }
        }
        if let array = value as? NSArray { return array.contains { losesAName($0) } }
        return false
    }

    /// It goes into the text the phone signs, one field per line, and a session id is
    /// attacker-influenced. 1 to 128 characters of `[A-Za-z0-9_-]`.
    static func validSessionID(_ id: String) -> Bool {
        ASCIIName.isURLSafe(id, lengths: 1...128)
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue) else { return nil }
        return number.intValue
    }
}

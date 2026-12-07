import Foundation

// The approval path (docs/plans/bellhop-phone-relay.md 5.1.5): turns one waiter's request into an
// encrypted request on the paired phone and a signed reply into allow or deny.
//
// It never opens the Keychain: the record, its keys and its transport come from
// `PhoneNotifications.approvalLink`, read again for every use. Nothing here ever allows by
// default. A waiter gets `.allow` or `.deny` only for a verified reply to its own request id;
// every other end (timeout, error, unknown id, replay, flood, record change, expiry, the waiter
// leaving) closes it with `nil`, exactly once.

@MainActor
final class ApprovalCoordinator {
    /// Seconds a request lives, by agent (3.7). Below each waiter's self-alarm.
    static let expiry: [String: TimeInterval] = ["claude": 300, "codex": 120]
    static let openTimeout: TimeInterval = 5
    static let linger: TimeInterval = 30
    static let floodBlock: TimeInterval = 300
    static let maxTitle = 40
    static let maxLine = 128 * 1024

    private final class Waiter {
        let finish: (ReplyDecision?) -> Void
        var done = false
        var admitted = false
        var rid: String?
        var started: TimeInterval = 0
        var timer: Task<Void, Never>?

        init(finish: @escaping (ReplyDecision?) -> Void) { self.finish = finish }
    }

    private struct Parsed {
        let agent: String
        let sessionID: String
        let cwd: String
        let mode: String
        let tool: String
        let toolInput: [String: Any]?
        let oversize: Bool
    }

    /// What the policy found out about one request. It touches the file system, so it is computed
    /// off the main queue; `place` is the project's folder name, resolved the same way.
    struct Checked {
        let verdict: Eligibility
        let place: String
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
    private let setListening: (Bool) -> Void
    private let limiter: RateLimiter
    private let check: Check

    private var table = ApprovalPending()
    private var waiters: [String: Waiter] = [:]
    /// Waiters whose eligibility check is still running. They have no request id yet, so this is
    /// how `endAll` and a waiter that leaves reach them.
    private var checking: [ObjectIdentifier: Waiter] = [:]
    /// Checks started and not yet returned, whether or not their waiter is still there. Main queue only.
    private var checksInFlight = 0
    private var awaitingOpen: [String: String] = [:]
    private var lastConfig: RelayConfig?
    private var armed = false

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
         setListening: @escaping (Bool) -> Void,
         check: @escaping Check = ApprovalCoordinator.systemCheck) {
        self.check = check
        self.notifications = notifications
        self.presence = presence
        self.clock = clock
        self.sleep = sleep
        self.randomBytes = randomBytes
        self.title = title
        self.audit = audit
        self.setListening = setListening
        limiter = RateLimiter(clock: clock)
    }

    deinit {
        streamTask?.cancel()
        openTimer?.cancel()
        lingerTask?.cancel()
    }

    nonisolated static let systemCheck: Check = { request, config, away in
        let verdict = ApprovalPolicy.evaluate(request: request, config: config, away: away)
        guard case .eligible = verdict else { return Checked(verdict: verdict, place: "") }
        let place = (ApprovalPolicy.systemResolve(request.cwd) as NSString).lastPathComponent
        return Checked(verdict: verdict, place: place)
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

    // MARK: - One request (5.1.5 steps 1 to 12)

    /// Takes one waiter's request line. `finish` is called exactly once: with a decision only for
    /// a verified reply to this request, otherwise with `nil`. The returned closure is for the
    /// server's "the waiter went away" signal and must be called on the main queue.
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

    /// The policy runs off the main queue; `checked` carries on from the main queue. The waiter
    /// is tracked in `checking` meanwhile, so leaving or `endAll` still concludes it, once.
    private func begin(_ line: Data, _ waiter: Waiter) {
        guard let parsed = Self.parse(line), let link = notifications.approvalLink else {
            return conclude(waiter, nil)
        }
        let bucket = SoundAgent.bucket(parsed.agent)
        guard checksInFlight < Self.maxChecks else {
            skipped(bucket, parsed, "busy")
            return conclude(waiter, nil)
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
    }

    private func checked(_ result: Checked, _ pending: Pending) {
        let waiter = pending.waiter
        // Concluded meanwhile (the waiter left, or the record changed): nothing is left to do.
        guard checking[ObjectIdentifier(waiter)] != nil, !waiter.done else { return }
        checking[ObjectIdentifier(waiter)] = nil
        let request = pending.parsed
        let bucket = pending.bucket
        guard let link = notifications.approvalLink else { return conclude(waiter, nil) }
        guard case .eligible(let category, let show) = result.verdict else {
            if case .no(let reason) = result.verdict { skipped(bucket, request, reason.rawValue) }
            return conclude(waiter, nil)
        }
        if let refusal = limiter.admitApproval(session: request.sessionID) {
            skipped(bucket, request, refusal.rawValue, category: category)
            return conclude(waiter, nil)
        }
        waiter.admitted = true
        guard let sealed = seal(request, bucket: bucket, category: category, show: show, place: result.place,
                                link: link, waiter: waiter)
        else { return conclude(waiter, nil) }
        register(sealed, bucket: bucket, request: request, category: category, link: link, waiter: waiter)
    }

    private struct Sealed {
        let rid: String
        let box: String
        let pending: PendingRequest
    }

    /// Step 6. A throw (over 2,600 bytes, say) ends the request unanswered.
    private func seal(_ request: Parsed, bucket: String, category: ApprovalCategory, show: String, place: String,
                      link: ApprovalLink, waiter: Waiter) -> Sealed? {
        guard let input = request.toolInput, let digest = canonicalDigest(input) else { return nil }
        let rid = Base64URL.encode(randomBytes(16))
        let lifetime = Self.expiry[bucket] ?? 120
        let exp = Int(clock.now.timeIntervalSince1970) + Int(lifetime)
        let detail = RequestDetail(rid: rid, sid: request.sessionID, agent: SoundAgent.label(bucket),
                                   title: String(title(request.sessionID).prefix(Self.maxTitle)), place: place,
                                   tool: request.tool, cat: category.rawValue, show: show, digest: digest, exp: exp)
        guard let sealed = try? detail.sealed(keys: link.keys) else {
            skipped(bucket, request, IneligibleReason.tooLarge.rawValue, category: category)
            return nil
        }
        let pending = PendingRequest(rid: rid, sid: request.sessionID, digest: digest, exp: exp, ct: sealed.ct,
                                     deadline: clock.uptime + lifetime)
        return Sealed(rid: rid, box: sealed.box, pending: pending)
    }

    /// Steps 7 to 9: the entry, its expiry timer, the reply stream, then the detail and the alert.
    private func register(_ sealed: Sealed, bucket: String, request: Parsed, category: ApprovalCategory,
                          link: ApprovalLink, waiter: Waiter) {
        let info = ApprovalPending.Info(agent: bucket, tool: request.tool, category: category.rawValue)
        guard table.insert(sealed.pending, info: info) else { return conclude(waiter, nil) }
        waiter.rid = sealed.rid
        waiter.started = clock.uptime
        waiters[sealed.rid] = waiter
        lingerTask?.cancel()
        let deadline = sealed.pending.deadline
        waiter.timer = Task { [weak self] in await self?.expiryTimer(deadline) }
        ensureStream(link)
        if streamOpen {
            publishRequest(rid: sealed.rid, box: sealed.box)
        } else {
            awaitingOpen[sealed.rid] = sealed.box
        }
    }

    /// Steps 9 to 11. Each step checks that the request is still waiting.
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

    /// A publish failed: the request has no answer.
    private func fail(_ rid: String) {
        guard table.isWaiting(rid) else { return }
        log(.relayError, rid: rid, reason: "publish_failed")
        end(rid, nil)
    }

    // MARK: - Ends (5.1.5 step 12)

    /// Ends one waiting request. The only route to a waiter's `finish`.
    private func end(_ rid: String, _ decision: ReplyDecision?) {
        table.cancel(rid)
        awaitingOpen[rid] = nil
        guard let waiter = waiters[rid] else { return }
        conclude(waiter, decision)
    }

    private func conclude(_ waiter: Waiter, _ decision: ReplyDecision?) {
        guard !waiter.done else { return }
        waiter.done = true
        waiter.timer?.cancel()
        waiter.timer = nil
        if waiter.admitted { limiter.finishApproval() }
        checking[ObjectIdentifier(waiter)] = nil
        if let rid = waiter.rid { waiters[rid] = nil }
        waiter.finish(decision)
        settleIdle()
    }

    private func waiterGone(_ waiter: Waiter) {
        guard !waiter.done else { return }
        // Still being checked: nothing was published yet, so it just ends, and the check's result is dropped.
        guard let rid = waiter.rid else { return conclude(waiter, nil) }
        log(.localAnswer, rid: rid)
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
    }

    /// Every waiting request ends unanswered, the stream closes and the table empties.
    private func endAll() {
        for rid in table.cancelAll() { end(rid, nil) }
        for waiter in Array(waiters.values) + Array(checking.values) { conclude(waiter, nil) }
        table.removeAll()
        awaitingOpen.removeAll()
        closeStream()
    }

    // MARK: - The reply stream (steps 8, 13, 14)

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
        endAll()
    }

    private func streamFinished(_ generation: UUID) {
        guard streamGeneration == generation else { return }
        for rid in table.waitingRids { log(.relayError, rid: rid, reason: "stream_ended") }
        endAll()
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

    /// Step 13, in order: flood count, the `open` line, then verification against a fresh link.
    private func streamLine(_ line: Data) {
        if table.noteLine(at: clock.uptime) { return flood() }
        if Self.isOpen(line) { return markOpen() }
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
        endAll()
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
            end(rid, nil)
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

    /// Step 14: 30 seconds after the last waiting request ends, the stream closes and the table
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

    // MARK: - The record (step 15, D2, D11)

    private func linkChanged() {
        let link = notifications.approvalLink
        let isArmed = link.map { Self.armed($0.config) } ?? false
        if link == nil || link?.config != lastConfig { endAll() }
        lastConfig = link?.config
        guard isArmed != armed else { return }
        armed = isArmed
        setListening(isArmed)
    }

    private static func armed(_ config: RelayConfig) -> Bool {
        ["claude", "codex"].contains { config.approvalEnabled(bucket: $0) }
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
    private func log(_ event: RelayAuditEvent, rid: String? = nil, decision: String? = nil,
                     reason: String? = nil, ms: Int? = nil) {
        guard let rid, let request = table.request(rid), let info = table.info(rid) else {
            return audit(.init(event, rid: rid, decision: decision, reason: reason, ms: ms))
        }
        audit(.init(event, agent: info.agent, sid: String(request.sid.prefix(8)), rid: rid, tool: info.tool,
                    cat: info.category, digest: String(request.digest.prefix(8)), decision: decision,
                    reason: reason, ms: ms))
    }

    /// The same rule as pairing's: a line of at most 4,096 bytes that is an ntfy `open` event.
    static func isOpen(_ line: Data) -> Bool {
        struct Event: Decodable { let event: String }
        return line.count <= NtfyLine.maxLine && (try? JSONDecoder().decode(Event.self, from: line))?.event == "open"
    }

    // MARK: - The waiter's line (step 2)

    private static func parse(_ line: Data) -> Parsed? {
        guard line.count <= maxLine,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              integer(object["v"]) == 1,
              let agent = object["agent"] as? String, agent == "claude" || agent == "codex",
              let event = object["event"] as? [String: Any],
              let sid = event["session_id"] as? String, validSessionID(sid),
              let cwd = event["cwd"] as? String, !cwd.isEmpty,
              let mode = event["permission_mode"] as? String, !mode.isEmpty,
              let tool = event["tool_name"] as? String, !tool.isEmpty else { return nil }
        let oversize = boolean(event["oversize"]) == true
        let input = event["tool_input"] as? [String: Any]
        guard oversize || input != nil else { return nil }
        return Parsed(agent: agent, sessionID: sid, cwd: cwd, mode: mode, tool: tool,
                      toolInput: oversize ? nil : input, oversize: oversize)
    }

    /// D12: it goes into the text the phone signs, one field per line, and a session id is
    /// attacker-influenced. 1 to 128 characters of `[A-Za-z0-9_-]`.
    static func validSessionID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x5F || $0 == 0x2D
        }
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

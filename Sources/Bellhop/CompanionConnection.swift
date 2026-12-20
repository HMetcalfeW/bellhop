import CryptoKit
import Foundation
import Observation

@MainActor @Observable
final class CompanionConnection {
    typealias Sender = (WebPushSubscription, Data, Data) async -> WebPushResult

    private static let lifetime: TimeInterval = 120
    private static let practiceText = "Read a sample note to test the Bellhop connection."

    private struct Challenge {
        let value: String
        let deadline: TimeInterval
    }

    private struct Practice {
        let request: PendingRequest
        let box: String
        var pushed = false
        var decision: ReplyDecision?
    }

    private let clock: RelayClock
    private let sleep: (TimeInterval) async throws -> Void
    private let random: (Int) -> Data
    private let sender: Sender
    private let appearance: () -> AppearancePreferences
    private let enroll: (String, WebPushSubscription) -> Bool
    private let makeReady: (String) -> Bool
    private let expire: (String, WebPushSubscription) -> Void
    private let onInterruption: () -> Void

    @ObservationIgnored private var link: ApprovalLink?
    @ObservationIgnored private(set) var generation = UUID()
    @ObservationIgnored private var stream: Task<Void, Never>?
    @ObservationIgnored private var openTimer: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var publications: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var practiceSend: Task<Void, Never>?
    @ObservationIgnored private var practiceTimer: Task<Void, Never>?
    @ObservationIgnored private var practice: Practice?
    @ObservationIgnored private var challenge: Challenge?
    @ObservationIgnored private var usedNonces: [String: TimeInterval] = [:]
    @ObservationIgnored private var usedNoncePID: String?
    @ObservationIgnored private var open = false
    @ObservationIgnored private var retryDelay: TimeInterval = 1
    @ObservationIgnored private var windowStart: TimeInterval = -.infinity
    @ObservationIgnored private var linesInWindow = 0

    private(set) var progress: CompanionStatus?

    init(clock: RelayClock, sleep: @escaping (TimeInterval) async throws -> Void,
         random: @escaping (Int) -> Data, sender: @escaping Sender,
         appearance: @escaping () -> AppearancePreferences,
         enroll: @escaping (String, WebPushSubscription) -> Bool, makeReady: @escaping (String) -> Bool,
         expire: @escaping (String, WebPushSubscription) -> Void, onInterruption: @escaping () -> Void) {
        self.clock = clock
        self.sleep = sleep
        self.random = random
        self.sender = sender
        self.appearance = appearance
        self.enroll = enroll
        self.makeReady = makeReady
        self.expire = expire
        self.onInterruption = onInterruption
    }

    deinit {
        stream?.cancel()
        openTimer?.cancel()
        retry?.cancel()
        for task in publications.values { task.cancel() }
        practiceSend?.cancel()
        practiceTimer?.cancel()
    }

    func update(_ next: ApprovalLink?, restart: Bool = false) {
        let samePair = link?.keys.pid == next?.keys.pid && link?.config.phoneKey == next?.config.phoneKey
            && link?.config.server == next?.config.server && link?.config.token == next?.config.token
        if restart || !samePair {
            stop()
            retryDelay = 1
            progress = nil
        }
        if let pid = next?.keys.pid, pid != usedNoncePID {
            usedNonces.removeAll()
            usedNoncePID = pid
        }
        link = next
        if next?.config.companion?.subscription == nil && practice != nil { finishPractice(nil) }
        listen()
    }

    private func listen() {
        guard stream == nil, retry == nil, let link else { return }
        let id = generation
        let lines = link.transport.stream(topic: link.keys.replyTopic, since: "0s")
        stream = Task { [weak self] in
            do {
                for try await line in lines {
                    guard let self, !Task.isCancelled, self.generation == id else { return }
                    self.receive(line)
                }
            } catch {
                // Only the listener generation can reconnect.
            }
            self?.interrupted(id)
        }
        openTimer = Task { [weak self, sleep] in
            do { try await sleep(5) } catch { return }
            guard !Task.isCancelled, self?.open == false else { return }
            self?.interrupted(id)
        }
    }

    private func stop() {
        generation = UUID()
        stream?.cancel()
        stream = nil
        openTimer?.cancel()
        openTimer = nil
        retry?.cancel()
        retry = nil
        for task in publications.values { task.cancel() }
        publications.removeAll()
        finishPractice(nil)
        challenge = nil
        open = false
        windowStart = -.infinity
    }

    private func interrupted(_ id: UUID) {
        guard generation == id, link != nil else { return }
        let hadPractice = practice != nil
        stop()
        if hadPractice { progress = .practiceFailed }
        let id = generation
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        retry = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled, self.generation == id else { return }
            self.retry = nil
            self.listen()
        }
        onInterruption()
    }

    private func receive(_ line: Data) {
        guard let link else { return }
        if clock.uptime - windowStart >= 10 {
            windowStart = clock.uptime
            linesInWindow = 0
        }
        linesInWindow += 1
        guard linesInWindow <= 96 else { return interrupted(generation) }
        if NtfyLine.isOpen(line) {
            guard !open else { return }
            open = true
            openTimer?.cancel()
            openTimer = nil
            startPracticeSend()
            return
        }
        guard open else { return }
        if let phoneKey = link.config.phoneKey,
           let control = CompanionControl.open(line, keys: link.keys, phoneKey: phoneKey) {
            receive(control, link: link)
        } else {
            receivePracticeReply(line, link: link)
        }
    }

    private func remember(_ nonce: String) -> Bool {
        let now = clock.uptime
        usedNonces = usedNonces.filter { $0.value > now }
        guard usedNonces.count < 64, usedNonces[nonce] == nil else { return false }
        usedNonces[nonce] = now + Self.lifetime
        return true
    }

    /// The first confirm was verified by the still-open handshake stream.
    func paired(nonce: String, pid: String) {
        guard let link, link.keys.pid == pid else { return }
        paired(nonce: nonce, link: link)
    }

    private func paired(nonce: String, link: ApprovalLink) {
        guard publications.count < 8, remember(nonce), let enrollment = link.config.companion,
              let key = try? P256.Signing.PrivateKey(rawRepresentation: enrollment.vapidKey) else { return }
        let bytes = random(16)
        guard bytes.count == 16 else { return }
        let value = Base64URL.encode(bytes)
        challenge = Challenge(value: value, deadline: clock.uptime + Self.lifetime)
        respond(["v": 1, "t": "paired", "nonce": nonce, "key": Base64URL.encode(key.publicKey.x963Representation),
                 "challenge": value], link: link)
    }

    private func receive(_ control: CompanionControl, link: ApprovalLink) {
        guard publications.count < 8 else { return }
        switch control {
        case .confirm(let nonce):
            paired(nonce: nonce, link: link)
        case .subscribe(let value, let subscription):
            guard let challenge, challenge.value == value, clock.uptime < challenge.deadline else { return }
            self.challenge = nil
            guard enroll(link.keys.pid, subscription) else { return }
            respond(["v": 1, "t": "subscribed", "challenge": value], link: link) { [weak self] in
                guard let self, self.progress == nil else { return }
                self.startPractice()
            }
        case .themeRequest(let nonce):
            guard remember(nonce) else { return }
            let settings = appearance()
            let palette = settings.palette == .custom ? .classic : settings.palette
            respond(["v": 1, "t": "theme", "nonce": nonce, "palette": palette.rawValue,
                     "finish": settings.finish.rawValue, "light": settings.light.rawValue], link: link)
        }
    }

    private func respond(_ fields: [String: Any], link: ApprovalLink, after: (() -> Void)? = nil) {
        guard let box = CompanionControl.box(fields, keys: link.keys) else { return }
        publish(box, link: link, after: after)
    }

    private func publish(_ message: String, link: ApprovalLink, after: (() -> Void)? = nil) {
        guard self.link?.keys.pid == link.keys.pid, publications.count < 8 else { return }
        let id = generation
        let operation = UUID()
        publications[operation] = Task { [weak self] in
            guard !Task.isCancelled, self?.generation == id else { return }
            let sent = (try? await link.transport.publish(topic: link.keys.dataTopic, json: ["message": message])) != nil
            guard let self, !Task.isCancelled, self.generation == id else { return }
            self.publications[operation] = nil
            if sent { after?() }
        }
    }

    func startPractice() {
        guard practice == nil, let link, let enrollment = link.config.companion,
              enrollment.subscription != nil, !enrollment.ready else { return }
        let bytes = random(16)
        guard bytes.count == 16 else { return }
        let rid = Base64URL.encode(bytes)
        let digest = contentDigest(Data(Self.practiceText.utf8))
        let exp = Int(clock.now.timeIntervalSince1970 + Self.lifetime)
        let detail = RequestDetail(t: "practice", rid: rid, sid: "practice", agent: "Bellhop",
                                   title: "Practice approval", place: "Sample project", tool: "Read", cat: "read",
                                   show: Self.practiceText, digest: digest, exp: exp)
        guard let sealed = try? detail.sealed(keys: link.keys) else { return }
        let request = PendingRequest(rid: rid, sid: detail.sid, digest: digest, exp: exp, ct: sealed.ct,
                                     deadline: clock.uptime + Self.lifetime)
        practice = Practice(request: request, box: sealed.box)
        progress = .practicing
        let id = generation
        practiceTimer = Task { [weak self, sleep] in
            do { try await sleep(Self.lifetime) } catch { return }
            guard let self, !Task.isCancelled, self.generation == id, self.practice?.request.rid == rid else { return }
            self.finishPractice(.practiceFailed)
            self.acknowledge(rid, .late, link: link)
        }
        startPracticeSend()
    }

    private func startPracticeSend() {
        guard open, let link, let practice, practiceSend == nil, !practice.pushed else { return }
        let id = generation
        let rid = practice.request.rid
        practiceSend = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == id, self.practice?.request.rid == rid else { return }
            do {
                try await link.transport.publish(topic: link.keys.dataTopic, json: ["message": practice.box])
            } catch {
                if self.generation == id, self.practice?.request.rid == rid { self.finishPractice(.practiceFailed) }
                return
            }
            guard !Task.isCancelled, self.generation == id, self.practice?.request.rid == rid else { return }
            let sent = await self.send(.init(kind: .practice, rid: rid))
            guard !Task.isCancelled, self.generation == id, self.practice?.request.rid == rid else { return }
            self.practiceSend = nil
            guard sent else { return self.finishPractice(.practiceFailed) }
            self.practice?.pushed = true
            self.applyPractice(link: link)
        }
    }

    private func receivePracticeReply(_ line: Data, link: ApprovalLink) {
        guard let practice, practiceSend != nil || practice.pushed, practice.decision == nil else { return }
        let request = practice.request
        guard case .accept(_, let decision) = ReplyVerifier.check(line: line, pending: [request.rid: request],
                                                                  config: link.config, clock: clock) else { return }
        self.practice?.decision = decision
        applyPractice(link: link)
    }

    private func applyPractice(link: ApprovalLink) {
        guard let practice, practice.pushed, let decision = practice.decision else { return }
        let request = practice.request
        finishPractice(.practiceFailed)
        guard clock.uptime < request.deadline else { return acknowledge(request.rid, .late, link: link) }
        guard decision == .allow, makeReady(link.keys.pid) else {
            return acknowledge(request.rid, .rejected, link: link)
        }
        progress = nil
        acknowledge(request.rid, .applied, link: link)
    }

    private func finishPractice(_ status: CompanionStatus?) {
        practice = nil
        practiceSend?.cancel()
        practiceSend = nil
        practiceTimer?.cancel()
        practiceTimer = nil
        progress = status
    }

    private func acknowledge(_ rid: String, _ result: Ack.Outcome, link: ApprovalLink) {
        guard let encoded = try? Ack.make(keys: link.keys, rid: rid, result: result).encoded() else { return }
        publish(String(decoding: encoded, as: UTF8.self), link: link)
    }

    func acknowledge(_ rid: String, _ result: Ack.Outcome, pid: String) {
        guard let link, link.keys.pid == pid else { return }
        acknowledge(rid, result, link: link)
    }

    func send(_ push: CompanionPush) async -> Bool {
        guard !Task.isCancelled, let link, let enrollment = link.config.companion,
              let subscription = enrollment.subscription, let data = push.encoded() else { return false }
        let id = generation
        let result = await sender(subscription, enrollment.vapidKey, data)
        guard !Task.isCancelled, generation == id,
              self.link?.config.companion?.subscription == subscription else { return false }
        if result == .expired { expire(link.keys.pid, subscription) }
        return result == .accepted
    }
}

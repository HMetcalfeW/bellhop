import BellhopSupport
import CryptoKit
import Foundation

// Phone relay message types, strict parsers and the pure reply verifier. Everything here treats
// relay bytes as hostile: sizes are capped before parsing, objects must carry exactly the expected
// fields, and nothing is lenient.

// MARK: - Config (the Keychain item's JSON)

/// The pairing record plus every relay setting. Missing keys decode to the defaults,
/// so an older stored record keeps working after a new setting is added.
struct RelayConfig: Codable, Equatable {
    static let defaultServer = "https://ntfy.sh"
    static let defaultPageURL = "https://hmetcalfew.github.io/bellhop/remote/"
    /// Categories that are on until the user switches them off; net is off. There is no shell
    /// category: shell commands are never approved remotely. A stored record may
    /// still carry a `shell` key; it decodes, and nothing reads it.
    static let defaultCategories: [String: Bool] = ["edit": true, "read": true, "net": false]

    var secret: Data                       // S, 32 bytes
    var phoneKey: Data?                    // X9.63, 65 bytes; nil for alerts-only (manual) pairing
    var server = RelayConfig.defaultServer
    var token: String?
    var pageURL = RelayConfig.defaultPageURL
    /// agent bucket -> moment raw value -> on. Sparse: an absent slot is on.
    var alerts: [String: [String: Bool]] = [:]
    var onlyWhenAway = true
    var awayMinutes = 3
    var sessionNameOnLockScreen = false
    /// agent bucket -> remote approval on. Sparse: an absent bucket is off.
    var approval: [String: Bool] = [:]
    /// category -> on. Sparse: an absent category takes `defaultCategories`.
    var categories: [String: Bool] = [:]
    var paused = false
    var companion: CompanionEnrollment?

    init(secret: Data, phoneKey: Data? = nil) {
        self.secret = secret
        self.phoneKey = phoneKey
    }

    private enum CodingKeys: String, CodingKey {
        case secret, phoneKey, server, token, pageURL, alerts, onlyWhenAway, awayMinutes
        case sessionNameOnLockScreen, approval, categories, paused, companion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        secret = try c.decode(Data.self, forKey: .secret)
        phoneKey = try c.decodeIfPresent(Data.self, forKey: .phoneKey)
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? Self.defaultServer
        token = try c.decodeIfPresent(String.self, forKey: .token)
        pageURL = try c.decodeIfPresent(String.self, forKey: .pageURL) ?? Self.defaultPageURL
        alerts = try c.decodeIfPresent([String: [String: Bool]].self, forKey: .alerts) ?? [:]
        onlyWhenAway = try c.decodeIfPresent(Bool.self, forKey: .onlyWhenAway) ?? true
        awayMinutes = try c.decodeIfPresent(Int.self, forKey: .awayMinutes) ?? 3
        sessionNameOnLockScreen = try c.decodeIfPresent(Bool.self, forKey: .sessionNameOnLockScreen) ?? false
        approval = try c.decodeIfPresent([String: Bool].self, forKey: .approval) ?? [:]
        categories = try c.decodeIfPresent([String: Bool].self, forKey: .categories) ?? [:]
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        companion = try c.decodeIfPresent(CompanionEnrollment.self, forKey: .companion)
    }

    /// Derived on demand; nil only when `secret` is not 32 bytes.
    var keys: RelayKeys? { try? RelayKeys(secret: secret) }
    var pairingId: String? { keys?.pid }
    var canApprove: Bool { phoneKey != nil && (companion?.ready ?? true) }

    func alertEnabled(bucket: String, moment: String) -> Bool {
        Self.alertEnabled(alerts, bucket: bucket, moment: moment)
    }

    func approvalEnabled(bucket: String) -> Bool {
        (companion?.ready ?? true) && Self.approvalEnabled(approval, bucket: bucket)
    }

    /// The agents whose alerts shipped while an absent moment meant on. An agent added later starts off.
    static let alertsOnUnlessSaved: Set<String> = ["claude", "codex"]

    /// The defaults live here once: an absent moment is on for `alertsOnUnlessSaved` and off for any
    /// other agent, an absent approval is off.
    static func alertEnabled(_ alerts: [String: [String: Bool]], bucket: String, moment: String) -> Bool {
        alerts[bucket]?[moment] ?? alertsOnUnlessSaved.contains(bucket)
    }

    static func approvalEnabled(_ approval: [String: Bool], bucket: String) -> Bool { approval[bucket] ?? false }
    func categoryEnabled(_ category: String) -> Bool {
        if companion != nil, category != "read", category != "edit" { return false }
        return categories[category] ?? Self.defaultCategories[category] ?? false
    }
}

// MARK: - Strict JSON

enum StrictJSON {
    /// Decodes `data` only when its top level is an object with exactly `keys`; the types are then
    /// enforced by `Decodable`. Nil on anything else (invalid UTF-8 included).
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, keys: Set<String>) -> T? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(obj.keys) == keys else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(value)
    }
}

/// One line of an ntfy JSON stream. Only `event == "message"` carries a payload; the payload is
/// the `message` string, capped at 512 bytes, inside a line capped at 4,096 bytes.
enum NtfyLine {
    /// Longest line the stream will hand on; a longer one is dropped whole.
    static let maxLine = 4096
    static let maxBody = 512

    private struct Wire: Decodable { let event: String; let message: String }
    private struct Event: Decodable { let event: String }

    /// The stream's first line: an ntfy `open` event. The coordinator and the pairing both take it as
    /// proof that the stream is up.
    static func isOpen(_ line: Data) -> Bool {
        line.count <= maxLine && (try? JSONDecoder().decode(Event.self, from: line))?.event == "open"
    }

    static func body(_ line: Data) -> Data? { body(line, maximum: maxBody) }

    static func companionBody(_ line: Data) -> Data? { body(line, maximum: 3072) }

    private static func body(_ line: Data, maximum: Int) -> Data? {
        guard line.count <= maxLine,
              let wire = try? JSONDecoder().decode(Wire.self, from: line),
              wire.event == "message", wire.message.utf8.count <= maximum
        else { return nil }
        return Data(wire.message.utf8)
    }
}

// MARK: - Alert (clear text)

struct AlertMessage: Equatable {
    enum ExternalSignal: String, Equatable, CaseIterable {
        case readyToMerge = "Local PR signal \u{00B7} ready to merge"
        case reviewPassed = "Local PR signal \u{00B7} review passed"
        case changesRequested = "Local PR signal \u{00B7} review feedback"
        case ciFailed = "Local PR signal \u{00B7} checks failed"
        case conflict = "Local PR signal \u{00B7} merge conflict"
        case merged = "Local PR signal \u{00B7} merged"
        case mergedDifferentHead = "Local PR signal \u{00B7} merge needs review"

        init?(_ behavior: ExternalNoticeBehavior) {
            guard let canonical = ExternalWire.behavior(for: behavior.kind, urgency: behavior.urgency),
                  let message = canonical.ntfyMessage,
                  let signal = Self(rawValue: message) else { return nil }
            self = signal
        }

        var priority: Int {
            switch self {
            case .readyToMerge, .changesRequested, .mergedDifferentHead: 4
            case .reviewPassed, .ciFailed, .conflict, .merged: 3
            }
        }
    }

    enum Kind: Equatable {
        case needsYou, finished, error, needsYouAtMac, coalesced(Int)
        case external(ExternalSignal)
    }

    static let title = "Bellhop"
    static let maxSessionTitle = 40

    var kind: Kind
    var agentLabel: String = ""
    /// Only when "Session name on lock screen" is on; must already be redacted by the caller.
    var sessionTitle: String?
    /// Present only for approval requests; the click URL carries nothing else.
    var requestId: String?

    static func external(_ signal: ExternalSignal) -> AlertMessage {
        AlertMessage(kind: .external(signal))
    }

    var text: String {
        let base: String
        switch kind {
        case .needsYou: base = "\(agentLabel) needs you"
        case .finished: base = "\(agentLabel) finished"
        case .error: base = "\(agentLabel) hit an error"
        case .needsYouAtMac: base = "\(agentLabel) needs you at the Mac"
        case .coalesced(let n): return "\(n) sessions need you"
        case .external(let signal): return signal.rawValue
        }
        guard let sessionTitle, !sessionTitle.isEmpty else { return base }
        return base + " \u{00B7} " + String(sessionTitle.prefix(Self.maxSessionTitle))
    }

    var priority: Int {
        switch kind {
        case .needsYou, .needsYouAtMac, .coalesced: 4
        case .finished, .error: 3
        case .external(let signal): signal.priority
        }
    }

    /// The body published to the server root; no tags, attachments, actions or icon.
    func json(topic: String, pageURL: String) -> [String: Any] {
        var out: [String: Any] = ["topic": topic, "title": Self.title, "message": text, "priority": priority]
        if case .external = kind { return out }
        if let requestId { out["click"] = pageURL + "#r=" + requestId }
        return out
    }
}

// MARK: - Request detail (encrypted)

struct RequestDetail: Codable, Equatable {
    static let maxPlaintext = 2600
    static let categories: Set<String> = ["edit", "read", "net"]

    var v = 1
    var t = "req"
    var rid: String
    var sid: String
    var agent: String
    var title: String
    var place: String                      // wire key "where"
    var tool: String
    var cat: String
    var show: String
    var digest: String
    var exp: Int                           // Unix seconds, display only on the phone

    private enum CodingKeys: String, CodingKey {
        case v, t, rid, sid, agent, title, place = "where", tool, cat, show, digest, exp
    }

    /// The plaintext to seal. Throws `.tooLarge` over 2,600 bytes: show all or nothing.
    func plaintext() throws -> Data {
        let data = try StrictJSON.encode(self)
        guard data.count <= Self.maxPlaintext else { throw RelayError.tooLarge }
        return data
    }

    /// A sealed request and `ct`, the digest of the exact plaintext it holds. The coordinator
    /// stores `ct` in `PendingRequest` and checks every reply against it.
    struct Sealed: Equatable {
        let box: String
        let ct: String
    }

    func sealed(keys: RelayKeys, nonce: AES.GCM.Nonce? = nil) throws -> Sealed {
        let plain = try plaintext()
        let box = try RelayBox.seal(plain, key: keys.encKey, pid: keys.pid,
                                    kind: t == "practice" ? .practice : .req, nonce: nonce)
        return Sealed(box: box, ct: contentDigest(plain))
    }

    static func parse(_ data: Data) -> RequestDetail? {
        let keys: Set<String> = ["v", "t", "rid", "sid", "agent", "title", "where", "tool", "cat", "show",
                                 "digest", "exp"]
        guard let d = StrictJSON.decode(RequestDetail.self, from: data, keys: keys),
              d.v == 1, d.t == "req", categories.contains(d.cat) else { return nil }
        return d
    }

    static func open(_ body: String, keys: RelayKeys) -> RequestDetail? {
        guard let plain = try? RelayBox.open(body, key: keys.encKey, pid: keys.pid, kind: .req) else { return nil }
        return parse(plain)
    }
}

// MARK: - Pairing messages

/// What the phone's hello carries: its public key and a fresh 32-byte nonce.
struct HelloContents: Equatable {
    let publicKey: Data
    let nonce: Data
}

struct Hello: Codable, Equatable {
    var v = 1
    var t = "hello"
    var p: String
    var box: String

    private struct Inner: Codable { let pub: String; let n: String }

    /// What the page sends. Only tests call this, to stand in for a phone; the Mac never builds a hello.
    static func make(pid: String, phonePublicKey: Data, pairingNonce: Data, keys: RelayKeys,
                     nonce: AES.GCM.Nonce? = nil) throws -> Hello {
        let inner = try StrictJSON.encode(Inner(pub: Base64URL.encode(phonePublicKey),
                                                n: Base64URL.encode(pairingNonce)))
        let box = try RelayBox.seal(inner, key: keys.encKey, pid: pid, kind: .hello, nonce: nonce)
        return Hello(p: pid, box: box)
    }

    func encoded() throws -> Data { try StrictJSON.encode(self) }

    static func parse(line: Data) -> Hello? {
        guard let body = NtfyLine.body(line),
              let h = StrictJSON.decode(Hello.self, from: body, keys: ["v", "t", "p", "box"]),
              h.v == 1, h.t == "hello" else { return nil }
        return h
    }

    /// The phone's key and nonce from a hello for this pairing, or nil if the pairing id differs, the
    /// box does not open, the key is not a valid P-256 point, or the nonce is not 32 bytes.
    func contents(keys: RelayKeys) -> HelloContents? {
        guard p == keys.pid,
              let plain = try? RelayBox.open(box, key: keys.encKey, pid: keys.pid, kind: .hello),
              let inner = StrictJSON.decode(Inner.self, from: plain, keys: ["pub", "n"]),
              let pub = Base64URL.decode(inner.pub), pub.count == 65,
              (try? P256.Signing.PublicKey(x963Representation: pub)) != nil,
              let nonce = Base64URL.decode(inner.n), nonce.count == PairingCode.nonceLength else { return nil }
        return HelloContents(publicKey: pub, nonce: nonce)
    }
}

/// The Mac's two messages to the page on the data topic, each its own box kind so neither can be
/// read as a request: first the commitment (when the QR appears), then the reveal (after the hello).
enum PairingHandshake {
    private struct Commit: Codable { let c: String }
    private struct Reveal: Codable { let n: String }

    static func sealCommit(_ commitment: String, keys: RelayKeys, nonce: AES.GCM.Nonce? = nil) throws -> String {
        try RelayBox.seal(StrictJSON.encode(Commit(c: commitment)), key: keys.encKey, pid: keys.pid,
                          kind: .commit, nonce: nonce)
    }

    static func openCommit(_ body: String, keys: RelayKeys) -> String? {
        guard let plain = try? RelayBox.open(body, key: keys.encKey, pid: keys.pid, kind: .commit),
              let c = StrictJSON.decode(Commit.self, from: plain, keys: ["c"]),
              c.c.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
        return c.c
    }

    static func sealReveal(_ nMac: Data, keys: RelayKeys, nonce: AES.GCM.Nonce? = nil) throws -> String {
        try RelayBox.seal(StrictJSON.encode(Reveal(n: Base64URL.encode(nMac))), key: keys.encKey,
                          pid: keys.pid, kind: .reveal, nonce: nonce)
    }

    static func openReveal(_ body: String, keys: RelayKeys) -> Data? {
        guard let plain = try? RelayBox.open(body, key: keys.encKey, pid: keys.pid, kind: .reveal),
              let r = StrictJSON.decode(Reveal.self, from: plain, keys: ["n"]),
              let n = Base64URL.decode(r.n), n.count == PairingCode.nonceLength else { return nil }
        return n
    }
}

// MARK: - Ack (Mac to page)

struct Ack: Codable, Equatable {
    enum Outcome: String { case applied, late, rejected }

    var v = 1
    var t = "ack"
    var p: String
    var rid: String
    var r: String
    var mac: String

    static func make(keys: RelayKeys, rid: String, result: Outcome) -> Ack {
        Ack(p: keys.pid, rid: rid, r: result.rawValue,
            mac: RelayAckMAC.mac(key: keys.ackKey, pid: keys.pid, rid: rid, result: result.rawValue))
    }

    func encoded() throws -> Data { try StrictJSON.encode(self) }

    /// Parses an ack body (the ntfy `message`) and checks its MAC in constant time.
    static func parse(body: Data, keys: RelayKeys) -> Ack? {
        guard let a = StrictJSON.decode(Ack.self, from: body, keys: ["v", "t", "p", "rid", "r", "mac"]),
              a.v == 1, a.t == "ack", a.p == keys.pid, Outcome(rawValue: a.r) != nil,
              RelayAckMAC.verify(a.mac, key: keys.ackKey, pid: a.p, rid: a.rid, result: a.r)
        else { return nil }
        return a
    }
}

// MARK: - Reply (page to Mac)

struct Reply: Codable, Equatable {
    var v = 1
    var t = "reply"
    var p: String
    var rid: String
    var d: String
    var sig: String

    static func parse(line: Data) -> Reply? {
        guard let body = NtfyLine.body(line),
              let r = StrictJSON.decode(Reply.self, from: body, keys: ["v", "t", "p", "rid", "d", "sig"]),
              r.v == 1, r.t == "reply", let raw = Base64URL.decode(r.sig), raw.count == 64 else { return nil }
        return r
    }

    /// The bytes the phone signs. `sid`, `digest`, `exp` and `ct` never travel in the reply: the page
    /// takes them from the decrypted request (`ct` from the exact plaintext it opened) and the Mac
    /// from its own pending table, so a reply verifies only for the text the Mac sealed.
    static func signedMessage(pid: String, rid: String, decision: String, sid: String, digest: String,
                              exp: Int, ct: String) -> Data {
        Data("bellhop-reply-v2\n\(pid)\n\(rid)\n\(decision)\n\(sid)\n\(digest)\n\(exp)\n\(ct)".utf8)
    }
}

// MARK: - Verification

enum ReplyDecision: String, Equatable { case allow, deny }

enum RejectReason: String, Equatable {
    case malformed, wrongPairing = "wrong_pairing", unknownRid = "unknown_rid", replay, expired
    case badSig = "bad_sig", cancelled
}

enum ReplyCheck: Equatable {
    case accept(rid: String, decision: ReplyDecision)
    case reject(RejectReason)
}

/// One entry of the coordinator's pending table, as far as verification needs it.
struct PendingRequest: Equatable {
    enum State: Equatable { case waiting, consumed }

    var rid: String
    var sid: String
    var digest: String
    var exp: Int                           // Unix seconds; the value the phone signed
    var ct: String                         // `contentDigest` of the sealed plaintext, from `RequestDetail.sealed`
    var deadline: TimeInterval             // `RelayClock.uptime` at which the request expires
    var state: State = .waiting
}

enum ReplyVerifier {
    /// The checks run in the order of the guards below; the first failure wins. Pure: it never changes
    /// `pending`. The caller marks the entry `consumed` before answering the waiter and owns `cancelled`.
    /// `clock` is only read for `uptime`, because the phone's clock is never trusted.
    static func check(line: Data, pending: [String: PendingRequest], config: RelayConfig,
                      clock: RelayClock) -> ReplyCheck {
        guard let reply = Reply.parse(line: line) else { return .reject(.malformed) }
        guard let pid = config.pairingId, reply.p == pid else { return .reject(.wrongPairing) }
        guard let entry = pending[reply.rid] else { return .reject(.unknownRid) }
        guard entry.state == .waiting else { return .reject(.replay) }
        guard clock.uptime < entry.deadline else { return .reject(.expired) }
        guard let decision = ReplyDecision(rawValue: reply.d) else { return .reject(.malformed) }
        guard signatureValid(reply, pid: pid, entry: entry, phoneKey: config.phoneKey) else {
            return .reject(.badSig)
        }
        return .accept(rid: reply.rid, decision: decision)
    }

    private static func signatureValid(_ reply: Reply, pid: String, entry: PendingRequest, phoneKey: Data?) -> Bool {
        guard let phoneKey, let key = try? P256.Signing.PublicKey(x963Representation: phoneKey),
              let raw = Base64URL.decode(reply.sig),
              let sig = try? P256.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
        let message = Reply.signedMessage(pid: pid, rid: reply.rid, decision: reply.d, sid: entry.sid,
                                          digest: entry.digest, exp: entry.exp, ct: entry.ct)
        return key.isValidSignature(sig, for: message)
    }
}

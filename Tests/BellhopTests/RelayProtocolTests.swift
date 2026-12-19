import BellhopSupport
import CryptoKit
import Foundation
import Testing
@testable import Bellhop

struct RelayTestClock: RelayClock {
    var now = Date(timeIntervalSince1970: 1_796_471_700)
    var uptime: TimeInterval = 1000
}

/// A phone for tests: a real P-256 key signing exactly what the page signs.
struct RelayTestPhone {
    let key = P256.Signing.PrivateKey()
    var publicKey: Data { key.publicKey.x963Representation }

    func sign(pid: String, rid: String, d: String, sid: String, digest: String, exp: Int,
              ct: String = RelayVectors.ct) -> Data {
        let msg = Reply.signedMessage(pid: pid, rid: rid, decision: d, sid: sid, digest: digest, exp: exp, ct: ct)
        return (try! key.signature(for: msg)).rawRepresentation
    }
}

private enum Fix {
    static let secret = RelayVectors.secret
    static let pid = RelayVectors.pid
    static let rid = RelayVectors.rid
    static let sid = "sess-1"
    static let digest = RelayVectors.toolInputDigest
    static let exp = 1_796_472_000

    static func config(_ phone: RelayTestPhone?) -> RelayConfig { RelayConfig(secret: secret, phoneKey: phone?.publicKey) }

    static func pending(deadline: TimeInterval = 1300, state: PendingRequest.State = .waiting,
                        sid: String = sid, digest: String = digest, ct: String = RelayVectors.ct)
        -> [String: PendingRequest] {
        [rid: PendingRequest(rid: rid, sid: sid, digest: digest, exp: exp, ct: ct, deadline: deadline, state: state)]
    }

    /// An ntfy stream line carrying `body` as its message.
    static func line(_ body: String, event: String = "message", padding: Int = 0) -> Data {
        var obj: [String: Any] = ["id": "abc123", "time": 1_796_471_800, "event": event, "topic": "t",
                                  "message": body]
        if padding > 0 { obj["title"] = String(repeating: "x", count: padding) }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    static func body(p: String = pid, rid: String = rid, d: String = "allow", sig: String) -> String {
        #"{"v":1,"t":"reply","p":"\#(p)","rid":"\#(rid)","d":"\#(d)","sig":"\#(sig)"}"#
    }

    static func signedLine(_ phone: RelayTestPhone, d: String = "allow", signedD: String? = nil, signedSid: String = sid,
                           signedDigest: String = digest, signedCt: String = RelayVectors.ct, p: String = pid) -> Data {
        let sig = phone.sign(pid: pid, rid: rid, d: signedD ?? d, sid: signedSid, digest: signedDigest, exp: exp,
                             ct: signedCt)
        return line(body(p: p, d: d, sig: Base64URL.encode(sig)))
    }
}

@Suite struct ReplyVerifierTests {
    let phone = RelayTestPhone()
    let clock = RelayTestClock()

    func check(_ line: Data, pending: [String: PendingRequest] = Fix.pending(), phone: RelayTestPhone? = nil,
               clock: RelayTestClock? = nil) -> ReplyCheck {
        ReplyVerifier.check(line: line, pending: pending, config: Fix.config(phone ?? self.phone),
                            clock: clock ?? self.clock)
    }

    // MARK: accept

    @Test func validAllowAndDenyAccepted() {
        #expect(check(Fix.signedLine(phone, d: "allow")) == .accept(rid: Fix.rid, decision: .allow))
        #expect(check(Fix.signedLine(phone, d: "deny")) == .accept(rid: Fix.rid, decision: .deny))
    }

    @Test func extraNtfyEnvelopeFieldsAreIgnored() {
        let sig = Base64URL.encode(phone.sign(pid: Fix.pid, rid: Fix.rid, d: "allow", sid: Fix.sid,
                                              digest: Fix.digest, exp: Fix.exp))
        let line = Fix.line(Fix.body(sig: sig), padding: 100)
        #expect(check(line) == .accept(rid: Fix.rid, decision: .allow))
    }

    // MARK: forged and altered signatures

    @Test func oneBitFlipIsBadSig() {
        var sig = phone.sign(pid: Fix.pid, rid: Fix.rid, d: "allow", sid: Fix.sid, digest: Fix.digest, exp: Fix.exp)
        for i in [0, 31, 32, 63] {
            sig[i] ^= 1
            #expect(check(Fix.line(Fix.body(sig: Base64URL.encode(sig)))) == .reject(.badSig))
            sig[i] ^= 1
        }
    }

    @Test func signatureByAnotherKeyIsBadSig() {
        let other = RelayTestPhone()
        #expect(check(Fix.signedLine(other)) == .reject(.badSig))
    }

    @Test func allZeroSignatureIsBadSig() {
        let zeros = Base64URL.encode(Data(count: 64))
        #expect(check(Fix.line(Fix.body(sig: zeros))) == .reject(.badSig))
    }

    @Test(arguments: [0, 1, 32, 63, 65, 96]) func wrongLengthSignatureIsMalformed(_ n: Int) {
        let sig = Base64URL.encode(Data(repeating: 1, count: n))
        #expect(check(Fix.line(Fix.body(sig: sig))) == .reject(.malformed))
    }

    @Test func nonBase64SignatureIsMalformed() {
        #expect(check(Fix.line(Fix.body(sig: "***"))) == .reject(.malformed))
    }

    @Test func signatureForDenyCannotBecomeAllow() {
        #expect(check(Fix.signedLine(phone, d: "allow", signedD: "deny")) == .reject(.badSig))
        #expect(check(Fix.signedLine(phone, d: "deny", signedD: "allow")) == .reject(.badSig))
    }

    @Test func wrongSessionIsBadSig() {
        #expect(check(Fix.signedLine(phone, signedSid: "sess-2")) == .reject(.badSig))
    }

    @Test func changedCommandIsBadSig() throws {
        let other = try #require(canonicalDigest(["command": "rm -rf /"]))
        // The phone signed the request it was shown; the Mac's pending entry holds a different input.
        #expect(check(Fix.signedLine(phone), pending: Fix.pending(digest: other)) == .reject(.badSig))
        #expect(check(Fix.signedLine(phone, signedDigest: other)) == .reject(.badSig))
    }

    @Test func reSealedTextIsBadSig() {
        // The phone signed what it was shown; the Mac sealed something else under the same rid.
        let shown = contentDigest(Data("harmless".utf8))
        #expect(check(Fix.signedLine(phone, signedCt: shown)) == .reject(.badSig))
        #expect(check(Fix.signedLine(phone), pending: Fix.pending(ct: shown)) == .reject(.badSig))
        #expect(check(Fix.signedLine(phone, signedCt: shown), pending: Fix.pending(ct: shown))
                == .accept(rid: Fix.rid, decision: .allow))
    }

    @Test func changedExpiryIsBadSig() {
        var pending = Fix.pending()
        pending[Fix.rid]?.exp += 1
        #expect(check(Fix.signedLine(phone), pending: pending) == .reject(.badSig))
    }

    @Test func noPhoneKeyOrBadKeyIsBadSig() {
        let line = Fix.signedLine(phone)
        let noKey = RelayConfig(secret: Fix.secret)
        #expect(ReplyVerifier.check(line: line, pending: Fix.pending(), config: noKey, clock: clock) == .reject(.badSig))
        let junk = RelayConfig(secret: Fix.secret, phoneKey: Data(repeating: 4, count: 65))
        #expect(ReplyVerifier.check(line: line, pending: Fix.pending(), config: junk, clock: clock) == .reject(.badSig))
    }

    // MARK: state

    @Test func replayedReplyIsReplay() {
        let line = Fix.signedLine(phone)
        var pending = Fix.pending()
        #expect(check(line, pending: pending) == .accept(rid: Fix.rid, decision: .allow))
        pending[Fix.rid]?.state = .consumed             // what the coordinator does on accept
        #expect(check(line, pending: pending) == .reject(.replay))
    }

    @Test func expiredIsExpiredOnTheMacClock() {
        let line = Fix.signedLine(phone)
        #expect(check(line, clock: RelayTestClock(uptime: 1299)) == .accept(rid: Fix.rid, decision: .allow))
        #expect(check(line, clock: RelayTestClock(uptime: 1300)) == .reject(.expired))
        #expect(check(line, clock: RelayTestClock(uptime: 1301)) == .reject(.expired))
    }

    @Test func phoneClockIsIgnored() {
        // `exp` is signed but never compared with wall time: only the monotonic deadline counts.
        let late = RelayTestClock(now: Date(timeIntervalSince1970: Double(Fix.exp) + 99_999), uptime: 1000)
        #expect(check(Fix.signedLine(phone), clock: late) == .accept(rid: Fix.rid, decision: .allow))
    }

    @Test func unknownRidAndWrongPairing() {
        #expect(check(Fix.signedLine(phone), pending: [:]) == .reject(.unknownRid))
        #expect(check(Fix.signedLine(phone, p: "0000000000000000")) == .reject(.wrongPairing))
    }

    @Test func checksRunInTheDocumentedOrder() {
        // wrong pairing beats unknown rid; replay beats expired; expired beats a bad decision field.
        #expect(check(Fix.signedLine(phone, p: "0000000000000000"), pending: [:]) == .reject(.wrongPairing))
        let consumed = Fix.pending(deadline: 0, state: .consumed)
        #expect(check(Fix.signedLine(phone), pending: consumed) == .reject(.replay))
        let always = Fix.line(Fix.body(d: "always", sig: Base64URL.encode(Data(count: 64))))
        #expect(check(always, clock: RelayTestClock(uptime: 5000)) == .reject(.expired))
        #expect(check(always) == .reject(.malformed))
    }

    @Test func invalidSecretMeansWrongPairing() {
        let broken = RelayConfig(secret: Data(count: 5), phoneKey: phone.publicKey)
        #expect(ReplyVerifier.check(line: Fix.signedLine(phone), pending: Fix.pending(), config: broken,
                                    clock: clock) == .reject(.wrongPairing))
    }

    // MARK: Parser table (all malformed)

    @Test func malformedLines() throws {
        let sig = Base64URL.encode(Data(count: 64))
        let ok = Fix.body(sig: sig)
        let cases: [(String, Data)] = [
            ("extra field", Fix.line(#"{"v":1,"t":"reply","p":"\#(Fix.pid)","rid":"\#(Fix.rid)","d":"allow","sig":"\#(sig)","x":1}"#)),
            ("missing sig", Fix.line(#"{"v":1,"t":"reply","p":"\#(Fix.pid)","rid":"\#(Fix.rid)","d":"allow"}"#)),
            ("missing v", Fix.line(#"{"t":"reply","p":"\#(Fix.pid)","rid":"\#(Fix.rid)","d":"allow","sig":"\#(sig)"}"#)),
            ("v is a string", Fix.line(ok.replacingOccurrences(of: #""v":1"#, with: #""v":"1""#))),
            ("v is a bool", Fix.line(ok.replacingOccurrences(of: #""v":1"#, with: #""v":true"#))),
            ("v is 2", Fix.line(ok.replacingOccurrences(of: #""v":1"#, with: #""v":2"#))),
            ("t is hello", Fix.line(ok.replacingOccurrences(of: "reply", with: "hello"))),
            ("rid is a number", Fix.line(ok.replacingOccurrences(of: "\"\(Fix.rid)\"", with: "12"))),
            ("d is null", Fix.line(ok.replacingOccurrences(of: #""allow""#, with: "null"))),
            ("d is an array", Fix.line(ok.replacingOccurrences(of: #""allow""#, with: #"["allow"]"#))),
            ("d is always", Fix.line(Fix.body(d: "always", sig: sig))),
            ("body over 512 bytes", Fix.line(Fix.body(rid: String(repeating: "A", count: 600), sig: sig))),
            ("line over 4096 bytes", Fix.line(ok, padding: 4200)),
            ("event is open", Fix.line(ok, event: "open")),
            ("event is keepalive", Fix.line(ok, event: "keepalive")),
            ("message is not JSON", Fix.line("allow")),
            ("message is an array", Fix.line("[]")),
            ("message is empty", Fix.line("")),
            ("line is not JSON", Data("nope".utf8)),
            ("line is empty", Data()),
            ("line is an array", Data("[]".utf8)),
            ("event missing", Data(#"{"message":"x"}"#.utf8)),
            ("message is a number", Data(#"{"event":"message","message":5}"#.utf8)),
            ("invalid UTF-8", Data(#"{"event":"message","message":"ab"#.utf8) + Data([0xFF, 0xFE]) + Data(#"cd"}"#.utf8)),
        ]
        for (name, line) in cases {
            #expect(check(line) == .reject(.malformed), Comment(rawValue: name))
        }
    }

    @Test func bodyExactlyAtLimitIsStillParsed() {
        // 512 bytes of body passes the size gate; it then fails on content, not size.
        let sig = Base64URL.encode(Data(count: 64))
        let fixed = Fix.body(rid: "", sig: sig).utf8.count
        let body = Fix.body(rid: String(repeating: "A", count: 512 - fixed), sig: sig)
        #expect(body.utf8.count == 512)
        #expect(NtfyLine.body(Fix.line(body)) != nil)
        #expect(NtfyLine.body(Fix.line(body + " ")) == nil)
        #expect(check(Fix.line(body)) == .reject(.unknownRid))
    }
}

@Suite struct RelayMessageTests {
    let keys = try! RelayKeys(secret: RelayVectors.secret)

    // MARK: alert

    @Test func alertTextsAreTheFixedStrings() {
        func text(_ k: AlertMessage.Kind, title: String? = nil) -> String {
            AlertMessage(kind: k, agentLabel: "Claude", sessionTitle: title).text
        }
        #expect(text(.needsYou) == "Claude needs you")
        #expect(text(.finished) == "Claude finished")
        #expect(text(.error) == "Claude hit an error")
        #expect(text(.needsYouAtMac) == "Claude needs you at the Mac")
        #expect(text(.coalesced(3)) == "3 sessions need you")
    }

    @Test func sessionTitleIsCutAndNeverOnCoalesced() {
        let long = String(repeating: "z", count: 90)
        let m = AlertMessage(kind: .needsYou, agentLabel: "Codex", sessionTitle: long)
        #expect(m.text == "Codex needs you \u{00B7} " + String(repeating: "z", count: 40))
        #expect(AlertMessage(kind: .needsYou, agentLabel: "Codex", sessionTitle: "").text == "Codex needs you")
        #expect(AlertMessage(kind: .coalesced(2), agentLabel: "Codex", sessionTitle: "x").text == "2 sessions need you")
    }

    @Test func alertJSONShape() {
        let attention = AlertMessage(kind: .needsYou, agentLabel: "Claude", requestId: "rid1")
            .json(topic: "bhtopic", pageURL: "https://example.test/remote/")
        #expect(Set(attention.keys) == ["topic", "title", "message", "priority", "click"])
        #expect(attention["topic"] as? String == "bhtopic")
        #expect(attention["title"] as? String == "Bellhop")
        #expect(attention["priority"] as? Int == 4)
        #expect(attention["click"] as? String == "https://example.test/remote/#r=rid1")

        let done = AlertMessage(kind: .finished, agentLabel: "Claude").json(topic: "t", pageURL: "https://x/")
        #expect(Set(done.keys) == ["topic", "title", "message", "priority"])
        #expect(done["priority"] as? Int == 3)
        #expect(AlertMessage(kind: .error, agentLabel: "A").priority == 3)
        #expect(AlertMessage(kind: .coalesced(4), agentLabel: "A").priority == 4)
        #expect(AlertMessage(kind: .needsYouAtMac, agentLabel: "A").priority == 4)
    }

    @Test func externalAlertMessagesMatchCanonicalWireVocabularyAndOmitSessionAndClickFields() throws {
        var matchedSignals: [AlertMessage.ExternalSignal] = []
        for (kind, urgency) in ExternalWire.legalPairs {
            let behavior = try #require(ExternalWire.behavior(for: kind, urgency: urgency))
            let signal = AlertMessage.ExternalSignal(behavior)
            if let expected = behavior.ntfyMessage {
                let unwrapped = try #require(signal, Comment(rawValue: "\(kind.rawValue)/\(urgency.rawValue)"))
                #expect(unwrapped.rawValue == expected)
                let expectedPriority = urgency == .attention ? 4 : 3
                #expect(unwrapped.priority == expectedPriority)
                var msg = AlertMessage.external(unwrapped)
                msg.agentLabel = "LeakedAgent"
                msg.sessionTitle = "LeakedTitle"
                msg.requestId = "LeakedRID"
                #expect(msg.text == expected)
                let json = msg.json(topic: "bhtopic", pageURL: "https://example.test/remote/")
                #expect(Set(json.keys) == ["topic", "title", "message", "priority"])
                #expect(json["topic"] as? String == "bhtopic")
                #expect(json["title"] as? String == "Bellhop")
                #expect(json["message"] as? String == expected)
                #expect(json["priority"] as? Int == expectedPriority)
                matchedSignals.append(unwrapped)
            } else {
                #expect(signal == nil, Comment(rawValue: "\(kind.rawValue)/\(urgency.rawValue) must not emit ntfy"))
            }
        }
        #expect(Set(matchedSignals) == Set(AlertMessage.ExternalSignal.allCases))
        #expect(matchedSignals.count == 7)
    }

    // MARK: request detail

    func detail(show: String = "swift build") -> RequestDetail {
        RequestDetail(rid: RelayVectors.rid, sid: "sess-1", agent: "claude", title: "Fix tests", place: "bellhop",
                      tool: "Edit", cat: "edit", show: show, digest: RelayVectors.toolInputDigest,
                      exp: RelayVectors.exp)
    }

    @Test func requestDetailSealsAndOpens() throws {
        let body = try detail().sealed(keys: keys).box
        #expect(RequestDetail.open(body, keys: keys) == detail())
    }

    @Test func sealedCarriesTheDigestOfTheExactPlaintext() throws {
        let sealed = try detail().sealed(keys: keys)
        let plain = try RelayBox.open(sealed.box, key: keys.encKey, pid: keys.pid, kind: .req)
        #expect(sealed.ct == contentDigest(plain))
        #expect(RequestDetail.open(sealed.box, keys: keys) == detail())
        // Different text under the same rid gets a different ct, so a reply for one cannot pass for the other.
        #expect(try detail(show: "rm -rf build").sealed(keys: keys).ct != sealed.ct)
        #expect(try detail().sealed(keys: keys).ct == sealed.ct)
        #expect(throws: RelayError.tooLarge) { try detail(show: String(repeating: "a", count: 5000)).sealed(keys: keys) }
    }

    @Test func requestDetailWireKeys() throws {
        let obj = try #require(JSONSerialization.jsonObject(with: detail().plaintext()) as? [String: Any])
        #expect(Set(obj.keys) == ["v", "t", "rid", "sid", "agent", "title", "where", "tool", "cat", "show",
                                  "digest", "exp"])
        #expect(obj["where"] as? String == "bellhop")
        #expect(obj["exp"] as? Int == RelayVectors.exp)
    }

    @Test func requestDetailShowAllOrNothing() throws {
        let base = try detail(show: "").plaintext().count
        #expect(try detail(show: String(repeating: "a", count: 2600 - base)).plaintext().count == 2600)
        #expect(throws: RelayError.tooLarge) { try detail(show: String(repeating: "a", count: 2601 - base)).plaintext() }
        #expect(throws: RelayError.tooLarge) { try detail(show: String(repeating: "a", count: 5000)).sealed(keys: keys) }
    }

    @Test func requestDetailParserIsStrict() throws {
        let good = try detail().plaintext()
        #expect(RequestDetail.parse(good) != nil)
        var obj = try #require(JSONSerialization.jsonObject(with: good) as? [String: Any])
        func parse(_ o: [String: Any]) -> RequestDetail? { RequestDetail.parse(try! JSONSerialization.data(withJSONObject: o)) }
        var extra = obj; extra["x"] = 1
        #expect(parse(extra) == nil)
        var missing = obj; missing["show"] = nil
        #expect(parse(missing) == nil)
        var badCat = obj; badCat["cat"] = "root"
        #expect(parse(badCat) == nil)
        var shellCat = obj; shellCat["cat"] = "shell"   // no request is ever in this category
        #expect(parse(shellCat) == nil)
        var badV = obj; badV["v"] = 2
        #expect(parse(badV) == nil)
        var badT = obj; badT["t"] = "ack"
        #expect(parse(badT) == nil)
        obj["exp"] = "soon"
        #expect(parse(obj) == nil)
        #expect(RequestDetail.parse(Data("[]".utf8)) == nil)
    }

    @Test func requestDetailOpenRejectsTamperAndWrongPairing() throws {
        let body = try detail().sealed(keys: keys).box
        #expect(RequestDetail.open(body, keys: keys) != nil)
        // Flip one bit of the decoded bytes, so the tamper always changes the data (editing the
        // base64 text can be a no-op on padding bits): nonce, ciphertext and tag each in turn.
        let raw = try #require(Base64URL.decode(body))
        for index in [0, 12, raw.count - 1] {
            var bytes = raw
            bytes[index] ^= 0x01
            #expect(bytes != raw)
            #expect(RequestDetail.open(Base64URL.encode(bytes), keys: keys) == nil)
        }
        let other = try RelayKeys(secret: Data(repeating: 3, count: 32))
        #expect(RequestDetail.open(body, keys: other) == nil)
        // A box sealed as `hello` never opens as a request.
        let hello = try RelayBox.seal(try detail().plaintext(), key: keys.encKey, pid: keys.pid, kind: .hello)
        #expect(RequestDetail.open(hello, keys: keys) == nil)
    }

    // MARK: hello

    func helloLine(_ hello: Hello, event: String = "message") throws -> Data {
        Fix.line(String(decoding: try hello.encoded(), as: UTF8.self), event: event)
    }

    static let nonce = Data(repeating: 9, count: 32)

    @Test func helloRoundTripYieldsThePhoneKeyAndNonce() throws {
        let pub = RelayTestPhone().publicKey
        let hello = try Hello.make(pid: keys.pid, phonePublicKey: pub, pairingNonce: Self.nonce, keys: keys)
        let parsed = try #require(Hello.parse(line: helloLine(hello)))
        #expect(parsed == hello)
        #expect(parsed.contents(keys: keys) == HelloContents(publicKey: pub, nonce: Self.nonce))
        #expect(try hello.encoded().count < NtfyLine.maxBody)
    }

    @Test func helloRejections() throws {
        let pub = RelayTestPhone().publicKey
        func make(_ key: Data, _ nonce: Data = Self.nonce) throws -> Hello {
            try Hello.make(pid: keys.pid, phonePublicKey: key, pairingNonce: nonce, keys: keys)
        }
        let hello = try make(pub)
        #expect(Hello.parse(line: try helloLine(hello, event: "open")) == nil)
        #expect(Hello.parse(line: Data("junk".utf8)) == nil)
        #expect(Hello.parse(line: Fix.line(#"{"v":1,"t":"hello","p":"a","box":"b","x":1}"#)) == nil)
        #expect(Hello.parse(line: Fix.line(#"{"v":1,"t":"reply","p":"a","box":"b"}"#)) == nil)

        // Another pairing's id, a tampered box, and a box that is not a key and nonce all yield nothing.
        let wrongPid = Hello(p: "0000000000000000", box: hello.box)
        #expect(wrongPid.contents(keys: keys) == nil)
        // Flipping any one bit of the sealed box, at every byte, must fail authentication.
        let sealed = try #require(Base64URL.decode(hello.box))
        for index in sealed.indices {
            var flipped = sealed
            flipped[index] ^= 0x01
            #expect(Hello(p: keys.pid, box: Base64URL.encode(flipped)).contents(keys: keys) == nil, "byte \(index)")
        }
        #expect(Hello(p: keys.pid, box: Base64URL.encode(sealed.dropLast(1))).contents(keys: keys) == nil)
        #expect(try make(Data(repeating: 4, count: 64)).contents(keys: keys) == nil)
        #expect(try make(Data(repeating: 4, count: 65)).contents(keys: keys) == nil)
        #expect(try make(pub, Data(repeating: 9, count: 31)).contents(keys: keys) == nil)
        #expect(try make(pub, Data(repeating: 9, count: 33)).contents(keys: keys) == nil)
        func inner(_ json: String) throws -> Hello {
            Hello(p: keys.pid, box: try RelayBox.seal(Data(json.utf8), key: keys.encKey, pid: keys.pid, kind: .hello))
        }
        #expect(try inner(#"{"pub":1}"#).contents(keys: keys) == nil)
        // A hello from before the nonce existed has no `n` and is refused.
        #expect(try inner(#"{"pub":"\#(Base64URL.encode(pub))"}"#).contents(keys: keys) == nil)
        #expect(try inner(#"{"pub":"\#(Base64URL.encode(pub))","n":"\#(Base64URL.encode(Self.nonce))","x":1}"#)
            .contents(keys: keys) == nil)
    }

    // MARK: ack

    @Test func ackRoundTrip() throws {
        for outcome in [Ack.Outcome.applied, .late, .rejected] {
            let ack = Ack.make(keys: keys, rid: RelayVectors.rid, result: outcome)
            #expect(ack.r == outcome.rawValue)
            #expect(Ack.parse(body: try ack.encoded(), keys: keys) == ack)
        }
        #expect(Ack.make(keys: keys, rid: RelayVectors.rid, result: .applied).mac == RelayVectors.ackMac)
    }

    @Test func ackRejections() throws {
        let good = Ack.make(keys: keys, rid: RelayVectors.rid, result: .applied)
        func parse(_ a: Ack) -> Ack? { Ack.parse(body: try! a.encoded(), keys: keys) }
        var tampered = good; tampered.r = "late"
        #expect(parse(tampered) == nil)
        var otherRid = good; otherRid.rid = "AAECAwQFBgcICQoLDA0ODA"
        #expect(parse(otherRid) == nil)
        var otherPid = good; otherPid.p = "0000000000000000"
        #expect(parse(otherPid) == nil)
        var unknown = good; unknown.r = "maybe"
        unknown.mac = RelayAckMAC.mac(key: keys.ackKey, pid: keys.pid, rid: good.rid, result: "maybe")
        #expect(parse(unknown) == nil)
        var badT = good; badT.t = "reply"
        #expect(parse(badT) == nil)
        var badMac = good; badMac.mac = "!!"
        #expect(parse(badMac) == nil)
        #expect(Ack.parse(body: Data(#"{"v":1}"#.utf8), keys: keys) == nil)
    }

    // MARK: config

    @Test func configDefaults() {
        let c = RelayConfig(secret: RelayVectors.secret)
        #expect(c.server == "https://ntfy.sh")
        #expect(c.pageURL == "https://hmetcalfew.github.io/bellhop/remote/")
        #expect(c.onlyWhenAway && c.awayMinutes == 3 && !c.paused && !c.sessionNameOnLockScreen)
        #expect(c.token == nil && !c.canApprove)
        #expect(c.pairingId == RelayVectors.pid)
        #expect(c.alertEnabled(bucket: "claude", moment: "attention"))
        #expect(!c.approvalEnabled(bucket: "claude"))
        #expect(c.categoryEnabled("edit") && c.categoryEnabled("read"))
        #expect(!c.categoryEnabled("shell") && !c.categoryEnabled("net") && !c.categoryEnabled("other"))
    }

    @Test func configOverridesAndRoundTrip() throws {
        var c = RelayConfig(secret: RelayVectors.secret, phoneKey: RelayTestPhone().publicKey)
        c.alerts = ["codex": ["finished": false]]
        c.approval = ["claude": true]
        c.categories = ["net": true, "edit": false]
        c.token = "tk_test"
        c.paused = true
        #expect(!c.alertEnabled(bucket: "codex", moment: "finished"))
        #expect(c.alertEnabled(bucket: "codex", moment: "error"))
        #expect(c.approvalEnabled(bucket: "claude") && !c.approvalEnabled(bucket: "codex"))
        #expect(c.categoryEnabled("net") && !c.categoryEnabled("edit"))
        #expect(c.canApprove)
        let back = try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(c))
        #expect(back == c)
    }

    @Test func configDecodesOlderRecordsWithDefaults() throws {
        let json = #"{"secret":"\#(RelayVectors.secret.base64EncodedString())"}"#
        let c = try JSONDecoder().decode(RelayConfig.self, from: Data(json.utf8))
        #expect(c == RelayConfig(secret: RelayVectors.secret))
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RelayConfig.self, from: Data("{}".utf8)) }
    }

    @Test func configKeepsAnOldShellSwitchWithoutReadingIt() throws {
        let json = #"{"secret":"\#(RelayVectors.secret.base64EncodedString())","categories":{"shell":true,"edit":false}}"#
        let c = try JSONDecoder().decode(RelayConfig.self, from: Data(json.utf8))
        #expect(c.categories == ["shell": true, "edit": false])
        #expect(!c.categoryEnabled("edit") && !c.categoryEnabled("net"))
        let policy = ApprovalPolicyConfig(c)
        #expect(!policy.edits && policy.reads && !policy.net)
    }

    @Test func configWithBadSecretHasNoKeys() {
        let c = RelayConfig(secret: Data(count: 3))
        #expect(c.keys == nil && c.pairingId == nil)
    }
}

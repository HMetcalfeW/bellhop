import CryptoKit
import Foundation
import Testing
@testable import Bellhop

/// The plan section 6.1 vectors, shared with the JavaScript page. Test input only, not secrets.
enum RelayVectors {
    static let secret = Data(0..<32)
    static let pid = "2f250188ab592766"
    static let alertTopic = "bh4tghqz6hchxoiqbbpajhdcgsm57hxvgb"
    static let dataTopic = "bhmhnrvqry27342t5gfm5zqer344etqywq"
    static let replyTopic = "bhs3hqweztwu5b5fxfauxvveh4xdoox5xj"
    static let boxPlaintext = #"{"v":1,"t":"req","rid":"AAECAwQFBgcICQoLDA0ODw"}"#
    static let boxNonce = Data(0..<12)
    static let box = "AAECAwQFBgcICQoLX9Cs9i7SPLxs3dl08iwDlxF7iwTrw8BO34Xf9LvyFY87EVCl3mY9AYDRSXiFrvj2VHaHqSLhmXb5Ymm0FVR-nA"
    static let rid = "AAECAwQFBgcICQoLDA0ODw"
    static let ackMac = "kj2tK4yTxNC6R2SgQXMmddLlo5GRz980iG4pvU1QoCo"
    static let toolInputDigest = "fd1c157696e244f51fc014c5adb8facb307c83a62d0eeee2b3bce56804f02473"
    static let phoneKey = "BKj7e2OSpZh7jVtS6X-gFBBwdp7YMtmR7DbC9B8NUnRBF_mtQ6pXEz69SEEfANb0SAwGRGHfg7QPHQIpwPsVAA4"
    static let sid = "01a24721-2116-74f2-9ae4-2f61b5d05648"
    static let exp = 1_796_472_000
    /// SHA-256 of `boxPlaintext`: the `ct` the signature covers.
    static let ct = "0153e2d843de64488a0fafa5f0223e96142fb5ba2b456fa86a29159e98b2bfbb"
    static let signature = "4hcCNxq4H5labadV7Fmws6obgkRmS2b9EeuZZI3Bhq7DRmiIU08AKgSZ8ArzaVJI6GVT9keQOPbB7rWPD6W_4g"
    static let nMac = Data(0x20..<0x40)
    static let nPhone = Data(0x40..<0x60)
    static let commitment = "fe9503d62f1f2788680b2a092d63da88f14992c1a16ed469fcf8f7639eabe41e"
    static let code = "576511"
    static let commitBox = "AAECAwQFBgcICQoLX9C59i7BdvshytNl5H9A0ww_y1q32cxUrqao1sq8dq1PRVeNpQ80fPCpQAWi6Lu6fYyJfHayQhSMxriuAJAgMHcEMIWyDb8UqdG3nf0ZHHXQS69UYMVg0Q"
    static let revealBox = "AAECAwQFBgcICQoLX9C09i7BWd1dlqov0SU43F42sj7gk7YvrrHWzbv9CaM0Rn24xAQdCa-mNk224Irhc8uQvyk_WyA6K5lh5ghuNP1P3Q"
    static let helloBox = "AAECAwQFBgcICQoLX9C09i7BQdtevLJm0g8g3lkQqjj_ra4pr4vOhrjXEaU3I2W6x28FC6jxLga5vYLnc8vBajD-RlXQ3JzSXJR8Z1k1JevrX_c_yzy1VatcYg98_KGLDJl2_G_Unar25iJZN9P_oO0p_MYXpABGvOkdS4joCeXRLpQUpofDyRJdFU7OMKPFDpI6Sf9rGzIJtKa0KYp3bzVXACqGa6c0QAGkfkLjGg"
}

@Suite struct RelayCryptoTests {
    let keys = try! RelayKeys(secret: RelayVectors.secret)

    // MARK: derivations

    @Test func derivationsMatchVectors() {
        #expect(keys.pid == RelayVectors.pid)
        #expect(keys.alertTopic == RelayVectors.alertTopic)
        #expect(keys.dataTopic == RelayVectors.dataTopic)
        #expect(keys.replyTopic == RelayVectors.replyTopic)
    }

    @Test func topicsAreValidNtfyNames() {
        for topic in [keys.alertTopic, keys.dataTopic, keys.replyTopic] {
            #expect(topic.count == 34)
            #expect(topic.range(of: "^bh[a-z2-7]{32}$", options: .regularExpression) != nil)
        }
        #expect(Set([keys.alertTopic, keys.dataTopic, keys.replyTopic]).count == 3)
    }

    @Test func encAndAckKeysAreDistinct() {
        let enc = keys.encKey.withUnsafeBytes { Data($0) }
        let ack = keys.ackKey.withUnsafeBytes { Data($0) }
        #expect(enc.count == 32 && ack.count == 32)
        #expect(enc != ack)
    }

    @Test func differentSecretDifferentKeys() throws {
        let other = try RelayKeys(secret: Data(repeating: 7, count: 32))
        #expect(other.pid != keys.pid)
        #expect(other.alertTopic != keys.alertTopic)
    }

    @Test(arguments: [0, 16, 31, 33, 64]) func badSecretLengthRejected(_ n: Int) {
        #expect(throws: RelayError.badSecret) { try RelayKeys(secret: Data(repeating: 1, count: n)) }
    }

    // MARK: box

    @Test func boxSealMatchesVector() throws {
        let nonce = try AES.GCM.Nonce(data: RelayVectors.boxNonce)
        let sealed = try RelayBox.seal(Data(RelayVectors.boxPlaintext.utf8), key: keys.encKey,
                                       pid: keys.pid, kind: .req, nonce: nonce)
        #expect(sealed == RelayVectors.box)
    }

    @Test func boxOpensVector() throws {
        let plain = try RelayBox.open(RelayVectors.box, key: keys.encKey, pid: keys.pid, kind: .req)
        #expect(String(decoding: plain, as: UTF8.self) == RelayVectors.boxPlaintext)
    }

    @Test func boxRoundTripUsesFreshNonces() throws {
        let msg = Data("hello".utf8)
        let a = try RelayBox.seal(msg, key: keys.encKey, pid: keys.pid, kind: .hello)
        let b = try RelayBox.seal(msg, key: keys.encKey, pid: keys.pid, kind: .hello)
        #expect(a != b)
        #expect(try RelayBox.open(a, key: keys.encKey, pid: keys.pid, kind: .hello) == msg)
    }

    @Test func tamperedBoxFailsToOpen() throws {
        var raw = try #require(Base64URL.decode(RelayVectors.box))
        for i in [0, 12, raw.count - 1] {                  // nonce, ciphertext, tag
            var bad = raw
            bad[i] ^= 1
            #expect(throws: RelayError.badBox) {
                try RelayBox.open(Base64URL.encode(bad), key: keys.encKey, pid: keys.pid, kind: .req)
            }
        }
        raw.removeLast()
        #expect(throws: RelayError.badBox) {
            try RelayBox.open(Base64URL.encode(raw), key: keys.encKey, pid: keys.pid, kind: .req)
        }
    }

    @Test func boxBoundToPairingAndKind() {
        #expect(throws: RelayError.badBox) {
            try RelayBox.open(RelayVectors.box, key: keys.encKey, pid: "0000000000000000", kind: .req)
        }
        #expect(throws: RelayError.badBox) {
            try RelayBox.open(RelayVectors.box, key: keys.encKey, pid: keys.pid, kind: .hello)
        }
        #expect(throws: RelayError.badBox) {
            try RelayBox.open(RelayVectors.box, key: keys.ackKey, pid: keys.pid, kind: .req)
        }
    }

    @Test(arguments: ["", "!!!!", "AAAA", "AAECAwQFBgcICQoL"]) func garbageBoxRejected(_ body: String) {
        #expect(throws: RelayError.badBox) { try RelayBox.open(body, key: keys.encKey, pid: keys.pid, kind: .req) }
    }

    // MARK: digest

    @Test func digestMatchesVector() {
        #expect(canonicalDigest(["command": "swift build"]) == RelayVectors.toolInputDigest)
    }

    @Test func digestIgnoresKeyOrderAndDoesNotEscapeSlashes() throws {
        let a = try #require(canonicalDigest(["b": 1, "a": "x/y"] as [String: Any]))
        let json = #"{"a":"x/y","b":1}"#
        let expected = SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(a == expected)
        #expect(canonicalDigest(["a": "x/y", "b": 1] as [String: Any]) == a)
    }

    @Test func digestChangesWithInput() {
        #expect(canonicalDigest(["command": "swift build "]) != RelayVectors.toolInputDigest)
    }

    @Test(arguments: [1, "text", NSNull()] as [Any]) func digestRejectsNonContainers(_ value: Any) {
        #expect(canonicalDigest(value) == nil)
    }

    // MARK: pairing code (commit, then reveal)

    @Test func pairingVectorsMatch() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        #expect(PairingCode.commitment(RelayVectors.nMac) == RelayVectors.commitment)
        #expect(PairingCode.code(nMac: RelayVectors.nMac, nPhone: RelayVectors.nPhone, phoneKey: pub) == RelayVectors.code)
        let nonce = try AES.GCM.Nonce(data: RelayVectors.boxNonce)
        #expect(try PairingHandshake.sealCommit(RelayVectors.commitment, keys: keys, nonce: nonce) == RelayVectors.commitBox)
        #expect(try PairingHandshake.sealReveal(RelayVectors.nMac, keys: keys, nonce: nonce) == RelayVectors.revealBox)
        let hello = try Hello.make(pid: keys.pid, phonePublicKey: pub, pairingNonce: RelayVectors.nPhone, keys: keys,
                                   nonce: nonce)
        #expect(hello.box == RelayVectors.helloBox)
    }

    @Test func codeIsSixDigitsAndDependsOnEveryInput() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        func code(_ a: Data = RelayVectors.nMac, _ b: Data = RelayVectors.nPhone, _ k: Data? = nil) -> String? {
            PairingCode.code(nMac: a, nPhone: b, phoneKey: k ?? pub)
        }
        func flipped(_ d: Data, _ i: Int = 0) -> Data { var x = d; x[i] ^= 1; return x }
        #expect(code() == RelayVectors.code)
        #expect(code(flipped(RelayVectors.nMac)) != RelayVectors.code)
        #expect(code(RelayVectors.nMac, flipped(RelayVectors.nPhone)) != RelayVectors.code)
        #expect(code(RelayVectors.nMac, RelayVectors.nPhone, flipped(pub, 64)) != RelayVectors.code)
        for n in 0..<50 {
            let c = try #require(code(Data(repeating: UInt8(n), count: 32)))
            #expect(c.count == 6 && c.allSatisfy(\.isNumber))
        }
    }

    @Test func codeRejectsWrongLengths() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        #expect(PairingCode.code(nMac: RelayVectors.nMac.dropLast(), nPhone: RelayVectors.nPhone, phoneKey: pub) == nil)
        #expect(PairingCode.code(nMac: RelayVectors.nMac, nPhone: RelayVectors.nPhone + [0], phoneKey: pub) == nil)
        #expect(PairingCode.code(nMac: RelayVectors.nMac, nPhone: RelayVectors.nPhone, phoneKey: pub.dropLast()) == nil)
    }

    @Test func commitmentBindsTheNonce() {
        #expect(PairingCode.matches(commitment: RelayVectors.commitment, nMac: RelayVectors.nMac))
        var other = RelayVectors.nMac
        other[31] ^= 1
        #expect(!PairingCode.matches(commitment: RelayVectors.commitment, nMac: other))
        #expect(!PairingCode.matches(commitment: RelayVectors.commitment, nMac: RelayVectors.nMac.dropLast()))
        #expect(!PairingCode.matches(commitment: String(repeating: "0", count: 64), nMac: RelayVectors.nMac))
    }

    @Test func commitAndRevealRoundTripAndAreKindBound() throws {
        #expect(PairingHandshake.openCommit(RelayVectors.commitBox, keys: keys) == RelayVectors.commitment)
        #expect(PairingHandshake.openReveal(RelayVectors.revealBox, keys: keys) == RelayVectors.nMac)
        // Neither opens as the other, as a request, or under another pairing.
        #expect(PairingHandshake.openCommit(RelayVectors.revealBox, keys: keys) == nil)
        #expect(PairingHandshake.openReveal(RelayVectors.commitBox, keys: keys) == nil)
        #expect(RequestDetail.open(RelayVectors.commitBox, keys: keys) == nil)
        let other = try RelayKeys(secret: Data(repeating: 3, count: 32))
        #expect(PairingHandshake.openCommit(RelayVectors.commitBox, keys: other) == nil)
        #expect(PairingHandshake.openCommit("junk", keys: keys) == nil)
    }

    @Test func malformedCommitAndRevealAreRefused() throws {
        func seal(_ json: String, _ kind: RelayBox.Kind) throws -> String {
            try RelayBox.seal(Data(json.utf8), key: keys.encKey, pid: keys.pid, kind: kind)
        }
        #expect(PairingHandshake.openCommit(try seal(#"{"c":"abc"}"#, .commit), keys: keys) == nil)
        #expect(PairingHandshake.openCommit(try seal(#"{"c":"\#(String(repeating: "A", count: 64))"}"#, .commit), keys: keys) == nil)
        #expect(PairingHandshake.openCommit(try seal(#"{"c":"\#(RelayVectors.commitment)","x":1}"#, .commit), keys: keys) == nil)
        let short = Base64URL.encode(RelayVectors.nMac.dropLast())
        #expect(PairingHandshake.openReveal(try seal(#"{"n":"\#(short)"}"#, .reveal), keys: keys) == nil)
        #expect(PairingHandshake.openReveal(try seal(#"{"n":5}"#, .reveal), keys: keys) == nil)
    }

    @Test func contentDigestIsTheSHA256OfTheBytes() {
        #expect(contentDigest(Data(RelayVectors.boxPlaintext.utf8)) == RelayVectors.ct)
        #expect(contentDigest(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: ack MAC

    @Test func ackMacMatchesVector() {
        let mac = RelayAckMAC.mac(key: keys.ackKey, pid: keys.pid, rid: RelayVectors.rid, result: "applied")
        #expect(mac == RelayVectors.ackMac)
        #expect(RelayAckMAC.verify(mac, key: keys.ackKey, pid: keys.pid, rid: RelayVectors.rid, result: "applied"))
    }

    @Test func tamperedAckFailsToVerify() {
        let good = RelayVectors.ackMac
        func verify(_ mac: String, pid: String = RelayVectors.pid, rid: String = RelayVectors.rid,
                    result: String = "applied", key: SymmetricKey? = nil) -> Bool {
            RelayAckMAC.verify(mac, key: key ?? keys.ackKey, pid: pid, rid: rid, result: result)
        }
        #expect(verify(good))
        #expect(!verify(good, result: "late"))
        #expect(!verify(good, rid: "AAECAwQFBgcICQoLDA0ODA"))
        #expect(!verify(good, pid: "0000000000000000"))
        #expect(!verify(good, key: keys.encKey))
        #expect(!verify("not base64 !"))
        #expect(!verify(String(good.dropLast())))
    }

    // MARK: phone signature

    @Test func signatureVectorVerifies() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        let key = try P256.Signing.PublicKey(x963Representation: pub)
        let raw = try #require(Base64URL.decode(RelayVectors.signature))
        #expect(raw.count == 64)
        let message = Reply.signedMessage(pid: RelayVectors.pid, rid: RelayVectors.rid, decision: "allow",
                                          sid: RelayVectors.sid, digest: RelayVectors.toolInputDigest,
                                          exp: RelayVectors.exp, ct: RelayVectors.ct)
        #expect(String(decoding: message, as: UTF8.self) ==
            "bellhop-reply-v2\n2f250188ab592766\nAAECAwQFBgcICQoLDA0ODw\nallow\n"
            + "01a24721-2116-74f2-9ae4-2f61b5d05648\n\(RelayVectors.toolInputDigest)\n1796472000\n\(RelayVectors.ct)")
        #expect(key.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: raw), for: message))
    }

    @Test func signatureVectorFailsForAnyChangedField() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        let key = try P256.Signing.PublicKey(x963Representation: pub)
        let sig = try P256.Signing.ECDSASignature(
            rawRepresentation: try #require(Base64URL.decode(RelayVectors.signature)))
        func ok(decision: String = "allow", sid: String = RelayVectors.sid, exp: Int = RelayVectors.exp,
                ct: String = RelayVectors.ct) -> Bool {
            key.isValidSignature(sig, for: Reply.signedMessage(
                pid: RelayVectors.pid, rid: RelayVectors.rid, decision: decision, sid: sid,
                digest: RelayVectors.toolInputDigest, exp: exp, ct: ct))
        }
        #expect(ok())
        #expect(!ok(decision: "deny"))
        #expect(!ok(sid: "other"))
        #expect(!ok(exp: RelayVectors.exp + 1))
        #expect(!ok(ct: contentDigest(Data(#"{"v":1,"t":"req","rid":"x","show":"harmless"}"#.utf8))))
        #expect(!ok(ct: ""))
    }

    // MARK: encodings

    @Test func base64URLRoundTripAndStrictness() throws {
        for n in 0..<20 {
            let data = Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 250) })
            let text = Base64URL.encode(data)
            #expect(!text.contains { "+/=".contains($0) })
            #expect(Base64URL.decode(text) == data)
        }
        #expect(Base64URL.decode("AAECAwQFBgcICQoLDA0ODw") == Data(0..<16))
        #expect(Base64URL.decode("AAECAwQFBgcICQoLDA0ODw==") == nil)   // padding
        #expect(Base64URL.decode("A+/A") == nil)                         // standard alphabet
        #expect(Base64URL.decode("AAECA") == nil)                        // impossible length
        #expect(Base64URL.decode("AB") == nil)                           // non-zero trailing bits
        #expect(Base64URL.decode("AA AA") == nil)
        #expect(Base64URL.decode("") == Data())
    }

    @Test func base32KnownValues() {
        // RFC 4648 test vectors, lowercased and unpadded.
        let cases: [(String, String)] = [("", ""), ("f", "my"), ("fo", "mzxq"), ("foo", "mzxw6"),
                                         ("foob", "mzxw6yq"), ("fooba", "mzxw6ytb"), ("foobar", "mzxw6ytboi")]
        for (input, expected) in cases { #expect(Base32.encode(Data(input.utf8)) == expected) }
    }
}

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
    static let phoneKey = "BEfkPMF8eGH3fLHnOAhO5NByK4dSjQVhzPTqP3tdTIHo5OTZtgmJ_2lVwtm0YaOrdyam1R_vSSoG6DliHJ-HQfU"
    static let sid = "01a24721-2116-74f2-9ae4-2f61b5d05648"
    static let exp = 1_796_472_000
    static let signature = "ub2U-368oBajnCYBbNT3FW_FYewm629wPidnaHkBrUKT1NXd_TuxdpsItnp5xPx6WzFI-zWNM3mYzq6CXDKGeA"
    static let sas = "597115"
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

    // MARK: SAS

    @Test func sasMatchesVector() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        #expect(pub.count == 65)
        #expect(sas(RelayVectors.secret, pub) == RelayVectors.sas)
    }

    @Test func sasIsSixDigitsAndDependsOnBothInputs() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        var other = pub
        other[10] ^= 1
        #expect(sas(RelayVectors.secret, other) != RelayVectors.sas)
        #expect(sas(Data(repeating: 9, count: 32), pub) != RelayVectors.sas)
        for n in 0..<50 {
            let code = sas(Data(repeating: UInt8(n), count: 32), pub)
            #expect(code.count == 6 && code.allSatisfy(\.isNumber))
        }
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
                                          exp: RelayVectors.exp)
        #expect(String(decoding: message, as: UTF8.self) ==
            "bellhop-reply-v1\n2f250188ab592766\nAAECAwQFBgcICQoLDA0ODw\nallow\n"
            + "01a24721-2116-74f2-9ae4-2f61b5d05648\n\(RelayVectors.toolInputDigest)\n1796472000")
        #expect(key.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: raw), for: message))
    }

    @Test func signatureVectorFailsForAnyChangedField() throws {
        let pub = try #require(Base64URL.decode(RelayVectors.phoneKey))
        let key = try P256.Signing.PublicKey(x963Representation: pub)
        let sig = try P256.Signing.ECDSASignature(
            rawRepresentation: try #require(Base64URL.decode(RelayVectors.signature)))
        func ok(decision: String = "allow", sid: String = RelayVectors.sid, exp: Int = RelayVectors.exp) -> Bool {
            key.isValidSignature(sig, for: Reply.signedMessage(
                pid: RelayVectors.pid, rid: RelayVectors.rid, decision: decision, sid: sid,
                digest: RelayVectors.toolInputDigest, exp: exp))
        }
        #expect(ok())
        #expect(!ok(decision: "deny"))
        #expect(!ok(sid: "other"))
        #expect(!ok(exp: RelayVectors.exp + 1))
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

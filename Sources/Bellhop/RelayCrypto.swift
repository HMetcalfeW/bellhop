import CryptoKit
import Foundation

// Phone relay cryptography (plan sections 3.3 and 3.4). Pure: no I/O, no clock, no globals.
// Every function here has a fixed cross-implementation vector in plan section 6.1.

enum RelayError: Error, Equatable {
    case badSecret          // S is not 32 bytes
    case badEncoding        // not canonical unpadded base64url
    case badBox             // too short, wrong tag, wrong key, or wrong associated data
    case tooLarge           // plaintext over the 2,600 byte show-all-or-nothing limit
    case badKey             // not a valid X9.63 P-256 public key
}

// MARK: - Encodings

/// RFC 4648 section 5, no padding. Decoding is strict: any other character, a length that cannot
/// occur, or non-zero trailing bits is rejected, so every value has exactly one spelling.
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        guard text.utf8.count % 4 != 1 else { return nil }
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: b64), encode(data) == text else { return nil }
        return data
    }
}

/// RFC 4648 section 6, lowercase, no padding (topic names).
enum Base32 {
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)

    static func encode(_ data: Data) -> String {
        var out: [UInt8] = []
        var buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Key derivation

/// Everything derived from the pairing secret `S` with HKDF-SHA256 (plan 3.3).
struct RelayKeys {
    static let salt = Data("bellhop-relay-v1".utf8)

    let pid: String
    let alertTopic: String
    let dataTopic: String
    let replyTopic: String
    let encKey: SymmetricKey
    let ackKey: SymmetricKey

    init(secret: Data) throws {
        guard secret.count == 32 else { throw RelayError.badSecret }
        let ikm = SymmetricKey(data: secret)
        func derive(_ label: String, _ count: Int) -> Data {
            let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Self.salt,
                                             info: Data(label.utf8), outputByteCount: count)
            return key.withUnsafeBytes { Data($0) }
        }
        func topic(_ label: String) -> String { "bh" + Base32.encode(derive(label, 20)) }
        pid = derive("pid", 8).map { String(format: "%02x", $0) }.joined()
        alertTopic = topic("topic-alert")
        dataTopic = topic("topic-data")
        replyTopic = topic("topic-reply")
        encKey = SymmetricKey(data: derive("enc", 32))
        ackKey = SymmetricKey(data: derive("ack", 32))
    }
}

// MARK: - Box (Mac to page: request details; page to Mac: hello)

/// `base64url(nonce(12) || AES-256-GCM ciphertext || tag(16))`, associated data
/// `bellhop-v1|<pid>|<kind>` (plan 3.4).
enum RelayBox {
    enum Kind: String { case req, hello, commit, reveal }

    static func aad(pid: String, kind: Kind) -> Data { Data("bellhop-v1|\(pid)|\(kind.rawValue)".utf8) }

    /// `nonce` is injectable for the published vector; production callers leave it nil.
    static func seal(_ plaintext: Data, key: SymmetricKey, pid: String, kind: Kind,
                     nonce: AES.GCM.Nonce? = nil) throws -> String {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce ?? AES.GCM.Nonce(),
                                   authenticating: aad(pid: pid, kind: kind))
        guard let combined = box.combined else { throw RelayError.badBox }
        return Base64URL.encode(combined)
    }

    static func open(_ body: String, key: SymmetricKey, pid: String, kind: Kind) throws -> Data {
        guard let raw = Base64URL.decode(body), raw.count >= 12 + 16,
              let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad(pid: pid, kind: kind))
        else { throw RelayError.badBox }
        return plain
    }
}

// MARK: - Digest, SAS, ack MAC

/// SHA-256 (lowercase hex) of `tool_input` re-serialised with sorted keys and unescaped slashes.
/// Nil when the value is not a JSON object or array.
func canonicalDigest(_ toolInput: Any) -> String? {
    guard JSONSerialization.isValidJSONObject(toolInput),
          let data = try? JSONSerialization.data(withJSONObject: toolInput,
                                                 options: [.sortedKeys, .withoutEscapingSlashes])
    else { return nil }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// SHA-256, lowercase hex, of the exact plaintext bytes sealed into a request (plan 3.5 `ct`).
/// The phone signs it, so the Mac accepts an approval only for the text it sealed.
func contentDigest(_ plaintext: Data) -> String {
    SHA256.hash(data: plaintext).map { String(format: "%02x", $0) }.joined()
}

/// The comparison code of plan 3.3 step 4, built so that neither side can grind it: the Mac
/// commits to `nMac` before it sees the phone's key and nonce, and reveals `nMac` only afterwards.
enum PairingCode {
    static let nonceLength = 32

    /// The Mac's commitment, lowercase hex.
    static func commitment(_ nMac: Data) -> String {
        contentDigest(Data("bellhop-commit-v1".utf8) + nMac)
    }

    /// The phone checks a revealed `nMac` against the commitment it saw first.
    static func matches(commitment: String, nMac: Data) -> Bool {
        nMac.count == nonceLength && self.commitment(nMac) == commitment
    }

    /// First four bytes, big-endian, of `SHA256("bellhop-sas-v2" || nMac || nPhone || pub)`,
    /// modulo 1,000,000, zero-padded. Nil unless both nonces are 32 bytes and `pub` is 65.
    static func code(nMac: Data, nPhone: Data, phoneKey: Data) -> String? {
        guard nMac.count == nonceLength, nPhone.count == nonceLength, phoneKey.count == 65 else { return nil }
        let input = Data("bellhop-sas-v2".utf8) + nMac + nPhone + phoneKey
        let head = SHA256.hash(data: input).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06d", head % 1_000_000)
    }
}

/// Acknowledgements on the data topic are authenticated with `K_ack` (plan 3.5).
enum RelayAckMAC {
    static func message(pid: String, rid: String, result: String) -> Data {
        Data("bellhop-ack-v1\n\(pid)\n\(rid)\n\(result)".utf8)
    }

    static func mac(key: SymmetricKey, pid: String, rid: String, result: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: message(pid: pid, rid: rid, result: result), using: key)
        return Base64URL.encode(Data(code))
    }

    /// Constant-time comparison.
    static func verify(_ mac: String, key: SymmetricKey, pid: String, rid: String, result: String) -> Bool {
        guard let tag = Base64URL.decode(mac) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: message(pid: pid, rid: rid, result: result),
                                                      using: key)
    }
}

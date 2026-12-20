import CoreFoundation
import CryptoKit
import Foundation

struct CompanionEnrollment: Codable, Equatable {
    let vapidKey: Data
    var subscription: WebPushSubscription?
    var practiced = false
    var expired = false

    var ready: Bool { practiced && subscription != nil && !expired }

    var valid: Bool {
        (try? P256.Signing.PrivateKey(rawRepresentation: vapidKey)) != nil
            && (subscription.map(WebPush.valid) ?? true)
            && (!practiced || subscription != nil) && (!expired || subscription == nil)
    }
}

enum CompanionStatus: Equatable {
    case waitingForSubscription, needsPractice, practicing, practiceFailed, ready, subscriptionExpired
}

enum CompanionControl: Equatable {
    case confirm(nonce: String)
    case subscribe(challenge: String, WebPushSubscription)
    case themeRequest(nonce: String)

    private struct Envelope: Decodable {
        let v: Int
        let t, p, box, sig: String
    }

    static func signedMessage(pid: String, box: String) -> Data {
        Data("bellhop-companion-v1\n\(pid)\n\(box)".utf8)
    }

    static func open(_ line: Data, keys: RelayKeys, phoneKey: Data) -> Self? {
        guard let body = NtfyLine.companionBody(line),
              let header = flatJSON(body), Set(header.keys) == ["v", "t", "p", "box", "sig"],
              let wire = StrictJSON.decode(Envelope.self, from: body, keys: ["v", "t", "p", "box", "sig"]),
              wire.v == 1, wire.t == "companion", wire.p == keys.pid,
              let raw = Base64URL.decode(wire.sig), raw.count == 64,
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: raw),
              let pub = try? P256.Signing.PublicKey(x963Representation: phoneKey),
              pub.isValidSignature(signature, for: signedMessage(pid: wire.p, box: wire.box)),
              let plain = try? RelayBox.open(wire.box, key: keys.encKey, pid: keys.pid, kind: .companion),
              let fields = flatJSON(plain),
              let version = fields["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version == 1 else { return nil }
        switch fields["t"] as? String {
        case "confirm", "themeRequest":
            guard Set(fields.keys) == ["v", "t", "nonce"], let nonce = nonce(fields["nonce"]) else { return nil }
            return fields["t"] as? String == "confirm" ? .confirm(nonce: nonce) : .themeRequest(nonce: nonce)
        case "subscribe":
            guard Set(fields.keys) == ["v", "t", "challenge", "endpoint", "p256dh", "auth"],
                  let challenge = nonce(fields["challenge"]), let endpoint = fields["endpoint"] as? String,
                  let p256dh = fields["p256dh"] as? String, let auth = fields["auth"] as? String else { return nil }
            let subscription = WebPushSubscription(endpoint: endpoint, p256dh: p256dh, auth: auth)
            guard WebPush.valid(subscription) else { return nil }
            return .subscribe(challenge: challenge, subscription)
        default:
            return nil
        }
    }

    /// JSONSerialization coalesces duplicate object keys. All control objects are flat, so each
    /// unquoted colon must account for one distinct key.
    private static func flatJSON(_ data: Data) -> [String: Any]? {
        guard String(data: data, encoding: .utf8) != nil,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var quoted = false
        var escaped = false
        var separators = 0
        for byte in data {
            if escaped {
                escaped = false
            } else if quoted, byte == 0x5c {
                escaped = true
            } else if byte == 0x22 {
                quoted.toggle()
            } else if !quoted, byte == 0x3a {
                separators += 1
            }
        }
        return separators == fields.count ? fields : nil
    }

    private static func nonce(_ value: Any?) -> String? {
        guard let value = value as? String, Base64URL.decode(value)?.count == 16 else { return nil }
        return value
    }

    static func box(_ fields: [String: Any], keys: RelayKeys) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return nil }
        return try? RelayBox.seal(data, key: keys.encKey, pid: keys.pid, kind: .companion)
    }
}

struct CompanionPush: Encodable {
    enum Kind: String, Encodable { case claude, codex, practice, bellhop }

    let v = 1
    let kind: Kind
    let rid: String?

    func encoded() -> Data? {
        if let rid {
            guard kind != .bellhop, Base64URL.decode(rid)?.count == 16 else { return nil }
        } else if kind == .practice {
            return nil
        }
        return try? StrictJSON.encode(self)
    }
}

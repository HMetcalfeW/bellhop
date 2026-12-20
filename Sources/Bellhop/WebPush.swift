import CryptoKit
import Foundation

struct WebPushSubscription: Codable, Equatable, Sendable {
    let endpoint, p256dh, auth: String
}

enum WebPushResult: Sendable, Equatable { case accepted, expired, failed }

enum WebPush {
    private static let timeout: TimeInterval = 5
    private static let ttl = 30
    private static let vapidLifetime: TimeInterval = 300
    private static let contact = "https://github.com/HMetcalfeW/bellhop"

    static func valid(_ subscription: WebPushSubscription) -> Bool {
        destination(subscription) != nil
    }

    static func send(subscription: WebPushSubscription, privateKey: Data, payload: Data) async -> WebPushResult {
        await send(subscription: subscription, privateKey: privateKey, payload: payload, now: Date(),
                   configuration: .ephemeral)
    }

    static func send(subscription: WebPushSubscription, privateKey: Data, payload: Data,
                     now: Date, configuration: URLSessionConfiguration) async -> WebPushResult {
        guard !Task.isCancelled, let destination = destination(subscription),
              let message = pushMessage(payload),
              privateKey.count == 32,
              let signingKey = try? P256.Signing.PrivateKey(rawRepresentation: privateKey),
              let authorization = try? authorization(for: destination.origin, signedBy: signingKey, now: now)
        else { return .failed }

        do {
            var random = SystemRandomNumberGenerator()
            let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &random) })
            let body = try encrypt(message, receiver: destination.receiver, auth: destination.auth,
                                   sender: P256.KeyAgreement.PrivateKey(), salt: salt)
            var request = URLRequest(url: destination.url, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.httpBody = body
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(String(ttl), forHTTPHeaderField: "TTL")
            try Task.checkCancellation()
            return try await post(request, configuration: configuration)
        } catch {
            return .failed
        }
    }

    private struct Destination {
        let url: URL
        let origin: String
        let receiver: P256.KeyAgreement.PublicKey
        let auth: Data
    }

    private static func destination(_ subscription: WebPushSubscription) -> Destination? {
        guard let (url, origin) = endpoint(subscription.endpoint),
              subscription.p256dh.utf8.count == 87, let bytes = Base64URL.decode(subscription.p256dh),
              bytes.count == 65, bytes.first == 0x04,
              let receiver = try? P256.KeyAgreement.PublicKey(x963Representation: bytes),
              subscription.auth.utf8.count == 22, let auth = Base64URL.decode(subscription.auth),
              auth.count == 16 else { return nil }
        return Destination(url: url, origin: origin, receiver: receiver, auth: auth)
    }

    private static func endpoint(_ endpoint: String) -> (URL, String)? {
        guard endpoint.utf8.count <= 2_048,
              endpoint.utf8.allSatisfy({ (0x21...0x7e).contains($0) && $0 != 0x5c }),
              let components = URLComponents(string: endpoint),
              let scheme = components.scheme, scheme.lowercased() == "https",
              let rawHost = components.percentEncodedHost,
              components.user == nil, components.password == nil, components.fragment == nil,
              components.port == nil || components.port == 443,
              components.percentEncodedPath.count > 1,
              let url = components.url, url.absoluteString == endpoint else { return nil }

        let host = rawHost.lowercased()
        let suffix = ".push.apple.com"
        let authority = endpoint.dropFirst(scheme.utf8.count + 3).prefix { $0 != "/" }
        guard host.hasSuffix(suffix), host.utf8.count <= 253,
              authority == rawHost || authority == rawHost + ":443",
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isDNSLabel)
        else { return nil }
        return (url, "https://\(host)")
    }

    private static func isDNSLabel(_ label: Substring) -> Bool {
        (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2d }
    }

    private struct Message: Codable {
        enum Kind: String, Codable { case claude, codex, practice, bellhop }
        let v: Int
        let kind: Kind
        let rid: String?
    }

    private static func pushMessage(_ payload: Data) -> Data? {
        guard payload.count <= 128, let json = String(data: payload, encoding: .utf8),
              json.range(of: #"[{,]\s*"v"\s*:\s*1\s*[,}]"#, options: .regularExpression) != nil else { return nil }
        // The allowed members contain no commas. Counting the separators also rejects duplicate keys.
        let members = payload.split(separator: 0x2c)
        let keys: Set<String> = ["v", "kind"]
        let message: Message?
        switch members.count {
        case 2: message = StrictJSON.decode(Message.self, from: payload, keys: keys)
        case 3: message = StrictJSON.decode(Message.self, from: payload, keys: keys.union(["rid"]))
        default: return nil
        }
        guard let message, message.v == 1 else { return nil }
        if members.count == 3 {
            guard message.kind != .bellhop, let rid = message.rid,
                  rid.utf8.count == 22, Base64URL.decode(rid)?.count == 16 else { return nil }
        } else if message.kind == .practice {
            return nil
        }
        return try? StrictJSON.encode(message)
    }

    private struct Claims: Encodable {
        let aud: String
        let exp: Int
        let sub: String
    }

    private static func authorization(for origin: String, signedBy key: P256.Signing.PrivateKey,
                                      now: Date) throws -> String {
        let header = Base64URL.encode(Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8))
        let claims = Claims(aud: origin, exp: Int(now.timeIntervalSince1970 + vapidLifetime), sub: contact)
        let signingInput = "\(header).\(Base64URL.encode(try StrictJSON.encode(claims)))"
        let signature = try key.signature(for: Data(signingInput.utf8))
        let token = "\(signingInput).\(Base64URL.encode(signature.rawRepresentation))"
        let publicKey = Base64URL.encode(key.publicKey.x963Representation)
        return "vapid t=\(token), k=\(publicKey)"
    }

    // RFC 8291 uses one RFC 8188 record. The caller provides a fresh sender key and salt.
    static func encrypt(_ payload: Data, receiver: P256.KeyAgreement.PublicKey, auth: Data,
                        sender: P256.KeyAgreement.PrivateKey, salt: Data) throws -> Data {
        let publicKey = sender.publicKey.x963Representation
        let secret = try sender.sharedSecretFromKeyAgreement(with: receiver)
        let info = Data("WebPush: info\0".utf8) + receiver.x963Representation + publicKey
        let ikm = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: info, outputByteCount: 32)
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: ikm, salt: salt)
        let key = HKDF<SHA256>.expand(pseudoRandomKey: prk, info: Data("Content-Encoding: aes128gcm\0".utf8),
                                     outputByteCount: 16)
        let nonceKey = HKDF<SHA256>.expand(pseudoRandomKey: prk, info: Data("Content-Encoding: nonce\0".utf8),
                                          outputByteCount: 12)
        let nonce = try nonceKey.withUnsafeBytes { try AES.GCM.Nonce(data: Data($0)) }
        let record = try AES.GCM.seal(payload + Data([0x02]), using: key, nonce: nonce)
        let header = salt + Data([0, 0, 0x10, 0, UInt8(publicKey.count)]) + publicKey
        return header + record.ciphertext + record.tag
    }

    static func sessionConfiguration(_ base: URLSessionConfiguration) -> URLSessionConfiguration {
        let config = NtfyTransport.makeConfiguration(base: base, timeout: timeout, total: timeout)
        config.waitsForConnectivity = false
        return config
    }

    private static func post(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> WebPushResult {
        let session = URLSession(configuration: sessionConfiguration(configuration), delegate: WebPushDelegate(),
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.bytes(for: request)
        try Task.checkCancellation()
        switch (response as? HTTPURLResponse)?.statusCode {
        case let code? where (200..<300).contains(code): return .accepted
        case 404?, 410?: return .expired
        default: return .failed
        }
    }
}

private final class WebPushDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(serverTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

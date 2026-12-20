import CryptoKit
import Foundation
import Testing
@testable import Bellhop

struct WebPushTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let receiver = P256.KeyAgreement.PrivateKey()
    private let signer = P256.Signing.PrivateKey()
    private let auth = Data(repeating: 0x37, count: 16)
    private let rid = Base64URL.encode(Data(repeating: 0x42, count: 16))

    private func subscription(_ url: String, p256dh: String? = nil, auth: String? = nil) -> WebPushSubscription {
        WebPushSubscription(endpoint: url, p256dh: p256dh ?? Base64URL.encode(receiver.publicKey.x963Representation),
                            auth: auth ?? Base64URL.encode(self.auth))
    }

    private func send(_ url: String, payload: String = #"{"v":1,"kind":"bellhop"}"#,
                      privateKey: Data? = nil) async -> WebPushResult {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WebPushStub.self]
        return await WebPush.send(subscription: subscription(url), privateKey: privateKey ?? signer.rawRepresentation,
                                  payload: Data(payload.utf8), now: now, configuration: config)
    }

    @Test(arguments: [
        "https://web.push.apple.com/opaque",
        "HTTPS://WEB.PUSH.APPLE.COM/opaque",
        "https://region.web.push.apple.com:443/subscription%2Fid?opaque=value"
    ])
    func acceptsAppleSubscriptions(_ endpoint: String) {
        #expect(WebPush.valid(subscription(endpoint)))
    }

    @Test(arguments: [
        "http://web.push.apple.com/opaque",
        "https://push.apple.com/opaque",
        "https://push.apple.com.example.test/opaque",
        "https://evilpush.apple.com/opaque",
        "https://web.push.apple.com./opaque",
        "https://web..push.apple.com/opaque",
        "https://-web.push.apple.com/opaque",
        "https://web_.push.apple.com/opaque",
        "https://%77eb.push.apple.com/opaque",
        "https://web.push.apple.com:8443/opaque",
        "https://web.push.apple.com:/opaque",
        "https://web.push.apple.com/#opaque",
        "https://web.push.apple.com",
        "https://web.push.apple.com/",
        "https://web.push.apple.com/opaque#",
        "https://user@web.push.apple.com/opaque",
        "https://@web.push.apple.com/opaque",
        "https://web.push.apple.com@evil.test/opaque",
        "https://web.push.apple.com\\@evil.test/opaque",
        "https://web.push.apple.com/in valid",
        "https://web.push.apple.com/invalid%",
        "https://127.0.0.1/opaque"
    ])
    func refusesUntrustedEndpoints(_ endpoint: String) {
        #expect(!WebPush.valid(subscription(endpoint)))
    }

    @Test func rejectsMalformedSubscriptionKeysAndOversizedEndpoint() {
        let url = "https://validate.push.apple.com/endpoint"
        let point = receiver.publicKey.x963Representation
        #expect(!WebPush.valid(subscription(url, p256dh: Base64URL.encode(point) + "=")))
        #expect(!WebPush.valid(subscription(url, p256dh: Base64URL.encode(point.dropFirst()))))
        #expect(!WebPush.valid(subscription(url, p256dh: Base64URL.encode(Data([4]) + Data(repeating: 0, count: 64)))))
        #expect(!WebPush.valid(subscription(url, auth: Base64URL.encode(auth.dropLast()))))
        #expect(!WebPush.valid(subscription(url, auth: Base64URL.encode(auth) + "=")))
        #expect(!WebPush.valid(subscription(url + String(repeating: "a", count: 2_048))))
    }

    @Test func matchesRFC8291MessageEncryptionVector() throws {
        // RFC 8291 section 5 and Appendix A publish these synthetic inputs.
        let sender = try P256.KeyAgreement.PrivateKey(rawRepresentation:
            #require(Base64URL.decode("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")))
        let receiver = try P256.KeyAgreement.PublicKey(x963Representation:
            #require(Base64URL.decode("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4")))
        let plain = try #require(Base64URL.decode("V2hlbiBJIGdyb3cgdXAsIEkgd2FudCB0byBiZSBhIHdhdGVybWVsb24"))
        let salt = try #require(Base64URL.decode("DGv6ra1nlYgDCS1FRnbzlw"))
        let auth = try #require(Base64URL.decode("BTBZMqHH6r4Tts7J_aSIgg"))
        let body = try WebPush.encrypt(plain, receiver: receiver, auth: auth, sender: sender, salt: salt)
        #expect(Base64URL.encode(body) ==
            "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml" +
            "mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT" +
            "pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
    }

    @Test func postsPrivatePayloadWithCorrectOriginAndIndependentFreshKeyingMaterial() async throws {
        let host = "message.push.apple.com"
        let endpoint = "https://\(host):443/opaque?token=abc"
        let capture = WebPushStub.stub(host, .status(201))
        defer { WebPushStub.remove(host) }
        let payload = """
            {"kind":"codex","rid":"\(rid)","v":1}
            """
        #expect(await send(endpoint, payload: payload) == .accepted)
        #expect(await send(endpoint, payload: payload) == .accepted)
        let requests = capture.requests
        try #require(requests.count == 2)
        let sent = requests[0]
        #expect(sent.request.httpMethod == "POST")
        #expect(sent.request.url?.path == "/opaque")
        #expect(sent.request.url?.query == "token=abc")
        #expect(sent.request.value(forHTTPHeaderField: "Content-Encoding") == "aes128gcm")
        #expect(sent.request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(sent.request.value(forHTTPHeaderField: "TTL") == "30")
        #expect(!sent.request.httpShouldHandleCookies)
        #expect(sent.request.timeoutInterval == 5)
        try #require(requests.allSatisfy { $0.body.count > 103 })
        #expect(sent.body.prefix(16) != requests[1].body.prefix(16))
        #expect(sent.body[21..<86] != requests[1].body[21..<86])
        #expect(sent.body[21..<86] != signer.publicKey.x963Representation)
        #expect(try decrypt(sent.body) == Data(payload.utf8))
        #expect(try decrypt(requests[1].body) == Data(payload.utf8))
        try checkVAPID(sent.request, origin: "https://\(host)")
    }

    @Test func malformedPayloadAndSigningKeyNeverSend() async {
        let host = "bad-message.push.apple.com"
        let url = "https://\(host)/endpoint"
        let capture = WebPushStub.stub(host, .status(201))
        defer { WebPushStub.remove(host) }
        let invalid = [
            "", "null", "[]", #"{"v":2,"kind":"claude"}"#, #"{"v":true,"kind":"claude"}"#,
            #"{"v":1.0,"kind":"claude"}"#, #"{"v":1e0,"kind":"claude"}"#,
            #"{"v":"1","kind":"claude"}"#, #"{"v":1,"kind":"command"}"#,
            #"{"v":1,"kind":"claude","title":"private"}"#,
            #"{"v":1,"v":1,"kind":"claude"}"#,
            #"{"v":1,"kind":"practice"}"#,
            #"{"v":1,"kind":"practice","rid":null}"#,
            #"{"v":1,"kind":"practice","rid":"https://example.test"}"#,
            #"{"v":1,"kind":"practice","rid":"AAAAAAAAAAAAAAAAAAAAAB"}"#,
            "{\"v\":1,\"kind\":\"bellhop\",\"rid\":\"\(rid)\"}",
            #"{"v":1,"kind":"bellhop"}"# + String(repeating: " ", count: 128)
        ]
        for payload in invalid {
            #expect(await send(url, payload: payload) == .failed)
        }
        #expect(await send(url, privateKey: Data(repeating: 0, count: 32)) == .failed)
        #expect(await send(url, privateKey: Data([1])) == .failed)
        #expect(capture.requests.isEmpty)
    }

    @Test(arguments: [200, 204, 301, 400, 401, 403, 404, 410, 429, 500])
    func mapsStatusToOnlyThePublicResult(_ code: Int) async {
        let host = "status-\(code).push.apple.com"
        let capture = WebPushStub.stub(host, .status(code))
        defer { WebPushStub.remove(host) }
        let result = await send("https://\(host)/endpoint")
        let expected: WebPushResult
        switch code {
        case 200, 204: expected = .accepted
        case 404, 410: expected = .expired
        default: expected = .failed
        }
        #expect(result == expected)
        #expect(capture.requests.count == 1)
    }

    @Test func refusesRedirectEvenToAnotherAppleEndpoint() async throws {
        let host = "redirect.push.apple.com"
        let target = "redirect-target.push.apple.com"
        let redirect = try #require(URL(string: "https://\(target)/endpoint"))
        let source = WebPushStub.stub(host, .redirect(redirect))
        let destination = WebPushStub.stub(target, .status(201))
        defer { WebPushStub.remove(host); WebPushStub.remove(target) }
        #expect(await send("https://\(host)/endpoint") == .failed)
        #expect(source.requests.count == 1)
        #expect(destination.requests.isEmpty)
    }

    @Test func transportUsesBoundedTimeoutAndOmitsSessionStorage() async {
        let base = URLSessionConfiguration.ephemeral
        let config = WebPush.sessionConfiguration(base)
        #expect(config.timeoutIntervalForRequest == 5)
        #expect(config.timeoutIntervalForResource == 5)
        #expect(!config.waitsForConnectivity)
        #expect(config.httpCookieStorage == nil)
        #expect(!config.httpShouldSetCookies)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalCacheData)
        let host = "timeout.push.apple.com"
        let capture = WebPushStub.stub(host, .failure(.timedOut))
        defer { WebPushStub.remove(host) }
        #expect(await send("https://\(host)/endpoint") == .failed)
        #expect(capture.requests.count == 1)
    }

    private func decrypt(_ body: Data) throws -> Data {
        try #require(body.count > 103)
        #expect(body[16..<21] == Data([0, 0, 0x10, 0, 65]))
        let sender = try P256.KeyAgreement.PublicKey(x963Representation: body[21..<86])
        let secret = try receiver.sharedSecretFromKeyAgreement(with: sender)
        let salt = body.prefix(16)
        let info = Data("WebPush: info\0".utf8) + receiver.publicKey.x963Representation + sender.x963Representation
        let ikm = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: info, outputByteCount: 32)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                                         info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonceBytes = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                                                info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        let nonce = try nonceBytes.withUnsafeBytes { try AES.GCM.Nonce(data: Data($0)) }
        let record = try AES.GCM.SealedBox(nonce: nonce, ciphertext: body[86..<(body.count - 16)], tag: body.suffix(16))
        let plain = try AES.GCM.open(record, using: key)
        #expect(plain.last == 0x02)
        return plain.dropLast()
    }

    private func checkVAPID(_ request: URLRequest, origin: String) throws {
        let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(authorization.hasPrefix("vapid t="))
        let fields = authorization.dropFirst("vapid t=".count).components(separatedBy: ", k=")
        try #require(fields.count == 2)
        #expect(Base64URL.decode(fields[1]) == signer.publicKey.x963Representation)
        let jwt = fields[0].split(separator: ".").map(String.init)
        try #require(jwt.count == 3)
        let headerBytes = try #require(Base64URL.decode(jwt[0]))
        let header = try #require(JSONSerialization.jsonObject(with: headerBytes) as? [String: String])
        #expect(header == ["alg": "ES256", "typ": "JWT"])
        let claimBytes = try #require(Base64URL.decode(jwt[1]))
        let claims = try #require(JSONSerialization.jsonObject(with: claimBytes) as? [String: Any])
        #expect(Set(claims.keys) == ["aud", "exp", "sub"])
        #expect(claims["aud"] as? String == origin)
        #expect(claims["exp"] as? Int == Int(now.timeIntervalSince1970) + 300)
        #expect(claims["sub"] as? String == "https://github.com/HMetcalfeW/bellhop")
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: #require(Base64URL.decode(jwt[2])))
        #expect(signer.publicKey.isValidSignature(signature, for: Data("\(jwt[0]).\(jwt[1])".utf8)))
    }
}

private final class WebPushStub: URLProtocol, @unchecked Sendable {
    enum Reply {
        case status(Int)
        case redirect(URL)
        case failure(URLError.Code)
    }

    final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(request: URLRequest, body: Data)] = []
        var requests: [(request: URLRequest, body: Data)] { lock.withLock { seen } }
        func add(_ request: URLRequest, _ body: Data) { lock.withLock { seen.append((request, body)) } }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [String: (Reply, Capture)] = [:]

    static func stub(_ host: String, _ reply: Reply) -> Capture {
        let capture = Capture()
        lock.withLock { stubs[host] = (reply, capture) }
        return capture
    }

    static func remove(_ host: String) {
        lock.withLock { stubs[host] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let (reply, capture) = Self.lock.withLock({ Self.stubs[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        capture.add(request, body())
        switch reply {
        case .status(let code):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {}

    private func body() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

import Testing
@testable import Bellhop

/// Secret-shaped values are assembled at run time from fragments, so no scanner (or reader)
/// mistakes this file for one that holds a credential.
private func fake(_ prefix: String, _ body: String, count: Int) -> String {
    prefix + String(repeating: body, count: count)
}

private let randomish = "aB3dE5gH7jK9mN1pQ3sT5vW7yZ2cF4hJ6lO8rU0x"  // 40 distinct characters

struct RedactorTests {
    struct Positive: CustomTestStringConvertible {
        let name: String
        let input: String
        let secret: String
        var testDescription: String { name }
    }

    static let positives: [Positive] = [
        Positive(name: "PEM block",
                 input: "key:\n" + "-----BEGIN " + "PRIVATE KEY-----\nMIIEvQIBADANBg\n-----END " + "PRIVATE KEY-----\nrest",
                 secret: "MIIEvQIBADANBg"),
        Positive(name: "truncated PEM block",
                 input: "-----BEGIN " + "RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA",
                 secret: "MIIEowIBAAKCAQEA"),
        Positive(name: "Authorization header",
                 input: "curl -H 'Authorization: Bearer abc.def.ghi' https://x.test",
                 secret: "abc.def.ghi"),
        Positive(name: "URL userinfo",
                 input: "git clone https://alice:hunter2pw@example.test/repo.git",
                 secret: "hunter2pw"),
        Positive(name: "password=value", input: "run --password=correcthorse now", secret: "correcthorse"),
        Positive(name: "JSON secret key", input: #"{"client_secret": "zzqq9981"}"#, secret: "zzqq9981"),
        Positive(name: "token: value", input: "token: opaque-value", secret: "opaque-value"),
        Positive(name: "api_key", input: "export OPENAI_API_KEY=shortvalue1", secret: "shortvalue1"),
        Positive(name: "private-key", input: "private-key = 'quoted value'", secret: "quoted value"),
        Positive(name: "sk-", input: "use " + fake("sk-", "a1b2", count: 6), secret: fake("sk-", "a1b2", count: 6)),
        Positive(name: "sk-ant-", input: fake("sk-ant-", "Zx9_", count: 6), secret: fake("sk-ant-", "Zx9_", count: 6)),
        Positive(name: "ghp_", input: fake("ghp_", "A1b2", count: 9), secret: fake("ghp_", "A1b2", count: 9)),
        Positive(name: "gho_", input: fake("gho_", "A1b2", count: 9), secret: fake("gho_", "A1b2", count: 9)),
        Positive(name: "ghu_", input: fake("ghu_", "A1b2", count: 9), secret: fake("ghu_", "A1b2", count: 9)),
        Positive(name: "ghs_", input: fake("ghs_", "A1b2", count: 9), secret: fake("ghs_", "A1b2", count: 9)),
        Positive(name: "ghr_", input: fake("ghr_", "A1b2", count: 9), secret: fake("ghr_", "A1b2", count: 9)),
        Positive(name: "github_pat_", input: fake("github_pat_", "Q7w8", count: 6), secret: fake("github_pat_", "Q7w8", count: 6)),
        Positive(name: "AKIA", input: "id " + "AKIA" + "ABCDEFGHIJKLMNOP", secret: "AKIA" + "ABCDEFGHIJKLMNOP"),
        Positive(name: "ASIA", input: "id " + "ASIA" + "ABCDEFGHIJKLMNOP", secret: "ASIA" + "ABCDEFGHIJKLMNOP"),
        Positive(name: "Slack xoxb-", input: fake("xoxb-", "12345-", count: 3), secret: fake("xoxb-", "12345-", count: 3)),
        Positive(name: "Slack xoxp-", input: fake("xoxp-", "12345-", count: 3), secret: fake("xoxp-", "12345-", count: 3)),
        Positive(name: "AIza", input: fake("AIza", "Sy9_", count: 9), secret: fake("AIza", "Sy9_", count: 9)),
        Positive(name: "tk_", input: fake("tk_", "a1b2", count: 6), secret: fake("tk_", "a1b2", count: 6)),
        Positive(name: "JWT", input: "eyJ" + "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl",
                 secret: "eyJ" + "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl"),
        Positive(name: "high-entropy run", input: "blob " + randomish + " end", secret: randomish),
        Positive(name: "high-entropy run inside a path segment",
                 input: "/Users/x/proj/" + randomish + "/file", secret: randomish),
    ]

    @Test("each pattern in 3.4 is found and removed", arguments: positives)
    func finds(_ p: Positive) {
        let result = Redactor.scrub(p.input)
        #expect(result.hits >= 1)
        #expect(!result.text.contains(p.secret))
        #expect(result.text.contains(Redactor.mask))
    }

    @Test("text that merely looks technical is left alone", arguments: [
        "Please rename the function to something clearer than this", // 40+ character English sentence
        "01a24721-2116-74f2-9ae4-2f61b5d05648",                      // UUID
        "background: #ff8800; color: #fff",                          // hex colours
        "/Users/hunter/Projects/bellhop-worktrees/r2-policy/Sources/Bellhop/RelayPolicy.swift",
        "Sources/Bellhop/very-long-directory-name/another-long-directory-name/file.swift",
        "swift build -c release",
        "src-ant-hill and task-force-one-two-three-four",
        "a1b2c3d4",
        "",
    ])
    func leavesAlone(_ text: String) {
        let result = Redactor.scrub(text)
        #expect(result.hits == 0)
        #expect(result.text == text)
    }

    @Test("a long run with little entropy is not a secret", arguments: [
        String(repeating: "a", count: 40), String(repeating: "ab", count: 30),
        "build-output-directory-for-the-app-1", "/var/folders/ab/cdef/T/bellhop-01a24721-2116-74f2-9ae4-2f61b5d05648-x",
    ])
    func lowEntropy(_ run: String) {
        #expect(Redactor.scrub(run).hits == 0)
    }

    @Test("hits are counted per match")
    func counts() {
        let text = "password=one token=two " + randomish
        #expect(Redactor.scrub(text).hits == 3)
    }

    @Test("a run just under 32 characters is not a run")
    func shortRun() {
        let short = String(randomish.prefix(31))
        #expect(Redactor.scrub(short).hits == 0)
        #expect(Redactor.scrub(String(randomish.prefix(32))).hits == 1)
    }

    @Test("base64 with slashes is still caught when it is not path shaped")
    func base64WithSlash() {
        let text = "x" + String(randomish.prefix(20)) + "/" + String(randomish.suffix(19))
        #expect(Redactor.scrub(text).hits == 1)
    }

    @Test("entropy of the empty string is zero")
    func emptyEntropy() {
        #expect(Redactor.entropy("") == 0)
        #expect(Redactor.entropy("aaaa") == 0)
        #expect(abs(Redactor.entropy("abcd") - 2) < 1e-9)
    }
}

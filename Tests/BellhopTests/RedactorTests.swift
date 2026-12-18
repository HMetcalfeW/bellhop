import Testing
@testable import Bellhop
@testable import BellhopSupport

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

    static let hex64 = String(repeating: "a1b2c3d4", count: 8)
    static let hex96 = String(repeating: "0f1e2d3c", count: 12)

    static let moreShapes: [Positive] = [
        Positive(name: "GitLab token", input: "export X=" + fake("glpat-", "Ab3d", count: 5),
                 secret: fake("glpat-", "Ab3d", count: 5)),
        Positive(name: "GitLab token in a header", input: "curl -H PRIVATE-TOKEN:" + fake("glpat-", "Zx9_", count: 5),
                 secret: fake("glpat-", "Zx9_", count: 5)),
        Positive(name: "Slack webhook", input: "post to https://hooks." + "slack.com/services/T0123ABCD/B0123ABCD/abcdEFGH1234ijklMNOP now",
                 secret: "T0123ABCD/B0123ABCD/abcdEFGH1234ijklMNOP"),
        Positive(name: "Slack workflow webhook", input: "https://hooks." + "slack.com/workflows/T0123ABCD/A0123/456/abcdEFGH",
                 secret: "T0123ABCD/A0123/456/abcdEFGH"),
        Positive(name: "Discord webhook", input: "https://discord." + "com/api/webhooks/123456789012345678/abcDEF_ghi-JKL123",
                 secret: "123456789012345678/abcDEF_ghi-JKL123"),
        Positive(name: "discordapp webhook", input: "https://discordapp." + "com/api/v10/webhooks/123456789012345678/abcDEF_ghi-JKL123",
                 secret: "abcDEF_ghi-JKL123"),
        Positive(name: "curl -u user:pass", input: "curl -u alice:s3cretpw https://x.test", secret: "s3cretpw"),
        Positive(name: "curl -u=user:pass", input: "curl -u=alice:s3cretpw https://x.test", secret: "s3cretpw"),
        Positive(name: "curl --user user:pass", input: "curl --user alice:s3cretpw https://x.test", secret: "s3cretpw"),
        Positive(name: "curl --user=user:pass", input: "curl --user=alice:s3cretpw https://x.test", secret: "s3cretpw"),
        Positive(name: "curl -u quoted", input: "curl -u 'alice:s3cretpw' https://x.test", secret: "s3cretpw"),
        Positive(name: "--password value", input: "tool --password hunter2pw --verbose", secret: "hunter2pw"),
        Positive(name: "--password=value", input: "tool --password=hunter2pw --verbose", secret: "hunter2pw"),
        Positive(name: "mysql -p<pw>", input: "mysql -u root -phunter2pw mydb", secret: "hunter2pw"),
        Positive(name: "64 hex", input: "key " + hex64 + " end", secret: hex64),
        Positive(name: "96 hex", input: hex96, secret: hex96),
        Positive(name: "0x 64 hex", input: "key=0x" + hex64 + ";", secret: hex64),
        Positive(name: "0X 64 hex upper", input: "0X" + hex64.uppercased(), secret: hex64.uppercased()),
        Positive(name: "hex in a flag", input: "--key " + hex64, secret: hex64),
    ]

    @Test("each shape the review added is found and removed", arguments: moreShapes)
    func findsMore(_ p: Positive) {
        let result = Redactor.scrub(p.input)
        #expect(result.hits >= 1, "\(p.name)")
        #expect(!result.text.contains(p.secret), "\(p.name)")
        #expect(result.text.contains(Redactor.mask), "\(p.name)")
    }

    @Test("commands and hex that are not credentials are left alone", arguments: [
        "git push -u origin main", "git branch -u origin/main", "curl -u alice https://x.test", "ls -p", "find . -print",
        "find . -perm 755 -prune", "find . -path ./x -prune", "npm install --save-dev x", "lsof -p 123",
        "tail -n 5 -p", "tool --password", "tool --password --verbose",
        "9fceb02d0ae598e95dc970b74767f19372d61af8",       // a 40-character git commit
        "0x" + String(repeating: "ab", count: 31),         // 62 hex digits
        String(repeating: "a1b2c3d", count: 9),            // 63 hex digits
        "#ff8800", "deadbeef", "0xdeadbeef",
        "https://hooks.example.test/services/a/b/c", "https://discord.com/channels/123/456",
    ])
    func moreLeavesAlone(_ text: String) {
        let result = Redactor.scrub(text)
        #expect(result.hits == 0, "\(text)")
        #expect(result.text == text, "\(text)")
    }

    @Test("a hex run is not found inside a longer word")
    func hexRunBoundaries() {
        #expect(Redactor.scrub("x" + RedactorTests.hex64).hits == 0)
        #expect(Redactor.scrub(RedactorTests.hex64 + "g").hits == 0)
        #expect(Redactor.scrub(RedactorTests.hex64).hits == 1)
    }

    @Test("each pattern is found and removed", arguments: positives)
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
        "/Users/someone/Projects/bellhop-worktrees/r2-policy/Sources/Bellhop/RelayPolicy.swift",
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

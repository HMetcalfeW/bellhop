import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// Every secret-shaped value here is assembled at run time from pieces, so no scanner (or reader) mistakes
// this file for one that holds a credential. Bodies repeat one character: a low-entropy body cannot be
// found by the generic long-run rule, so a hit comes from the rule under test and a near miss stays clean
// end to end.

private func rep(_ unit: String, _ count: Int) -> String { String(repeating: unit, count: count) }

/// A real-looking 40-digit commit id and 32-digit digest, neither of which is a secret.
private let sha40 = "9fceb02d" + "0ae598e9" + "5dc970b7" + "4767f193" + "72d61af8"
private let sha32 = "d41d8cd9" + "8f00b204" + "e9800998" + "ecf8427e"

private func rule(_ name: String) -> NSRegularExpression {
    let found = RedactorRules.all.first { $0.name == name }
    if found == nil { Issue.record("no rule named \(name)") }
    return try! NSRegularExpression(pattern: found?.pattern ?? "(?!)")
}

/// The text one rule alone matches, or nil.
private func firstMatch(_ name: String, in text: String) -> String? {
    let whole = NSRange(location: 0, length: (text as NSString).length)
    return rule(name).firstMatch(in: text, range: whole).map { (text as NSString).substring(with: $0.range) }
}

struct VendorShape: CustomTestStringConvertible, Sendable {
    let rule: String
    let token: String
    let nearMiss: String
    /// False when an older, generic rule (a long hex run) also sees the near miss, so only the vendor rule
    /// alone can be asked about it.
    var cleanEndToEnd = true
    var testDescription: String { "\(rule): \(nearMiss.count) vs \(token.count)" }
}

private let slackAppHead = "xapp-" + "1-" + "A0123456789-" + "1234567890123-"

private let vendorShapes: [VendorShape] = [
    VendorShape(rule: "Stripe", token: "sk_" + "live_" + rep("a", 24), nearMiss: "sk_" + "live_" + rep("a", 23)),
    VendorShape(rule: "Stripe", token: "rk_" + "test_" + rep("b", 30), nearMiss: "pk_" + "live_" + rep("b", 30)),
    VendorShape(rule: "SendGrid", token: "SG." + rep("a", 22) + "." + rep("b", 43),
                nearMiss: "SG." + rep("a", 22) + "." + rep("b", 42)),
    VendorShape(rule: "SendGrid", token: "SG." + rep("a", 22) + "." + rep("b", 43),
                nearMiss: "SG." + rep("a", 21) + "." + rep("b", 43)),
    VendorShape(rule: "npm", token: "npm_" + rep("a", 36), nearMiss: "npm_" + rep("a", 35)),
    VendorShape(rule: "PyPI", token: "pypi-" + "AgEIcHlwaS5vcmc" + rep("a", 50),
                nearMiss: "pypi-" + "AgEIcHlwaS5vcmc" + rep("a", 49)),
    VendorShape(rule: "PyPI", token: "pypi-" + "AgEIcHlwaS5vcmc" + rep("a", 50),
                nearMiss: "pypi-" + "AgEIcHlwaS5vcmd" + rep("a", 50)),
    VendorShape(rule: "Doppler", token: "dp." + "pt." + rep("a", 40), nearMiss: "dp." + "pt." + rep("a", 39)),
    VendorShape(rule: "Doppler", token: "dp." + "st." + "prd_api." + rep("a", 44),
                nearMiss: "dp." + "xx." + rep("a", 44)),
    VendorShape(rule: "Shopify", token: "shp" + "at_" + rep("a", 32), nearMiss: "shp" + "at_" + rep("a", 31)),
    VendorShape(rule: "Shopify", token: "shp" + "ss_" + rep("a", 32), nearMiss: "shp" + "xx_" + rep("a", 32)),
    VendorShape(rule: "Shopify", token: "shp" + "pa_" + rep("a", 32), nearMiss: "shp" + "pa_" + rep("g", 32)),
    VendorShape(rule: "DigitalOcean", token: "dop" + "_v1_" + rep("a", 64), nearMiss: "dop" + "_v1_" + rep("a", 63)),
    VendorShape(rule: "DigitalOcean", token: "doo" + "_v1_" + rep("a", 64), nearMiss: "dox" + "_v1_" + rep("a", 64),
                cleanEndToEnd: false),
    VendorShape(rule: "Hugging Face", token: "hf_" + rep("a", 34), nearMiss: "hf_" + rep("a", 33)),
    VendorShape(rule: "Atlassian", token: "ATATT3" + rep("a", 100), nearMiss: "ATATT3" + rep("a", 99)),
    VendorShape(rule: "Slack app", token: slackAppHead + rep("a", 64), nearMiss: slackAppHead + rep("a", 63)),
    VendorShape(rule: "Slack app", token: slackAppHead + rep("a", 64),
                nearMiss: "xapp-" + "1-" + "a0123456789-" + "1234567890123-" + rep("a", 64), cleanEndToEnd: false),
    VendorShape(rule: "Azure storage", token: "AccountKey=" + rep("z", 86) + "==",
                nearMiss: "AccountKey=" + rep("z", 85) + "=="),
    VendorShape(rule: "Azure storage", token: "AccountKey=" + rep("z", 86) + "==",
                nearMiss: "AccountKey=" + rep("z", 86) + "="),
]

private let gitlabPrefixes = ["ptt", "dt", "rt", "soat", "cbt", "oas", "ft", "imt", "agent", "ffct"]

struct RedactorVendorRuleTests {
    @Test("each vendor shape matches its token exactly", arguments: vendorShapes)
    func ruleMatchesToken(_ shape: VendorShape) {
        #expect(firstMatch(shape.rule, in: shape.token) == shape.token)
        #expect(firstMatch(shape.rule, in: "export KEY=\(shape.token) now") == shape.token)
    }

    @Test("a body or prefix one step off is not that vendor's token", arguments: vendorShapes)
    func ruleRejectsNearMiss(_ shape: VendorShape) {
        #expect(firstMatch(shape.rule, in: shape.nearMiss) == nil)
    }

    @Test("a vendor token is masked end to end, and its near miss is left alone", arguments: vendorShapes)
    func scrubbed(_ shape: VendorShape) {
        let hit = Redactor.scrub("note \(shape.token) end")
        #expect(hit.hits >= 1)
        #expect(!hit.text.contains(shape.token))
        guard shape.cleanEndToEnd else { return }
        let near = Redactor.scrub("note \(shape.nearMiss) end")
        #expect(near.hits == 0, "\(shape.nearMiss)")
        #expect(near.text == "note \(shape.nearMiss) end")
    }

    @Test("a prefix inside a longer word is not a token", arguments: vendorShapes.filter { $0.rule != "Azure storage" })
    func prefixInsideAWord(_ shape: VendorShape) {
        #expect(firstMatch(shape.rule, in: "x" + shape.token) == nil)
    }

    @Test("each GitLab token prefix is a token at 20 characters and not at 19", arguments: gitlabPrefixes)
    func gitlab(_ kind: String) {
        let token = "gl" + kind + "-" + rep("a", 20)
        #expect(firstMatch("GitLab", in: token) == token)
        #expect(firstMatch("GitLab", in: "gl" + kind + "-" + rep("a", 19)) == nil)
        #expect(Redactor.scrub("use " + token).hits >= 1)
        #expect(Redactor.scrub("use gl" + kind + "-" + rep("a", 19)).hits == 0)
    }

    @Test("a GitLab runner token keeps its digits and underscores")
    func gitlabRunnerToken() {
        let token = "gl" + "rt-" + "t1_" + rep("a", 20)
        #expect(firstMatch("GitLab", in: token) == token)
    }

    @Test("an unknown GitLab prefix is left alone")
    func gitlabUnknownPrefix() {
        #expect(firstMatch("GitLab", in: "gl" + "xx-" + rep("a", 30)) == nil)
    }
}

struct RedactorKeywordHexTests {
    @Test("a keyword, a separator and 32 or 40 hex digits is a secret", arguments: [
        "key: ", "key=", "token: ", "secret = ", "api_key=", "apikey: ", "KEY: ", "Token =",
        "\"key\": \"", "'secret'='", "key:\"", "cache key: ", "the key = ",
    ])
    func hits(_ lead: String) {
        for digest in [sha32, sha40, sha40.uppercased()] {
            let close = lead.last.map { "\"'".contains($0) ? String($0) : "" } ?? ""
            let text = lead + digest + close
            #expect(firstMatch("keyword hex", in: text) != nil, "\(text)")
            let scrubbed = Redactor.scrub("see " + text + " done")
            #expect(scrubbed.hits >= 1, "\(text)")
            #expect(!scrubbed.text.lowercased().contains(digest.lowercased()), "\(text)")
        }
    }

    @Test("a bare digest never matches", arguments: [sha32, sha40, "commit " + sha40, "sha " + sha32, sha40 + " key"])
    func bare(_ text: String) {
        #expect(firstMatch("keyword hex", in: text) == nil)
        #expect(Redactor.scrub(text).hits == 0, "\(text)")
    }

    @Test("a keyword with no separator, inside a longer word, or beside the wrong length is left alone", arguments: [
        "the cache key is " + sha40, "monkey: " + sha32, "hotkey = " + sha40, "Keychain " + sha40,
        "keys: " + sha40, "keyboard: " + sha32, "tokenizer: " + sha32,
        "key: " + String(sha40.prefix(31)), "key: " + String(sha40.prefix(33)), "key: " + String(sha40.prefix(39)),
        "key: " + sha40 + "a", "key: " + sha32 + "g", "key: " + sha32 + "_x", "key " + sha40,
    ])
    func nearMisses(_ text: String) {
        #expect(firstMatch("keyword hex", in: text) == nil, "\(text)")
    }

    @Test("a 41 digit value is not a 40 digit value with a tail")
    func tooLong() {
        #expect(firstMatch("keyword hex", in: "key: " + sha40 + "0") == nil)
    }
}

// MARK: - Linear time

struct RedactorPathologicalInputTests {
    private static let size = 60_000

    @Test("a long input of repeated tokens, near misses or one endless body finishes with the right count", arguments: vendorShapes)
    func vendorOnLongInput(_ shape: VendorShape) {
        let copies = Self.size / (shape.token.count + 1)
        if shape.cleanEndToEnd { #expect(Redactor.scrub(rep(shape.nearMiss + " ", copies)).hits == 0) }
        #expect(Redactor.scrub(rep(shape.token + " ", copies)).hits >= copies)
        #expect(Redactor.scrub(shape.token + rep("a", Self.size)).hits >= 1)
    }

    @Test("a long run of name characters is judged once, with or without a keyword in it")
    func longNameRun() {
        #expect(Redactor.scrub(rep("z", 200_000)).hits == 0)
        #expect(Redactor.scrub(rep("pass", 50_000) + " end").hits == 0)
        #expect(Redactor.scrub(rep("pass", 50_000) + ": value").hits == 1)
        #expect(Redactor.scrub(rep("a.b-c_", 30_000) + "token = x").hits == 1)
        #expect(Redactor.scrub(rep("a.b-c_", 30_000) + "token x").hits == 0)
        #expect(Redactor.scrub(rep("a.b-c_", 30_000) + "token: x").hits == 1)
        #expect(Redactor.scrub(rep("token ", 50_000)).hits == 0)
    }

    @Test("the keyword rule masks the whole name and its value, wherever the keyword sits in the name")
    func nameExtent() {
        #expect(Redactor.scrub("x my.auth_header-1: value z").text == "x [redacted] z")
        #expect(Redactor.scrub("x PASSWORD=hunter2 z").text == "x [redacted] z")
        #expect(Redactor.scrub("x db.token: \"a b\" z").text == "x [redacted] z")
        #expect(Redactor.scrub("x prefix_secret_suffix  =  'a b' z").text == "x [redacted] z")
        #expect(Redactor.scrub("x token z: value").hits == 0)
    }

    @Test("a keyword followed by endless spaces, quotes or repeats finishes and does not match")
    func keywordHexOnLongInput() {
        let spaces = "key" + rep(" ", Self.size) + sha40
        #expect(Redactor.scrub(spaces).hits == 0)
        let quotes = "key" + rep("\"", Self.size) + ": " + sha40
        #expect(Redactor.scrub(quotes).hits == 0)
        let repeated = rep("key ", Self.size / 4) + sha40
        #expect(Redactor.scrub(repeated).hits == 0)
        let colons = rep("key: ", Self.size / 5) + sha40.prefix(31)
        #expect(Redactor.scrub(colons).hits == 0)
        #expect(Redactor.scrub(rep("key: " + sha32 + "g ", Self.size / 40)).hits == 0)
        #expect(Redactor.scrub("key: " + rep("z", Self.size)).hits == 0)
        #expect(Redactor.scrub(rep("token=" + sha40 + " ", 500)).hits == 500)
    }

    @Test("Doppler's optional config name does not make a long dotted input slow")
    func dopplerLongInput() {
        let dotted = "dp." + "pt." + rep("a.", Self.size / 2)
        #expect(Redactor.scrub(dotted).hits == 0)
        let dashed = "dp." + "st." + rep("a-", Self.size / 2)
        #expect(Redactor.scrub(dashed).hits == 0)
        let many = rep("dp." + "pt." + rep("a", 30) + " ", Self.size / 40)
        #expect(Redactor.scrub(many).hits == 0)
    }

    @Test("a body that is long and one character wrong is judged once")
    func nearMissBodies() {
        let text = "SG." + rep("z", 21) + "." + rep("y", Self.size)
        #expect(Redactor.scrub(text).hits == 0)
        let azure = "AccountKey=" + rep("z", 85) + rep("=", Self.size)
        #expect(Redactor.scrub(azure).hits == 0)
        #expect(Redactor.scrub(rep("AccountKey=" + rep("z", 85) + " ", Self.size / 100)).hits == 0)
    }
}

// MARK: - Benign corpus

/// Text an agent writes every day. None of it is a secret, and a hit on any of it stops phone approval or
/// the phone alert title, so the corpus keeps the rules honest.
private let benignCorpus: [String] = [
    // Absolute paths
    "/Users/someone/Projects/bellhop-worktrees/smart-secret-rules/Sources/BellhopSupport/RedactorRules.swift",
    "~/Library/Application Support/Bellhop/sessions/abc.json",
    "/var/folders/ab/cdef/T/bellhop-01a24721-2116-74f2-9ae4-2f61b5d05648-x",
    // Bare digests and ids
    sha40, sha32, "commit " + sha40, "md5 " + sha32,
    "01a24721-2116-74f2-9ae4-2f61b5d05648",
    // File names that only look like base64
    "aB3dE5gH7jK9mN1pQ3sT5vW7y.png", "Zm9vYmFyYmF6cXV4.json", "IMG_20261217_083012_1.heic",
    // Swift identifiers
    "AgentSession.lastMessageTail", "SessionStore.ingest(envelope:)", "func scanLastMessage(for session: AgentSession) -> Bool",
    // URLs without credentials
    "https://github.com/HMetcalfeW/drydock/pull/87", "https://example.test/a/b?page=2&sort=desc",
    // Versions and dates
    "v0.2.0", "1.2.3-beta.4+build.5", "macOS 14.6.1 (23G93)", "2026-12-17", "2026-12-17T08:30:00Z",
    // A keyword near a digest, without the separator or the whole word
    "hotkey fix landed in " + sha40, "monkey " + sha32, "Keychain " + sha40,
    "tokenizer", "token budget", "the cache key is " + sha40,
]

private func isEligible(_ e: Eligibility) -> Bool {
    if case .eligible = e { return true }
    return false
}

private func verdict(content: String, title: String = "Fix the build") -> Eligibility {
    let project = "/Users/tester/work/proj"
    let request = ApprovalRequest(
        agent: "claude", sessionId: "01a24721-2116-74f2-9ae4-2f61b5d05648", cwd: project, permissionMode: "default",
        toolName: "Write", toolInput: ["file_path": "a.txt", "content": content], oversize: false, title: title)
    let config = ApprovalPolicyConfig(hasPhoneKey: true, paused: false, approvalAgents: ["claude"],
                                      edits: true, reads: true, net: false)
    return ApprovalPolicy.evaluate(request: request, config: config, away: true, home: "/Users/tester",
                                   resolve: { $0 }, isDirectory: { _ in true })
}

@MainActor
private func alertTitle(_ title: String) -> String? {
    var s = session()
    s.title = title
    return PhoneNotifications.alertTitle(s)
}

struct BenignCorpusTests {
    @Test("ordinary text is not a secret to the smart-text check", arguments: benignCorpus)
    func smartText(_ text: String) {
        #expect(!SmartText.hasSecret(text), "\(text)")
        #expect(Redactor.scrub(text).hits == 0, "\(text)")
    }

    @Test("ordinary text does not stop a phone approval", arguments: benignCorpus)
    func relayPolicy(_ text: String) {
        #expect(isEligible(verdict(content: text)), "\(text)")
        #expect(isEligible(verdict(content: "let x = 1\n", title: text)), "\(text)")
    }

    @Test("ordinary text is kept as a phone alert title", arguments: benignCorpus)
    @MainActor func phoneTitle(_ text: String) throws {
        let title = try #require(alertTitle(text), "\(text)")
        #expect(title == AgentSession.clean(text))
    }

    @Test("the same entry points do stop a vendor key and a keyword digest", arguments: [
        "sk_" + "live_" + rep("a", 24), "npm_" + rep("a", 36), "key: " + sha40, "token=" + sha32,
    ])
    @MainActor func entryPointsStillCatch(_ secret: String) {
        #expect(SmartText.hasSecret("note \(secret)"))
        #expect(verdict(content: secret) == .no(.secret))
        #expect(verdict(content: "let x = 1\n", title: secret) == .no(.secret))
        #expect(alertTitle(secret) == nil)
    }
}

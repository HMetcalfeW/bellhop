import Foundation

/// The patterns `Redactor` applies, in the order it applies them. Each match is replaced and counted, so an
/// earlier rule that masks part of a value leaves the later rules nothing to count twice.
///
/// Every pattern is linear in its input: a literal prefix or keyword anchors it, and each unbounded run
/// is a single character class with nothing after it that could make the engine retry the run at another
/// length.
enum RedactorRules {
    struct Rule {
        let name: String
        let pattern: String
    }

    /// Every rule in application order. The vendor shapes come first: several end in a long hex body, which the
    /// general hex-run rule would otherwise mask alone, leaving the prefix and any ids in front of it behind.
    static let all: [Rule] = vendors + general + [keywordHex]

    static let general: [Rule] = [
        // PEM blocks; a block cut off before its END line still counts.
        Rule(name: "PEM block", pattern: #"-----BEGIN [A-Z0-9 ]+-----(?:[\s\S]*?-----END [A-Z0-9 ]+-----|[\s\S]*)"#),
        // Authorization headers: the rest of the line.
        Rule(name: "Authorization header", pattern: #"(?i)authorization\s*:[^\r\n]*"#),
        // URL userinfo: scheme://user:pass@host
        Rule(name: "URL userinfo", pattern: #"(?<=://)[^/\s:@]+:[^/\s@]+(?=@)"#),
        // key=value or key: value (also JSON "key": "value") for secret-looking keys. A match starts at the
        // beginning of the name's run of name characters, checks ahead that the run holds a keyword, then
        // takes the whole run without giving any back: written as a leading and a trailing `[A-Za-z0-9_.-]*`
        // around the keyword it retries every split of a long run and takes seconds on a few thousand
        // characters. Nothing in the tail can start with a name character, so no split is lost.
        Rule(name: "secret-looking key", pattern: #"(?i)(?<![A-Za-z0-9_.-])(?=[A-Za-z0-9_.-]*?(?:pass(?:word)?|secret|token|api[_-]?key|auth|credential|private[_-]?key))[A-Za-z0-9_.-]*+["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s"',;&]+)"#),
        // Known token shapes.
        Rule(name: "sk-", pattern: #"(?<![A-Za-z0-9])sk-(?:ant-)?[A-Za-z0-9_-]{16,}"#),
        Rule(name: "GitHub token", pattern: #"(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{16,}"#),
        Rule(name: "GitHub fine-grained token", pattern: #"(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{16,}"#),
        Rule(name: "AWS access key id", pattern: #"(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#),
        Rule(name: "Slack token", pattern: #"(?<![A-Za-z0-9])xox[abprs]-[A-Za-z0-9-]{10,}"#),
        Rule(name: "Google API key", pattern: #"(?<![A-Za-z0-9])AIza[A-Za-z0-9_-]{30,}"#),
        Rule(name: "tk_", pattern: #"(?<![A-Za-z0-9])tk_[A-Za-z0-9]{16,}"#),
        Rule(name: "JWT", pattern: #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#),
        Rule(name: "GitLab personal token", pattern: #"(?<![A-Za-z0-9])glpat-[A-Za-z0-9_.-]{9,}[A-Za-z0-9_-]"#),
        // Incoming-webhook URLs: the URL is the credential.
        Rule(name: "Slack webhook", pattern: #"(?i)hooks\.slack\.com/(?:services|workflows|triggers)/[A-Za-z0-9/_-]+"#),
        Rule(name: "Discord webhook", pattern: #"(?i)discord(?:app)?\.com/api/(?:v[0-9]+/)?webhooks/[0-9]+/[A-Za-z0-9_-]+"#),
        // Credentials on a command line: curl `-u user:pass` / `--user user:pass`, `--password value`,
        // and a password glued to its flag as mysql takes it (`-pSECRET`). The `-p` alternatives that
        // are really find/ls/npm options are left alone. The user part is capped at 256 characters and the
        // pieces are possessive: with an open-ended user part, every `-u=` in a long run rescans the rest of
        // the run for a colon, and the cost grows with the square of the run. A user name longer than 256
        // characters with no colon in it is therefore not matched; a password of any length is masked whole.
        Rule(name: "curl user", pattern: #"(?<![A-Za-z0-9_-])(?:-u|--user)(?:\s++|=)[^\s:]{0,256}+:\S++"#),
        Rule(name: "--password", pattern: #"(?i)(?<![A-Za-z0-9_-])--(?:password|passwd)\s+(?!-)\S+"#),
        Rule(name: "-pPASSWORD", pattern: #"(?<![A-Za-z0-9_-])-p(?!rint|erm|rune|ath|arents|retty|ort|ython|ip\b|re\b|ackage)[^\s=-]\S*"#),
        // Long pure-hex runs (with or without 0x): keys, hashes of secrets. Hex tops out at 4.0 bits
        // per character, so the entropy rule cannot see them.
        Rule(name: "64+ hex", pattern: #"(?<![A-Za-z0-9])(?:0[xX])?[0-9A-Fa-f]{64,}(?![A-Za-z0-9])"#),
    ]

    /// Vendor token shapes. A prefix that a vendor reserves for its credentials, then a body of the
    /// documented length and alphabet; a body one character short is not a token.
    static let vendors: [Rule] = [
        Rule(name: "Stripe", pattern: #"(?<![A-Za-z0-9])(?:sk|rk)_(?:org_)?(?:live|test)_[A-Za-z0-9]{24,}"#),
        Rule(name: "SendGrid", pattern: #"(?<![A-Za-z0-9])SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#),
        Rule(name: "npm", pattern: #"(?<![A-Za-z0-9])npm_[A-Za-z0-9]{36,}"#),
        Rule(name: "PyPI", pattern: #"(?<![A-Za-z0-9])pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_-]{50,}"#),
        Rule(name: "GitLab", pattern: #"(?<![A-Za-z0-9])gl(?:ptt|dt|rt|rtr|rct|jsrt|wt|soat|cbt|oas|ft|imt|agent|ffct|sat|hcat|iamat|iamrt|iamac)-[A-Za-z0-9_.-]{19,}[A-Za-z0-9_-]"#),
        Rule(name: "GitLab legacy runner", pattern: #"(?<![A-Za-z0-9])GR1348941[A-Za-z0-9_-]{20,}"#),
        // A service token carries its config name before the body; the name ends at a dot and the body has none.
        Rule(name: "Doppler", pattern: #"(?<![A-Za-z0-9])dp\.(?:pt|st|ct|sa|scim|audit)\.(?:[a-z0-9_-]+\.)?[A-Za-z0-9]{40,}"#),
        Rule(name: "Shopify", pattern: #"(?<![A-Za-z0-9])shp(?:at|ca|pa|ss)_[A-Za-z0-9]{32,}"#),
        Rule(name: "DigitalOcean", pattern: #"(?<![A-Za-z0-9])do[por]_v1_[0-9a-f]{64,}"#),
        Rule(name: "Hugging Face", pattern: #"(?<![A-Za-z0-9])hf_(?:oauth_)?[A-Za-z0-9]{34,}"#),
        Rule(name: "Atlassian", pattern: #"(?<![A-Za-z0-9])AT[AC]TT3[A-Za-z0-9_=-]{100,}"#),
        Rule(name: "Slack app", pattern: #"(?<![A-Za-z0-9])(?:xoxe\.)?xapp-[0-9]-[A-Z0-9]+-[0-9]+-[A-Za-z0-9]+"#),
        Rule(name: "Azure storage", pattern: #"(?i)AccountKey["']?\s*[:=]\s*["']?[A-Za-z0-9+/]{86}=="#),
    ]

    /// A 32- or 40-digit hex value (an MD5 or a SHA-1 length) written as the value of a key, token or
    /// secret. A bare hash of that length is a commit or a checksum and never matches; the keyword is what
    /// says it authenticates. The keyword must start a word (no letter or digit before it), so `monkey` and
    /// `hotkey` do not count, while `aes_key`, `api-key` and `ENCRYPTION_KEY` do. A `:`, `=` or `=>` must join
    /// it to the value, so "the cache key is <sha>" does not either. A value that goes on as a name
    /// (`-linux-arm64`, `_x`, `.png`) is a cache or build key, not the digest, so only a run of digits that
    /// ends, or ends at a full stop or comma, counts.
    static let keywordHex = Rule(
        name: "keyword hex",
        pattern: #"(?i)(?<![A-Za-z0-9])(?:key|token|secret|api_key|apikey)["']?\s*(?::|=>?)\s*["']?[0-9a-f]{32}(?:[0-9a-f]{8})?(?![A-Za-z0-9_-]|\.[A-Za-z0-9])"#)
}

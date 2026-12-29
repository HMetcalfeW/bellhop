import Foundation

/// `Redactor`'s patterns, in order, so what an earlier rule masks is not counted twice.
///
/// Every pattern must stay linear: a literal, a keyword or a lookbehind limits where it can start, and no
/// long run may be rescanned from many starting points or splits.
enum RedactorRules {
    struct Rule {
        let name: String
        let pattern: String
    }

    /// Vendor shapes go first: the hex-run rule would mask only a token's hex body, leaving prefix and ids.
    static let all: [Rule] = vendors + general + [keywordHex]

    static let general: [Rule] = [
        // PEM blocks; a block cut off before its END line still counts.
        Rule(name: "PEM block", pattern: #"-----BEGIN [A-Z0-9 ]+-----(?:[\s\S]*?-----END [A-Z0-9 ]+-----|[\s\S]*)"#),
        Rule(name: "Authorization header", pattern: #"(?i)authorization\s*:[^\r\n]*"#),
        Rule(name: "URL userinfo", pattern: #"(?<=://)[^/\s:@]+:[^/\s@]+(?=@)"#),
        // Secret-looking keys, as `k=v`, `k: v` or JSON. It looks ahead for the keyword, then takes the whole
        // name possessively: `*` on both sides of the keyword retries every split and takes seconds on a few
        // thousand characters. The tail cannot start with a name character, so no match is lost.
        Rule(name: "secret-looking key", pattern: #"(?i)(?<![A-Za-z0-9_.-])(?=[A-Za-z0-9_.-]*?(?:pass(?:word)?|secret|token|api[_-]?key|auth|credential|private[_-]?key))[A-Za-z0-9_.-]*+["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s"',;&]+)"#),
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
        // Command-line credentials: `-u user:pass`, `--password value` and mysql's `-pSECRET` (the `-p` options
        // of find, ls and npm are left alone). The user part is capped and possessive, or each `-u=` in a long
        // run rescans it, at a cost of its length squared. So a user over 256 characters is missed, and a
        // password of any length is masked whole.
        Rule(name: "curl user", pattern: #"(?<![A-Za-z0-9_-])(?:-u|--user)(?:\s++|=)[^\s:]{0,256}+:\S++"#),
        Rule(name: "--password", pattern: #"(?i)(?<![A-Za-z0-9_-])--(?:password|passwd)\s+(?!-)\S+"#),
        Rule(name: "-pPASSWORD", pattern: #"(?<![A-Za-z0-9_-])-p(?!rint|erm|rune|ath|arents|retty|ort|ython|ip\b|re\b|ackage)[^\s=-]\S*"#),
        // Hex tops out at 4.0 bits per character, so the entropy rule cannot see long hex keys and hashes.
        Rule(name: "64+ hex", pattern: #"(?<![A-Za-z0-9])(?:0[xX])?[0-9A-Fa-f]{64,}(?![A-Za-z0-9])"#),
    ]

    /// Each is a vendor's reserved prefix, then a body of the documented length and alphabet.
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

    /// 32 or 40 hex digits given to a key, token or secret. A bare hash is a commit or checksum, so the
    /// keyword must start a word (`api-key` yes, `monkey` no) and be joined by `:`, `=` or `=>`. A value that
    /// runs on as a name (`-linux-arm64`, `.png`) is a cache or build key, so only a run that ends, or ends at
    /// a full stop or comma, counts.
    static let keywordHex = Rule(
        name: "keyword hex",
        pattern: #"(?i)(?<![A-Za-z0-9])(?:key|token|secret|api_key|apikey)["']?\s*(?::|=>?)\s*["']?[0-9a-f]{32}(?:[0-9a-f]{8})?(?![A-Za-z0-9_-]|\.[A-Za-z0-9])"#)
}

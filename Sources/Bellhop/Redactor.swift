import Foundation

/// Finds secrets in text that may leave the Mac (plan 3.4). Pure. A hit never gets masked and
/// sent: the caller makes the request Mac-only, so the masked text here is for display and
/// logs, and `hits` is the signal that matters.
enum Redactor {
    static let mask = "[redacted]"

    /// Patterns in the order the plan lists them. Each match is replaced by `mask` and counted.
    private static let patterns: [NSRegularExpression] = [
        // PEM blocks; a block cut off before its END line still counts.
        #"-----BEGIN [A-Z0-9 ]+-----(?:[\s\S]*?-----END [A-Z0-9 ]+-----|[\s\S]*)"#,
        // Authorization headers: the rest of the line.
        #"(?i)authorization\s*:[^\r\n]*"#,
        // URL userinfo: scheme://user:pass@host
        #"(?<=://)[^/\s:@]+:[^/\s@]+(?=@)"#,
        // key=value or key: value (also JSON "key": "value") for secret-looking keys.
        #"(?i)[A-Za-z0-9_.-]*(?:pass(?:word)?|secret|token|api[_-]?key|auth|credential|private[_-]?key)[A-Za-z0-9_.-]*["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s"',;&]+)"#,
        // Known token shapes.
        #"(?<![A-Za-z0-9])sk-(?:ant-)?[A-Za-z0-9_-]{16,}"#,
        #"(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{16,}"#,
        #"(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{16,}"#,
        #"(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#,
        #"(?<![A-Za-z0-9])xox[abprs]-[A-Za-z0-9-]{10,}"#,
        #"(?<![A-Za-z0-9])AIza[A-Za-z0-9_-]{30,}"#,
        #"(?<![A-Za-z0-9])tk_[A-Za-z0-9]{16,}"#,
        #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
        #"(?<![A-Za-z0-9])glpat-[A-Za-z0-9_-]{10,}"#,
        // Incoming-webhook URLs: the URL is the credential.
        #"(?i)hooks\.slack\.com/(?:services|workflows|triggers)/[A-Za-z0-9/_-]+"#,
        #"(?i)discord(?:app)?\.com/api/(?:v[0-9]+/)?webhooks/[0-9]+/[A-Za-z0-9_-]+"#,
        // Credentials on a command line: curl `-u user:pass` / `--user user:pass`, `--password value`,
        // and a password glued to its flag as mysql takes it (`-pSECRET`). The `-p` alternatives that
        // are really find/ls/npm options are left alone.
        #"(?<![A-Za-z0-9_-])(?:-u|--user)(?:\s+|=)[^\s:]*:\S+"#,
        #"(?i)(?<![A-Za-z0-9_-])--(?:password|passwd)\s+(?!-)\S+"#,
        #"(?<![A-Za-z0-9_-])-p(?!rint|erm|rune|ath|arents|retty|ort|ython|ip\b|re\b|ackage)[^\s=-]\S*"#,
        // Long pure-hex runs (with or without 0x): keys, hashes of secrets. Hex tops out at 4.0 bits
        // per character, so the entropy rule below cannot see them.
        #"(?<![A-Za-z0-9])(?:0[xX])?[0-9A-Fa-f]{64,}(?![A-Za-z0-9])"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let run = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/=_-]{32,}"#)
    private static let uuid = try! NSRegularExpression(
        pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#)

    static let entropyThreshold = 4.0
    static let minRun = 32

    static func scrub(_ text: String) -> (text: String, hits: Int) {
        let out = NSMutableString(string: text)
        var hits = 0
        for pattern in patterns {
            hits += pattern.replaceMatches(
                in: out, range: NSRange(location: 0, length: out.length),
                withTemplate: NSRegularExpression.escapedTemplate(for: mask))
        }
        hits += scrubEntropyRuns(out)
        return (out as String, hits)
    }

    /// Long, random-looking runs. Replaced back to front so earlier ranges stay valid.
    private static func scrubEntropyRuns(_ out: NSMutableString) -> Int {
        let matches = run.matches(in: out as String, range: NSRange(location: 0, length: out.length))
        var hits = 0
        for match in matches.reversed() {
            let candidate = out.substring(with: match.range)
            guard isSecretRun(candidate) else { continue }
            out.replaceCharacters(in: match.range, with: mask)
            hits += 1
        }
        return hits
    }

    /// A path is a long run of class characters too (`/` and `-` are in the class), so a
    /// path-shaped run is judged one segment at a time: a directory name is not a secret.
    /// A UUID is long, hex and dashed but identifies, it does not authenticate, so UUIDs are
    /// cut out first (a temp folder named after one is not a secret either).
    static func isSecretRun(_ run: String) -> Bool {
        let whole = NSRange(location: 0, length: run.utf16.count)
        let candidate = uuid.stringByReplacingMatches(in: run, range: whole, withTemplate: "")
        guard looksLikePath(candidate) else {
            return candidate.count >= minRun && entropy(candidate) >= entropyThreshold
        }
        return candidate.split(separator: "/").contains {
            $0.count >= minRun && entropy(String($0)) >= entropyThreshold
        }
    }

    private static func looksLikePath(_ s: String) -> Bool {
        s.hasPrefix("/") || s.hasPrefix("~/") || s.filter { $0 == "/" }.count >= 3
    }

    /// Shannon entropy in bits per character.
    static func entropy(_ s: String) -> Double {
        guard !s.isEmpty else { return 0 }
        var counts: [Character: Int] = [:]
        for ch in s { counts[ch, default: 0] += 1 }
        let n = Double(s.count)
        return counts.values.reduce(0.0) { sum, c in
            let p = Double(c) / n
            return sum - p * log2(p)
        }
    }
}

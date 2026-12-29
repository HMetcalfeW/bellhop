import Foundation

/// Finds secrets in text that may leave the Mac. Pure. A hit is never masked and sent: the caller withholds the
/// text, and an approval request stays on the Mac. So `hits` is the signal and the masked text is only for
/// display and logs.
public enum Redactor {
    public static let mask = "[redacted]"

    private static let patterns: [NSRegularExpression] = RedactorRules.all.map { try! NSRegularExpression(pattern: $0.pattern) }

    private static let run = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/=_-]{32,}"#)
    private static let uuid = try! NSRegularExpression(
        pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#)

    static let entropyThreshold = 4.0
    static let minRun = 32

    /// Text as the rules judge it: invisible characters are removed (format characters, including the
    /// bidirectional ones, vanish; control characters and line or paragraph breaks become spaces so the words
    /// either side stay apart) and whitespace is collapsed to single spaces. A secret split by a hidden
    /// character is found, and every caller that judges text does it the same way.
    public static func prepared(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .format: continue
            case .control, .lineSeparator, .paragraphSeparator: out.append(" ")
            default: out.append(scalar)
            }
        }
        return String(out).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func scrub(_ text: String) -> (text: String, hits: Int) {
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

    /// Same as `scrub(text).hits > 0` but stops at the first match, for callers with a deadline: masking many
    /// short matches rewrites the tail each time, quadratic in the match count.
    public static func containsSecret(_ text: String) -> Bool {
        // Bridge to UTF-16 once. Each rule would otherwise copy non-ASCII text, which costs more than the match.
        let ns = NSString(string: text)
        let bridged = ns as String
        let whole = NSRange(location: 0, length: ns.length)
        if patterns.contains(where: { $0.firstMatch(in: bridged, range: whole) != nil }) { return true }
        return run.matches(in: bridged, range: whole).contains { isSecretRun(ns.substring(with: $0.range)) }
    }

    /// Replaced back to front so earlier ranges stay valid.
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

    /// A path also matches the run class, so it is judged segment by segment. UUIDs identify and do not
    /// authenticate, so they are cut out first, folder names included.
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

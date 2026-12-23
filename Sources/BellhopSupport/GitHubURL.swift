import Darwin
import Foundation

/// Strict validation for public GitHub pull request and issue URLs.
///
/// Validates at the UTF-8 byte level before checking `URLComponents` so canonical Unicode
/// equivalences, percent-escapes, non-ASCII characters, userinfo, ports, queries, fragments,
/// and path traversal segments cannot slip through.
public enum GitHubURL: Sendable {
    private static let prefixBytes: [UInt8] = Array("https://github.com/".utf8)
    private static let pullBytes: [UInt8] = Array("pull".utf8)
    private static let issuesBytes: [UInt8] = Array("issues".utf8)
    private static let maxSegmentLength = 100
    private static let maxNumberLength = 18

    /// Returns a validated `URL` if and only if `raw` matches
    /// `https://github.com/<owner>/<repo>/<kind>/<number>` with strict ASCII segments,
    /// `kind` equal to `"pull"` or `"issues"`, and a positive decimal integer `number`
    /// with no leading zero.
    public static func publicPullOrIssue(_ raw: String) -> URL? {
        let bytes = Array(raw.utf8)
        guard bytes.count > prefixBytes.count,
              bytes.prefix(prefixBytes.count).elementsEqual(prefixBytes) else {
            return nil
        }

        let pathBytes = bytes[prefixBytes.count...]
        let segments = pathBytes.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard segments.count == 4 else { return nil }

        let owner = segments[0]
        let repo = segments[1]
        let kind = segments[2]
        let number = segments[3]

        guard isValidOwnerOrRepo(owner),
              isValidOwnerOrRepo(repo),
              kind.elementsEqual(pullBytes) || kind.elementsEqual(issuesBytes),
              isValidPositiveNumber(number) else {
            return nil
        }

        guard let components = URLComponents(string: raw),
              components.scheme == "https",
              components.host == "github.com",
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let url = URL(string: raw),
              url.absoluteString == raw else {
            return nil
        }

        return url
    }

    /// A link `publicPullOrIssue` accepts that names a pull request, with its `owner/repo` and number.
    public static func publicPullRequest(_ raw: String) -> (url: URL, repository: String, number: Int)? {
        guard let url = publicPullOrIssue(raw) else { return nil }
        let segments = raw.dropFirst(prefixBytes.count).split(separator: "/")
        guard segments.count == 4, segments[2] == "pull", let number = Int(segments[3]) else { return nil }
        return (url, "\(segments[0])/\(segments[1])", number)
    }

    /// Returns a validated `URL` for `https://<host>[:<port>]/<owner>/<repo>/pull/<number>`,
    /// supporting GitHub Enterprise hosts and optional explicit ports in `1...65535` while rejecting
    /// control characters, whitespace, backslashes, userinfo, queries, fragments, and non-exact paths.
    public static func enterprisePullRequest(_ raw: String, number: Int) -> URL? {
        guard number > 0, !raw.isEmpty else { return nil }

        for scalar in raw.unicodeScalars {
            let value = scalar.value
            if value <= 0x20 || (0x7F...0x9F).contains(value) || value == 0x2028 || value == 0x2029 || value == 0x5C {
                return nil
            }
            if scalar.properties.isWhitespace {
                return nil
            }
        }

        guard let schemeEnd = raw.range(of: "://") else { return nil }
        let scheme = raw[..<schemeEnd.lowerBound]
        guard scheme.count == 5, scheme.lowercased() == "https" else { return nil }

        let afterScheme = raw[schemeEnd.upperBound...]
        guard let pathStart = afterScheme.firstIndex(of: "/") else { return nil }
        let authority = afterScheme[..<pathStart]
        guard !authority.isEmpty,
              !authority.contains("@"),
              !authority.contains("?"),
              !authority.contains("#"),
              !authority.contains("%") else {
            return nil
        }

        let expectedPort: Int?
        if authority.first == "[" {
            guard let closeBracket = authority.firstIndex(of: "]") else { return nil }
            let bracketedHost = authority[authority.index(after: authority.startIndex)..<closeBracket]
            let afterBracket = authority[authority.index(after: closeBracket)...]
            guard !afterBracket.contains("["),
                  !afterBracket.contains("]"),
                  isValidIPv6Literal(bracketedHost) else {
                return nil
            }
            if afterBracket.isEmpty {
                expectedPort = nil
            } else {
                guard afterBracket.first == ":",
                      let port = parseValidPort(afterBracket.dropFirst()) else {
                    return nil
                }
                expectedPort = port
            }
        } else {
            guard !authority.contains("["), !authority.contains("]") else { return nil }
            let hostPart: Substring
            if let colon = authority.firstIndex(of: ":") {
                hostPart = authority[..<colon]
                let portPart = authority[authority.index(after: colon)...]
                guard !portPart.contains(":"),
                      let port = parseValidPort(portPart) else {
                    return nil
                }
                expectedPort = port
            } else {
                hostPart = authority
                expectedPort = nil
            }
            guard isValidEnterpriseHostname(hostPart) else { return nil }
        }

        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.percentEncodedUser == nil,
              components.password == nil, components.percentEncodedPassword == nil,
              components.query == nil, components.percentEncodedQuery == nil,
              components.fragment == nil, components.percentEncodedFragment == nil else {
            return nil
        }

        if let expectedPort {
            guard components.port == expectedPort else { return nil }
        } else {
            guard components.port == nil else { return nil }
        }

        let rawPath = components.percentEncodedPath
        guard rawPath.hasPrefix("/") else { return nil }
        let segments = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 4,
              isEnterpriseOwnerOrRepo(segments[0]),
              isEnterpriseOwnerOrRepo(segments[1]),
              segments[2] == "pull",
              segments[3] == String(number),
              let url = components.url,
              url.absoluteString == raw else {
            return nil
        }

        return url
    }

    private static func isValidEnterpriseHostname(_ host: Substring) -> Bool {
        let bytes = Array(host.utf8)
        guard (1...253).contains(bytes.count) else { return false }
        let labels = bytes.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        var allNumericLabels = true
        for label in labels {
            guard (1...63).contains(label.count),
                  let first = label.first,
                  let last = label.last,
                  ASCIIName.isAlphanumeric(first),
                  ASCIIName.isAlphanumeric(last) else {
                return false
            }
            for byte in label {
                guard ASCIIName.isAlphanumeric(byte) || byte == 0x2D else { return false }
                if !(0x30...0x39).contains(byte) {
                    allNumericLabels = false
                }
            }
        }
        if allNumericLabels {
            var addr = in_addr()
            return String(host).withCString { inet_pton(AF_INET, $0, &addr) } == 1
        }
        return true
    }

    private static func isValidIPv6Literal(_ host: Substring) -> Bool {
        let bytes = Array(host.utf8)
        guard !bytes.isEmpty, bytes.count <= 45 else { return false }
        for byte in bytes {
            let isHex = (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
            guard isHex || byte == 0x3A || byte == 0x2E else { return false }
        }
        var addr = in6_addr()
        return String(host).withCString { inet_pton(AF_INET6, $0, &addr) } == 1
    }

    private static func parseValidPort(_ text: Substring) -> Int? {
        let bytes = Array(text.utf8)
        guard (1...5).contains(bytes.count),
              let first = bytes.first,
              (0x31...0x39).contains(first),
              bytes.dropFirst().allSatisfy({ (0x30...0x39).contains($0) }),
              let port = Int(text),
              (1...65535).contains(port) else {
            return nil
        }
        return port
    }

    private static func isEnterpriseOwnerOrRepo(_ segment: Substring) -> Bool {
        let bytes = Array(segment.utf8)
        guard (1...maxSegmentLength).contains(bytes.count),
              segment != ".",
              segment != ".." else {
            return false
        }
        return bytes.allSatisfy { byte in
            ASCIIName.isAlphanumeric(byte) || byte == 0x2E || byte == 0x5F || byte == 0x2D
        }
    }

    private static func isValidOwnerOrRepo(_ segment: ArraySlice<UInt8>) -> Bool {
        guard (1...maxSegmentLength).contains(segment.count),
              let first = segment.first,
              ASCIIName.isAlphanumeric(first) else {
            return false
        }
        // Defend explicitly against dot segments even though the leading byte is alphanumeric.
        if segment.elementsEqual([0x2E]) || segment.elementsEqual([0x2E, 0x2E]) {
            return false
        }
        return segment.allSatisfy { byte in
            ASCIIName.isAlphanumeric(byte) || byte == 0x2E || byte == 0x5F || byte == 0x2D
        }
    }

    private static func isValidPositiveNumber(_ segment: ArraySlice<UInt8>) -> Bool {
        guard (1...maxNumberLength).contains(segment.count),
              let first = segment.first,
              (0x31...0x39).contains(first) else {
            return false
        }
        return segment.dropFirst().allSatisfy { (0x30...0x39).contains($0) }
    }
}

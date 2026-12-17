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

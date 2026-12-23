import BellhopSupport
import CryptoKit
import Foundation
import Testing

private enum ExternalFixtureLoader {
    static func rootDirectory() throws -> URL {
        let url = try #require(
            Bundle.module.url(forResource: "external-v1", withExtension: nil),
            "Missing bundled Fixtures/external-v1 resource directory"
        )
        return url
    }

    static func data(at relativePath: String) throws -> Data {
        let fileURL = try rootDirectory().appendingPathComponent(relativePath)
        return try Data(contentsOf: fileURL)
    }

    static func decodeJSON<T: Decodable>(_ type: T.Type, at relativePath: String) throws -> T {
        let raw = try data(at: relativePath)
        return try JSONDecoder().decode(type, from: raw)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { byte in
            let hex = String(byte, radix: 16, uppercase: false)
            return hex.count == 1 ? "0\(hex)" : hex
        }.joined()
    }
}

private struct RootManifestFixture: Decodable {
    let schema: String
    let effectiveNowUnix: Int64
    let validFrames: [String]
    let acks: String
    let invalidManifest: String

    enum CodingKeys: String, CodingKey {
        case schema
        case effectiveNowUnix = "effective_now_unix"
        case validFrames = "valid_frames"
        case acks
        case invalidManifest = "invalid_manifest"
    }
}

private struct UnicodeAllowlistFixture: Decodable {
    let version: String
    let categories: [String]
    let extra: [UInt32]
    let excludedProperty: String
    let scalarCount: Int
    let ranges: [[UInt32]]

    enum CodingKeys: String, CodingKey {
        case version
        case categories
        case extra
        case excludedProperty = "excluded_property"
        case scalarCount = "scalar_count"
        case ranges
    }
}

private struct SanitizerVectorsFixture: Decodable {
    struct FilterVector: Decodable {
        let name: String
        let input: String
        let expected: String
    }

    struct TruncateVector: Decodable {
        let name: String
        let input: String
        let maxScalars: Int
        let expected: String

        enum CodingKeys: String, CodingKey {
            case name
            case input
            case maxScalars = "max_scalars"
            case expected
        }
    }

    let unicodeVersion: String
    let filterVectors: [FilterVector]
    let truncateVectors: [TruncateVector]

    enum CodingKeys: String, CodingKey {
        case unicodeVersion = "unicode_version"
        case filterVectors = "filter_vectors"
        case truncateVectors = "truncate_vectors"
    }
}

private struct WirePairsFixture: Decodable {
    struct Limits: Decodable {
        let maxFrameBytes: Int
        let maxAckBytes: Int
        let maxNoticesPerSnapshot: Int
        let maxSources: Int
        let maxActiveNoticesGlobal: Int
        let maxDismissedPerSource: Int
        let maxAlertedPerSource: Int
        let maxTTLSeconds: Int64
        let maxTitleScalars: Int
        let maxDetailScalars: Int
        let maxWorktreeBytes: Int
        let maxSourceLength: Int
        let maxIDLength: Int
        let maxEventIDLength: Int

        enum CodingKeys: String, CodingKey {
            case maxFrameBytes = "max_frame_bytes"
            case maxAckBytes = "max_ack_bytes"
            case maxNoticesPerSnapshot = "max_notices_per_snapshot"
            case maxSources = "max_sources"
            case maxActiveNoticesGlobal = "max_active_notices_global"
            case maxDismissedPerSource = "max_dismissed_per_source"
            case maxAlertedPerSource = "max_alerted_per_source"
            case maxTTLSeconds = "max_ttl_seconds"
            case maxTitleScalars = "max_title_scalars"
            case maxDetailScalars = "max_detail_scalars"
            case maxWorktreeBytes = "max_worktree_bytes"
            case maxSourceLength = "max_source_length"
            case maxIDLength = "max_id_length"
            case maxEventIDLength = "max_event_id_length"
        }
    }

    struct LegalPair: Decodable {
        let kind: String
        let urgency: String
        let alertEligible: Bool
        let gentleChime: Bool
        let showsNoticeMark: Bool
        let ntfyMessage: String?
        let nonActionableForEviction: Bool

        enum CodingKeys: String, CodingKey {
            case kind
            case urgency
            case alertEligible = "alert_eligible"
            case gentleChime = "gentle_chime"
            case showsNoticeMark = "shows_notice_mark"
            case ntfyMessage = "ntfy_message"
            case nonActionableForEviction = "non_actionable_for_eviction"
        }
    }

    let schema: String
    let limits: Limits
    let errorCodes: [String]
    let kinds: [String]
    let urgencies: [String]
    let legalPairs: [LegalPair]

    enum CodingKeys: String, CodingKey {
        case schema
        case limits
        case errorCodes = "error_codes"
        case kinds
        case urgencies
        case legalPairs = "legal_pairs"
    }
}

private struct InvalidManifestFixture: Decodable {
    struct CaseItem: Decodable {
        let file: String
        let expectedError: String

        enum CodingKeys: String, CodingKey {
            case file
            case expectedError = "expected_error"
        }
    }

    let effectiveNowUnix: Int64
    let cases: [CaseItem]

    enum CodingKeys: String, CodingKey {
        case effectiveNowUnix = "effective_now_unix"
        case cases
    }
}

private struct AcksFixture: Decodable {
    struct Entry: Decodable {
        let name: String
        let kind: String
        let accepted: Int?
        let error: String?
        let wireLine: String

        enum CodingKeys: String, CodingKey {
            case name
            case kind
            case accepted
            case error
            case wireLine = "wire_line"
        }
    }

    let acks: [Entry]
}

// MARK: - 1. Golden Corpus SHA256SUMS Integrity

@Suite struct ExternalWireCorpusIntegrityTests {
    @Test func sha256SumsMatchEveryBundledFixtureWithNoUnlistedFiles() throws {
        let root = try ExternalFixtureLoader.rootDirectory()
        let checksumsData = try ExternalFixtureLoader.data(at: "SHA256SUMS")
        let checksumsText = try #require(String(bytes: checksumsData, encoding: .utf8))
        let lines = checksumsText.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.last == "")

        var listedPaths: [String] = []
        var expectedByPath: [String: String] = [:]

        for line in lines where !line.isEmpty {
            let parts = line.components(separatedBy: "  ")
            try #require(parts.count == 2, "Malformed SHA256SUMS line: \(line)")
            let expectedDigest = parts[0]
            let relativePath = parts[1]
            #expect(expectedDigest.count == 64)
            #expect(expectedByPath[relativePath] == nil, "Duplicate SHA256SUMS entry: \(relativePath)")
            listedPaths.append(relativePath)
            expectedByPath[relativePath] = expectedDigest

            let fileData = try ExternalFixtureLoader.data(at: relativePath)
            let actualDigest = ExternalFixtureLoader.sha256Hex(fileData)
            #expect(actualDigest == expectedDigest, "SHA-256 mismatch for \(relativePath)")
        }

        #expect(listedPaths == listedPaths.sorted(), "SHA256SUMS entries must be sorted")

        // Walk the bundled directory to prove zero unlisted files exist.
        let fm = FileManager.default
        let enumerator = try #require(
            fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )
        let rootPath = root.standardizedFileURL.path
        var actualFiles = Set<String>()
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            #expect(fullPath.hasPrefix(rootPath + "/"))
            let relative = String(fullPath.dropFirst(rootPath.count + 1))
            if relative == "SHA256SUMS" { continue }
            actualFiles.insert(relative)
        }

        #expect(actualFiles == Set(listedPaths))
        #expect(!actualFiles.isEmpty)
    }
}

// MARK: - 2. Unicode 15.1.0 Allowlist & Sanitizer

@Suite struct ExternalWireUnicodeSanitizerTests {
    @Test func allowlistMatchesPinnedUnicode151FixtureExactly() throws {
        let fixture = try ExternalFixtureLoader.decodeJSON(
            UnicodeAllowlistFixture.self,
            at: "unicode-allowlist.json"
        )
        #expect(UnicodeSanitizer.unicodeVersion == "15.1.0")
        #expect(fixture.version == UnicodeSanitizer.unicodeVersion)
        #expect(fixture.categories == ["L", "M", "N", "P", "S"])
        #expect(fixture.extra == [0x20])
        #expect(fixture.excludedProperty == "Variation_Selector")
        #expect(fixture.scalarCount == 149_365)
        #expect(fixture.ranges.count == 712)
        try #require(UnicodeSanitizer.allowedRanges.count == fixture.ranges.count)

        var totalScalars = 0
        var previousEnd: UInt32?
        for (index, pair) in fixture.ranges.enumerated() {
            try #require(pair.count == 2)
            let expectedStart = pair[0]
            let expectedEnd = pair[1]
            let (actualStart, actualEnd) = UnicodeSanitizer.allowedRanges[index]
            #expect(actualStart == expectedStart)
            #expect(actualEnd == expectedEnd)
            #expect(actualStart <= actualEnd)
            if let prev = previousEnd {
                #expect(actualStart > prev + 1, "Ranges must be strictly sorted and coalesced")
            }
            previousEnd = actualEnd
            totalScalars += Int(actualEnd - actualStart + 1)
        }
        #expect(totalScalars == 149_365)
    }

    @Test func isAllowedBoundaryAndDisallowedScalars() {
        // ASCII printable bounds and space.
        #expect(UnicodeSanitizer.isAllowed(Unicode.Scalar(0x0020)!))
        #expect(UnicodeSanitizer.isAllowed(Unicode.Scalar(0x007E)!))
        #expect(!UnicodeSanitizer.isAllowed(Unicode.Scalar(0x001F)!))
        #expect(!UnicodeSanitizer.isAllowed(Unicode.Scalar(0x007F)!))
        #expect(!UnicodeSanitizer.isAllowed(Unicode.Scalar(0x00A0)!))
        #expect(UnicodeSanitizer.isAllowed(Unicode.Scalar(0x00A1)!))

        // Bidi, zero-width, line/paragraph separators, PUA, Unicode Tags, Variation Selectors.
        let disallowed: [UInt32] = [
            0x0000, 0x0009, 0x000A, 0x000D, 0x0085, 0x00AD,
            0x180B, 0x180D, 0x180F,
            0x200B, 0x200D, 0x200E, 0x2028, 0x2029, 0x202E, 0x2066, 0x2069,
            0xE000, 0xF8FF, 0xFE00, 0xFE0F,
            0x1C89, 0x1FA89, // Assigned in Unicode 16.0, unassigned in pinned 15.1.0.
            0xE0001, 0xE0061, 0xE007F,
            0xE0100, 0xE01EF,
        ]
        for value in disallowed {
            #expect(!UnicodeSanitizer.isAllowed(Unicode.Scalar(value)!), "Expected U+\(String(value, radix: 16)) disallowed")
        }

        // Highest allowed scalar in Unicode 15.1.0 table and one past it.
        #expect(UnicodeSanitizer.isAllowed(Unicode.Scalar(0x323AF)!))
        #expect(!UnicodeSanitizer.isAllowed(Unicode.Scalar(0x323B0)!))
    }

    @Test func sanitizerVectorsPassFilterAndTruncate() throws {
        let fixture = try ExternalFixtureLoader.decodeJSON(
            SanitizerVectorsFixture.self,
            at: "sanitizer-vectors.json"
        )
        #expect(fixture.unicodeVersion == UnicodeSanitizer.unicodeVersion)
        #expect(!fixture.filterVectors.isEmpty)
        #expect(!fixture.truncateVectors.isEmpty)

        for vector in fixture.filterVectors {
            let actual = UnicodeSanitizer.filter(vector.input)
            #expect(
                actual.unicodeScalars.elementsEqual(vector.expected.unicodeScalars),
                "Filter vector '\(vector.name)' failed"
            )
        }

        for vector in fixture.truncateVectors {
            let actual = UnicodeSanitizer.truncate(vector.input, maxScalars: vector.maxScalars)
            #expect(
                actual.unicodeScalars.elementsEqual(vector.expected.unicodeScalars),
                "Truncate vector '\(vector.name)' failed"
            )
        }
    }

    @Test func stripANSILeavesIncompleteEscapesAndStripsFollowingCompleteSequence() {
        #expect(UnicodeSanitizer.stripANSI("\u{1B}") == "\u{1B}")
        #expect(UnicodeSanitizer.stripANSI("\u{1B}[") == "\u{1B}[")
        #expect(UnicodeSanitizer.stripANSI("\u{1B}]") == "\u{1B}]")
        #expect(UnicodeSanitizer.stripANSI("\u{9B}31") == "\u{9B}31")
        #expect(UnicodeSanitizer.stripANSI("\u{9D}0;unterminated") == "\u{9D}0;unterminated")
        #expect(UnicodeSanitizer.stripANSI("\u{1B}]0;broken\u{1B}[31mred\u{1B}[0m") == "\u{1B}]0;brokenred")
        #expect(UnicodeSanitizer.filter("\u{1B}]0;broken\u{1B}[31mred\u{1B}[0m") == "]0;brokenred")
        #expect(UnicodeSanitizer.stripANSI("\u{9D}0;broken\u{9B}31mred\u{9B}0m") == "\u{9D}0;brokenred")
        #expect(UnicodeSanitizer.filter("\u{9D}0;broken\u{9B}31mred\u{9B}0m") == "0;brokenred")
    }

    @Test func filterNeverTruncatesLongInputs() {
        let longInput = String(repeating: "a", count: 500)
        #expect(UnicodeSanitizer.filter(longInput).unicodeScalars.count == 500)
    }
}

// MARK: - 3. Wire Pairs, Limits & Metadata Parity

@Suite struct ExternalWireContractMetadataTests {
    @Test func wirePairsFixtureMatchesConstantsKindsUrgenciesErrorsAndBehaviors() throws {
        let fixture = try ExternalFixtureLoader.decodeJSON(
            WirePairsFixture.self,
            at: "wire-pairs.json"
        )

        #expect(fixture.schema == ExternalWire.schemaVersion)
        #expect(fixture.limits.maxFrameBytes == ExternalWire.maxFrameBytes)
        #expect(fixture.limits.maxAckBytes == ExternalWire.maxAckBytes)
        #expect(fixture.limits.maxNoticesPerSnapshot == ExternalWire.maxNoticesPerSnapshot)
        #expect(fixture.limits.maxSources == ExternalWire.maxSources)
        #expect(fixture.limits.maxActiveNoticesGlobal == ExternalWire.maxActiveNoticesGlobal)
        #expect(fixture.limits.maxDismissedPerSource == ExternalWire.maxDismissedPerSource)
        #expect(fixture.limits.maxAlertedPerSource == ExternalWire.maxAlertedPerSource)
        #expect(fixture.limits.maxTTLSeconds == ExternalWire.maxTTLSeconds)
        #expect(fixture.limits.maxTitleScalars == ExternalWire.maxTitleScalars)
        #expect(fixture.limits.maxDetailScalars == ExternalWire.maxDetailScalars)
        #expect(fixture.limits.maxWorktreeBytes == ExternalWire.maxWorktreeBytes)
        #expect(fixture.limits.maxSourceLength == ExternalWire.maxSourceLength)
        #expect(fixture.limits.maxIDLength == ExternalWire.maxIDLength)
        #expect(fixture.limits.maxEventIDLength == ExternalWire.maxEventIDLength)

        #expect(fixture.errorCodes == ExternalWireErrorCode.allCases.map(\.rawValue))
        #expect(ExternalWireErrorCode.allCases.count == 13)
        #expect(fixture.kinds == ExternalNoticeKind.allCases.map(\.rawValue))
        #expect(ExternalNoticeKind.allCases.count == 13)
        #expect(fixture.urgencies == ExternalNoticeUrgency.allCases.map(\.rawValue))
        #expect(ExternalNoticeUrgency.allCases.count == 3)

        #expect(fixture.legalPairs.count == 15)
        try #require(ExternalWire.legalPairs.count == fixture.legalPairs.count)
        #expect(ExternalNoticeBehavior.legalPairs.count == 15)

        var legalSet = Set<String>()
        for (index, item) in fixture.legalPairs.enumerated() {
            let kind = try #require(ExternalNoticeKind(rawValue: item.kind))
            let urgency = try #require(ExternalNoticeUrgency(rawValue: item.urgency))
            #expect(ExternalWire.legalPairs[index].0 == kind)
            #expect(ExternalWire.legalPairs[index].1 == urgency)

            let behavior = try #require(ExternalWire.behavior(for: kind, urgency: urgency))
            #expect(ExternalNoticeBehavior.behavior(for: kind, urgency: urgency) == behavior)
            #expect(behavior.kind == kind)
            #expect(behavior.urgency == urgency)
            #expect(behavior.alertEligible == item.alertEligible)
            #expect(behavior.gentleChime == item.gentleChime)
            #expect(behavior.showsNoticeMark == item.showsNoticeMark)
            #expect(behavior.ntfyMessage == item.ntfyMessage)
            #expect(behavior.isNonActionableForEviction == item.nonActionableForEviction)

            let notice = ExternalNotice(
                id: "id:\(index)",
                eventID: "evt_\(index)",
                kind: kind,
                urgency: urgency,
                title: "Notice",
                expiresAtUnix: 1_766_003_600
            )
            #expect(notice.behavior == behavior)
            #expect(notice.isNonActionableForEviction == item.nonActionableForEviction)

            legalSet.insert("\(kind.rawValue)/\(urgency.rawValue)")
        }

        // Verify all 24 illegal (kind, urgency) pairs return nil.
        var illegalCount = 0
        for kind in ExternalNoticeKind.allCases {
            for urgency in ExternalNoticeUrgency.allCases {
                let key = "\(kind.rawValue)/\(urgency.rawValue)"
                if !legalSet.contains(key) {
                    #expect(ExternalWire.behavior(for: kind, urgency: urgency) == nil, "Expected \(key) to be illegal")
                    illegalCount += 1
                }
            }
        }
        #expect(illegalCount == 24)

        // Exactly three pairs are non-actionable for eviction.
        let nonActionable = ExternalWire.legalPairs.compactMap { pair -> String? in
            guard let b = ExternalWire.behavior(for: pair.0, urgency: pair.1),
                  b.isNonActionableForEviction else { return nil }
            return "\(pair.0.rawValue)/\(pair.1.rawValue)"
        }
        #expect(nonActionable == ["closed/done", "stale_head/done", "info/done"])
    }
}

// MARK: - 4. Valid Fixtures & Round-Trip Encoding

@Suite struct ExternalWireValidFixturesTests {
    @Test func allValidFramesDecodeAndRoundTripCleanly() throws {
        let manifest = try ExternalFixtureLoader.decodeJSON(RootManifestFixture.self, at: "manifest.json")
        #expect(manifest.schema == ExternalWire.schemaVersion)
        #expect(manifest.effectiveNowUnix == 1_766_000_000)
        #expect(manifest.validFrames.count == 7)

        // Verify no valid frame file in valid/ was forgotten in manifest.json.
        let validDir = try ExternalFixtureLoader.rootDirectory().appendingPathComponent("valid")
        let filesInValid = try FileManager.default
            .contentsOfDirectory(atPath: validDir.path)
            .filter { $0 != "acks.json" }
            .map { "valid/\($0)" }
            .sorted()
        #expect(filesInValid == manifest.validFrames.sorted())

        var observedPairs = Set<String>()

        for relPath in manifest.validFrames {
            let raw = try ExternalFixtureLoader.data(at: relPath)
            let frame = try ExternalWire.decodeFrame(raw, effectiveNowUnix: manifest.effectiveNowUnix)

            // Round-trip through deterministic encoder.
            let encoded = ExternalWire.encodeFrame(frame)
            #expect(encoded.count <= ExternalWire.maxFrameBytes)
            let encodedText = try #require(String(bytes: encoded, encoding: .utf8))
            #expect(!encodedText.contains(#"\/"#), "encodeFrame must not escape slashes")
            let roundTripped = try ExternalWire.decodeFrame(encoded, effectiveNowUnix: manifest.effectiveNowUnix)
            #expect(roundTripped == frame, "Round-trip mismatch for \(relPath)")

            if case .snapshot(_, let notices) = frame {
                for notice in notices {
                    observedPairs.insert("\(notice.kind.rawValue)/\(notice.urgency.rawValue)")
                }
            }
        }

        // All 15 legal pairs are exercised across the valid fixture corpus.
        #expect(observedPairs.count == 15)
    }

    @Test func validFixtureSpecificSemanticsMatchExpectations() throws {
        let now: Int64 = 1_766_000_000

        let ping = try ExternalWire.decodeFrame(
            try ExternalFixtureLoader.data(at: "valid/ping.json"),
            effectiveNowUnix: now
        )
        #expect(ping == .ping(source: "gh_watch"))
        #expect(ping.source == "gh_watch")

        let empty = try ExternalWire.decodeFrame(
            try ExternalFixtureLoader.data(at: "valid/snapshot-empty.json"),
            effectiveNowUnix: now
        )
        #expect(empty == .snapshot(source: "gh_watch", notices: []))

        let full = try ExternalWire.decodeFrame(
            try ExternalFixtureLoader.data(at: "valid/snapshot-full.json"),
            effectiveNowUnix: now
        )
        guard case .snapshot(let source, let notices) = full else {
            Issue.record("Expected snapshot frame")
            return
        }
        #expect(source == "gh_watch")
        try #require(notices.count == 3)
        #expect(notices[0].title == "PR #42 ready to merge")
        #expect(notices[0].detail == "Line1 Line2")
        #expect(notices[0].worktree == "/work/app")
        #expect(notices[0].url == "https://github.com/owner/repo/pull/42")
        #expect(notices[0].parsedURL?.absoluteString == "https://github.com/owner/repo/pull/42")
        #expect(notices[0].reconcile == true)

        #expect(notices[1].detail == "")
        #expect(notices[1].worktree == "")
        #expect(notices[1].url == "https://github.com/owner/repo/issues/99")
        #expect(notices[1].parsedURL?.absoluteString == "https://github.com/owner/repo/issues/99")
        #expect(notices[1].reconcile == false)

        // Already-expired notice (0 < expires_at_unix <= now) is accepted at the wire layer.
        #expect(notices[2].expiresAtUnix == now - 1000)
        #expect(notices[2].parsedURL == nil)

        let boundaries = try ExternalWire.decodeFrame(
            try ExternalFixtureLoader.data(at: "valid/snapshot-boundaries.json"),
            effectiveNowUnix: now
        )
        guard case .snapshot(let boundarySource, let boundaryNotices) = boundaries else {
            Issue.record("Expected boundaries snapshot")
            return
        }
        #expect(boundarySource.utf8.count == ExternalWire.maxSourceLength)
        try #require(boundaryNotices.count == ExternalWire.maxNoticesPerSnapshot)
        #expect(boundaryNotices[0].id.utf8.count == ExternalWire.maxIDLength)
        #expect(boundaryNotices[0].eventID.utf8.count == ExternalWire.maxEventIDLength)
        #expect(boundaryNotices[0].title.unicodeScalars.count == 1)
        #expect(boundaryNotices[0].worktree.utf8.count == ExternalWire.maxWorktreeBytes)
        #expect(boundaryNotices[0].expiresAtUnix == now + ExternalWire.maxTTLSeconds)
        #expect(boundaryNotices[1].title.unicodeScalars.count == ExternalWire.maxTitleScalars)
        #expect(boundaryNotices[1].detail.unicodeScalars.count == ExternalWire.maxDetailScalars)
        #expect(boundaryNotices[1].expiresAtUnix == 1)
        #expect(boundaryNotices[2].title == "確認 café PR")

        let maxBytesData = try ExternalFixtureLoader.data(at: "valid/snapshot-max-frame-bytes.json")
        #expect(maxBytesData.count == ExternalWire.maxFrameBytes)
        let maxBytesFrame = try ExternalWire.decodeFrame(maxBytesData, effectiveNowUnix: now)
        if case .snapshot(_, let maxNotices) = maxBytesFrame {
            #expect(maxNotices.count == ExternalWire.maxNoticesPerSnapshot)
        } else {
            Issue.record("Expected snapshot frame for max-frame-bytes")
        }
    }
}

// MARK: - 5. Invalid Fixtures & Parser Edge Cases

@Suite struct ExternalWireInvalidFixturesTests {
    @Test func everyInvalidFixtureFailsWithExactExpectedCodeAndNoneAreUnlisted() throws {
        let rootManifest = try ExternalFixtureLoader.decodeJSON(RootManifestFixture.self, at: "manifest.json")
        let manifest = try ExternalFixtureLoader.decodeJSON(
            InvalidManifestFixture.self,
            at: rootManifest.invalidManifest
        )
        #expect(manifest.effectiveNowUnix == rootManifest.effectiveNowUnix)
        #expect(manifest.effectiveNowUnix == 1_766_000_000)
        #expect(manifest.cases.count == 45)

        let invalidDir = try ExternalFixtureLoader.rootDirectory().appendingPathComponent("invalid")
        let actualFiles = try FileManager.default.contentsOfDirectory(atPath: invalidDir.path).sorted()
        let listedFiles = manifest.cases.map(\.file).sorted()
        #expect(actualFiles == listedFiles, "Every file under invalid/ must be listed in invalid-manifest.json")

        for item in manifest.cases {
            let expected = try #require(
                ExternalWireErrorCode(rawValue: item.expectedError),
                "Unknown error code in manifest: \(item.expectedError)"
            )
            let raw = try ExternalFixtureLoader.data(at: "invalid/\(item.file)")
            do {
                _ = try ExternalWire.decodeFrame(raw, effectiveNowUnix: manifest.effectiveNowUnix)
                Issue.record("Expected invalid/\(item.file) to fail with \(expected.rawValue), but it decoded")
            } catch let error as ExternalWireErrorCode {
                #expect(error == expected, "invalid/\(item.file): expected \(expected.rawValue), got \(error.rawValue)")
            } catch {
                Issue.record("invalid/\(item.file): unexpected error type \(error)")
            }
        }
    }

    @Test func strictJSONParserRejectsAdversarialPayloads() {
        let now: Int64 = 1_766_000_000

        let malformedPayloads: [Data] = [
            Data(),
            Data("   \t\n\r ".utf8),
            // Nesting depth > 16.
            Data((String(repeating: "[", count: 17) + String(repeating: "]", count: 17)).utf8),
            // Malformed numbers.
            Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":01}]}"#.utf8),
            Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":+1}]}"#.utf8),
            Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":1.}]}"#.utf8),
            Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":.5}]}"#.utf8),
            Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":1e}]}"#.utf8),
            // Unescaped C0 control byte inside string.
            Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0x01, 0x22, 0x7D]),
            // Invalid backslash escape.
            Data(#"{"schema":"\a"}"#.utf8),
            // Lone low surrogate and mismatched high surrogate.
            Data(#"{"schema":"\uDC00"}"#.utf8),
            Data(#"{"schema":"\uD800\u0041"}"#.utf8),
            // Non-JSON whitespace (vertical tab).
            Data([0x0B, 0x7B, 0x7D]),
            // Overlong UTF-8 (0xC0 0xAF) and UTF-8 encoded surrogate (0xED 0xA0 0x80).
            Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xC0, 0xAF, 0x22, 0x7D]),
            Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xED, 0xA0, 0x80, 0x22, 0x7D]),
        ]

        for payload in malformedPayloads {
            #expect(throws: ExternalWireErrorCode.malformedJSON) {
                _ = try ExternalWire.decodeFrame(payload, effectiveNowUnix: now)
            }
        }
    }

    @Test func jsonObjectKeysUseExactCodePointEqualityWithoutNormalization() {
        let now: Int64 = 1_766_000_000

        // Canonically equivalent but code-point-distinct keys are not JSON duplicates;
        // they pass strict parsing and fail with unknown_field.
        let distinctUnknownPairs: [String] = [
            #"{"schema":"bellhop.external.v1","kind":"ping","source":"gh_watch","e\u0301":1,"\u00e9":2}"#,
            #"{"schema":"bellhop.external.v1","kind":"ping","source":"gh_watch","K":1,"\u212A":2}"#,
            #"{"schema":"bellhop.external.v1","kind":"snapshot","source":"gh_watch","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":1766003600,"e\u0301":1,"\u00e9":2}]}"#,
        ]
        for payload in distinctUnknownPairs {
            #expect(throws: ExternalWireErrorCode.unknownField) {
                _ = try ExternalWire.decodeFrame(Data(payload.utf8), effectiveNowUnix: now)
            }
        }

        // Identical decoded code points still fail as duplicate keys (malformed_json).
        let duplicateDecodedKey = Data(#"{"schema":"bellhop.external.v1","kind":"ping","source":"a","sourc\u0065":"b"}"#.utf8)
        #expect(throws: ExternalWireErrorCode.malformedJSON) {
            _ = try ExternalWire.decodeFrame(duplicateDecodedKey, effectiveNowUnix: now)
        }
    }

    @Test func strictNumericAndIdentifierAndOverflowEdgeCases() throws {
        let now: Int64 = 1_766_000_000

        // Valid JSON exponent & int64-overflow numbers fail schema type check (not malformed_json).
        let exponentExpiry = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":1e9}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidSchema) {
            _ = try ExternalWire.decodeFrame(exponentExpiry, effectiveNowUnix: now)
        }

        let overflowExpiry = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":99999999999999999999}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidSchema) {
            _ = try ExternalWire.decodeFrame(overflowExpiry, effectiveNowUnix: now)
        }

        // event_id disallows '/' and '#'.
        let slashEventID = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e/1","kind":"info","urgency":"done","title":"t","expires_at_unix":1766003600}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidSchema) {
            _ = try ExternalWire.decodeFrame(slashEventID, effectiveNowUnix: now)
        }

        let hashEventID = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e#1","kind":"info","urgency":"done","title":"t","expires_at_unix":1766003600}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidSchema) {
            _ = try ExternalWire.decodeFrame(hashEventID, effectiveNowUnix: now)
        }

        // Valid surrogate pair inside title decodes cleanly to supplementary plane scalar.
        let validSurrogate = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"ok \uD83D\uDE80","expires_at_unix":1766003600}]}"#.utf8)
        let decoded = try ExternalWire.decodeFrame(validSurrogate, effectiveNowUnix: now)
        if case .snapshot(_, let notices) = decoded {
            try #require(notices.count == 1)
            #expect(notices[0].title == "ok 🚀")
        } else {
            Issue.record("Expected snapshot")
        }

        // Missing or non-string notice kind/urgency remain invalid_schema (not invalid_pair).
        let nonStringKindOrUrgency: [String] = [
            #"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":123,"urgency":"done","title":"t","expires_at_unix":1766003600}]}"#,
            #"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":true,"title":"t","expires_at_unix":1766003600}]}"#,
            #"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","urgency":"done","title":"t","expires_at_unix":1766003600}]}"#,
        ]
        for payload in nonStringKindOrUrgency {
            #expect(throws: ExternalWireErrorCode.invalidSchema) {
                _ = try ExternalWire.decodeFrame(Data(payload.utf8), effectiveNowUnix: now)
            }
        }

        // Overflow-safe TTL check near Int64.max and with negative effectiveNowUnix.
        let nearMaxFrame = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":9223372036854775807}]}"#.utf8)
        let nearMaxDecoded = try ExternalWire.decodeFrame(nearMaxFrame, effectiveNowUnix: Int64.max - 10)
        if case .snapshot(_, let notices) = nearMaxDecoded {
            try #require(notices.count == 1)
            #expect(notices[0].expiresAtUnix == Int64.max)
        } else {
            Issue.record("Expected snapshot near Int64.max")
        }

        let positiveExpiry = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","expires_at_unix":1}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidExpiry) {
            _ = try ExternalWire.decodeFrame(positiveExpiry, effectiveNowUnix: -100_000)
        }

        // DEL (0x7F) and C1 (0x85) rejected in worktree.
        let delWorktree = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","worktree":"/work/\u007f","expires_at_unix":1766003600}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidSchema) {
            _ = try ExternalWire.decodeFrame(delWorktree, effectiveNowUnix: now)
        }
        let c1Worktree = Data(#"{"schema":"bellhop.external.v1","kind":"snapshot","source":"a","notices":[{"id":"n1","event_id":"e1","kind":"info","urgency":"done","title":"t","worktree":"/work/\u0085","expires_at_unix":1766003600}]}"#.utf8)
        #expect(throws: ExternalWireErrorCode.invalidSchema) {
            _ = try ExternalWire.decodeFrame(c1Worktree, effectiveNowUnix: now)
        }
    }
}

// MARK: - 6. Chunked EOF Frame Buffer

@Suite struct ExternalWireFrameBufferTests {
    @Test func fragmentedDeliveryDecodesIdenticallyToSingleBuffer() throws {
        let now: Int64 = 1_766_000_000
        let raw = try ExternalFixtureLoader.data(at: "valid/snapshot-full.json")
        let expected = try ExternalWire.decodeFrame(raw, effectiveNowUnix: now)

        // 1-byte chunks.
        var oneByte = ExternalWireFrameBuffer()
        for byte in raw {
            try oneByte.append(Data([byte]))
        }
        #expect(oneByte.byteCount == raw.count)
        #expect(try oneByte.finish(effectiveNowUnix: now) == expected)

        // Exact 16,384-byte frame delivered in irregular chunks.
        let maxRaw = try ExternalFixtureLoader.data(at: "valid/snapshot-max-frame-bytes.json")
        #expect(maxRaw.count == ExternalWire.maxFrameBytes)
        var chunked = ExternalWireFrameBuffer()
        var offset = 0
        let sizes = [1, 7, 256, 1023, 4096]
        var step = 0
        while offset < maxRaw.count {
            let size = min(sizes[step % sizes.count], maxRaw.count - offset)
            try chunked.append(maxRaw[offset..<(offset + size)])
            offset += size
            step += 1
        }
        #expect(chunked.byteCount == ExternalWire.maxFrameBytes)
        let decoded = try chunked.finish(effectiveNowUnix: now)
        #expect(decoded == (try ExternalWire.decodeFrame(maxRaw, effectiveNowUnix: now)))
    }

    @Test func bufferRejectsByte16385ImmediatelyWithoutMutatingState() throws {
        let maxRaw = try ExternalFixtureLoader.data(at: "valid/snapshot-max-frame-bytes.json")
        var buffer = ExternalWireFrameBuffer()
        try buffer.append(maxRaw)
        #expect(buffer.byteCount == ExternalWire.maxFrameBytes)

        #expect(throws: ExternalWireErrorCode.oversize) {
            try buffer.append(Data([0x20]))
        }
        #expect(buffer.byteCount == ExternalWire.maxFrameBytes)

        // Single oversize chunk leaves empty buffer untouched.
        let oversizeRaw = try ExternalFixtureLoader.data(at: "invalid/oversize.json")
        #expect(oversizeRaw.count == ExternalWire.maxFrameBytes + 1)
        var empty = ExternalWireFrameBuffer()
        #expect(throws: ExternalWireErrorCode.oversize) {
            try empty.append(oversizeRaw)
        }
        #expect(empty.byteCount == 0)
        #expect(throws: ExternalWireErrorCode.malformedJSON) {
            _ = try empty.finish(effectiveNowUnix: 1_766_000_000)
        }
    }
}

// MARK: - 7. Compact Newline-Terminated ACK Codec

@Suite struct ExternalWireAckTests {
    @Test func canonicalAcksDecodeAndEncodeByteForByte() throws {
        let rootManifest = try ExternalFixtureLoader.decodeJSON(RootManifestFixture.self, at: "manifest.json")
        let fixture = try ExternalFixtureLoader.decodeJSON(AcksFixture.self, at: rootManifest.acks)
        #expect(fixture.acks.count == 4 + ExternalWireErrorCode.allCases.count)

        for entry in fixture.acks {
            let expectedAck: ExternalWireAck
            switch entry.kind {
            case "ping_ok":
                expectedAck = .pingOK
            case "snapshot_ok":
                expectedAck = .snapshotOK(accepted: try #require(entry.accepted))
            case "rejected":
                let rawError = try #require(entry.error)
                let code = try #require(ExternalWireErrorCode(rawValue: rawError))
                expectedAck = .rejected(code)
            default:
                Issue.record("Unknown ack fixture kind \(entry.kind)")
                continue
            }

            let wireBytes = Data(entry.wireLine.utf8)
            #expect(wireBytes.count <= ExternalWire.maxAckBytes)
            let decoded = try ExternalWireAck.decodeLine(wireBytes)
            #expect(decoded == expectedAck, "ACK decode mismatch for \(entry.name)")
            #expect(decoded.encodeLine() == wireBytes, "ACK encode mismatch for \(entry.name)")
        }
    }

    @Test func ackDecoderRejectsMalformedAndSchemaInvalidLines() {
        // Oversize (257 bytes).
        let oversize = Data((#"{"ok":true}"# + String(repeating: " ", count: 245) + "\n").utf8)
        #expect(oversize.count == ExternalWire.maxAckBytes + 1)
        #expect(throws: ExternalWireErrorCode.oversize) {
            _ = try ExternalWireAck.decodeLine(oversize)
        }

        // Malformed lines: empty, missing newline, embedded CR/LF, CRLF, double newline, duplicate keys, BOM.
        let malformed: [Data] = [
            Data(),
            Data(#"{"ok":true}"#.utf8),
            Data("{\"ok\":\ntrue}\n".utf8),
            Data("{\"ok\":true}\r\n".utf8),
            Data("{\"ok\":\rtrue}\n".utf8),
            Data("{\"ok\":true}\n\n".utf8),
            Data("{\"ok\":true,\"ok\":true}\n".utf8),
            Data("{\"ok\":true,\"\\u006fk\":true}\n".utf8),
            Data([0xEF, 0xBB, 0xBF]) + Data("{\"ok\":true}\n".utf8),
        ]
        for line in malformed {
            #expect(throws: ExternalWireErrorCode.malformedJSON) {
                _ = try ExternalWireAck.decodeLine(line)
            }
        }

        // Unknown fields (including cross-branch keys and canonically equivalent distinct unknown keys).
        let unknownFieldLines: [String] = [
            "{\"ok\":true,\"extra\":1}\n",
            "{\"ok\":true,\"error\":\"timeout\"}\n",
            "{\"ok\":false,\"error\":\"timeout\",\"accepted\":0}\n",
            "{\"ok\":true,\"e\\u0301\":1,\"\\u00e9\":2}\n",
            "{\"ok\":true,\"K\":1,\"\\u212A\":2}\n",
        ]
        for line in unknownFieldLines {
            #expect(throws: ExternalWireErrorCode.unknownField) {
                _ = try ExternalWireAck.decodeLine(Data(line.utf8))
            }
        }

        // Schema-invalid lines (including accepted count above maxNoticesPerSnapshot).
        let invalidSchemaLines: [String] = [
            "[]\n",
            "{}\n",
            "{\"ok\":1}\n",
            "{\"ok\":true,\"accepted\":-1}\n",
            "{\"ok\":true,\"accepted\":13}\n",
            "{\"ok\":true,\"accepted\":1.0}\n",
            "{\"ok\":true,\"accepted\":true}\n",
            "{\"ok\":false}\n",
            "{\"ok\":false,\"error\":\"not_a_code\"}\n",
            "{\"ok\":false,\"error\":123}\n",
        ]
        for line in invalidSchemaLines {
            #expect(throws: ExternalWireErrorCode.invalidSchema) {
                _ = try ExternalWireAck.decodeLine(Data(line.utf8))
            }
        }

        // Upper boundary accepted == maxNoticesPerSnapshot (12) decodes and encodes cleanly.
        let maxAcceptedWire = Data("{\"ok\":true,\"accepted\":12}\n".utf8)
        let maxAccepted = try? ExternalWireAck.decodeLine(maxAcceptedWire)
        #expect(maxAccepted == .snapshotOK(accepted: ExternalWire.maxNoticesPerSnapshot))
        #expect(maxAccepted?.encodeLine() == maxAcceptedWire)
    }
}

// MARK: - 8. Strict Public GitHub URL Validator

@Suite struct ExternalWireGitHubURLTests {
    @Test(arguments: [
        "https://github.com/owner/repo/pull/1",
        "https://github.com/owner/repo/issues/42",
        "https://github.com/A/b/pull/999999999999999999",
        "https://github.com/owner.name_1-2/repo.name_3-4/issues/100",
        "https://github.com/" + String(repeating: "a", count: 100) + "/" + String(repeating: "b", count: 100) + "/pull/7",
    ])
    func acceptsStrictPublicPullAndIssueURLs(raw: String) {
        let url = GitHubURL.publicPullOrIssue(raw)
        #expect(url != nil)
        #expect(url?.absoluteString == raw)
    }

    @Test(arguments: [
        "",
        "http://github.com/owner/repo/pull/1",
        "HTTPS://github.com/owner/repo/pull/1",
        "https://GitHub.com/owner/repo/pull/1",
        "https://api.github.com/owner/repo/pull/1",
        "https://github.com.evil.example/owner/repo/pull/1",
        "https://github.com:443/owner/repo/pull/1",
        "https://user@github.com/owner/repo/pull/1",
        "https://user:pass@github.com/owner/repo/pull/1",
        "https://github.com/owner/repo/pull/1/",
        "https://github.com/owner/repo/pull/1/files",
        "https://github.com/owner/repo/pull",
        "https://github.com//repo/pull/1",
        "https://github.com/owner//pull/1",
        "https://github.com/./repo/pull/1",
        "https://github.com/../repo/pull/1",
        "https://github.com/owner/../pull/1",
        "https://github.com/.owner/repo/pull/1",
        "https://github.com/owner/-repo/pull/1",
        "https://github.com/owner/repo/pull/0",
        "https://github.com/owner/repo/pull/01",
        "https://github.com/owner/repo/pull/1000000000000000000",
        "https://github.com/owner/repo/pull/-1",
        "https://github.com/owner/repo/pull/1a",
        "https://github.com/owner/repo/issue/1",
        "https://github.com/owner/repo/pulls/1",
        "https://github.com/owner/repo/commit/1",
        "https://github.com/owner/repo/PULL/1",
        "https://github.com/owner/repo/pull/1?w=1",
        "https://github.com/owner/repo/pull/1?",
        "https://github.com/owner/repo/pull/1#discussion_r1",
        "https://github.com/owner/repo/pull/1#",
        "https://github.com/owner\\repo/pull/1",
        "https://github.com/owner/repo/pull/%31",
        "https://github.com/%6fwner/repo/pull/1",
        " https://github.com/owner/repo/pull/1",
        "https://github.com/owner/repo/pull/1 ",
        "https://github.com/owner/repo/pull/1\n",
        "https://github.com/owner/repo/pull/1\u{00}",
        "https://github.com/" + String(repeating: "a", count: 101) + "/repo/pull/1",
        "https://github.com/owner/" + String(repeating: "b", count: 101) + "/pull/1",
        "https://github.com/\u{043E}wner/repo/pull/1",
    ])
    func rejectsAdversarialOrNonCanonicalURLs(raw: String) {
        #expect(GitHubURL.publicPullOrIssue(raw) == nil, "Expected URL to be rejected: \(raw)")
    }

    @Test func aPullRequestLinkGivesItsRepositoryAndNumber() throws {
        let raw = "https://github.com/owner.name_1-2/repo.name_3-4/pull/100"
        let link = try #require(GitHubURL.publicPullRequest(raw))
        #expect(link.url.absoluteString == raw)
        #expect(link.repository == "owner.name_1-2/repo.name_3-4")
        #expect(link.number == 100)
        #expect(GitHubURL.publicPullRequest("https://github.com/A/b/pull/999999999999999999")?.number
            == 999_999_999_999_999_999)
    }

    @Test(arguments: [
        "",
        "https://github.com/owner/repo/issues/42",
        "https://github.com/owner/repo/pull/new/topic",
        "https://github.com/owner/repo/pull/1/",
        "https://github.com/owner/repo/pull/1?w=1",
        "http://github.com/owner/repo/pull/1",
        "https://gitlab.com/owner/repo/pull/1",
        "https://user@github.com/owner/repo/pull/1",
        "https://github.com/owner/repo/pull/0",
    ])
    func anythingButAPublicPullRequestLinkIsNotOne(raw: String) {
        #expect(GitHubURL.publicPullRequest(raw) == nil, "Expected URL to be rejected: \(raw)")
    }
}

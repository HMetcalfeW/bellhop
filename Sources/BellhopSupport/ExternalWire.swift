import Foundation

/// Wire kinds carried by `bellhop.external.v1` notices.
public enum ExternalNoticeKind: String, CaseIterable, Codable, Hashable, Sendable {
    case readyToMerge = "ready_to_merge"
    case reviewPassed = "review_passed"
    case changesRequested = "changes_requested"
    case ciFailed = "ci_failed"
    case conflict = "conflict"
    case needsUpdate = "needs_update"
    case merged = "merged"
    case mergedDifferentHead = "merged_different_head"
    case closed = "closed"
    case staleHead = "stale_head"
    case incompleteSnapshot = "incomplete_snapshot"
    case policyBlocked = "policy_blocked"
    case info = "info"
}

/// Urgency levels carried by `bellhop.external.v1` notices.
public enum ExternalNoticeUrgency: String, CaseIterable, Codable, Hashable, Sendable {
    case done
    case attention
    case error
}

/// Frozen behavioral metadata for each legal `(kind, urgency)` pair.
public struct ExternalNoticeBehavior: Equatable, Hashable, Sendable {
    public let kind: ExternalNoticeKind
    public let urgency: ExternalNoticeUrgency
    public let alertEligible: Bool
    public let gentleChime: Bool
    public let showsNoticeMark: Bool
    public let ntfyMessage: String?

    public init(
        kind: ExternalNoticeKind,
        urgency: ExternalNoticeUrgency,
        alertEligible: Bool,
        gentleChime: Bool,
        showsNoticeMark: Bool,
        ntfyMessage: String?
    ) {
        self.kind = kind
        self.urgency = urgency
        self.alertEligible = alertEligible
        self.gentleChime = gentleChime
        self.showsNoticeMark = showsNoticeMark
        self.ntfyMessage = ntfyMessage
    }

    /// True only for passive `done` notices (`closed/done`, `stale_head/done`, `info/done`)
    /// that may be evicted ahead of actionable notices when the global cap is reached.
    public var isNonActionableForEviction: Bool {
        urgency == .done && !alertEligible
    }

    public static var legalPairs: [(ExternalNoticeKind, ExternalNoticeUrgency)] {
        ExternalWire.legalPairs
    }

    public static func behavior(
        for kind: ExternalNoticeKind,
        urgency: ExternalNoticeUrgency
    ) -> ExternalNoticeBehavior? {
        ExternalWire.behavior(for: kind, urgency: urgency)
    }
}

/// Frozen `ok: false` wire error codes returned by the external bus.
public enum ExternalWireErrorCode: String, CaseIterable, Codable, Hashable, Sendable, Error {
    case rateLimited = "rate_limited"
    case timeout = "timeout"
    case sourceLimit = "source_limit"
    case storeFull = "store_full"
    case eventHistoryFull = "event_history_full"
    case disabled = "disabled"
    case unknownField = "unknown_field"
    case invalidSchema = "invalid_schema"
    case invalidPair = "invalid_pair"
    case invalidUrl = "invalid_url"
    case invalidExpiry = "invalid_expiry"
    case oversize = "oversize"
    case malformedJSON = "malformed_json"
}

/// Validated, sanitized notice item decoded from a `bellhop.external.v1` snapshot frame.
public struct ExternalNotice: Equatable, Hashable, Sendable {
    public let id: String
    public let eventID: String
    public let kind: ExternalNoticeKind
    public let urgency: ExternalNoticeUrgency
    public let title: String
    public let detail: String
    public let worktree: String
    public let url: String
    public let expiresAtUnix: Int64
    public let reconcile: Bool

    public init(
        id: String,
        eventID: String,
        kind: ExternalNoticeKind,
        urgency: ExternalNoticeUrgency,
        title: String,
        detail: String = "",
        worktree: String = "",
        url: String = "",
        expiresAtUnix: Int64,
        reconcile: Bool = false
    ) {
        self.id = id
        self.eventID = eventID
        self.kind = kind
        self.urgency = urgency
        self.title = title
        self.detail = detail
        self.worktree = worktree
        self.url = url
        self.expiresAtUnix = expiresAtUnix
        self.reconcile = reconcile
    }

    public var parsedURL: URL? {
        url.isEmpty ? nil : GitHubURL.publicPullOrIssue(url)
    }

    public var behavior: ExternalNoticeBehavior? {
        ExternalWire.behavior(for: kind, urgency: urgency)
    }

    public var isNonActionableForEviction: Bool {
        behavior?.isNonActionableForEviction ?? false
    }
}

/// Decoded `bellhop.external.v1` request frame.
public enum ExternalWireFrame: Equatable, Hashable, Sendable {
    case ping(source: String)
    case snapshot(source: String, notices: [ExternalNotice])

    public var source: String {
        switch self {
        case .ping(let source), .snapshot(let source, _):
            return source
        }
    }
}

/// Bounded chunk accumulator for one EOF-delimited `bellhop.external.v1` request frame.
public struct ExternalWireFrameBuffer: Sendable {
    private var data: Data

    public init() {
        self.data = Data()
    }

    public var byteCount: Int { data.count }

    /// Appends `chunk`, throwing `.oversize` immediately without mutating the buffer if
    /// the total would exceed `ExternalWire.maxFrameBytes`.
    public mutating func append(_ chunk: Data) throws {
        guard chunk.count <= ExternalWire.maxFrameBytes - data.count else {
            throw ExternalWireErrorCode.oversize
        }
        data.append(chunk)
    }

    /// Decodes the accumulated bytes on EOF.
    public func finish(effectiveNowUnix: Int64) throws -> ExternalWireFrame {
        try ExternalWire.decodeFrame(data, effectiveNowUnix: effectiveNowUnix)
    }
}

/// Compact newline-terminated ACK reply for `bellhop.external.v1`.
public enum ExternalWireAck: Equatable, Hashable, Sendable {
    case pingOK
    case snapshotOK(accepted: Int)
    case rejected(ExternalWireErrorCode)

    /// Encodes a single compact UTF-8 JSON line terminated with `\n`.
    ///
    /// For `.snapshotOK(accepted:)`, `accepted` must be in `0...ExternalWire.maxNoticesPerSnapshot`.
    public func encodeLine() -> Data {
        let text: String
        switch self {
        case .pingOK:
            text = #"{"ok":true}"# + "\n"
        case .snapshotOK(let accepted):
            precondition(
                (0...ExternalWire.maxNoticesPerSnapshot).contains(accepted),
                "ExternalWireAck.snapshotOK accepted count must be in 0...\(ExternalWire.maxNoticesPerSnapshot)"
            )
            text = #"{"ok":true,"accepted":"# + String(accepted) + "}\n"
        case .rejected(let code):
            text = #"{"ok":false,"error":""# + code.rawValue + "\"}\n"
        }
        return Data(text.utf8)
    }

    /// Decodes a single `\n`-terminated ACK line with strict RFC 8259 and schema validation.
    public static func decodeLine(_ data: Data) throws -> ExternalWireAck {
        guard data.count <= ExternalWire.maxAckBytes else {
            throw ExternalWireErrorCode.oversize
        }
        guard !data.isEmpty, data.last == 0x0A else {
            throw ExternalWireErrorCode.malformedJSON
        }
        let body = data.dropLast()
        guard !body.contains(0x0A), !body.contains(0x0D) else {
            throw ExternalWireErrorCode.malformedJSON
        }

        let value = try StrictJSONParser.parse(body)
        guard case .object(let obj) = value else {
            throw ExternalWireErrorCode.invalidSchema
        }

        for key in obj.keys {
            if key != "ok" && key != "accepted" && key != "error" {
                throw ExternalWireErrorCode.unknownField
            }
        }

        guard case .bool(let ok) = obj["ok"] else {
            throw ExternalWireErrorCode.invalidSchema
        }

        if ok {
            if obj["error"] != nil {
                throw ExternalWireErrorCode.unknownField
            }
            guard let acceptedValue = obj["accepted"] else {
                return .pingOK
            }
            guard case .int64(let count) = acceptedValue,
                  (0...Int64(ExternalWire.maxNoticesPerSnapshot)).contains(count) else {
                throw ExternalWireErrorCode.invalidSchema
            }
            return .snapshotOK(accepted: Int(count))
        } else {
            if obj["accepted"] != nil {
                throw ExternalWireErrorCode.unknownField
            }
            guard case .string(let rawError) = obj["error"],
                  let code = ExternalWireErrorCode(rawValue: rawError) else {
                throw ExternalWireErrorCode.invalidSchema
            }
            return .rejected(code)
        }
    }
}

/// Constants, legal-pair metadata, strict frame decoder, and deterministic frame encoder
/// for the `bellhop.external.v1` contract.
public enum ExternalWire: Sendable {
    public static let schemaVersion = "bellhop.external.v1"
    public static let maxFrameBytes = 16_384
    public static let maxAckBytes = 256
    public static let maxNoticesPerSnapshot = 12
    public static let maxSources = 8
    public static let maxActiveNoticesGlobal = 24
    public static let maxDismissedPerSource = 256
    public static let maxAlertedPerSource = 512
    public static let maxTTLSeconds: Int64 = 86_400
    public static let maxTitleScalars = 64
    public static let maxDetailScalars = 120
    public static let maxWorktreeBytes = 1_024
    public static let maxSourceLength = 24
    public static let maxIDLength = 200
    public static let maxEventIDLength = 64

    /// The 15 legal `(kind, urgency)` pairs in canonical table order.
    public static let legalPairs: [(ExternalNoticeKind, ExternalNoticeUrgency)] = [
        (.readyToMerge, .attention),
        (.reviewPassed, .done),
        (.changesRequested, .attention),
        (.ciFailed, .error),
        (.conflict, .error),
        (.needsUpdate, .attention),
        (.merged, .done),
        (.mergedDifferentHead, .attention),
        (.closed, .done),
        (.staleHead, .done),
        (.incompleteSnapshot, .error),
        (.policyBlocked, .error),
        (.info, .done),
        (.info, .attention),
        (.info, .error),
    ]

    /// Returns the behavior metadata for `(kind, urgency)`, or `nil` for illegal pairs.
    public static func behavior(
        for kind: ExternalNoticeKind,
        urgency: ExternalNoticeUrgency
    ) -> ExternalNoticeBehavior? {
        switch (kind, urgency) {
        case (.readyToMerge, .attention):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · ready to merge"
            )
        case (.reviewPassed, .done):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: true,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · review passed"
            )
        case (.changesRequested, .attention):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · review feedback"
            )
        case (.ciFailed, .error):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · checks failed"
            )
        case (.conflict, .error):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · merge conflict"
            )
        case (.needsUpdate, .attention):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: false,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: nil
            )
        case (.merged, .done):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: true,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · merged"
            )
        case (.mergedDifferentHead, .attention):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: "Local PR signal · merge needs review"
            )
        case (.closed, .done):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: false,
                gentleChime: false,
                showsNoticeMark: false,
                ntfyMessage: nil
            )
        case (.staleHead, .done):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: false,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: nil
            )
        case (.incompleteSnapshot, .error):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: false,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: nil
            )
        case (.policyBlocked, .error):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: false,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: nil
            )
        case (.info, .done):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: false,
                gentleChime: false,
                showsNoticeMark: false,
                ntfyMessage: nil
            )
        case (.info, .attention):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: nil
            )
        case (.info, .error):
            return ExternalNoticeBehavior(
                kind: kind,
                urgency: urgency,
                alertEligible: true,
                gentleChime: false,
                showsNoticeMark: true,
                ntfyMessage: nil
            )
        default:
            return nil
        }
    }

    private static let allowedTopKeys: Set<JSONKey> = ["schema", "kind", "source", "notices"]
    private static let allowedNoticeKeys: Set<JSONKey> = [
        "id", "event_id", "kind", "urgency", "title",
        "detail", "worktree", "url", "expires_at_unix", "reconcile",
    ]

    /// Decodes and validates a single `bellhop.external.v1` frame with deterministic error precedence.
    public static func decodeFrame(_ data: Data, effectiveNowUnix: Int64) throws -> ExternalWireFrame {
        guard data.count <= maxFrameBytes else {
            throw ExternalWireErrorCode.oversize
        }

        let root = try StrictJSONParser.parse(data)
        guard case .object(let top) = root else {
            throw ExternalWireErrorCode.invalidSchema
        }

        for key in top.keys where !allowedTopKeys.contains(key) {
            throw ExternalWireErrorCode.unknownField
        }

        guard case .string(let schema) = top["schema"], schema == schemaVersion else {
            throw ExternalWireErrorCode.invalidSchema
        }
        guard case .string(let kind) = top["kind"], kind == "ping" || kind == "snapshot" else {
            throw ExternalWireErrorCode.invalidSchema
        }

        if kind == "ping" {
            if top["notices"] != nil {
                throw ExternalWireErrorCode.unknownField
            }
            guard case .string(let source) = top["source"], isValidSource(source) else {
                throw ExternalWireErrorCode.invalidSchema
            }
            return .ping(source: source)
        }

        guard case .string(let source) = top["source"], isValidSource(source) else {
            throw ExternalWireErrorCode.invalidSchema
        }
        guard case .array(let rawNotices) = top["notices"],
              rawNotices.count <= maxNoticesPerSnapshot else {
            throw ExternalWireErrorCode.invalidSchema
        }

        var seenIDs = Set<String>()
        seenIDs.reserveCapacity(rawNotices.count)
        var notices: [ExternalNotice] = []
        notices.reserveCapacity(rawNotices.count)

        for element in rawNotices {
            let notice = try decodeNotice(
                element,
                effectiveNowUnix: effectiveNowUnix,
                seenIDs: &seenIDs
            )
            notices.append(notice)
        }

        return .snapshot(source: source, notices: notices)
    }

    /// Encodes `frame` as deterministic compact UTF-8 JSON with sorted keys and unescaped slashes.
    public static func encodeFrame(_ frame: ExternalWireFrame) -> Data {
        var out = String()
        switch frame {
        case .ping(let source):
            out += #"{"kind":"ping","schema":""#
            out += schemaVersion
            out += #"","source":"#
            appendJSONString(source, to: &out)
            out += "}"
        case .snapshot(let source, let notices):
            out += #"{"kind":"snapshot","notices":["#
            for (index, notice) in notices.enumerated() {
                if index > 0 { out += "," }
                appendNoticeJSON(notice, to: &out)
            }
            out += #"],"schema":""#
            out += schemaVersion
            out += #"","source":"#
            appendJSONString(source, to: &out)
            out += "}"
        }
        return Data(out.utf8)
    }

    private static func decodeNotice(
        _ value: StrictJSONValue,
        effectiveNowUnix: Int64,
        seenIDs: inout Set<String>
    ) throws -> ExternalNotice {
        guard case .object(let obj) = value else {
            throw ExternalWireErrorCode.invalidSchema
        }

        for key in obj.keys where !allowedNoticeKeys.contains(key) {
            throw ExternalWireErrorCode.unknownField
        }

        guard case .string(let id) = obj["id"],
              case .string(let eventID) = obj["event_id"],
              case .string(let rawKind) = obj["kind"],
              case .string(let rawUrgency) = obj["urgency"],
              case .string(let rawTitle) = obj["title"],
              case .int64(let expiresAtUnix) = obj["expires_at_unix"] else {
            throw ExternalWireErrorCode.invalidSchema
        }

        let rawDetail: String
        if let detailValue = obj["detail"] {
            guard case .string(let s) = detailValue else {
                throw ExternalWireErrorCode.invalidSchema
            }
            rawDetail = s
        } else {
            rawDetail = ""
        }

        let worktree: String
        if let worktreeValue = obj["worktree"] {
            guard case .string(let s) = worktreeValue else {
                throw ExternalWireErrorCode.invalidSchema
            }
            worktree = s
        } else {
            worktree = ""
        }

        let url: String
        if let urlValue = obj["url"] {
            guard case .string(let s) = urlValue else {
                throw ExternalWireErrorCode.invalidSchema
            }
            url = s
        } else {
            url = ""
        }

        let reconcile: Bool
        if let reconcileValue = obj["reconcile"] {
            guard case .bool(let b) = reconcileValue else {
                throw ExternalWireErrorCode.invalidSchema
            }
            reconcile = b
        } else {
            reconcile = false
        }

        guard isValidID(id), !seenIDs.contains(id) else {
            throw ExternalWireErrorCode.invalidSchema
        }
        seenIDs.insert(id)

        guard isValidEventID(eventID) else {
            throw ExternalWireErrorCode.invalidSchema
        }

        guard let kind = ExternalNoticeKind(rawValue: rawKind),
              let urgency = ExternalNoticeUrgency(rawValue: rawUrgency),
              behavior(for: kind, urgency: urgency) != nil else {
            throw ExternalWireErrorCode.invalidPair
        }

        let cleanTitle = UnicodeSanitizer.filter(rawTitle)
        guard (1...maxTitleScalars).contains(cleanTitle.unicodeScalars.count) else {
            throw ExternalWireErrorCode.invalidSchema
        }

        let cleanDetail = UnicodeSanitizer.filter(rawDetail)
        guard cleanDetail.unicodeScalars.count <= maxDetailScalars else {
            throw ExternalWireErrorCode.invalidSchema
        }

        guard worktree.isEmpty || isValidWorktree(worktree) else {
            throw ExternalWireErrorCode.invalidSchema
        }

        guard url.isEmpty || GitHubURL.publicPullOrIssue(url) != nil else {
            throw ExternalWireErrorCode.invalidUrl
        }

        let (maxAllowed, overflow) = effectiveNowUnix.addingReportingOverflow(maxTTLSeconds)
        guard expiresAtUnix > 0, (overflow || expiresAtUnix <= maxAllowed) else {
            throw ExternalWireErrorCode.invalidExpiry
        }

        return ExternalNotice(
            id: id,
            eventID: eventID,
            kind: kind,
            urgency: urgency,
            title: cleanTitle,
            detail: cleanDetail,
            worktree: worktree,
            url: url,
            expiresAtUnix: expiresAtUnix,
            reconcile: reconcile
        )
    }

    private static func isValidSource(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard (1...maxSourceLength).contains(utf8.count) else { return false }
        return utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte)
                || (0x30...0x39).contains(byte)
                || byte == 0x5F
                || byte == 0x2D
        }
    }

    private static func isValidID(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard (1...maxIDLength).contains(utf8.count) else { return false }
        return utf8.allSatisfy { byte in
            ASCIIName.isAlphanumeric(byte)
                || byte == 0x2E
                || byte == 0x5F
                || byte == 0x3A
                || byte == 0x2F
                || byte == 0x23
                || byte == 0x2D
        }
    }

    private static func isValidEventID(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard (1...maxEventIDLength).contains(utf8.count) else { return false }
        return utf8.allSatisfy { byte in
            ASCIIName.isAlphanumeric(byte)
                || byte == 0x2E
                || byte == 0x5F
                || byte == 0x3A
                || byte == 0x2D
        }
    }

    private static func isValidWorktree(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard utf8.count <= maxWorktreeBytes, utf8.first == 0x2F else { return false }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v <= 0x001F || (0x007F...0x009F).contains(v) || v == 0x2028 || v == 0x2029 {
                return false
            }
        }
        return true
    }

    private static func appendNoticeJSON(_ notice: ExternalNotice, to out: inout String) {
        out += "{"
        var needComma = false
        if !notice.detail.isEmpty {
            out += #""detail":"#
            appendJSONString(notice.detail, to: &out)
            needComma = true
        }
        if needComma { out += "," }
        out += #""event_id":"#
        appendJSONString(notice.eventID, to: &out)
        out += #","expires_at_unix":"#
        out += String(notice.expiresAtUnix)
        out += #","id":"#
        appendJSONString(notice.id, to: &out)
        out += #","kind":"#
        appendJSONString(notice.kind.rawValue, to: &out)
        if notice.reconcile {
            out += #","reconcile":true"#
        }
        out += #","title":"#
        appendJSONString(notice.title, to: &out)
        out += #","urgency":"#
        appendJSONString(notice.urgency.rawValue, to: &out)
        if !notice.url.isEmpty {
            out += #","url":"#
            appendJSONString(notice.url, to: &out)
        }
        if !notice.worktree.isEmpty {
            out += #","worktree":"#
            appendJSONString(notice.worktree, to: &out)
        }
        out += "}"
    }

    private static func appendJSONString(_ text: String, to out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += #"\""#
            case 0x5C: out += #"\\"#
            case 0x08: out += #"\b"#
            case 0x0C: out += #"\f"#
            case 0x0A: out += #"\n"#
            case 0x0D: out += #"\r"#
            case 0x09: out += #"\t"#
            case 0x00...0x1F:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                out += hex.count == 1 ? "\\u000\(hex)" : "\\u00\(hex)"
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }
}

// MARK: - Strict RFC 8259 UTF-8 JSON Parser

/// Exact UTF-8 byte key for JSON object members so duplicate-key detection and member lookup
/// compare decoded Unicode code point sequences without Swift `String` canonical equivalence.
private struct JSONKey: Hashable, ExpressibleByStringLiteral, Sendable {
    let bytes: [UInt8]

    init(_ string: String) {
        self.bytes = Array(string.utf8)
    }

    init(stringLiteral value: String) {
        self.bytes = Array(value.utf8)
    }
}

private enum StrictJSONValue {
    case object([JSONKey: StrictJSONValue])
    case array([StrictJSONValue])
    case string(String)
    case int64(Int64)
    case otherNumber
    case bool(Bool)
    case null
}

private struct StrictJSONParser {
    private static let maxDepth = 16

    private let bytes: [UInt8]
    private var index: Int = 0
    private var depth: Int = 0

    static func parse<S: Sequence>(_ data: S) throws -> StrictJSONValue where S.Element == UInt8 {
        let bytes = Array(data)
        // Reject UTF-8 BOM explicitly before strict UTF-8 validation.
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            throw ExternalWireErrorCode.malformedJSON
        }
        guard isValidUTF8(bytes) else {
            throw ExternalWireErrorCode.malformedJSON
        }
        var parser = StrictJSONParser(bytes: bytes)
        parser.skipWhitespace()
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.index == bytes.count else {
            throw ExternalWireErrorCode.malformedJSON
        }
        return value
    }

    private static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        var i = 0
        let n = bytes.count
        while i < n {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
            } else if (0xC2...0xDF).contains(b0) {
                guard i + 1 < n, (0x80...0xBF).contains(bytes[i + 1]) else { return false }
                i += 2
            } else if b0 == 0xE0 {
                guard i + 2 < n,
                      (0xA0...0xBF).contains(bytes[i + 1]),
                      (0x80...0xBF).contains(bytes[i + 2]) else { return false }
                i += 3
            } else if (0xE1...0xEC).contains(b0) || (0xEE...0xEF).contains(b0) {
                guard i + 2 < n,
                      (0x80...0xBF).contains(bytes[i + 1]),
                      (0x80...0xBF).contains(bytes[i + 2]) else { return false }
                i += 3
            } else if b0 == 0xED {
                // Reject UTF-8 encoded UTF-16 surrogates (U+D800...U+DFFF).
                guard i + 2 < n,
                      (0x80...0x9F).contains(bytes[i + 1]),
                      (0x80...0xBF).contains(bytes[i + 2]) else { return false }
                i += 3
            } else if b0 == 0xF0 {
                guard i + 3 < n,
                      (0x90...0xBF).contains(bytes[i + 1]),
                      (0x80...0xBF).contains(bytes[i + 2]),
                      (0x80...0xBF).contains(bytes[i + 3]) else { return false }
                i += 4
            } else if (0xF1...0xF3).contains(b0) {
                guard i + 3 < n,
                      (0x80...0xBF).contains(bytes[i + 1]),
                      (0x80...0xBF).contains(bytes[i + 2]),
                      (0x80...0xBF).contains(bytes[i + 3]) else { return false }
                i += 4
            } else if b0 == 0xF4 {
                guard i + 3 < n,
                      (0x80...0x8F).contains(bytes[i + 1]),
                      (0x80...0xBF).contains(bytes[i + 2]),
                      (0x80...0xBF).contains(bytes[i + 3]) else { return false }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            default:
                return
            }
        }
    }

    private mutating func parseValue() throws -> StrictJSONValue {
        guard index < bytes.count else {
            throw ExternalWireErrorCode.malformedJSON
        }
        switch bytes[index] {
        case 0x7B: // {
            return try parseObject()
        case 0x5B: // [
            return try parseArray()
        case 0x22: // "
            return .string(try parseString())
        case 0x74: // t
            try consumeLiteral([0x74, 0x72, 0x75, 0x65])
            return .bool(true)
        case 0x66: // f
            try consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
            return .bool(false)
        case 0x6E: // n
            try consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
            return .null
        case 0x2D, 0x30...0x39:
            return try parseNumber()
        default:
            throw ExternalWireErrorCode.malformedJSON
        }
    }

    private mutating func parseObject() throws -> StrictJSONValue {
        depth += 1
        guard depth <= Self.maxDepth else {
            throw ExternalWireErrorCode.malformedJSON
        }
        defer { depth -= 1 }

        index += 1 // consume '{'
        skipWhitespace()

        var dict: [JSONKey: StrictJSONValue] = [:]
        if index < bytes.count, bytes[index] == 0x7D { // }
            index += 1
            return .object(dict)
        }

        while true {
            guard index < bytes.count, bytes[index] == 0x22 else {
                throw ExternalWireErrorCode.malformedJSON
            }
            let key = JSONKey(try parseString())
            if dict[key] != nil {
                throw ExternalWireErrorCode.malformedJSON
            }
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else { // :
                throw ExternalWireErrorCode.malformedJSON
            }
            index += 1
            skipWhitespace()
            dict[key] = try parseValue()
            skipWhitespace()
            guard index < bytes.count else {
                throw ExternalWireErrorCode.malformedJSON
            }
            if bytes[index] == 0x2C { // ,
                index += 1
                skipWhitespace()
            } else if bytes[index] == 0x7D { // }
                index += 1
                return .object(dict)
            } else {
                throw ExternalWireErrorCode.malformedJSON
            }
        }
    }

    private mutating func parseArray() throws -> StrictJSONValue {
        depth += 1
        guard depth <= Self.maxDepth else {
            throw ExternalWireErrorCode.malformedJSON
        }
        defer { depth -= 1 }

        index += 1 // consume '['
        skipWhitespace()

        var items: [StrictJSONValue] = []
        if index < bytes.count, bytes[index] == 0x5D { // ]
            index += 1
            return .array(items)
        }

        while true {
            items.append(try parseValue())
            skipWhitespace()
            guard index < bytes.count else {
                throw ExternalWireErrorCode.malformedJSON
            }
            if bytes[index] == 0x2C { // ,
                index += 1
                skipWhitespace()
            } else if bytes[index] == 0x5D { // ]
                index += 1
                return .array(items)
            } else {
                throw ExternalWireErrorCode.malformedJSON
            }
        }
    }

    private mutating func parseString() throws -> String {
        index += 1 // consume opening '"'
        var result = String()
        var chunkStart = index

        while index < bytes.count {
            let b = bytes[index]
            if b == 0x22 { // closing '"'
                if chunkStart < index {
                    result += String(decoding: bytes[chunkStart..<index], as: UTF8.self)
                }
                index += 1
                return result
            }
            if b < 0x20 {
                throw ExternalWireErrorCode.malformedJSON
            }
            if b == 0x5C { // '\'
                if chunkStart < index {
                    result += String(decoding: bytes[chunkStart..<index], as: UTF8.self)
                }
                index += 1
                guard index < bytes.count else {
                    throw ExternalWireErrorCode.malformedJSON
                }
                let esc = bytes[index]
                index += 1
                switch esc {
                case 0x22: result.append("\"")
                case 0x5C: result.append("\\")
                case 0x2F: result.append("/")
                case 0x62: result.unicodeScalars.append(Unicode.Scalar(0x08)!)
                case 0x66: result.unicodeScalars.append(Unicode.Scalar(0x0C)!)
                case 0x6E: result.append("\n")
                case 0x72: result.append("\r")
                case 0x74: result.append("\t")
                case 0x75:
                    let unit = try parseHex4()
                    if (0xD800...0xDBFF).contains(unit) {
                        guard index + 1 < bytes.count,
                              bytes[index] == 0x5C,
                              bytes[index + 1] == 0x75 else {
                            throw ExternalWireErrorCode.malformedJSON
                        }
                        index += 2
                        let low = try parseHex4()
                        guard (0xDC00...0xDFFF).contains(low) else {
                            throw ExternalWireErrorCode.malformedJSON
                        }
                        let scalarValue = 0x10000
                            + (UInt32(unit - 0xD800) << 10)
                            + UInt32(low - 0xDC00)
                        guard let scalar = Unicode.Scalar(scalarValue) else {
                            throw ExternalWireErrorCode.malformedJSON
                        }
                        result.unicodeScalars.append(scalar)
                    } else if (0xDC00...0xDFFF).contains(unit) {
                        throw ExternalWireErrorCode.malformedJSON
                    } else {
                        guard let scalar = Unicode.Scalar(unit) else {
                            throw ExternalWireErrorCode.malformedJSON
                        }
                        result.unicodeScalars.append(scalar)
                    }
                default:
                    throw ExternalWireErrorCode.malformedJSON
                }
                chunkStart = index
            } else {
                index += 1
            }
        }

        throw ExternalWireErrorCode.malformedJSON
    }

    private mutating func parseHex4() throws -> UInt16 {
        guard index + 4 <= bytes.count else {
            throw ExternalWireErrorCode.malformedJSON
        }
        var value: UInt16 = 0
        for offset in 0..<4 {
            let b = bytes[index + offset]
            let digit: UInt16
            switch b {
            case 0x30...0x39: digit = UInt16(b - 0x30)
            case 0x41...0x46: digit = UInt16(b - 0x41 + 10)
            case 0x61...0x66: digit = UInt16(b - 0x61 + 10)
            default:
                throw ExternalWireErrorCode.malformedJSON
            }
            value = (value << 4) | digit
        }
        index += 4
        return value
    }

    private mutating func parseNumber() throws -> StrictJSONValue {
        let start = index
        if bytes[index] == 0x2D { // '-'
            index += 1
            guard index < bytes.count else {
                throw ExternalWireErrorCode.malformedJSON
            }
        }

        if bytes[index] == 0x30 { // '0'
            index += 1
            if index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                throw ExternalWireErrorCode.malformedJSON
            }
        } else if (0x31...0x39).contains(bytes[index]) {
            index += 1
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
        } else {
            throw ExternalWireErrorCode.malformedJSON
        }

        var hasFraction = false
        if index < bytes.count, bytes[index] == 0x2E { // '.'
            hasFraction = true
            index += 1
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else {
                throw ExternalWireErrorCode.malformedJSON
            }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
        }

        var hasExponent = false
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 { // 'e' / 'E'
            hasExponent = true
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                index += 1
            }
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else {
                throw ExternalWireErrorCode.malformedJSON
            }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
        }

        if !hasFraction && !hasExponent {
            let token = String(decoding: bytes[start..<index], as: UTF8.self)
            if let intValue = Int64(token) {
                return .int64(intValue)
            }
        }
        return .otherNumber
    }

    private mutating func consumeLiteral(_ expected: [UInt8]) throws {
        guard index + expected.count <= bytes.count else {
            throw ExternalWireErrorCode.malformedJSON
        }
        for offset in 0..<expected.count {
            guard bytes[index + offset] == expected[offset] else {
                throw ExternalWireErrorCode.malformedJSON
            }
        }
        index += expected.count
    }
}

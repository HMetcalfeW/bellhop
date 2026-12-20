import BellhopSupport
import Foundation

/// The audit events, and only those.
enum RelayAuditEvent: String, CaseIterable {
    case paired, unpaired, paused, resumed
    case approvalOn = "approval_on"
    case approvalOff = "approval_off"
    case alertSent = "alert_sent"
    case alertDropped = "alert_dropped"
    case approvalRequested = "approval_requested"
    case approvalSkipped = "approval_skipped"
    case replyAccepted = "reply_accepted"
    case replyRejected = "reply_rejected"
    case decisionDelivered = "decision_delivered"
    case expired
    case localAnswer = "local_answer"
    case localOn = "local_on"
    case localOff = "local_off"
    case localOffered = "local_offered"
    case localDecision = "local_decision"
    case relayError = "relay_error"
    case flood
}

/// One audit line. Every free-form field is narrowed when the line is written, so a caller
/// that passes a command, a path or a topic by mistake cannot get it into the file.
struct RelayAuditEntry {
    var event: RelayAuditEvent
    var agent: String?
    var sid: String?
    var rid: String?
    var tool: String?
    var cat: String?
    var digest: String?
    var decision: String?
    var reason: String?
    var ms: Int?

    init(_ event: RelayAuditEvent, agent: String? = nil, sid: String? = nil, rid: String? = nil,
         tool: String? = nil, cat: String? = nil, digest: String? = nil,
         decision: String? = nil, reason: String? = nil, ms: Int? = nil) {
        self.event = event; self.agent = agent; self.sid = sid; self.rid = rid; self.tool = tool
        self.cat = cat; self.digest = digest; self.decision = decision; self.reason = reason
        self.ms = ms
    }
}

/// Append-only audit log: `relay-audit.jsonl`, mode 0600, rotated at 1 MB.
/// It records what happened and to which request, never what the request said.
final class RelayAudit: @unchecked Sendable {
    static let fileName = "relay-audit.jsonl"
    static let rotatedName = "relay-audit.1.jsonl"
    static let maxBytes = 1_048_576

    let directory: URL
    private let clock: RelayClock
    private let lock = NSLock()

    var url: URL { directory.appendingPathComponent(Self.fileName) }
    private var rotatedURL: URL { directory.appendingPathComponent(Self.rotatedName) }

    init(clock: RelayClock, directory: URL = Paths.support) {
        self.clock = clock
        self.directory = directory
    }

    /// Appends one line. A failing disk never breaks the relay; the result says whether it landed.
    @discardableResult
    func log(_ entry: RelayAuditEntry) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var line = try? Self.encode(entry, at: clock.now) else { return false }
        line.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            rotateIfNeeded(adding: line.count)
            return append(line)
        } catch {
            return false
        }
    }

    private func rotateIfNeeded(adding bytes: Int) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 0, size + bytes > Self.maxBytes else { return }
        // rename(2) replaces any older rotated file in one step.
        rename(url.path, rotatedURL.path)
    }

    private func append(_ line: Data) -> Bool {
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        fchmod(fd, 0o600)
        let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return written == line.count
    }

    // MARK: encoding

    static func encode(_ entry: RelayAuditEntry, at date: Date) throws -> Data {
        var object: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: date),
            "event": entry.event.rawValue,
        ]
        if let agent = entry.agent { object["agent"] = AgentID(rawValue: agent).descriptor != nil ? agent : "other" }
        if let sid = clean(entry.sid, allowed: ASCIIName.isURLSafe, limit: 8, prefix: true) { object["sid"] = sid }
        if let rid = clean(entry.rid, allowed: ASCIIName.isURLSafe, limit: 32) { object["rid"] = rid }
        if let tool = entry.tool { object["tool"] = toolLabel(tool) }
        if let cat = entry.cat, ["edit", "read", "net"].contains(cat) { object["cat"] = cat }
        if let digest = clean(entry.digest, allowed: isHex, limit: 8, prefix: true) { object["digest"] = digest }
        if let decision = entry.decision, ["allow", "deny", "none"].contains(decision) { object["decision"] = decision }
        if let reason = clean(entry.reason, allowed: isReasonChar, limit: 32) { object["reason"] = reason }
        if let ms = entry.ms { object["ms"] = max(0, ms) }
        return try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }
    private static let knownTools: Set<String> = [
        "Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch", "Read", "Glob", "Grep",
        "WebFetch", "WebSearch",
    ]

    /// Only a tool the policy knows by name is written as itself. An MCP tool is just `mcp`
    /// (its server and tool names are the user's business), and anything else is `other`.
    private static func toolLabel(_ tool: String) -> String {
        if knownTools.contains(tool) { return tool }
        return tool.hasPrefix("mcp__") ? "mcp" : "other"
    }
    private static func isReasonChar(_ byte: UInt8) -> Bool {
        (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x5F
    }

    /// An empty or missing value is omitted. With `prefix` a longer value is first cut to `limit`
    /// (a session id keeps its first 8 characters). The kept value is written as itself only if it
    /// is within `limit` and made of `allowed`; anything else is written as `invalid`, because it
    /// is not an id.
    private static func clean(_ value: String?, allowed: (UInt8) -> Bool, limit: Int, prefix: Bool = false) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let kept = prefix ? String(value.prefix(limit)) : value
        guard kept.count <= limit,
              kept.utf8.allSatisfy(allowed) else { return "invalid" }
        return kept
    }
}

import Darwin
import Foundation

/// Pure argument parser, validator, frame builder, and socket exchange helper for
/// `bellhop-hook notify`.
public enum ExternalNotifyCLI: Sendable {
    public static let reservedSource = "doorman"
    public static let defaultTimeoutSeconds = 2
    public static let minTimeoutSeconds = 1
    public static let maxTimeoutSeconds = 30
    public static let defaultTTLSeconds: Int64 = 3600
    public static let minTTLSeconds: Int64 = 60
    public static let maxTTLSeconds: Int64 = ExternalWire.maxTTLSeconds
    public static let timeoutExitCode: Int32 = 124

    public static let usageText = """
        usage: bellhop-hook notify --source NAME (--clear | --id ID --kind KIND [--urgency LEVEL] --title TEXT [--detail TEXT] [--event-id ID] [--ttl SECONDS] [--worktree PATH] [--url URL] [--reconcile]) [--timeout 2]

        Publishes one bellhop.external.v1 snapshot to Bellhop's external.sock.
        Each --source owns a level-triggered snapshot: one notify call publishes 1 notice
        for that --source, replacing any previous notices from the same --source.
        Pass --clear to send an empty snapshot (notices: []) and clear that --source.

        Options:
          --source NAME      producer name ([a-z0-9_-]{1,24}; "doorman" is reserved)
          --clear            clear all notices for --source (sends notices: [])
          --id ID            notice identifier ([A-Za-z0-9._:/#-]{1,200})
          --kind KIND        ready_to_merge | review_passed | changes_requested | ci_failed |
                             conflict | needs_update | merged | merged_different_head |
                             closed | stale_head | incomplete_snapshot | policy_blocked | info
          --urgency LEVEL    done | attention | error (defaults to the legal urgency for --kind)
          --title TEXT       notice title (1..64 sanitized Unicode scalars)
          --detail TEXT      optional detail (0..120 sanitized Unicode scalars)
          --event-id ID      optional event id ([A-Za-z0-9._:-]{1,64}; default cli:<uuid>)
          --ttl SECONDS      lifetime in seconds (60..86400; default 3600)
          --worktree PATH    optional absolute local path (<= 1024 UTF-8 bytes)
          --url URL          optional https://github.com/<owner>/<repo>/(pull|issues)/<n>
          --reconcile        mark notice as reconcile (suppresses alerts and chimes)
          --timeout SECONDS  socket exchange timeout in seconds (1..30; default 2)
          -h, --help         show this help and exit 0

        Exit codes: 0 accepted, 1 invalid arguments / socket error / rejected, 124 timeout.
        """

    public struct Command: Equatable, Sendable {
        public let frame: ExternalWireFrame
        public let encodedFrame: Data
        public let timeoutSeconds: Int

        public init(frame: ExternalWireFrame, encodedFrame: Data, timeoutSeconds: Int) {
            self.frame = frame
            self.encodedFrame = encodedFrame
            self.timeoutSeconds = timeoutSeconds
        }
    }

    public enum ParseOutcome: Equatable, Sendable {
        case help
        case send(Command)
    }

    public struct ValidationError: Error, Equatable, Sendable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }
    }

    public enum ExchangeFailure: Error, Equatable, Sendable {
        case writeFailed(errno: Int32)
        case shutdownFailed(errno: Int32)
        case readFailed(errno: Int32)
        case ackOversize
        case ackMalformed(ExternalWireErrorCode)
        case rejected(ExternalWireErrorCode)

        public var message: String {
            switch self {
            case .writeFailed(let code):
                return "failed to write frame to external.sock (\(posixMessage(code)))"
            case .shutdownFailed(let code):
                return "failed to half-close external.sock (\(posixMessage(code)))"
            case .readFailed(let code):
                return "failed to read reply from external.sock (\(posixMessage(code)))"
            case .ackOversize:
                return "reply from external.sock exceeded \(ExternalWire.maxAckBytes) bytes"
            case .ackMalformed(let code):
                return "malformed reply from external.sock (\(code.rawValue))"
            case .rejected(let code):
                return "rejected by Bellhop (\(code.rawValue))"
            }
        }
    }

    /// Canonical default urgency for each `ExternalNoticeKind` when `--urgency` is omitted.
    public static func defaultUrgency(for kind: ExternalNoticeKind) -> ExternalNoticeUrgency {
        switch kind {
        case .readyToMerge: return .attention
        case .reviewPassed: return .done
        case .changesRequested: return .attention
        case .ciFailed: return .error
        case .conflict: return .error
        case .needsUpdate: return .attention
        case .merged: return .done
        case .mergedDifferentHead: return .attention
        case .closed: return .done
        case .staleHead: return .done
        case .incompleteSnapshot: return .error
        case .policyBlocked: return .error
        case .info: return .done
        }
    }

    /// Parses and validates `bellhop-hook notify` arguments, returning either `.help` or a
    /// wire-verified `bellhop.external.v1` snapshot command ready for transmission.
    public static func parse<S: Sequence>(
        _ arguments: S,
        nowUnix: Int64,
        makeUUID: () -> UUID = UUID.init,
        maxFrameBytes: Int = ExternalWire.maxFrameBytes
    ) -> Result<ParseOutcome, ValidationError> where S.Element == String {
        let args = Array(arguments)
        if args.count == 1, args[0] == "--help" || args[0] == "-h" {
            return .success(.help)
        }

        let raw: RawFlags
        switch parseRawFlags(args) {
        case .success(let parsed):
            raw = parsed
        case .failure(let error):
            return .failure(error)
        }

        guard let source = raw.source else {
            return .failure(ValidationError("missing required --source"))
        }
        if source == reservedSource {
            return .failure(ValidationError("source '\(reservedSource)' is reserved"))
        }
        guard isValidSource(source) else {
            return .failure(ValidationError("invalid --source (expected 1..\(ExternalWire.maxSourceLength) chars in [a-z0-9_-])"))
        }

        let timeoutSeconds: Int
        if let rawTimeout = raw.timeout {
            guard let parsedTimeout = parseStrictInt(rawTimeout),
                  (minTimeoutSeconds...maxTimeoutSeconds).contains(parsedTimeout) else {
                return .failure(ValidationError("--timeout must be an integer in \(minTimeoutSeconds)...\(maxTimeoutSeconds)"))
            }
            timeoutSeconds = parsedTimeout
        } else {
            timeoutSeconds = defaultTimeoutSeconds
        }

        let frame: ExternalWireFrame
        if raw.clear {
            if let conflict = raw.firstNoticeFlagName {
                return .failure(ValidationError("--clear cannot be combined with \(conflict)"))
            }
            frame = .snapshot(source: source, notices: [])
        } else {
            switch buildNotice(from: raw, nowUnix: nowUnix, makeUUID: makeUUID) {
            case .success(let notice):
                frame = .snapshot(source: source, notices: [notice])
            case .failure(let error):
                return .failure(error)
            }
        }

        let encoded = ExternalWire.encodeFrame(frame)
        let effectiveCap = min(maxFrameBytes, ExternalWire.maxFrameBytes)
        guard effectiveCap >= 0, encoded.count <= effectiveCap else {
            return .failure(ValidationError("encoded frame exceeds \(max(0, effectiveCap)) bytes"))
        }

        do {
            let roundTripped = try ExternalWire.decodeFrame(encoded, effectiveNowUnix: nowUnix)
            guard roundTripped == frame else {
                return .failure(ValidationError("encoded frame did not round-trip cleanly"))
            }
        } catch let code as ExternalWireErrorCode {
            return .failure(ValidationError("encoded frame failed wire validation (\(code.rawValue))"))
        } catch {
            return .failure(ValidationError("encoded frame failed wire validation"))
        }

        return .success(.send(Command(frame: frame, encodedFrame: encoded, timeoutSeconds: timeoutSeconds)))
    }

    /// Writes `frame` completely to a connected blocking descriptor, half-closes the write side
    /// with `shutdown(fd, SHUT_WR)`, reads up to `ExternalWire.maxAckBytes + 1` bytes until EOF,
    /// and validates the newline-terminated ACK strictly via `ExternalWireAck.decodeLine`.
    public static func exchange(
        fd: Int32,
        frame: Data,
        writeCall: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) },
        shutdownCall: (Int32, Int32) -> Int32 = { Darwin.shutdown($0, $1) },
        readCall: (Int32, UnsafeMutableRawPointer, Int) -> Int = { Darwin.read($0, $1, $2) }
    ) -> Result<ExternalWireAck, ExchangeFailure> {
        var offset = 0
        while offset < frame.count {
            let (written, code): (Int, Int32) = frame.withUnsafeBytes { raw in
                let n = writeCall(fd, raw.baseAddress!.advanced(by: offset), frame.count - offset)
                return (n, n < 0 ? errno : 0)
            }
            if written < 0 && code == EINTR { continue }
            if written <= 0 {
                let errCode = code == 0 ? EPIPE : code
                // If the peer closed early after writing a rejection ACK, surface that code.
                if (errCode == EPIPE || errCode == ECONNRESET),
                   case .failure(.rejected(let rejected)) = readAndDecodeAck(fd: fd, readCall: readCall) {
                    return .failure(.rejected(rejected))
                }
                return .failure(.writeFailed(errno: errCode))
            }
            offset += written
        }

        while shutdownCall(fd, SHUT_WR) != 0 {
            let code = errno
            if code == EINTR { continue }
            // If the peer closed after replying with an early rejection ACK, surface that code.
            if code == ENOTCONN,
               case .failure(.rejected(let rejected)) = readAndDecodeAck(fd: fd, readCall: readCall) {
                return .failure(.rejected(rejected))
            }
            return .failure(.shutdownFailed(errno: code))
        }

        return readAndDecodeAck(fd: fd, readCall: readCall)
    }

    // MARK: - Flag Parsing

    private struct RawFlags {
        var source: String?
        var clear = false
        var id: String?
        var kind: String?
        var urgency: String?
        var title: String?
        var detail: String?
        var eventID: String?
        var ttl: String?
        var worktree: String?
        var url: String?
        var reconcile = false
        var timeout: String?

        var firstNoticeFlagName: String? {
            if id != nil { return "--id" }
            if kind != nil { return "--kind" }
            if urgency != nil { return "--urgency" }
            if title != nil { return "--title" }
            if detail != nil { return "--detail" }
            if eventID != nil { return "--event-id" }
            if ttl != nil { return "--ttl" }
            if worktree != nil { return "--worktree" }
            if url != nil { return "--url" }
            if reconcile { return "--reconcile" }
            return nil
        }
    }

    private static let booleanFlags: Set<String> = ["--clear", "--reconcile", "--help", "-h"]
    private static let valueFlags: Set<String> = [
        "--source", "--id", "--kind", "--urgency", "--title",
        "--detail", "--event-id", "--ttl", "--worktree", "--url", "--timeout",
    ]

    private static func parseRawFlags(_ args: [String]) -> Result<RawFlags, ValidationError> {
        var flags = RawFlags()
        var index = 0

        while index < args.count {
            let token = args[index]
            index += 1

            guard token.hasPrefix("-") else {
                return .failure(ValidationError("unexpected argument '\(sanitizedToken(token))'"))
            }

            let name: String
            let inlineValue: String?
            if let eq = token.firstIndex(of: "=") {
                name = String(token[..<eq])
                inlineValue = String(token[token.index(after: eq)...])
            } else {
                name = token
                inlineValue = nil
            }

            if booleanFlags.contains(name) {
                if inlineValue != nil {
                    return .failure(ValidationError("flag \(name) does not take a value"))
                }
                switch name {
                case "--clear":
                    guard !flags.clear else { return .failure(ValidationError("duplicate flag --clear")) }
                    flags.clear = true
                case "--reconcile":
                    guard !flags.reconcile else { return .failure(ValidationError("duplicate flag --reconcile")) }
                    flags.reconcile = true
                default:
                    return .failure(ValidationError("\(name) cannot be combined with other arguments"))
                }
                continue
            }

            guard valueFlags.contains(name) else {
                return .failure(ValidationError("unknown flag '\(sanitizedToken(name))'"))
            }

            let value: String
            if let inlineValue {
                value = inlineValue
            } else if index < args.count {
                value = args[index]
                index += 1
            } else {
                return .failure(ValidationError("missing value for \(name)"))
            }

            if let duplicate = assignValueFlag(name, value: value, into: &flags) {
                return .failure(duplicate)
            }
        }

        return .success(flags)
    }

    private static func assignValueFlag(
        _ name: String,
        value: String,
        into flags: inout RawFlags
    ) -> ValidationError? {
        func setOnce(_ slot: inout String?) -> ValidationError? {
            guard slot == nil else { return ValidationError("duplicate flag \(name)") }
            slot = value
            return nil
        }

        switch name {
        case "--source": return setOnce(&flags.source)
        case "--id": return setOnce(&flags.id)
        case "--kind": return setOnce(&flags.kind)
        case "--urgency": return setOnce(&flags.urgency)
        case "--title": return setOnce(&flags.title)
        case "--detail": return setOnce(&flags.detail)
        case "--event-id": return setOnce(&flags.eventID)
        case "--ttl": return setOnce(&flags.ttl)
        case "--worktree": return setOnce(&flags.worktree)
        case "--url": return setOnce(&flags.url)
        case "--timeout": return setOnce(&flags.timeout)
        default: return ValidationError("unknown flag '\(sanitizedToken(name))'")
        }
    }

    // MARK: - Notice Construction & Field Validation

    private static func buildNotice(
        from raw: RawFlags,
        nowUnix: Int64,
        makeUUID: () -> UUID
    ) -> Result<ExternalNotice, ValidationError> {
        guard let id = raw.id else {
            return .failure(ValidationError("missing required --id (or pass --clear)"))
        }
        guard let rawKind = raw.kind else {
            return .failure(ValidationError("missing required --kind (or pass --clear)"))
        }
        guard let rawTitle = raw.title else {
            return .failure(ValidationError("missing required --title (or pass --clear)"))
        }

        guard isValidID(id) else {
            return .failure(ValidationError("invalid --id (expected 1..\(ExternalWire.maxIDLength) chars in [A-Za-z0-9._:/#-])"))
        }

        let eventID: String
        if let rawEventID = raw.eventID {
            guard isValidEventID(rawEventID) else {
                return .failure(ValidationError("invalid --event-id (expected 1..\(ExternalWire.maxEventIDLength) chars in [A-Za-z0-9._:-])"))
            }
            eventID = rawEventID
        } else {
            eventID = "cli:" + makeUUID().uuidString.lowercased()
        }

        guard let kind = ExternalNoticeKind(rawValue: rawKind) else {
            return .failure(ValidationError("invalid --kind '\(sanitizedToken(rawKind))'"))
        }

        let urgency: ExternalNoticeUrgency
        if let rawUrgency = raw.urgency {
            guard let parsedUrgency = ExternalNoticeUrgency(rawValue: rawUrgency) else {
                return .failure(ValidationError("invalid --urgency '\(sanitizedToken(rawUrgency))' (expected done, attention, or error)"))
            }
            guard ExternalWire.behavior(for: kind, urgency: parsedUrgency) != nil else {
                return .failure(ValidationError("illegal (kind, urgency) pair (\(kind.rawValue), \(parsedUrgency.rawValue))"))
            }
            urgency = parsedUrgency
        } else {
            urgency = defaultUrgency(for: kind)
        }

        let cleanTitle = UnicodeSanitizer.filter(rawTitle)
        guard (1...ExternalWire.maxTitleScalars).contains(cleanTitle.unicodeScalars.count) else {
            return .failure(ValidationError("invalid --title (must be 1..\(ExternalWire.maxTitleScalars) sanitized Unicode scalars)"))
        }

        let cleanDetail: String
        if let rawDetail = raw.detail {
            cleanDetail = UnicodeSanitizer.filter(rawDetail)
            guard cleanDetail.unicodeScalars.count <= ExternalWire.maxDetailScalars else {
                return .failure(ValidationError("invalid --detail (must be at most \(ExternalWire.maxDetailScalars) sanitized Unicode scalars)"))
            }
        } else {
            cleanDetail = ""
        }

        let ttlSeconds: Int64
        if let rawTTL = raw.ttl {
            guard let parsedTTL = parseStrictInt64(rawTTL),
                  (minTTLSeconds...maxTTLSeconds).contains(parsedTTL) else {
                return .failure(ValidationError("--ttl must be an integer in \(minTTLSeconds)...\(maxTTLSeconds)"))
            }
            ttlSeconds = parsedTTL
        } else {
            ttlSeconds = defaultTTLSeconds
        }

        guard nowUnix > 0 else {
            return .failure(ValidationError("invalid current timestamp"))
        }
        let (expiresAtUnix, overflow) = nowUnix.addingReportingOverflow(ttlSeconds)
        guard !overflow, expiresAtUnix > 0 else {
            return .failure(ValidationError("computed expiry timestamp overflowed"))
        }

        let worktree: String
        if let rawWorktree = raw.worktree {
            guard isValidWorktree(rawWorktree) else {
                return .failure(ValidationError("invalid --worktree (must be an absolute path <= \(ExternalWire.maxWorktreeBytes) UTF-8 bytes without control characters)"))
            }
            worktree = rawWorktree
        } else {
            worktree = ""
        }

        let url: String
        if let rawURL = raw.url {
            guard GitHubURL.publicPullOrIssue(rawURL) != nil else {
                return .failure(ValidationError("invalid --url (must be https://github.com/<owner>/<repo>/(pull|issues)/<number>)"))
            }
            url = rawURL
        } else {
            url = ""
        }

        return .success(ExternalNotice(
            id: id,
            eventID: eventID,
            kind: kind,
            urgency: urgency,
            title: cleanTitle,
            detail: cleanDetail,
            worktree: worktree,
            url: url,
            expiresAtUnix: expiresAtUnix,
            reconcile: raw.reconcile
        ))
    }

    // MARK: - Socket ACK Read

    private static func readAndDecodeAck(
        fd: Int32,
        readCall: (Int32, UnsafeMutableRawPointer, Int) -> Int
    ) -> Result<ExternalWireAck, ExchangeFailure> {
        let ackLimit = ExternalWire.maxAckBytes
        var reply = Data()
        reply.reserveCapacity(ackLimit + 1)
        var scratch = [UInt8](repeating: 0, count: ackLimit + 1)

        while true {
            let remaining = (ackLimit + 1) - reply.count
            let (n, code): (Int, Int32) = scratch.withUnsafeMutableBytes { raw in
                let count = readCall(fd, raw.baseAddress!, remaining)
                return (count, count < 0 ? errno : 0)
            }
            if n > 0 {
                reply.append(contentsOf: scratch[0..<n])
                if reply.count > ackLimit {
                    return .failure(.ackOversize)
                }
                continue
            }
            if n == 0 {
                break
            }
            if code == EINTR {
                continue
            }
            return .failure(.readFailed(errno: code))
        }

        do {
            let ack = try ExternalWireAck.decodeLine(reply)
            switch ack {
            case .snapshotOK:
                return .success(ack)
            case .pingOK:
                return .failure(.ackMalformed(.invalidSchema))
            case .rejected(let code):
                return .failure(.rejected(code))
            }
        } catch let code as ExternalWireErrorCode {
            if code == .oversize {
                return .failure(.ackOversize)
            }
            return .failure(.ackMalformed(code))
        } catch {
            return .failure(.ackMalformed(.malformedJSON))
        }
    }

    // MARK: - Grammar Helpers

    private static func isValidSource(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard (1...ExternalWire.maxSourceLength).contains(utf8.count) else { return false }
        return utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte)
                || (0x30...0x39).contains(byte)
                || byte == 0x5F
                || byte == 0x2D
        }
    }

    private static func isValidID(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard (1...ExternalWire.maxIDLength).contains(utf8.count) else { return false }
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
        guard (1...ExternalWire.maxEventIDLength).contains(utf8.count) else { return false }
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
        guard (1...ExternalWire.maxWorktreeBytes).contains(utf8.count), utf8.first == 0x2F else {
            return false
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v <= 0x001F || (0x007F...0x009F).contains(v) || v == 0x2028 || v == 0x2029 {
                return false
            }
        }
        return true
    }

    private static func parseStrictInt(_ raw: String) -> Int? {
        let utf8 = raw.utf8
        guard !utf8.isEmpty, utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return Int(raw)
    }

    private static func parseStrictInt64(_ raw: String) -> Int64? {
        let utf8 = raw.utf8
        guard !utf8.isEmpty, utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return Int64(raw)
    }

    private static func sanitizedToken(_ text: String) -> String {
        UnicodeSanitizer.truncate(text, maxScalars: 32)
    }

    private static func posixMessage(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let rc = buffer.withUnsafeMutableBufferPointer { ptr in
            strerror_r(code, ptr.baseAddress, ptr.count)
        }
        buffer[buffer.count - 1] = 0
        guard rc == 0 || buffer[0] != 0 else {
            return "errno \(code)"
        }
        let clean = UnicodeSanitizer.filter(String(cString: buffer))
        return clean.isEmpty ? "errno \(code)" : clean
    }
}

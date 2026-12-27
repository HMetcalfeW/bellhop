import BellhopSupport
import Darwin
import Foundation

/// `bellhop-hook await` and `bellhop-hook codex-await`: the second, separate PermissionRequest hook
/// that asks the Bellhop app whether the island or the phone has answered. It never decides anything
/// itself: the only way it prints a verdict is an exact `{"d":"allow"}` or `{"d":"deny"}` line from a
/// peer that is this user's own Bellhop executable. Every other path (no app, wrong peer, bad reply,
/// timeout, any error) prints nothing and exits 0, so the agent shows its normal prompt.
enum Await {
    static let allowOutput =
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
    static let denyOutput =
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied in Bellhop"}}}"#

    /// `tool_input` goes whole up to this many bytes of JSON; past it `"oversize":true` replaces it.
    static let inputLimit = 64 * 1024
    /// The longest `session_id`, `cwd` and the like that is sent; a longer one is never eligible.
    static let fieldLimit = 4096

    static let eventFields = ["session_id", "cwd", "permission_mode", "tool_name", "agent_id"]

    /// What the request carries. Codex's also names its transcript, which is how the app tells one Codex
    /// worker's request from another's: a worker sends the parent's `session_id` and no `agent_id`.
    /// Claude names a subagent itself, so its request carries no path.
    static func eventFields(for agent: AgentID) -> [String] {
        agent == .codex ? eventFields + ["transcript_path"] : eventFields
    }

    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    static func run(agent: AgentID) -> Never {
        // An agent with no approval timing is never waited on: the agent shows its own prompt.
        guard let timing = DecisionWire.timing(for: agent) else { exit(0) }
        let env = ProcessInfo.processInfo.environment
        let paths = AwaitPaths.resolve(
            isDebug: isDebugBuild,
            env: env,
            defaultHome: FileManager.default.homeDirectoryForCurrentUser,
            timing: timing
        )
        signal(SIGALRM) { _ in _exit(0) }
        signal(SIGPIPE, SIG_IGN)
        alarm(paths.alarmSeconds)

        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let parsed = try? JSONSerialization.jsonObject(with: input),
              let payload = parsed as? [String: Any],
              payload["hook_event_name"] as? String == "PermissionRequest"
        else { exit(0) }
        let partial = mayLoseAMark(input) || losesARepeatedName(input, parsed: parsed)

        guard let fd = connect(to: paths.decisionSocketPath) else { exit(0) }
        guard let peer = verifiedPeer(fd, expected: paths.expectedAppPath, socketPath: paths.decisionSocketPath)
        else { fail(.initialPeer, environment: env) }

        let (pid, tty) = agentProcess(environment: env)
        guard let line = request(agent: agent, pid: pid, tty: tty, payload: payload, partial: partial),
              writeAll(fd, line)
        else { fail(.requestWrite, environment: env) }
        guard let reply = readReply(fd) else { fail(.replyRead, environment: env) }
        // The owner may have changed while we waited (an exec, a swapped listener): check again.
        if let failure = peerFailure(peer, expected: paths.expectedAppPath, socketPath: paths.decisionSocketPath) {
            fail(failure, environment: env)
        }
        guard let output = output(forReply: reply) else { fail(.replyBody, environment: env) }
        print(output)
        fflush(stdout)
        exit(0)
    }

    private enum Failure {
        case initialPeer, requestWrite, replyRead, peerIdentity, missingHolder, extraHolder, replyBody

        #if DEBUG
        var code: StaticString {
            switch self {
            case .initialPeer: "await-initial-peer\n"
            case .requestWrite: "await-request-write\n"
            case .replyRead: "await-reply-read\n"
            case .peerIdentity: "await-reply-peer-identity\n"
            case .missingHolder: "await-reply-missing-holder\n"
            case .extraHolder: "await-reply-extra-holder\n"
            case .replyBody: "await-reply-body\n"
            }
        }
        #endif
    }

    private static func fail(_ failure: Failure, environment: [String: String]) -> Never {
        #if DEBUG
        if environment["BELLHOP_AWAIT_TEST_TRACE"] == "1",
           let home = environment["BELLHOP_HOME"], !home.isEmpty,
           let app = environment["BELLHOP_APP_PATH"], !app.isEmpty {
            trace(failure.code)
        }
        #endif
        exit(0)
    }

    #if DEBUG
    private static func trace(_ code: StaticString) {
        // The harness supplies a nonblocking pipe so a full pipe cannot delay exit.
        let fd = STDERR_FILENO
        let flags = fcntl(fd, F_GETFL)
        var info = stat()
        guard flags >= 0, flags & O_NONBLOCK != 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO
        else { return }
        code.withUTF8Buffer { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
    }
    #endif

    // MARK: Pure parts

    /// Whether parsing `json` may drop a U+FEFF. `JSONSerialization` drops one that begins a string,
    /// so a name can take another's place and a value can read as one it is not. A quote inside a
    /// string, followed by a mark, matches too, which only refuses more. The parser also reads UTF-16
    /// and UTF-32, which this cannot search, and both always hold a zero byte.
    static func mayLoseAMark(_ json: Data) -> Bool {
        let afterQuotes = json.split(separator: UInt8(ascii: "\""), omittingEmptySubsequences: false).dropFirst()
        return json.contains(0) || afterQuotes.contains { text in
            text.starts(with: [0xEF, 0xBB, 0xBF])
                || String(decoding: text.prefix(6), as: UTF8.self).lowercased() == #"\ufeff"#
        }
    }

    /// Whether parsing `json` into `parsed` dropped a repeated name. `JSONSerialization` keeps the
    /// first of two and most parsers keep the last, so what is left may not be what runs. Outside
    /// strings, JSON has one colon for each name.
    static func losesARepeatedName(_ json: Data, parsed: Any) -> Bool {
        var colons = 0
        var inString = false
        var escaped = false
        for byte in json {
            if escaped {
                escaped = false
            } else if byte == UInt8(ascii: "\"") {
                inString.toggle()
            } else if inString {
                escaped = byte == UInt8(ascii: "\\")
            } else if byte == UInt8(ascii: ":") {
                colons += 1
            }
        }
        return colons != nameCount(parsed)
    }

    /// Counted on the parser's own objects: a Swift dictionary holds canonically equivalent names,
    /// such as "K" and U+212A, as one.
    private static func nameCount(_ value: Any) -> Int {
        if let object = value as? NSDictionary { return object.allValues.reduce(object.count) { $0 + nameCount($1) } }
        if let array = value as? NSArray { return array.reduce(0) { $0 + nameCount($1) } }
        return 0
    }

    /// One request line, newline-terminated, or nil when it cannot be built. A `partial` payload
    /// lost something in parsing, so it is sent as an oversize one is.
    static func request(agent: AgentID, pid: Int, tty: String, payload: [String: Any], partial: Bool) -> Data? {
        var event: [String: Any] = [:]
        var oversize = partial
        for key in eventFields(for: agent) {
            guard let text = payload[key] as? String else { continue }
            if text.count > fieldLimit { oversize = true } else { event[key] = text }
        }
        // Codex sends a `turn_id` and Claude Code does not, whichever command the hook was run with. The
        // app reads only whether it is there, so the value is not sent.
        if payload["turn_id"] != nil { event["turn_id"] = "" }
        if let toolInput = payload["tool_input"] {
            let size = (try? JSONSerialization.data(withJSONObject: toolInput, options: [.fragmentsAllowed]))?.count
            if let size, size <= inputLimit { event["tool_input"] = toolInput } else { oversize = true }
        }
        func line(_ event: [String: Any]) -> Data? {
            let envelope: [String: Any] = ["v": 1, "agent": agent.rawValue, "pid": pid, "tty": tty, "event": event]
            guard var data = try? JSONSerialization.data(
                withJSONObject: envelope, options: [.withoutEscapingSlashes, .sortedKeys]) else { return nil }
            data.append(0x0A)
            return data
        }
        if oversize { event["tool_input"] = nil; event["oversize"] = true }
        guard var data = line(event) else { return nil }
        if data.count > DecisionWire.hookLineLimit {
            event["tool_input"] = nil
            event["oversize"] = true
            guard let smaller = line(event), smaller.count <= DecisionWire.hookLineLimit else { return nil }
            data = smaller
        }
        return data
    }

    /// The hook output for one reply line. Exact bytes only: anything else (extra keys, other
    /// values, whitespace, garbage) is no answer.
    static func output(forReply line: Data) -> String? {
        switch String(decoding: line, as: UTF8.self) {
        case DecisionWire.allowReply: return allowOutput
        case DecisionWire.denyReply: return denyOutput
        default: return nil
        }
    }

    // MARK: Process and socket edges

    /// The agent's pid and tty, found the way hook mode finds them: the first ancestor that is not
    /// a shell.
    static func agentProcess(environment: [String: String]) -> (pid: Int, tty: String) {
        let agent = ProcessTree.firstNonShell(from: getppid())
        var pid = Int(agent?.pid ?? 0)
        if let override = environment["BELLHOP_PID"], let p = Int(override) { pid = p }
        var tty = ""
        if let p = agent, p.tdev != -1, let name = devname(p.tdev, S_IFCHR) {
            let s = String(cString: name)
            if s != "??" { tty = s }
        }
        return (pid, tty)
    }

    static func connect(to path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard let addr = UnixSocketAddress(path: path), addr.connect(fd) == 0 else { close(fd); return nil }
        return fd
    }

    /// The peer of a connected socket, as the kernel names it: an audit token, which carries the
    /// pid, the effective uid and a pid version that changes on every exec and is never reused.
    struct Peer {
        let token: audit_token_t
        var euid: UInt32 { field(1) }
        var pid: pid_t { pid_t(bitPattern: field(5)) }
        var pidVersion: UInt32 { field(7) }
        private func field(_ index: Int) -> UInt32 {
            withUnsafeBytes(of: token) { $0.load(fromByteOffset: index * 4, as: UInt32.self) }
        }
    }

    static func peerToken(_ fd: Int32) -> Peer? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, localPeerToken, &token, &length) == 0 else { return nil }
        return Peer(token: token)
    }

    /// `LOCAL_PEERTOKEN` (sys/un.h), which the Swift overlay does not export.
    static let localPeerToken: Int32 = 0x006

    /// The peer if it is this user's own `expected` executable, and the only process that holds the
    /// listening socket; else nil.
    ///
    /// What the kernel reports as the peer (`LOCAL_PEERPID`, `LOCAL_PEERTOKEN`) is whoever called
    /// `listen`, not whoever calls `accept`. A same-user process can listen, fork, and `exec` the
    /// expected binary in the parent while the child keeps answering: pid, path, uid and pid
    /// version all name the genuine app. So the listener is also looked up by its bound name, and
    /// any other process holding it fails the check.
    static func verifiedPeer(_ fd: Int32, expected: String, socketPath: String) -> Peer? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              let peer = peerToken(fd), peerFailure(peer, expected: expected, socketPath: socketPath) == nil
        else { return nil }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid == peer.pid else { return nil }
        // The token must be unchanged now that the path and the holders have been read.
        guard let again = peerToken(fd), again.pid == peer.pid, again.pidVersion == peer.pidVersion else { return nil }
        return peer
    }

    /// The checks that need only a token, so they can be repeated after the reply is in.
    private static func peerFailure(_ peer: Peer, expected: String, socketPath: String) -> Failure? {
        guard peer.euid == getuid(), peer.pid > 0 else { return .peerIdentity }
        var token = peer.token
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        // Fails when the pid has been reused or exec'd since the token was taken.
        guard proc_pidpath_audittoken(&token, &buffer, UInt32(buffer.count)) > 0,
              resolved(String(cString: buffer)) == resolved(expected)
        else { return .peerIdentity }
        let holders = listenerHolders(of: socketPath)
        // A process the scan could not read can also leave the expected holder unobserved.
        guard holders.contains(peer.pid) else { return .missingHolder }
        guard holders.allSatisfy({ $0 == peer.pid }) else { return .extraHolder }
        return nil
    }

    /// Pids of this user's processes that hold a listening Unix socket bound to `path`.
    static func listenerHolders(of path: String) -> Set<pid_t> {
        let target = resolved(path)
        var pids = [pid_t](repeating: 0, count: 8192)
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        var holders = Set<pid_t>()
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where pid > 0 {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 8)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
            guard got > 0 else { continue }
            for fdinfo in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride)
            where fdinfo.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let n = proc_pidfdinfo(pid, fdinfo.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
                guard n == Int32(MemoryLayout<socket_fdinfo>.size), info.psi.soi_family == AF_UNIX,
                      info.psi.soi_options & Int16(SO_ACCEPTCONN) != 0
                else { continue }
                var name = info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path
                let bound = withUnsafeBytes(of: &name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if resolved(bound) == target { holders.insert(pid) }
            }
        }
        return holders
    }

    private static func resolved(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(path, &buffer) != nil ? String(cString: buffer) : path
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    /// The one reply line the app sends, or nil when there is no verified answer; see
    /// `ReplyReader.read` for the rule.
    static func readReply(_ fd: Int32) -> Data? { ReplyReader.read(fd) }
}

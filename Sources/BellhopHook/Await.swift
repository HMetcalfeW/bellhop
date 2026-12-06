import Darwin
import Foundation

/// `bellhop-hook await` and `bellhop-hook codex-await`: the second, separate PermissionRequest hook
/// that asks the Bellhop app whether the phone has answered. It never decides anything itself: the
/// only way it prints a verdict is an exact `{"d":"allow"}` or `{"d":"deny"}` line from a peer
/// that is this user's own Bellhop executable. Every other path (no app, wrong peer, bad reply,
/// timeout, any error) prints nothing and exits 0, so the agent shows its normal prompt.
enum Await {
    static let allowOutput =
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
    static let denyOutput =
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied from your phone (Bellhop)"}}}"#

    /// `tool_input` goes whole up to this many bytes of JSON; past it `"oversize":true` replaces it.
    static let inputLimit = 64 * 1024
    /// The app reads at most 128 KB of request; stay clear of that.
    static let lineLimit = 120 * 1024
    /// The longest `session_id`, `cwd` and the like that is sent; a longer one is never eligible.
    static let fieldLimit = 4096
    static let replyLimit = 1024

    static let selfAlarm: [String: Int] = ["claude": 310, "codex": 130]
    static let eventFields = ["session_id", "cwd", "permission_mode", "tool_name", "agent_id"]

    static func run(agent: String) -> Never {
        let env = ProcessInfo.processInfo.environment
        signal(SIGALRM) { _ in _exit(0) }
        signal(SIGPIPE, SIG_IGN)
        alarm(UInt32(alarmSeconds(agent: agent, environment: env)))

        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let payload = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              payload["hook_event_name"] as? String == "PermissionRequest"
        else { exit(0) }

        let supportDir = Installer.home.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
        guard let fd = connect(to: supportDir.appendingPathComponent("decide.sock").path) else { exit(0) }
        guard peerIsExpected(fd, expected: expectedAppPath(environment: env)) else { exit(0) }

        let (pid, tty) = agentProcess(environment: env)
        guard let line = request(agent: agent, pid: pid, tty: tty, payload: payload),
              writeAll(fd, line),
              let reply = readLine(fd, limit: replyLimit),
              let output = output(forReply: reply)
        else { exit(0) }
        print(output)
        fflush(stdout)
        exit(0)
    }

    // MARK: Pure parts

    /// The self-alarm in seconds. `BELLHOP_AWAIT_ALARM` can only shorten it, and is honoured only
    /// when `BELLHOP_HOME` is set (a sandboxed test run).
    static func alarmSeconds(agent: String, environment: [String: String]) -> Int {
        let limit = selfAlarm[agent] ?? 130
        guard let home = environment["BELLHOP_HOME"], !home.isEmpty,
              let text = environment["BELLHOP_AWAIT_ALARM"], let seconds = Int(text), seconds > 0
        else { return limit }
        return min(seconds, limit)
    }

    /// The app that must be on the other end: `Bellhop` beside this binary. `BELLHOP_APP_PATH`
    /// overrides it only when `BELLHOP_HOME` is set, so a stray variable in a real session cannot
    /// redirect the check.
    static func expectedAppPath(environment: [String: String], executable: URL? = Bundle.main.executableURL) -> String {
        if let home = environment["BELLHOP_HOME"], !home.isEmpty,
           let override = environment["BELLHOP_APP_PATH"], !override.isEmpty {
            return override
        }
        let exe = executable ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return exe.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("Bellhop").path
    }

    /// One request line, newline-terminated, or nil when it cannot be built.
    static func request(agent: String, pid: Int, tty: String, payload: [String: Any]) -> Data? {
        var event: [String: Any] = [:]
        var oversize = false
        for key in eventFields {
            guard let text = payload[key] as? String else { continue }
            if text.count > fieldLimit { oversize = true } else { event[key] = text }
        }
        if let toolInput = payload["tool_input"] {
            let size = (try? JSONSerialization.data(withJSONObject: toolInput, options: [.fragmentsAllowed]))?.count
            if let size, size <= inputLimit { event["tool_input"] = toolInput } else { oversize = true }
        }
        func line(_ event: [String: Any]) -> Data? {
            let envelope: [String: Any] = ["v": 1, "agent": agent, "pid": pid, "tty": tty, "event": event]
            guard var data = try? JSONSerialization.data(
                withJSONObject: envelope, options: [.withoutEscapingSlashes, .sortedKeys]) else { return nil }
            data.append(0x0A)
            return data
        }
        if oversize { event["tool_input"] = nil; event["oversize"] = true }
        guard var data = line(event) else { return nil }
        if data.count > lineLimit {
            event["tool_input"] = nil
            event["oversize"] = true
            guard let smaller = line(event), smaller.count <= lineLimit else { return nil }
            data = smaller
        }
        return data
    }

    /// The hook output for one reply line. Exact bytes only: anything else (extra keys, other
    /// values, whitespace, garbage) is no answer.
    static func output(forReply line: Data) -> String? {
        switch String(decoding: line, as: UTF8.self) {
        case #"{"d":"allow"}"#: return allowOutput
        case #"{"d":"deny"}"#: return denyOutput
        default: return nil
        }
    }

    // MARK: Process and socket edges

    /// The agent's pid and tty, found the way hook mode finds them: the first ancestor that is not
    /// a shell.
    static func agentProcess(environment: [String: String]) -> (pid: Int, tty: String) {
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh"]
        var agent = procInfo(getppid())
        while let p = agent, shells.contains(p.comm), p.ppid > 1 { agent = procInfo(p.ppid) }
        var pid = Int(agent?.pid ?? 0)
        if let override = environment["BELLHOP_PID"], let p = Int(override) { pid = p }
        var tty = ""
        if let p = agent, p.tdev != -1, let name = devname(p.tdev, S_IFCHR) {
            let s = String(cString: name)
            if s != "??" { tty = s }
        }
        return (pid, tty)
    }

    private struct ProcInfo { let pid: pid_t; let ppid: pid_t; let tdev: dev_t; let comm: String }

    private static func procInfo(_ pid: pid_t) -> ProcInfo? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        var comm = info.kp_proc.p_comm
        let name = withUnsafeBytes(of: &comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        return ProcInfo(pid: pid, ppid: info.kp_eproc.e_ppid, tdev: info.kp_eproc.e_tdev, comm: name)
    }

    static func connect(to path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard ok == 0 else { close(fd); return nil }
        return fd
    }

    /// True when the peer is this user's process whose executable is `expected` (both resolved).
    static func peerIsExpected(_ fd: Int32, expected: String) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return false }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return false }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return resolved(String(cString: buffer)) == resolved(expected)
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

    /// One newline-terminated line (the newline is dropped), or nil on EOF, error or too much.
    static func readLine(_ fd: Int32, limit: Int) -> Data? {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        while data.count <= limit {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            data.append(contentsOf: chunk[0..<n])
            if let newline = data.firstIndex(of: 0x0A) { return Data(data[data.startIndex..<newline]) }
        }
        return nil
    }
}

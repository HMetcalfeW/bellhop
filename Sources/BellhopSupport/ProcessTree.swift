import Darwin
import Foundation

/// Reads the process table with `sysctl`. No subprocess, no signal.
public enum ProcessTree {
    /// Exact kernel `p_starttime` (`timeval`) of a process, avoiding `Double` rounding and
    /// sub-second PID-reuse collisions.
    public struct KernelStartTime: Hashable, Sendable {
        public let tvSec: Int64
        public let tvUsec: Int32

        public init(tvSec: Int64, tvUsec: Int32) {
            self.tvSec = tvSec
            self.tvUsec = tvUsec
        }

        public init(_ tv: timeval) {
            self.tvSec = Int64(tv.tv_sec)
            self.tvUsec = Int32(tv.tv_usec)
        }

        /// Converts a `Date` to microsecond fields for test fixtures that construct timestamps as `Date`.
        public init(approximating date: Date) {
            let seconds = date.timeIntervalSince1970
            guard seconds.isFinite,
                  seconds >= Double(Int64.min / 2),
                  seconds <= Double(Int64.max / 2) else {
                self.tvSec = 0
                self.tvUsec = 0
                return
            }
            let whole = floor(seconds)
            let roundedUsec = Int64(((seconds - whole) * 1_000_000).rounded())
            if roundedUsec >= 1_000_000 {
                self.tvSec = Int64(whole) + 1
                self.tvUsec = 0
            } else {
                self.tvSec = Int64(whole)
                self.tvUsec = Int32(max(0, roundedUsec))
            }
        }

        public var secondsSince1970: Double {
            Double(tvSec) + Double(tvUsec) / 1_000_000
        }

        public var date: Date {
            Date(timeIntervalSince1970: secondsSince1970)
        }
    }

    /// One process as the hook and the app need it.
    public struct Entry: Equatable, Sendable {
        public let pid: pid_t
        public let ppid: pid_t
        public let tdev: dev_t
        public let comm: String
        /// Seconds since 1970 when it started; with the pid it tells a process from a later one that reused the pid.
        public let started: Double
        /// Exact kernel `p_starttime` (`tv_sec`, `tv_usec`) without floating-point rounding.
        public let startedExact: KernelStartTime

        public init(pid: pid_t, ppid: pid_t, tdev: dev_t, comm: String, started: Double, startedExact: KernelStartTime) {
            self.pid = pid
            self.ppid = ppid
            self.tdev = tdev
            self.comm = comm
            self.started = started
            self.startedExact = startedExact
        }
    }

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh"]

    /// A process under a session: its argv joined with single spaces, and when it started.
    public struct Descendant: Equatable {
        public var pid: Int32
        public var command: String
        public var started: Date

        public init(pid: Int32 = 0, command: String, started: Date = .distantPast) {
            self.pid = pid
            self.command = command
            self.started = started
        }
    }

    /// Every descendant of `pid` whose argv can be read, from one read of the process table.
    public static func descendantProcesses(of pid: Int32) -> [Descendant] {
        let procs = kernelProcesses()
        let parents = Dictionary(procs.map { ($0.kp_proc.p_pid, $0.kp_eproc.e_ppid) }, uniquingKeysWith: { first, _ in first })
        let starts = Dictionary(procs.map { ($0.kp_proc.p_pid, startTime($0)) }, uniquingKeysWith: { first, _ in first })
        return descendants(of: pid, parents: parents).compactMap { child in
            arguments(of: child).map {
                Descendant(pid: child, command: $0.joined(separator: " "), started: starts[child] ?? .distantPast)
            }
        }
    }

    private static func startTime(_ proc: kinfo_proc) -> Date {
        let t = proc.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000)
    }

    /// Every transitive child of `root` (not `root` itself), given a pid -> ppid table.
    public static func descendants(of root: Int32, parents: [Int32: Int32]) -> [Int32] {
        let children = Dictionary(grouping: parents.keys, by: { parents[$0] ?? 0 })
        var found: [Int32] = []
        var seen: Set<Int32> = [root]
        var queue = [root]
        while let next = queue.popLast() {
            for child in children[next] ?? [] where seen.insert(child).inserted {
                found.append(child)
                queue.append(child)
            }
        }
        return found
    }

    /// pid -> ppid for every process (`KERN_PROC_ALL`).
    public static func parentTable() -> [Int32: Int32] {
        Dictionary(kernelProcesses().map { ($0.kp_proc.p_pid, $0.kp_eproc.e_ppid) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Every process the kernel lists (`KERN_PROC_ALL`), or only those of `uid` (`KERN_PROC_UID`);
    /// empty when the read fails.
    public static func kernelProcesses(uid: uid_t? = nil) -> [kinfo_proc] {
        var mib: [Int32] = uid.map { [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: $0)] }
            ?? [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        for _ in 0..<4 {  // the table can grow between the size query and the read
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
            var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
            size = procs.count * MemoryLayout<kinfo_proc>.stride
            guard sysctl(&mib, UInt32(mib.count), &procs, &size, nil, 0) == 0 else {
                if errno == ENOMEM { continue }
                return []
            }
            return Array(procs.prefix(size / MemoryLayout<kinfo_proc>.stride))
        }
        return []
    }

    /// The command name (`p_comm`) of a listed process.
    public static func name(of info: kinfo_proc) -> String {
        var comm = info.kp_proc.p_comm
        return withUnsafeBytes(of: &comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Exact kernel start time of `info`, or `nil` when `info` is a zombie (`SZOMB`) or invalid.
    public static func kernelStartTime(of info: kinfo_proc) -> KernelStartTime? {
        guard info.kp_proc.p_pid > 0, info.kp_proc.p_stat != SZOMB else { return nil }
        return KernelStartTime(info.kp_proc.p_starttime)
    }

    /// Exact kernel start time of `pid` (`KERN_PROC_PID`); `nil` when gone, non-positive, or `SZOMB`.
    public static func startTime(of pid: pid_t) -> KernelStartTime? {
        entry(of: pid)?.startedExact
    }

    /// One process by pid (`KERN_PROC_PID`); nil when it is gone, non-positive, or a zombie (`SZOMB`).
    public static func entry(of pid: pid_t) -> Entry? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
              size > 0,
              info.kp_proc.p_pid == pid,
              let startedExact = kernelStartTime(of: info) else { return nil }
        return Entry(pid: pid, ppid: info.kp_eproc.e_ppid, tdev: info.kp_eproc.e_tdev,
                     comm: name(of: info), started: startedExact.secondsSince1970, startedExact: startedExact)
    }

    /// `pid` itself unless it is a shell, else the first ancestor that is not one: Claude may run
    /// the hook through a shell, and the agent is the process behind it. Stops at pid 1.
    public static func firstNonShell(from pid: pid_t) -> Entry? {
        var found = entry(of: pid)
        while let p = found, shells.contains(p.comm), p.ppid > 1 { found = entry(of: p.ppid) }
        return found
    }

    /// The parents of `pid`, nearest first (not `pid` itself), given a pid -> ppid table.
    /// Stops at pid 0 or 1 and on a cycle.
    public static func ancestors(of pid: Int32, parents: [Int32: Int32]) -> [Int32] {
        var found: [Int32] = []
        var seen: Set<Int32> = [pid]
        var next = parents[pid] ?? 0
        while next > 1, seen.insert(next).inserted {
            found.append(next)
            next = parents[next] ?? 0
        }
        return found
    }

    /// The working directory of a process; nil when it is gone or not ours to read.
    public static func currentDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// The values of the `keys` that a process has in its environment (`KERN_PROCARGS2`); nil when
    /// it is gone or not ours to read. Only these keys are ever decoded: the rest of the
    /// environment (tokens, API keys) is skipped as raw bytes and never becomes a string.
    public static func environment(of pid: Int32, keys: Set<String>) -> [String: String]? {
        argumentBuffer(of: pid).flatMap { parseEnvironment($0, keys: keys) }
    }

    /// argv of a process (`KERN_PROCARGS2`); nil when it is gone or not ours to read.
    public static func arguments(of pid: Int32) -> [String]? {
        argumentBuffer(of: pid).flatMap(parseArguments)
    }

    private static func argumentBuffer(of pid: Int32) -> [UInt8]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return Array(buffer.prefix(size))
    }

    /// Layout: Int32 argc, the executable path, NUL padding, then argc NUL-terminated strings
    /// (the environment follows and is ignored).
    static func parseArguments(_ raw: [UInt8]) -> [String]? {
        guard raw.count > MemoryLayout<Int32>.size else { return nil }
        let argc = raw.prefix(MemoryLayout<Int32>.size).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var i = MemoryLayout<Int32>.size
        while i < raw.count, raw[i] != 0 { i += 1 }  // executable path
        while i < raw.count, raw[i] == 0 { i += 1 }  // padding
        var args: [String] = []
        while args.count < Int(argc), i < raw.count {
            var end = i
            while end < raw.count, raw[end] != 0 { end += 1 }
            args.append(String(decoding: raw[i..<end], as: UTF8.self))
            i = end + 1
        }
        return args
    }

    /// The `KEY=value` strings that follow the argv in the same buffer, reduced to the `keys`
    /// asked for. A key is decoded to compare it; a value is decoded only when its key is wanted.
    static func parseEnvironment(_ raw: [UInt8], keys: Set<String>) -> [String: String]? {
        guard raw.count > MemoryLayout<Int32>.size else { return nil }
        let argc = raw.prefix(MemoryLayout<Int32>.size).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var i = MemoryLayout<Int32>.size
        while i < raw.count, raw[i] != 0 { i += 1 }
        while i < raw.count, raw[i] == 0 { i += 1 }
        for _ in 0..<Int(argc) {
            while i < raw.count, raw[i] != 0 { i += 1 }
            i += 1
        }
        var env: [String: String] = [:]
        while i < raw.count, raw[i] != 0 {
            var end = i
            while end < raw.count, raw[end] != 0 { end += 1 }
            if let eq = raw[i..<end].firstIndex(of: UInt8(ascii: "=")) {
                let key = String(decoding: raw[i..<eq], as: UTF8.self)
                if keys.contains(key) { env[key] = String(decoding: raw[(eq + 1)..<end], as: UTF8.self) }
            }
            i = end + 1
        }
        return env
    }

    /// The paths of the files a process has open (`PROC_PIDLISTFDS`, then each vnode's path);
    /// empty when it is gone or not ours to read. Sockets, pipes and the like have no path.
    public static func openFilePaths(of pid: Int32) -> [String] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return [] }
        return fds.prefix(Int(got) / stride).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
            let path = withUnsafePointer(to: &info.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            return path.isEmpty ? nil : path
        }
    }

    /// The same list, but nil when it could not be read in full: the process is gone or not ours, or a
    /// file it holds could not be named. A caller that must know a file is NOT open cannot take the
    /// empty answer of `openFilePaths` for "none".
    public static func checkedOpenFilePaths(of pid: Int32) -> [String]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return nil }
        var paths: [String] = []
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
            let path = withUnsafePointer(to: &info.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if !path.isEmpty { paths.append(path) }
        }
        return paths
    }
}

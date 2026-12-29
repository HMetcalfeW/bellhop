import Darwin
import Dispatch
import Foundation

public enum UnixSocketIO: Sendable {
    /// Returns a cancel closure. Injected so tests fire read deadlines without a wall clock.
    public typealias DeadlineScheduler = (
        _ delay: TimeInterval,
        _ queue: DispatchQueue,
        _ fire: @escaping () -> Void
    ) -> () -> Void

    public static func defaultDeadline(
        _ delay: TimeInterval,
        on queue: DispatchQueue,
        fire: @escaping () -> Void
    ) -> () -> Void {
        let clamped = min(max(delay.isNaN ? 0 : delay, 0), 86_400)
        let item = DispatchWorkItem(block: fire)
        queue.asyncAfter(deadline: .now() + clamped, execute: item)
        return item.cancel
    }

    @discardableResult
    public static func setCloseOnExec(_ fd: Int32) -> Bool {
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
    }

    /// Suppresses `SIGPIPE` on `fd` so writes to a closed peer return `EPIPE` instead of terminating the process.
    @discardableResult
    public static func setNoSigPipe(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    @discardableResult
    public static func setNonBlocking(_ fd: Int32, enabled: Bool) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return false }
        let updated = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)
        return fcntl(fd, F_SETFL, updated) == 0
    }

    public static func peerEffectiveUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    public enum ReadChunkResult: Equatable, Sendable {
        case wouldBlock(bytesRead: Int)
        /// Stopped because `bytesRead` reached the caller's byte budget; more bytes may still be queued.
        case budgetExhausted(bytesRead: Int)
        case eof(bytesRead: Int)
        case error(code: Int32, bytesRead: Int)
    }

    public static func readAvailableNonBlocking(
        _ fd: Int32,
        maxBytes: Int,
        into buffer: inout Data,
        chunkSize: Int = 64 * 1024,
        readCall: (Int32, UnsafeMutableRawPointer, Int) -> Int = { Darwin.read($0, $1, $2) }
    ) -> ReadChunkResult {
        guard maxBytes > 0 else { return .budgetExhausted(bytesRead: 0) }
        let scratchSize = max(1, min(chunkSize, maxBytes))
        var scratch = [UInt8](repeating: 0, count: scratchSize)
        var total = 0
        while total < maxBytes {
            let want = min(scratch.count, maxBytes - total)
            let (n, code): (Int, Int32) = scratch.withUnsafeMutableBytes { raw in
                let count = readCall(fd, raw.baseAddress!, want)
                return (count, count < 0 ? errno : 0)
            }
            if n > 0 {
                buffer.append(contentsOf: scratch[0..<n])
                total += n
                continue
            }
            if n == 0 {
                return .eof(bytesRead: total)
            }
            if code == EINTR { continue }
            if code == EAGAIN || code == EWOULDBLOCK {
                return .wouldBlock(bytesRead: total)
            }
            return .error(code: code, bytesRead: total)
        }
        return .budgetExhausted(bytesRead: total)
    }
}

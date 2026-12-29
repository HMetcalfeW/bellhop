import Darwin
import Foundation

/// Reads the decision server's reply. It is here, not in the hook, so a test
/// can drive it over a `socketpair`.
public enum ReplyReader {
    public static let replyLimit = 1024
    /// The app closes right after its reply, so this only bounds a stalled or misbehaving peer.
    public static let replyEOFWindowMs: Int32 = 2000

    /// The one reply line without its newline, counted only if EOF follows. Nil on EOF before a line,
    /// an error or reset, a line over `limit` bytes, any byte after it (`allow` then `deny` is no
    /// answer) or no EOF within `eofWindow`. The window is a total deadline that EINTR and partial
    /// waits cannot stretch, and an EOF already waiting when it ends still counts.
    public static func read(_ fd: Int32, limit: Int = replyLimit, eofWindow: Int32 = replyEOFWindowMs) -> Data? {
        read(fd, limit: limit, eofWindow: eofWindow, afterLine: {})
    }

    /// Test seam: `afterLine` runs before the wait for EOF, so a test's
    /// extra byte arrives after the line.
    static func read(_ fd: Int32, limit: Int, eofWindow: Int32, afterLine: () -> Void) -> Data? {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        while data.count <= limit {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            data.append(contentsOf: chunk[0..<n])
            guard let newline = data.firstIndex(of: 0x0A) else { continue }
            guard newline - data.startIndex <= limit, data.index(after: newline) == data.endIndex else { return nil }
            afterLine()
            guard awaitEOF(fd, window: eofWindow) else { return nil }
            return Data(data[data.startIndex..<newline])
        }
        return nil
    }

    /// A negative window counts as zero.
    static func deadline(now: UInt64, windowMs: Int32) -> UInt64 {
        now + UInt64(max(windowMs, 0)) * 1_000_000
    }

    /// Rounded up, so a sliver of time is never read as none.
    static func remainingMs(deadline: UInt64, now: UInt64) -> Int32 {
        let left = deadline > now ? deadline - now : 0
        return Int32(min((left + 999_999) / 1_000_000, UInt64(Int32.max)))
    }

    /// True only at end of file. Every pass polls before it can give up, so a process held off the CPU past
    /// the window still finds an EOF that is waiting.
    private static func awaitEOF(_ fd: Int32, window: Int32) -> Bool {
        let deadline = deadline(now: DispatchTime.now().uptimeNanoseconds, windowMs: window)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var chunk = [UInt8](repeating: 0, count: 16)
        while true {
            let remaining = remainingMs(deadline: deadline, now: DispatchTime.now().uptimeNanoseconds)
            let ready = poll(&pfd, 1, remaining)
            if ready < 0 { if errno == EINTR { continue } else { return false } }
            if ready == 0 { return false }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            return n == 0
        }
    }
}

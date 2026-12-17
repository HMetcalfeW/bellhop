import Darwin
import Foundation

/// How the hook takes the decision server's reply off its connection. It lives here, not in the
/// hook, so a test can drive it over a `socketpair` with a zero window instead of a clock.
public enum ReplyReader {
    public static let replyLimit = 1024
    /// How long after the reply line the app has to close the connection. It closes at once; this
    /// only bounds a stalled or misbehaving peer.
    public static let replyEOFWindowMs: Int32 = 2000

    /// The one reply line (newline dropped). The app writes one reply line and closes the
    /// connection, so a reply counts only if EOF follows the newline. Nil on EOF before a line, an
    /// error or reset, a line longer than `limit` bytes (newline excluded), any byte after the line
    /// (already read or arriving later: `allow` then `deny` is no answer), or no EOF by the end of
    /// `eofWindow`. The window is a total deadline, so EINTR and partial waits cannot stretch it,
    /// and it only bounds the wait: an EOF already present when it ends still counts.
    public static func read(_ fd: Int32, limit: Int = replyLimit, eofWindow: Int32 = replyEOFWindowMs) -> Data? {
        read(fd, limit: limit, eofWindow: eofWindow, afterLine: {})
    }

    /// `read`, with `afterLine` run once the line is in and nothing followed it yet, before the wait
    /// for EOF. A test writes the extra byte from there, so it always arrives after the line was read.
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

    /// The uptime, in nanoseconds, at which a window opened at `now` ends. A negative window is none.
    static func deadline(now: UInt64, windowMs: Int32) -> UInt64 {
        now + UInt64(max(windowMs, 0)) * 1_000_000
    }

    /// Milliseconds to hand `poll` before `deadline`: rounded up so a sliver of time is never read as
    /// none, zero once it has passed, and capped at what `poll` takes.
    static func remainingMs(deadline: UInt64, now: UInt64) -> Int32 {
        let left = deadline > now ? deadline - now : 0
        return Int32(min((left + 999_999) / 1_000_000, UInt64(Int32.max)))
    }

    /// True only if `read` returns 0 by the end of `window` milliseconds. Any byte, error or
    /// timeout is false. Every pass polls, with whatever time is left (none once the deadline has
    /// passed), before it can give up: a process held off the CPU past the window still finds an
    /// EOF that is already waiting.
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

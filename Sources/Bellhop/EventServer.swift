import BellhopSupport
import Darwin
import Foundation

/// Listens on a Unix socket for envelopes from bellhop-hook. One connection = one event.
final class EventServer {
    struct Failure: Error { let call: String; let code: Int32 }

    private let path: String
    private let handler: ([String: Any]) -> Void
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let acceptQueue = DispatchQueue(label: "bellhop.accept")
    private let readQueue = DispatchQueue(label: "bellhop.read")  // serial: keeps events in order

    init(path: String, handler: @escaping ([String: Any]) -> Void) {
        self.path = path
        self.handler = handler
    }

    /// Test seam: runs between `bind` and the check of what is at the path.
    var afterBind: (() -> Void)?
    /// `listen`, replaceable so a test can fail it.
    var listenCall: (Int32, Int32) -> Int32 = { listen($0, $1) }
    /// The mode change, replaceable so a test can make the filesystem refuse it.
    var chmodCall: SocketSecurity.ChmodCall = SocketSecurity.chmodByName
    /// The effective uid of the process on the other end of an accepted connection, or nil when it cannot be read.
    var peerUID: (Int32) -> uid_t? = { fd in
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }
    /// Test seam: runs after a connection from another user, or from an unidentifiable peer, is closed unread.
    var afterRejectingPeer: (() -> Void)?
    /// Test seam: runs on each accepted descriptor once it is close-on-exec, before the peer is checked.
    var afterAccept: ((Int32) -> Void)?
    /// The volume flags of the socket's directory, replaceable so a test can report an ignore-ownership volume.
    var filesystemFlags: SocketSecurity.FilesystemFlags = SocketSecurity.filesystemFlagsOf
    /// How long, in seconds, a connected client may go without sending before its read gives up. Tests shorten it.
    /// Kept between a microsecond and a day when applied (see `receiveTimeout`), so no value can switch the timeout off.
    var readTimeout: TimeInterval = 2
    /// The most bytes read from one connection; what comes after is dropped with the connection. Tests lower it.
    /// Checked between reads of up to 64 KB, so slightly more than this can be read.
    var maxPayload = 8_000_000
    /// Where the one note about a socket left wider than owner-only goes. Never the environment.
    var log: (String) -> Void = { NSLog("Bellhop: %@", $0) }

    /// The listening descriptor, or -1 once closed or after a failed start. For tests only.
    var listenerDescriptor: Int32 { fd }

    func start() throws {
        // A retry after a failed attempt must not leak a descriptor, so every failure closes its own.
        if source == nil, fd >= 0 {
            close(fd)
            fd = -1
        }
        unlink(path)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(call: "socket", code: errno) }
        fd = listener
        // Before anything else: nothing may inherit the listener.
        guard fcntl(listener, F_SETFD, FD_CLOEXEC) == 0 else { throw closeListener("fcntl", errno) }

        guard let addr = UnixSocketAddress(path: path) else { throw closeListener("path", ENAMETOOLONG) }
        guard addr.bind(listener) == 0 else { throw closeListener("bind", errno) }
        afterBind?()
        // Narrowed by name without following a link, and checked, before anything listens: a socket
        // that is not the one just bound, or is still wider than owner-only, is never listened on.
        // The one exception: this socket carries every hook event, so a filesystem that cannot change
        // the mode is accepted when the owner-only directory around the socket keeps others out.
        // Every connection is still checked for the owner's uid when it is accepted.
        let identity: SocketSecurity.Identity
        do {
            let narrowed = try SocketSecurity.narrowAndVerifyRelyingOnDirectory(
                path, chmod: chmodCall, filesystemFlags: filesystemFlags)
            identity = narrowed.identity
            if let note = narrowed.note { log("event socket: \(note)") }
        } catch let failure as SocketSecurity.Failure {
            throw closeListener(failure.call, failure.code)
        }
        guard listenCall(listener, 64) == 0 else {
            let code = errno
            SocketSecurity.unlinkIfSame(path, as: identity)
            throw closeListener("listen", code)
        }
        _ = fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        src.setEventHandler { [weak self] in self?.acceptAll() }
        src.resume()
        source = src
    }

    /// `readTimeout` as the kernel's receive timeout. A zero `timeval` means no timeout at all and an invalid one is
    /// ignored, so the value is clamped to between a microsecond and a day (NaN counts as the shortest): a bad
    /// value can only make the timeout short, never remove it. `tv_usec` is always in 0..<1_000_000.
    static func receiveTimeout(_ seconds: TimeInterval) -> timeval {
        let shortest: TimeInterval = 0.000_001
        let longest: TimeInterval = 86_400
        let bounded = seconds.isNaN ? shortest : min(max(seconds, shortest), longest)
        let whole = bounded.rounded(.down)
        var micros = Int32(((bounded - whole) * 1_000_000).rounded())
        var secs = Int(whole)
        if micros >= 1_000_000 {
            secs += 1
            micros = 0
        }
        return timeval(tv_sec: secs, tv_usec: micros)
    }

    private func closeListener(_ call: String, _ code: Int32) -> Failure {
        close(fd)
        fd = -1
        return Failure(call: call, code: code)
    }

    private func acceptAll() {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            // A child must not inherit the connection: holding it, the child would keep the peer open after the server closes it.
            guard fcntl(c, F_SETFD, FD_CLOEXEC) == 0 else {
                close(c)
                continue
            }
            afterAccept?(c)
            // Whatever the filesystem says about the socket, only this user's processes are read. Unreadable fails closed.
            guard peerUID(c) == getuid() else {
                close(c)
                afterRejectingPeer?()
                continue
            }
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)
            var tv = Self.receiveTimeout(readTimeout)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let cap = maxPayload
            readQueue.async { [handler] in
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while data.count < cap {
                    let n = read(c, &buf, buf.count)
                    if n <= 0 { break }
                    data.append(buf, count: n)
                }
                close(c)
                guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                DispatchQueue.main.async { handler(obj) }
            }
        }
    }
}

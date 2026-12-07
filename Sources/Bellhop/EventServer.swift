import Darwin
import Foundation

/// Listens on a Unix socket for envelopes from bellhop-hook. One connection = one event.
final class EventServer {
    struct Failure: Error { let call: String; let code: Int32 }

    private let path: String
    private let handler: ([String: Any]) -> Void
    private var fd: Int32 = -1
    /// The socket's descriptor while one is held, else -1. A failed start holds none.
    var heldDescriptor: Int32 { fd }
    private var source: DispatchSourceRead?
    private let acceptQueue = DispatchQueue(label: "bellhop.accept")
    private let readQueue = DispatchQueue(label: "bellhop.read")  // serial: keeps events in order

    init(path: String, handler: @escaping ([String: Any]) -> Void) {
        self.path = path
        self.handler = handler
    }

    func start() throws {
        // A retry after a failed attempt must not leak a descriptor, so every failure closes its own.
        if source == nil, fd >= 0 {
            close(fd)
            fd = -1
        }
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(call: "socket", code: errno) }
        var bound = false
        defer {
            if !bound {
                close(fd)
                fd = -1
            }
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw Failure(call: "path", code: ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard rc == 0 else { throw Failure(call: "bind", code: errno) }
        chmod(path, 0o600)
        guard listen(fd, 64) == 0 else { throw Failure(call: "listen", code: errno) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        src.setEventHandler { [weak self] in self?.acceptAll() }
        src.resume()
        source = src
        bound = true
    }

    private func acceptAll() {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            readQueue.async { [handler] in
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while data.count < 8_000_000 {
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

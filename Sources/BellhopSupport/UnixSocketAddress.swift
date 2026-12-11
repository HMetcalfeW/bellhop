import Darwin

/// A `sockaddr_un` for a filesystem path, built once for the app's two listeners and the hook's
/// client. `sun_path` is a short fixed buffer, so a path that does not fit with its terminating NUL
/// has no address: a truncated one would bind or connect somewhere else.
public struct UnixSocketAddress {
    private let storage: sockaddr_un

    /// The longest path, in bytes, that fits.
    public static var maxPathBytes: Int { MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1 }

    public init?(path: String) {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= Self.maxPathBytes else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        storage = addr
    }

    /// `bind(2)` on `fd`; returns its result, with `errno` as the call left it.
    public func bind(_ fd: Int32) -> Int32 {
        withSockaddr { Darwin.bind(fd, $0, $1) }
    }

    /// `connect(2)` on `fd`; returns its result, with `errno` as the call left it.
    public func connect(_ fd: Int32) -> Int32 {
        withSockaddr { Darwin.connect(fd, $0, $1) }
    }

    private func withSockaddr(_ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var addr = storage
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, length) }
        }
    }
}

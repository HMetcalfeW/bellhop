import Darwin

/// A path that does not fit `sun_path` with its NUL has no address: truncated, it
/// would bind or connect somewhere else.
public struct UnixSocketAddress {
    private let storage: sockaddr_un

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

    /// Leaves `errno` as `bind(2)` set it.
    public func bind(_ fd: Int32) -> Int32 {
        withSockaddr { Darwin.bind(fd, $0, $1) }
    }

    /// Leaves `errno` as `connect(2)` set it.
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

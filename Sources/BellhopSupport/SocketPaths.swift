import Foundation

/// Pure socket path construction inside a Bellhop support directory.
public enum SocketPaths: Sendable {
    public static let eventSocketName = "bellhop.sock"
    public static let externalSocketName = "external.sock"
    public static let decisionSocketName = DecisionWire.socketName

    public static func eventSocket(in supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent(eventSocketName)
    }

    public static func externalSocket(in supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent(externalSocketName)
    }

    public static func decisionSocket(in supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent(decisionSocketName)
    }
}

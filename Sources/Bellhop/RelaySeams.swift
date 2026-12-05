import Foundation

// The four edges of the phone relay (docs/plans/bellhop-phone-relay.md section 4).
// Later packages compile against these alone; real implementations live in the system-edge
// package and tests use fakes. Nothing in this file touches the network, a Keychain or a clock.

/// Where the pairing record lives. The real one is the login Keychain; tests use memory.
protocol SecretStore {
    func load() throws -> Data?
    func save(_ data: Data) throws
    func delete() throws
}

/// The push channel. ntfy today; another service later.
protocol AlertTransport {
    func publish(topic: String, json: [String: Any]) async throws
    /// One line per element, exactly as the relay sent it.
    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error>
}

/// Whether the user is away from the Mac (locked, display asleep, or idle past the threshold).
protocol PresenceSource {
    func isAway(threshold: TimeInterval) -> Bool
}

/// Wall time for display and audit; `uptime` is monotonic and is the only clock that judges expiry.
protocol RelayClock {
    var now: Date { get }
    var uptime: TimeInterval { get }
}

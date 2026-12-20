import CoreFoundation
import Darwin
import Foundation

package struct ClaudeCostReading {
    package let sessionID: String
    package let usd: Double
    package let seenAt: Date

    package init?(statusLine data: Data, seenAt: Date) {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cost = payload["cost"] as? [String: Any] else { return nil }
        self.init(sessionID: payload["session_id"], usd: cost["total_cost_usd"], seenAt: seenAt)
    }

    package init?(usage envelope: [String: Any]) {
        guard envelope["kind"] as? String == "usage", envelope["agent"] as? String == "claude",
              let seconds = Self.number(envelope["ts"]), seconds > 0 else { return nil }
        self.init(sessionID: envelope["session_id"], usd: envelope["total_cost_usd"],
                  seenAt: Date(timeIntervalSince1970: seconds))
    }

    private init?(sessionID: Any?, usd: Any?, seenAt: Date) {
        guard let id = sessionID as? String, id.utf8.count == 36, UUID(uuidString: id) != nil,
              let value = Self.number(usd), value >= 0 else { return nil }
        self.sessionID = id
        self.usd = value == 0 ? 0 : value
        self.seenAt = seenAt
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    package func envelope(refreshQuota: Bool) -> Data? {
        try? JSONSerialization.data(withJSONObject: [
            "kind": "usage", "agent": "claude", "session_id": sessionID,
            "total_cost_usd": usd, "ts": seenAt.timeIntervalSince1970, "refresh_quota": refreshQuota,
        ])
    }
}

package enum ClaudeCostConsent {
    package static func marker(in directory: URL) -> URL {
        directory.appendingPathComponent("claude-cost-enabled")
    }

    private static func isOwnedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    package static func isEnabled(in directory: URL) -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0, isOwnedDirectory(info),
              info.st_mode & 0o077 == 0 else { return false }
        return lstat(marker(in: directory).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
            info.st_uid == geteuid() && info.st_mode & 0o077 == 0 && info.st_size == 0
    }

    @discardableResult
    package static func setEnabled(_ enabled: Bool, in directory: URL) -> Bool {
        if enabled {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { return !enabled && errno == ENOENT }
        guard isOwnedDirectory(info) else { return false }
        let path = marker(in: directory).path
        if enabled {
            guard info.st_mode & 0o077 == 0 else { return false }
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if fd >= 0 { close(fd) }
            return isEnabled(in: directory)
        } else {
            guard info.st_mode & 0o022 == 0 else { return false }
            return unlink(path) == 0 || errno == ENOENT
        }
    }
}

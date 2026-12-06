import CoreGraphics
import Foundation

// Presence and clock for the phone relay (docs/plans/bellhop-phone-relay.md section 3.8 rule 2).
// Public APIs only; no Accessibility or Input Monitoring permission is used.

struct SystemPresence: PresenceSource {
    /// Away = screen locked, or display asleep, or no input for at least `threshold` seconds.
    func isAway(threshold: TimeInterval) -> Bool {
        if Self.screenIsLocked() { return true }
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        return Self.idleSeconds() >= threshold
    }

    private static func screenIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private static func idleSeconds() -> TimeInterval {
        // ~0 is kCGAnyInputEventType.
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }
}

/// Wall time for display; `uptime` is CLOCK_MONOTONIC, which keeps counting through sleep, so a
/// request cannot outlive its expiry by sleeping the Mac.
struct SystemRelayClock: RelayClock {
    var now: Date { Date() }
    var uptime: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }
}

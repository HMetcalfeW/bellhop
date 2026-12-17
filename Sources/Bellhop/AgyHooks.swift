import Foundation

/// What the app knows about Bellhop's Antigravity hook, from the exit code of `bellhop-hook agy-status`.
enum AgyHookState: Equatable {
    case unknown, notInstalled, partial, installed, error

    /// 0 installed as this build writes it, 1 not installed (no such hook, or the name is someone
    /// else's), 2 Bellhop's but different (a missing event, another app path, switched off), 5
    /// hooks.json unreadable. Anything else (a crash, the binary missing) is an error.
    init(exitCode: Int32) {
        switch exitCode {
        case 0: self = .installed
        case 1: self = .notInstalled
        case 2: self = .partial
        default: self = .error
        }
    }

    /// Whether Bellhop's hook is in hooks.json, working or not.
    var isInstalled: Bool { self == .installed || self == .partial }
}

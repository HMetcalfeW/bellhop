import AppKit
import Foundation

// Notices: things the island itself says about Bellhop, not about a session. A notice is never a
// session: it is not in the store, not in a count, not a jump row and not a number key's target.
// Rows are Theme greys; the only hue is the state dot the collapsed island shows while one exists.

/// One thing Bellhop needs the user to know or do.
struct StatusNotice: Equatable {
    enum Kind: Equatable {
        /// The app on disk is not the one running: a Homebrew upgrade swapped the bundle.
        case restartAfterUpdate
        /// The event socket could not be bound, so no session can reach the island.
        case eventSocketFailed
    }

    let kind: Kind
    /// Why, in a short phrase. Nil when the title says it all.
    var detail: String?

    static let restartAfterUpdate = StatusNotice(kind: .restartAfterUpdate, detail: nil)

    static func eventSocketFailed(reason: String) -> StatusNotice {
        StatusNotice(kind: .eventSocketFailed, detail: reason)
    }

    var title: String {
        switch kind {
        case .restartAfterUpdate: "Bellhop was updated · Restart to finish"
        case .eventSocketFailed: "Bellhop can't receive session events"
        }
    }

    var button: (label: String, action: NoticeAction) {
        switch kind {
        case .restartAfterUpdate: ("Restart", .restart)
        case .eventSocketFailed: ("Try Again", .retrySocket)
        }
    }

    /// What to say when `EventServer.start()` threw. Never includes a path or the raw error text.
    static func socketReason(_ error: Error) -> String {
        guard let failure = error as? EventServer.Failure else { return "Something is wrong with the socket." }
        switch failure.code {
        case EADDRINUSE: return "Another copy may be running."
        case EACCES, EPERM: return "Bellhop can't write to its support folder."
        case ENOENT: return "Bellhop's support folder is missing."
        case ENAMETOOLONG: return "The socket's path is too long."
        default: return "The \(failure.call) call failed (error \(failure.code))."
        }
    }
}

/// What a notice's button does. A target of the island, so the mouse, the keyboard and VoiceOver reach it alike.
enum NoticeAction: Hashable {
    case restart
    case retrySocket
}

/// The notices showing now: one per kind, in the order they arrived.
struct StatusNotices: Equatable {
    private(set) var items: [StatusNotice] = []

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    func contains(_ kind: StatusNotice.Kind) -> Bool { items.contains { $0.kind == kind } }

    /// Adds the notice, or updates the one of its kind in place. True when it is new, which is
    /// the only time the island announces it.
    @discardableResult
    mutating func raise(_ notice: StatusNotice) -> Bool {
        if let at = items.firstIndex(where: { $0.kind == notice.kind }) {
            items[at] = notice
            return false
        }
        items.append(notice)
        return true
    }

    mutating func clear(_ kind: StatusNotice.Kind) {
        items.removeAll { $0.kind == kind }
    }

    /// The buttons, top to bottom: the keyboard's rows.
    var targets: [IslandTarget] { items.map { .notice($0.button.action) } }
}

// MARK: - Update check

/// The version a bundle's Info.plist declares.
struct BundleVersion: Equatable {
    let short: String
    let build: String

    /// The running app's own version, or nil when it is not a bundle (a bare `swift run` binary).
    static func running(_ bundle: Bundle = .main) -> BundleVersion? {
        make(bundle.infoDictionary)
    }

    /// The version in the Info.plist at `bundleURL/Contents`, or nil if it is missing or unreadable.
    static func onDisk(bundleURL: URL) -> BundleVersion? {
        let plist = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return nil }
        return make(object as? [String: Any])
    }

    private static func make(_ info: [String: Any]?) -> BundleVersion? {
        guard let short = info?["CFBundleShortVersionString"] as? String, !short.isEmpty,
              let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return nil }
        return BundleVersion(short: short, build: build)
    }
}

/// Notices a Homebrew upgrade: it replaces the bundle while the old process keeps running.
struct UpdateWatch {
    /// How often the app's timer asks (seconds). Opening the island asks as well.
    static let pollInterval: TimeInterval = 300

    let running: BundleVersion
    /// Reads the bundle on disk. Tests replace it; nil means it is gone or unreadable.
    let readDisk: () -> BundleVersion?

    /// Whether the app on disk differs from this process. A bundle that is gone shows nothing.
    func needsRestart() -> Bool {
        guard let disk = readDisk() else { return false }
        return disk != running
    }

    /// The watch for this process, or nil when it is not running from a bundle.
    static func live(bundle: Bundle = .main) -> UpdateWatch? {
        guard let running = BundleVersion.running(bundle) else { return nil }
        let url = bundle.bundleURL
        return UpdateWatch(running: running, readDisk: { BundleVersion.onDisk(bundleURL: url) })
    }
}

// MARK: - Restart

/// What to run to start the new copy: a program and its arguments, never a shell line with data in it.
struct RelaunchCommand: Equatable {
    let executable: String
    let arguments: [String]
}

/// Relaunches the app from its bundle on disk after an update. Spawning and quitting are seams, so
/// a test never starts a process or ends the run.
struct AppRelauncher {
    /// Waits (up to five seconds) for the old process to exit, then opens a new instance. `-n`
    /// because the old copy is still registered with Launch Services while it quits; the new copy
    /// quits itself if the old one is still alive, which the wait prevents.
    static let script = """
        i=0
        while kill -0 "$1" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        exec /usr/bin/open -n "$2"
        """

    static func command(bundleURL: URL, waitingFor pid: Int32) -> RelaunchCommand {
        RelaunchCommand(executable: "/bin/sh",
                        arguments: ["-c", script, "bellhop-relaunch", String(pid), bundleURL.path])
    }

    let bundleURL: URL
    let pid: Int32
    /// Starts the command detached. Throws when it could not be started.
    var spawn: (RelaunchCommand) throws -> Void
    var terminate: () -> Void

    /// Starts the new copy, then quits. If it could not be started the app stays, so the user keeps
    /// a working Bellhop and the notice.
    @discardableResult
    func restart() -> Bool {
        do {
            try spawn(Self.command(bundleURL: bundleURL, waitingFor: pid))
        } catch {
            NSLog("Bellhop: could not start the updated copy: \(error)")
            return false
        }
        terminate()
        return true
    }

    /// The real one: a detached child with its own small environment (`open` needs none of ours)
    /// and no inherited pipes, so it outlives this process.
    static func live(bundleURL: URL = Bundle.main.bundleURL) -> AppRelauncher {
        AppRelauncher(
            bundleURL: bundleURL, pid: ProcessInfo.processInfo.processIdentifier,
            spawn: { command in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: command.executable)
                process.arguments = command.arguments
                process.environment = ["PATH": "/usr/bin:/bin"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
            },
            terminate: { NSApp.terminate(nil) })
    }
}

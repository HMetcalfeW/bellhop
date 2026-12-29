import AppKit
import Foundation

// Notices are what the island says about Bellhop itself. A notice is never a session. It is not in the
// store or a count, and it is not a jump row or a number key's target. Rows and their collapsed marks
// use Theme greys.

/// One thing Bellhop needs the user to know or do.
struct StatusNotice: Equatable {
    enum Kind: Equatable {
        /// The app on disk is not the one running: a Homebrew upgrade swapped the bundle.
        case restartAfterUpdate
        /// The event socket could not be bound, so no session can reach the island.
        case eventSocketFailed
        case externalSocketFailed
        /// Bellhop's own updater has something to say, one row for the whole update. The stage changes in place.
        case appUpdate
    }

    enum UpdateStage: Equatable {
        case available(UpdateOffer)
        case working(UpdateStep, String)
        case failed
    }

    enum UpdateStep: Equatable {
        case downloading, preparing, installing

        var verb: String {
            switch self {
            case .downloading: "Downloading"
            case .preparing: "Preparing"
            case .installing: "Installing"
            }
        }
    }

    let kind: Kind
    /// Why, in a short phrase. Nil when the title says it all.
    var detail: String?
    /// The bundle on disk is not newer than this process (a downgrade, or a version that cannot be ordered).
    var isDifferentVersion = false
    /// Set for `appUpdate` only.
    var update: UpdateStage?

    static let restartAfterUpdate = StatusNotice(kind: .restartAfterUpdate, detail: nil)
    static let restartAfterDifferentVersion = StatusNotice(kind: .restartAfterUpdate, detail: nil, isDifferentVersion: true)

    static func eventSocketFailed(reason: String) -> StatusNotice {
        StatusNotice(kind: .eventSocketFailed, detail: reason)
    }

    static func externalSocketFailed(reason: String) -> StatusNotice {
        StatusNotice(kind: .externalSocketFailed, detail: reason)
    }

    /// Nil when idle, checking or up to date, so a check the user asked for leaves no row behind.
    static func appUpdate(for phase: UpdatePhase) -> StatusNotice? {
        func make(_ stage: UpdateStage, detail: String? = nil) -> StatusNotice {
            StatusNotice(kind: .appUpdate, detail: detail, update: stage)
        }
        switch phase {
        case .idle, .checking, .upToDate: return nil
        case .available(let offer): return make(.available(offer), detail: UpdateOffer.restartDetail)
        case .downloading(let version, let fraction):
            return make(.working(.downloading, version), detail: UpdatePhase.percentage(fraction))
        case .preparing(let version, let fraction):
            return make(.working(.preparing, version), detail: UpdatePhase.percentage(fraction))
        case .installing(let version): return make(.working(.installing, version))
        case .failed(let failure): return make(.failed, detail: failure.sentence)
        }
    }

    var title: String {
        switch kind {
        case .restartAfterUpdate:
            isDifferentVersion ? "A different version of Bellhop was installed · Restart to finish"
                               : "Bellhop was updated · Restart to finish"
        case .eventSocketFailed: "Bellhop can't receive session events"
        case .externalSocketFailed: "Bellhop can't receive external signals"
        case .appUpdate:
            switch update {
            case .available(let offer): offer.availabilityLabel
            case .working(let step, let version): "\(step.verb) Bellhop \(version)…"
            case .failed, nil: "Bellhop couldn't update"
            }
        }
    }

    /// The button, or nil for a row with nothing to click: an update in progress.
    var button: (label: String, action: NoticeAction)? {
        switch kind {
        case .restartAfterUpdate: return ("Restart", .restart)
        case .eventSocketFailed: return ("Try Again", .retrySocket)
        case .externalSocketFailed: return ("Try Again", .retryExternalSocket)
        case .appUpdate:
            switch update {
            case .available(let offer): return ("Update & Restart", .update(.install(offer)))
            case .failed: return ("Try Again", .update(.check))
            case .working, nil: return nil
            }
        }
    }

    /// What VoiceOver says for the button, with the context the visible label leaves out.
    var buttonAccessibilityLabel: String {
        switch kind {
        case .restartAfterUpdate: "Restart Bellhop to finish updating"
        case .eventSocketFailed: "Try again to receive session events"
        case .externalSocketFailed: "Try again to receive external signals"
        case .appUpdate:
            switch update {
            case .available(let offer): offer.accessibilityLabel
            case .failed, .working, nil: "Check for Bellhop updates again"
            }
        }
    }

    /// Never includes a path or the raw error text. `start()` unlinks the old socket first, so a second running
    /// copy is not what fails here.
    static func socketReason(_ error: Error) -> String {
        let code: Int32
        if let failure = error as? EventServer.Failure {
            code = failure.code
        } else if let failure = error as? ExternalEventServer.Failure {
            code = failure.code
        } else {
            return "Bellhop couldn't create its socket."
        }
        switch code {
        case EACCES, EPERM: return "No permission to create Bellhop's socket."
        case ENOENT, ENOTDIR, EROFS, ENAMETOOLONG, ENOSPC, EDQUOT:
            return "Bellhop's support folder isn't writable."
        default: return "Bellhop couldn't create its socket (error \(code))."
        }
    }
}

/// What a notice's button does. A target of the island, so the mouse, the keyboard and VoiceOver reach it alike.
enum NoticeAction: Hashable {
    case restart
    case retrySocket
    case retryExternalSocket
    case update(UpdateIntent)
}

/// The notices showing now: one per kind, in the order they arrived.
struct StatusNotices: Equatable {
    private(set) var items: [StatusNotice] = []

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var pendingUpdate: UpdateOffer? {
        guard case .available(let offer) = items.first(where: { $0.kind == .appUpdate })?.update else { return nil }
        return offer
    }
    var showsNoticeMark: Bool {
        pendingUpdate == nil ? !isEmpty : items.contains { $0.kind != .appUpdate }
    }

    func contains(_ kind: StatusNotice.Kind) -> Bool { items.contains { $0.kind == kind } }

    /// True when the notice is new, which is the only time the island announces it.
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

    /// The buttons, top to bottom: the keyboard's rows. A notice with no button is not a target.
    var targets: [IslandTarget] { items.compactMap { $0.button.map { .notice($0.action) } } }
}

// MARK: - Update check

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

    /// Compares dotted numbers numerically, then the build. Anything that cannot be ordered is not newer.
    func isNewer(than other: BundleVersion) -> Bool {
        let order = Self.compare(Self.numbers(short), Self.numbers(other.short))
        return order != 0 ? order > 0 : Self.compare(Self.numbers(build), Self.numbers(other.build)) > 0
    }

    /// -1, 0 or 1, padding the shorter list with zeros.
    private static func compare(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// The leading digits of each dot-separated part: "0.10.0-beta" is [0, 10, 0].
    private static func numbers(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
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

    /// None when the disk copy is the same or gone. A downgrade or unorderable version is "different".
    func notice() -> StatusNotice? {
        guard let disk = readDisk(), disk != running else { return nil }
        return disk.isNewer(than: running) ? .restartAfterUpdate : .restartAfterDifferentVersion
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

/// Relaunches from the bundle on disk. Spawn and quit are seams, so a test does neither.
struct AppRelauncher {
    /// Waits up to five seconds for the old process to exit, then opens a new instance (`-n`, since Launch
    /// Services still has the old one). $1 old pid, $2 bundle, $3 opener, $4 polls, $5 seconds between them, so a
    /// test can fake the opener and shorten the wait. `--relaunched` tells the new copy which process to wait for
    /// if this wait ran out.
    static let script = """
        i=0
        while kill -0 "$1" 2>/dev/null && [ "$i" -lt "$4" ]; do sleep "$5"; i=$((i + 1)); done
        exec "$3" -n "$2" --args --relaunched "$1"
        """

    static let defaultOpener = "/usr/bin/open"
    static let defaultPolls = 50
    static let defaultPollSeconds = "0.1"

    static func command(bundleURL: URL, waitingFor pid: Int32, opener: String = defaultOpener,
                        polls: Int = defaultPolls, pollSeconds: String = defaultPollSeconds) -> RelaunchCommand {
        RelaunchCommand(executable: "/bin/sh",
                        arguments: ["-c", script, "bellhop-relaunch", String(pid), bundleURL.path, opener,
                                    String(polls), pollSeconds])
    }

    let bundleURL: URL
    let pid: Int32
    /// Starts the command detached. Throws when it could not be started.
    var spawn: (RelaunchCommand) throws -> Void
    var terminate: () -> Void

    /// Quits only once the relaunch command has started, so a failure to start it keeps the app and its notice.
    /// The command opens the new copy once this process exits, or when its wait runs out.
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

    /// Detached, with a small environment (`open` needs none of ours) and no inherited pipes, so it outlives us.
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

// MARK: - Event socket

enum EventSocket {
    /// After a bind, replays the spool: the hook writes every event there and gives up on a failed send, so
    /// events from while nothing was listening are only there. Replaying is safe to repeat
    /// (`SessionStore.loadSpool`). Returns the failure, if any.
    static func bind(_ start: () throws -> Void, replaying store: SessionStore) -> Error? {
        do {
            try start()
        } catch {
            return error
        }
        store.loadSpool()
        return nil
    }
}

// MARK: - Second copy

/// Keeps two islands from running. A relaunched copy first waits for the one it replaces, so it is not a duplicate.
enum LaunchGuard {
    static let relaunchedFlag = "--relaunched"
    /// How long a relaunched copy waits for the old process before it applies the rule anyway.
    static let waitCap: TimeInterval = 10
    static let pollStep: TimeInterval = 0.1

    static func relaunchedFrom(_ arguments: [String]) -> Int32? {
        guard let at = arguments.firstIndex(of: relaunchedFlag), arguments.indices.contains(at + 1),
              let pid = Int32(arguments[at + 1]), pid > 0 else { return nil }
        return pid
    }

    /// `otherCopies` is asked after any wait, so a copy that just exited no longer counts.
    static func isDuplicate(
        otherCopies: () -> Int, relaunchedFrom pid: Int32?, isAlive: (Int32) -> Bool,
        sleep: (TimeInterval) -> Void, cap: TimeInterval = waitCap, step: TimeInterval = pollStep
    ) -> Bool {
        if let pid {
            var waited: TimeInterval = 0
            while isAlive(pid), waited < cap {
                sleep(step)
                waited += step
            }
        }
        return otherCopies() > 0
    }

    static func processIsAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

import Foundation
import Observation

// In-app updates, the part that does not import Sparkle: the gate that decides whether an updater
// may exist at all, the phases the island shows, and the state machine between them. The Sparkle
// side (SparkleUpdates.swift) only translates callbacks into the events below, so this file runs
// in tests with no window, no network and no framework.
// Not to be confused with `UpdateWatch` (StatusNotices.swift), which notices a bundle replaced on disk.

// MARK: - The gate

/// What an updater needs from the app's own Info.plist. Non-nil only for a release build: the
/// source build never has a feed, so it never has an updater. The three policy keys must also hold
/// their release values: a plist that does not require a signed feed and a signature check before
/// unpacking, or that lets Sparkle download on its own, gets no updater rather than a weaker one.
struct UpdateConfig: Equatable {
    let feedURL: URL
    let publicKey: String

    /// Reads the Info.plist dictionary and nothing else, so a user default (Sparkle itself lets
    /// `SUFeedURL` there override the plist) can never switch updates on.
    static func from(info: [String: Any]?, bundleURL: URL) -> UpdateConfig? {
        guard bundleURL.pathExtension == "app", let info else { return nil }
        guard info["SURequireSignedFeed"] as? Bool == true,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true,
              info["SUAllowsAutomaticUpdates"] as? Bool == false
        else { return nil }
        guard let feed = info["SUFeedURL"] as? String,
              let url = URL(string: feed), url.scheme?.lowercased() == "https", url.host?.isEmpty == false
        else { return nil }
        guard let key = (info["SUPublicEDKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else { return nil }
        return UpdateConfig(feedURL: url, publicKey: key)
    }
}

// MARK: - Phases and failures

enum UpdatePhase: Equatable {
    case idle
    case checking
    case upToDate
    case available(String)
    case downloading(String, fraction: Double?)
    case preparing(String)
    case ready(String)
    case installing(String)
    case failed(UpdateFailure)
}

/// Why an update the user asked for did not happen, as one of four fixed sentences. The error's own
/// text, a URL or a path is never shown (it can name the user's folders); the driver logs the error.
enum UpdateFailure: Equatable {
    case unreachable
    case wrongLocation
    case noPermission
    case other(code: Int)

    static let sparkleDomain = "SUSparkleErrorDomain"

    init(domain: String, code: Int, underlying: [NSError] = []) {
        let sparkle = domain == Self.sparkleDomain
        if domain == NSURLErrorDomain || underlying.contains(where: { $0.domain == NSURLErrorDomain })
            || (sparkle && [1002, 2001].contains(code)) {
            self = .unreachable
        } else if sparkle, [1003, 1005].contains(code) {
            self = .wrongLocation
        } else if sparkle, [4001, 4012].contains(code) {
            self = .noPermission
        } else {
            self = .other(code: code)
        }
    }

    init(_ error: Error) {
        let ns = error as NSError
        self.init(domain: ns.domain, code: ns.code, underlying: Self.chain(of: ns))
    }

    /// The errors below this one, nearest first. Capped, so a cycle cannot loop.
    private static func chain(of error: NSError) -> [NSError] {
        var out: [NSError] = []
        var next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        while let current = next, out.count < 8 {
            out.append(current)
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return out
    }

    var sentence: String {
        switch self {
        case .unreachable: "Couldn't reach GitHub to check for updates."
        case .wrongLocation: "Move Bellhop to your Applications folder to update it."
        case .noPermission: "Bellhop doesn't have permission to replace itself here."
        case .other(let code): "The update couldn't be installed (error \(code))."
        }
    }
}

// MARK: - The seams

/// The user's answer to an update on offer. Install is the only one: there is no skip and no Later,
/// and an offer that is not taken up is simply left unanswered until the session ends.
enum UpdateChoice: Equatable {
    case install
}

/// The updater, as the model sees it.
@MainActor
protocol UpdateEngine: AnyObject {
    func start() throws
    func check()
    var automaticallyChecks: Bool { get set }
}

/// What the Sparkle driver reports, one call per callback. `UpdateModel` is the only real listener.
@MainActor
protocol UpdateEvents: AnyObject {
    func checkStarted()
    func found(version: String, alreadyDownloaded: Bool, reply: @escaping (UpdateChoice) -> Void)
    func notFound(acknowledge: () -> Void)
    func failed(_ failure: UpdateFailure, acknowledge: () -> Void)
    func downloadStarted()
    func expectedLength(_ bytes: UInt64)
    func received(_ bytes: UInt64)
    func extracting()
    func readyToInstall(reply: @escaping (UpdateChoice) -> Void)
    func installing()
    func sessionEnded()
    func focusRequested()
}

// MARK: - The model

/// The phase the island draws, and the one action the user has (`primary`). Nothing moves without a
/// click: Sparkle's reply is held until `primary` answers it.
@MainActor @Observable
final class UpdateModel: UpdateEvents {
    private(set) var phase: UpdatePhase = .idle
    private(set) var automaticChecks: Bool

    @ObservationIgnored private let engine: UpdateEngine
    @ObservationIgnored private var held: ((UpdateChoice) -> Void)?
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var version = ""
    @ObservationIgnored private var expected: UInt64?
    @ObservationIgnored private var receivedBytes: UInt64 = 0

    init(engine: UpdateEngine) {
        self.engine = engine
        automaticChecks = engine.automaticallyChecks
    }

    // MARK: Actions

    /// Check, Update or Restart, whichever the phase offers; anything else does nothing.
    func primary() {
        switch phase {
        case .idle, .upToDate, .failed:
            asked = true
            engine.check()
        case .available(let offered):
            asked = true
            answer(.install)
            begin(downloading: offered)
        case .ready(let offered):
            asked = true
            answer(.install)
            phase = .installing(offered)
        case .checking, .downloading, .preparing, .installing:
            break
        }
    }

    func setAutomaticChecks(_ on: Bool) {
        engine.automaticallyChecks = on
        automaticChecks = on
    }

    // MARK: Events

    func checkStarted() { phase = .checking }

    func found(version: String, alreadyDownloaded: Bool, reply: @escaping (UpdateChoice) -> Void) {
        self.version = version
        held = reply
        phase = alreadyDownloaded ? .ready(version) : .available(version)
    }

    func notFound(acknowledge: () -> Void) {
        acknowledge()
        phase = .upToDate
    }

    func failed(_ failure: UpdateFailure, acknowledge: () -> Void) {
        acknowledge()
        held = nil
        // A check nobody asked for fails quietly: the driver logs it, the island says nothing.
        phase = asked ? .failed(failure) : .idle
    }

    func downloadStarted() { begin(downloading: version) }

    func expectedLength(_ bytes: UInt64) {
        guard case .downloading = phase else { return }
        expected = bytes > 0 ? bytes : nil
        publishDownload()
    }

    func received(_ bytes: UInt64) {
        guard case .downloading = phase else { return }
        receivedBytes += bytes
        publishDownload()
    }

    func extracting() { phase = .preparing(version) }

    func readyToInstall(reply: @escaping (UpdateChoice) -> Void) {
        held = reply
        phase = .ready(version)
    }

    func installing() { phase = .installing(version) }

    func sessionEnded() {
        held = nil
        asked = false
        switch phase {
        case .upToDate, .failed: break
        default: phase = .idle
        }
    }

    func focusRequested() {}

    // MARK: Private

    /// A held reply is answered at most once, and never after the session ended.
    private func answer(_ choice: UpdateChoice) {
        guard let reply = held else { return }
        held = nil
        reply(choice)
    }

    private func begin(downloading offered: String) {
        version = offered
        expected = nil
        receivedBytes = 0
        phase = .downloading(offered, fraction: nil)
    }

    private func publishDownload() {
        let fraction = expected.map { min(1, Double(receivedBytes) / Double($0)) }
        phase = .downloading(version, fraction: fraction)
    }
}

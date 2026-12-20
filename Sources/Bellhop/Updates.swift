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

struct UpdateOffer: Hashable {
    let version: String
    private let id = UUID()

    var availabilityLabel: String { "Bellhop \(version) is available" }
    var accessibilityLabel: String { "Update Bellhop to \(version) and restart" }

    static let symbol = "arrow.down.circle"
    static let restartDetail = "Your sessions keep running while Bellhop restarts."
}

enum UpdateIntent: Hashable {
    case check
    case install(UpdateOffer)
}

enum UpdateStage: Equatable {
    case notDownloaded, downloaded, installing
}

enum UpdatePhase: Equatable {
    case idle
    case checking
    case upToDate
    case available(UpdateOffer)
    case downloading(String, fraction: Double?)
    case preparing(String, fraction: Double? = nil)
    case installing(String)
    case failed(UpdateFailure)

    var intent: UpdateIntent? {
        switch self {
        case .idle, .upToDate, .failed: .check
        case .available(let offer): .install(offer)
        case .checking, .downloading, .preparing, .installing: nil
        }
    }

    var pendingOffer: UpdateOffer? {
        if case .available(let offer) = self { return offer }
        return nil
    }

    static func percentage(_ fraction: Double?) -> String? {
        fraction.map { "\(Int(($0 * 100).rounded()))%" }
    }
}

enum RecoveryPhase: Equatable {
    case unavailable
    case available(RestoreTarget)
    case saving
    case restoring(RestoreTarget)
    case failed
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
    var canCheck: Bool { get }
    func check()
    var automaticallyChecks: Bool { get set }
}

/// What the Sparkle driver reports, one call per callback. `UpdateModel` is the only real listener.
@MainActor
protocol UpdateEvents: AnyObject {
    func checkStarted()
    func found(version: String, build: String, stage: UpdateStage, reply: @escaping (UpdateChoice) -> Void)
    func notFound(acknowledge: () -> Void)
    func failed(_ failure: UpdateFailure, acknowledge: () -> Void)
    func downloadStarted()
    func expectedLength(_ bytes: UInt64)
    func received(_ bytes: UInt64)
    func extracting()
    func extracted(_ fraction: Double)
    func readyToInstall(reply: @escaping (UpdateChoice) -> Void)
    func installing()
    func installed(acknowledge: () -> Void)
    func sessionEnded()
    func focusRequested()
}

// MARK: - The model

/// Keeps Sparkle's replies tied to the offer the user saw and accepted.
@MainActor @Observable
final class UpdateModel: UpdateEvents {
    private struct HeldOffer {
        let build: String
        let stage: UpdateStage
        let reply: (UpdateChoice) -> Void
    }

    private(set) var phase: UpdatePhase = .idle
    private(set) var automaticChecks: Bool

    @ObservationIgnored private let engine: UpdateEngine
    @ObservationIgnored private let recovery: UpdateRecovery?
    @ObservationIgnored private let restart: @MainActor @Sendable () -> Bool
    @ObservationIgnored private let quitApp: @MainActor @Sendable () -> Void
    private var recoveryStatus: RecoveryPhase = .unavailable
    @ObservationIgnored private var recoveryLookup: UUID?
    @ObservationIgnored private var restoreRequest: UUID?
    @ObservationIgnored private var restoreSpawned: Bool?
    @ObservationIgnored private var held: HeldOffer?
    @ObservationIgnored private var pendingBackup: UpdateOffer?
    @ObservationIgnored private var awaitingInstallation: UpdateOffer?
    @ObservationIgnored private var requestedCheck = false
    @ObservationIgnored private var receivingDownload = false
    @ObservationIgnored private var expected: UInt64?
    @ObservationIgnored private var receivedBytes: UInt64 = 0

    init(engine: UpdateEngine, recovery: UpdateRecovery? = nil,
         restart: @escaping @MainActor @Sendable () -> Bool = { false },
         terminate: @escaping @MainActor @Sendable () -> Void = {}) {
        self.engine = engine
        self.recovery = recovery
        self.restart = restart
        quitApp = terminate
        automaticChecks = engine.automaticallyChecks
    }

    var recoveryPhase: RecoveryPhase {
        if recoveryBusy { return recoveryStatus }
        return permitsRestore ? recoveryStatus : .unavailable
    }

    private var recoveryBusy: Bool {
        switch recoveryStatus {
        case .saving, .restoring: true
        case .unavailable, .available, .failed: false
        }
    }

    private var permitsRestore: Bool {
        switch phase {
        case .idle, .upToDate, .failed: true
        case .available: held.map { $0.stage != .installing } ?? false
        case .checking, .downloading, .preparing, .installing: false
        }
    }

    func refreshRecovery() {
        guard let recovery, !recoveryBusy else { return }
        let lookup = UUID()
        recoveryLookup = lookup
        Task { [weak self] in
            guard self?.recoveryLookup == lookup else { return }
            let target = await recovery.previous()
            guard let self, self.recoveryLookup == lookup else { return }
            self.recoveryLookup = nil
            self.recoveryStatus = target.map(RecoveryPhase.available) ?? .unavailable
        }
    }

    func restore(_ target: RestoreTarget) {
        guard let recovery, recoveryPhase == .available(target) else { return }
        let request = UUID()
        restoreRequest = request
        restoreSpawned = nil
        recoveryLookup = nil
        recoveryStatus = .restoring(target)
        Task { [weak self] in
            guard self?.restoreRequest == request, self?.permitsRestore == true else {
                self?.finishRestore(request, restored: false)
                return
            }
            let restored = await recovery.restore(target) { [weak self] in
                guard let self, self.restoreRequest == request, self.recoveryStatus == .restoring(target),
                      self.permitsRestore, self.restoreSpawned == nil else { return false }
                self.restoreSpawned = false
                let spawned = self.restart()
                self.restoreSpawned = spawned
                return spawned
            }
            self?.finishRestore(request, restored: restored)
        }
    }

    private func finishRestore(_ request: UUID, restored: Bool) {
        guard restoreRequest == request else { return }
        restoreRequest = nil
        if restored, restoreSpawned == true {
            quitApp()
        } else {
            recoveryStatus = .failed
        }
    }

    func perform(_ intent: UpdateIntent) {
        guard !recoveryBusy, phase.intent == intent else { return }
        switch intent {
        case .check:
            guard engine.canCheck else { return }
            clearSession()
            requestedCheck = true
            phase = .checking
            if recoveryStatus == .failed {
                recoveryStatus = .unavailable
                if recoveryLookup == nil { refreshRecovery() }
            }
            engine.check()
        case .install(let offer):
            guard let held else { return }
            clearSession()
            switch held.stage {
            case .notDownloaded:
                phase = .downloading(offer.version, fraction: nil)
            case .downloaded:
                phase = .preparing(offer.version)
            case .installing:
                phase = .installing(offer.version)
            }
            if let recovery {
                saveAndForward(offer, held: held, recovery: recovery)
            } else {
                forward(offer, held: held)
            }
        }
    }

    private func saveAndForward(_ offer: UpdateOffer, held: HeldOffer, recovery: UpdateRecovery) {
        let restoreFailed = recoveryStatus == .failed
        let previousStatus: RecoveryPhase = restoreFailed ? .unavailable : recoveryStatus
        let needsLookup = restoreFailed || recoveryLookup != nil
        recoveryLookup = nil
        pendingBackup = offer
        recoveryStatus = .saving
        Task { [weak self] in
            if self?.pendingBackup == offer { _ = await recovery.save(held.build) }
            guard let self else { return }
            let shouldForward = self.pendingBackup == offer
            self.pendingBackup = nil
            // A pending copy for the offered build leaves the previous slot usable.
            self.recoveryStatus = previousStatus
            if needsLookup { self.refreshRecovery() }
            if shouldForward { self.forward(offer, held: held) }
        }
    }

    private func forward(_ offer: UpdateOffer, held: HeldOffer) {
        if held.stage != .installing { awaitingInstallation = offer }
        // Sparkle can call back through the driver while handling a reply.
        held.reply(.install)
    }

    func setAutomaticChecks(_ on: Bool) {
        engine.automaticallyChecks = on
        automaticChecks = on
    }

    func checkStarted() {
        guard phase == .checking || phase.intent == .check else { return }
        requestedCheck = true
        phase = .checking
    }

    func found(version: String, build: String = "", stage: UpdateStage, reply: @escaping (UpdateChoice) -> Void) {
        let requested = requestedCheck
        clearSession()
        requestedCheck = requested
        held = HeldOffer(build: build, stage: stage, reply: reply)
        phase = .available(UpdateOffer(version: version))
    }

    func notFound(acknowledge: () -> Void) {
        clearSession()
        phase = .upToDate
        acknowledge()
    }

    func failed(_ failure: UpdateFailure, acknowledge: () -> Void) {
        let report: Bool
        switch phase {
        case .downloading, .preparing, .installing: report = true
        default: report = requestedCheck
        }
        clearSession()
        phase = report ? .failed(failure) : .idle
        acknowledge()
    }

    func downloadStarted() {
        guard awaitingInstallation != nil, case .downloading = phase else { return }
        receivingDownload = true
    }

    func expectedLength(_ bytes: UInt64) {
        guard receivingDownload, case .downloading(let version, _) = phase else { return }
        expected = bytes > 0 ? bytes : nil
        publishDownload(version)
    }

    func received(_ bytes: UInt64) {
        guard receivingDownload, case .downloading(let version, _) = phase else { return }
        let (total, overflow) = receivedBytes.addingReportingOverflow(bytes)
        receivedBytes = overflow ? .max : total
        publishDownload(version)
    }

    func extracting() {
        guard let offer = awaitingInstallation, case .downloading = phase else { return }
        receivingDownload = false
        phase = .preparing(offer.version)
    }

    func extracted(_ fraction: Double) {
        guard let offer = awaitingInstallation, case .preparing = phase, fraction.isFinite else { return }
        phase = .preparing(offer.version, fraction: min(1, max(0, fraction)))
    }

    func readyToInstall(reply: @escaping (UpdateChoice) -> Void) {
        guard beginInstallation() else { return }
        reply(.install)
    }

    func installing() {
        // Sparkle can proceed directly if the app has already quit during preparation.
        _ = beginInstallation()
    }

    func installed(acknowledge: () -> Void) {
        if case .installing = phase { sessionEnded() }
        acknowledge()
    }

    func sessionEnded() {
        clearSession()
        switch phase {
        case .upToDate, .failed: break
        default: phase = .idle
        }
    }

    func focusRequested() {}

    private func clearSession() {
        held = nil
        pendingBackup = nil
        awaitingInstallation = nil
        requestedCheck = false
        receivingDownload = false
        expected = nil
        receivedBytes = 0
    }

    private func beginInstallation() -> Bool {
        guard let offer = awaitingInstallation else { return false }
        // Sparkle serializes its sessions and may omit extraction callbacks on the way to ready.
        switch phase {
        case .downloading, .preparing:
            clearSession()
            phase = .installing(offer.version)
            return true
        default: return false
        }
    }

    private func publishDownload(_ version: String) {
        let fraction = expected.map { min(1, Double(receivedBytes) / Double($0)) }
        phase = .downloading(version, fraction: fraction)
    }
}

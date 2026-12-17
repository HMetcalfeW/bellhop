import Foundation
import Sparkle

// The Sparkle side of in-app updates, and the only file that imports it. The driver draws nothing:
// Sparkle's own windows are never shown. Each callback becomes one `UpdateEvents` call,
// and the island draws from `UpdateModel`.
//
// Environment: Sparkle starts its own helpers (`Autoupdate`, `Updater.app`) as launchd jobs, which
// do not inherit Bellhop's environment, and Bellhop passes them nothing (the AGENTS.md environment
// rule; read in Sparkle 2.10.1's SUInstallerLauncher.m).

/// A stateless `SPUUserDriver`. `events` is weak: the island's owner keeps the model alive.
@MainActor
final class IslandUserDriver: NSObject, SPUUserDriver {
    weak var events: UpdateEvents?

    init(events: UpdateEvents? = nil) {
        self.events = events
    }

    // Not expected: SUEnableAutomaticChecks in the Info.plist means Sparkle never asks.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        events?.checkStarted()
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // Sparkle forbids an install reply for an information-only item (it only has a link, no
        // archive), so it is answered with a dismissal and never offered.
        guard !appcastItem.isInformationOnlyUpdate else {
            reply(.dismiss)
            events?.notFound(acknowledge: {})
            return
        }
        // Never `.skip`: the model only ever chooses to install or to leave it.
        events?.found(version: appcastItem.displayVersionString,
                      alreadyDownloaded: state.stage != .notDownloaded) { choice in
            reply(Self.choice(choice))
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        events?.notFound(acknowledge: acknowledgement)
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        // The full error stays in the log; the island only ever gets one of four sentences.
        NSLog("Bellhop: updater error: \(error)")
        events?.failed(UpdateFailure(error), acknowledge: acknowledgement)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        events?.downloadStarted()
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        events?.expectedLength(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        events?.received(length)
    }

    func showDownloadDidStartExtractingUpdate() {
        events?.extracting()
    }

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        events?.readyToInstall { choice in reply(Self.choice(choice)) }
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        events?.installing()
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        events?.focusRequested()
    }

    func dismissUpdateInstallation() {
        events?.sessionEnded()
    }

    private static func choice(_ choice: UpdateChoice) -> SPUUserUpdateChoice {
        switch choice {
        case .install: .install
        }
    }
}

/// One `SPUUpdater` for the running app. It never sets `automaticallyDownloadsUpdates`: nothing is
/// downloaded before the user's first click.
@MainActor
final class SparkleEngine: UpdateEngine {
    private let updater: SPUUpdater

    init(driver: IslandUserDriver, bundle: Bundle = .main) {
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: nil)
    }

    func start() throws {
        try updater.start()
    }

    func check() {
        updater.checkForUpdates()
    }

    var automaticallyChecks: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }
}

@MainActor
enum Updates {
    /// The updater for this app, or nil: no updater exists unless the bundle's own Info.plist carries
    /// `SUFeedURL` and `SUPublicEDKey` and the process runs from an `.app` (`UpdateConfig`). A source
    /// build has no feed, so nothing here is ever constructed for it.
    /// `makeEngine` is the test seam: a test passes a fake, so no `SPUUpdater` is ever created there.
    static func live(
        bundle: Bundle = .main,
        makeEngine: @MainActor (IslandUserDriver, Bundle) -> UpdateEngine = { SparkleEngine(driver: $0, bundle: $1) }
    ) -> UpdateModel? {
        guard UpdateConfig.from(info: bundle.infoDictionary, bundleURL: bundle.bundleURL) != nil else { return nil }
        let driver = IslandUserDriver()
        let engine = makeEngine(driver, bundle)
        let model = UpdateModel(engine: engine)
        driver.events = model
        do {
            try engine.start()
        } catch {
            NSLog("Bellhop: updater did not start: \(error)")
            return nil
        }
        return model
    }
}

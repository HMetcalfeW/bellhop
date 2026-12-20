import Foundation
import Sparkle
import Testing
@testable import Bellhop

// The Sparkle driver draws nothing and keeps no state: each callback is one event. These tests call
// the callbacks directly with Sparkle's own value types, so no updater is created and nothing is
// downloaded.

// MARK: - Sparkle's value types, built without a private initialiser

/// Stands in for `SPUUserUpdateState` when archived under its name, so Sparkle's own `init(coder:)`
/// builds the real thing (its initialiser is private).
@objc(BellhopTestUpdateStateStandIn)
private final class StateStandIn: NSObject, NSSecureCoding {
    static let supportsSecureCoding = true
    let stage: SPUUserUpdateStage
    let userInitiated: Bool

    init(stage: SPUUserUpdateStage, userInitiated: Bool) {
        self.stage = stage
        self.userInitiated = userInitiated
    }

    required init?(coder: NSCoder) { nil }

    func encode(with coder: NSCoder) {
        coder.encode(stage.rawValue, forKey: "SPUUserUpdateStateStage")
        coder.encode(userInitiated, forKey: "SPUUserUpdateStateUserInitiated")
    }
}

private func updateState(_ stage: SPUUserUpdateStage, userInitiated: Bool = false) throws -> SPUUserUpdateState {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.setClassName("SPUUserUpdateState", for: StateStandIn.self)
    archiver.encode(StateStandIn(stage: stage, userInitiated: userInitiated), forKey: NSKeyedArchiveRootObjectKey)
    archiver.finishEncoding()
    return try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: SPUUserUpdateState.self, from: archiver.encodedData))
}

/// An appcast item with the version strings a feed item has (through the runtime, because Sparkle's
/// public dictionary initialiser is deprecated).
private func appcastItem(short: String?, build: String = "4", informationOnly: Bool = false) throws -> SUAppcastItem {
    var dict: [String: Any] = ["title": "Bellhop", "sparkle:version": build]
    if informationOnly {
        // An item with a link and no archive is how a feed says "read this, there is nothing to install".
        dict["link"] = "https://example.invalid/bellhop-notes"
    } else {
        dict["enclosure"] = ["url": "https://example.invalid/Bellhop-0.3.1-4.zip", "length": "100", "type": "application/octet-stream"]
    }
    dict["sparkle:shortVersionString"] = short
    let cls: NSObject.Type = try #require(NSClassFromString("SUAppcastItem") as? NSObject.Type)
    let allocated = try #require(cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject)
    let item = allocated.perform(NSSelectorFromString("initWithDictionary:"), with: dict)?.takeUnretainedValue()
    return try #require(item as? SUAppcastItem)
}

// MARK: - A recorder for the events

@MainActor
private final class RecordingEvents: UpdateEvents {
    private(set) var log: [String] = []
    private(set) var replies: [(UpdateChoice) -> Void] = []
    private(set) var failures: [UpdateFailure] = []
    var acknowledgeEvents = false

    func checkStarted() { log.append("checkStarted") }

    func found(version: String, build: String, stage: UpdateStage, reply: @escaping (UpdateChoice) -> Void) {
        log.append("found \(version) build=\(build) stage=\(stage)")
        replies.append(reply)
    }

    func notFound(acknowledge: () -> Void) {
        log.append("notFound")
        if acknowledgeEvents { acknowledge() }
    }

    func failed(_ failure: UpdateFailure, acknowledge: () -> Void) {
        log.append("failed")
        failures.append(failure)
        if acknowledgeEvents { acknowledge() }
    }

    func downloadStarted() { log.append("downloadStarted") }
    func expectedLength(_ bytes: UInt64) { log.append("expectedLength \(bytes)") }
    func received(_ bytes: UInt64) { log.append("received \(bytes)") }
    func extracting() { log.append("extracting") }
    func extracted(_ fraction: Double) { log.append("extracted \(fraction)") }

    func readyToInstall(reply: @escaping (UpdateChoice) -> Void) {
        log.append("readyToInstall")
        replies.append(reply)
    }

    func installing() { log.append("installing") }
    func installed(acknowledge: () -> Void) {
        log.append("installed")
        if acknowledgeEvents { acknowledge() }
    }
    func sessionEnded() { log.append("sessionEnded") }
    func focusRequested() { log.append("focusRequested") }
}

// MARK: - Tests

@MainActor @Suite struct SparkleDriverTests {
    private let events = RecordingEvents()
    private let driver = IslandUserDriver()

    init() { driver.events = events }

    private struct Rejection: Error {}

    @Test func eachCallbackSendsItsOneEvent() throws {
        var acknowledged = 0
        let item = try appcastItem(short: "0.3.1")
        events.acknowledgeEvents = true

        driver.showUserInitiatedUpdateCheck(cancellation: {})
        driver.showUpdateFound(with: item, state: try updateState(.notDownloaded), reply: { _ in })
        driver.showUpdateNotFoundWithError(Rejection(), acknowledgement: { acknowledged += 1 })
        driver.showUpdaterError(Rejection(), acknowledgement: { acknowledged += 1 })
        driver.showDownloadInitiated(cancellation: {})
        driver.showDownloadDidReceiveExpectedContentLength(200)
        driver.showDownloadDidReceiveData(ofLength: 50)
        driver.showDownloadDidStartExtractingUpdate()
        driver.showExtractionReceivedProgress(0.5)
        driver.showReady(toInstallAndRelaunch: { _ in })
        driver.showInstallingUpdate(withApplicationTerminated: false, retryTerminatingApplication: {})
        driver.showUpdateInFocus()
        driver.dismissUpdateInstallation()

        #expect(events.log == [
            "checkStarted", "found 0.3.1 build=4 stage=notDownloaded", "notFound", "failed", "downloadStarted",
            "expectedLength 200", "received 50", "extracting", "extracted 0.5", "readyToInstall", "installing",
            "focusRequested", "sessionEnded",
        ])
        #expect(acknowledged == 2)
    }

    @Test func theFoundOfferCarriesBothTheDisplayVersionAndTheBuild() throws {
        try driver.showUpdateFound(with: appcastItem(short: "0.3.1", build: "4"),
                                   state: updateState(.notDownloaded), reply: { _ in })
        try driver.showUpdateFound(with: appcastItem(short: nil, build: "9"),
                                   state: updateState(.notDownloaded), reply: { _ in })
        #expect(events.log == ["found 0.3.1 build=4 stage=notDownloaded", "found 9 build=9 stage=notDownloaded"])
    }

    @Test func resumedDownloadAndInstallationHaveDistinctStages() throws {
        let item = try appcastItem(short: "0.3.1")
        for stage in [SPUUserUpdateStage.downloaded, .installing] {
            driver.showUpdateFound(with: item, state: try updateState(stage), reply: { _ in })
        }
        driver.showUpdateFound(with: item, state: try updateState(.notDownloaded), reply: { _ in })
        #expect(events.log == ["found 0.3.1 build=4 stage=downloaded", "found 0.3.1 build=4 stage=installing",
                               "found 0.3.1 build=4 stage=notDownloaded"])
    }

    @Test func installMapsToInstallNeverSkip() throws {
        var chosen: [SPUUserUpdateChoice] = []
        let item = try appcastItem(short: "0.3.1")
        driver.showUpdateFound(with: item, state: try updateState(.notDownloaded), reply: { chosen.append($0) })
        driver.showReady(toInstallAndRelaunch: { chosen.append($0) })
        for reply in events.replies { reply(.install) }
        #expect(chosen == [.install, .install])
        #expect(!chosen.contains(.skip))
    }

    @Test func anInformationOnlyItemIsDismissedNeverOfferedOrInstalled() throws {
        let item = try appcastItem(short: "0.3.1", informationOnly: true)
        #expect(item.isInformationOnlyUpdate)
        var chosen: [SPUUserUpdateChoice] = []
        driver.showUpdateFound(with: item, state: try updateState(.notDownloaded), reply: { chosen.append($0) })
        #expect(chosen == [.dismiss])
        #expect(events.log == ["notFound"])
        #expect(events.replies.isEmpty)
        // The ordinary item next to it is still offered.
        #expect(try appcastItem(short: "0.3.1").isInformationOnlyUpdate == false)
    }

    @Test func theUserUpdateStateFixtureIsTheRealClass() throws {
        let state = try updateState(.downloaded, userInitiated: true)
        #expect(state.stage == .downloaded)
        #expect(state.userInitiated)
        #expect(try updateState(.notDownloaded).userInitiated == false)
    }

    @Test func thePermissionRequestIsAnsweredAtOnceWithChecksOnAndNoProfile() {
        var responses: [SUUpdatePermissionResponse] = []
        driver.show(SPUUpdatePermissionRequest(systemProfile: []), reply: { responses.append($0) })
        #expect(responses.count == 1)
        #expect(responses.first?.automaticUpdateChecks == true)
        #expect(responses.first?.sendSystemProfile == false)
        #expect(events.log.isEmpty)
    }

    @Test func anUpdaterErrorIsMappedToTheFixedFailures() {
        let cases: [(Error, UpdateFailure)] = [
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet), .unreachable),
            (NSError(domain: "SUSparkleErrorDomain", code: 1003), .wrongLocation),
            (NSError(domain: "SUSparkleErrorDomain", code: 4012), .noPermission),
            (NSError(domain: "SUSparkleErrorDomain", code: 4005), .other(code: 4005)),
        ]
        for (error, _) in cases { driver.showUpdaterError(error, acknowledgement: {}) }
        #expect(events.failures == cases.map(\.1))
    }

    @Test func theAcknowledgementIsPassedThroughForTheModelToCall() {
        var acknowledged = 0
        driver.showUpdaterError(Rejection(), acknowledgement: { acknowledged += 1 })
        #expect(acknowledged == 0)  // the recorder did not acknowledge
        events.acknowledgeEvents = true
        driver.showUpdaterError(Rejection(), acknowledgement: { acknowledged += 1 })
        #expect(acknowledged == 1)
    }

    @Test func theInstalledCallbackIsForwardedToTheModel() {
        var acknowledged = 0
        events.acknowledgeEvents = true
        driver.showUpdateInstalledAndRelaunched(true, acknowledgement: { acknowledged += 1 })
        #expect(acknowledged == 1)
        #expect(events.log == ["installed"])
    }

    @Test func theIgnoredCallbacksChangeNothing() throws {
        let data = try #require((NSClassFromString("SPUDownloadData") as? NSObject.Type)?.init() as? SPUDownloadData)
        driver.showUpdateReleaseNotes(with: data)
        driver.showUpdateReleaseNotesFailedToDownloadWithError(Rejection())
        #expect(events.log.isEmpty)
        #expect(events.replies.isEmpty)
    }

    @Test func aDriverWithNoListenerStillAnswersThePermissionAndAcknowledgesInstalled() {
        let lonely = IslandUserDriver()
        var acknowledged = 0
        var responses = 0
        lonely.show(SPUUpdatePermissionRequest(systemProfile: []), reply: { _ in responses += 1 })
        lonely.showUpdateInstalledAndRelaunched(false, acknowledgement: { acknowledged += 1 })
        lonely.showUserInitiatedUpdateCheck(cancellation: {})
        #expect(responses == 1)
        #expect(acknowledged == 1)
    }

    // The driver and the real model together: Sparkle's reply is held until the click.
    @Test func throughTheRealModelTheOfferWaitsForTheClick() throws {
        let engine = FakeUpdateEngine()
        let model = UpdateModel(engine: engine)
        driver.events = model
        var chosen: [SPUUserUpdateChoice] = []

        driver.showUpdateFound(with: try appcastItem(short: "0.3.1"), state: try updateState(.notDownloaded),
                               reply: { chosen.append($0) })
        #expect(model.phase.pendingOffer?.version == "0.3.1")
        #expect(chosen.isEmpty)
        model.perform(try #require(model.phase.intent))
        #expect(chosen == [.install])

        driver.showDownloadInitiated(cancellation: {})
        driver.showDownloadDidReceiveExpectedContentLength(100)
        driver.showDownloadDidReceiveData(ofLength: 25)
        #expect(model.phase == .downloading("0.3.1", fraction: 0.25))
        driver.showDownloadDidStartExtractingUpdate()
        driver.showReady(toInstallAndRelaunch: { chosen.append($0) })
        driver.showReady(toInstallAndRelaunch: { chosen.append($0) })
        #expect(chosen == [.install, .install])
        #expect(model.phase == .installing("0.3.1"))
    }

    @Test func throughTheRealModelAnErrorTheUserAskedForIsShownAndAcknowledged() {
        let model = UpdateModel(engine: FakeUpdateEngine())
        driver.events = model
        var acknowledged = 0
        model.perform(.check)
        driver.showUserInitiatedUpdateCheck(cancellation: {})
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005), acknowledgement: { acknowledged += 1 })
        driver.dismissUpdateInstallation()
        #expect(acknowledged == 1)
        #expect(model.phase == .failed(.other(code: 4005)))
    }
}

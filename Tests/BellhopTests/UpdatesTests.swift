import Foundation
import Testing
@testable import Bellhop

// The updater's core: the gate that keeps a source build from ever having one, the failure
// sentences, and the state machine the island draws from. No Sparkle, no window, no network.

// MARK: - Fakes

@MainActor
final class FakeUpdateEngine: UpdateEngine {
    var startError: Error?
    private(set) var started = 0
    private(set) var checks = 0
    var automaticallyChecks = true

    func start() throws {
        started += 1
        if let startError { throw startError }
    }

    func check() { checks += 1 }
}

/// Collects what a held reply was answered with.
@MainActor
final class ReplyLog {
    private(set) var answers: [UpdateChoice] = []
    var reply: (UpdateChoice) -> Void { { [self] in answers.append($0) } }
}

// MARK: - The gate

@Suite struct UpdateConfigTests {
    private static let app = URL(fileURLWithPath: "/Applications/Bellhop.app")
    private static let good: [String: Any] = [
        "SUFeedURL": "https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml",
        "SUPublicEDKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
    ].merging(policy) { $1 }

    /// The three keys the committed plist sets and a config requires.
    private static let policy: [String: Any] = [
        "SURequireSignedFeed": true,
        "SUVerifyUpdateBeforeExtraction": true,
        "SUAllowsAutomaticUpdates": false,
    ]

    @Test func aFeedAndAKeyInAnAppGiveAConfig() throws {
        let config = try #require(UpdateConfig.from(info: Self.good, bundleURL: Self.app))
        #expect(config.feedURL.absoluteString == Self.good["SUFeedURL"] as? String)
        #expect(config.publicKey == Self.good["SUPublicEDKey"] as? String)
    }

    @Test func aSecureSchemeInAnyCaseIsAccepted() {
        var info = Self.good
        info["SUFeedURL"] = "HTTPS://github.com/appcast.xml"
        #expect(UpdateConfig.from(info: info, bundleURL: Self.app) != nil)
    }

    @Test(arguments: [
        ("a source build has no feed", "SUFeedURL", nil as String?),
        ("no key", "SUPublicEDKey", nil),
        ("an empty key", "SUPublicEDKey", ""),
        ("a blank key", "SUPublicEDKey", "  \n"),
        ("an http feed", "SUFeedURL", "http://github.com/appcast.xml"),
        ("a file feed", "SUFeedURL", "file:///tmp/appcast.xml"),
        ("an empty feed", "SUFeedURL", ""),
        ("a feed with no host", "SUFeedURL", "https:///appcast.xml"),
    ])
    func aBrokenPlistGivesNoConfig(why: String, key: String, value: String?) {
        var info = Self.good
        info[key] = value
        #expect(UpdateConfig.from(info: info, bundleURL: Self.app) == nil, Comment(rawValue: why))
    }

    @Test(arguments: ["SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction", "SUAllowsAutomaticUpdates"])
    func aMissingPolicyKeyGivesNoConfig(key: String) {
        var info = Self.good
        info[key] = nil
        #expect(UpdateConfig.from(info: info, bundleURL: Self.app) == nil)
    }

    @Test(arguments: [
        ("SURequireSignedFeed", false as Any),
        ("SURequireSignedFeed", "YES"),
        ("SUVerifyUpdateBeforeExtraction", false),
        ("SUVerifyUpdateBeforeExtraction", "YES"),
        ("SUAllowsAutomaticUpdates", true),
        ("SUAllowsAutomaticUpdates", "NO"),
    ])
    func aWrongPolicyValueGivesNoConfig(key: String, value: Any) {
        var info = Self.good
        info[key] = value
        #expect(UpdateConfig.from(info: info, bundleURL: Self.app) == nil)
    }

    @Test func aFeedOrKeyThatIsNotAStringGivesNoConfig() {
        var info = Self.good
        info["SUFeedURL"] = 7
        #expect(UpdateConfig.from(info: info, bundleURL: Self.app) == nil)
        info = Self.good
        info["SUPublicEDKey"] = Data([1, 2, 3])
        #expect(UpdateConfig.from(info: info, bundleURL: Self.app) == nil)
    }

    @Test(arguments: ["/tmp/.build/debug/Bellhop", "/Applications/Bellhop", "/Applications/Bellhop.app.zip"])
    func aBundleThatIsNotAnAppGivesNoConfig(path: String) {
        #expect(UpdateConfig.from(info: Self.good, bundleURL: URL(fileURLWithPath: path)) == nil)
    }

    @Test func noInfoGivesNoConfig() {
        #expect(UpdateConfig.from(info: nil, bundleURL: Self.app) == nil)
    }

    // The committed plist is what every source build runs with.
    private func repoInfo(_ file: String = #filePath) throws -> [String: Any] {
        let plist = URL(fileURLWithPath: file)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: plist)
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func theCommittedPlistHasNoFeedSoASourceBuildNeverUpdates() throws {
        let info = try repoInfo()
        #expect(info["SUFeedURL"] == nil)
        #expect(UpdateConfig.from(info: info, bundleURL: URL(fileURLWithPath: "/Applications/Bellhop.app")) == nil)
    }

    // Release stamps the feed and the key into this plist; the rest of it must already pass the gate.
    @Test func theCommittedPlistWithAFeedAndAKeyGivesAConfig() throws {
        var info = try repoInfo()
        info["SUFeedURL"] = "https://example.invalid/appcast.xml"
        info["SUPublicEDKey"] = "AAAA="
        #expect(UpdateConfig.from(info: info, bundleURL: URL(fileURLWithPath: "/Applications/Bellhop.app")) != nil)
    }

    @Test func theCommittedPlistHasTheFivePolicyKeys() throws {
        let info = try repoInfo()
        #expect(info["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == false)
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
        #expect(info["SURequireSignedFeed"] as? Bool == true)
        // The number 0, not the boolean false: a boolean would read as 0 too, but is a different plist type.
        let expiry = try #require(info["SUSignedFeedFailureExpirationInterval"] as? NSNumber)
        #expect(expiry.intValue == 0)
        #expect(CFGetTypeID(expiry) == CFNumberGetTypeID())
    }

    // MARK: Updates.live

    private func fixtureApp(_ plist: [String: Any]) throws -> Bundle {
        let app = FileManager.default.temporaryDirectory
            .appendingPathComponent("bellhop-updates-\(UUID().uuidString).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return try #require(Bundle(url: app))
    }

    @MainActor
    @Test func theTestBundleHasNoUpdater() {
        var built = 0
        #expect(Updates.live(makeEngine: { _, _ in built += 1; return FakeUpdateEngine() }) == nil)
        #expect(built == 0)
    }

    @MainActor
    @Test func anAppWhosePlistHasNoFeedNeverBuildsAnEngine() throws {
        let bundle = try fixtureApp(Self.policy.merging(["CFBundleIdentifier": "dev.bellhop.fixture", "SUPublicEDKey": "AAAA="]) { $1 })
        defer { try? FileManager.default.removeItem(at: bundle.bundleURL) }
        var built = 0
        #expect(Updates.live(bundle: bundle, makeEngine: { _, _ in built += 1; return FakeUpdateEngine() }) == nil)
        #expect(built == 0)
    }

    @MainActor
    @Test func anAppWithAFeedAndAKeyBuildsAndStartsOneEngine() throws {
        let bundle = try fixtureApp(Self.policy.merging(["CFBundleIdentifier": "dev.bellhop.fixture", "SUPublicEDKey": "AAAA=",
                                     "SUFeedURL": "https://example.invalid/appcast.xml"]) { $1 })
        defer { try? FileManager.default.removeItem(at: bundle.bundleURL) }
        let engine = FakeUpdateEngine()
        var drivers: [IslandUserDriver] = []
        let model = try #require(Updates.live(bundle: bundle, makeEngine: { driver, _ in drivers.append(driver); return engine }))
        #expect(engine.started == 1)
        #expect(drivers.count == 1)
        #expect(drivers.first?.events === model)
        #expect(model.phase == .idle)
    }

    @MainActor
    @Test func aPlistThatAllowsAutomaticDownloadsBuildsNoEngine() throws {
        let bundle = try fixtureApp(Self.policy.merging([
            "CFBundleIdentifier": "dev.bellhop.fixture", "SUPublicEDKey": "AAAA=",
            "SUFeedURL": "https://example.invalid/appcast.xml", "SUAllowsAutomaticUpdates": true,
        ]) { $1 })
        defer { try? FileManager.default.removeItem(at: bundle.bundleURL) }
        var built = 0
        #expect(Updates.live(bundle: bundle, makeEngine: { _, _ in built += 1; return FakeUpdateEngine() }) == nil)
        #expect(built == 0)
    }

    @MainActor
    @Test func anEngineThatWillNotStartGivesNoUpdater() throws {
        let bundle = try fixtureApp(Self.policy.merging(["CFBundleIdentifier": "dev.bellhop.fixture", "SUPublicEDKey": "AAAA=",
                                     "SUFeedURL": "https://example.invalid/appcast.xml"]) { $1 })
        defer { try? FileManager.default.removeItem(at: bundle.bundleURL) }
        let engine = FakeUpdateEngine()
        engine.startError = NSError(domain: "SUSparkleErrorDomain", code: 1)
        #expect(Updates.live(bundle: bundle, makeEngine: { _, _ in engine }) == nil)
        #expect(engine.started == 1)
    }
}

// MARK: - Failures

@Suite struct UpdateFailureTests {
    private func failure(_ domain: String, _ code: Int, underlying: [NSError] = []) -> UpdateFailure {
        UpdateFailure(domain: domain, code: code, underlying: underlying)
    }

    @Test(arguments: [1002, 2001])
    func sparkleDownloadAndAppcastCodesAreUnreachable(code: Int) {
        #expect(failure("SUSparkleErrorDomain", code) == .unreachable)
    }

    @Test func aNetworkErrorAnywhereInTheChainIsUnreachable() {
        let url = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        #expect(failure(NSURLErrorDomain, NSURLErrorTimedOut) == .unreachable)
        #expect(failure("SUSparkleErrorDomain", 1000, underlying: [url]) == .unreachable)
        let middle = NSError(domain: "Other", code: 1, userInfo: [NSUnderlyingErrorKey: url])
        let top = NSError(domain: "SUSparkleErrorDomain", code: 4005, userInfo: [NSUnderlyingErrorKey: middle])
        #expect(UpdateFailure(top) == .unreachable)
    }

    @Test(arguments: [1003, 1005])
    func runningFromADiskImageOrTranslocatedIsTheWrongLocation(code: Int) {
        #expect(failure("SUSparkleErrorDomain", code) == .wrongLocation)
    }

    @Test(arguments: [4001, 4012])
    func authenticationAndWritePermissionAreNoPermission(code: Int) {
        #expect(failure("SUSparkleErrorDomain", code) == .noPermission)
    }

    @Test func theTwoRejectionsSeenAgainstRealSparkleAreOther() {
        // A bad feed signature: 1000, with 3002 underneath. A tampered or wrongly signed archive: 4005.
        let signature = NSError(domain: "SUSparkleErrorDomain", code: 3002)
        #expect(failure("SUSparkleErrorDomain", 1000, underlying: [signature]) == .other(code: 1000))
        #expect(failure("SUSparkleErrorDomain", 4005) == .other(code: 4005))
    }

    @Test func anErrorBuiltFromAnNSErrorReadsItsDomainCodeAndChain() {
        let signature = NSError(domain: "SUSparkleErrorDomain", code: 3002)
        let error = NSError(domain: "SUSparkleErrorDomain", code: 1000, userInfo: [NSUnderlyingErrorKey: signature])
        #expect(UpdateFailure(error) == .other(code: 1000))
        #expect(UpdateFailure(NSError(domain: "SUSparkleErrorDomain", code: 1003)) == .wrongLocation)
    }

    @Test func aSparkleCodeInAnotherDomainIsNotMapped() {
        // 1003 means "running from a disk image" only in Sparkle's own domain.
        #expect(failure("NSCocoaErrorDomain", 1003) == .other(code: 1003))
        #expect(failure("NSCocoaErrorDomain", 4001) == .other(code: 4001))
    }

    @Test func aVeryDeepChainStillEnds() {
        // userInfo holds values, so a true cycle cannot be built; the walk is capped regardless.
        var error = NSError(domain: "Deep", code: 0)
        for depth in 1...50 { error = NSError(domain: "Deep", code: depth, userInfo: [NSUnderlyingErrorKey: error]) }
        #expect(UpdateFailure(error) == .other(code: 50))
    }

    @Test func eachFailureHasItsFixedSentence() {
        #expect(UpdateFailure.unreachable.sentence == "Couldn't reach GitHub to check for updates.")
        #expect(UpdateFailure.wrongLocation.sentence == "Move Bellhop to your Applications folder to update it.")
        #expect(UpdateFailure.noPermission.sentence == "Bellhop doesn't have permission to replace itself here.")
        #expect(UpdateFailure.other(code: 4005).sentence == "The update couldn't be installed (error 4005).")
    }

    @Test func noSentenceContainsTheErrorsOwnTextAUrlOrAPath() {
        let secret = "/Users/someone/Library/Caches/dev.bellhop.app/Updates/Bellhop.zip"
        let url = "https://example.invalid/Bellhop-9.9.9-99.zip"
        let userInfo: [String: Any] = [
            NSLocalizedDescriptionKey: "Could not write \(secret)",
            NSLocalizedFailureReasonErrorKey: "Failed to fetch \(url)",
            NSURLErrorFailingURLStringErrorKey: url,
            NSFilePathErrorKey: secret,
        ]
        let errors = [
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: userInfo),
            NSError(domain: "SUSparkleErrorDomain", code: 1003, userInfo: userInfo),
            NSError(domain: "SUSparkleErrorDomain", code: 4012, userInfo: userInfo),
            NSError(domain: "SUSparkleErrorDomain", code: 4005, userInfo: userInfo),
            NSError(domain: "Elsewhere", code: 9, userInfo: userInfo),
        ]
        for error in errors {
            let sentence = UpdateFailure(error).sentence
            #expect(!sentence.contains("Users"))
            #expect(!sentence.contains("://"))
            #expect(!sentence.contains("invalid"))
            #expect(!sentence.contains("/"))
            #expect(!sentence.contains(error.localizedDescription))
        }
    }
}

// MARK: - The state machine

@MainActor @Suite struct UpdateModelTests {
    private let engine = FakeUpdateEngine()
    private let replies = ReplyLog()
    private let model: UpdateModel

    init() { model = UpdateModel(engine: engine) }

    private func offer(_ version: String = "0.3.1", downloaded: Bool = false) {
        model.found(version: version, alreadyDownloaded: downloaded, reply: replies.reply)
    }

    // MARK: Every row of the event table

    @Test func aNewModelIsIdleAndReadsTheEnginesSwitch() {
        #expect(model.phase == .idle)
        engine.automaticallyChecks = false
        #expect(UpdateModel(engine: engine).automaticChecks == false)
    }

    @Test func checkStartedIsChecking() {
        model.checkStarted()
        #expect(model.phase == .checking)
    }

    @Test func foundHoldsTheReplyAndOffersTheVersion() {
        offer()
        #expect(model.phase == .available("0.3.1"))
        #expect(replies.answers.isEmpty)
    }

    @Test func foundThatIsAlreadyDownloadedIsReady() {
        offer(downloaded: true)
        #expect(model.phase == .ready("0.3.1"))
        #expect(replies.answers.isEmpty)
    }

    @Test func notFoundIsUpToDateAndAcknowledges() {
        var acknowledged = 0
        model.checkStarted()
        model.notFound { acknowledged += 1 }
        #expect(model.phase == .upToDate)
        #expect(acknowledged == 1)
    }

    @Test func downloadingHasNoFractionUntilTheLengthIsKnown() {
        offer()
        model.primary()
        model.downloadStarted()
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
        model.received(10)
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
        model.expectedLength(100)
        #expect(model.phase == .downloading("0.3.1", fraction: 0.1))
        model.received(40)
        #expect(model.phase == .downloading("0.3.1", fraction: 0.5))
    }

    @Test func theFractionNeverPassesOne() {
        offer()
        model.primary()
        model.downloadStarted()
        model.expectedLength(10)
        model.received(25)
        #expect(model.phase == .downloading("0.3.1", fraction: 1))
    }

    @Test func aZeroLengthLeavesTheFractionUnknown() {
        offer()
        model.primary()
        model.downloadStarted()
        model.expectedLength(0)
        model.received(5)
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
    }

    @Test func aNewDownloadStartsFromZero() {
        offer()
        model.primary()
        model.downloadStarted()
        model.expectedLength(100)
        model.received(90)
        model.downloadStarted()
        model.expectedLength(100)
        #expect(model.phase == .downloading("0.3.1", fraction: 0))
    }

    @Test func downloadProgressOutsideADownloadIsIgnored() {
        model.expectedLength(100)
        model.received(50)
        #expect(model.phase == .idle)
        offer()
        model.received(50)
        #expect(model.phase == .available("0.3.1"))
    }

    @Test func extractingIsPreparing() {
        offer()
        model.primary()
        model.extracting()
        #expect(model.phase == .preparing("0.3.1"))
    }

    @Test func readyToInstallHoldsAReplyAndIsReady() {
        offer()
        model.primary()
        model.extracting()
        let restart = ReplyLog()
        model.readyToInstall(reply: restart.reply)
        #expect(model.phase == .ready("0.3.1"))
        #expect(replies.answers == [.install])  // the offer's reply, answered by Update
        #expect(restart.answers.isEmpty)  // the ready reply is held
    }

    @Test func installingIsInstalling() {
        offer()
        model.primary()
        model.installing()
        #expect(model.phase == .installing("0.3.1"))
    }

    @Test func focusRequestedChangesNothing() {
        offer()
        model.focusRequested()
        #expect(model.phase == .available("0.3.1"))
        #expect(replies.answers.isEmpty)
    }

    // MARK: The full path

    @Test func theWholeUpgradeNeedsTwoClicksAndAnswersEachReplyOnce() {
        var firstAnswers: [UpdateChoice] = []
        var secondAnswers: [UpdateChoice] = []

        model.primary()  // check
        #expect(engine.checks == 1)
        model.checkStarted()
        model.found(version: "0.3.1", alreadyDownloaded: false) { firstAnswers.append($0) }
        #expect(model.phase == .available("0.3.1"))
        #expect(firstAnswers.isEmpty)

        model.primary()  // Update
        #expect(firstAnswers == [.install])
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
        model.downloadStarted()
        model.expectedLength(200)
        model.received(50)
        #expect(model.phase == .downloading("0.3.1", fraction: 0.25))
        model.extracting()
        #expect(model.phase == .preparing("0.3.1"))
        model.readyToInstall { secondAnswers.append($0) }
        #expect(model.phase == .ready("0.3.1"))
        #expect(secondAnswers.isEmpty)

        model.primary()  // Restart
        #expect(secondAnswers == [.install])
        #expect(model.phase == .installing("0.3.1"))
        model.installing()
        model.primary()
        #expect(firstAnswers == [.install])
        #expect(secondAnswers == [.install])
        #expect(engine.checks == 1)
    }

    @Test func aScheduledFindWithNoCheckFirstIsAvailable() {
        offer("0.4.0")
        #expect(model.phase == .available("0.4.0"))
        #expect(engine.checks == 0)
    }

    @Test func anAlreadyDownloadedUpdateIsInstalledOnTheUsersClick() {
        offer(downloaded: true)
        model.primary()
        #expect(replies.answers == [.install])
        #expect(model.phase == .installing("0.3.1"))
    }

    // MARK: Nothing moves without a click

    @Test func nothingIsAnsweredUntilPrimary() {
        offer()
        model.extracting()
        model.focusRequested()
        #expect(replies.answers.isEmpty)
    }

    @Test(arguments: ["checking", "downloading", "preparing", "installing"])
    func primaryDuringTheWorkDoesNothing(name: String) {
        switch name {
        case "checking": model.checkStarted()
        case "downloading": offer(); model.primary(); model.downloadStarted()
        case "preparing": offer(); model.primary(); model.extracting()
        default: offer(); model.primary(); model.installing()
        }
        let before = model.phase
        let answered = replies.answers
        model.primary()
        #expect(model.phase == before)
        #expect(replies.answers == answered)
        #expect(engine.checks == 0)
    }

    @Test func aSecondPrimaryDoesNotAnswerTheReplyAgain() {
        offer()
        model.primary()
        model.primary()
        model.primary()
        #expect(replies.answers == [.install])
    }

    @Test(arguments: ["idle", "upToDate", "failed"])
    func primaryWhenThereIsNothingToInstallChecks(name: String) {
        switch name {
        case "upToDate": model.notFound {}
        case "failed":
            model.primary()
            model.failed(.unreachable) {}
        default: break
        }
        let checks = engine.checks
        model.primary()
        #expect(engine.checks == checks + 1)
        #expect(replies.answers.isEmpty)
    }

    // MARK: Failures

    @Test func aFailureOfASessionTheUserDidNotAskForIsIdleAndAcknowledged() {
        var acknowledged = 0
        model.failed(.unreachable) { acknowledged += 1 }
        #expect(model.phase == .idle)
        #expect(acknowledged == 1)
    }

    @Test func aFailureOfACheckTheUserAskedForIsShown() {
        var acknowledged = 0
        model.primary()
        model.checkStarted()
        model.failed(.unreachable) { acknowledged += 1 }
        #expect(model.phase == .failed(.unreachable))
        #expect(acknowledged == 1)
    }

    @Test func aFailureAfterTheUsersUpdateClickIsShownEvenIfTheOfferWasScheduled() {
        offer()
        model.primary()
        model.downloadStarted()
        model.failed(.other(code: 4005)) {}
        #expect(model.phase == .failed(.other(code: 4005)))
    }

    @Test func aFailureDropsTheHeldReply() {
        offer()
        model.failed(.unreachable) {}
        model.primary()
        #expect(replies.answers.isEmpty)
    }

    @Test func tryAgainAfterAFailureChecks() {
        model.primary()
        model.failed(.unreachable) {}
        model.sessionEnded()
        #expect(model.phase == .failed(.unreachable))
        model.primary()
        #expect(engine.checks == 2)
    }

    @Test func theSessionTheUserAskedForEndsWithTheNextOneUnasked() {
        model.primary()
        model.sessionEnded()
        model.failed(.unreachable) {}
        #expect(model.phase == .idle)
    }

    // MARK: The end of a session

    @Test func sessionEndedKeepsUpToDateAndFailed() {
        model.notFound {}
        model.sessionEnded()
        #expect(model.phase == .upToDate)
        model.primary()
        model.failed(.noPermission) {}
        model.sessionEnded()
        #expect(model.phase == .failed(.noPermission))
    }

    @Test func sessionEndedClearsEverythingElse() {
        let setups: [() -> Void] = [
            { self.model.checkStarted() },
            { self.offer() },
            { self.offer(); self.model.primary(); self.model.downloadStarted() },
            { self.offer(); self.model.primary(); self.model.extracting() },
            { self.offer(downloaded: true) },
            { self.offer(); self.model.primary(); self.model.installing() },
        ]
        for setup in setups {
            setup()
            model.sessionEnded()
            #expect(model.phase == .idle)
        }
    }

    @Test func aReplyIsNeverAnsweredAfterTheSessionEnded() {
        offer()
        model.sessionEnded()
        model.primary()  // idle: this is a check, not an answer
        #expect(replies.answers.isEmpty)
        #expect(engine.checks == 1)
    }

    @Test func aReadyReplyIsNeverAnsweredAfterTheSessionEnded() {
        offer()
        model.primary()
        let restart = ReplyLog()
        model.readyToInstall(reply: restart.reply)
        model.sessionEnded()
        model.primary()
        #expect(restart.answers.isEmpty)
        #expect(replies.answers == [.install])  // the offer's, answered once by Update
    }

    // MARK: The switch

    @Test func theAutomaticChecksSwitchWritesThroughToTheEngine() {
        model.setAutomaticChecks(false)
        #expect(engine.automaticallyChecks == false)
        #expect(model.automaticChecks == false)
        model.setAutomaticChecks(true)
        #expect(engine.automaticallyChecks == true)
        #expect(model.automaticChecks == true)
    }
}

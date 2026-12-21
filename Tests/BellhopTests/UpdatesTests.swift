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
    var canCheck = true
    var didCheck: (() -> Void)?

    func start() throws {
        started += 1
        if let startError { throw startError }
    }

    func check() {
        checks += 1
        didCheck?()
    }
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

    // Release stamps the feed into this plist and uses the committed public key.
    @Test func theCommittedPlistWithAFeedGivesAConfig() throws {
        var info = try repoInfo()
        let publicKey = info["SUPublicEDKey"] as? String
        let decodedKey = publicKey.flatMap { Data(base64Encoded: $0) }
        let key = try #require(decodedKey, "The committed plist needs a Base64 public update key")
        let keyLength = key.count
        let isCanonical = key.base64EncodedString() == publicKey
        let isNonzero = key.contains { $0 != 0 }
        #expect(keyLength == 32)
        #expect(isCanonical)
        #expect(isNonzero)

        info["SUFeedURL"] = "https://example.invalid/appcast.xml"
        let hasConfig = UpdateConfig.from(info: info, bundleURL: Self.app) != nil
        #expect(hasConfig)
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
        let app = TestEnv.temporaryDirectory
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

    @discardableResult
    private func offer(_ version: String = "0.3.1", stage: UpdateStage = .notDownloaded,
                       reply: ((UpdateChoice) -> Void)? = nil) throws -> UpdateIntent {
        model.found(version: version, stage: stage, reply: reply ?? replies.reply)
        #expect(model.phase.pendingOffer?.version == version)
        return try #require(model.phase.intent)
    }

    @Test func newModelIsIdleAndTheSwitchWritesThrough() {
        #expect(model.phase == .idle)
        engine.automaticallyChecks = false
        #expect(UpdateModel(engine: engine).automaticChecks == false)
        model.setAutomaticChecks(false)
        #expect(!engine.automaticallyChecks && !model.automaticChecks)
        model.setAutomaticChecks(true)
        #expect(engine.automaticallyChecks && model.automaticChecks)
    }

    @Test func aCheckStartsOnlyWhenPermittedEvenWithAutomaticChecksOff() {
        model.setAutomaticChecks(false)
        engine.canCheck = false
        model.perform(.check)
        #expect(engine.checks == 0 && model.phase == .idle)
        engine.canCheck = true
        model.perform(.check)
        model.perform(.check)
        #expect(engine.checks == 1 && model.phase == .checking)
    }

    @Test func aPhaseChangeDuringCheckIsNotOverwritten() {
        engine.didCheck = { [model] in
            model.checkStarted()
            model.notFound { #expect(model.phase == .upToDate) }
        }
        model.perform(.check)
        #expect(model.phase == .upToDate)
    }

    @Test(arguments: [false, true])
    func checksAndCallbacksCannotConsentToAnOffer(manual: Bool) throws {
        if manual { model.perform(.check) }
        let intent = try offer()
        model.perform(.check)
        model.checkStarted()
        model.downloadStarted()
        model.extracting()
        model.extracted(0.8)
        model.readyToInstall(reply: replies.reply)
        model.installing()
        model.focusRequested()
        #expect(model.phase.intent == intent)
        #expect(replies.answers.isEmpty)
        #expect(engine.checks == (manual ? 1 : 0))
    }

    @Test func oneClickAnswersTheOfferAndTheReadyReplyOnce() throws {
        let intent = try offer()
        let ready = ReplyLog()
        model.perform(intent)
        model.perform(intent)
        #expect(replies.answers == [.install])
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
        model.downloadStarted()
        model.received(50)
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
        model.expectedLength(200)
        #expect(model.phase == .downloading("0.3.1", fraction: 0.25))
        model.extracting()
        model.extracted(0.6)
        model.extracted(.nan)
        #expect(model.phase == .preparing("0.3.1", fraction: 0.6))
        model.readyToInstall { choice in
            #expect(model.phase == .installing("0.3.1"))
            ready.reply(choice)
            model.readyToInstall(reply: ready.reply)
        }
        model.perform(intent)
        model.perform(.check)
        model.readyToInstall(reply: ready.reply)
        model.downloadStarted()
        model.extracting()
        model.expectedLength(1)
        model.received(100)
        #expect(replies.answers == [.install] && ready.answers == [.install])
        #expect(model.phase == .installing("0.3.1") && engine.checks == 0)
    }

    @Test(arguments: [UpdateStage.notDownloaded, .downloaded, .installing])
    func acceptanceHandlesResumedAndReentrantDriverCallbacks(stage: UpdateStage) throws {
        let ready = ReplyLog()
        let expected: UpdatePhase = switch stage {
        case .notDownloaded: .downloading("0.3.1", fraction: nil)
        case .downloaded: .preparing("0.3.1")
        case .installing: .installing("0.3.1")
        }
        let model = model, replies = replies
        let intent = try offer(stage: stage) { choice in
            #expect(model.phase == expected)
            replies.reply(choice)
            if stage == .installing { model.installing() }
            model.readyToInstall(reply: ready.reply)
        }
        #expect(replies.answers.isEmpty)
        model.perform(intent)
        #expect(replies.answers == [.install])
        #expect(ready.answers == (stage == .installing ? [] : [.install]))
        #expect(model.phase == .installing("0.3.1"))
    }

    @Test func downloadProgressIsScopedAndClamped() throws {
        model.received(500)
        #expect(model.phase == .idle)
        model.perform(try offer())
        model.received(500)
        model.downloadStarted()
        model.expectedLength(0)
        #expect(model.phase == .downloading("0.3.1", fraction: nil))
        model.expectedLength(10)
        #expect(model.phase == .downloading("0.3.1", fraction: 0))
        model.received(.max)
        model.downloadStarted()
        model.received(1)
        #expect(model.phase == .downloading("0.3.1", fraction: 1))
        model.sessionEnded()
        model.perform(try offer("0.3.2"))
        model.downloadStarted()
        model.expectedLength(10)
        #expect(model.phase == .downloading("0.3.2", fraction: 0))
    }

    @Test func aNewOfferWithTheSameVersionInvalidatesTheOldActionAndContinuation() throws {
        let first = try offer()
        model.perform(first)
        let replacement = try offer()
        #expect(first != replacement)
        model.perform(first)
        let ready = ReplyLog()
        model.readyToInstall(reply: ready.reply)
        #expect(replies.answers == [.install] && ready.answers.isEmpty)
        #expect(model.phase.intent == replacement)
        model.perform(replacement)
        model.readyToInstall(reply: ready.reply)
        #expect(replies.answers == [.install, .install] && ready.answers == [.install])
    }

    @Test func failuresAreShownOnlyForTheRequestedCheckOrAcceptedOffer() throws {
        _ = try offer()
        model.failed(.unreachable) { #expect(model.phase == .idle) }
        #expect(replies.answers.isEmpty)
        model.perform(.check)
        model.failed(.unreachable) { model.sessionEnded() }
        #expect(model.phase == .failed(.unreachable))
        model.perform(.check)
        #expect(engine.checks == 2)
        let offer = try offer()
        #expect(replies.answers.isEmpty)
        model.perform(offer)
        model.failed(.noPermission) {}
        #expect(model.phase == .failed(.noPermission))
        model.perform(offer)
        model.readyToInstall(reply: replies.reply)
        #expect(replies.answers == [.install])
    }

    @Test(arguments: [false, true])
    func anErrorThrownBackThroughEitherReplyIsNeverOverwritten(whilePreparing: Bool) throws {
        let model = model, replies = replies
        let intent = try offer { choice in
            replies.reply(choice)
            if !whilePreparing { model.failed(.noPermission) { model.sessionEnded() } }
        }
        model.perform(intent)
        if whilePreparing {
            model.readyToInstall { choice in
                replies.reply(choice)
                model.failed(.noPermission) { model.sessionEnded() }
            }
        }
        model.readyToInstall(reply: replies.reply)
        #expect(model.phase == .failed(.noPermission))
        #expect(replies.answers == (whilePreparing ? [.install, .install] : [.install]))
        model.perform(.check)
        #expect(engine.checks == 1)
    }

    @Test(arguments: ["dismissed", "no update", "complete"])
    func terminalCallbacksClearConsentBeforeTheNextCheck(event: String) throws {
        let old = try offer()
        model.perform(old)
        switch event {
        case "dismissed":
            model.sessionEnded()
        case "no update":
            model.notFound { #expect(model.phase == .upToDate) }
        default:
            model.installing()
            model.installed { #expect(model.phase == .idle) }
        }
        model.readyToInstall(reply: replies.reply)
        model.perform(old)
        #expect(replies.answers == [.install])
        model.perform(.check)
        #expect(engine.checks == 1 && model.phase == .checking)
        model.sessionEnded()
        model.failed(.unreachable) {}
        #expect(model.phase == .idle)
        let next = try offer()
        #expect(old != next && model.phase.intent == next)
        #expect(replies.answers == [.install])
    }
}

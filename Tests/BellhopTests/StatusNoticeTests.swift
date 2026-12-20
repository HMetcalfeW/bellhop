import AppKit
import Foundation
import Testing
@testable import Bellhop

// MARK: - The update check

@Suite struct UpdateWatchTests {
    private let running = BundleVersion(short: "0.2.0", build: "7")

    private func watch(disk: BundleVersion?) -> UpdateWatch {
        UpdateWatch(running: running, readDisk: { disk })
    }

    @Test func theSameVersionOnDiskNeedsNoRestart() {
        #expect(watch(disk: BundleVersion(short: "0.2.0", build: "7")).notice() == nil)
    }

    @Test(arguments: [("0.3.0", "7"), ("0.2.0", "8"), ("0.1.0", "7")])
    func aDifferentVersionOrBuildOnDiskNeedsARestart(short: String, build: String) {
        #expect(watch(disk: BundleVersion(short: short, build: build)).notice() != nil)
    }

    @Test func aBundleThatIsGoneNeedsNothing() {
        #expect(watch(disk: nil).notice() == nil)
    }

    @Test func theTimerAsksNoMoreOftenThanEveryFiveMinutes() {
        #expect(UpdateWatch.pollInterval >= 300)
    }

    @Test func theWatchReadsTheDiskEachTimeItIsAsked() {
        var reads = [BundleVersion?]([nil, running, BundleVersion(short: "0.3.0", build: "8")])
        let w = UpdateWatch(running: running, readDisk: { reads.removeFirst() })
        #expect([w.notice() != nil, w.notice() != nil, w.notice() != nil] == [false, false, true])
    }
}

@Suite struct BundleVersionTests {
    private func bundle(plist: [String: Any]?, raw: String? = nil) throws -> URL {
        let url = TestEnv.temporaryDirectory
            .appendingPathComponent("bellhop-update-\(UUID().uuidString).app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let file = contents.appendingPathComponent("Info.plist")
        if let plist {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)
        } else if let raw {
            try raw.write(to: file, atomically: true, encoding: .utf8)
        }
        return url
    }

    @Test func readsBothVersionKeysFromTheInfoPlist() throws {
        let url = try bundle(plist: ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "7"])
        #expect(BundleVersion.onDisk(bundleURL: url) == BundleVersion(short: "0.2.0", build: "7"))
    }

    @Test func aMissingBundleOrPlistReadsAsNil() throws {
        #expect(BundleVersion.onDisk(bundleURL: TestEnv.temporaryDirectory
            .appendingPathComponent("bellhop-gone-\(UUID().uuidString).app")) == nil)
        #expect(BundleVersion.onDisk(bundleURL: try bundle(plist: nil)) == nil, "a bundle with no Info.plist")
    }

    @Test func anUnreadablePlistOrOneWithoutVersionsReadsAsNil() throws {
        #expect(BundleVersion.onDisk(bundleURL: try bundle(plist: nil, raw: "not a plist")) == nil)
        #expect(BundleVersion.onDisk(bundleURL: try bundle(plist: ["CFBundleVersion": "7"])) == nil)
        #expect(BundleVersion.onDisk(bundleURL: try bundle(plist: ["CFBundleShortVersionString": "0.2.0"])) == nil)
    }
}

// MARK: - The restart command

@Suite struct AppRelauncherTests {
    private let bundle = URL(fileURLWithPath: "/Applications/Bellhop.app")

    @Test func theCommandWaitsForTheOldProcessThenOpensANewInstanceOfTheBundle() {
        let command = AppRelauncher.command(bundleURL: bundle, waitingFor: 4242)
        #expect(command.executable == "/bin/sh")
        #expect(command.arguments == ["-c", AppRelauncher.script, "bellhop-relaunch", "4242", "/Applications/Bellhop.app",
                                      "/usr/bin/open", "50", "0.1"])
        #expect(AppRelauncher.script.contains("kill -0 \"$1\""))
        #expect(AppRelauncher.script.contains("--args --relaunched \"$1\""), "the new copy is told whom to wait for")
    }

    @Test func aPathIsAnArgumentNeverPartOfTheScript() {
        let odd = URL(fileURLWithPath: "/Volumes/My Disk/it's; rm -rf ~/Bellhop.app")
        let command = AppRelauncher.command(bundleURL: odd, waitingFor: 1)
        #expect(command.arguments[4] == odd.path)
        #expect(!command.arguments[1].contains("rm -rf"))
    }

    @Test func theScriptIsValidShell() throws {
        // `sh -n` parses and runs nothing.
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-n", "-c", AppRelauncher.script]
        try sh.run()
        sh.waitUntilExit()
        #expect(sh.terminationStatus == 0)
    }

    @Test func restartSpawnsTheCommandAndThenQuits() {
        var events: [String] = []
        let relauncher = AppRelauncher(bundleURL: bundle, pid: 9,
                                       spawn: { events.append("spawn \($0.arguments[3]) \($0.arguments[4])") },
                                       terminate: { events.append("quit") })
        #expect(relauncher.restart())
        #expect(events == ["spawn 9 /Applications/Bellhop.app", "quit"])
    }

    @Test func aCommandThatCouldNotStartLeavesTheAppRunning() {
        var quit = false
        let relauncher = AppRelauncher(bundleURL: bundle, pid: 9, spawn: { _ in throw URLError(.cancelled) },
                                       terminate: { quit = true })
        #expect(!relauncher.restart())
        #expect(!quit, "quitting without a new copy would leave nothing running")
    }
}

// MARK: - The notices

@Suite struct StatusNoticesTests {
    @Test func aNoticeIsNewOnceAndUpdatesInPlaceAfter() {
        var notices = StatusNotices()
        let first = notices.raise(.eventSocketFailed(reason: "a"))
        let again = notices.raise(.eventSocketFailed(reason: "b"))
        #expect(first && !again)
        #expect(notices.count == 1 && notices.items[0].detail == "b")
        let other = notices.raise(.restartAfterUpdate)
        #expect(other)
        #expect(notices.items.map(\.kind) == [.eventSocketFailed, .restartAfterUpdate])
    }

    @Test func clearingTheOnlyKindEmptiesTheListAndClearingTwiceIsHarmless() {
        var notices = StatusNotices()
        notices.raise(.restartAfterUpdate)
        notices.clear(.eventSocketFailed)
        #expect(notices.count == 1)
        notices.clear(.restartAfterUpdate)
        notices.clear(.restartAfterUpdate)
        #expect(notices.isEmpty)
        let back = notices.raise(.restartAfterUpdate)
        #expect(back, "a notice that came back is new again")
    }

    @Test func theWordsAndButtons() {
        #expect(StatusNotice.restartAfterUpdate.title == "Bellhop was updated · Restart to finish")
        #expect(StatusNotice.restartAfterUpdate.button?.label == "Restart")
        #expect(StatusNotice.restartAfterUpdate.button?.action == .restart)
        let socket = StatusNotice.eventSocketFailed(reason: "No permission to create Bellhop's socket.")
        #expect(socket.title == "Bellhop can't receive session events")
        #expect(socket.detail == "No permission to create Bellhop's socket.")
        #expect(socket.button?.label == "Try Again")
        #expect(socket.button?.action == .retrySocket)
    }

    @Test(arguments: [
        (EACCES, "No permission to create Bellhop's socket."),
        (EPERM, "No permission to create Bellhop's socket."),
        (ENOENT, "Bellhop's support folder isn't writable."),
        (ENOTDIR, "Bellhop's support folder isn't writable."),
        (EROFS, "Bellhop's support folder isn't writable."),
        (ENAMETOOLONG, "Bellhop's support folder isn't writable."),
        (EADDRINUSE, "Bellhop couldn't create its socket (error \(EADDRINUSE))."),
        (EIO, "Bellhop couldn't create its socket (error \(EIO))."),
    ])
    func aBindFailureGetsAnHonestReason(code: Int32, reason: String) {
        #expect(StatusNotice.socketReason(EventServer.Failure(call: "bind", code: code)) == reason)
    }

    @Test func noReasonBlamesAnotherRunningCopy() {
        for code in [EACCES, EPERM, ENOENT, ENOTDIR, EROFS, ENAMETOOLONG, EADDRINUSE, EIO] {
            #expect(!StatusNotice.socketReason(EventServer.Failure(call: "bind", code: code)).contains("another copy"))
        }
    }

    @Test func theButtonsSayWhatTheyDoToVoiceOver() {
        #expect(StatusNotice.restartAfterUpdate.buttonAccessibilityLabel == "Restart Bellhop to finish updating")
        #expect(StatusNotice.eventSocketFailed(reason: "x").buttonAccessibilityLabel == "Try again to receive session events")
    }

    // MARK: The updater's notice

    /// Every phase, with what its notice says, whether it has a button, and what VoiceOver reads on it.
    private static let appUpdateRows: [(phase: UpdatePhase, title: String?, detail: String?, button: String?, voiceOver: String?)] = [
        (.idle, nil, nil, nil, nil),
        (.checking, nil, nil, nil, nil),
        (.upToDate, nil, nil, nil, nil),
        (.available(UpdateOffer(version: "0.3.1")), "Bellhop 0.3.1 is available",
         "Your sessions keep running while Bellhop restarts.", "Update & Restart", "Update Bellhop to 0.3.1 and restart"),
        (.downloading("0.3.1", fraction: nil), "Downloading Bellhop 0.3.1…", nil, nil, nil),
        (.downloading("0.3.1", fraction: 0.42), "Downloading Bellhop 0.3.1…", "42%", nil, nil),
        (.preparing("0.3.1"), "Preparing Bellhop 0.3.1…", nil, nil, nil),
        (.preparing("0.3.1", fraction: 0.81), "Preparing Bellhop 0.3.1…", "81%", nil, nil),
        (.installing("0.3.1"), "Installing Bellhop 0.3.1…", nil, nil, nil),
        (.failed(.unreachable), "Bellhop couldn't update", "Couldn't reach GitHub to check for updates.", "Try Again",
         "Check for Bellhop updates again"),
        (.failed(.other(code: 4005)), "Bellhop couldn't update", "The update couldn't be installed (error 4005).", "Try Again",
         "Check for Bellhop updates again"),
    ]

    @Test(arguments: appUpdateRows.indices)
    func eachPhaseHasItsNoticeOrNone(index: Int) {
        let row = Self.appUpdateRows[index]
        let notice = StatusNotice.appUpdate(for: row.phase)
        #expect(notice?.title == row.title, "\(row.phase)")
        #expect(notice?.detail == row.detail, "\(row.phase)")
        #expect(notice?.button?.label == row.button, "\(row.phase)")
        #expect(notice?.button?.action == (row.button == nil ? nil : row.phase.intent.map(NoticeAction.update)), "\(row.phase)")
        if let voiceOver = row.voiceOver { #expect(notice?.buttonAccessibilityLabel == voiceOver) }
        #expect(notice.map { $0.kind == .appUpdate } ?? true)
    }

    @Test func aStepInProgressHasNoButtonAndIsNotATarget() {
        var notices = StatusNotices()
        notices.raise(StatusNotice.appUpdate(for: .downloading("0.3.1", fraction: 0.1))!)
        #expect(notices.count == 1, "it still takes its row")
        #expect(notices.targets.isEmpty, "a row with nothing to click is not a stop for the keyboard")
        notices.raise(.restartAfterUpdate)
        #expect(notices.targets == [.notice(.restart)], "the one that has a button still is")
    }

    @Test func theUpdateNoticeChangesStageInPlaceAndOffersTheButtonOnlyWhereThereIsOne() {
        var notices = StatusNotices()
        let offer = UpdateOffer(version: "0.3.1")
        let first = notices.raise(StatusNotice.appUpdate(for: .available(offer))!)
        #expect(first, "new")
        #expect(notices.targets == [.notice(.update(.install(offer)))])
        #expect(notices.pendingUpdate == offer && !notices.showsNoticeMark)
        let second = notices.raise(StatusNotice.appUpdate(for: .downloading("0.3.1", fraction: nil))!)
        #expect(!second, "the same row, changed")
        #expect(notices.targets.isEmpty)
        let third = notices.raise(StatusNotice.appUpdate(for: .installing("0.3.1"))!)
        #expect(!third)
        #expect(notices.targets.isEmpty && notices.count == 1)
        #expect(notices.pendingUpdate == nil && notices.showsNoticeMark)
    }

    @Test func aNoticeWithAButtonIsATargetAndTheOthersKeepTheirs() {
        var notices = StatusNotices()
        notices.raise(.eventSocketFailed(reason: "x"))
        let offer = UpdateOffer(version: "10.10.10")
        notices.raise(StatusNotice.appUpdate(for: .available(offer))!)
        #expect(notices.targets == [.notice(.retrySocket), .notice(.update(.install(offer)))])
        #expect(notices.pendingUpdate == offer && notices.showsNoticeMark)
    }

    @Test func anUpdateNoticeNeverShowsAPathOrAnErrorText() {
        let notice = StatusNotice.appUpdate(for: .failed(UpdateFailure(NSError(
            domain: "x", code: 9, userInfo: [NSLocalizedDescriptionKey: "/Users/someone/secret"]))))
        let detail = notice?.detail ?? ""
        #expect(!detail.contains("/Users"))
        #expect(notice?.detail == "The update couldn't be installed (error 9).")
    }

    @Test func anUnknownErrorIsNotPrintedRaw() {
        let reason = StatusNotice.socketReason(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "/Users/someone/secret"]))
        #expect(!reason.contains("/Users"))
    }
}

// MARK: - The island

@MainActor
private final class Rig {
    let controller: IslandController
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    /// What the live bundle on disk says. Tests move it.
    var disk: BundleVersion? = BundleVersion(short: "0.2.0", build: "7")
    var scheduled: [(delay: TimeInterval, work: DispatchWorkItem)] = []
    var restarts = 0
    var retries = 0
    /// Each queued result answers one bind attempt: nil binds, an error fails.
    var binds: [Error?] = []
    private(set) var bindAttempts = 0

    static let running = BundleVersion(short: "0.2.0", build: "7")

    init() {
        _ = TestEnv.support
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-notice-\(UUID().uuidString).json")
        let codex = CodexHooks(binary: "/x/bellhop-hook", hooksURL: { file }, runner: { _, _, completion in completion(0, "") })
        controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: codex,
                                      taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = GeneralControls(
            loginEnabled: { false }, setLogin: { _ in }, hoverOpen: { true }, setHoverOpen: { _ in },
            keepHistoryOpen: { false }, setKeepHistoryOpen: { _ in }, showPullRequests: { false },
            setShowPullRequests: { _ in }, githubCLIFound: { false })
        controller.scheduleClose = { [unowned self] in scheduled.append(($0, $1)) }
        controller.updateWatch = UpdateWatch(running: Self.running, readDisk: { [unowned self] in disk })
        controller.restartApp = { [unowned self] in restarts += 1 }
        controller.retryEventSocket = { [unowned self] in
            retries += 1
            attempt()
        }
    }

    /// One bind attempt, answered from `binds`.
    func attempt() {
        controller.attemptEventSocket { [self] in
            bindAttempts += 1
            if let result = binds.isEmpty ? nil : binds.removeFirst() { throw result }
        }
    }

    var kinds: [StatusNotice.Kind] { controller.ui.notices.items.map(\.kind) }
    static let denied = EventServer.Failure(call: "bind", code: EACCES)
}

@MainActor
@Suite struct UpdateNoticeTests {
    init() { _ = TestEnv.support }

    @Test func anUnchangedVersionRaisesNoNotice() {
        let rig = Rig()
        rig.controller.checkForUpdate()
        #expect(rig.kinds.isEmpty)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aNewVersionOnDiskRaisesTheRestartNotice() {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.controller.checkForUpdate()
        #expect(rig.kinds == [.restartAfterUpdate])
    }

    @Test func aBundleThatIsGoneRaisesNothing() {
        let rig = Rig()
        rig.disk = nil
        rig.controller.checkForUpdate()
        #expect(rig.kinds.isEmpty)
    }

    @Test func aBundleThatVanishesAfterTheNoticeTakesTheNoticeAway() {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.controller.checkForUpdate()
        rig.disk = nil
        rig.controller.checkForUpdate()
        #expect(rig.kinds.isEmpty)
    }

    @Test func aProcessThatIsNotABundleHasNoWatchAndNeverRaisesOne() {
        let rig = Rig()
        rig.controller.updateWatch = nil
        rig.controller.checkForUpdate()
        #expect(rig.kinds.isEmpty)
    }

    @Test func openingTheIslandChecksTheDiskWithoutAnotherOpen() {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.kinds == [.restartAfterUpdate])
        #expect(rig.scheduled.isEmpty, "the user opened it: no second, passive open")
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func theRestartButtonRelaunchesOnlyWhileTheNoticeShows() {
        let rig = Rig()
        rig.controller.perform(.notice(.restart))
        #expect(rig.restarts == 0, "no notice, no restart")
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.controller.checkForUpdate()
        #expect(rig.restarts == 0, "an update never restarts the app by itself")
        rig.controller.perform(.notice(.restart))
        #expect(rig.restarts == 1)
    }

    @Test func theRestartButtonDoesNothingUnderSettings() {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.controller.checkForUpdate()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.ui.settingsOpen = true
        rig.controller.perform(.notice(.restart))
        #expect(rig.restarts == 0)
    }
}

@MainActor
@Suite struct SocketNoticeTests {
    init() { _ = TestEnv.support }

    @Test func aBindFailureRaisesTheNoticeWithItsReason() {
        let rig = Rig()
        rig.binds = [Rig.denied]
        rig.attempt()
        #expect(rig.kinds == [.eventSocketFailed])
        #expect(rig.controller.ui.notices.items[0].detail == "No permission to create Bellhop's socket.")
    }

    @Test func aBindThatWorksRaisesNothing() {
        let rig = Rig()
        rig.attempt()
        #expect(rig.kinds.isEmpty && rig.bindAttempts == 1)
    }

    @Test func tryAgainRetriesAndASuccessClearsTheNotice() {
        let rig = Rig()
        rig.binds = [Rig.denied, nil]
        rig.attempt()
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.retries == 1 && rig.bindAttempts == 2)
        #expect(rig.kinds.isEmpty)
    }

    @Test func aFailedRetryKeepsTheNoticeAndUpdatesItsReason() {
        let rig = Rig()
        rig.binds = [Rig.denied, EventServer.Failure(call: "bind", code: ENOENT)]
        rig.attempt()
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.kinds == [.eventSocketFailed])
        #expect(rig.controller.ui.notices.items[0].detail == "Bellhop's support folder isn't writable.")
    }

    @Test func tryAgainWithNoNoticeRetriesNothing() {
        let rig = Rig()
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.retries == 0)
    }

    @Test func theClosedIslandOpensItselfOnceForTheNoticeAndNotForTheRetry() {
        let rig = Rig()
        rig.binds = [Rig.denied, Rig.denied]
        rig.attempt()
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.scheduled.map(\.delay) == [Motion.jumpRecoveryDwell], "the passive dwell, like any notice")
        rig.scheduled[0].work.perform()
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(!rig.kinds.isEmpty, "closing keeps the notice: its dot stays")

        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.controller.ui.mode == .collapsed, "the same notice does not peek again")
        #expect(rig.scheduled.count == 1)
    }

    @Test func aNoticeThatCameBackPeeksAgain() {
        let rig = Rig()
        rig.binds = [Rig.denied, nil, Rig.denied]
        rig.attempt()
        rig.scheduled[0].work.perform()
        rig.attempt()  // bound: cleared
        #expect(rig.kinds.isEmpty)
        rig.attempt()  // failed again: a new notice
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.scheduled.count == 2)
    }

    @Test func aNoticeWhileTheIslandIsOpenDoesNotReopenIt() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.binds = [Rig.denied]
        rig.attempt()
        #expect(rig.scheduled.isEmpty)
        #expect(rig.controller.ui.mode == .expanded)
    }
}

@MainActor
@Suite struct NoticesAreNotSessionsTests {
    init() { _ = TestEnv.support }

    private func rigWithBothNotices() -> Rig {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.binds = [Rig.denied]
        rig.attempt()
        rig.controller.checkForUpdate()
        return rig
    }

    @Test func noticesAddNoSessionToTheStoreTheCountsOrTheNumberKeys() {
        let rig = rigWithBothNotices()
        let sessions = rig.store.ordered
        #expect(rig.controller.ui.notices.count == 2)
        #expect(sessions.isEmpty)
        #expect(RowText.wingCount(sessions) == nil && RowText.wingDots(sessions).isEmpty)
        #expect(RowText.headerLeft(sessionCount: sessions.count, agents: 0) == "No sessions")
        #expect(Metrics.groups(sessions).isEmpty)
        let rows = rig.controller.keyRows()
        #expect(rows.prefix(2) == [.notice(.retrySocket), .notice(.restart)])
        #expect(KeyPolicy.jumpTarget(index: 0, order: rows) == nil, "1 never presses a notice's button")
    }

    @Test func aSessionBesideANoticeStaysTheOnlyOneCounted() {
        let rig = rigWithBothNotices()
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        let sessions = rig.store.ordered
        #expect(sessions.count == 1)
        #expect(RowText.headerLeft(sessionCount: sessions.count, agents: 0) == "1 session")
        let rows = rig.controller.keyRows()
        #expect(KeyPolicy.jumpTarget(index: 0, order: rows) == .jump("s1"))
        #expect(KeyPolicy.jumpTarget(index: 1, order: rows) == nil)
    }

    @Test func noticesAreNotListRowsAndKeepTheirTargetsOutOfTheScrollRegion() {
        #expect(!IslandTarget.notice(.restart).inList)
        #expect(IslandTarget.notice(.retrySocket).sessionID == nil)
    }

    @Test func aCollapsedIslandWithANoticeOpensItsWingsAndWithoutOneStaysABareNotch() {
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        #expect(Metrics.bodySize(.collapsed, ui, [], []).width == 200)
        ui.notices.raise(.restartAfterUpdate)
        #expect(Metrics.bodySize(.collapsed, ui, [], []).width == 200 + 2 * Metrics.wing)
        ui.notices.clear(.restartAfterUpdate)
        #expect(Metrics.bodySize(.collapsed, ui, [], []).width == 200)
    }

    @Test func eachNoticeAddsItsRowToTheExpandedBodyAndNeverPastTheMaximum() {
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        let plain = Metrics.bodySize(.expanded, ui, [], [])
        ui.notices.raise(.restartAfterUpdate)
        ui.notices.raise(.eventSocketFailed(reason: "x"))
        let two = Metrics.bodySize(.expanded, ui, [], [])
        #expect(two.height == plain.height + 2 * Metrics.statusNoticeHeight)
        let many = (0..<12).map { AgentSession(id: "s\($0)", at: t0) }
        #expect(Metrics.bodySize(.expanded, ui, many, []).height <= 37 + Metrics.maxList + Metrics.footer)
    }
}

// MARK: - The hot key

@MainActor
@Suite struct HotKeyLineTests {
    init() { _ = TestEnv.support }

    @Test func theLineNamesTheShortcutInTheWaitingShortcutsWording() {
        #expect(SystemRows.openIslandUnavailableLine() == "Control Option B is unavailable. Another app may be using it.")
    }

    @Test func aFailedRegistrationShowsInGeneralAndASuccessDoesNot() {
        let rig = Rig()
        rig.controller.general.shortcuts = { ShortcutSettings(openIslandAvailable: false) }
        rig.controller.wireSettings()
        #expect(rig.controller.settingsModel?.systemState.shortcuts.openIslandAvailable == false)
        rig.controller.general.shortcuts = { ShortcutSettings(openIslandAvailable: true) }
        rig.controller.wireSettings()
        #expect(rig.controller.settingsModel?.systemState.shortcuts.openIslandAvailable == true)
    }

    @Test func aFailedRegistrationRaisesNoIslandNotice() {
        let rig = Rig()
        rig.controller.general.shortcuts = { ShortcutSettings(openIslandAvailable: false) }
        rig.controller.wireSettings()
        #expect(rig.kinds.isEmpty)
    }

    @Test func openingGeneralTriesAgainAndClearsTheLineOnSuccess() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.general.shortcuts = { ShortcutSettings(openIslandAvailable: false) }
        rig.controller.wireSettings()
        var tries = 0
        rig.controller.general.retryShortcuts = { tries += 1; return ShortcutSettings(openIslandAvailable: true) }
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.general)))
        #expect(tries == 1)
        #expect(rig.controller.settingsModel?.systemState.shortcuts.openIslandAvailable == true)
    }

    @Test func aKeyThatIsStillTakenKeepsItsLineAndOtherPagesDoNotRetry() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.wireSettings()
        var tries = 0
        rig.controller.general.retryShortcuts = { tries += 1; return ShortcutSettings(openIslandAvailable: false) }
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.about)))
        #expect(tries == 0, "only General shows the shortcut")
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.settings(.openPage(.general)))
        #expect(tries == 1)
        #expect(rig.controller.settingsModel?.systemState.shortcuts.openIslandAvailable == false)
    }
}

// MARK: - Versions

@Suite struct VersionOrderTests {
    private func v(_ short: String, _ build: String = "1") -> BundleVersion { BundleVersion(short: short, build: build) }

    @Test(arguments: [("0.10.0", "0.9.0"), ("0.2.1", "0.2.0"), ("1.0", "0.9.9"), ("0.2.0.1", "0.2.0")])
    func aLaterVersionIsNewerByNumberNotByText(newer: String, older: String) {
        #expect(v(newer).isNewer(than: v(older)))
        #expect(!v(older).isNewer(than: v(newer)))
    }

    @Test func theBuildDecidesWhenTheVersionsMatchAndNumbersCompareAsNumbers() {
        #expect(v("0.2.0", "10").isNewer(than: v("0.2.0", "9")))
        #expect(!v("0.2.0", "9").isNewer(than: v("0.2.0", "10")))
        #expect(!v("0.2.0", "7").isNewer(than: v("0.2.0", "7")))
        #expect(!v("1.0").isNewer(than: v("1.0.0")), "trailing zeros are the same version")
    }

    private func notice(running: BundleVersion, disk: BundleVersion?) -> StatusNotice? {
        UpdateWatch(running: running, readDisk: { disk }).notice()
    }

    @Test func aNewerBundleIsAnUpdateAndAnythingElseIsADifferentVersion() {
        #expect(notice(running: v("0.9.0"), disk: v("0.10.0")) == .restartAfterUpdate)
        #expect(notice(running: v("0.10.0"), disk: v("0.9.0")) == .restartAfterDifferentVersion, "a downgrade")
        #expect(notice(running: v("0.2.0"), disk: v("0.2.0-beta")) == .restartAfterDifferentVersion, "cannot be ordered")
        #expect(notice(running: v("0.2.0"), disk: v("0.2.0")) == nil)
        #expect(notice(running: v("0.2.0"), disk: nil) == nil)
    }

    @Test func theWordsFollowTheOrder() {
        #expect(StatusNotice.restartAfterUpdate.title == "Bellhop was updated · Restart to finish")
        #expect(StatusNotice.restartAfterDifferentVersion.title
                == "A different version of Bellhop was installed · Restart to finish")
        #expect(StatusNotice.restartAfterDifferentVersion.button?.action == .restart)
    }
}

@MainActor
@Suite struct DifferentVersionNoticeTests {
    init() { _ = TestEnv.support }

    @Test func aDowngradeRaisesTheDifferentVersionNotice() {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.1.0", build: "1")
        rig.controller.checkForUpdate()
        #expect(rig.controller.ui.notices.items.first == .restartAfterDifferentVersion)
        rig.disk = BundleVersion(short: "0.3.0", build: "9")
        rig.controller.checkForUpdate()
        #expect(rig.controller.ui.notices.items == [.restartAfterUpdate], "reworded in place, one notice")
    }
}

// MARK: - The second copy

@Suite struct LaunchGuardTests {
    @Test func theFlagCarriesTheOldPid() {
        #expect(LaunchGuard.relaunchedFrom(["Bellhop", "--relaunched", "4242"]) == 4242)
        #expect(LaunchGuard.relaunchedFrom(["Bellhop"]) == nil)
        #expect(LaunchGuard.relaunchedFrom(["Bellhop", "--relaunched"]) == nil)
        #expect(LaunchGuard.relaunchedFrom(["Bellhop", "--relaunched", "x"]) == nil)
        #expect(LaunchGuard.relaunchedFrom(["Bellhop", "--relaunched", "-3"]) == nil)
    }

    @Test func anOrdinaryLaunchBesideAnotherCopyIsADuplicateAtOnce() {
        var slept = 0
        let duplicate = LaunchGuard.isDuplicate(otherCopies: { 1 }, relaunchedFrom: nil,
                                                isAlive: { _ in true }, sleep: { _ in slept += 1 })
        #expect(duplicate && slept == 0)
    }

    @Test func anOrdinaryLaunchAloneIsNotADuplicate() {
        #expect(!LaunchGuard.isDuplicate(otherCopies: { 0 }, relaunchedFrom: nil, isAlive: { _ in true }, sleep: { _ in }))
    }

    @Test func aRelaunchedCopyWaitsForTheOldProcessThenIsNotADuplicate() {
        var alive = 3
        var others = 1
        var slept: [TimeInterval] = []
        let duplicate = LaunchGuard.isDuplicate(
            otherCopies: { others }, relaunchedFrom: 77,
            isAlive: { _ in alive > 0 },
            sleep: { slept.append($0); alive -= 1; if alive == 0 { others = 0 } })
        #expect(!duplicate)
        #expect(slept.count == 3)
    }

    @Test func aRelaunchedCopyGivesUpAtTheCapAndThenAppliesTheRule() {
        var slept: TimeInterval = 0
        let duplicate = LaunchGuard.isDuplicate(
            otherCopies: { 1 }, relaunchedFrom: 77, isAlive: { _ in true },
            sleep: { slept += $0 }, cap: 1, step: 0.25)
        #expect(duplicate)
        #expect(slept == 1, "waited the cap, no longer")
    }

    @Test func aRelaunchedCopyWhoseOldProcessIsAlreadyGoneDoesNotWait() {
        var slept = 0
        let duplicate = LaunchGuard.isDuplicate(otherCopies: { 0 }, relaunchedFrom: 77,
                                                isAlive: { _ in false }, sleep: { _ in slept += 1 })
        #expect(!duplicate && slept == 0)
    }

    @Test func theWaitCapOutlastsTheScriptsOwn() {
        let script = Double(AppRelauncher.defaultPolls) * (Double(AppRelauncher.defaultPollSeconds) ?? 0)
        #expect(LaunchGuard.waitCap >= 2 * script)
    }
}

// MARK: - Running the relaunch script (fakes only)

@Suite struct RelaunchScriptRunTests {
    private struct Fakes {
        let dir: URL
        var openLog: URL { dir.appendingPathComponent("open.log") }
        var sleepLog: URL { dir.appendingPathComponent("sleep.log") }
        var killTarget: URL { dir.appendingPathComponent("kill-target") }
        var open: String { dir.appendingPathComponent("open").path }
    }

    /// A fake `open` that logs one argument per line, and a fake `sleep` that logs a call and, on
    /// the call number in `kill-after`, ends the pid in `kill-target`.
    private func fakes() throws -> Fakes {
        let root = TestEnv.temporaryDirectory
        let dir = root.appendingPathComponent("bh-relaunch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = Fakes(dir: dir)
        try write("""
            #!/bin/sh
            printf '%s\\n' "$@" > '\(f.openLog.path)'
            """, to: "open", in: dir)
        try write("""
            #!/bin/sh
            echo "$1" >> '\(f.sleepLog.path)'
            n=$(wc -l < '\(f.sleepLog.path)' | tr -d ' ')
            if [ -f '\(dir.path)/kill-after' ] && [ "$n" -ge "$(cat '\(dir.path)/kill-after')" ]; then
              kill "$(cat '\(f.killTarget.path)')" 2>/dev/null
              sleep_pid=$(cat '\(f.killTarget.path)')
              while kill -0 "$sleep_pid" 2>/dev/null; do :; done
            fi
            """, to: "sleep", in: dir)
        return f
    }

    private func write(_ text: String, to name: String, in dir: URL) throws {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Runs the real command with the fakes. Returns when the script is done; the fake `open` never opens anything.
    private func run(_ f: Fakes, bundle: String, pid: Int32, polls: Int) throws {
        let command = AppRelauncher.command(bundleURL: URL(fileURLWithPath: bundle), waitingFor: pid,
                                            opener: f.open, polls: polls, pollSeconds: "0")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = ["PATH": "\(f.dir.path):/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// A process that is gone: it has exited and been reaped.
    private func deadPid() throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        return p.processIdentifier
    }

    /// A live process that is not our child, so ending it leaves no zombie behind. It blocks reading a
    /// pipe nobody writes to, so only a kill ends it, and its command line names a path under `dir`,
    /// which is how the run-level guard finds one that outlives its test.
    private func livePid(in dir: URL) throws -> Int32 {
        let pipe = dir.appendingPathComponent("hold")
        try #require(mkfifo(pipe.path, 0o600) == 0, "mkfifo failed with errno \(errno)")
        try write("#!/bin/sh\nread _ < '\(pipe.path)'\n", to: "hold.sh", in: dir)
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "\"$0\" >/dev/null 2>&1 </dev/null & echo $!", dir.appendingPathComponent("hold.sh").path]
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        // 0 and negative pids address process groups, which a caller's `kill` must never reach.
        let pid = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        try #require(pid > 0, "the helper reported pid \(pid)")
        return pid
    }

    @Test func aPathWithSpacesQuotesSemicolonsAndSubstitutionsArrivesAsOneArgumentAndRunsNothing() throws {
        let f = try fakes()
        let marker = f.dir.appendingPathComponent("ran")
        let odd = "/Volumes/My Disk/it's; touch '\(marker.path)'; $(touch \(marker.path)) `touch \(marker.path)`.app"
        let pid = try deadPid()
        try run(f, bundle: odd, pid: pid, polls: 3)
        #expect(lines(f.openLog) == ["-n", odd, "--args", "--relaunched", String(pid)])
        #expect(!FileManager.default.fileExists(atPath: marker.path), "nothing in the path was executed")
    }

    @Test func aProcessThatIsAlreadyGoneIsNotWaitedFor() throws {
        let f = try fakes()
        try run(f, bundle: "/Applications/Bellhop.app", pid: try deadPid(), polls: 5)
        #expect(lines(f.sleepLog).isEmpty)
        #expect(lines(f.openLog).count == 5)
    }

    @Test func aProcessThatNeverExitsIsWaitedForExactlyTheCapThenTheNewCopyOpens() throws {
        let f = try fakes()
        let pid = try livePid(in: f.dir)
        defer { kill(pid, SIGKILL) }
        try run(f, bundle: "/Applications/Bellhop.app", pid: pid, polls: 4)
        #expect(lines(f.sleepLog) == ["0", "0", "0", "0"], "four polls, no more")
        #expect(lines(f.openLog) == ["-n", "/Applications/Bellhop.app", "--args", "--relaunched", String(pid)])
    }

    @Test func aProcessThatExitsDuringTheWaitEndsTheWaitEarly() throws {
        let f = try fakes()
        let pid = try livePid(in: f.dir)
        defer { kill(pid, SIGKILL) }
        try "\(pid)".write(to: f.killTarget, atomically: true, encoding: .utf8)
        try "2".write(to: f.dir.appendingPathComponent("kill-after"), atomically: true, encoding: .utf8)
        try run(f, bundle: "/Applications/Bellhop.app", pid: pid, polls: 50)
        #expect(lines(f.sleepLog).count == 2, "the second poll ended it; the cap of 50 was not used")
        #expect(lines(f.openLog).first == "-n")
    }
}

// MARK: - The socket and the spool

@MainActor
@Suite struct SocketRetryTests {
    init() { _ = TestEnv.support }

    private func spoolFile(_ id: String, phase event: String) throws {
        Paths.ensure()
        var e = envelope(event, session: id, ts: 1, pid: Int(getpid()))
        e["ts"] = Date().timeIntervalSince1970
        try JSONSerialization.data(withJSONObject: e).write(to: try #require(Paths.spoolFile(id)))
    }

    @Test func anEventSpooledDuringTheOutageAppearsAfterTryAgain() throws {
        let rig = Rig()
        let id = "outage-\(UUID().uuidString)"
        rig.binds = [Rig.denied, nil]
        rig.attempt()
        #expect(rig.store.sessions[id] == nil)
        try spoolFile(id, phase: "UserPromptSubmit")  // the hook wrote it and gave up on the send
        #expect(rig.store.sessions[id] == nil, "nothing is listening, so nothing arrives yet")
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.store.sessions[id]?.phase == .working)
        rig.store.remove(id)
    }

    @Test func aFailedRetryReplaysNothing() throws {
        let rig = Rig()
        let id = "outage-\(UUID().uuidString)"
        rig.binds = [Rig.denied, Rig.denied]
        rig.attempt()
        try spoolFile(id, phase: "UserPromptSubmit")
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.store.sessions[id] == nil)
        try? FileManager.default.removeItem(at: try #require(Paths.spoolFile(id)))
    }

    @Test func replayingTheSpoolAgainChangesNothingForSessionsThatAreLive() throws {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "live-\(UUID().uuidString)"
        try spoolFile(id, phase: "UserPromptSubmit")
        store.loadSpool()
        let first = try #require(store.sessions[id])
        // A transition a live event made after the load.
        store.ingest(["event": ["session_id": id, "hook_event_name": "Stop"], "ts": Date().timeIntervalSince1970 + 5])
        let afterStop = try #require(store.sessions[id])
        store.loadSpool()
        #expect(store.sessions[id]?.phase == afterStop.phase, "the older spooled event did not roll the session back")
        #expect(store.sessions[id]?.updatedAt == afterStop.updatedAt)
        #expect(afterStop.updatedAt > first.updatedAt)
        store.remove(id)
    }

    @Test func aNewerSpooledEventUpdatesALoadedSession() throws {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "newer-\(UUID().uuidString)"
        try spoolFile(id, phase: "UserPromptSubmit")
        store.loadSpool()
        #expect(store.sessions[id]?.phase == .working)
        Paths.ensure()
        var e = envelope("Stop", session: id, ts: 1, pid: Int(getpid()))
        e["ts"] = Date().timeIntervalSince1970 + 10
        try JSONSerialization.data(withJSONObject: e).write(to: try #require(Paths.spoolFile(id)))
        store.loadSpool()
        #expect(store.sessions[id]?.phase == .yourTurn)
        store.remove(id)
    }
}

@Suite struct EventServerRetryTests {
    @Test func aFailedBindLeaksNoDescriptorAndTheRetryListens() throws {
        let dir = URL(fileURLWithPath: "/tmp/bh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let path = dir.appendingPathComponent("s.sock").path
        let server = EventServer(path: path) { _ in }
        for _ in 0..<5 {
            #expect(throws: EventServer.Failure.self) { try server.start() }  // the folder is not there yet
            #expect(server.listenerDescriptor == -1, "a failed attempt closes its own descriptor")
        }

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try server.start()
        #expect(server.listenerDescriptor >= 0)
        // A client can now connect: the retry really listens.
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(client) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
            raw[path.utf8.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(rc == 0)
    }
}

// MARK: - External signals socket notice & default-off preference

@MainActor
@Suite struct ExternalSocketNoticeTests {
    init() { _ = TestEnv.support }

    @Test func externalSocketNoticeWordsButtonsAndNoticesTableBehavior() {
        let notice = StatusNotice.externalSocketFailed(reason: "No permission to create Bellhop's socket.")
        #expect(notice.kind == .externalSocketFailed)
        #expect(notice.title == "Bellhop can't receive external signals")
        #expect(notice.detail == "No permission to create Bellhop's socket.")
        #expect(notice.button?.label == "Try Again")
        #expect(notice.button?.action == .retryExternalSocket)
        #expect(notice.buttonAccessibilityLabel == "Try again to receive external signals")
        #expect(!IslandTarget.notice(.retryExternalSocket).inList)
        #expect(IslandTarget.notice(.retryExternalSocket).sessionID == nil)

        var notices = StatusNotices()
        let first = notices.raise(.externalSocketFailed(reason: "first"))
        let second = notices.raise(.externalSocketFailed(reason: "second"))
        #expect(first && !second)
        #expect(notices.count == 1)
        #expect(notices.items[0].detail == "second")
        #expect(notices.targets == [.notice(.retryExternalSocket)])
        notices.clear(.externalSocketFailed)
        #expect(notices.isEmpty)
    }

    @Test(arguments: [
        (EACCES, "No permission to create Bellhop's socket."),
        (EPERM, "No permission to create Bellhop's socket."),
        (ENOENT, "Bellhop's support folder isn't writable."),
        (ENOTDIR, "Bellhop's support folder isn't writable."),
        (EROFS, "Bellhop's support folder isn't writable."),
        (ENAMETOOLONG, "Bellhop's support folder isn't writable."),
        (EEXIST, "Bellhop couldn't create its socket (error \(EEXIST))."),
        (EIO, "Bellhop couldn't create its socket (error \(EIO))."),
    ])
    func externalSocketFailureGetsRedactedReason(code: Int32, reason: String) {
        let mapped = StatusNotice.socketReason(ExternalEventServer.Failure(call: "directory", code: code))
        #expect(mapped == reason)
        #expect(!mapped.contains("/"))
    }

    @Test func unknownErrorForExternalSocketNeverExposesPathText() {
        let err = NSError(domain: "test", code: 9, userInfo: [NSLocalizedDescriptionKey: "/private/secret/external.sock"])
        let reason = StatusNotice.socketReason(err)
        #expect(reason == "Bellhop couldn't create its socket.")
        #expect(!reason.contains("/private"))
        #expect(!reason.contains("external.sock"))
    }

    @Test func controllerRaisesRetriesAndClearsExternalSocketNotice() {
        let rig = Rig()
        var externalRetries = 0
        rig.controller.retryExternalSocket = { externalRetries += 1 }

        // Clicking retry with no active notice does nothing.
        rig.controller.perform(.notice(.retryExternalSocket))
        #expect(externalRetries == 0)

        rig.controller.externalSocketResult(ExternalEventServer.Failure(call: "chmod", code: EACCES))
        #expect(rig.kinds == [.externalSocketFailed])
        #expect(rig.controller.ui.notices.items[0].detail == "No permission to create Bellhop's socket.")

        // Under settings, notice actions are suppressed.
        rig.controller.set(.expanded, opener: .click)
        rig.controller.ui.settingsOpen = true
        rig.controller.perform(.notice(.retryExternalSocket))
        #expect(externalRetries == 0)

        // Outside settings, retry invokes the wired closure.
        rig.controller.ui.settingsOpen = false
        rig.controller.perform(.notice(.retryExternalSocket))
        #expect(externalRetries == 1)

        // Nil result clears the notice cleanly.
        rig.controller.externalSocketResult(nil)
        #expect(rig.kinds.isEmpty)
    }

    @Test func showExternalSignalsDefaultsToFalseInFreshDefaultsSuite() throws {
        let suiteName = "dev.bellhop.tests.external-signals-pref.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!Prefs.showExternalSignals(in: defaults))
        Prefs.setShowExternalSignals(true, in: defaults)
        #expect(Prefs.showExternalSignals(in: defaults))
        Prefs.setShowExternalSignals(false, in: defaults)
        #expect(!Prefs.showExternalSignals(in: defaults))
    }
}

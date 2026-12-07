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
        #expect(!watch(disk: BundleVersion(short: "0.2.0", build: "7")).needsRestart())
    }

    @Test(arguments: [("0.3.0", "7"), ("0.2.0", "8"), ("0.1.0", "7")])
    func aDifferentVersionOrBuildOnDiskNeedsARestart(short: String, build: String) {
        #expect(watch(disk: BundleVersion(short: short, build: build)).needsRestart())
    }

    @Test func aBundleThatIsGoneNeedsNothing() {
        #expect(!watch(disk: nil).needsRestart())
    }

    @Test func theTimerAsksNoMoreOftenThanEveryFiveMinutes() {
        #expect(UpdateWatch.pollInterval >= 300)
    }

    @Test func theWatchReadsTheDiskEachTimeItIsAsked() {
        var reads = [BundleVersion?]([nil, running, BundleVersion(short: "0.3.0", build: "8")])
        let w = UpdateWatch(running: running, readDisk: { reads.removeFirst() })
        #expect([w.needsRestart(), w.needsRestart(), w.needsRestart()] == [false, false, true])
    }
}

@Suite struct BundleVersionTests {
    private func bundle(plist: [String: Any]?, raw: String? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory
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
        #expect(BundleVersion.onDisk(bundleURL: FileManager.default.temporaryDirectory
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
        #expect(command.arguments == ["-c", AppRelauncher.script, "bellhop-relaunch", "4242", "/Applications/Bellhop.app"])
        #expect(AppRelauncher.script.contains("kill -0 \"$1\""))
        #expect(AppRelauncher.script.contains("exec /usr/bin/open -n \"$2\""))
    }

    @Test func aPathIsAnArgumentNeverPartOfTheScript() {
        let odd = URL(fileURLWithPath: "/Volumes/My Disk/it's; rm -rf ~/Bellhop.app")
        let command = AppRelauncher.command(bundleURL: odd, waitingFor: 1)
        #expect(command.arguments.last == odd.path)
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
                                       spawn: { events.append("spawn \($0.arguments.suffix(2).joined(separator: " "))") },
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
        #expect(StatusNotice.restartAfterUpdate.button == ("Restart", .restart))
        let socket = StatusNotice.eventSocketFailed(reason: "Another copy may be running.")
        #expect(socket.title == "Bellhop can't receive session events")
        #expect(socket.detail == "Another copy may be running.")
        #expect(socket.button == ("Try Again", .retrySocket))
    }

    @Test(arguments: [
        (EADDRINUSE, "Another copy may be running."),
        (EACCES, "Bellhop can't write to its support folder."),
        (EPERM, "Bellhop can't write to its support folder."),
        (ENOENT, "Bellhop's support folder is missing."),
        (ENAMETOOLONG, "The socket's path is too long."),
        (EIO, "The bind call failed (error \(EIO))."),
    ])
    func aBindFailureGetsAShortReason(code: Int32, reason: String) {
        #expect(StatusNotice.socketReason(EventServer.Failure(call: "bind", code: code)) == reason)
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
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-notice-\(UUID().uuidString).json")
        let codex = CodexHooks(binary: "/x/bellhop-hook", hooksURL: { file }, runner: { _, _, completion in completion(0, "") })
        controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: codex)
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
    static let inUse = EventServer.Failure(call: "bind", code: EADDRINUSE)
}

@MainActor
@Suite struct UpdateNoticeTests {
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
    @Test func aBindFailureRaisesTheNoticeWithItsReason() {
        let rig = Rig()
        rig.binds = [Rig.inUse]
        rig.attempt()
        #expect(rig.kinds == [.eventSocketFailed])
        #expect(rig.controller.ui.notices.items[0].detail == "Another copy may be running.")
    }

    @Test func aBindThatWorksRaisesNothing() {
        let rig = Rig()
        rig.attempt()
        #expect(rig.kinds.isEmpty && rig.bindAttempts == 1)
    }

    @Test func tryAgainRetriesAndASuccessClearsTheNotice() {
        let rig = Rig()
        rig.binds = [Rig.inUse, nil]
        rig.attempt()
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.retries == 1 && rig.bindAttempts == 2)
        #expect(rig.kinds.isEmpty)
    }

    @Test func aFailedRetryKeepsTheNoticeAndUpdatesItsReason() {
        let rig = Rig()
        rig.binds = [Rig.inUse, EventServer.Failure(call: "bind", code: EACCES)]
        rig.attempt()
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.kinds == [.eventSocketFailed])
        #expect(rig.controller.ui.notices.items[0].detail == "Bellhop can't write to its support folder.")
    }

    @Test func tryAgainWithNoNoticeRetriesNothing() {
        let rig = Rig()
        rig.controller.perform(.notice(.retrySocket))
        #expect(rig.retries == 0)
    }

    @Test func theClosedIslandOpensItselfOnceForTheNoticeAndNotForTheRetry() {
        let rig = Rig()
        rig.binds = [Rig.inUse, Rig.inUse]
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
        rig.binds = [Rig.inUse, nil, Rig.inUse]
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
        rig.binds = [Rig.inUse]
        rig.attempt()
        #expect(rig.scheduled.isEmpty)
        #expect(rig.controller.ui.mode == .expanded)
    }
}

@MainActor
@Suite struct NoticesAreNotSessionsTests {
    private func rigWithBothNotices() -> Rig {
        let rig = Rig()
        rig.disk = BundleVersion(short: "0.3.0", build: "8")
        rig.binds = [Rig.inUse]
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
    @Test func theLineNamesTheShortcut() {
        #expect(SystemRows.hotKeyUnavailableLine() == "Control-Option-B is in use by another app")
    }

    @Test func aFailedRegistrationShowsInGeneralAndASuccessDoesNot() {
        let rig = Rig()
        rig.controller.wireSettings()
        #expect(rig.controller.settingsModel?.systemState.hotKeyUnavailable == false)
        rig.controller.hotKeyRegistration(succeeded: false)
        #expect(rig.controller.settingsModel?.systemState.hotKeyUnavailable == true)
        rig.controller.hotKeyRegistration(succeeded: true)
        #expect(rig.controller.settingsModel?.systemState.hotKeyUnavailable == false)
    }

    @Test func aFailureBeforeSettingsWereOpenedIsThereWhenTheyOpen() {
        let rig = Rig()
        rig.controller.hotKeyRegistration(succeeded: false)
        #expect(rig.controller.settingsModel == nil)
        rig.controller.wireSettings()
        #expect(rig.controller.settingsModel?.systemState.hotKeyUnavailable == true)
    }

    @Test func aFailedRegistrationRaisesNoIslandNotice() {
        let rig = Rig()
        rig.controller.hotKeyRegistration(succeeded: false)
        #expect(rig.kinds.isEmpty)
    }
}

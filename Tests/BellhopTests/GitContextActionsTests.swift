import AppKit
import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// The right-click menu's Git actions, the General switch's effect on the
/// watcher, and the island telling the watcher when it is expanded. No real gh runs: the CLI is a
/// fake that records its calls.
@MainActor
@Suite struct GitContextActionsTests {
    private final class Box<T> { var value: T; init(_ v: T) { value = v } }

    private final class FakeGH {
        var calls: [String] = []
        var pending: [(Data?) -> Void] = []
        var cli: GitHubCLI {
            GitHubCLI(isInstalled: { true }, list: { directory, done in
                self.calls.append(directory)
                self.pending.append(done)
            })
        }
    }

    private struct Rig {
        let fixture = GitFixture()
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let controller: IslandController
        let opened = Box<[URL]>([])
        let external = Box<[URL]>([])
        let copied = Box<[String]>([])
        let prefs = Box<Bool>(true)
        let gh = FakeGH()
        let watcher: PullRequestWatcher

        init() {
            _ = TestEnv.support
            let controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                              taskUsage: tempTaskUsage())
            self.controller = controller
            let (opened, external, copied, prefs) = (opened, external, copied, prefs)
            controller.openPullRequest = { opened.value.append($0) }
            controller.openExternal = { external.value.append($0) }
            controller.copyText = { copied.value.append($0) }
            controller.scheduleClose = { _, _ in }
            controller.runHooks = { _, completion in completion(1, "") }
            var general = fakeGeneralControls()
            general.showPullRequests = { prefs.value }
            general.setShowPullRequests = { prefs.value = $0 }
            controller.approvalHooks = fakeApprovalHooks()
            controller.localApproval = fakeLocalApproval()
            controller.general = general
            watcher = PullRequestWatcher(store: store, cli: gh.cli)
            controller.pullRequests = watcher
        }

        /// A live session in a fake checkout whose HEAD is `head`.
        @discardableResult
        func session(_ id: String, head: String = "ref: refs/heads/feat/x\n", in name: String = "repo") -> URL {
            let repo = fixture.repo(name, head: head)
            store.ingest(envelope("SessionStart", session: id, cwd: repo.path))
            return repo
        }

        func pull(_ number: Int = 27, draft: Bool = false, branch: String = "feat/x", repository: URL) {
            let url = URL(string: "https://github.com/o/r/pull/\(number)")!
            store.setPullRequests([branch: PullRequest(number: number, isDraft: draft, url: url)],
                                  forRepository: repository.path)
        }

        func titles(_ id: String?) -> [String] {
            controller.makeMenu(removing: id).items.filter { !$0.isSeparatorItem }.map(\.title)
        }

        func choose(_ title: String, removing id: String) throws {
            let item = try #require(controller.makeMenu(removing: id).item(withTitle: title))
            _ = (item.target as AnyObject).perform(item.action!, with: item)
        }

        func enableComposer(mode: IslandMode = .expanded) {
            controller.pullRequests = nil
            controller.ui.taskUsage = controller.taskUsage
            controller.ui.newTaskModel = controller.newTaskModel
            controller.set(mode, opener: mode == .peek ? .peek : .click)
        }
    }

    // MARK: Opened pull requests

    /// Session `a`, on `main` in `repo`, that opened `links`.
    private func opener(_ links: [String], rig: Rig) {
        rig.session("a", head: "ref: refs/heads/main\n")
        rig.store.setShowsOpenedPullRequests(true)
        rig.store.ingest(envelope("PostToolUse", session: "a", ts: 1,
                                  extra: [HookDialect.openedPullRequestsKey: links]))
    }

    private func submenu(_ menu: NSMenu, _ title: String) throws -> NSMenu {
        try #require(menu.item(withTitle: title)?.submenu)
    }

    private func choose(_ item: NSMenuItem) {
        _ = (item.target as AnyObject).perform(item.action!, with: item)
    }

    @Test func oneOpenedPullRequestHasTheTwoPlainEntries() throws {
        let rig = Rig()
        opener(["https://github.com/o/r/pull/7"], rig: rig)
        #expect(rig.titles("a").prefix(2) == ["Open Pull Request #7", "Copy PR Link"])
        try rig.choose("Open Pull Request #7", removing: "a")
        try rig.choose("Copy PR Link", removing: "a")
        #expect(rig.opened.value.map(\.absoluteString) == ["https://github.com/o/r/pull/7"])
        #expect(rig.copied.value == ["https://github.com/o/r/pull/7"])
    }

    @Test func severalPullRequestsGetASubmenuForEachAction() throws {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        rig.store.setShowsOpenedPullRequests(true)
        rig.store.ingest(envelope("PostToolUse", session: "a", ts: 1, extra: [
            HookDialect.openedPullRequestsKey: ["https://github.com/o/r/pull/7", "https://github.com/o/r/pull/8"]]))
        #expect(rig.titles("a").prefix(3) == ["Open Pull Request", "Copy PR Link", "Copy Branch Name"])
        let menu = rig.controller.makeMenu(removing: "a")
        let open = try submenu(menu, "Open Pull Request"), copy = try submenu(menu, "Copy PR Link")
        #expect(open.items.map(\.title) == ["#27", "#8", "#7"])
        #expect(copy.items.map(\.title) == open.items.map(\.title))
        choose(open.items[1])
        choose(copy.items[2])
        choose(open.items[0])
        #expect(rig.opened.value.map(\.lastPathComponent) == ["8", "27"])
        #expect(rig.copied.value == ["https://github.com/o/r/pull/7"])
    }

    @Test func entriesFromSeveralRepositoriesNameThemAndSaySoWhenTheNameIsShared() throws {
        let rig = Rig()
        opener(["https://github.com/o/r/pull/1", "https://github.com/o/tool/pull/2",
                "https://github.com/fork/tool/pull/3"], rig: rig)
        let titles = try submenu(rig.controller.makeMenu(removing: "a"), "Open Pull Request").items.map(\.title)
        #expect(titles == ["fork/tool #3", "o/tool #2", "r #1"])
    }

    @Test func anEntryForALinkThatWentAwayDoesNothing() throws {
        let rig = Rig()
        opener(["https://github.com/o/r/pull/7", "https://github.com/o/r/pull/8"], rig: rig)
        let menu = rig.controller.makeMenu(removing: "a")
        let gone = try [submenu(menu, "Open Pull Request"), submenu(menu, "Copy PR Link")].map { $0.items[0] }
        rig.store.setShowsOpenedPullRequests(false)
        gone.forEach(choose)
        #expect(rig.opened.value.isEmpty && rig.copied.value.isEmpty)
        rig.store.setShowsOpenedPullRequests(true)
        rig.store.dismiss("a")
        gone.forEach(choose)
        #expect(rig.opened.value.isEmpty && rig.copied.value.isEmpty)
    }

    @Test func anEntryChosenAfterCountsOnlyDoesNothing() throws {
        let rig = Rig()
        opener(["https://github.com/o/r/pull/7", "https://github.com/o/r/pull/8"], rig: rig)
        let menu = rig.controller.makeMenu(removing: "a")
        let stale = try [submenu(menu, "Open Pull Request"), submenu(menu, "Copy PR Link")].map { $0.items[0] }
        let share = rig.controller.makeMenu()
        share.performActionForItem(at: try #require(share.items.firstIndex { $0.title == "Share Counts Only" }))
        stale.forEach(choose)
        #expect(rig.opened.value.isEmpty && rig.copied.value.isEmpty)
        let restore = rig.controller.makeMenu()
        restore.performActionForItem(at: try #require(restore.items.firstIndex { $0.title == "Restore Details" }))
        rig.controller.ui.privacy = .details
        stale.forEach(choose)
        #expect(rig.opened.value.isEmpty && rig.copied.value.isEmpty, "details are back, the old menu is not")
        try submenu(rig.controller.makeMenu(removing: "a"), "Copy PR Link").performActionForItem(at: 0)
        #expect(rig.copied.value == ["https://github.com/o/r/pull/8"])
    }

    // MARK: Menu

    @Test func aRowWithAPullRequestAndABranchListsItsGitActionsBeforeRemove() {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        #expect(rig.titles("a").prefix(6) == ["Open Pull Request #27", "Copy PR Link", "Copy Branch Name",
                                             "Copy Worktree Path", "Mark for Follow-up", "Remove session"])
        let menu = rig.controller.makeMenu(removing: "a")
        #expect(menu.items[6].isSeparatorItem, "the separator still follows Remove session")
    }

    @Test func aDraftsTitleHasNoDraftInIt() {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(31, draft: true, repository: repo)
        #expect(rig.titles("a").first == "Open Pull Request #31")
    }

    @Test func choosingOpenHandsThePullRequestsURLToItsOwnSeamAndNeverToOpenExternal() throws {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        try rig.choose("Open Pull Request #27", removing: "a")
        #expect(rig.opened.value == [URL(string: "https://github.com/o/r/pull/27")!])
        #expect(rig.external.value.isEmpty)
        #expect(rig.copied.value.isEmpty)
    }

    @Test func choosingCopyPutsTheBranchNameOnThePasteboardSeam() throws {
        let rig = Rig()
        let repo = rig.session("a", head: "ref: refs/heads/feat/ünï-x\n")
        rig.pull(branch: "feat/ünï-x", repository: repo)
        try rig.choose("Copy Branch Name", removing: "a")
        #expect(rig.copied.value == ["feat/ünï-x"])
        #expect(rig.opened.value.isEmpty)
    }

    @Test func copyActionsUseTheLinkedCheckoutRootAndItsCachedPullRequestURL() throws {
        let rig = Rig()
        let main = rig.fixture.repo("repo")
        let worktree = rig.fixture.worktree("linked checkout", of: main, name: "linked",
                                          head: "ref: refs/heads/feat/x\n")
        let cwd = rig.fixture.dir("linked checkout/Sources/App")
        rig.store.ingest(envelope("SessionStart", session: "a", cwd: cwd.path))
        rig.pull(repository: main)
        try rig.choose("Copy Worktree Path", removing: "a")
        try rig.choose("Copy PR Link", removing: "a")
        #expect(rig.copied.value == [worktree.path, "https://github.com/o/r/pull/27"])
        #expect(rig.opened.value.isEmpty && rig.external.value.isEmpty && rig.gh.calls.isEmpty)
    }

    @Test func aRowOnMainOffersTheCopyAndNoOpenItemWithoutAPullRequest() throws {
        let rig = Rig()
        rig.session("a", head: "ref: refs/heads/main\n")
        #expect(rig.titles("a").prefix(4) == ["Copy Branch Name", "Copy Worktree Path", "Mark for Follow-up", "Remove session"])
        try rig.choose("Copy Branch Name", removing: "a")
        #expect(rig.copied.value == ["main"])
    }

    @Test func aRowWithNoPullRequestHasNeitherPullRequestAction() {
        let rig = Rig()
        rig.session("a")
        #expect(rig.titles("a").first == "Copy Branch Name")
        #expect(!rig.titles("a").contains { $0.hasPrefix("Open Pull Request") || $0 == "Copy PR Link" })
    }

    @Test func aDetachedRowOffersThePathWithoutABranch() throws {
        let rig = Rig()
        let repo = rig.session("a", head: String(repeating: "1a2b3c4d", count: 5) + "\n")
        #expect(rig.store.sessions["a"]?.checkout?.head == .detached("1a2b3c4"))
        #expect(rig.titles("a").prefix(3) == ["Copy Worktree Path", "Mark for Follow-up", "Remove session"])
        #expect(!rig.titles("a").contains("Copy Branch Name"))
        try rig.choose("Copy Worktree Path", removing: "a")
        #expect(rig.copied.value == [repo.path])
    }

    @Test func aRowWithNoCheckoutOmitsTheCopyActions() {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        #expect(rig.titles("a").prefix(2) == ["Mark for Follow-up", "Remove session"])
        #expect(!rig.titles("a").contains { $0.hasPrefix("Copy ") })
    }

    @Test func aHistoryRowAndTheEmptyAreaGetNoGitActions() {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        for titles in [rig.titles(nil), rig.titles("history-only")] {
            #expect(!titles.contains { $0.hasPrefix("Copy ") || $0.hasPrefix("Open Pull Request") })
        }
    }

    @Test func aPullRequestThatWentAwayWhileTheMenuWasOpenOpensNothing() throws {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Open Pull Request #27"))
        rig.store.setPullRequests(nil, forRepository: repo.path)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.opened.value.isEmpty && rig.external.value.isEmpty)
    }

    @Test func copyingAPullRequestReadsTheCurrentLink() throws {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Copy PR Link"))
        rig.pull(31, repository: repo)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.copied.value == ["https://github.com/o/r/pull/31"])

        rig.store.setPullRequests(nil, forRepository: repo.path)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.copied.value == ["https://github.com/o/r/pull/31"])
    }

    @Test func aDeletedWorktreeIsUnavailableEvenWithCachedCheckoutMetadata() throws {
        let rig = Rig()
        let repo = rig.session("a")
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Copy Worktree Path"))
        try FileManager.default.removeItem(at: repo)
        #expect(rig.store.sessions["a"]?.checkout?.path == repo.path)
        #expect(!rig.titles("a").contains("Copy Worktree Path"))
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.copied.value.isEmpty)
    }

    @Test func aRowRemovedWhileTheMenuWasOpenCopiesNothing() throws {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        let menu = rig.controller.makeMenu(removing: "a")
        let items = try ["Copy Branch Name", "Copy Worktree Path", "Copy PR Link"].map { title in
            try #require(menu.item(withTitle: title))
        }
        rig.store.dismiss("a")
        for item in items { _ = (item.target as AnyObject).perform(item.action!, with: item) }
        #expect(rig.copied.value.isEmpty)
    }

    @Test func followUpMenuMarksACurrentSessionAndShowsTheLiveCount() throws {
        let rig = Rig()
        rig.session("a")
        rig.session("b")
        #expect(!rig.titles(nil).contains { $0.hasPrefix("Show Follow-ups") })
        #expect(!rig.titles("history-only").contains("Mark for Follow-up"))
        try rig.choose("Mark for Follow-up", removing: "a")
        try rig.choose("Mark for Follow-up", removing: "b")
        let activity = "A new prompt changed the session"
        rig.store.ingest(envelope("UserPromptSubmit", session: "a", ts: 3, extra: ["prompt": activity]))
        #expect(rig.store.sessions["a"]?.markedForFollowUp == true)
        #expect(rig.titles("a").contains("Clear Follow-up"))
        #expect(!rig.titles("a").contains("Mark for Follow-up"))
        #expect(rig.titles(nil).contains("Show Follow-ups (2)"))
        try rig.choose("Clear Follow-up", removing: "a")
        #expect(rig.store.sessions["a"]?.markedForFollowUp == false)
        #expect(rig.titles(nil).contains("Show Follow-ups (1)"))
        rig.store.ingest(envelope("SessionEnd", session: "b", ts: 4))
        #expect(!rig.titles(nil).contains { $0.hasPrefix("Show Follow-ups") })
    }

    @Test func followUpAndRemoveCommandsFromAnOldMenuIgnoreAReplacement() throws {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        let menu = rig.controller.makeMenu(removing: "a")
        let mark = try #require(menu.item(withTitle: "Mark for Follow-up"))
        let remove = try #require(menu.item(withTitle: "Remove session"))
        rig.store.remove("a")
        _ = (mark.target as AnyObject).perform(mark.action!, with: mark)
        #expect(rig.store.followUpCount == 0)

        rig.store.ingest(envelope("SessionStart", session: "a"))
        _ = (mark.target as AnyObject).perform(mark.action!, with: mark)
        _ = (remove.target as AnyObject).perform(remove.action!, with: remove)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == false)
        try rig.choose("Mark for Follow-up", removing: "a")
        let clear = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Clear Follow-up"))
        var replacement = envelope("SessionStart", session: "a", ts: 2)
        replacement["agent"] = "codex"
        rig.store.ingest(replacement)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == false)
        try rig.choose("Mark for Follow-up", removing: "a")
        _ = (clear.target as AnyObject).perform(clear.action!, with: clear)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == true)
    }

    @Test(arguments: [100, 101])
    func aNewClaudeProcessClearsFollowUpAndInvalidatesItsMenu(_ nextPID: Int) throws {
        let rig = Rig()
        var first = envelope("SessionStart", session: "a", pid: 100)
        first["pid_started"] = 20
        rig.store.ingest(first)
        try rig.choose("Mark for Follow-up", removing: "a")
        let clear = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Clear Follow-up"))

        var next = envelope("SessionStart", session: "a", ts: 2, pid: nextPID, extra: ["source": "resume"])
        next["pid_started"] = nextPID == 100 ? 25 : 20
        rig.store.ingest(next)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == false)
        try rig.choose("Mark for Follow-up", removing: "a")
        _ = (clear.target as AnyObject).perform(clear.action!, with: clear)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == true)
    }

    @Test func aNewClaudeProcessClearsFollowUpWhenItsPromptOvertakesSessionStart() throws {
        let rig = Rig()
        var first = envelope("SessionStart", session: "a", pid: 100)
        first["pid_started"] = 20
        rig.store.ingest(first)
        let mark = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Mark for Follow-up"))
        try rig.choose("Mark for Follow-up", removing: "a")

        var prompt = envelope("UserPromptSubmit", session: "a", ts: 3, pid: 101, extra: ["prompt": "Continue"])
        prompt["pid_started"] = 25
        rig.store.ingest(prompt)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == false)
        _ = (mark.target as AnyObject).perform(mark.action!, with: mark)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == false)
        try rig.choose("Mark for Follow-up", removing: "a")

        var start = envelope("SessionStart", session: "a", ts: 2, pid: 101, extra: ["source": "resume"])
        start["pid_started"] = 25
        rig.store.ingest(start)
        #expect(rig.store.sessions["a"]?.markedForFollowUp == true)
    }

    @Test func claudeActivityKeepsTheFollowUp() throws {
        let events = [
            envelope("SessionStart", session: "a", pid: 101),
            envelope("SessionStart", session: "a", ts: 2, pid: 101, extra: ["source": "compact"]),
            envelope("SessionStart", session: "a", ts: 2, pid: 101, extra: ["agent_id": "worker"]),
            envelope("PostToolUse", session: "a", ts: 2, pid: 101),
            envelope("SessionStart", session: "a", ts: 2, pid: 100),
        ]
        for next in events {
            let rig = Rig()
            var first = envelope("SessionStart", session: "a", pid: 100)
            first["pid_started"] = 20
            rig.store.ingest(first)
            try rig.choose("Mark for Follow-up", removing: "a")
            rig.store.ingest(next)
            #expect(rig.store.sessions["a"]?.markedForFollowUp == true)
        }
    }

    @Test func showFollowUpsOpensFinderAndCanReplaceAnExistingQuery() throws {
        let rig = Rig()
        rig.session("a")
        rig.session("b")
        try rig.choose("Mark for Follow-up", removing: "a")
        let controller = rig.controller
        #expect(controller.ui.mode == .collapsed)
        let show = try #require(controller.makeMenu().item(withTitle: "Show Follow-ups (1)"))
        _ = (show.target as AnyObject).perform(show.action!, with: show)
        #expect(controller.ui.mode == .expanded && controller.ui.finderOpen)
        #expect(!controller.userOpened)
        #expect(controller.ui.finderQuery == "is:follow-up ")
        #expect(controller.keyRows() == [.jump("a")])

        controller.ui.finderQuery = "other"
        _ = (show.target as AnyObject).perform(show.action!, with: show)
        #expect(controller.ui.finderQuery == "is:follow-up ")
        try rig.choose("Clear Follow-up", removing: "a")
        controller.perform(.find)
        _ = (show.target as AnyObject).perform(show.action!, with: show)
        #expect(!controller.ui.finderOpen)
    }

    @Test func newTaskHereUsesTheSessionsWorkingDirectoryAndPreservesTheDraft() throws {
        let rig = Rig()
        let main = rig.fixture.repo("repo")
        rig.fixture.worktree("linked checkout", of: main, name: "linked", head: "ref: refs/heads/feat/x\n")
        let cwd = rig.fixture.dir("linked checkout/Sources/App")
        var event = envelope("SessionStart", session: "a", cwd: cwd.path)
        event["agent"] = "codex"
        rig.store.ingest(event)
        rig.controller.ui.peekID = "a"
        rig.enableComposer(mode: .peek)

        let model = rig.controller.newTaskModel
        model.prompt = "Keep this draft"
        var launches: [TaskLaunch] = []
        rig.controller.startTask = { task, _, _ in launches.append(task) }
        try rig.choose("New Task Here…", removing: "a")
        #expect(rig.controller.ui.mode == .expanded && rig.controller.ui.newTaskOpen)
        #expect(model.folder == cwd.path && model.harness == .codex)
        #expect(model.prompt == "Keep this draft")
        #expect(launches.isEmpty)

        rig.controller.perform(.newTask(.launch))
        #expect(launches.count == 1)
        #expect(launches.first?.cwd == cwd.path && launches.first?.harness == .codex)
        #expect(launches.first?.prompt == "Keep this draft")
    }

    @Test func newTaskHereHoldsTheIslandUntilThePointerReturns() throws {
        let rig = Rig()
        rig.session("a")
        let controller = rig.controller
        let outside = NSPoint(x: -5000, y: -5000)
        var pointer = outside
        controller.pointerLocation = { pointer }
        controller.buildWindow()
        let panel = try #require(controller.islandPanel)
        panel.ordersFront = false
        rig.enableComposer()
        let item = try #require(controller.makeMenu(removing: "a").item(withTitle: "New Task Here…"))
        var close: DispatchWorkItem?
        controller.scheduleClose = { _, work in close = work }
        controller.presentSettingsMenu = { _ in
            _ = (item.target as AnyObject).perform(item.action!, with: item)
        }

        controller.statusItemClicked(secondary: true)
        try #require(close).perform()
        try #require(controller.ui.mode == .expanded && controller.ui.newTaskOpen)

        pointer = NSPoint(x: panel.frame.midX, y: panel.frame.maxY - 8)
        controller.refreshPointer()
        try #require(controller.ui.hovering)
        close = nil
        pointer = outside
        controller.refreshPointer()
        try #require(close).perform()
        #expect(controller.ui.mode == .collapsed && !controller.ui.newTaskOpen)
    }

    @Test func newTaskHereIsOnlyOfferedForASupportedAgentWithAnAvailableFolder() {
        let rig = Rig()
        let folder = rig.fixture.dir("folder")
        rig.store.ingest(envelope("SessionStart", session: "claude", cwd: folder.path))
        var unsupported = envelope("SessionStart", session: "agy", cwd: folder.path)
        unsupported["agent"] = "agy"
        rig.store.ingest(unsupported)
        rig.store.ingest(envelope("SessionStart", session: "missing"))
        rig.enableComposer()

        #expect(rig.store.sessions["agy"]?.agent == "agy")
        #expect(rig.store.sessions["claude"]?.checkout == nil)
        #expect(rig.titles("claude").contains("New Task Here…"))
        for id in ["agy", "missing", "history-only"] {
            #expect(!rig.titles(id).contains("New Task Here…"))
        }
    }

    @Test func anOpenMenuCannotSeedFromAnUnavailableFolderOrARemovedSession() throws {
        let rig = Rig()
        let repo = rig.session("deleted-folder")
        rig.session("removed-session", in: "other")
        rig.enableComposer()
        let item = try #require(rig.controller.makeMenu(removing: "deleted-folder").item(withTitle: "New Task Here…"))
        let other = try #require(rig.controller.makeMenu(removing: "removed-session").item(withTitle: "New Task Here…"))
        try FileManager.default.removeItem(at: repo)
        rig.store.dismiss("removed-session")

        for action in [item, other] { _ = (action.target as AnyObject).perform(action.action!, with: action) }
        #expect(!rig.controller.ui.newTaskOpen)
        #expect(rig.controller.newTaskModel.folder == nil)
    }

    @Test func anOpenMenuCannotSeedWhileTheDraftIsChoosingAFolderOrLaunching() throws {
        let rig = Rig()
        rig.session("a")
        rig.enableComposer()
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "New Task Here…"))
        let current = rig.fixture.dir("draft")
        let model = rig.controller.newTaskModel
        model.seedTask(folder: current.path, harness: .claude)
        model.prompt = "Existing draft"
        try #require(model.beginChoosing())
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(!rig.controller.ui.newTaskOpen)
        #expect(model.folder == current.path)

        model.finishChoosing(nil)
        model.launch(using: { _, _, _ in }, didLaunch: {})
        try #require(model.launching)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(!rig.controller.ui.newTaskOpen)
        #expect(model.folder == current.path && model.prompt == "Existing draft")
    }

    // MARK: The watcher

    @Test func theIslandTellsTheWatcherWhenItIsExpandedAndAPeekIsNotExpanded() {
        let rig = Rig()
        rig.session("a")
        #expect(!rig.watcher.expanded)
        rig.controller.set(.peek, opener: .peek)
        #expect(!rig.watcher.expanded)
        #expect(rig.gh.calls.isEmpty, "a peek starts no gh call")
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.watcher.expanded)
        #expect(rig.gh.calls.count == 1)
        rig.controller.set(.peek, opener: .peek)
        #expect(!rig.watcher.expanded)
        rig.controller.set(.expanded, opener: .click)
        rig.controller.set(.collapsed)
        #expect(!rig.watcher.expanded)
    }

    @Test func theSwitchStoresThePreferenceAndTurnsTheWatcherOffAndOn() {
        let rig = Rig()
        let repo = rig.session("a")
        rig.controller.set(.expanded, opener: .click)
        rig.gh.pending.removeFirst()(ghJSON([(27, "feat/x", false)]))
        #expect(rig.store.sessions["a"]?.pullRequest?.number == 27)

        rig.controller.runSettingsEffect(.setShowPullRequests(false))
        #expect(!rig.prefs.value && !rig.watcher.enabled)
        #expect(rig.store.sessions["a"]?.pullRequest == nil, "turning it off removes every number")
        rig.watcher.refresh()
        #expect(rig.gh.calls.count == 1, "off: no further gh call")

        rig.controller.runSettingsEffect(.setShowPullRequests(true))
        #expect(rig.prefs.value && rig.watcher.enabled)
        #expect(rig.gh.calls == [repo.path, repo.path], "turning it on forgets the two-minute floor")
    }

    @Test func theControllerWorksWithNoWatcher() {
        let rig = Rig()
        rig.controller.pullRequests = nil
        rig.controller.set(.expanded, opener: .click)
        rig.controller.runSettingsEffect(.setShowPullRequests(false))
        rig.controller.set(.collapsed)
        #expect(!rig.prefs.value)
    }

    @Test func thePreferenceIsOnUnlessStoredOff() {
        let key = "showPullRequests"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(Prefs.showPullRequests)
        Prefs.showPullRequests = false
        #expect(!Prefs.showPullRequests)
        Prefs.showPullRequests = true
        #expect(Prefs.showPullRequests)
    }

    @Test func theRowReadsOnOnlyWhileThePreferenceIsOnAndGhIsFound() {
        var state = SystemSettingsState()
        #expect(!state.pullRequestsOn, "nothing is found until the controller reads it")
        state.githubCLIFound = true
        #expect(state.pullRequestsOn, "on by default once gh is found")
        state.showPullRequests = false
        #expect(!state.pullRequestsOn)
        state.showPullRequests = true
        state.githubCLIFound = false
        #expect(!state.pullRequestsOn)
    }
}

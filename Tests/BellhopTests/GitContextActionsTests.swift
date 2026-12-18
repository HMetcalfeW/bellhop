import AppKit
import Foundation
import Testing
@testable import Bellhop

/// The right-click menu's pull request and branch items, the General switch's effect on the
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
    }

    // MARK: Menu

    @Test func aRowWithAPullRequestAndABranchListsOpenCopyRemoveInOrder() {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        #expect(rig.titles("a").prefix(3) == ["Open Pull Request #27", "Copy Branch Name", "Remove session"])
        let menu = rig.controller.makeMenu(removing: "a")
        #expect(menu.items[3].isSeparatorItem, "the separator still follows Remove session")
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

    @Test func aRowOnMainOffersTheCopyAndNoOpenItemWithoutAPullRequest() throws {
        let rig = Rig()
        rig.session("a", head: "ref: refs/heads/main\n")
        #expect(rig.titles("a").prefix(2) == ["Copy Branch Name", "Remove session"])
        try rig.choose("Copy Branch Name", removing: "a")
        #expect(rig.copied.value == ["main"])
    }

    @Test func aRowWithNoPullRequestHasNoOpenItem() {
        let rig = Rig()
        rig.session("a")
        #expect(rig.titles("a").first == "Copy Branch Name")
        #expect(!rig.titles("a").contains { $0.hasPrefix("Open Pull Request") })
    }

    @Test func aDetachedRowHasNoCopyItem() {
        let rig = Rig()
        rig.session("a", head: String(repeating: "1a2b3c4d", count: 5) + "\n")
        #expect(rig.store.sessions["a"]?.checkout?.head == .detached("1a2b3c4"))
        #expect(rig.titles("a").first == "Remove session")
        #expect(!rig.titles("a").contains("Copy Branch Name"))
    }

    @Test func aRowWithNoCheckoutHasNeitherItem() {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "a"))
        #expect(rig.titles("a").first == "Remove session")
    }

    @Test func aHistoryRowAndTheEmptyAreaGetNeitherItem() {
        let rig = Rig()
        let repo = rig.session("a")
        rig.pull(repository: repo)
        for titles in [rig.titles(nil), rig.titles("history-only")] {
            #expect(!titles.contains("Copy Branch Name") && !titles.contains { $0.hasPrefix("Open Pull Request") })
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

    @Test func aRowRemovedWhileTheMenuWasOpenCopiesNothing() throws {
        let rig = Rig()
        rig.session("a")
        let item = try #require(rig.controller.makeMenu(removing: "a").item(withTitle: "Copy Branch Name"))
        rig.store.dismiss("a")
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.copied.value.isEmpty)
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

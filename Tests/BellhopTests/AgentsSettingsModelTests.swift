import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// The app target declares its own `Harness`, so these tests use `AgentHarness`, which is
// `BellhopSupport.Harness` under a name that cannot clash.

private func reading(_ id: String, _ value: HarnessValue?, instance: String? = nil, origin: HarnessLayer? = .user,
                     layers: [HarnessLayerValue]? = nil, locked: Bool = false) -> HarnessReading {
    HarnessReading(id: id, instance: instance, value: value, origin: value == nil ? nil : origin,
                   layers: layers ?? (value.flatMap { value in origin.map { [HarnessLayerValue(layer: $0, value: value)] } } ?? []),
                   locked: locked, inUserFile: instance == nil ? nil : true)
}

private func snap(_ harness: AgentHarness, _ readings: [HarnessReading] = [], models: [HarnessModel] = [],
                  files: [HarnessFile]? = nil, cwd: String? = nil) -> HarnessSnapshot {
    HarnessSnapshot(harness: harness, version: "sha256:t", cwd: cwd,
                    files: files ?? [HarnessFile(layer: .user, path: "/Users/you/.\(harness.rawValue)/"
                        + (harness == .claude ? "settings.json" : "config.toml"), state: "ok")],
                    readings: readings, models: models)
}

private func row(_ id: String, _ instance: String? = nil, in snapshot: HarnessSnapshot) -> AgentRow? {
    AgentRows.groups(snapshot.harness, snapshot).flatMap(\.rows).first { $0.id == HarnessRowID(id, instance) }
}

/// A model whose store runs through a fake runner.
private func liveModel(_ fake: FakeHarnessRunner, clock: StoreClock = StoreClock(), folders: [String] = [],
                       exists: @escaping (String) -> Bool = { _ in true },
                       reveal: @escaping (URL) -> Void = { _ in }) -> AgentsSettingsModel {
    AgentsSettingsModel(store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner,
                                                    now: { clock.date }),
                        folders: { folders }, home: "/Users/you", fileExists: exists, reveal: reveal)
}

// MARK: - Reading and actions

@Suite struct AgentsSettingsModelReadTests {
    @Test func aModelBuiltWithNoStoreRunsNothingAndShowsNothing() {
        let model = AgentsSettingsModel()
        model.settingsDidOpen()
        model.pageDidOpen()
        model.perform(.tab(.codex))
        model.perform(.retry)
        #expect(model.store.loads.isEmpty)
        #expect(model.pageState == .loading)
        #expect(model.home == nil)
        #expect(model.rootValue == "")
        #expect(model.rootWarns == false)
        #expect(model.folderChoices.isEmpty)
        #expect(model.folderValue == "Your defaults")
    }

    @Test func enteringThePageReadsTheShownHarnessForcedWithModels() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        model.pageDidOpen()
        model.pageDidOpen()
        #expect(fake.calls.map(\.args) == [["harness-config", "read", "claude"], ["harness-config", "read", "claude"]])
        model.perform(.tab(.codex))
        #expect(fake.calls.last?.args == ["harness-config", "read", "codex", "--models"])
    }

    @Test func readingReviewStatusAndOpeningItsDetailsOnlyUseTheCurrentProviderSnapshot() throws {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        let mode = HarnessRowID("claude.mode")
        let reviewer = HarnessRowID("codex.reviewer")
        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snap(.claude, [reading(mode.setting, .string("auto"))])))
        #expect(model.perform(.openTopic(.permissions)) == .topic(.permissions))
        #expect(model.perform(.open(mode)) == .list(mode))
        #expect(model.detail(mode)?.body == AgentDetailPage.Body.none)
        #expect(model.keyRows(for: .list(mode)).isEmpty)
        #expect(model.detail(reviewer) == nil)

        model.perform(.tab(.codex))
        fake.answer(1, 0, harnessJSON(snap(.codex, [reading(reviewer.setting, .string("user"))])))
        let saved = try #require(model.topicPage(.permissions)?.rows.first { $0.id == reviewer })
        #expect(saved.row.value == "You")
        #expect(model.perform(.open(reviewer)) == .list(reviewer))
        #expect(model.detail(mode) == nil)
        #expect(model.keyRows(for: .list(reviewer)).isEmpty)
        model.perform(.pick(0))
        model.perform(.confirm)
        #expect(model.question == nil)
        #expect(fake.calls.map(\.args) == [
            ["harness-config", "read", "claude"], ["harness-config", "read", "codex", "--models"],
        ])
    }

    @Test func theTabForcesARefreshOfTheNewHarnessWithTheFolder() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake, folders: ["/Users/you/work/site"])
        model.perform(.pickFolder("/Users/you/work/site"))
        #expect(fake.calls.last?.args == ["harness-config", "read", "claude", "--cwd", "/Users/you/work/site"])
        model.perform(.tab(.codex))
        #expect(model.tab == .codex)
        #expect(fake.calls.last?.args == ["harness-config", "read", "codex", "--cwd", "/Users/you/work/site", "--models"])
        let count = fake.calls.count
        model.perform(.tab(.codex))
        #expect(fake.calls.count == count, "the shown tab again reads nothing")
    }

    @Test func filteringUsesTheSelectedHarnessAndFolderWithoutReadingAgain() {
        let fake = FakeHarnessRunner()
        let folder = "/Users/you/work/site"
        let model = liveModel(fake, folders: [folder])
        let fast = HarnessRowID("claude.fast")
        func resultIDs() -> [HarnessRowID] { model.searchResults.flatMap { $0.rows.map(\.id) } }

        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snap(.claude, [reading(fast.setting, .bool(false))])))
        model.setSearchQuery("fast")
        model.perform(.configuredOnly)
        #expect(resultIDs() == [fast])
        #expect(fake.calls.count == 1)

        model.perform(.pickFolder(folder))
        #expect(resultIDs().isEmpty, "a pending folder read cannot reuse Your defaults")
        fake.answer(1, 0, harnessJSON(snap(.claude, cwd: folder)))
        #expect(resultIDs().isEmpty)
        model.perform(.tab(.codex))
        fake.answer(2, 0, harnessJSON(snap(.codex, cwd: folder)))
        #expect(model.filter == AgentSettingsFilter(query: "fast", configuredOnly: true))
        #expect(resultIDs().isEmpty)
        #expect(!model.accepts(.open(fast), on: .home))

        model.perform(.clearSearch)
        model.perform(.configuredOnly)
        #expect(!model.filter.isActive)
        #expect(fake.calls.count == 3)
    }

    @Test func theFolderForcesARefreshAndReturnsToHome() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake, folders: ["/Users/you/work/site", "/Users/you/notes"])
        model.perform(.tab(.codex))
        #expect(model.perform(.pickFolder("/Users/you/notes")) == .home)
        #expect(model.folder == "/Users/you/notes")
        #expect(fake.calls.last?.args == ["harness-config", "read", "codex", "--cwd", "/Users/you/notes", "--models"])
        #expect(model.perform(.pickFolder(nil)) == .home)
        #expect(model.folder == nil)
        #expect(fake.calls.last?.args == ["harness-config", "read", "codex", "--models"])
    }

    @Test func aFolderThatIsNotOfferedIsNotPicked() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake, folders: ["/Users/you/work/site"])
        #expect(model.perform(.pickFolder("/etc")) == nil)
        #expect(model.folder == nil)
        #expect(fake.calls.isEmpty)
    }

    @Test func tryAgainForcesARead() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        model.perform(.retry)
        model.perform(.retry)
        #expect(fake.calls.count == 2)
    }

    @Test func openingSettingsResetsTheFolderAndReadsBothHarnessesWithoutModelsOnceInFiveMinutes() {
        let fake = FakeHarnessRunner(), clock = StoreClock()
        let folder = "/Users/you/work/site"
        let model = liveModel(fake, clock: clock, folders: [folder])
        model.perform(.pickFolder(folder))
        fake.answer(0, 0, harnessJSON(snap(.claude, cwd: folder)))
        let before = fake.calls.count
        model.settingsDidOpen()
        #expect(model.folder == nil, "the choice is not kept")
        let opened = fake.calls[before...].map(\.args)
        #expect(opened == [["harness-config", "read", "claude"], ["harness-config", "read", "codex"]])
        model.settingsDidOpen()
        #expect(fake.calls.count == before + 2, "reused inside five minutes")
        clock.advance(HarnessSettingsStore.refreshInterval)
        model.settingsDidOpen()
        #expect(fake.calls.count == before + 4)
    }

    @Test func aSnapshotReadForAFolderIsNeverDrawnUnderYourDefaults() {
        let fake = FakeHarnessRunner()
        let folder = "/Users/you/work/site"
        let model = liveModel(fake, folders: [folder])
        model.perform(.pickFolder(folder))
        let inFolder = snap(.claude, [reading("claude.model", .string("sonnet"))], cwd: folder)
        fake.answer(0, 0, harnessJSON(inFolder))
        #expect(model.snapshot == inFolder, "the folder's own page shows it")
        model.settingsDidOpen()
        #expect(model.folder == nil)
        #expect(model.snapshot == nil, "the folder's snapshot is not Your defaults")
        #expect(model.home == nil)
        #expect(model.pageState == .loading)
        let defaults = snap(.claude, [reading("claude.model", .string("fable"))])
        fake.answer(1, 0, harnessJSON(defaults))
        #expect(model.snapshot == defaults)
        model.perform(.pickFolder(folder))
        #expect(model.snapshot == inFolder, "kept for its folder through the read that follows")
        #expect(model.pageState == .refreshing)
    }

    @Test func aFolderSnapshotNeitherCausesNorHidesTheRootWarning() {
        let fake = FakeHarnessRunner()
        let folder = "/Users/you/work/site"
        let model = liveModel(fake, folders: [folder])
        func approval(_ policy: String, cwd: String? = nil) -> String {
            harnessJSON(snap(.codex, [reading("codex.approval", .string(policy))], cwd: cwd))
        }
        model.perform(.tab(.codex))                              // 0: Your defaults
        fake.answer(0, 0, approval("on-request"))
        #expect(model.rootValue == "" && !model.rootWarns)
        model.perform(.pickFolder(folder))                     // 1: the folder
        fake.answer(1, 0, approval("never", cwd: folder))
        #expect(model.snapshot?.readings.first?.value == .string("never"), "the folder's page shows its own value")
        #expect(model.rootValue == "" && !model.rootWarns, "a project file does not light the root row")

        model.perform(.pickFolder(nil))                          // 2: Your defaults again
        fake.answer(2, 0, approval("never"))
        #expect(model.rootValue == "Prompts off in Codex")
        model.perform(.pickFolder(folder))                     // 3: the folder, reading fine
        fake.answer(3, 0, approval("on-request", cwd: folder))
        #expect(model.rootValue == "Prompts off in Codex", "a folder that reads fine does not clear it")
        #expect(model.rootWarns)
    }

    @Test func modelListIsNeverRequestedByTheRootsRefresh() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        model.settingsDidOpen()
        #expect(fake.calls.allSatisfy { !$0.args.contains("--models") })
        model.pageDidOpen()
        model.perform(.tab(.codex))
        #expect(fake.calls.last?.args.contains("--models") == true)
    }

    @Test func navigationActionsReturnTheirPage() {
        let good = snap(.claude, [reading("claude.plugins", .list(["a"]),
                                          layers: [HarnessLayerValue(layer: .user, detail: "a", value: .bool(true))])])
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(good)]))
        #expect(model.perform(.openFolder) == .folder)
        #expect(model.perform(.open(HarnessRowID("claude.plugins"))) == .list(HarnessRowID("claude.plugins")))
        #expect(model.perform(.open(HarnessRowID("claude.model"))) == .list(HarnessRowID("claude.model")),
                "a choice opens its own page")
        #expect(model.perform(.open(HarnessRowID("claude.fast"))) == .list(HarnessRowID("claude.fast")),
                "a switch has a page of its own too")
        #expect(model.perform(.open(HarnessRowID("claude.allow"))) == nil, "a rule list has none")
        #expect(model.perform(.openTopic(.tools)) == .topic(.tools))
        #expect(model.perform(.fold(.tools)) == nil, "the disclosure goes nowhere")
        #expect(model.perform(.open(HarnessRowID("nope"))) == nil)
    }

    @Test(arguments: [
        (AgentsRoute.home, AgentsRoute?.none),
        (.folder, .home),
        (.list(HarnessRowID("claude.plugins")), .topic(.tools)),
        (.list(HarnessRowID("claude.effort", "claude-opus-5-5")), .topic(.model)),
        (.list(HarnessRowID("codex.notifications")), .topic(.notifications)),
        (.list(HarnessRowID("claude.nope")), .home),
        (.topic(.permissions), .home),
        (.topic(.more), .home),
        (.topic(.git), .topic(.more)),
        (.topic(.notifications), .topic(.more)),
        (.topic(.privacy), .topic(.more)),
        (.topic(.provider), .topic(.more)),
    ])
    func backGoesToThePageThatOpenedThisOne(_ route: AgentsRoute, _ expected: AgentsRoute?) {
        #expect(AgentsSettingsModel().back(from: route) == expected)
    }

    @Test func titlesAreThePagesNames() {
        let good = snap(.claude, [reading("claude.plugins", .list(["a"]))])
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(good)]))
        #expect(model.title(for: .home) == "Agent settings")
        #expect(model.title(for: .topic(.context)) == "Context & memory")
        #expect(model.title(for: .folder) == "Folder")
        #expect(model.title(for: .list(HarnessRowID("claude.plugins"))) == "Plugins")
        #expect(model.title(for: .list(HarnessRowID("claude.nope"))) == "Agent settings")
    }

    @Test func theSegmentsAndTheReadingLineNameTheAgents() {
        let model = AgentsSettingsModel()
        #expect(model.tabs.map(\.title) == ["Claude Code", "Codex", "Antigravity CLI"])
        #expect(model.readingText == "Reading Claude Code's settings…")
        model.perform(.tab(.codex))
        #expect(model.readingText == "Reading Codex's settings…")
    }

    @Test func agentNamesComeFromTheRegistry() {
        #expect(AgentRows.agentName(.claude) == "Claude Code")
        #expect(AgentRows.agentName(.codex) == "Codex")
        #expect(AgentRows.userFileName(.claude) == "settings.json")
        #expect(AgentRows.userFileName(.codex) == "config.toml")
    }

    @Test func theFooterSaysWhatEachReadCanSee() {
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [
            .codex: .loaded(snap(.codex)), .claude: .loaded(snap(.claude))]))
        #expect(model.home?.note == "Managed settings, your shell environment or a --settings flag can override these "
                + "values. Bellhop can’t see them.")
        model.perform(.tab(.codex))
        #expect(model.home?.note == "Codex reports these settings, including project and managed settings.")
        #expect(AgentsSettingsModel.codexUnaskedFooter == "Bellhop can’t see project or managed settings yet.")
    }
}

@Suite struct AgentsSettingsModelPageStateTests {
    private func state(_ loads: [AgentHarness: HarnessSettingsStore.Load],
                       kept: [AgentHarness: HarnessSnapshot] = [:]) -> AgentsPageState {
        AgentsSettingsModel(store: HarnessSettingsStore(demo: loads, kept: kept)).pageState
    }

    @Test func eachStateOfTheRead() {
        let good = snap(.claude)
        #expect(state([:]) == .loading)
        #expect(state([.claude: .loading]) == .loading)
        #expect(state([.claude: .loading], kept: [.claude: good]) == .refreshing)
        #expect(state([.claude: .loaded(good)]) == .loaded)
        let invalid = AgentRows.failureStatus(.unparsable, .claude)
        #expect(state([.claude: .failed(.unparsable)]) == .failed(invalid))
        #expect(state([.claude: .failed(.unparsable)], kept: [.claude: good]) == .failedStale(invalid))
    }

    @Test(arguments: [
        (HarnessSettingsStore.Failure.unparsable, AgentHarness.claude,
         "settings.json isn't valid JSON. Fix it in an editor; Bellhop won't change it.", AgentsDot.red),
        (.unreadable, .claude, "Couldn't read settings.json.", .red),
        (.noProgram, .codex, "Codex isn't installed, or Bellhop can't find it.", .amber),
        (.noAnswer, .codex, "Codex didn't answer.", .red),
        (.other, .claude, "Couldn't read these settings.", .red),
        (.other, .codex, "Couldn't read these settings.", .red),
        (.noProgram, .claude, "Couldn't read these settings.", .red),
        (.unparsable, .codex, "Couldn't read these settings.", .red),
    ])
    func readFailuresUseTheirStatusWords(_ failure: HarnessSettingsStore.Failure, _ harness: AgentHarness,
                                      _ text: String, _ dot: AgentsDot) {
        #expect(AgentRows.failureStatus(failure, harness) == AgentsReadStatus(text: text, dot: dot))
    }

    @Test func aFailedRefreshStillShowsTheLastGroups() {
        let good = snap(.codex, [reading("codex.model", .string("gpt-6.2-sol"))])
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.codex: .failed(.noAnswer)], kept: [.codex: good]))
        model.perform(.tab(.codex))
        #expect(model.home != nil)
        guard case .failedStale = model.pageState else { Issue.record("not stale"); return }
    }

    @Test func anUnsupportedReplyLeavesReviewUnknownUntilTheRetrySucceeds() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        let mode = HarnessRowID("claude.mode")
        var snapshot = snap(.claude, [reading(mode.setting, .string("auto"))])
        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snapshot))
        #expect(model.topicPage(.permissions)?.rows.first { $0.id == mode }?.row.value == "Auto")
        model.perform(.retry)
        #expect(model.pageState == .refreshing)
        #expect(model.topicPage(.permissions)?.rows.first { $0.id == mode }?.row.value == "Auto")
        #expect(model.detail(mode)?.sources.first?.note == "Configured")
        snapshot.v = 2
        fake.answer(1, 0, harnessJSON(snapshot))
        #expect(model.topicPage(.permissions)?.rows.first { $0.id == mode }?.row.value == "Unknown")
        #expect(model.detail(mode)?.valueSentence == "Saved setting unknown. The latest read failed.")
        #expect(model.detail(mode)?.sources.first?.note == "Unconfirmed")
        #expect(model.detail(mode)?.reviewScope == "Current session · Unverified")

        model.perform(.retry)
        #expect(model.pageState == .refreshing)
        let item = model.topicPage(.permissions)?.rows.first { $0.id == mode }
        #expect(model.home?.rows.first?.sentence == "The latest read failed.")
        #expect(item?.row.value == "Unknown")
        #expect(item.map(AgentsTopicRowView.spoken)?.contains("The latest read failed.") == true)
        #expect(model.detail(mode)?.valueSentence == "Saved setting unknown. The latest read failed.")
        #expect(model.detail(mode)?.sources.first?.note == "Unconfirmed")
        #expect(model.keyRows(for: .list(HarnessRowID("claude.model"))).isEmpty)

        snapshot.v = 1
        fake.answer(2, 0, harnessJSON(snapshot))
        #expect(model.pageState == .loaded)
        #expect(model.home?.rows.first?.value == "Auto")
        #expect(model.topicPage(.permissions)?.rows.first { $0.id == mode }?.row.value == "Auto")
        #expect(model.detail(mode)?.sources.first?.note == "Configured")
    }

    @Test func aFailedSandboxReadStaysUnconfirmedWhileTheRetryIsPending() throws {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        let sandbox = HarnessRowID("codex.sandbox")
        let full = snap(.codex, [reading(sandbox.setting, .string("danger-full-access"))])
        model.perform(.tab(.codex))
        fake.answer(0, 0, harnessJSON(full))
        let fresh = try #require(model.detail(sandbox))
        #expect(fresh.valueSentence == "Commands run without a sandbox.")
        #expect(fresh.sources.first?.note == "In effect")

        model.perform(.retry)
        #expect(model.detail(sandbox) == fresh)
        fake.answer(1, 6)
        let failed = try #require(model.detail(sandbox))
        #expect(failed.valueSentence == "Last known · Full access. The latest read failed.")
        #expect(failed.sources.first?.note == "Unconfirmed")

        model.perform(.retry)
        #expect(model.pageState == .refreshing)
        #expect(model.topicPage(.permissions)?.rows.first { $0.id == sandbox }?.lastKnownWarning == "Last known · Full access.")
        #expect(model.perform(.open(sandbox)) == .list(sandbox))
        #expect(model.detail(sandbox) == failed)

        let restricted = snap(.codex, [reading(sandbox.setting, .string("read-only"))])
        fake.answer(2, 0, harnessJSON(restricted))
        #expect(model.pageState == .loaded)
        #expect(model.detail(sandbox)?.valueSentence == "The sandbox prevents commands from changing files.")
        #expect(model.detail(sandbox)?.sources.first?.note == "In effect")
    }

    @Test func anUnconfirmedReadStaysWithItsHarnessAndExactFolder() {
        let fake = FakeHarnessRunner()
        let folder = "/Users/you/work/site"
        let model = liveModel(fake, folders: [folder])
        let mode = HarnessRowID("claude.mode")
        let reviewer = HarnessRowID("codex.reviewer")
        let defaults = harnessJSON(snap(.claude, [reading(mode.setting, .string("default"))]))
        let project = harnessJSON(snap(.claude, [reading(mode.setting, .string("auto"))], cwd: folder))
        let codex = harnessJSON(snap(.codex, [reading(reviewer.setting, .string("user"))], cwd: folder))

        model.pageDidOpen()
        fake.answer(0, 0, defaults)
        model.perform(.pickFolder(folder))
        fake.answer(1, 0, project)
        model.perform(.tab(.codex))
        fake.answer(2, 0, codex)
        model.perform(.tab(.claude))
        fake.answer(3, 0, defaults)
        #expect(model.detail(mode)?.sources.first?.note == "Unconfirmed")

        model.perform(.retry)
        model.perform(.pickFolder(nil))
        #expect(model.detail(mode)?.sources.first?.note == "Configured")
        fake.answer(4, 0, project) // Superseded by the read of the defaults.
        fake.answer(5, 0, defaults)

        model.perform(.pickFolder(folder))
        #expect(model.detail(mode)?.sources.first?.note == "Unconfirmed")
        model.perform(.tab(.codex))
        #expect(model.detail(reviewer)?.sources.first?.note == "Configured")
        model.perform(.tab(.claude))
        fake.answer(6, 0, project) // Superseded by the current folder retry.
        #expect(model.detail(mode)?.sources.first?.note == "Unconfirmed")
        fake.answer(8, 0, project)
        #expect(model.detail(mode)?.sources.first?.note == "Configured")
    }
}

// MARK: - Key rows, folder and reveal

@Suite struct AgentsSettingsModelKeyTests {
    private func model(_ snapshot: HarnessSnapshot, exists: @escaping (String) -> Bool = { _ in true },
                       reveal: @escaping (URL) -> Void = { _ in }) -> AgentsSettingsModel {
        AgentsSettingsModel(store: HarnessSettingsStore(demo: [snapshot.harness: .loaded(snapshot)]),
                            home: "/Users/you", fileExists: exists, reveal: reveal)
    }

    private let homeRows: [AgentsAction] = [.focusSearch, .configuredOnly, .openFolder]
        + AgentsTopic.homeList.map { .openTopic($0) }

    @Test func homeKeyRowsAreTheSearchControlsFolderAndTopics() {
        let subject = model(snap(.claude, [reading("claude.model", .string("fable"))]))
        #expect(subject.keyRows(for: .home) == homeRows)
    }

    @Test func topicKeyRowsAreTargetsInDisplayOrderThenTheDisclosure() throws {
        let subject = model(snap(.claude, [
            reading("claude.model", .string("fable")), reading("claude.plugins", .list(["on:a", "off:b"])),
            reading("claude.extraFolders", .list(["/Users/you/notes"])), reading("claude.hooks", .count(2)),
            reading("claude.mode", .string("plan"), locked: true),
        ]))
        let tools = subject.keyRows(for: .topic(.tools))
        #expect(tools.contains(.open(HarnessRowID("claude.plugins"))))
        #expect(tools.contains(.open(HarnessRowID("claude.hooks"))), "information has a page of its own")
        let choices = subject.keyRows(for: .topic(.model))
        #expect(choices.contains(.open(HarnessRowID("claude.model"))), "a choice is a row to move to")
        #expect(choices.contains(.toggle(HarnessRowID("claude.fast"))), "so is a switch")
        #expect(!choices.contains(.open(HarnessRowID("claude.fast"))), "a switch row is the switch")
        let page = try #require(subject.topicPage(.model))
        #expect(choices == page.rows.compactMap(\.keyAction) + [.fold(.model)])
        let permissions = subject.keyRows(for: .topic(.permissions))
        #expect(permissions.contains(.open(HarnessRowID("claude.mode"))), "a locked row opens its page")
        #expect(permissions.contains(.open(AgentTopics.rulesRow)), "the combined Rules page is reachable")
    }

    @Test func theRevealRowClosesMoreSettingsAfterItsFourLinks() {
        let subject = model(snap(.claude))
        #expect(subject.keyRows(for: .topic(.more))
                == AgentsTopic.moreList.map { .openTopic($0) } + [.reveal(.claude)])
    }

    @Test func offScreenRowsAreIncluded() {
        let many = (0..<30).map { "on:plugin\($0)" }
        let subject = model(snap(.claude, [reading("claude.plugins", .list(many))]))
        #expect(subject.keyRows(for: .topic(.tools)).contains(.open(HarnessRowID("claude.plugins"))))
    }

    @Test func withNothingCachedOnlySearchControlsAndFolderAreReachable() {
        let subject = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .failed(.unparsable)]))
        #expect(subject.keyRows(for: .home) == [.focusSearch, .configuredOnly, .openFolder])
        #expect(subject.keyRows(for: .topic(.more)).isEmpty && subject.keyRows(for: .topic(.model)).isEmpty)
        #expect(subject.revealTitle == nil)
    }

    @Test func theFolderPageKeysAreItsRowsAndAnUnreadListPageHasNone() {
        let subject = AgentsSettingsModel(folders: { ["/a", "/b"] })
        #expect(subject.keyRows(for: .folder) == [.pickFolder(nil), .pickFolder("/a"), .pickFolder("/b")])
        #expect(subject.keyRows(for: .list(HarnessRowID("claude.plugins"))).isEmpty)
    }

    @Test(arguments: [
        (AgentsAction.openFolder, true, true, true),
        (.pickFolder("/a"), true, true, false),
        (.open(HarnessRowID("x")), true, true, true),
        (.openTopic(.git), true, true, true),
        (.fold(.model), true, true, false),
        (.reveal(.claude), true, true, false),
        (.tab(.codex), false, false, false),
        (.retry, false, false, false),
    ])
    func actionTraitsForTheSharedTypes(_ action: AgentsAction, _ inList: Bool, _ isRow: Bool, _ chevron: Bool) {
        #expect(action.inList == inList)
        #expect(action.isRow == isRow)
        #expect(action.hasChevron == chevron)
    }

    @Test func revealOpensOnlyTheUserFileNamedInTheSnapshot() {
        var opened: [URL] = []
        let subject = model(snap(.claude), reveal: { opened.append($0) })
        #expect(subject.revealTitle == "Show settings.json in Finder")
        subject.perform(.reveal(.claude))
        #expect(opened == [URL(fileURLWithPath: "/Users/you/.claude/settings.json")])
        subject.perform(.reveal(.codex))
        #expect(opened.count == 1, "only the shown harness's file")
    }

    @Test func revealNamesTheCodexFile() {
        let subject = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.codex: .loaded(snap(.codex))]))
        subject.perform(.tab(.codex))
        #expect(subject.revealTitle == "Show config.toml in Finder")
    }

    @Test(arguments: [AgentHarness.claude, .codex])
    func aMissingUserFileHasNoFinderRow(_ harness: AgentHarness) {
        let name = harness == .claude ? "settings.json" : "config.toml"
        let missing = HarnessFile(layer: .user, path: "/Users/you/.\(harness.rawValue)/\(name)", state: "missing")
        let subject = AgentsSettingsModel(store: HarnessSettingsStore(demo: [harness: .loaded(snap(harness, files: [missing]))]))
        subject.perform(.tab(harness))
        #expect(subject.revealTitle == nil)
        #expect(subject.keyRows(for: .topic(.more)) == AgentsTopic.moreList.map { .openTopic($0) })
        #expect(subject.revealTarget(harness) == nil)
    }

    /// Codex's home folder does not exist: the hook answers with a snapshot and no error, and the page shows
    /// Codex's rows with no value from any file, rather than a failure.
    @Test func aCodexThatIsNotSetUpShowsItsRowsFromNoFileAndNoFailure() {
        let snapshot = CodexConfigProjection.notSetUp(userFile: "/Users/you/.codex/config.toml", cwd: nil)
        let subject = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.codex: .loaded(snapshot)]))
        subject.perform(.tab(.codex))
        #expect(subject.pageState == .loaded)
        #expect(!subject.topicRows.isEmpty)
        #expect(subject.topicRows.allSatisfy { $0.origin == nil && !$0.locked && $0.warning == nil })
        #expect(subject.revealTitle == nil)
        #expect(subject.rootValue == "")
        #expect(subject.home?.note == AgentsSettingsModel.codexUnaskedFooter, "says what it could not see")
        #expect(subject.home?.note.contains("managed") == true)
    }

    @Test func aCodexThatWasReadKeepsItsFooterAndClaudeKeepsItsOwn() {
        let subject = AgentsSettingsModel(store: HarnessSettingsStore(demo: [
            .codex: .loaded(snap(.codex)), .claude: .loaded(snap(.claude))]))
        subject.perform(.tab(.codex))
        #expect(subject.home?.note == AgentsSettingsModel.codexFooter)
        subject.perform(.tab(.claude))
        #expect(subject.home?.note == AgentsSettingsModel.claudeFooter)
    }

    @Test(arguments: [
        ("settings.json", "ok", false, false),                          // missing on disk
        ("relative/settings.json", "ok", true, false),                  // not absolute
        ("/Users/you/.claude/other.json", "ok", true, false),           // not one of the two names
        ("/Users/you/.claude/settings.json.bak", "ok", true, false),
        ("/Users/you/.claude/settings.json", "missing", true, false),   // the hook says there is no file
        ("/Users/you/.claude/settings.json", "invalid", true, false),
        ("/Users/you/.claude/settings.json", "ok", true, true),
        ("/Users/you/.codex/config.toml", "ok", true, true),
    ])
    func revealRefusesAnythingElse(_ path: String, _ state: String, _ exists: Bool, _ opens: Bool) {
        var opened = 0
        let file = HarnessFile(layer: .user, path: path, state: state)
        let subject = model(snap(.claude, files: [file]), exists: { _ in exists }, reveal: { _ in opened += 1 })
        subject.perform(.reveal(.claude))
        #expect(opened == (opens ? 1 : 0))
    }

    @Test func aProjectFileIsNeverRevealed() {
        var opened = 0
        let file = HarnessFile(layer: .project, path: "/Users/you/work/.claude/settings.json", state: "ok")
        let subject = model(snap(.claude, files: [file]), reveal: { _ in opened += 1 })
        #expect(subject.revealTitle == nil)
        subject.perform(.reveal(.claude))
        #expect(opened == 0)
    }

    @Test func theDefaultRevealDoesNothingAndTheDefaultExistenceCheckIsReal() {
        let subject = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(snap(.claude))]))
        subject.perform(.reveal(.claude))
        #expect(subject.revealTarget(.claude) == nil, "/Users/you does not exist on this Mac")
    }
}

@Suite struct AgentsSettingsModelFolderTests {
    @Test func foldersAreDistinctNewestFirstAndAtMostEight() {
        let live = ["/a", "/b", "/a", "", "/c", "/d", "/e", "/f", "/g", "/h", "/i", "/j"]
        let subject = AgentsSettingsModel(folders: { live })
        #expect(subject.folderChoices == ["/a", "/b", "/c", "/d", "/e", "/f", "/g", "/h"])
    }

    @Test func theFolderRowsStartWithYourDefaultsAndTickTheCurrentOne() {
        let subject = AgentsSettingsModel(folders: { ["/Users/you/work/site", "/Users/you/notes"] }, home: "/Users/you")
        #expect(subject.folderRows == [
            AgentFolderRow(path: nil, title: "Your defaults", selected: true),
            AgentFolderRow(path: "/Users/you/work/site", title: "~/work/site", selected: false),
            AgentFolderRow(path: "/Users/you/notes", title: "~/notes", selected: false),
        ])
        subject.perform(.pickFolder("/Users/you/notes"))
        #expect(subject.folderRows.map(\.selected) == [false, false, true])
        #expect(subject.folderValue == "~/notes")
    }

    @Test func aChosenFolderKeepsItsRowAfterItsSessionEnds() {
        var live = ["/Users/you/work/site"]
        let subject = AgentsSettingsModel(folders: { live }, home: "/Users/you")
        subject.perform(.pickFolder("/Users/you/work/site"))
        live = []
        #expect(subject.folderRows.map(\.path) == [nil, "/Users/you/work/site"])
        #expect(subject.folderRows.last?.selected == true)
    }

    @Test func aLongFolderIsCutInTheMiddleOnItsRowAndShortenedWithATilde() {
        let long = "/Users/you/Projects/client-portal-redesign/packages/web-app"
        let subject = AgentsSettingsModel(folders: { [long] }, home: "/Users/you")
        subject.perform(.pickFolder(long))
        #expect(subject.folderValue.count == AgentsSettingsModel.folderLimit)
        #expect(subject.folderValue.hasPrefix("~/Projects/"))
        #expect(subject.folderValue.contains("…"))
        #expect(subject.folderValue.hasSuffix("web-app"))
    }

    @Test(arguments: [
        ("/Users/you", "~"), ("/Users/you/a/b", "~/a/b"), ("/Users/youth/a", "/Users/youth/a"),
        ("/etc/hosts", "/etc/hosts"), ("", ""),
    ])
    func shortPathReplacesOnlyTheHomeFolder(_ path: String, _ expected: String) {
        #expect(AgentsSettingsModel(home: "/Users/you").shortPath(path) == expected)
    }

    @Test func aHomeOfSlashIsNotShortened() {
        #expect(AgentsSettingsModel(home: "/").shortPath("/a") == "/a")
    }
}

// MARK: - Row text

@Suite struct AgentsSettingsModelRowTextTests {
    @Test(arguments: [
        ("claude.mode", "plan", "Plan"), ("claude.mode", "default", "Manual"), ("claude.mode", "manual", "Manual"),
        ("claude.mode", "acceptEdits", "Accept edits"), ("claude.mode", "auto", "Auto"),
        ("claude.mode", "dontAsk", "Don't ask"), ("claude.mode", "bypassPermissions", "Bypass permissions"),
        ("claude.mode", "somethingNew", "somethingNew"),
        ("codex.approval", "on-request", "On request"), ("codex.approval", "never", "Never ask"),
        ("codex.approval", "untrusted", "Untrusted only"), ("codex.approval", "granular", "Custom"),
        ("codex.reviewer", "user", "You"), ("codex.reviewer", "auto_review", "Auto review"),
        ("codex.reviewer", "guardian_subagent", "Auto review"),
        ("codex.sandbox", "read-only", "Read only"), ("codex.sandbox", "workspace-write", "Workspace write"),
        ("codex.sandbox", "danger-full-access", "Full access"),
        ("codex.profile", ":read-only", "Read only"), ("codex.profile", ":workspace", "Workspace"),
        ("codex.profile", ":danger-full-access", "Full access"), ("codex.profile", "agentic", "agentic"),
        ("codex.web", "disabled", "Off"), ("codex.web", "cached", "Cached"), ("codex.web", "indexed", "Indexed"),
        ("codex.web", "live", "Live"),
        ("claude.notify", "auto", "Automatic"), ("claude.notify", "terminal_bell", "Terminal bell"),
        ("claude.notify", "iterm2", "iTerm2"), ("claude.notify", "kitty", "Kitty"),
        ("claude.notify", "ghostty", "Ghostty"), ("claude.notify", "notifications_disabled", "Off"),
        ("claude.effortCap", "low", "Low"), ("claude.effortCap", "medium", "Medium"), ("claude.effortCap", "high", "High"),
        ("claude.effortCap", "xhigh", "Extra high"), ("claude.effortCap", "max", "Max"),
        ("codex.effort", "minimal", "Minimal"), ("codex.planEffort", "xhigh", "Extra high"),
        ("claude.compactAt", "auto", "Auto"), ("claude.compactAt", "350000", "350,000"),
        ("codex.compactAt", "100000", "100,000"), ("claude.compactAt", "weird", "weird"),
        ("claude.model", "fable", "Fable"), ("claude.model", "claude-sonnet-5-5", "Sonnet 5.5"),
        ("claude.model", "my-private-model", "my-private-model"), ("claude.subagentModel", "haiku", "Haiku"),
        ("codex.model", "unlisted-model", "unlisted-model"),
        ("claude.commitTrailer", "", "Off"), ("claude.commitTrailer", "Built with care", "Custom"),
        ("claude.prLine", "", "Off"),
        ("claude.retention", "45", "45 days"),
        ("codex.window", "272000", "272,000"),
        ("claude.autoModeOff", "true", "On"), ("claude.autoModeOff", "false", "Off"),
        ("claude.compactPct", "80", "80"),
    ])
    func stringsReadAsTheNamedVocabularySays(_ id: String, _ raw: String, _ shown: String) {
        let harness: AgentHarness = id.hasPrefix("claude") ? .claude : .codex
        let subject = snap(harness, [reading(id, .string(raw))])
        #expect(row(id, in: subject)?.fullValue == shown)
        #expect(row(id, in: subject)?.valueIsUnset == false)
    }

    @Test(arguments: [
        ("claude.sandbox", HarnessValue.bool(true), "On"), ("claude.sandbox", .bool(false), "Off"),
        ("claude.retention", .int(30), "30 days"), ("claude.retention", .int(1), "1 day"),
        ("claude.compactAt", .int(200_000), "200,000"), ("claude.compactAt", .int(1_250_000), "1,250,000"),
        ("claude.statusLine", .present, "Set"), ("claude.hooks", .count(0), "None"),
        ("claude.hooks", .count(1), "1"), ("claude.hooks", .count(7), "7"),
        ("claude.extraFolders", .list([]), "None"), ("claude.extraFolders", .list(["/a"]), "1"),
        ("claude.extraFolders", .list(["/a", "/b", "/c"]), "3"),
        ("claude.commitTrailer", .bool(true), "On"),
        ("codex.notifications", .bool(true), "On"), ("codex.notifications", .bool(false), "Off"),
        ("codex.notifications", .list(["agent-turn-complete"]), "Custom"),
        ("codex.window", .int(272_000), "272,000"), ("codex.turnCompact", .int(80), "80"),
    ])
    func otherValueKindsRead(_ id: String, _ value: HarnessValue, _ shown: String) {
        let harness: AgentHarness = id.hasPrefix("claude") ? .claude : .codex
        #expect(row(id, in: snap(harness, [reading(id, value)]))?.fullValue == shown)
    }

    @Test func aCodexModelShowsItsNameFromTheModelListElseItsID() {
        let models = [HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", tiers: [HarnessOptionName(id: "fast", name: "Fast")])]
        let readings = [reading("codex.model", .string("gpt-6.2-sol")), reading("codex.speed", .string("fast")),
                        reading("codex.reviewModel", .string("gpt-9")), reading("codex.subagentModel", .string("gpt-6.2-sol"))]
        let withModels = snap(.codex, readings, models: models)
        #expect(row("codex.model", in: withModels)?.value == "GPT-6.2-Sol")
        #expect(row("codex.speed", in: withModels)?.value == "Fast")
        #expect(row("codex.reviewModel", in: withModels)?.value == "gpt-9")
        #expect(row("codex.subagentModel", in: withModels)?.value == "GPT-6.2-Sol")
        let without = snap(.codex, readings)
        #expect(row("codex.model", in: without)?.value == "gpt-6.2-sol")
        #expect(row("codex.speed", in: without)?.value == "fast")
    }

    @Test func anUnsetRowReadsDefaultInTertiary() {
        let unset = snap(.claude)
        #expect(row("claude.model", in: unset)?.value == "Default")
        #expect(row("claude.model", in: unset)?.valueIsUnset == true)
        #expect(row("claude.model", in: unset)?.origin == nil)
        #expect(row("claude.extraFolders", in: unset)?.value == "None")
        #expect(row("claude.extraFolders", in: unset)?.valueIsUnset == true)
        #expect(row("codex.provider", in: snap(.codex))?.value == "OpenAI")
        #expect(row("codex.provider", in: snap(.codex, [reading("codex.provider", .string("azure"))]))?.value == "azure")
    }

    /// Every row shown with nothing set, and what it says. A toggle reads
    /// its default state, never "Default".
    private static let unsetClaude: [String: String] = [
        "claude.model": "Default", "claude.effort": "Set per model with /effort in Claude Code",
        "claude.effortCap": "None", "claude.fast": "Off", "claude.fallback": "None",
        "claude.compactAt": "Default", "claude.compactOn": "On", "claude.idleCompact": "On", "claude.memory": "On",
        "claude.subagentModel": "Same as session", "claude.agentFiles": "None",
        "claude.mode": "Default", "claude.rules": "None", "claude.extraFolders": "None",
        "claude.blockBypass": "Off", "claude.autoRules": "None", "claude.sandbox": "Default",
        "claude.plugins": "None", "claude.hooks": "None", "claude.statusLine": "None",
        "claude.commitTrailer": "On", "claude.prLine": "On", "claude.notify": "Default",
        "claude.retention": "30 days", "claude.updates": "Default", "claude.provider": "Anthropic",
    ]
    private static let unsetCodex: [String: String] = [
        "codex.model": "Default", "codex.effort": "Default", "codex.planEffort": "Default", "codex.speed": "Default",
        "codex.reviewModel": "Same as session", "codex.compactAt": "Default",
        "codex.subagentModel": "Same as session", "codex.subagentEffort": "Same as session",
        "codex.maxThreads": "Codex decides", "codex.agentsOn": "On", "codex.agentFiles": "None",
        "codex.approval": "Default", "codex.reviewer": "Default", "codex.profile": "Default",
        "codex.sandbox": "Default", "codex.sandboxNetwork": "Default", "codex.sandboxFolders": "None",
        "codex.rules": "None", "codex.trusted": "None", "codex.web": "Default", "codex.plugins": "None",
        "codex.apps": "None", "codex.features": "None",
        "codex.attribution": "Set in your ChatGPT account. Bellhop can't read it.",
        "codex.notifications": "On", "codex.history": "Default", "codex.analytics": "Default",
        "codex.feedback": "Default", "codex.updateCheck": "Default", "codex.provider": "OpenAI",
    ]

    @Test(arguments: [AgentHarness.claude, .codex])
    func everyRowShownWithNothingSetSaysItsUnsetText(harness: AgentHarness) {
        let expected = harness == .claude ? Self.unsetClaude : Self.unsetCodex
        let rows = AgentRows.groups(harness, snap(harness)).flatMap(\.rows)
        #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.id.setting, $0.fullValue) }) == expected)
        for row in rows where !["claude.provider", "codex.attribution"].contains(row.id.setting) {
            #expect(row.valueIsUnset, "\(row.id.setting) is tertiary")
            #expect(row.origin == nil && row.warning == nil && !row.locked)
        }
        for setting in HarnessCatalog.all where setting.harness == harness && setting.kind == .toggle {
            guard let shown = rows.first(where: { $0.id.setting == setting.id })?.fullValue else { continue }
            #expect(shown == "On" || shown == "Off", "\(setting.id): a toggle reads its default state, not \(shown)")
        }
    }

    @Test func aRowSetToItsOwnValueIsNotTheUnsetText() {
        let subject = snap(.claude, [reading("claude.fast", .bool(true)), reading("claude.compactOn", .bool(false)),
                                     reading("claude.retention", .int(7)), reading("claude.effortCap", .string("max"))])
        #expect(row("claude.fast", in: subject)?.value == "On")
        #expect(row("claude.compactOn", in: subject)?.value == "Off")
        #expect(row("claude.retention", in: subject)?.value == "7 days")
        #expect(row("claude.effortCap", in: subject)?.value == "Max")
        #expect(row("claude.fast", in: subject)?.valueIsUnset == false)
    }

    @Test func anUnsetRowTakesItsNameFromTheCatalogsWriteWhenThereIsOne() {
        func setting(_ write: HarnessWrite?) -> HarnessSetting {
            HarnessSetting(id: "claude.fast", harness: .claude, group: .model, label: "Fast mode",
                           path: [.key("fastMode")], kind: .toggle, tier: .toggle, read: .scalar, write: write)
        }
        let empty = snap(.claude)
        func text(_ write: HarnessWrite?) -> String? {
            AgentRows.settingRows(setting(write), in: empty).first?.value
        }
        #expect(text(nil) == "Default")
        #expect(text(HarnessWrite(options: .models, unsetName: "None")) == "None")
        #expect(text(HarnessWrite(options: .onOff(on: .write(.bool(true)), off: .remove))) == "Off")
        #expect(text(HarnessWrite(options: .onOff(on: .remove, off: .write(.bool(false))))) == "On")
        #expect(text(HarnessWrite(options: .onOff(on: .write(.bool(true)), off: .write(.bool(false))))) == "Default")
    }

    @Test(arguments: [
        (HarnessLayer.user, AgentHarness.claude, "settings.json"), (.user, .codex, "config.toml"),
        (.project, .claude, "Project"), (.project, .codex, "Project"),
        (.local, .claude, "Project (local)"), (.environment, .claude, "Environment"),
        (.managed, .codex, "Managed"), (.flags, .codex, "Launch flags"),
    ])
    func theOriginNamesTheLayer(_ layer: HarnessLayer, _ harness: AgentHarness, _ expected: String) {
        #expect(AgentRows.originName(layer, harness) == expected)
        let id = harness == .claude ? "claude.model" : "codex.model"
        let subject = snap(harness, [reading(id, .string("x"), origin: layer)])
        #expect(row(id, in: subject)?.origin == expected)
    }

    @Test func aListRowCarriesNoOrigin() {
        let subject = snap(.claude, [reading("claude.extraFolders", .list(["/a"]))])
        #expect(row("claude.extraFolders", in: subject)?.origin == nil)
    }

    @Test func aLockedRowHasALockAndNoTarget() {
        let subject = snap(.codex, [reading("codex.web", .string("cached"), origin: .managed, locked: true),
                                    reading("codex.rules", .list(["a.rules"]), origin: .managed, locked: true)])
        let web = row("codex.web", in: subject)
        #expect(web?.locked == true)
        #expect(web?.origin == "Managed")
        #expect(web?.action == nil)
        #expect(row("codex.rules", in: subject)?.locked == true)
        #expect(row("codex.rules", in: subject)?.action == nil, "a locked list does not open")
    }

    @Test func perModelRowsAppendTheMemberToTheLabel() {
        let subject = snap(.claude, [
            reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
            reading("claude.effort", .string("xhigh"), instance: "claude-opus-5-5"),
            reading("claude.effort", .string("low"), instance: "custom-model"),
        ])
        let effort = AgentRows.groups(.claude, subject).first { $0.group == .model }?.rows
            .filter { $0.id.setting == "claude.effort" }
        #expect(effort?.map(\.label) == ["Effort · Fable 5.2", "Effort · Opus 5.5", "Effort · custom-model"])
        #expect(effort?.map(\.value) == ["High", "Extra high", "Low"])
        #expect(effort?.map(\.id.instance) == ["claude-fable-5-2", "claude-opus-5-5", "custom-model"])
    }

    @Test func effortWithNoPerModelEntryIsOneInformationRow() {
        let hint = row("claude.effort", in: snap(.claude))
        #expect(hint?.label == "Effort")
        #expect(hint?.value == "Set per model with /effort in Claude Code")
        #expect(hint?.fullValue == "Set per model with /effort in Claude Code")
        #expect(hint?.valueIsUnset == true)
        #expect(hint?.action == nil)
        #expect(row("claude.compactAtModel", in: snap(.claude)) == nil, "no per-model compaction row until one is set")
    }

    @Test func aCodexServerIsAnInstanceOfTheMcpRow() {
        let subject = snap(.codex, [reading("codex.mcp", .bool(true), instance: "linear"),
                                    reading("codex.mcp", .bool(false), instance: "github")])
        let rows = AgentRows.groups(.codex, subject).flatMap(\.rows).filter { $0.id.setting == "codex.mcp" }
        #expect(rows.map(\.label) == ["MCP server · linear", "MCP server · github"])
        #expect(rows.map(\.value) == ["On", "Off"])
        #expect(AgentRows.groups(.codex, snap(.codex)).flatMap(\.rows).allSatisfy { $0.id.setting != "codex.mcp" })
    }

    @Test func rowsThatShowOnlyWhenSetAppearOnlyWhenSet() {
        #expect(row("claude.effortAll", in: snap(.claude)) == nil)
        #expect(row("claude.compactPct", in: snap(.claude)) == nil)
        #expect(row("claude.autoModeOff", in: snap(.claude)) == nil)
        #expect(row("claude.compactPct", in: snap(.claude, [reading("claude.compactPct", .string("80"))]))?.label
                == "Compact at percent")
        #expect(row("claude.autoModeOff", in: snap(.claude, [reading("claude.autoModeOff", nil)])) == nil,
                "a reading with no value is unset")
        #expect(row("codex.summary", in: snap(.codex, [reading("codex.summary", .string("auto"))]))?.value == "auto")
    }

    @Test func claudeRulesAreOneSummaryRowAndNotThree() {
        let subject = snap(.claude, [
            reading("claude.allow", .list((1...45).map { "Bash(c\($0) *)" })),
            reading("claude.ask", .list((1...17).map { "Edit(f\($0))" })),
            reading("claude.deny", .count(108)),
        ])
        let rules = row("claude.rules", in: subject)
        #expect(rules?.label == "Rules")
        #expect(rules?.value == "45 allow · 17 ask · 108 deny")
        #expect(rules?.action == .open(AgentTopics.rulesRow))
        #expect(row("claude.allow", in: subject) == nil)
        #expect(row("claude.ask", in: subject) == nil)
        #expect(row("claude.deny", in: subject) == nil)
        #expect(row("claude.rules", in: snap(.claude))?.value == "None")
        #expect(row("claude.rules", in: snap(.claude))?.valueIsUnset == true)
    }

    @Test func claudeProviderIsOneFixedRowUnlessAProviderIsSet() {
        let plain = AgentRows.groups(.claude, snap(.claude)).last
        #expect(plain?.title == "PROVIDER")
        #expect(plain?.rows.map(\.label) == ["Provider"])
        #expect(plain?.rows.first?.value == "Anthropic")
        #expect(HarnessCatalog.setting(plain?.rows.first?.id.setting ?? "") == nil, "it has no catalog id")
        let custom = AgentRows.groups(.claude, snap(.claude, [reading("claude.bedrock", .present)])).last
        #expect(custom?.rows.map(\.label) == ["Bedrock"])
        #expect(custom?.rows.first?.value == "Set")
    }

    @Test func aFixedNoteIsShownWholeOnTheRow() {
        let note = "Set in your ChatGPT account. Bellhop can't read it."
        let attribution = row("codex.attribution", in: snap(.codex))
        #expect(attribution?.value == note)
        #expect(attribution?.valueIsUnset == false)
    }

    @Test func groupsComeInTheCatalogOrderWithTheirHeaders() {
        let titles = AgentRows.groups(.codex, snap(.codex)).map(\.title)
        #expect(titles == ["MODEL", "CONTEXT", "SUBAGENTS", "PERMISSIONS", "TOOLS", "GIT", "NOTIFICATIONS",
                           "PRIVACY AND UPDATES", "PROVIDER"])
        for harness in AgentHarness.allCases {
            let groups = AgentRows.groups(harness, snap(harness))
            #expect(groups.allSatisfy { !$0.rows.isEmpty }, "a group with no row is left out")
        }
        #expect(AgentRows.groupTitle(.privacy) == "PRIVACY AND UPDATES")
    }
}

@Suite struct AgentsSettingsModelLongValueTests {
    private let longID = "acme.codex-experimental-reasoning-model-2026-12-08-preview-1"

    @Test func aLongRawValueIsCutInTheMiddleOnARowAndWholeOnTheDetail() {
        #expect(longID.count == 60)
        let subject = snap(.codex, [reading("codex.model", .string(longID))])
        let model = row("codex.model", in: subject)
        #expect(model?.value.count == AgentRows.rowLimit)
        #expect(model?.value.hasPrefix("acme.codex-") == true)
        #expect(model?.value.hasSuffix("preview-1") == true)
        #expect(model?.value.contains("…") == true)
        #expect(model?.fullValue == longID)
    }

    @Test func aShortValueIsNotCut() {
        let exactly = String(repeating: "a", count: AgentRows.rowLimit)
        let subject = snap(.codex, [reading("codex.model", .string(exactly))])
        #expect(row("codex.model", in: subject)?.value == exactly)
        let over = snap(.codex, [reading("codex.model", .string(exactly + "b"))])
        #expect(row("codex.model", in: over)?.value.count == AgentRows.rowLimit)
    }

    @Test func aLongNameFromTheModelListIsCutToo() {
        let name = String(repeating: "N", count: 40)
        let subject = snap(.codex, [reading("codex.model", .string("m"))], models: [HarnessModel(id: "m", name: name)])
        #expect(row("codex.model", in: subject)?.value.count == AgentRows.rowLimit)
        #expect(row("codex.model", in: subject)?.fullValue == name)
    }

    @Test(arguments: [
        ("gp\u{07}t\u{00}-x", "gpt-x"), ("one\ntwo", "onetwo"), ("tab\there", "tabhere"),
        ("a\u{202E}b\u{2066}c", "abc"), ("x\u{2028}y\u{2029}z", "xyz"), ("plain", "plain"),
    ])
    func controlCharactersNeverReachALabel(_ raw: String, _ cleaned: String) {
        #expect(AgentRows.clean(raw) == cleaned)
        let subject = snap(.codex, [reading("codex.model", .string(raw))])
        #expect(row("codex.model", in: subject)?.value == cleaned)
        #expect(row("codex.model", in: subject)?.fullValue == cleaned)
    }

    @Test func controlCharactersInAMemberNameOrAListItemAreRemoved() {
        let subject = snap(.claude, [
            reading("claude.effort", .string("high"), instance: "mo\u{07}del\n"),
            reading("claude.plugins", .list(["on:pl\u{1B}ug\nin"])),
        ])
        #expect(row("claude.effort", "mo\u{07}del\n", in: subject)?.label == "Effort · model")
        let page = AgentRows.listPage(HarnessRowID("claude.plugins"), .claude, in: subject)
        #expect(page?.items.map(\.text) == ["plugin"])
    }

    @Test(arguments: [
        (1_234_567, "1,234,567"), (0, "0"), (999, "999"), (1_000, "1,000"), (100_000, "100,000"), (-4_500, "-4,500"),
    ])
    func groupedDigits(_ number: Int, _ expected: String) {
        #expect(AgentRows.grouped(number) == expected)
    }

    @Test func aCountReadsNoneOneOrN() {
        #expect([0, -1, 1, 2, 11].map(AgentRows.countText) == ["None", "None", "1", "2", "11"])
    }
}

// MARK: - Lists

@Suite struct AgentsSettingsModelListTests {
    private func plugins() -> HarnessReading {
        reading("claude.plugins", .list(["on:a", "off:b", "on:c"]))
    }

    @Test func aListWithMembersOpensAndShowsOnAndOff() {
        let subject = snap(.claude, [plugins()])
        let list = row("claude.plugins", in: subject)
        #expect(list?.value == "2 on", "the summary counts the members that are on")
        #expect(list?.action == .open(HarnessRowID("claude.plugins")))
        let page = AgentRows.listPage(HarnessRowID("claude.plugins"), .claude, in: subject)
        #expect(page?.title == "Plugins")
        #expect(page?.items == [AgentListItem(text: "a", trailing: "On"), AgentListItem(text: "b", trailing: "Off"),
                                AgentListItem(text: "c", trailing: "On")])
        #expect(page?.footer == nil)
    }

    @Test func codexPluginsAndAppsReadTheSameWay() {
        let subject = snap(.codex, [reading("codex.plugins", .list(["on:github", "off:linear"])),
                                    reading("codex.apps", .list(["off:calendar"]))])
        #expect(row("codex.plugins", in: subject)?.value == "1 on")
        #expect(row("codex.apps", in: subject)?.value == "0 on")
        #expect(AgentRows.listPage(HarnessRowID("codex.plugins"), .codex, in: subject)?.items
                == [AgentListItem(text: "github", trailing: "On"), AgentListItem(text: "linear", trailing: "Off")])
    }

    @Test func aCodexAttributionWithNoValueShowsTheCatalogNote() {
        let subject = snap(.codex, [reading("codex.attribution", nil)])
        #expect(row("codex.attribution", in: subject)?.value == "Set in your ChatGPT account. Bellhop can't read it.")
    }

    @Test func aValueFromPackagedDefaultsIsUnset() {
        let subject = snap(.codex, [reading("codex.model", nil)])
        #expect(row("codex.model", in: subject)?.value == "Default")
        #expect(row("codex.model", in: subject)?.valueIsUnset == true)
        #expect(row("codex.model", in: subject)?.origin == nil)
    }

    @Test func aMemberWithNoStateShowsNothingAtTheRight() {
        let subject = snap(.claude, [reading("claude.plugins", .list(["a", "on:b", "off:on:c"]))])
        let page = AgentRows.listPage(HarnessRowID("claude.plugins"), .claude, in: subject)
        #expect(page?.items == [AgentListItem(text: "a", trailing: nil), AgentListItem(text: "b", trailing: "On"),
                                AgentListItem(text: "on:c", trailing: "Off")])
        #expect(row("claude.plugins", in: subject)?.value == "1 on")
    }

    @Test func aPlainListShowsTheLayerOfTheFirstNonIgnoredLayerThatHoldsEachItem() {
        // One value per layer, a list of that layer's items, no per-item detail: the shape the projections emit.
        let layers = [HarnessLayerValue(layer: .project, value: .list(["/b", "/c"])),
                      HarnessLayerValue(layer: .user, value: .list(["/a", "/b"]))]
        let subject = snap(.claude, [reading("claude.extraFolders", .list(["/b", "/c", "/a", "/d"]), layers: layers)])
        let page = AgentRows.listPage(HarnessRowID("claude.extraFolders"), .claude, in: subject)
        #expect(page?.items == [AgentListItem(text: "/b", trailing: "Project"), AgentListItem(text: "/c", trailing: "Project"),
                                AgentListItem(text: "/a", trailing: "settings.json"), AgentListItem(text: "/d", trailing: nil)])
    }

    @Test func anIgnoredLayerIsNotAnItemsOrigin() {
        let layers = [HarnessLayerValue(layer: .project, value: .list(["/a"]), ignored: true),
                      HarnessLayerValue(layer: .user, value: .list(["/a"]))]
        let subject = snap(.claude, [reading("claude.extraFolders", .list(["/a"]), layers: layers)])
        #expect(AgentRows.listPage(HarnessRowID("claude.extraFolders"), .claude, in: subject)?.items.map(\.trailing)
                == ["settings.json"])
    }

    @Test func aSingleStringLayerValueAndAnOnOffPrefixAreMatchedByName() {
        let one = HarnessReading(id: "claude.fallback", value: .string("opus"), origin: .local,
                                 layers: [HarnessLayerValue(layer: .local, value: .string("opus"))])
        #expect(AgentRows.listPage(HarnessRowID("claude.fallback"), .claude, in: snap(.claude, [one]))?.items
                == [AgentListItem(text: "opus", trailing: "Project (local)")])
        let layers = [HarnessLayerValue(layer: .project, value: .list(["off:x", "on:y"])),
                      HarnessLayerValue(layer: .user, value: .list(["on:z"]))]
        let held = reading("claude.fallback", .list(["x", "on:y", "z", "w"]), layers: layers)
        #expect(AgentRows.listPage(HarnessRowID("claude.fallback"), .claude, in: snap(.claude, [held]))?.items
                == [AgentListItem(text: "x", trailing: "Project"), AgentListItem(text: "on:y", trailing: "Project"),
                    AgentListItem(text: "z", trailing: "settings.json"), AgentListItem(text: "w", trailing: nil)],
                "an on: or off: prefix is not part of the name")
    }

    @Test func aListWithNoLayersTakesTheReadingsOwnOrigin() {
        let files = HarnessReading(id: "codex.rules", value: .list(["a.rules"]), origin: .user)
        #expect(AgentRows.listPage(HarnessRowID("codex.rules"), .codex, in: snap(.codex, [files]))?.items
                == [AgentListItem(text: "a.rules", trailing: "Your Codex folder")])
        let none = HarnessReading(id: "codex.rules", value: .list(["a.rules"]))
        #expect(AgentRows.listPage(HarnessRowID("codex.rules"), .codex, in: snap(.codex, [none]))?.items.first?.trailing == nil)
    }

    @Test func fileNameListsOpenToTheirNames() {
        let subject = snap(.codex, [reading("codex.rules", .list(["default.rules", "git.rules"]))])
        #expect(row("codex.rules", in: subject)?.value == "2")
        #expect(AgentRows.listPage(HarnessRowID("codex.rules"), .codex, in: subject)?.items.map(\.text)
                == ["default.rules", "git.rules"])
    }

    @Test func anEmptyListShowsNoneAndOpensNothing() {
        let subject = snap(.claude, [reading("claude.plugins", .list([]))])
        #expect(row("claude.plugins", in: subject)?.value == "None")
        #expect(row("claude.plugins", in: subject)?.action == nil)
        #expect(AgentRows.listPage(HarnessRowID("claude.plugins"), .claude, in: subject) == nil)
        #expect(row("claude.plugins", in: snap(.claude))?.action == nil)
    }

    @Test func aCountOnlyListHasNoPage() {
        let subject = snap(.claude, [reading("claude.hooks", .count(3))])
        #expect(row("claude.hooks", in: subject)?.value == "3")
        #expect(row("claude.hooks", in: subject)?.action == nil)
        #expect(AgentRows.listPage(HarnessRowID("claude.hooks"), .claude, in: subject) == nil)
    }

    @Test func anInformationRowAndAnotherHarnessHaveNoListPage() {
        let subject = snap(.claude, [reading("claude.model", .string("fable")), plugins()])
        #expect(AgentRows.listPage(HarnessRowID("claude.model"), .claude, in: subject) == nil)
        #expect(AgentRows.listPage(HarnessRowID("claude.plugins"), .codex, in: subject) == nil)
        #expect(AgentRows.listPage(HarnessRowID("codex.plugins"), .claude, in: subject) == nil)
        #expect(AgentRows.listPage(HarnessRowID("claude.unknown"), .claude, in: subject) == nil)
    }

    @Test func theEffortForAllModelsPageSaysItIsIgnored() {
        let layers = [HarnessLayerValue(layer: .project, value: .string("max")),
                      HarnessLayerValue(layer: .user, value: .string("xhigh"))]
        let subject = snap(.claude, [reading("claude.effortAll", .string("max"), origin: .project, layers: layers)])
        let effort = row("claude.effortAll", in: subject)
        #expect(effort?.value == "Max")
        #expect(effort?.origin == "Project")
        #expect(effort?.action == .open(HarnessRowID("claude.effortAll")))
        let page = AgentRows.listPage(HarnessRowID("claude.effortAll"), .claude, in: subject)
        #expect(page?.items == [AgentListItem(text: "Max", trailing: "Project"),
                                AgentListItem(text: "Extra high", trailing: "settings.json")])
        #expect(page?.footer == "Current models ignore this in your own settings, but follow it in a project’s.")
    }
}

// MARK: - Warnings and the root

// MARK: - Lists from the real projections

/// The model driven by what the two projections print for fixture bytes, since a hand-built reading can
/// hold a shape the projections never produce: both emit one `.list` per layer and set no per-item detail.
@Suite struct AgentsSettingsModelProjectedListTests {
    private func claude(user: String? = nil, project: String? = nil, local: String? = nil,
                        agents: [String: [String]] = [:]) -> HarnessSnapshot {
        let result = ClaudeSettingsProjection.readings(
            layers: [(.local, local.map { Data($0.utf8) }), (.project, project.map { Data($0.utf8) }),
                     (.user, user.map { Data($0.utf8) })],
            fileNames: agents)
        return HarnessSnapshot(harness: .claude, version: "sha256:t", readings: result.readings)
    }

    private func origins(_ id: String, _ harness: AgentHarness, in snapshot: HarnessSnapshot) -> [String: String?] {
        let items = AgentRows.listPage(HarnessRowID(id), harness, in: snapshot)?.items ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.text, $0.trailing) })
    }

    private func sources(_ id: String, in snapshot: HarnessSnapshot) -> [AgentSource]? {
        HarnessCatalog.setting(id).map {
            AgentRows.sources($0, AgentRows.lookup(id, in: snapshot), in: snapshot)
        }
    }

    @Test func claudeAgentFilesNameTheirFolderAndAFileSettingItsFile() {
        let subject = claude(user: #"{"fallbackModel":["opus"]}"#,
                             agents: ["user": ["reviewer.md"], "project": ["site.md"]])
        #expect(sources("claude.agentFiles", in: subject)?.map(\.layer) == ["Project", "Your Claude folder"])
        #expect(sources("claude.fallback", in: subject)?.map(\.layer) == ["settings.json"])
        let missing = claude(user: "{}")
        #expect(sources("claude.agentFiles", in: missing)?.map(\.layer) == ["No value in visible settings"])
    }

    @Test func claudeExtraFoldersShowTheLayerThatHoldsEachFolder() {
        let subject = claude(
            user: #"{"permissions":{"additionalDirectories":["/Users/you/notes","/Users/you/shared"]}}"#,
            project: #"{"permissions":{"additionalDirectories":["/Users/you/shared","/Users/you/assets"]}}"#,
            local: #"{"permissions":{"additionalDirectories":["/Users/you/scratch"]}}"#)
        #expect(origins("claude.extraFolders", .claude, in: subject) == [
            "/Users/you/notes": "settings.json", "/Users/you/shared": "Project", "/Users/you/assets": "Project",
            "/Users/you/scratch": "Project (local)"])
    }

    @Test func claudeFallbackModelsComeFromTheOneFileThatWins() {
        let subject = claude(user: #"{"fallbackModel":["opus"]}"#, project: #"{"fallbackModel":["sonnet","haiku"]}"#)
        #expect(origins("claude.fallback", .claude, in: subject) == ["sonnet": "Project", "haiku": "Project"])
    }

    @Test func claudeProjectServersShowTheirFile() {
        let subject = claude(project: #"{"enabledMcpjsonServers":["linear"]}"#,
                             local: #"{"enabledMcpjsonServers":["github"],"disabledMcpjsonServers":["slack"]}"#)
        #expect(origins("claude.mcpOn", .claude, in: subject) == ["linear": "Project", "github": "Project (local)"])
        #expect(origins("claude.mcpOff", .claude, in: subject) == ["slack": "Project (local)"])
    }

    @Test func claudeCustomAgentsShowTheFolderTheyAreIn() {
        let subject = claude(user: "{}", agents: ["user": ["reviewer.md", "planner.md"], "project": ["planner.md", "site.md"]])
        let shown = origins("claude.agentFiles", .claude, in: subject)
        #expect(shown.count == 3)
        #expect(shown["reviewer.md"] == "Your Claude folder")
        #expect(shown["planner.md"] == "Project", "the project's copy is the one in effect")
        #expect(shown["site.md"] == "Project")
    }

    @Test func claudePluginsStillShowOnAndOffAndNoOrigin() {
        let subject = claude(user: #"{"enabledPlugins":{"a@m":true,"b@m":false}}"#,
                             project: #"{"enabledPlugins":{"b@m":true}}"#)
        #expect(origins("claude.plugins", .claude, in: subject) == ["a@m": "On", "b@m": "On"])
    }

    // MARK: Codex

    private func object(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    private func codex(config: String, origins: String, layers: String, fileNames: [String: [String]] = [:]) -> HarnessSnapshot {
        let reply = object(#"{"config":\#(config),"origins":\#(origins),"layers":\#(layers)}"#)
        return CodexConfigProjection.snapshot(configRead: reply, models: [], profiles: [], requirements: nil,
                                              fileNames: fileNames, cwd: nil)
            ?? HarnessSnapshot(harness: .codex)
    }

    private let userName = #"{"type":"user","file":"/Users/you/.codex/config.toml","profile":null}"#
    private let projectName = #"{"type":"project","dotCodexFolder":"/Users/you/work/site/.codex"}"#

    @Test func codexProjectDocNamesShowTheLayerInEffect() {
        let key = "project_doc_fallback_filenames"
        let subject = codex(
            config: #"{"\#(key)":["TEAM.md","LOCAL.md"]}"#,
            origins: #"{"\#(key)":{"name":\#(projectName),"version":"sha256:p"}}"#,
            layers: #"""
            [{"name":\#(projectName),"version":"sha256:p","config":{"\#(key)":["TEAM.md","LOCAL.md"]}},
             {"name":\#(userName),"version":"sha256:u","config":{"\#(key)":["CLAUDE.md"]}}]
            """#)
        #expect(origins("codex.docNames", .codex, in: subject) == ["TEAM.md": "Project", "LOCAL.md": "Project"])
    }

    @Test func codexRuleFilesAndAgentFilesNameTheirFolder() {
        let subject = codex(config: "{}", origins: "{}",
                            layers: #"[{"name":\#(userName),"version":"sha256:u","config":{}}]"#,
                            fileNames: ["rules": ["default.rules", "git.rules"], "agents": ["triage.toml"]])
        let folder = "Your Codex folder"
        #expect(origins("codex.rules", .codex, in: subject) == ["default.rules": folder, "git.rules": folder])
        #expect(origins("codex.agentFiles", .codex, in: subject) == ["triage.toml": folder])
        // These readings have a value and an origin and no layers.
        #expect(sources("codex.rules", in: subject)
                == [AgentSource(layer: folder, value: "2", note: "In effect")])
        #expect(sources("codex.agentFiles", in: subject)
                == [AgentSource(layer: folder, value: "1", note: "In effect")])
        #expect(sources("codex.docNames", in: subject)
                == [AgentSource(layer: "No value in visible settings", value: "None", note: nil)])
    }

    @Test func codexPluginsShowOnAndOff() {
        let subject = codex(
            config: #"{"plugins":{"github":{"enabled":true},"linear":{"enabled":false}}}"#,
            origins: "{}", layers: #"[{"name":\#(userName),"version":"sha256:u","config":{"plugins":{"github":{"enabled":true},"linear":{"enabled":false}}}}]"#)
        let page = AgentRows.listPage(HarnessRowID("codex.plugins"), .codex, in: subject)
        #expect(page?.items == [AgentListItem(text: "github", trailing: "On"), AgentListItem(text: "linear", trailing: "Off")])
    }
}

@Suite struct AgentsSettingsModelWarningTests {
    @Test(arguments: [
        ("claude.mode", HarnessValue.string("bypassPermissions"), AgentWarning.promptsOff),
        ("claude.mode", .string("dontAsk"), .promptsOff),
        ("codex.approval", .string("never"), .promptsOff),
        ("codex.sandbox", .string("danger-full-access"), .fullAccess),
        ("codex.profile", .string(":danger-full-access"), .fullAccess),
        ("claude.hooksOff", .bool(true), .caution),
        ("claude.warningHidden", .bool(true), .caution),
    ])
    func eachWarningValueLightsItsRow(_ id: String, _ value: HarnessValue, _ expected: AgentWarning) {
        let harness: AgentHarness = id.hasPrefix("claude") ? .claude : .codex
        #expect(AgentRows.warning(id, value) == expected)
        #expect(row(id, in: snap(harness, [reading(id, value)]))?.warning == expected)
    }

    @Test(arguments: [
        ("claude.mode", HarnessValue.string("plan")), ("claude.mode", .string("default")),
        ("claude.mode", .string("manual")), ("claude.mode", .string("acceptEdits")), ("claude.mode", .string("auto")),
        ("codex.approval", .string("on-request")), ("codex.approval", .string("untrusted")),
        ("codex.approval", .string("granular")),
        ("codex.sandbox", .string("read-only")), ("codex.sandbox", .string("workspace-write")),
        ("codex.profile", .string(":read-only")), ("codex.profile", .string(":workspace")),
        ("codex.profile", .string("agentic")), ("codex.reviewer", .string("auto_review")),
        ("claude.hooksOff", .bool(false)), ("claude.model", .string("bypassPermissions")),
        ("codex.web", .string("live")), ("claude.mode", .present),
    ])
    func nothingElseLightsAnything(_ id: String, _ value: HarnessValue) {
        #expect(AgentRows.warning(id, value) == nil)
    }

    @Test func anUnsetValueWarnsAboutNothing() {
        #expect(AgentRows.warning("claude.mode", nil) == nil)
        #expect(row("claude.mode", in: snap(.claude))?.warning == nil)
    }

    @Test(arguments: [
        ([("codex.approval", "never")], "Prompts off"),
        ([("codex.approval", "never"), ("codex.sandbox", "danger-full-access")], "Prompts off"),
        ([("codex.sandbox", "danger-full-access")], "Full access"),
        ([("codex.profile", ":danger-full-access")], "Full access"),
        ([("codex.approval", "on-request"), ("codex.sandbox", "workspace-write")], ""),
    ])
    func codexReadsPromptsOffBeforeFullAccess(_ values: [(String, String)], _ phrase: String) {
        let snapshot = snap(.codex, values.map { reading($0.0, .string($0.1)) })
        let warning = AgentRows.rootWarning(snapshot)
        #expect(warning.flatMap(AgentRows.phrase) ?? "" == phrase)
    }

    @Test(arguments: [
        (AgentWarning?.none, AgentWarning?.none, ""),
        (.promptsOff, nil, "Prompts off in Claude Code"),
        (nil, .promptsOff, "Prompts off in Codex"),
        (nil, .fullAccess, "Full access in Codex"),
        (.promptsOff, .promptsOff, "Prompts off in both"),
        (.promptsOff, .fullAccess, "Prompts off in Claude Code, full access in Codex"),
        (.caution, nil, ""),
        (.caution, .promptsOff, "Prompts off in Codex"),
    ])
    func theRootValueUsesTheWarningPhrases(_ claude: AgentWarning?, _ codex: AgentWarning?, _ expected: String) {
        #expect(AgentRows.rootValue(claude: claude, codex: codex) == expected)
    }

    @Test func theRootValueComesFromTheLastSnapshotsOfBothHarnesses() {
        let claude = snap(.claude, [reading("claude.mode", .string("bypassPermissions"))])
        let codex = snap(.codex, [reading("codex.sandbox", .string("danger-full-access"))])
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(claude), .codex: .loaded(codex)]))
        #expect(model.rootValue == "Prompts off in Claude Code, full access in Codex")
        #expect(model.rootWarns)
        let both = snap(.codex, [reading("codex.approval", .string("never"))])
        let twice = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(claude), .codex: .loaded(both)]))
        #expect(twice.rootValue == "Prompts off in both")
    }

    @Test func theRootValueSurvivesAFailedRefresh() {
        let codex = snap(.codex, [reading("codex.approval", .string("never"))])
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.codex: .failed(.noAnswer)], kept: [.codex: codex]))
        #expect(model.rootValue == "Prompts off in Codex")
    }

    @Test func theRootValueIsEmptyUntilASnapshotExists() {
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loading, .codex: .failed(.noProgram)]))
        #expect(model.rootValue == "")
        #expect(model.rootWarns == false)
    }

    @Test func aValueTheCatalogOffersLightsNothingAtTheRoot() {
        let claude = snap(.claude, [reading("claude.mode", .string("acceptEdits")), reading("claude.hooksOff", .bool(true))])
        let codex = snap(.codex, [reading("codex.approval", .string("on-request")),
                                  reading("codex.profile", .string(":workspace"))])
        let model = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(claude), .codex: .loaded(codex)]))
        #expect(model.rootValue == "", "a caution row warns on its own row and not on the root")
    }
}

// MARK: - Demo states

@Suite struct AgentsSettingsModelDemoTests {
    @Test func oneCaseForEveryAgentsSnapshot() {
        let shots = ["settings-root-agents-warning", "settings-agents-claude", "settings-agents-codex",
                     "settings-agents-project", "settings-agents-managed", "settings-agents-noprompt",
                     "settings-agents-long", "settings-agents-long-profile", "settings-agents-claude-review",
                     "settings-agents-loading",
                     "settings-agents-failed",
                     "settings-agents-failed-stale", "settings-agents-invalid", "settings-agents-no-codex",
                     "settings-agents-folder", "settings-agents-list",
                     "settings-agents-search", "settings-agents-search-empty", "settings-agents-configured",
                     "settings-agents-rules", "settings-agents-rules-end", "settings-agents-rules-counts",
                     "settings-agents-topic",
                     "settings-agents-topic-open", "settings-agents-topic-context", "settings-agents-more",
                     "settings-agents-topic-failed-stale", "settings-agents-detail-info",
                     "settings-agents-detail-unset", "settings-agents-detail-toggle", "settings-agents-detail-mode",
                     "settings-agents-detail-long",
                     "settings-agents-choice", "settings-agents-choice-confirm", "settings-agents-choice-saving",
                     "settings-agents-choice-saved", "settings-agents-choice-overridden",
                     "settings-agents-choice-conflict", "settings-agents-choice-refused",
                     "settings-agents-choice-readonly", "settings-agents-choice-models",
                     "settings-agents-choice-compact", "settings-agents-choice-unknown-model",
                     "settings-agents-toggle-confirm", "settings-agents-choice-loosen",
                     "settings-agents-restart", "settings-agents-restart-codex", "settings-agents-restart-confirm",
                     "settings-agents-restart-stopping", "settings-agents-restart-done",
                     "settings-agents-restart-failed-stop", "settings-agents-restart-failed-resume",
                     "settings-agents-restart-long", "settings-agents-choice-saved-stale"]
        #expect(AgentsDemoState.allCases.map(\.fileName) == shots)
        #expect(Set(shots).count == shots.count)
    }

    @Test func everyStateBuildsWithoutStartingAnything() {
        for state in AgentsDemoState.allCases {
            let model = AgentsSettingsModel.demo(state)
            let before = model.store.loads
            model.settingsDidOpen()
            model.pageDidOpen()
            model.perform(.retry)
            model.perform(.tab(model.tab == .claude ? .codex : .claude))
            model.perform(.tab(model.tab == .claude ? .codex : .claude))
            #expect(model.store.loads == before, "\(state): the demo store has no runner")
        }
    }

    @Test(arguments: [
        (AgentsDemoState.rootWarning, AgentsRoute?.none, false), (.claude, .home, false), (.codex, .home, false),
        (.project, .home, false), (.noPrompt, .home, false), (.long, .home, false),
        (.loading, .home, false), (.failed, .home, false), (.failedStale, .home, false), (.invalid, .home, false),
        (.noCodex, .home, false), (.folder, .folder, false),
        (.list, .list(HarnessRowID("claude.plugins")), false),
        (.search, .home, false), (.searchEmpty, .home, false), (.configured, .home, false),
        (.rules, .list(AgentTopics.rulesRow), false), (.rulesEnd, .list(AgentTopics.rulesRow), true),
        (.rulesCounts, .list(AgentTopics.rulesRow), false),
        (.topic, .topic(.model), false), (.topicOpen, .topic(.model), false), (.topicContext, .topic(.context), false),
        (.more, .topic(.more), false), (.managed, .topic(.tools), false), (.toggleConfirm, .topic(.tools), false),
        (.topicFailedStale, .topic(.tools), false), (.longProfile, .topic(.permissions), false),
        (.detailInfo, .list(HarnessRowID("codex.sandbox")), false),
        (.detailUnset, .list(HarnessRowID("claude.sandbox")), false),
        (.detailToggle, .list(HarnessRowID("claude.fast")), false),
        (.detailMode, .list(HarnessRowID("claude.mode")), false),
        (.detailLong, .list(HarnessRowID("claude.blockWrites")), false),
        (.restart, .home, true), (.restartCodex, .home, true), (.restartConfirm, .home, true),
        (.restartLong, .home, true), (.choiceModels, .list(HarnessRowID("codex.model")), true),
    ])
    func eachStateNamesItsPageAndScroll(_ state: AgentsDemoState, _ route: AgentsRoute?, _ end: Bool) {
        #expect(state.route == route)
        #expect(state.scrollsToEnd == end)
    }

    @Test func theLoadedStatesShowGroupsForTheirHarness() {
        for (state, tab) in [(AgentsDemoState.claude, AgentHarness.claude), (.codex, .codex), (.project, .codex),
                             (.managed, .codex), (.noPrompt, .codex), (.long, .codex), (.topic, .claude),
                             (.list, .claude), (.folder, .claude)] {
            let model = AgentsSettingsModel.demo(state)
            #expect(model.tab == tab, "\(state)")
            #expect(model.pageState == .loaded, "\(state)")
            #expect(model.home != nil && !model.topicRows.isEmpty, "\(state)")
            #expect(model.topicRows.allSatisfy { !$0.value.isEmpty && !$0.label.isEmpty }, "\(state)")
        }
    }

    @Test func theFailureStatesShowTheirStatus() {
        #expect(AgentsSettingsModel.demo(.loading).pageState == .loading)
        #expect(AgentsSettingsModel.demo(.loading).home == nil)
        #expect(AgentsSettingsModel.demo(.failed).pageState
                == .failed(AgentsReadStatus(text: "Codex didn't answer.", dot: .red)))
        #expect(AgentsSettingsModel.demo(.invalid).pageState
                == .failed(AgentsReadStatus(text: "settings.json isn't valid JSON. Fix it in an editor; Bellhop won't change it.",
                                            dot: .red)))
        #expect(AgentsSettingsModel.demo(.noCodex).pageState
                == .failed(AgentsReadStatus(text: "Codex isn't installed, or Bellhop can't find it.", dot: .amber)))
        let stale = AgentsSettingsModel.demo(.failedStale)
        #expect(stale.pageState == .failedStale(AgentsReadStatus(text: "Codex didn't answer.", dot: .red)))
        #expect(stale.home != nil, "the last page stays under the status line")
    }

    @Test func theRootShotWarnsAboutCodex() {
        let model = AgentsSettingsModel.demo(.rootWarning)
        #expect(model.rootValue == "Prompts off in Codex")
        #expect(model.rootWarns)
        #expect(AgentsSettingsModel.demo(.noPrompt).rootValue == "Prompts off in Codex")
        #expect(AgentsSettingsModel.demo(.claude).rootValue == "")
    }

    @Test func theNoPromptShotLightsBothRows() {
        let model = AgentsSettingsModel.demo(.noPrompt)
        let rows = model.topicRows
        #expect(rows.first { $0.id.setting == "codex.approval" }?.warning == .promptsOff)
        #expect(rows.first { $0.id.setting == "codex.approval" }?.value == "Never ask")
        #expect(rows.first { $0.id.setting == "codex.sandbox" }?.warning == .fullAccess)
        #expect(rows.first { $0.id.setting == "codex.sandbox" }?.value == "Full access")
    }

    @Test func theManagedShotHasALockedRow() {
        let rows = AgentsSettingsModel.demo(.managed).topicRows
        let web = rows.first { $0.id.setting == "codex.web" }
        #expect(web?.locked == true)
        #expect(web?.origin == "Managed")
        #expect(web?.action == nil)
    }

    @Test func theProjectShotChoosesAFolderAndShowsAProjectOrigin() {
        let model = AgentsSettingsModel.demo(.project)
        #expect(model.folder == "/Users/you/work/site")
        #expect(model.folderValue == "~/work/site")
        let modelRow = model.topicRows.first { $0.id.setting == "codex.model" }
        #expect(modelRow?.origin == "Project")
        #expect(modelRow?.value == "GPT-6.2-Sol")
    }

    @Test(arguments: [AgentsDemoState.long, .longProfile])
    func theLongShotsCutAModelAFolderAndKeepTheProfileWhole(state: AgentsDemoState) {
        let model = AgentsSettingsModel.demo(state)
        let rows = model.topicRows
        let modelRow = rows.first { $0.id.setting == "codex.model" }
        #expect(modelRow?.fullValue.count == 60)
        #expect(modelRow?.value.count == AgentRows.rowLimit)
        let profile = rows.first { $0.id.setting == "codex.profile" }
        #expect(profile?.fullValue == "team-sandbox-with-network-access-and-readonly-credentials")
        #expect(profile?.value.count == AgentRows.rowLimit)
        #expect(model.folderValue.count == AgentsSettingsModel.folderLimit)
        #expect(model.folderValue.contains("…"))
    }

    @Test func theClaudeShotShowsTheExpectedRows() {
        let model = AgentsSettingsModel.demo(.claude)
        let rows = model.topicRows
        func text(_ id: String, _ instance: String? = nil) -> String? {
            rows.first { $0.id == HarnessRowID(id, instance) }.map { "\($0.label)|\($0.value)|\($0.origin ?? "")" }
        }
        #expect(text("claude.model") == "Model|Fable|settings.json")
        #expect(text("claude.effort", "claude-fable-5-2") == "Effort · Fable 5.2|High|settings.json")
        #expect(text("claude.effort", "claude-opus-5-5") == "Effort · Opus 5.5|Extra high|settings.json")
        #expect(text("claude.rules") == "Rules|45 allow · 17 ask · 108 deny|")
        #expect(model.snapshot.map { AgentRows.groups(.claude, $0).map(\.title).first } == "MODEL")
        #expect(model.revealTitle == "Show settings.json in Finder")
    }

    @Test func theListShotHasElevenPluginsOnAndOff() {
        let model = AgentsSettingsModel.demo(.list)
        guard case .list(let id)? = AgentsDemoState.list.route else { Issue.record("no list route"); return }
        guard case .list(let page)? = model.detail(id)?.body else { Issue.record("no list body"); return }
        #expect(page.items.count == 11)
        #expect(page.items.contains { $0.trailing == "On" })
        #expect(page.items.contains { $0.trailing == "Off" })
        #expect(model.title(for: .list(id)) == "Plugins")
    }

    @Test func theFolderShotHasThreeFoldersOneLong() {
        let model = AgentsSettingsModel.demo(.folder)
        #expect(model.folderRows.count == 4)
        #expect(model.folderRows.dropFirst().map(\.selected) == [false, true, false])
        #expect(model.folderRows.contains { $0.title.contains("…") })
        #expect(model.folderChoices.count == 3)
    }

    @Test func theMoreShotEndsWithTheRevealRow() {
        let model = AgentsSettingsModel.demo(.more)
        #expect(model.topicPage(.more)?.links.map(\.topic) == AgentsTopic.moreList)
        #expect(model.keyRows(for: .topic(.more)).last == .reveal(.claude))
        #expect(model.topicPage(.provider)?.rows.first?.row.value == "Anthropic")
    }

    @Test func theTopicShotsFoldFourRowsAndOpenThem() {
        let folded = AgentsSettingsModel.demo(.topic), open = AgentsSettingsModel.demo(.topicOpen)
        #expect(folded.topicPage(.model)?.folded.count == 4)
        #expect(!folded.isExpanded(.model))
        #expect(open.isExpanded(.model))
        #expect(folded.topicPage(.model)?.foldHint != nil)
    }

    @Test func theProfileToggleAndStaleShotsShowTheirRows() {
        let profile = AgentsSettingsModel.demo(.longProfile).topicPage(.permissions)
        #expect(profile?.rows.contains { $0.id.setting == "codex.profile" } == true,
                "the profile is drawn without opening the fold")
        #expect(AgentsSettingsModel.demo(.toggleConfirm).question?.row == HarnessRowID("codex.mcp", "linear"))
        let stale = AgentsSettingsModel.demo(.topicFailedStale)
        let rows = stale.topicPage(.tools)?.rows.map(\.row) ?? []
        #expect(stale.pageState == .failedStale(AgentsReadStatus(text: "Codex didn't answer.", dot: .red)))
        #expect(rows.contains { $0.control != nil })
        #expect(rows.allSatisfy { $0.control == nil || !$0.enabled })
    }

    @Test func theDetailShotsShowOneKindOfPageEach() throws {
        func page(_ state: AgentsDemoState) throws -> AgentDetailPage {
            guard case .list(let id)? = state.route else { throw NoDetail() }
            return try #require(AgentsSettingsModel.demo(state).detail(id))
        }
        let info = try page(.detailInfo)
        #expect(info.body == .none && info.metaNote == "Read-only")
        #expect(try page(.detailUnset).sources.map(\.layer) == ["No value in visible settings"])
        guard case .toggle = try page(.detailToggle).body else { Issue.record("no switch"); return }
        let mode = try page(.detailMode)
        #expect(mode.valueSentence != nil && mode.timing != nil && mode.body == .none)
        #expect(mode.sources.first?.value == "Manual")
        let long = try page(.detailLong)
        #expect(long.headerTitle == "Setting")
        #expect(long.heading == "Block writes outside the folder")
    }
}

private struct NoDetail: Error {}

// MARK: - Changing settings

private func loaded(_ snapshot: HarnessSnapshot, folders: [String] = []) -> (AgentsSettingsModel, FakeHarnessRunner) {
    let fake = FakeHarnessRunner()
    let model = liveModel(fake, folders: folders)
    if snapshot.harness == .codex { model.perform(.tab(.codex)) } else { model.pageDidOpen() }
    fake.answer(0, 0, harnessJSON(snapshot))
    return (model, fake)
}

private func optionIndex(_ value: HarnessValue?, _ id: String, instance: String? = nil, in snapshot: HarnessSnapshot) -> Int {
    guard let setting = HarnessCatalog.setting(id),
          let index = HarnessCatalog.options(for: setting, instance: instance, in: snapshot).firstIndex(where: { $0.value == value })
    else { Issue.record("no option \(String(describing: value)) for \(id)"); return -1 }
    return index
}

private func writes(_ fake: FakeHarnessRunner) -> [[String]] {
    fake.calls.map(\.args).filter { $0.count > 1 && $0[1] == "write" }
}

private func sentRequest(_ fake: FakeHarnessRunner) -> HarnessWriteRequest? {
    writes(fake).last.flatMap { $0.count == 3 ? HarnessWriteRequest.decode($0[2]) : nil }
}

private func answerLastWrite(_ fake: FakeHarnessRunner, _ result: HarnessWriteResult) {
    let index = fake.calls.lastIndex { $0.args.count > 1 && $0.args[1] == "write" } ?? -1
    let code: Int32 = ["ok", "overridden"].contains(result.status) ? 0 : 1
    fake.answer(index, code, String(decoding: (try? JSONEncoder().encode(result)) ?? Data(), as: UTF8.self))
}

extension AgentsSettingsModel {
    /// Every row the topic pages hold, folded ones included.
    var topicRows: [AgentRow] {
        AgentsTopic.allCases.flatMap { topicPage($0).map { $0.rows + $0.folded } ?? [] }.map(\.row)
    }
}

private let claudeHome = snap(.claude, [reading("claude.model", .string("fable"))])
private let openModel = HarnessRowID("claude.model")

private func projectOverride(_ id: String, in snapshot: HarnessSnapshot) -> AgentChoiceOverride? {
    let reading = AgentRows.lookup(id, in: snapshot)
    return HarnessCatalog.setting(id).flatMap {
        AgentRows.projectOverride($0, reading: reading, user: AgentRows.userValue(reading), in: snapshot)
    }
}

@Suite struct AgentsSettingsModelChoiceTests {
    @Test func aChoiceRowOpensItsPageAndTheTickFollowsTheUserFile() throws {
        let (model, _) = loaded(claudeHome)
        #expect(model.perform(.open(openModel)) == .list(openModel))
        let page = try #require(model.choicePage(openModel))
        #expect(page.title == "Model")
        #expect(page.rows.filter(\.ticked).map(\.name) == ["Fable"])
        #expect(projectOverride("claude.model", in: claudeHome) == nil)
        #expect(page.rows.first?.name == "Default", "the entry that removes the key comes first")
        #expect(page.footer.contains("new sessions"))
    }

    @Test func aProjectLayerDoesNotMoveTheTickAndIsListedAsInEffect() throws {
        let layered = reading("claude.model", .string("sonnet"), origin: .project, layers: [
            HarnessLayerValue(layer: .project, value: .string("sonnet")),
            HarnessLayerValue(layer: .user, value: .string("opus")),
        ])
        let (model, _) = loaded(snap(.claude, [layered]))
        model.perform(.open(openModel))
        let page = try #require(model.choicePage(openModel))
        #expect(page.rows.filter(\.ticked).map(\.name) == ["Opus"], "the tick is what the user's file holds")
        #expect(projectOverride("claude.model", in: snap(.claude, [layered]))
                == AgentChoiceOverride(effectiveValue: "Sonnet", savedValue: "Opus"))
        #expect(page.sources.map(\.layer).count == 2)
        #expect(page.sources.first?.note == "In effect")
        #expect(page.sources.last?.note == nil)
    }

    @Test(arguments: ["[1m]", "-20250929"])
    func aProjectOverrideWithTheSameDisplayNameShowsTheDistinctModelIDs(suffix: String) throws {
        let savedID = "claude-sonnet-4-5"
        let effectiveID = savedID + suffix
        let layered = reading("claude.model", .string(effectiveID), origin: .project, layers: [
            HarnessLayerValue(layer: .project, value: .string(effectiveID)),
            HarnessLayerValue(layer: .user, value: .string(savedID)),
        ])
        let snapshot = snap(.claude, [layered])
        #expect(projectOverride("claude.model", in: snapshot)
                == AgentChoiceOverride(effectiveValue: effectiveID, savedValue: savedID))
    }

    @Test(arguments: [true, false])
    func aProjectSummaryRequiresADifferentEffectiveValue(projectIgnored: Bool) throws {
        let layered = reading("claude.model", .string("opus"), origin: projectIgnored ? .user : .project, layers: [
            HarnessLayerValue(layer: .project, value: .string(projectIgnored ? "sonnet" : "opus"),
                              ignored: projectIgnored),
            HarnessLayerValue(layer: .user, value: .string("opus")),
        ])
        let snapshot = snap(.claude, [layered])
        let page = try #require(AgentRows.choicePage(openModel, .claude, in: snapshot))
        #expect(projectOverride("claude.model", in: snapshot) == nil)
        #expect(page.rows.filter(\.ticked).map(\.name) == ["Opus"])
    }

    @Test func aLocalProjectOverrideKeepsTheFullValueAndIdentifiesAnUnsetDefault() throws {
        let longModel = "custom-provider/" + String(repeating: "model-variant-", count: 8) + "latest"
        let layered = reading("claude.model", .string(longModel), origin: .local)
        let snapshot = snap(.claude, [layered])
        let page = try #require(AgentRows.choicePage(openModel, .claude, in: snapshot))
        #expect(projectOverride("claude.model", in: snapshot)
                == AgentChoiceOverride(effectiveValue: longModel, savedValue: "Not set"))
        #expect(page.rows.filter(\.ticked).map(\.name) == ["Default"])
    }

    @Test func aNumericProjectValueMatchesTheSameSavedNumberWrittenAsText() throws {
        let id = HarnessRowID("codex.compactAt")
        let layered = reading(id.setting, .int(350_000), origin: .project, layers: [
            HarnessLayerValue(layer: .project, value: .int(350_000)),
            HarnessLayerValue(layer: .user, value: .string("350000")),
        ])
        let snapshot = snap(.codex, [layered])
        let page = try #require(AgentRows.choicePage(id, .codex, in: snapshot))
        #expect(projectOverride(id.setting, in: snapshot) == nil)
        #expect(page.rows.filter(\.ticked).count == 1)
    }

    @Test func aModelSetByHandIsKeptAtTheEndTickedAndPickingItAsksNothing() throws {
        let hand = snap(.claude, [reading("claude.model", .string("claude-mystery-9"))])
        let (model, _) = loaded(hand)
        model.perform(.open(openModel))
        let page = try #require(model.choicePage(openModel))
        #expect(page.rows.last?.ticked == true, "never silently lost")
        #expect(page.rows.filter(\.ticked).count == 1)
        model.perform(.pick(optionIndex(.string("claude-mystery-9"), "claude.model", in: hand)))
        #expect(model.question == nil, "it is what the file holds")
    }

    @Test func aValueTheTableDoesNotOfferIsListedAfterTheDefaultTickedAndIsNoTarget() throws {
        let hand = snap(.codex, [reading("codex.web", .string("weird"))])
        let (model, _) = loaded(hand)
        let id = HarnessRowID("codex.web")
        model.perform(.open(id))
        let page = try #require(model.choicePage(id))
        let byHand = try #require(page.rows.first { $0.option == nil })
        #expect(byHand.ticked)
        #expect(byHand.note == "Set by hand")
        #expect(page.rows.first?.name == "Default")
        #expect(page.rows[1].option == nil, "right after the default")
        #expect(model.keyRows(for: .list(id)).count == page.rows.count - 1, "every row but the hand-set one")
        model.perform(.pick(999))
        #expect(model.question == nil, "an index no option has asks nothing")
    }

    @Test func aPickAsksTheQuestionAndSendsNothing() throws {
        let (model, fake) = loaded(claudeHome)
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(.string("opus"), "claude.model", in: claudeHome)))
        let question = try #require(model.question)
        #expect(question.text == "Set Model to Opus for Claude Code?")
        #expect(question.confirm == "Set")
        #expect(question.detail.contains("Applies to new sessions."))
        #expect(!question.pointerOnly)
        #expect(writes(fake).isEmpty, "a pick is not a write")
        #expect(model.saving == nil)
    }

    @Test func confirmSendsExactlyTheRequestTheQuestionHeld() throws {
        let folder = "/Users/you/work/site"
        let (model, fake) = loaded(claudeHome, folders: [folder])
        model.perform(.pickFolder(folder))
        var project = claudeHome
        project.cwd = folder
        fake.answer(1, 0, harnessJSON(project))
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(.string("opus"), "claude.model", in: claudeHome)))
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent == HarnessWriteRequest(harness: .claude, id: "claude.model", op: "set", value: .string("opus"),
                                            version: "sha256:t", cwd: folder))
        #expect(model.question == nil)
        #expect(model.saving?.row == openModel)
        #expect(model.saving?.option != nil)
    }

    @Test func theUnsetEntryRemovesTheKey() throws {
        let (model, fake) = loaded(claudeHome)
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(nil, "claude.model", in: claudeHome)))
        #expect(model.question?.text == "Set Model to Default for Claude Code?")
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent.op == "unset")
        #expect(sent.value == nil)
    }

    @Test func aKeyActivationOfTheAskedChoiceConfirmsAndAnyOtherChoiceDoesNot() throws {
        let (model, fake) = loaded(claudeHome)
        model.perform(.open(openModel))
        let opus = optionIndex(.string("opus"), "claude.model", in: claudeHome)
        #expect(model.keyActivation(of: .pick(opus)) == .pick(opus), "nothing asked yet: Return picks")
        model.perform(.pick(opus))
        #expect(model.keyActivation(of: .pick(opus)) == .confirm)
        let sonnet = optionIndex(.string("sonnet"), "claude.model", in: claudeHome)
        #expect(model.keyActivation(of: .pick(sonnet)) == .pick(sonnet))
        #expect(writes(fake).isEmpty)
    }

    @Test func pickingTheCurrentValueTheAskedOneOrALockedRowAsksNothing() {
        let (model, _) = loaded(claudeHome)
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(.string("fable"), "claude.model", in: claudeHome)))
        #expect(model.question == nil, "already what the file holds")
        model.perform(.pick(-1))
        model.perform(.pick(10_000))
        #expect(model.question == nil)

        let locked = snap(.claude, [reading("claude.model", .string("fable"), origin: .managed, locked: true)])
        let (pinned, _) = loaded(locked)
        pinned.perform(.open(openModel))
        pinned.perform(.pick(optionIndex(.string("opus"), "claude.model", in: locked)))
        #expect(pinned.question == nil, "a managed layer pins the row")
        #expect(pinned.keyRows(for: .list(openModel)).isEmpty)
    }

    @Test func choicesOnAnotherPageAreNotAccepted() {
        let (model, _) = loaded(claudeHome)
        #expect(!model.accepts(.pick(0), on: .home))
        #expect(!model.accepts(.confirm, on: .folder))
        #expect(!model.accepts(.pick(0), on: .list(openModel)), "no choice page is open yet")
        model.perform(.open(openModel))
        #expect(model.accepts(.pick(0), on: .list(openModel)))
        #expect(model.accepts(.confirm, on: .list(openModel)))
        #expect(!model.accepts(.pick(0), on: .list(HarnessRowID("claude.effort"))), "only the page that is open")
        #expect(!model.accepts(.tab(.codex), on: .list(openModel)))
        #expect(!model.accepts(.toggle(HarnessRowID("claude.fast")), on: .list(openModel)))
    }

    @Test func aFailedReadLeavesNoWriteTarget() {
        let fake = FakeHarnessRunner()
        let model = liveModel(fake)
        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(claudeHome))
        model.perform(.open(openModel))
        model.perform(.tab(.codex))
        model.perform(.tab(.claude))
        fake.answer(2, 6)
        guard case .failedStale = model.pageState else { Issue.record("not stale: \(model.pageState)"); return }
        #expect(model.topicRows.allSatisfy { $0.action == nil || $0.opens })
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(.string("opus"), "claude.model", in: claudeHome)))
        #expect(model.question == nil)
        #expect(model.keyRows(for: .list(openModel)).isEmpty)
    }
}

@Suite struct AgentsSettingsModelQuestionTests {
    private func asked() throws -> (AgentsSettingsModel, FakeHarnessRunner) {
        let (model, fake) = loaded(claudeHome, folders: ["/Users/you/work/site"])
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(.string("opus"), "claude.model", in: claudeHome)))
        _ = try #require(model.question)
        return (model, fake)
    }

    @Test func cancelClosesTheQuestionAndWritesNothing() throws {
        let (model, fake) = try asked()
        model.perform(.cancel)
        #expect(model.question == nil)
        #expect(writes(fake).isEmpty)
    }

    @Test func escapeAndLeftCloseTheQuestionBeforeTheyGoBack() throws {
        let (model, fake) = try asked()
        #expect(model.closeQuestion())
        #expect(model.question == nil)
        #expect(!model.closeQuestion(), "with none open the key goes back")
        #expect(writes(fake).isEmpty)
    }

    @Test func movingTheHighlightToAnotherChoiceClosesTheQuestionButMovingOntoItDoesNot() throws {
        let (model, fake) = try asked()
        let opus = optionIndex(.string("opus"), "claude.model", in: claudeHome)
        model.highlightMoved(to: .pick(opus))
        #expect(model.question != nil)
        model.highlightMoved(to: .pick(opus + 1))
        #expect(model.question == nil)
        #expect(writes(fake).isEmpty)
    }

    @Test func aTabAFolderAndBackEachCloseTheQuestionAndWriteNothing() throws {
        let (a, fakeA) = try asked()
        a.perform(.tab(.codex))
        #expect(a.question == nil)
        let (b, fakeB) = try asked()
        b.perform(.pickFolder("/Users/you/work/site"))
        #expect(b.question == nil)
        let (c, fakeC) = try asked()
        #expect(c.back(from: .list(openModel)) == .topic(.model))
        #expect(c.question == nil)
        let (d, fakeD) = try asked()
        d.perform(.retry)
        #expect(d.question == nil)
        for fake in [fakeA, fakeB, fakeC, fakeD] { #expect(writes(fake).isEmpty) }
    }

    @Test func aPageClosedAndOpenedAgainStartsWithNoQuestionAndNoResult() throws {
        let (model, _) = try asked()
        model.settingsDidOpen()
        #expect(model.question == nil)
        #expect(model.writeStatus == nil)
        model.pageDidOpen()
        #expect(model.question == nil)
    }

    @Test func aConfirmWithNoQuestionDoesNothing() {
        let (model, fake) = loaded(claudeHome)
        model.perform(.confirm)
        #expect(writes(fake).isEmpty)
        #expect(model.saving == nil)
    }
}

/// A member row has a control only for a member the user's own file holds.
@Suite struct AgentsSettingsModelMemberControlTests {
    private func control(_ id: String, _ instance: String, held: Bool?, value: HarnessValue? = nil,
                         harness: AgentHarness = .claude) throws -> AgentControl? {
        var member = reading(id, value, instance: instance)
        member.inUserFile = held
        return try #require(row(id, instance, in: snap(harness, [member]))).control
    }

    @Test func aMemberOnlyAProjectFileHasGetsNoControl() throws {
        for held in [false, nil] as [Bool?] {
            #expect(try control("claude.effort", "claude-opus-5-5", held: held, value: .string("high")) == nil)
            #expect(try control("claude.compactAtModel", "claude-opus-5-5", held: held, value: .string("auto")) == nil)
            #expect(try control("codex.mcp", "github", held: held, value: .bool(true), harness: .codex) == nil)
        }
    }

    @Test func aMemberTheUserFileHoldsKeepsItsControlWhateverItSets() throws {
        #expect(try control("claude.effort", "claude-opus-5-5", held: true, value: .string("high")) == .choice)
        #expect(try control("claude.effort", "claude-opus-5-5", held: true) == .choice,
                "a model entry holding only a sibling key")
        #expect(try control("codex.mcp", "github", held: true, value: .bool(false), harness: .codex) == .toggle(on: false))
    }
}

/// A page or a question for a member row needs the member to be one the user's own file holds, on every
/// snapshot: a refresh can move the member to a project file while the page is open.
@Suite struct AgentsSettingsModelMemberRefreshTests {
    private let effort = HarnessRowID("claude.effort", "claude-opus-5-5")
    private let server = HarnessRowID("codex.mcp", "github")

    private func member(_ id: String, _ instance: String, _ value: HarnessValue, held: Bool?) -> HarnessReading {
        var member = reading(id, value, instance: instance)
        member.inUserFile = held
        return member
    }

    @Test(arguments: [true, false, nil] as [Bool?])
    func aChoicePageForAMemberExistsOnlyWhenTheUserFileHoldsIt(held: Bool?) {
        let subject = snap(.claude, [member("claude.effort", "claude-opus-5-5", .string("high"), held: held)])
        #expect((AgentRows.choicePage(effort, .claude, in: subject) != nil) == (held == true))
    }

    @Test func aChoicePageOpenAcrossARefreshThatMovedTheMemberToAProjectFileOffersNothing() throws {
        let (model, fake) = loaded(snap(.claude, [member("claude.effort", "claude-opus-5-5", .string("high"), held: true)]))
        model.perform(.open(effort))
        let page = try #require(model.choicePage(effort))
        let pick = try #require(page.rows.first { $0.option != nil && !$0.ticked }?.option)

        model.perform(.retry)
        fake.answer(1, 0, harnessJSON(snap(.claude, [member("claude.effort", "claude-opus-5-5", .string("high"), held: false)])))
        #expect(model.choicePage(effort) == nil)
        #expect(model.keyRows(for: .list(effort)).isEmpty)
        model.perform(.pick(pick))
        #expect(model.question == nil, "no question for a write the hook would refuse")
    }

    @Test(arguments: [true, false, nil] as [Bool?])
    func aSwitchForAMemberAsksOnlyWhenTheUserFileHoldsIt(held: Bool?) {
        let (model, _) = loaded(snap(.codex, [member("codex.mcp", "github", .bool(true), held: held)]))
        model.perform(.toggle(server))
        #expect((model.question != nil) == (held == true))
    }

    @Test func aSwitchAfterARefreshThatMovedTheMemberToAProjectFileAsksNothing() {
        let (model, fake) = loaded(snap(.codex, [member("codex.mcp", "github", .bool(true), held: true)]))
        model.perform(.retry)
        fake.answer(1, 0, harnessJSON(snap(.codex, [member("codex.mcp", "github", .bool(true), held: false)])))
        model.perform(.toggle(server))
        #expect(model.question == nil)
    }
}

@Suite struct AgentsSettingsModelSwitchTests {
    private let fast = HarnessRowID("claude.fast")

    private func withFast(_ on: Bool?) -> HarnessSnapshot {
        snap(.claude, on.map { [reading("claude.fast", .bool($0))] } ?? [])
    }

    @Test func aSwitchRowIsATargetOnItsTopicAndAsksWithoutLeaving() throws {
        let (model, _) = loaded(withFast(false))
        let row = try #require(model.topicRows.first { $0.id == fast })
        #expect(row.control == .toggle(on: false))
        #expect(row.action == .toggle(fast))
        #expect(!row.opens)
        #expect(model.keyRows(for: .topic(.model)).contains(.toggle(fast)))
        #expect(AgentsAction.toggle(fast).inList)
        #expect(AgentsAction.toggle(fast).isRow)
        #expect(!AgentsAction.toggle(fast).hasChevron)
        #expect(model.perform(.toggle(fast)) == nil, "it asks a question and goes nowhere")
    }

    @Test func aClickAsksUnderTheRowAndLeavesTheSwitchWhereItIs() throws {
        let (model, fake) = loaded(withFast(false))
        model.perform(.toggle(fast))
        let question = try #require(model.question)
        #expect(question.row == fast)
        #expect(question.option == nil)
        #expect(question.text == "Turn on Fast mode for Claude Code?")
        #expect(question.confirm == "Turn On")
        #expect(question.detail.contains("Uses your limits faster."))
        #expect(model.topicRows.first { $0.id == fast }?.control == .toggle(on: false))
        #expect(writes(fake).isEmpty)
    }

    private func layeredFast(project: Bool, user: Bool?) -> HarnessSnapshot {
        let layers = [HarnessLayerValue(layer: .project, value: .bool(project))]
            + (user.map { [HarnessLayerValue(layer: .user, value: .bool($0))] } ?? [])
        return snap(.claude, [reading("claude.fast", .bool(project), origin: .project, layers: layers)])
    }

    @Test(arguments: [(true, Bool?.none, "on"), (true, false, "on"), (false, true, "off")])
    func theSwitchFlipsTheUsersOwnValueWhateverAProjectSets(project: Bool, user: Bool?, turns: String) throws {
        let (model, fake) = loaded(layeredFast(project: project, user: user))
        model.perform(.toggle(fast))
        let question = try #require(model.question)
        #expect(question.text == "Turn \(turns) Fast mode for Claude Code?")
        #expect(question.confirm == (turns == "on" ? "Turn On" : "Turn Off"))
        model.perform(.confirm)
        let request = try #require(sentRequest(fake))
        #expect(request.op == (turns == "on" ? "set" : "unset"))
        #expect(request.value == (turns == "on" ? .bool(true) : nil))
    }

    @Test func aTopicRowWhoseStateAProjectChangedHasNoSwitchTarget() {
        let (differing, _) = loaded(layeredFast(project: true, user: nil))
        #expect(!differing.keyRows(for: .topic(.model)).contains(.toggle(fast)))
        #expect(differing.keyRows(for: .topic(.model)).contains(.open(fast)))
        #expect(differing.keyRows(for: .list(fast)) == [.toggle(fast)], "the setting's page holds the switch")
        let (same, _) = loaded(layeredFast(project: true, user: true))
        #expect(same.keyRows(for: .topic(.model)).contains(.toggle(fast)))
    }

    @Test func aSecondClickOnTheSwitchClosesTheQuestion() {
        let (model, fake) = loaded(withFast(false))
        model.perform(.toggle(fast))
        model.perform(.toggle(fast))
        #expect(model.question == nil)
        #expect(writes(fake).isEmpty)
    }

    @Test func confirmingTurnsItOnWithTheTablesSide() throws {
        let (model, fake) = loaded(withFast(false))
        model.perform(.toggle(fast))
        #expect(model.keyActivation(of: .toggle(fast)) == .confirm)
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent == HarnessWriteRequest(harness: .claude, id: "claude.fast", op: "set", value: .bool(true),
                                            version: "sha256:t"))
    }

    @Test func turningOffADefaultOffSwitchRemovesTheKey() throws {
        let (model, fake) = loaded(withFast(true))
        model.perform(.toggle(fast))
        #expect(model.question?.text == "Turn off Fast mode for Claude Code?")
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent.op == "unset")
        #expect(sent.value == nil)
    }

    @Test func aSwitchThatIsLockedOrNotInTheCatalogAsksNothing() {
        let locked = snap(.claude, [reading("claude.fast", .bool(true), origin: .managed, locked: true)])
        let (pinned, fake) = loaded(locked)
        pinned.perform(.toggle(fast))
        #expect(pinned.question == nil)
        #expect(!pinned.keyRows(for: .topic(.model)).contains(.toggle(fast)))
        let (model, _) = loaded(claudeHome)
        model.perform(.toggle(HarnessRowID("claude.model")))
        model.perform(.toggle(HarnessRowID("claude.nothing")))
        model.perform(.toggle(HarnessRowID("codex.notifications")))
        #expect(model.question == nil, "a choice, an unknown id and the other harness's row")
        #expect(writes(fake).isEmpty)
    }

    @Test func aOneWaySwitchIsShownAndIsNoTarget() throws {
        // `on: .notOffered` means the page can turn it off and never back on.
        let oneWay = HarnessSetting(
            id: "claude.oneway", harness: .claude, group: .model, label: "One way", path: [.key("oneWay")],
            kind: .toggle, tier: .toggle, read: .scalar,
            write: HarnessWrite(options: .onOff(on: .notOffered, off: .write(.bool(false)))))
        let model = AgentsSettingsModel(
            store: HarnessSettingsStore(demo: [.claude: .loaded(snap(.claude, [reading("claude.oneway", .bool(false))]))]),
            home: "/Users/you", catalog: { $0 == "claude.oneway" ? oneWay : HarnessCatalog.setting($0) })
        model.perform(.toggle(HarnessRowID("claude.oneway")))
        #expect(model.question == nil)
    }

    @Test func aMemberSwitchNeedsAMemberAlreadyInTheFile() throws {
        let linear = reading("codex.mcp", .bool(true), instance: "linear")
        let (model, fake) = loaded(snap(.codex, [linear]))
        let id = HarnessRowID("codex.mcp", "linear")
        model.perform(.toggle(id))
        #expect(model.question?.text == "Turn off MCP server · linear for Codex?")
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent.instance == "linear")
        #expect(sent.value == .bool(false))
        model.perform(.toggle(HarnessRowID("codex.mcp", "ghost")))
        #expect(model.question == nil, "no such member in the file")
        model.perform(.toggle(HarnessRowID("codex.mcp")))
        #expect(model.question == nil, "an each row needs its member")
    }
}

@Suite struct AgentsSettingsModelWriteFlowTests {
    private func writing() throws -> (AgentsSettingsModel, FakeHarnessRunner) {
        let (model, fake) = loaded(claudeHome)
        model.perform(.open(openModel))
        model.perform(.pick(optionIndex(.string("opus"), "claude.model", in: claudeHome)))
        model.perform(.confirm)
        return (model, fake)
    }

    @Test func whileAWriteRunsNoChoiceAndNoSwitchIsATargetAndNothingElseIsSent() throws {
        let (model, fake) = try writing()
        #expect(model.saving != nil)
        #expect(model.keyRows(for: .list(openModel)).isEmpty)
        #expect(model.keyRows(for: .topic(.model)).allSatisfy { if case .toggle = $0 { false } else { true } })
        let before = fake.calls.count
        model.perform(.pick(0))
        model.perform(.toggle(HarnessRowID("claude.fast")))
        model.perform(.confirm)
        #expect(fake.calls.count == before, "no second write and no read")
        #expect(model.question == nil)
        let row = model.topicRows.first { $0.id == openModel }
        #expect(row?.saving == true)
        #expect(row?.action == .open(openModel) || row?.action == nil)
    }

    @Test func anOkResultSavesReadsAgainAndShowsWhereItWasSaved() throws {
        let (model, fake) = try writing()
        answerLastWrite(fake, HarnessWriteResult(status: "ok", file: "settings.json", version: "sha256:two"))
        #expect(model.saving == nil)
        #expect(model.writeStatus == AgentsResultStatus(text: "Saved to settings.json. A backup is beside it.", dot: nil))
        let readIndex = fake.calls.count - 1
        #expect(fake.calls[readIndex].args.prefix(3) == ["harness-config", "read", "claude"])
        var fresh = claudeHome
        fresh.version = "sha256:two"
        fresh.readings = [reading("claude.model", .string("opus"))]
        fake.answer(readIndex, 0, harnessJSON(fresh))
        let page = try #require(model.choicePage(openModel))
        #expect(page.rows.filter(\.ticked).map(\.name) == ["Opus"], "the tick comes from the new read, not from the click")
    }

    @Test func theSettingsOwnPageReadsTheResultAsItIsAndEveryOtherPageNamesTheSetting() throws {
        let (model, fake) = try writing()
        #expect(model.writeResult(on: .home) == nil, "no result while the write runs")
        answerLastWrite(fake, HarnessWriteResult(status: "conflict"))
        let status = try #require(model.writeStatus)
        #expect(model.writeResult(on: .list(openModel)) == status)
        let elsewhere: [AgentsRoute] = [.home, .folder, .topic(.model), .list(HarnessRowID("claude.fast")),
                                        .list(HarnessRowID("claude.model", "other"))]
        for route in elsewhere {
            #expect(model.writeResult(on: route)
                    == AgentsResultStatus(text: "Model: \(status.text)", dot: status.dot), "\(route)")
        }
    }

    @Test func aWriteThatEndsUnderTheOtherTabNamesItsAgentToo() throws {
        let (model, fake) = try writing()
        model.perform(.tab(.codex))
        answerLastWrite(fake, HarnessWriteResult(status: "ok", file: "settings.json", version: "sha256:two"))
        let status = try #require(model.writeStatus)
        for route in [AgentsRoute.home, .list(openModel)] {
            #expect(model.writeResult(on: route)?.text == "Claude Code · Model: \(status.text)", "\(route)")
        }
    }

    @Test func aLongSettingNameIsCutInTheResult() throws {
        let name = "a-server-with-a-very-long-name-indeed"
        let id = HarnessRowID("codex.mcp", name)
        var server = reading("codex.mcp", .bool(true), instance: name)
        server.inUserFile = true
        let (model, fake) = loaded(snap(.codex, [server]))
        model.perform(.toggle(id))
        model.perform(.confirm)
        answerLastWrite(fake, HarnessWriteResult(status: "conflict"))
        let label = AgentRows.cut("MCP server · \(name)")
        #expect(label.count == AgentRows.rowLimit)
        #expect(model.writeResult(on: .home)?.text.hasPrefix("\(label): ") == true)
    }

    @Test func theLastResultIsClearedByTheNextStep() throws {
        let (model, fake) = try writing()
        answerLastWrite(fake, HarnessWriteResult(status: "ok", version: "sha256:two"))
        #expect(model.writeStatus != nil)
        model.perform(.tab(.codex))
        #expect(model.writeStatus == nil)
    }

    @Test func aStaleVersionIsReportedAndThePageReadsAgain() throws {
        let (model, fake) = try writing()
        let reads = fake.calls.count
        answerLastWrite(fake, HarnessWriteResult(status: "conflict"))
        #expect(model.writeStatus?.text == "settings.json changed while this page was open. Nothing was written. Check the values and try again.")
        #expect(model.writeStatus?.dot == .amber)
        #expect(fake.calls.count == reads + 1, "one read, forced")
        #expect(fake.calls.last?.args.prefix(3) == ["harness-config", "read", "claude"])
        #expect(model.saving == nil)
    }

    @Test func aRefusedWriteSaysSoAndChangesNothingOnThePage() throws {
        let (model, fake) = try writing()
        answerLastWrite(fake, HarnessWriteResult(status: "refused", reason: .forbidden))
        #expect(model.writeStatus == AgentsResultStatus(text: "Bellhop doesn't write that setting.", dot: .red))
        #expect(model.saving == nil)
        #expect(model.choicePage(openModel)?.rows.filter(\.ticked).map(\.name) == ["Fable"])
    }

    @Test func backDuringAWriteStillAppliesItsResultAndReadsAgain() throws {
        let (model, fake) = try writing()
        #expect(model.back(from: .list(openModel)) == .topic(.model))
        #expect(model.saving != nil, "the write keeps running")
        let reads = fake.calls.count
        answerLastWrite(fake, HarnessWriteResult(status: "ok", file: "settings.json", version: "sha256:two"))
        #expect(model.saving == nil)
        #expect(model.writeStatus?.text.hasPrefix("Saved to settings.json") == true)
        #expect(fake.calls.count == reads + 1)
    }

    @Test func aWriteForTheOtherTabReadsThatHarnessToo() throws {
        let (model, fake) = try writing()
        model.perform(.tab(.codex))
        let reads = fake.calls.count
        answerLastWrite(fake, HarnessWriteResult(status: "ok", version: "sha256:two"))
        let sent = fake.calls[reads...].map(\.args)
        #expect(sent.contains { $0.prefix(3) == ["harness-config", "read", "claude"] }, "the harness that was written")
    }

    @Test func aResultAfterTheModelIsGoneIsHarmless() throws {
        let fake = FakeHarnessRunner()
        var model: AgentsSettingsModel? = liveModel(fake)
        model?.pageDidOpen()
        fake.answer(0, 0, harnessJSON(claudeHome))
        model?.perform(.open(openModel))
        model?.perform(.pick(optionIndex(.string("opus"), "claude.model", in: claudeHome)))
        model?.perform(.confirm)
        model = nil
        answerLastWrite(fake, HarnessWriteResult(status: "ok", version: "sha256:two"))
        #expect(model == nil)
    }
}

@Suite struct AgentsSettingsModelResultCopyTests {
    private func status(_ result: HarnessWriteResult, harness: AgentHarness = .claude, id: String = "claude.model",
                        version: String = "sha256:t", folder: String? = nil,
                        snapshot: HarnessSnapshot? = claudeHome) -> AgentsResultStatus {
        AgentRows.resultStatus(result, request: HarnessWriteRequest(harness: harness, id: id, op: "set",
                                                                    value: .string("opus"), version: version),
                               snapshot: snapshot, folder: folder)
    }

    private static let cases: [(HarnessWriteResult, String, Bool, Bool)] = [
        (HarnessWriteResult(status: "ok", version: "sha256:next"), "Saved to settings.json. A backup is beside it.", false, false),
        (HarnessWriteResult(status: "ok", version: "sha256:t"), "Already set.", false, false),
        (HarnessWriteResult(status: "conflict"), "settings.json changed while this page was open. Nothing was written. Check the values and try again.", true, true),
        (HarnessWriteResult(status: "invalid", reason: .staleOption), "That choice is no longer offered. Nothing was written.", true, true),
        (HarnessWriteResult(status: "readonly"), "Managed settings lock this. Nothing was written.", true, true),
        (HarnessWriteResult(status: "unparsable"), "settings.json isn't valid JSON, so Bellhop won't change it.", true, true),
        (HarnessWriteResult(status: "backupFailed"), "Couldn't back up settings.json, so nothing was written.", true, true),
        (HarnessWriteResult(status: "refused", reason: .forbidden), "Bellhop doesn't write that setting.", true, true),
        (HarnessWriteResult(status: "failed"), "Couldn't save to settings.json.", true, true),
    ]

    @Test(arguments: cases)
    func eachResultHasItsWords(_ result: HarnessWriteResult, _ text: String, _ hasDot: Bool, _ unused: Bool) {
        let shown = status(result)
        #expect(shown.text == text)
        #expect((shown.dot != nil) == hasDot)
    }

    @Test func aFirstWriteOfANewFileHasNoBackupBesideIt() {
        #expect(status(HarnessWriteResult(status: "ok", version: "sha256:next"), version: "").text == "Saved to settings.json.")
    }

    @Test func anOverriddenResultNamesTheLayerTheFolderAndWhatStaysInEffect() {
        let shown = status(HarnessWriteResult(status: "overridden", overriddenBy: .project, effective: .string("sonnet")),
                           folder: "~/work/site")
        #expect(shown.text == "Saved, but Project overrides it in ~/work/site: Sonnet stays in effect.")
        #expect(shown.dot == .amber)
    }

    @Test func overriddenWithNoLayerNoFolderAndNoValueStillReadsWhole() {
        let shown = status(HarnessWriteResult(status: "overridden"))
        #expect(shown.text == "Saved, but Another layer overrides it.")
    }

    @Test func codexRefusalCarriesCodexsOwnWordsCleanedAndCut() {
        let message = "bad\u{0}value \u{1B}[31mred" + String(repeating: "x", count: 400)
        let shown = status(HarnessWriteResult(status: "invalid", message: message), harness: .codex, id: "codex.model",
                           snapshot: nil)
        #expect(shown.dot == .red)
        #expect(shown.text.hasPrefix("badvalue [31mred"))
        #expect(shown.text.count == 160)
        #expect(!shown.text.contains("\u{0}") && !shown.text.contains("\u{1B}"))
        #expect(status(HarnessWriteResult(status: "invalid"), harness: .codex, id: "codex.model").text == "Codex refused that value.")
    }

    /// The hook's phrases already say that Codex refused, so the page shows one sentence and not two.
    @Test(arguments: HarnessContract.codexRefusalPhrases)
    func aCodexRefusalIsOneSentenceNotTwo(message: String) {
        let shown = status(HarnessWriteResult(status: "invalid", message: message), harness: .codex, id: "codex.model")
        #expect(shown.text == message)
        #expect(!shown.text.contains("refused"))
        #expect(shown.dot == .red)
    }

    @Test func aFileNameInTheReplyIsNeverUsed() {
        let shown = status(HarnessWriteResult(status: "ok", file: "/etc/passwd", version: "sha256:next"))
        #expect(!shown.text.contains("passwd"))
        #expect(shown.text.hasPrefix("Saved to settings.json."))
    }

    @Test func codexNamesItsOwnFile() {
        #expect(status(HarnessWriteResult(status: "conflict"), harness: .codex, id: "codex.model").text.hasPrefix("config.toml changed"))
    }
}

@Suite struct AgentsSettingsModelConsequenceTests {
    private func setting(_ id: String) -> HarnessSetting { HarnessCatalog.setting(id)! }

    private static let cases: [(String, HarnessValue?, Bool?, String?)] = [
        ("claude.fast", .bool(true), true, "Uses your limits faster."),
        ("claude.fast", nil, false, nil),
        ("claude.memory", nil, false, "Claude stops saving memories between sessions."),
        ("claude.memory", nil, true, nil),
        ("claude.subagentModel", .string("haiku"), nil, "Every subagent uses it."),
        ("claude.compactAt", .int(100_000), nil, "A low limit compacts often."),
        ("claude.compactAt", .int(350_000), nil, nil),
        ("codex.speed", .string("fast"), nil, "Uses your limits faster."),
        ("codex.speed", nil, nil, nil),
        ("codex.maxThreads", .int(8), nil, "More threads use your limits faster."),
        ("codex.maxThreads", .int(2), nil, nil),
        ("codex.web", .string("live"), nil, "Codex can read live web pages."),
        ("codex.web", .string("cached"), nil, nil),
        ("codex.mcp", .bool(true), true, "Codex starts this server again."),
        ("codex.mcp", .bool(false), false, nil),
        ("claude.model", .string("opus"), nil, nil),
    ]

    @Test(arguments: cases)
    func eachConsequenceLine(_ id: String, _ target: HarnessValue?, _ on: Bool?, _ expected: String?) {
        #expect(AgentRows.consequence(setting(id), to: target, switchOn: on, current: nil) == expected)
    }

    @Test func turningOffACustomTrailerSaysItReplacesTheText() {
        #expect(AgentRows.consequence(setting("claude.commitTrailer"), to: .string(""), switchOn: false,
                                      current: .string("Made by me")) == "Replaces your custom text.")
        #expect(AgentRows.consequence(setting("claude.commitTrailer"), to: .string(""), switchOn: false, current: nil) == nil)
    }

    @Test func everyAppliesCaseHasItsSentence() {
        for harness in AgentHarness.allCases {
            #expect(AgentRows.appliesText(.newSessions, harness: harness) == "Applies to new sessions.")
            #expect(AgentRows.appliesText(.live, harness: harness) == "Open sessions pick this up at once.")
            #expect(AgentRows.appliesText(.reload, harness: harness) == "Open Codex sessions reload it.")
            #expect(AgentRows.appliesText(.restart, harness: harness) == "Applies after Codex restarts.")
        }
        #expect(AgentRows.appliesText(.unknown, harness: .claude)
                == "Claude Code doesn’t specify when this takes effect.")
        #expect(AgentRows.appliesText(.unknown, harness: .codex) == "Codex doesn’t specify when this takes effect.")
    }
}

@Suite struct AgentsSettingsModelLooseningTests {
    /// No shipped row is ranked, so the catalog is replaced by one that is.
    private static let ranks = ["strict": 0, "normal": 1, "lax": 2]
    private let mode = HarnessSetting(
        id: "claude.mode", harness: .claude, group: .model, label: "Ask mode", path: [.key("askMode")],
        kind: .choice, tier: .edit, read: .scalar,
        write: HarnessWrite(options: .fixed([
            HarnessOption(value: .string("strict"), name: "Strict"),
            HarnessOption(value: .string("normal"), name: "Normal"),
            HarnessOption(value: .string("lax"), name: "Lax"),
            HarnessOption(value: .string("odd"), name: "Odd"),
        ]), unsetName: "Default", loosens: .byRank(Self.ranks, unset: 1)))

    private func model(user: String = "normal") -> (AgentsSettingsModel, FakeHarnessRunner) {
        let fake = FakeHarnessRunner()
        let model = AgentsSettingsModel(
            store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner),
            home: "/Users/you", catalog: { $0 == "claude.mode" ? self.mode : HarnessCatalog.setting($0) })
        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snap(.claude, [reading("claude.mode", .string(user))])))
        model.perform(.open(HarnessRowID("claude.mode")))
        return (model, fake)
    }

    private func index(_ value: String) -> Int {
        (try? #require(HarnessCatalog.options(for: mode, instance: nil, in: snap(.claude, [reading("claude.mode", .string("normal"))]))
            .firstIndex { $0.value == .string(value) })) ?? -1
    }

    @Test func aLooseningChoiceSaysTheAgentWillAskLessAndNeedsAPointerClick() throws {
        let (model, fake) = model()
        model.perform(.pick(index("lax")))
        let question = try #require(model.question)
        #expect(question.pointerOnly)
        #expect(question.detail.hasPrefix("Claude Code will ask you less."))
        #expect(model.keyActivation(of: .pick(index("lax"))) == .pick(index("lax")), "a key never confirms it")
        #expect(writes(fake).isEmpty)
        model.perform(.confirm)
        #expect(sentRequest(fake)?.value == .string("lax"), "a click on the button does")
    }

    @Test func aTighteningChoiceMayBeConfirmedWithTheKeyboard() throws {
        let (model, _) = model()
        model.perform(.pick(index("strict")))
        let question = try #require(model.question)
        #expect(!question.pointerOnly)
        #expect(!question.detail.contains("ask you less"))
        #expect(model.keyActivation(of: .pick(index("strict"))) == .confirm)
    }

    @Test func aChoiceBellhopCannotRankIsLooseningAndSaysSo() throws {
        let (model, _) = model()
        model.perform(.pick(index("odd")))
        let question = try #require(model.question)
        #expect(question.pointerOnly)
        #expect(question.detail.hasPrefix("Bellhop can't tell whether Claude Code will ask you less."))
        #expect(model.keyActivation(of: .pick(index("odd"))) == .pick(index("odd")))
    }

    @Test func removingTheKeyIsRankedByTheUnsetRank() throws {
        let (model, _) = model(user: "lax")
        let none = (try? #require(HarnessCatalog.options(for: mode, instance: nil, in: snap(.claude, [reading("claude.mode", .string("lax"))]))
            .firstIndex { $0.value == nil })) ?? -1
        model.perform(.pick(none))
        #expect(model.question?.pointerOnly == false, "lax to the default of normal is a tightening")
    }
}

/// A switch whose setting another key in the user's file turns off, from that file's bytes.
@Suite struct AgentsSettingsModelOffKeyTests {
    private func model(_ user: String, project: String? = nil) -> (AgentsSettingsModel, FakeHarnessRunner) {
        let result = ClaudeSettingsProjection.readings(
            layers: [(.project, project.map { Data($0.utf8) }), (.user, Data(user.utf8))], fileNames: [:])
        let fake = FakeHarnessRunner()
        let model = AgentsSettingsModel(store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner),
                                        home: "/Users/you")
        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snap(.claude, result.readings)))
        return (model, fake)
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"],
          [#"{"attribution":false}"#, #"{"includeCoAuthoredBy":false}"#])
    func noActionOpensTheQuestion(id: String, document: String) {
        let row = HarnessRowID(id)
        let (model, fake) = model(document)
        #expect(!model.keyRows(for: .topic(.git)).contains(.toggle(row)))
        #expect(model.keyRows(for: .topic(.git)).contains(.open(row)))
        #expect(model.keyRows(for: .list(row)).isEmpty)
        model.perform(.toggle(row))
        #expect(model.question == nil)
        model.perform(.confirm)
        #expect(writes(fake).isEmpty)
    }

    @Test(arguments: [("claude.commitTrailer", "commit"), ("claude.prLine", "pr")], [true, false])
    func noActionAsksToTurnOnATextTheOldKeyKeepsOff(setting: (id: String, key: String), inUserFile: Bool) {
        let row = HarnessRowID(setting.id), old = #""includeCoAuthoredBy":false"#
        let text = #""attribution":{"\#(setting.key)":""}"#
        let (model, fake) = inUserFile ? model("{\(text),\(old)}") : model("{\(text)}", project: "{\(old)}")
        #expect(!model.keyRows(for: .topic(.git)).contains(.toggle(row)))
        #expect(model.keyRows(for: .topic(.git)).contains(.open(row)))
        #expect(model.keyRows(for: .list(row)).isEmpty)
        model.perform(.toggle(row))
        #expect(model.question == nil)
        model.perform(.confirm)
        #expect(writes(fake).isEmpty)
    }

    @Test(arguments: [("claude.commitTrailer", "commit"), ("claude.prLine", "pr")])
    func aCustomTextStillAsksToTurnOffWhileTheOldKeyIsFalse(id: String, key: String) {
        let row = HarnessRowID(id)
        let (model, fake) = model("{\"attribution\":{\"\(key)\":\"x\"},\"includeCoAuthoredBy\":false}")
        model.perform(.toggle(row))
        #expect(model.question?.row == row)
        model.perform(.confirm)
        #expect(sentRequest(fake)?.op == "set" && sentRequest(fake)?.value == .string(""))
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"])
    func aTextTheUserSetsStillAsks(id: String) {
        let row = HarnessRowID(id)
        let (model, fake) = model(#"{"attribution":{"commit":"","pr":""}}"#)
        #expect(model.keyRows(for: .topic(.git)).contains(.toggle(row)))
        #expect(model.keyRows(for: .list(row)) == [.toggle(row)])
        model.perform(.toggle(row))
        #expect(model.question?.row == row)
        model.perform(.confirm)
        #expect(sentRequest(fake)?.op == "unset")
    }
}

/// The two shipped rows that loosen, through the real catalog: a key never confirms turning an MCP
/// server on or web search to live, a click does, and the opposite directions keep the key.
@Suite struct AgentsSettingsModelShippedLooseningTests {
    private let server = HarnessRowID("codex.mcp", "github")
    private let web = HarnessRowID("codex.web")

    private func codex(web value: String? = nil, server on: Bool = false) -> HarnessSnapshot {
        var github = reading("codex.mcp", .bool(on), instance: "github")
        github.inUserFile = true
        return snap(.codex, [github] + (value.map { [reading("codex.web", .string($0))] } ?? []))
    }

    /// The model, and the settings model that routes a key to it, on a loaded Codex page.
    private func page(_ snapshot: HarnessSnapshot) -> (AgentsSettingsModel, SettingsModel, FakeHarnessRunner) {
        let fake = FakeHarnessRunner()
        let agents = liveModel(fake)
        let settings = SettingsModel.demo(route: .agents(.home), agents: agents)
        agents.perform(.tab(.codex))
        fake.answer(0, 0, harnessJSON(snapshot))
        return (agents, settings, fake)
    }

    private func webIndex(_ value: String?, in snapshot: HarnessSnapshot) -> Int {
        optionIndex(value.map { .string($0) }, "codex.web", in: snapshot)
    }

    @Test(arguments: [nil, "disabled", "cached", "indexed"] as [String?])
    func webSearchToLiveNeedsAClickAndNoKeyConfirmsIt(from: String?) throws {
        let snapshot = codex(web: from)
        let (model, settings, fake) = page(snapshot)
        model.perform(.open(web))
        let live = webIndex("live", in: snapshot)
        model.perform(.pick(live))
        let question = try #require(model.question)
        #expect(question.pointerOnly)
        #expect(question.detail.hasPrefix("Codex can read live web pages."))
        #expect(model.keyActivation(of: .pick(live)) == .pick(live))
        #expect(settings.activation(of: .agents(.pick(live))) == .agents(.pick(live)), "Return")
        #expect(settings.spaceAction(of: .agents(.pick(live))) == .agents(.pick(live)), "Space")
        #expect(writes(fake).isEmpty)
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent.id == "codex.web" && sent.op == "set" && sent.value == .string("live"), "a click does")
    }

    @Test(arguments: [nil, "disabled", "cached", "indexed"] as [String?])
    func leavingLiveKeepsKeyConfirmation(to: String?) throws {
        let snapshot = codex(web: "live")
        let (model, settings, fake) = page(snapshot)
        model.perform(.open(web))
        let index = webIndex(to, in: snapshot)
        model.perform(.pick(index))
        let question = try #require(model.question)
        #expect(!question.pointerOnly)
        #expect(model.keyActivation(of: .pick(index)) == .confirm)
        #expect(settings.activation(of: .agents(.pick(index))) == .agents(.confirm), "Return")
        #expect(settings.spaceAction(of: .agents(.pick(index))) == .agents(.confirm), "Space")
        #expect(writes(fake).isEmpty)
    }

    @Test(arguments: ["disabled", "cached", "indexed"])
    func pickingDefaultNeedsAClickBecauseAnotherLayerMaySupplyLive(from: String) throws {
        let snapshot = codex(web: from)
        let (model, settings, fake) = page(snapshot)
        model.perform(.open(web))
        let none = webIndex(nil, in: snapshot)
        model.perform(.pick(none))
        #expect(model.question?.pointerOnly == true)
        #expect(settings.activation(of: .agents(.pick(none))) == .agents(.pick(none)), "Return")
        #expect(settings.spaceAction(of: .agents(.pick(none))) == .agents(.pick(none)), "Space")
        #expect(writes(fake).isEmpty)
        model.perform(.confirm)
        #expect(sentRequest(fake)?.op == "unset", "a click does")
    }

    @Test func movingBetweenTheOtherWebSearchValuesKeepsKeyConfirmation() throws {
        let snapshot = codex(web: "cached")
        let (model, _, _) = page(snapshot)
        model.perform(.open(web))
        let indexed = webIndex("indexed", in: snapshot)
        model.perform(.pick(indexed))
        #expect(model.question?.pointerOnly == false)
        #expect(model.keyActivation(of: .pick(indexed)) == .confirm)
    }

    @Test func turningAServerOnNeedsAClickAndNoKeyConfirmsIt() throws {
        let (model, settings, fake) = page(codex(server: false))
        model.perform(.toggle(server))
        let question = try #require(model.question)
        #expect(question.text == "Turn on MCP server · github for Codex?")
        #expect(question.pointerOnly)
        #expect(question.detail.hasPrefix("Codex starts this server again."))
        // A key on the asking switch must change nothing: its own action would close the question.
        #expect(model.keyActivation(of: .toggle(server)) == .tab(.codex))
        #expect(settings.activation(of: .agents(.toggle(server))) == .agents(.tab(.codex)), "Return")
        #expect(settings.spaceAction(of: .agents(.toggle(server))) == .agents(.tab(.codex)), "Space")
        for key in [settings.activation(of: .agents(.toggle(server))), settings.spaceAction(of: .agents(.toggle(server)))] {
            settings.perform(key)
            #expect(model.question?.pointerOnly == true, "the question stays open after the key")
        }
        #expect(writes(fake).isEmpty)
        model.perform(.confirm)
        let sent = try #require(sentRequest(fake))
        #expect(sent.instance == "github" && sent.value == .bool(true), "a click does")
    }

    @Test func turningAServerOffKeepsKeyConfirmation() throws {
        let (model, settings, _) = page(codex(server: true))
        model.perform(.toggle(server))
        let question = try #require(model.question)
        #expect(question.text == "Turn off MCP server · github for Codex?")
        #expect(!question.pointerOnly)
        #expect(model.keyActivation(of: .toggle(server)) == .confirm)
        #expect(settings.activation(of: .agents(.toggle(server))) == .agents(.confirm), "Return")
        #expect(settings.spaceAction(of: .agents(.toggle(server))) == .agents(.confirm), "Space")
    }

    @Test func theLooseningDemoAsksAQuestionNoKeyConfirms() throws {
        let model = AgentsSettingsModel.demo(.choiceLoosen)
        let question = try #require(model.question)
        #expect(question.text == "Set Web search to Live for Codex?")
        #expect(question.pointerOnly)
        #expect(question.detail.hasPrefix("Codex can read live web pages."))
    }

    @Test func aRowThatNeverLoosensTakesTheKeyOnTheSameCodexPage() throws {
        let (model, _, _) = page(codex())
        model.perform(.toggle(HarnessRowID("codex.notifications")))
        let question = try #require(model.question)
        #expect(!question.pointerOnly)
        #expect(model.keyActivation(of: .toggle(HarnessRowID("codex.notifications"))) == .confirm)
    }
}

@Suite struct AgentsSettingsModelUnlistedModelTests {
    @Test func aModelCodexDidNotListGetsAFooterAndNoInventedChoices() throws {
        let readings = [reading("codex.model", .string("gpt-9-unlisted")), reading("codex.effort", .string("high"))]
        let listed = HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "high"], defaultEffort: "low",
                                  isDefault: true)
        let (model, _) = loaded(snap(.codex, readings, models: [listed]))
        let id = HarnessRowID("codex.effort")
        model.perform(.open(id))
        let page = try #require(model.choicePage(id))
        #expect(page.footer.hasSuffix("Codex didn't list this model's choices."))
        #expect(page.rows.map(\.name) == ["Default", "High"], "the unset entry and the value in the file, nothing else")
    }

    @Test func aListedModelHasNoSuchFooterAndMarksItsDefaultEffort() throws {
        let readings = [reading("codex.model", .string("gpt-6.2-sol"))]
        let listed = HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "high"], defaultEffort: "low",
                                  isDefault: true)
        let (model, _) = loaded(snap(.codex, readings, models: [listed]))
        let id = HarnessRowID("codex.effort")
        model.perform(.open(id))
        let page = try #require(model.choicePage(id))
        #expect(!page.footer.contains("didn't list"))
        #expect(page.rows.first { $0.name == "Low" }?.note == "Default for this model")
        #expect(page.rows.first { $0.name == "High" }?.note == nil)
    }
}

// MARK: - Tabs from the registry

@Suite struct AgentsSettingsModelTabTests {
    /// An agent declared after these pages were written, with `harnessSettings` set as the test says.
    private static func future(_ harnessSettings: AgentDescriptor.Support?) -> AgentDescriptor {
        var support = AgentDescriptor.claude.support
        support[.harnessSettings] = harnessSettings
        return AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                               processModel: .ownProcess, approvalTiming: nil, support: support)
    }

    @Test func theLiveRosterHasTwoLiveTabsAndADimmedAntigravity() {
        let tabs = AgentsSettingsModel().tabs
        #expect(tabs.map(\.id) == [.claude, .codex, .agy])
        #expect(tabs.map(\.title) == ["Claude Code", "Codex", "Antigravity CLI"])
        #expect(tabs.map(\.harness) == [.claude, .codex, nil])
        #expect(tabs.map(\.listing.isAvailable) == [true, true, false])
        #expect(tabs[2].listing.unavailable == "Not offered for Antigravity yet")
    }

    @Test func theLiveTabsStillSelectAndReadAsBefore() {
        let model = AgentsSettingsModel()
        #expect(model.tab == .claude)
        model.perform(.tab(.codex))
        #expect(model.tab == .codex)
        #expect(model.readingText == "Reading Codex's settings…")
        model.perform(.tab(.claude))
        #expect(model.tab == .claude)
        #expect(model.readingText == "Reading Claude Code's settings…")
    }

    @Test func aNoteNamesEachAgentTheCatalogCannotServe() {
        #expect(AgentsSettingsModel().unavailableNotes == ["Antigravity CLI: Not offered for Antigravity yet"])
    }

    @Test func aRosterOfClaudeAndCodexHasNoNotes() {
        let model = AgentsSettingsModel(roster: [.claude, .codex])
        #expect(model.unavailableNotes.isEmpty)
        #expect(model.tabs.allSatisfy { $0.listing.isAvailable })
    }

    @Test func theTabsAndKeyRowsOfTheLiveTabsDoNotChange() {
        let model = AgentsSettingsModel()
        #expect(model.keyRows(for: .home) == [.focusSearch, .configuredOnly, .openFolder])
        #expect(AgentsSettingsModel(roster: [.claude, .codex]).keyRows(for: .home) == model.keyRows(for: .home))
    }

    @Test func anAgentThatDeclaresSettingsButHasNoReaderIsListedAsNotBuilt() {
        let model = AgentsSettingsModel(roster: [.claude, .codex, Self.future(.native)])
        let last = model.tabs[2]
        #expect(last.title == "Future Agent")
        #expect(last.harness == nil)
        #expect(last.listing.unavailable == AgentMenu.notBuilt)
        #expect(model.unavailableNotes == ["Future Agent: \(AgentMenu.notBuilt)"])
        #expect(model.keyRows(for: .home) == [.focusSearch, .configuredOnly, .openFolder])
    }

    @Test func anAgentThatDoesNotOfferSettingsShowsItsReason() {
        let declined = AgentsSettingsModel(roster: [.claude, .codex, Self.future(.unsupported("not yet"))])
        #expect(declined.tabs[2].harness == nil)
        #expect(declined.tabs[2].listing.unavailable == "Not yet")
        #expect(declined.unavailableNotes == ["Future Agent: Not yet"])

        let silent = AgentsSettingsModel(roster: [.claude, .codex, Self.future(nil)])
        #expect(silent.tabs[2].harness == nil)
        #expect(silent.unavailableNotes == ["Future Agent: \(AgentMenu.notOffered)"])
    }

    @Test func aTabOfAnAgentWithoutAReaderCarriesNoAction() {
        let model = AgentsSettingsModel(roster: [.claude, .codex, Self.future(.native), .agy])
        let actions = model.tabs.compactMap { $0.harness.map(AgentsAction.tab) }
        #expect(actions == [.tab(.claude), .tab(.codex)])
    }

    @Test func theRosterDoesNotChangeWhichHarnessesAreRead() {
        let fake = FakeHarnessRunner()
        let model = AgentsSettingsModel(roster: [.claude, .codex, Self.future(.native), .agy],
                                        store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner))
        model.settingsDidOpen()
        #expect(fake.calls.map(\.args) == [["harness-config", "read", "claude"], ["harness-config", "read", "codex"]])
    }
}

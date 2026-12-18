import Foundation
import Testing
@testable import Bellhop

private func tempDir() -> URL {
    let dir = TestEnv.temporaryDirectory
        .appendingPathComponent("bellhop-modelcatalog-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func settingsFile(_ dir: URL, _ name: String, _ json: String?) -> URL {
    let url = dir.appendingPathComponent(name)
    if let json { try? Data(json.utf8).write(to: url) }
    return url
}

private func ids(_ options: ClaudeModelCatalog.Options) -> [String?] { options.models.map(\.id) }

private func settings(model: String? = nil, available: [String]? = nil, denied: [String] = []) -> ClaudeModelSettings {
    ClaudeModelSettings(model: model, available: available, denied: denied)
}

@Suite struct TaskModelCatalogSettingsTests {
    @Test func readsAliasAndFullIDModel() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ClaudeModelSettings.read([settingsFile(dir, "a.json", #"{"model":"fable"}"#)]).model == "fable")
        #expect(ClaudeModelSettings.read([settingsFile(dir, "b.json", #"{"model":"claude-opus-5-5"}"#)]).model == "claude-opus-5-5")
    }

    @Test func missingInvalidAndOversizedFilesCountAsAbsent() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = #"{"model":"opus","pad":""# + String(repeating: "x", count: ClaudeModelSettings.fileLimit) + #""}"#
        let files = [
            settingsFile(dir, "missing.json", nil),
            settingsFile(dir, "junk.json", "not json {"),
            settingsFile(dir, "array.json", #"["model"]"#),
            settingsFile(dir, "empty.json", ""),
            settingsFile(dir, "big.json", big),
        ]
        for file in files { #expect(ClaudeModelSettings.read([file]) == ClaudeModelSettings(), "\(file.lastPathComponent)") }
        #expect(ClaudeModelSettings.read([]) == ClaudeModelSettings())
    }

    @Test func keysOfTheWrongTypeAreAbsentButTheRestStillCount() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrong = settingsFile(dir, "w.json", #"{"model":5,"availableModels":"opus","deniedModels":[1,2]}"#)
        #expect(ClaudeModelSettings.read([wrong]) == ClaudeModelSettings())
        let mixed = settingsFile(dir, "m.json", #"{"model":["x"],"deniedModels":["haiku"]}"#)
        #expect(ClaudeModelSettings.read([mixed]) == settings(denied: ["haiku"]))
    }

    @Test func blankModelAndBlankEntriesAreAbsent() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = settingsFile(dir, "b.json", #"{"model":"  ","deniedModels":["", " opus "]}"#)
        #expect(ClaudeModelSettings.read([file]) == settings(denied: ["opus"]))
    }

    @Test func nothingElseInTheFileIsHeld() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = "sk-test-not-a-real-secret"
        let file = settingsFile(dir, "e.json", #"{"model":"opus","env":{"ANTHROPIC_API_KEY":"\#(secret)"},"apiKeyHelper":"\#(secret)"}"#)
        let read = ClaudeModelSettings.read([file])
        #expect(read.model == "opus")
        #expect(!String(describing: read).contains(secret))
        #expect(!String(reflecting: read).contains(secret))
    }

    @Test func projectLocalBeatsProjectBeatsUserAndDeniedIsTheUnion() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = settingsFile(dir, "local.json", #"{"model":"haiku","deniedModels":["opus"]}"#)
        let project = settingsFile(dir, "project.json", #"{"model":"sonnet","availableModels":["sonnet","haiku"],"deniedModels":["fable","opus"]}"#)
        let user = settingsFile(dir, "user.json", #"{"model":"fable","availableModels":["fable"],"deniedModels":["claude-sonnet-4-6"]}"#)
        let read = ClaudeModelSettings.read([local, project, user])
        #expect(read.model == "haiku")
        #expect(read.available == ["sonnet", "haiku"])
        #expect(read.denied == ["opus", "fable", "claude-sonnet-4-6"])
    }

    @Test func aHigherFileThatLacksAKeyFallsThroughToTheNext() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = settingsFile(dir, "local.json", "{}")
        let project = settingsFile(dir, "project.json", "garbage")
        let user = settingsFile(dir, "user.json", #"{"model":"opus"}"#)
        #expect(ClaudeModelSettings.read([local, project, user]).model == "opus")
    }

    @Test func theHighestValidEnvironmentModelOverridesTheModelKeyAcrossFiles() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = settingsFile(dir, "local.json", #"{"model":"fable","env":{"ANTHROPIC_MODEL":true}}"#)
        let project = settingsFile(dir, "project.json", #"{"env":{"ANTHROPIC_MODEL":" opus ","CLAUDE_CODE_EFFORT_LEVEL":[]}}"#)
        let user = settingsFile(dir, "user.json", #"{"env":{"ANTHROPIC_MODEL":"haiku","CLAUDE_CODE_EFFORT_LEVEL":"high"}}"#)
        let read = ClaudeModelSettings.read([local, project, user])
        #expect(read.model == "opus")
        #expect(ClaudeModelCatalog.inheritedEffort(for: nil, settings: read) == "high")
        #expect(ClaudeModelSettings.read([local]).model == "fable")
    }

    @Test func effortFollowsTheSelectedModelAndTheHighestScopeThatSetsIt() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = settingsFile(dir, "local.json", #"{"model":"claude-opus-5-5-20260812[1m]","effortLevel":"medium","modelSettings":{"claude-opus-5-5":{"effortLevel":"xhigh"}}}"#)
        let project = settingsFile(dir, "project.json", #"{"modelSettings":{"sonnet":{"effortLevel":"low"}},"maxEffortLevel":"high"}"#)
        let user = settingsFile(dir, "user.json", #"{"modelSettings":{"claude-opus-5-5":{"effortLevel":"low"},"sonnet":{"effortLevel":"high"}}}"#)
        let read = ClaudeModelSettings.read([local, project, user])
        #expect(ClaudeModelCatalog.inheritedEffort(for: nil, settings: read) == "high")
        #expect(ClaudeModelCatalog.inheritedEffort(for: "sonnet", settings: read) == "medium")
        #expect(ClaudeModelCatalog.inheritedEffort(for: "sonnet", settings: ClaudeModelSettings.read([project, user])) == "low")
    }

    @Test func malformedEffortMembersDoNotHideOtherSettingsOrLeakUnknownValues() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = settingsFile(dir, "project.json", #"{"effortLevel":"invalid","modelSettings":{"opus":null,"sonnet":{"effortLevel":true},"haiku":{"effortLevel":"high"}},"env":{"OTHER_VALUE":"unrelated"}}"#)
        let user = settingsFile(dir, "user.json", #"{"effortLevel":"low"}"#)
        let read = ClaudeModelSettings.read([project, user])
        #expect(ClaudeModelCatalog.inheritedEffort(for: "opus", settings: read) == "low")
        #expect(ClaudeModelCatalog.inheritedEffort(for: "sonnet", settings: read) == "low")
        #expect(ClaudeModelCatalog.inheritedEffort(for: "haiku", settings: read) == "high")
        #expect(!String(reflecting: read).contains("unrelated"))
    }

    @Test func anUnsetEnvironmentOverrideAndUnsupportedEffortRemainUnknown() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = settingsFile(dir, "project.json", #"{"model":"claude-opus-4-6","effortLevel":"xhigh"}"#)
        #expect(ClaudeModelCatalog.inheritedEffort(for: nil, settings: ClaudeModelSettings.read([project])) == nil)
        let user = settingsFile(dir, "user.json", #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"low"}}"#)
        #expect(ClaudeModelCatalog.inheritedEffort(for: nil, settings: ClaudeModelSettings.read([project, user])) == "low")
        let local = settingsFile(dir, "local.json", #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"unset"}}"#)
        #expect(ClaudeModelCatalog.inheritedEffort(for: nil, settings: ClaudeModelSettings.read([local, project, user])) == nil)
    }

    @Test func settingsFilesOrderAndTheBellhopHomeRule() {
        let home = URL(fileURLWithPath: "/real/home", isDirectory: true)
        let userUnderHome = home.appendingPathComponent(".claude/settings.json")
        let temp = URL(fileURLWithPath: "/tmp/bh", isDirectory: true).appendingPathComponent(".claude/settings.json")

        #expect(ClaudeModelSettings_files(nil, [:], home) == [userUnderHome])
        #expect(ClaudeModelSettings_files("", [:], home) == [userUnderHome])
        #expect(ClaudeModelSettings_files(nil, ["BELLHOP_HOME": "/tmp/bh"], home) == [temp])
        #expect(ClaudeModelSettings_files(nil, ["BELLHOP_HOME": ""], home) == [userUnderHome])
        #expect(ClaudeModelSettings_files(nil, ["HOME": "/elsewhere", "CODEX_HOME": "/x"], home) == [userUnderHome])

        let files = ClaudeModelSettings_files("/work/site", ["BELLHOP_HOME": "/tmp/bh"], home)
        #expect(files.map(\.path) == ["/work/site/.claude/settings.local.json", "/work/site/.claude/settings.json", temp.path])
    }

    private func ClaudeModelSettings_files(_ folder: String?, _ env: [String: String], _ home: URL) -> [URL] {
        ClaudeModelCatalog.settingsFiles(folder: folder, environment: env, home: home)
    }
}

@Suite struct TaskModelCatalogOptionsTests {
    @Test func noPolicyOffersDefaultFourAliasesAndCustom() {
        let options = ClaudeModelCatalog.options(settings(), custom: nil)
        #expect(ids(options) == [nil, "opus", "sonnet", "haiku", "fable"])
        #expect(options.offersCustom)
        #expect(options.models.map(\.name) == ["Agent default", "Opus", "Sonnet", "Haiku", "Fable"])
    }

    @Test func defaultNameFollowsTheSettingsModel() {
        #expect(ClaudeModelCatalog.options(settings(model: "fable"), custom: nil).models[0].name == "Default · Fable")
        #expect(ClaudeModelCatalog.options(settings(model: "claude-opus-5-5"), custom: nil).models[0].name == "Default · Opus 5.5")
        #expect(ClaudeModelCatalog.options(settings(model: nil), custom: nil).models[0].name == "Agent default")
        #expect(ClaudeModelCatalog.options(settings(model: "fable"), custom: nil).models[0].id == nil)
    }

    @Test func deniedAliasIsAbsentNotGreyed() {
        let options = ClaudeModelCatalog.options(settings(denied: ["opus", "fable"]), custom: nil)
        #expect(ids(options) == [nil, "sonnet", "haiku"])
        #expect(options.offersCustom)
    }

    @Test func deniedFullIDHidesItsFamilyAlias() {
        #expect(ids(ClaudeModelCatalog.options(settings(denied: ["claude-opus-4-1-20250805"]), custom: nil))
                == [nil, "sonnet", "haiku", "fable"])
        #expect(ids(ClaudeModelCatalog.options(settings(denied: ["claude-sonnet-4-6[1m]"]), custom: nil))
                == [nil, "opus", "haiku", "fable"])
    }

    @Test func matchingIgnoresCaseAndWhitespace() {
        #expect(ids(ClaudeModelCatalog.options(settings(denied: ["OPUS"]), custom: nil)) == [nil, "sonnet", "haiku", "fable"])
    }

    @Test func allowListShowsOnlyItsEntriesAndNoCustom() {
        let options = ClaudeModelCatalog.options(settings(available: ["haiku", "sonnet"]), custom: nil)
        #expect(ids(options) == [nil, "sonnet", "haiku"])
        #expect(!options.offersCustom)
    }

    @Test func allowListFullIDsAreTheirOwnRowsNamedForDisplay() {
        let options = ClaudeModelCatalog.options(settings(available: ["claude-opus-5-5", "sonnet"]), custom: nil)
        #expect(ids(options) == [nil, "sonnet", "claude-opus-5-5"])
        #expect(options.models.last?.name == "Opus 5.5")
    }

    @Test func emptyAllowListLeavesOnlyDefault() {
        let options = ClaudeModelCatalog.options(settings(available: []), custom: nil)
        #expect(ids(options) == [nil])
        #expect(!options.offersCustom)
    }

    @Test func denyWinsOverAllow() {
        let options = ClaudeModelCatalog.options(
            settings(available: ["opus", "sonnet", "claude-opus-4-1"], denied: ["opus"]), custom: nil)
        #expect(ids(options) == [nil, "sonnet"])
    }

    @Test func allowListEntriesThatCannotBeFlagValuesAreNeverListed() {
        let options = ClaudeModelCatalog.options(
            settings(available: ["--permission-mode", "opus", "bad id", "claude-opus-5-5", "\"quoted\""]), custom: nil)
        #expect(ids(options) == [nil, "opus", "claude-opus-5-5"])
    }

    @Test func keptCustomIDSitsAfterTheAliasesOnceAndOnlyWhenAllowed() {
        #expect(ids(ClaudeModelCatalog.options(settings(), custom: "claude-opus-5-5")) == [nil, "opus", "sonnet", "haiku", "fable", "claude-opus-5-5"])
        #expect(ids(ClaudeModelCatalog.options(settings(), custom: "opus")) == [nil, "opus", "sonnet", "haiku", "fable"])
        #expect(ids(ClaudeModelCatalog.options(settings(denied: ["opus"]), custom: "claude-opus-5-5")) == [nil, "sonnet", "haiku", "fable"])
        #expect(ids(ClaudeModelCatalog.options(settings(available: ["sonnet"]), custom: "my-model")) == [nil, "sonnet"])
        #expect(ids(ClaudeModelCatalog.options(settings(), custom: "--permission-mode")) == [nil, "opus", "sonnet", "haiku", "fable"])
    }

    @Test func customIDPolicy() {
        #expect(ClaudeModelCatalog.allowsCustom("claude-opus-5-5", settings: settings()))
        #expect(!ClaudeModelCatalog.allowsCustom("claude-opus-5-5", settings: settings(denied: ["opus"])))
        #expect(!ClaudeModelCatalog.allowsCustom("claude-opus-5-5", settings: settings(denied: ["claude-opus-5-5"])))
        #expect(!ClaudeModelCatalog.allowsCustom("Claude-Opus-5-5[1m]", settings: settings(denied: ["claude-opus-5-5"])))
        #expect(ClaudeModelCatalog.allowsCustom("claude-opus-5-5", settings: settings(denied: ["claude-opus-4-1"])))
        #expect(ClaudeModelCatalog.allowsCustom("my-gateway-model", settings: settings(denied: ["opus"])))
        #expect(!ClaudeModelCatalog.allowsCustom("my-model", settings: settings(available: ["sonnet"])))
        #expect(ClaudeModelCatalog.allowsCustom("sonnet", settings: settings(available: ["sonnet"])))
        #expect(!ClaudeModelCatalog.allowsCustom("sonnet", settings: settings(available: ["sonnet"], denied: ["sonnet"])))
    }

    @Test func effortTable() {
        let full = ["low", "medium", "high", "xhigh", "max"]
        let noXhigh = ["low", "medium", "high", "max"]
        let none = settings()
        for alias in ["opus", "sonnet", "haiku", "fable"] { #expect(ClaudeModelCatalog.efforts(for: alias, settings: none) == full) }
        #expect(ClaudeModelCatalog.efforts(for: "claude-opus-5-5", settings: none) == full)
        #expect(ClaudeModelCatalog.efforts(for: "my-gateway-model", settings: none) == full)
        #expect(ClaudeModelCatalog.efforts(for: "claude-opus-4-6", settings: none) == noXhigh)
        #expect(ClaudeModelCatalog.efforts(for: "claude-sonnet-4-6-20260101", settings: none) == noXhigh)
        #expect(ClaudeModelCatalog.efforts(for: "Claude-Sonnet-4-6[1m]", settings: none) == noXhigh)
        #expect(ClaudeModelCatalog.efforts(for: "claude-haiku-4-6", settings: none) == full)
        #expect(ClaudeModelCatalog.efforts(for: "claude-opus-4-5", settings: none) == full)
    }

    @Test func defaultEffortsFollowTheSettingsModel() {
        #expect(ClaudeModelCatalog.efforts(for: nil, settings: settings()) == ["low", "medium", "high", "xhigh", "max"])
        #expect(ClaudeModelCatalog.efforts(for: nil, settings: settings(model: "claude-opus-4-6")) == ["low", "medium", "high", "max"])
        #expect(ClaudeModelCatalog.efforts(for: nil, settings: settings(model: "opus")).contains("xhigh"))
        let options = ClaudeModelCatalog.options(settings(model: "claude-sonnet-4-6"), custom: nil)
        #expect(options.models[0].efforts == ["low", "medium", "high", "max"])
        #expect(options.models[1].efforts.contains("xhigh"))
    }
}

/// Stands in for the hook binary and lets the test answer later, in any order.
private final class FakeModelsRunner {
    var calls: [[String]] = []
    var pending: [(Int32, String) -> Void] = []
    var runner: CodexModelCatalog.Runner {
        { exe, args, completion in
            #expect(exe == "/fake/bellhop-hook")
            self.calls.append(args)
            self.pending.append(completion)
        }
    }
    func answer(_ index: Int, _ code: Int32, _ output: String = "") { pending[index](code, output) }
}

private final class ManualClock {
    var date = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
}

private let bundledJSON = #"""
{"v":1,"source":"bundled","models":[
 {"id":"gpt-6.2-sol","name":"GPT-6.2-Sol","efforts":["low","medium","high"]},
 {"id":"gpt-6-luna","name":"GPT-6-Luna","efforts":["low","ultra"]}]}
"""#

private let accountJSON = #"""
{"v":1,"source":"account","models":[
 {"id":"gpt-6.2-sol","name":"GPT-6.2-Sol","efforts":["low","medium","high"]},
 {"id":"gpt-6-luna","name":"GPT-6-Luna","efforts":["low","ultra"],"isDefault":true}]}
"""#

@Suite struct TaskModelCatalogCodexTests {
    private func make(_ fake: FakeModelsRunner, _ clock: ManualClock = ManualClock()) -> CodexModelCatalog {
        CodexModelCatalog(binary: "/fake/bellhop-hook", runner: fake.runner, now: { clock.date })
    }

    @Test func decodesTheBundledContractWithNoDefault() throws {
        let models = try #require(CodexModelCatalog.decode(bundledJSON))
        #expect(models == [CodexModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "high"]),
                           CodexModel(id: "gpt-6-luna", name: "GPT-6-Luna", efforts: ["low", "ultra"])])
        #expect(try #require(CodexModelCatalog.decodeAnswer(bundledJSON)).source == .bundled)
    }

    @Test func decodesTheAccountContractWithItsDefault() throws {
        let answer = try #require(CodexModelCatalog.decodeAnswer(accountJSON))
        #expect(answer.source == .account)
        #expect(answer.models.map(\.isDefault) == [false, true])
    }

    @Test func aBundledAnswerNeverNamesADefaultEvenIfFlagged() throws {
        let json = #"{"v":1,"source":"bundled","models":[{"id":"a","name":"A","efforts":[],"isDefault":true}]}"#
        #expect(try #require(CodexModelCatalog.decodeAnswer(json)).models.map(\.isDefault) == [false])
        let noSource = #"{"v":1,"models":[{"id":"a","name":"A","efforts":[],"isDefault":true}]}"#
        let answer = try #require(CodexModelCatalog.decodeAnswer(noSource))
        #expect(answer.source == .bundled)
        #expect(answer.models.map(\.isDefault) == [false])
    }

    @Test func onlyTheFirstFlaggedAccountModelIsTheDefault() throws {
        let json = #"{"v":1,"source":"account","models":[{"id":"a","name":"A","efforts":[],"isDefault":true},{"id":"b","name":"B","efforts":[],"isDefault":true}]}"#
        #expect(try #require(CodexModelCatalog.decodeAnswer(json)).models.map(\.isDefault) == [true, false])
    }

    @Test(arguments: [
        "", "junk", "[]", "{}", #"{"v":2,"source":"bundled","models":[]}"#, #"{"v":1,"source":"bundled"}"#,
        #"{"v":1,"models":[{"name":"No id","efforts":[]}]}"#, #"{"v":1,"models":[{"id":"a"}]}"#,
        #"{"v":1,"models":[{"id":"a","name":"A","efforts":"low"}]}"#, #"{"v":"1","models":[]}"#,
    ])
    func malformedOutputIsRefused(_ output: String) {
        #expect(CodexModelCatalog.decode(output) == nil)
    }

    @Test func anEmptyListIsValidAndAMissingEffortsKeyMeansNone() {
        #expect(CodexModelCatalog.decode(#"{"v":1,"source":"bundled","models":[]}"#) == [])
        #expect(CodexModelCatalog.decode(#"{"v":1,"models":[{"id":"a","name":"A"}]}"#)?.first?.efforts == [])
    }

    @Test func unknownEffortValuesPassThroughForTheFormToJudge() {
        let json = #"{"v":1,"source":"bundled","models":[{"id":"a","name":"A","efforts":["ultra","Bad\"Quote"]}]}"#
        #expect(CodexModelCatalog.decode(json)?.first?.efforts == ["ultra", "Bad\"Quote"])
    }

    @Test func refreshRunsCodexModelsAndLoadsTheAccountList() {
        let fake = FakeModelsRunner()
        let catalog = make(fake)
        var changes = 0
        catalog.onChange = { changes += 1 }
        #expect(catalog.state == .idle)
        catalog.refresh()
        #expect(catalog.state == .loading)
        #expect(fake.calls == [["codex-models"]])
        fake.answer(0, 0, accountJSON)
        #expect(catalog.state == .loaded)
        #expect(catalog.source == .account)
        #expect(catalog.models.count == 2)
        #expect(changes == 2)
        #expect(catalog.defaultModel == CodexModel(id: "gpt-6-luna", name: "GPT-6-Luna",
                                                efforts: ["low", "ultra"], isDefault: true))
        #expect(catalog.statusNote == nil)
    }

    @Test func theBundledFallbackHasNoDefaultAndSaysSo() {
        let fake = FakeModelsRunner()
        let catalog = make(fake)
        catalog.refresh()
        #expect(catalog.statusNote == nil, "no note while loading")
        fake.answer(0, 0, bundledJSON)
        #expect(catalog.state == .loaded)
        #expect(catalog.source == .bundled)
        #expect(catalog.defaultModel == nil)
        #expect(catalog.statusNote == "Built-in list. Your account's models didn't load.")
    }

    @Test(arguments: [(Int32(4), ""), (Int32(1), "x"), (Int32(0), "junk"), (Int32(0), #"{"v":9,"models":[]}"#),
                      (Int32(4), accountJSON)])
    func aFailureSetsFailed(_ code: Int32, _ output: String) {
        let fake = FakeModelsRunner()
        let catalog = make(fake)
        catalog.refresh()
        fake.answer(0, code, output)
        #expect(catalog.state == .failed)
        #expect(catalog.models.isEmpty)
        #expect(catalog.source == nil)
        #expect(catalog.statusNote == nil)
    }

    @Test func aLoadedListIsReusedForTenMinutesThenRefreshed() {
        let fake = FakeModelsRunner()
        let clock = ManualClock()
        let catalog = make(fake, clock)
        catalog.refresh()
        fake.answer(0, 0, bundledJSON)
        clock.advance(10 * 60 - 1)
        catalog.refresh()
        #expect(fake.calls.count == 1)
        #expect(catalog.state == .loaded)
        clock.advance(1)
        catalog.refresh()
        #expect(fake.calls.count == 2)
        #expect(catalog.state == .loading)
        #expect(catalog.models.count == 2, "the last good list stays during a refresh")
    }

    @Test func aFailureKeepsTheLastListAndRetriesAfterAMinute() {
        let fake = FakeModelsRunner()
        let clock = ManualClock()
        let catalog = make(fake, clock)
        catalog.refresh()
        fake.answer(0, 0, accountJSON)
        clock.advance(11 * 60)
        catalog.refresh()
        fake.answer(1, 4)
        #expect(catalog.state == .failed)
        #expect(catalog.models.count == 2)
        #expect(catalog.source == .account)
        clock.advance(59)
        catalog.refresh()
        #expect(fake.calls.count == 2)
        clock.advance(1)
        catalog.refresh()
        #expect(fake.calls.count == 3)
    }

    @Test func tryAgainForcesARunEvenWhenFresh() {
        let fake = FakeModelsRunner()
        let catalog = make(fake)
        catalog.refresh()
        fake.answer(0, 4)
        catalog.refresh()
        #expect(fake.calls.count == 1)
        catalog.refresh(force: true)
        #expect(fake.calls.count == 2)
    }

    @Test func aRefreshWhileLoadingDoesNotStartASecondRun() {
        let fake = FakeModelsRunner()
        let catalog = make(fake)
        catalog.refresh()
        catalog.refresh()
        #expect(fake.calls.count == 1)
    }

    @Test func aStaleReplyIsIgnored() {
        let fake = FakeModelsRunner()
        let catalog = make(fake)
        catalog.refresh()
        catalog.refresh(force: true)
        fake.answer(1, 0, accountJSON)
        fake.answer(0, 0, bundledJSON)
        #expect(catalog.source == .account)
        #expect(catalog.state == .loaded)
        fake.answer(0, 4)
        #expect(catalog.state == .loaded)
    }
}

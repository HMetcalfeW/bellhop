import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// Stands in for the hook binary's `codex-models` and answers when the test says so.
private final class ModelsRunner {
    var calls = 0
    var pending: [(Int32, String) -> Void] = []
    var runner: CodexModelCatalog.Runner {
        { _, args, completion in
            #expect(args == ["codex-models"])
            self.calls += 1
            self.pending.append(completion)
        }
    }
    func answer(_ code: Int32, _ output: String = "") { pending.removeFirst()(code, output) }
}

private func answerJSON(source: String, _ models: [(id: String, name: String, efforts: [String], isDefault: Bool)]) -> String {
    let entries = models.map { model in
        let efforts = model.efforts.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"id\":\"\(model.id)\",\"name\":\"\(model.name)\",\"efforts\":[\(efforts)],\"isDefault\":\(model.isDefault)}"
    }
    return "{\"v\":1,\"source\":\"\(source)\",\"models\":[\(entries.joined(separator: ","))]}"
}

private let accountList = answerJSON(source: "account", [
    ("gpt-6.2-sol", "GPT-6.2-Sol", ["low", "medium", "high"], true),
    ("gpt-6-luna", "GPT-6-Luna", ["low", "ultra"], false),
])
private let bundledList = answerJSON(source: "bundled", [
    ("gpt-6.2-sol", "GPT-6.2-Sol", ["low", "medium", "high"], false),
    ("gpt-6-luna", "GPT-6-Luna", ["low", "ultra"], false),
])

private final class ConfigRunner {
    var calls: [[String]] = []
    var pending: [(Int32, String) -> Void] = []
    var now = Date(timeIntervalSinceReferenceDate: 0)
    lazy var store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: { [unowned self] _, args, done in
        calls.append(args)
        pending.append(done)
    }, now: { [unowned self] in now })

    func answer(cwd: String, model: HarnessValue?, effort: HarnessValue?, first: Bool = true) throws {
        let snapshot = HarnessSnapshot(harness: .codex, cwd: cwd, readings: [
            HarnessReading(id: "codex.model", value: model),
            HarnessReading(id: "codex.effort", value: effort),
        ])
        let data = try JSONEncoder().encode(snapshot)
        let done = first ? pending.removeFirst() : pending.removeLast()
        done(0, String(decoding: data, as: UTF8.self))
    }
}

/// A form with sources a test controls: Claude's settings, the Codex catalog and the memory file.
private final class Form {
    let model = NewTaskModel()
    let runner = ModelsRunner()
    let dir: URL
    let memoryFile: URL
    var settings = ClaudeModelSettings()
    var settingsReads: [String?] = []
    var catalog: CodexModelCatalog

    init(settings: ClaudeModelSettings = ClaudeModelSettings(), remembered: [TaskHarness: TaskChoice] = [:],
         codexAnswer: (code: Int32, output: String)? = nil, folders: [String: ClaudeModelSettings] = [:],
         codexSettings: HarnessSettingsStore? = nil) throws {
        dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        memoryFile = dir.appendingPathComponent("new-task.json")
        let memory = TaskChoiceMemory(file: memoryFile)
        for (harness, choice) in remembered { memory.save(choice, for: harness) }
        self.settings = settings
        catalog = CodexModelCatalog(binary: "/fake/bellhop-hook", runner: runner.runner)
        var sources = NewTaskSources(codex: catalog, memory: memory, codexSettings: codexSettings)
        sources.claudeSettings = { [unowned self] folder in
            self.settingsReads.append(folder)
            return folder.flatMap { folders[$0] } ?? self.settings
        }
        model.use(sources)
        model.finishChoosing(dir)
        if let codexAnswer { model.select(.codex); runner.answer(codexAnswer.code, codexAnswer.output) }
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func names() -> [String] { model.listLayout?.rows.map(\.name) ?? [] }

    func choose(_ name: String, in list: NewTaskList = .model) {
        if model.openList != list { model.toggleList(list) }
        let rows = model.listLayout?.rows ?? []
        guard let row = rows.first(where: { $0.name == name }) else {
            Issue.record("no row named \(name) in \(rows.map(\.name))")
            return
        }
        model.pick(row.kind)
    }

    /// Launches and returns the request the form built, with the reply for the launcher.
    func launch(prompt: String = "hello there") -> (spec: TaskLaunch?, reply: (String?) -> Void) {
        model.prompt = prompt
        var spec: TaskLaunch?
        var reply: (String?) -> Void = { _ in }
        model.launch { request, _, done in
            spec = request
            reply = done
        } didLaunch: {}
        return (spec, reply)
    }
}

private let forbiddenFlags: Set<String> = [
    "--dangerously-skip-permissions", "--permission-mode", "--dangerously-bypass-approvals-and-sandbox",
    "-a", "--ask-for-approval", "-s", "--sandbox", "-p", "--profile", "--full-auto",
]

@Suite struct NewTaskPickerTests {
    init() { _ = TestEnv.support }

    // MARK: Default and its name

    @Test func claudeDefaultNamesTheSettingsModel() throws {
        let named = try Form(settings: ClaudeModelSettings(model: "fable"))
        #expect(named.model.modelTitle == "Default · Fable")
        #expect(try Form().model.modelTitle == "Agent default")
        #expect(named.model.choice == TaskChoice())
        #expect(named.launch().spec?.arguments == ["claude", "hello there"], "Default passes no flag")
    }

    @Test func codexDefaultNamesTheAccountsDefaultAndTakesItsEfforts() throws {
        let form = try Form(codexAnswer: (0, accountList))
        #expect(form.model.modelTitle == "Default · GPT-6.2-Sol")
        #expect(form.model.effortEnabled && form.model.effortValues == ["low", "medium", "high"])
        form.choose("High", in: .effort)
        #expect(form.launch().spec?.arguments == ["codex", "-c", "model_reasoning_effort=\"high\"", "hello there"])
    }

    @Test func codexDefaultOnTheBuiltInListStaysDefaultWithEffortDisabled() throws {
        let form = try Form(codexAnswer: (0, bundledList))
        #expect(form.model.modelTitle == "Agent default" && form.model.effortTitle == "Agent default")
        #expect(!form.model.effortEnabled)
        form.model.toggleList(.effort)
        #expect(form.model.openList == nil, "a disabled button opens nothing")
        #expect(form.launch().spec?.arguments == ["codex", "hello there"], "no -c on Default")
    }

    @Test func codexPrefersTheProjectConfigAndInheritsWithoutFlags() throws {
        let config = ConfigRunner()
        let form = try Form(codexAnswer: (0, accountList), codexSettings: config.store)
        #expect(form.model.modelTitle == "Agent default")
        #expect(config.calls == [["harness-config", "read", "codex", "--cwd", form.dir.path]])
        try config.answer(cwd: form.dir.path, model: .string("gpt-6-luna"), effort: .string("ultra"))
        #expect(form.model.modelTitle == "Default · GPT-6-Luna")
        #expect(form.model.effortTitle == "Default · Ultra")
        #expect(form.model.effortValues == ["low", "ultra"])
        let inherited = form.launch()
        #expect(inherited.spec?.arguments == ["codex", "hello there"])
        inherited.reply(nil)
        form.choose("GPT-6.2-Sol")
        #expect(form.model.effortTitle == "Agent default", "Sol does not list ultra")
        form.choose("Medium", in: .effort)
        #expect(form.launch().spec?.arguments == ["codex", "-m", "gpt-6.2-sol", "-c",
                                                    "model_reasoning_effort=\"medium\"", "hello there"])
        #expect(config.calls.count == 1)
        #expect(form.runner.calls == 1)
    }

    @Test(arguments: [false, true])
    func reopeningReadsCodexDefaultsWithoutReloadingTheCatalog(seeded: Bool) throws {
        let config = ConfigRunner()
        let form = try Form(codexAnswer: (0, accountList), codexSettings: config.store)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("low"))
        #expect(form.model.modelTitle == "Default · GPT-6.2-Sol")

        form.model.closeTransients()
        if seeded { form.model.seedTask(folder: form.dir.path, harness: .codex) }
        form.model.opened(sessions: [], history: [])
        try #require(config.calls.count == 2)

        form.model.closeTransients()
        config.now += HarnessSettingsStore.refreshInterval + 1
        if seeded { form.model.seedTask(folder: form.dir.path, harness: .codex) }
        form.model.opened(sessions: [], history: [])
        try #require(config.calls.count == 2, "Reopening shares the same pending read")

        try config.answer(cwd: form.dir.path, model: .string("gpt-6-luna"), effort: .string("ultra"))
        #expect(form.model.modelTitle == "Default · GPT-6-Luna")
        #expect(form.model.effortTitle == "Default · Ultra")
        #expect(form.runner.calls == 1)
    }

    @Test func lateDefaultsDoNotInsertLastUsedAboveTheHighlightedModel() throws {
        let config = ConfigRunner()
        let form = try Form(remembered: [.codex: TaskChoice(effort: "high")],
                            codexAnswer: (0, accountList), codexSettings: config.store)
        form.model.toggleList(.model)
        let highlighted = try #require(form.names().firstIndex(of: "GPT-6.2-Sol"))
        #expect(highlighted == 1)
        #expect(form.model.listTargets[highlighted] == .newTask(.pickChoice(.model("gpt-6.2-sol"))))

        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("low"))
        #expect(form.names()[highlighted] == "GPT-6.2-Sol")
        form.model.pick(.model("gpt-6.2-sol"))
        #expect(form.model.choice == TaskChoice(model: "gpt-6.2-sol"))

        form.model.toggleList(.model)
        #expect(form.names()[highlighted] == "Last used · High")
        form.model.pick(.remembered)
        #expect(form.model.choice == TaskChoice(effort: "high"))
    }

    @Test func invalidatedLastUsedKeepsItsRowUntilTheModelListReopens() throws {
        let config = ConfigRunner()
        let form = try Form(remembered: [.codex: TaskChoice(effort: "high")],
                            codexAnswer: (0, accountList), codexSettings: config.store)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("low"))
        form.choose("GPT-6-Luna")
        form.model.toggleList(.model)
        let highlighted = try #require(form.names().firstIndex(of: "Last used · High"))

        let project = form.dir.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        form.model.finishChoosing(project)
        try config.answer(cwd: project.path, model: .string("gpt-6-luna"), effort: .string("low"))
        #expect(form.names()[highlighted] == "Last used · High")
        form.model.pick(.remembered)
        #expect(form.model.choice == TaskChoice(model: "gpt-6-luna"))

        form.model.toggleList(.model)
        #expect(form.names()[highlighted] == "GPT-6.2-Sol")
    }

    @Test(arguments: [false, true])
    func sameFolderRefreshKeepsLastUsedVisibleAndChecksTheNewDefault(supportsHigh: Bool) throws {
        let config = ConfigRunner()
        let form = try Form(remembered: [.codex: TaskChoice(effort: "high")],
                            codexAnswer: (0, accountList), codexSettings: config.store)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("low"))
        form.choose("GPT-6-Luna")
        form.model.opened(sessions: [], history: [])
        try #require(config.calls.count == 2)
        #expect(form.model.modelOptions.first?.name == "Agent default")

        form.model.toggleList(.model)
        let highlighted = try #require(form.names().firstIndex(of: "Last used · High"))
        form.model.pick(.remembered)
        #expect(form.model.choice == TaskChoice(model: "gpt-6-luna"), "A pending read cannot apply remembered effort")

        form.model.toggleList(.model)
        let freshModel = supportsHigh ? "gpt-6.2-sol" : "gpt-6-luna"
        try config.answer(cwd: form.dir.path, model: .string(freshModel), effort: .string("low"))
        #expect(form.names()[highlighted] == "Last used · High")
        form.model.pick(.remembered)
        let choice = supportsHigh ? TaskChoice(effort: "high") : TaskChoice(model: "gpt-6-luna")
        #expect(form.model.choice == choice)

        form.model.toggleList(.model)
        #expect(form.names().contains("Last used · High") == supportsHigh)
    }

    @Test func aLateCodexReadCannotReplaceTheSeededFoldersDefaults() throws {
        let config = ConfigRunner()
        let form = try Form(codexAnswer: (0, accountList), codexSettings: config.store)
        let project = form.dir.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        form.model.prompt = "Keep my draft"
        form.model.select(.claude)
        form.model.seedTask(folder: project.path, harness: .codex)
        form.model.opened(sessions: [], history: [])
        #expect(form.model.harness == .codex && form.model.folder == project.path)
        #expect(form.model.prompt == "Keep my draft")
        #expect(form.model.modelTitle == "Agent default")
        #expect(config.calls.map { $0.last } == [form.dir.path, project.path])
        try config.answer(cwd: project.path, model: .string("gpt-6-luna"), effort: .string("low"), first: false)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("high"))
        #expect(form.model.modelTitle == "Default · GPT-6-Luna" && form.model.effortTitle == "Default · Low")
        #expect(form.runner.calls == 1)
        form.model.seedTask(folder: project.appendingPathComponent("missing").path, harness: .claude)
        #expect(form.model.harness == .codex && form.model.folder == project.path)
        #expect(form.model.prompt == "Keep my draft")
    }

    @Test func malformedOrMismatchedCodexConfigDoesNotSupplyDefaults() throws {
        let config = ConfigRunner()
        let form = try Form(codexAnswer: (0, accountList), codexSettings: config.store)
        try config.answer(cwd: form.dir.path, model: .int(1), effort: .string("bad level"))
        #expect(form.model.modelTitle == "Agent default" && form.model.effortTitle == "Agent default")
        let project = form.dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        form.model.finishChoosing(project)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6-luna"), effort: .string("low"))
        #expect(form.model.modelTitle == "Agent default" && form.model.effortTitle == "Agent default")
    }

    @Test(arguments: [true, false])
    func codexWaitsForTheNewFoldersModelBeforeLaunchingWithAnEffortOverride(compatible: Bool) throws {
        let config = ConfigRunner()
        let form = try Form(codexAnswer: (0, accountList), codexSettings: config.store)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("low"))
        form.choose("High", in: .effort)
        let project = form.dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        form.model.finishChoosing(project)
        #expect(form.launch(prompt: "Keep this draft").spec == nil)
        #expect(form.model.choices[.codex]?.effort == "high")
        #expect(form.model.message == NewTaskModel.checkingCodexEffortMessage)
        let configuredModel = compatible ? "gpt-6.2-sol" : "gpt-6-luna"
        try config.answer(cwd: project.path, model: .string(configuredModel), effort: .string("low"))
        #expect(!form.model.launching && form.model.prompt == "Keep this draft")
        #expect(form.model.effortTitle == (compatible ? "High" : "Default · Low"))
        #expect(form.model.message == (compatible ? nil : NewTaskModel.choiceFallbackMessage))
        let attempt = form.launch()
        let expectedArguments = compatible ? ["codex", "-c", "model_reasoning_effort=\"high\"", "hello there"]
            : ["codex", "hello there"]
        #expect(attempt.spec?.arguments == expectedArguments)
        attempt.reply(compatible ? nil : "Launch failed.")
        form.model.finishChoosing(form.dir)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("medium"))
        #expect(form.model.effortTitle == "Default · Medium")
        #expect(form.launch().spec?.arguments == ["codex", "hello there"])
    }

    @Test func aFailedCodexConfigReadShowsTheFallbackAndLeavesTheDraftAvailable() throws {
        let config = ConfigRunner()
        let form = try Form(codexAnswer: (0, accountList), codexSettings: config.store)
        try config.answer(cwd: form.dir.path, model: .string("gpt-6.2-sol"), effort: .string("low"))
        form.choose("High", in: .effort)
        let project = form.dir.appendingPathComponent("unavailable")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        form.model.finishChoosing(project)
        #expect(form.launch(prompt: "Keep this draft").spec == nil)
        config.pending.removeFirst()(5, "")
        #expect(!form.model.launching && form.model.prompt == "Keep this draft")
        #expect(form.model.choice == TaskChoice())
        #expect(form.model.message == NewTaskModel.choiceFallbackMessage)
        #expect(form.launch(prompt: form.model.prompt).spec?.arguments == ["codex", "Keep this draft"])
    }

    @Test func claudeFolderAndModelChangesRecomputeInheritedEffortAndRespectPolicy() throws {
        let project = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        let initial = ClaudeModelSettings(model: "sonnet", effortLayers: [.init(general: "low", byModel: ["opus": "high"])])
        let restricted = ClaudeModelSettings(model: "fable", denied: ["opus"],
                                             effortLayers: [.init(byModel: ["fable": "medium"])])
        let form = try Form(settings: initial, folders: [project.path: restricted])
        #expect(form.model.effortTitle == "Default · Low")
        form.choose("Opus")
        #expect(form.model.effortTitle == "Default · High")
        form.choose("Medium", in: .effort)
        form.model.prompt = "My draft"
        form.model.seedTask(folder: project.path, harness: .claude)
        #expect(form.model.prompt == "My draft" && form.model.folder == project.path)
        #expect(form.model.modelTitle == "Default · Fable" && form.model.effortTitle == "Medium")
        #expect(form.model.message == NewTaskModel.choiceFallbackMessage)
        form.choose("Default · Medium", in: .effort)
        #expect(form.launch().spec?.arguments == ["claude", "hello there"])
    }

    @Test(arguments: [true, false])
    func aClaudeProjectEffortCapRemovesUnavailableDraftAndRememberedOverrides(explicitModel: Bool) throws {
        let project = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        let capped = ClaudeModelSettings(model: "fable", effortLayers: [.init(general: "high", cap: "low")])
        let saved = TaskChoice(model: explicitModel ? "opus" : nil, effort: "high")
        let form = try Form(remembered: [.claude: saved], folders: [project.path: capped])
        form.choose(explicitModel ? "Last used · Opus · High" : "Last used · High")
        #expect(form.model.choice == saved)
        form.model.finishChoosing(project)
        #expect(form.model.effortTitle == "Default · Low")
        #expect(form.model.effortValues == ["low"])
        #expect(form.model.message == NewTaskModel.choiceFallbackMessage)
        form.model.toggleList(.model)
        #expect(!form.names().contains(where: { $0.hasPrefix("Last used") }))
        form.model.toggleList(.effort)
        #expect(form.names() == ["Default · Low", "Low"])
        let expectedArguments = explicitModel ? ["claude", "--model", "opus", "hello there"] : ["claude", "hello there"]
        #expect(form.launch().spec?.arguments == expectedArguments)
    }

    @Test func claudeInheritsTheSettingsEnvironmentModelAndItsEffortWithoutFlags() throws {
        let form = try Form()
        let config = form.dir.appendingPathComponent("settings.json")
        let data = Data(#"{"model":"sonnet","env":{"ANTHROPIC_MODEL":"claude-opus-4-6"},"modelSettings":{"claude-opus-4-6":{"effortLevel":"high"},"sonnet":{"effortLevel":"medium"}}}"#.utf8)
        try data.write(to: config)
        form.settings = ClaudeModelSettings.read([config])
        form.model.opened(sessions: [], history: [])
        #expect(form.model.modelTitle == "Default · Opus 4.6")
        #expect(form.model.effortTitle == "Default · High")
        #expect(!form.model.effortValues.contains("xhigh"))
        let inherited = form.launch()
        #expect(inherited.spec?.arguments == ["claude", "hello there"])
        inherited.reply(nil)
        form.choose("Sonnet")
        #expect(form.model.effortTitle == "Default · Medium")
        #expect(form.launch().spec?.arguments == ["claude", "--model", "sonnet", "hello there"])
        #expect(try Data(contentsOf: config) == data)
    }

    @Test func validOverridesStayInTheDraftAndExpireAfterLaunch() throws {
        let form = try Form()
        let project = form.dir.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        form.choose("Sonnet")
        form.choose("High", in: .effort)
        let reads = form.settingsReads.count
        form.model.seedTask(folder: project.path, harness: .claude)
        form.model.opened(sessions: [], history: [])
        #expect(form.settingsReads.count == reads + 1)
        #expect(form.model.choice == TaskChoice(model: "sonnet", effort: "high"))
        let launched = form.launch()
        #expect(launched.spec?.cwd == project.path)
        #expect(launched.spec?.arguments == ["claude", "--model", "sonnet", "--effort", "high", "hello there"])
        launched.reply(nil)
        form.model.opened(sessions: [], history: [])
        #expect(form.model.choice == TaskChoice())
        #expect(form.launch().spec?.arguments == ["claude", "hello there"])
    }

    @Test func effortNames() {
        #expect(NewTaskModel.effortName("xhigh") == "Extra high")
        #expect(NewTaskModel.effortName("low") == "Low")
        #expect(NewTaskModel.effortName("ultra") == "Ultra")
    }

    // MARK: Form rules

    @Test func r1EffortStaysWhenTheNewModelListsItAndResetsWhenNot() throws {
        let form = try Form()
        form.choose("Opus")
        form.choose("Extra high", in: .effort)
        form.choose("Sonnet")
        #expect(form.model.choice == TaskChoice(model: "sonnet", effort: "xhigh"), "an alias lists xhigh")
        form.choose("Custom…")
        form.model.customDraft = "claude-opus-4-6"
        form.model.commitCustom()
        #expect(form.model.choice == TaskChoice(model: "claude-opus-4-6", effort: nil), "4.6 has no xhigh")
    }

    @Test func aHiddenRememberedClaudeModelCannotBeReused() throws {
        let remembered = [TaskHarness.claude: TaskChoice(model: "opus", effort: "high")]
        let denied = try Form(settings: ClaudeModelSettings(denied: ["opus"]), remembered: remembered)
        denied.model.toggleList(.model)
        #expect(!denied.names().contains(where: { $0.hasPrefix("Last used") }))
        #expect(denied.launch().spec?.arguments == ["claude", "hello there"])
        let allowList = try Form(settings: ClaudeModelSettings(available: ["sonnet"]), remembered: remembered)
        allowList.model.toggleList(.model)
        #expect(!allowList.names().contains(where: { $0.hasPrefix("Last used") }))
    }

    @Test func anUnlistedCodexModelCanBeDeliberatelyReused() throws {
        let remembered = [TaskHarness.codex: TaskChoice(model: "gpt-custom", effort: "high")]
        let form = try Form(remembered: remembered, codexAnswer: (0, accountList))
        #expect(form.model.harness == .codex)
        #expect(form.model.choice == TaskChoice())
        form.choose("Last used · gpt-custom · High")
        #expect(form.model.modelTitle == "gpt-custom")
        #expect(form.launch().spec?.arguments == ["codex", "-m", "gpt-custom", "-c", "model_reasoning_effort=\"high\"", "hello there"])
    }

    @Test func anUnlistedCodexModelOffersDefaultAndItsDeliberatelyReusedEffort() throws {
        let form = try Form(remembered: [.codex: TaskChoice(model: "gpt-custom", effort: "high")], codexAnswer: (0, accountList))
        form.choose("Last used · gpt-custom · High")
        form.model.toggleList(.effort)
        #expect(form.names() == ["Agent default", "High"])
        let bare = try Form(remembered: [.codex: TaskChoice(model: "gpt-custom")], codexAnswer: (0, accountList))
        bare.choose("Last used · gpt-custom")
        #expect(!bare.model.effortEnabled)
    }

    @Test func r4ClaudeDefaultFollowsTheSettingsModelsEfforts() throws {
        let form = try Form(settings: ClaudeModelSettings(model: "claude-opus-4-6"))
        #expect(form.model.effortValues == ["low", "medium", "high", "max"])
        #expect(try Form().model.effortValues == ["low", "medium", "high", "xhigh", "max"])
    }

    @Test func r5EachHarnessKeepsItsOwnChoice() throws {
        let form = try Form(codexAnswer: (0, accountList))
        form.model.select(.claude)
        form.choose("Opus")
        form.choose("High", in: .effort)
        form.model.select(.codex)
        #expect(form.model.choice == TaskChoice())
        form.choose("GPT-6-Luna")
        form.choose("Ultra", in: .effort)
        form.model.select(.claude)
        #expect(form.model.choice == TaskChoice(model: "opus", effort: "high"))
        form.model.select(.codex)
        #expect(form.model.choice == TaskChoice(model: "gpt-6-luna", effort: "ultra"))
    }

    @Test func hostileRememberedValuesAreDroppedOnLoad() throws {
        let dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("new-task.json")
        let json = #"{"v":1,"choices":{"claude":{"model":"--permission-mode","effort":"turbo"},"codex":{"model":"gpt-6.2-sol","effort":"HIGH\"x"}}}"#
        try json.write(to: file, atomically: true, encoding: .utf8)
        let model = NewTaskModel()
        model.use(NewTaskSources(memory: TaskChoiceMemory(file: file)))
        #expect(model.choices.isEmpty)
        #expect(model.remembered[.claude] == TaskChoice(model: nil, effort: nil))
        #expect(model.remembered[.codex] == TaskChoice(model: "gpt-6.2-sol", effort: nil))
    }

    @Test func changingTheFolderReadsTheSettingsAgain() throws {
        let other = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: other) }
        let form = try Form(settings: ClaudeModelSettings(model: "fable"),
                            folders: [other.path: ClaudeModelSettings(model: "opus", denied: ["haiku"])])
        #expect(form.model.modelTitle == "Default · Fable")
        form.model.finishChoosing(other)
        #expect(form.settingsReads.last == other.path)
        #expect(form.model.modelTitle == "Default · Opus")
        form.model.toggleList(.model)
        #expect(!form.names().contains("Haiku"), "the project's policy applies")
        form.model.finishChoosing(nil)
        #expect(form.model.modelTitle == "Default · Opus", "a cancelled chooser changes nothing")
    }

    @Test func openingThePanelReadsTheSettingsAgain() throws {
        let form = try Form(settings: ClaudeModelSettings(model: "fable"))
        form.settings = ClaudeModelSettings(model: "sonnet")
        #expect(form.model.modelTitle == "Default · Fable")
        form.model.opened(sessions: [], history: [])
        #expect(form.model.modelTitle == "Default · Sonnet")
    }

    // MARK: Policy

    @Test func policyHidesModelsAndAnAllowListRemovesCustom() throws {
        let denied = try Form(settings: ClaudeModelSettings(model: "fable", denied: ["opus", "fable"]))
        denied.model.toggleList(.model)
        #expect(denied.names() == ["Default · Fable", "Sonnet", "Haiku", "Custom…"])
        let allowed = try Form(settings: ClaudeModelSettings(model: "fable", available: ["sonnet", "haiku"]))
        allowed.model.toggleList(.model)
        #expect(allowed.names() == ["Default · Fable", "Sonnet", "Haiku"])
        let open = try Form()
        open.model.toggleList(.model)
        #expect(open.names() == ["Agent default", "Opus", "Sonnet", "Haiku", "Fable", "Custom…"])
    }

    // MARK: Lists

    @Test func oneListIsOpenAtATimeAndEveryRouteClosesIt() throws {
        let form = try Form(codexAnswer: (0, accountList))
        form.model.select(.claude)
        form.model.toggleList(.model)
        #expect(form.model.openList == .model)
        form.model.toggleList(.effort)
        #expect(form.model.openList == .effort, "the other button replaces it")
        form.model.toggleList(.effort)
        #expect(form.model.openList == nil, "a second click closes")
        form.model.toggleList(.model)
        form.model.select(.codex)
        #expect(form.model.openList == nil, "a tile closes")
        form.model.toggleList(.model)
        form.choose("GPT-6-Luna")
        #expect(form.model.openList == nil, "a choice closes")
        form.model.toggleList(.effort)
        #expect(form.model.dismissTransient() && form.model.openList == nil, "Esc closes")
        #expect(!form.model.dismissTransient(), "nothing left: Esc would close the panel")
        form.model.toggleList(.model)
        form.model.closeTransients()
        #expect(form.model.openList == nil)
    }

    @Test func aPickOnlyActsOnTheListThatIsOpen() throws {
        let form = try Form()
        form.model.pick(.model("opus"))
        form.model.pick(.effort("low"))
        #expect(form.model.choice == TaskChoice())
        form.model.toggleList(.effort)
        form.model.pick(.model("opus"))
        #expect(form.model.choice == TaskChoice(), "a model pick needs the model list")
        form.model.pick(.effort("medium"))
        #expect(form.model.choice.effort == "medium")
    }

    // MARK: Custom model ID

    @Test func aValidCustomIDIsKeptListedAndLaunched() throws {
        let form = try Form()
        form.choose("Custom…")
        #expect(form.model.customEditing && form.model.openList == nil)
        form.model.customDraft = "  my-gateway/model:v2  "
        form.model.commitCustom()
        #expect(!form.model.customEditing && form.model.choice.model == "my-gateway/model:v2")
        form.model.toggleList(.model)
        let rows = form.model.listLayout?.rows ?? []
        #expect(rows.map(\.name).suffix(2) == ["my-gateway/model:v2", "Custom…"], "the kept ID sits above Custom…")
        #expect(rows.first { $0.selected }?.name == "my-gateway/model:v2")
        #expect(form.launch().spec?.arguments == ["claude", "--model", "my-gateway/model:v2", "hello there"])
    }

    @Test(arguments: ["", "  ", "--permission-mode", "-m", "two words", "a;b", "$(x)", "quo\"te", "naïve", String(repeating: "a", count: 129)])
    func anInvalidCustomIDIsRefusedAndTheFieldStaysOpen(text: String) throws {
        let form = try Form()
        form.choose("Custom…")
        form.model.customDraft = text
        form.model.commitCustom()
        #expect(form.model.customEditing && form.model.customDraft == text)
        #expect(form.model.message == NewTaskModel.invalidCustomMessage)
        #expect(form.model.choice == TaskChoice())
    }

    @Test func aDeniedCustomIDIsRefusedWithItsOwnMessage() throws {
        let form = try Form(settings: ClaudeModelSettings(denied: ["claude-opus-4-6"]))
        form.choose("Custom…")
        for denied in ["claude-opus-4-6", "opus", "Claude-Opus-4-6[1m]"] {
            form.model.customDraft = denied
            form.model.commitCustom()
            #expect(form.model.customEditing && form.model.message == NewTaskModel.deniedCustomMessage, "\(denied)")
        }
        form.model.customDraft = "claude-sonnet-5-5"
        form.model.commitCustom()
        #expect(!form.model.customEditing && form.model.message == nil && form.model.choice.model == "claude-sonnet-5-5")
    }

    @Test func escInTheCustomFieldRestoresThePreviousChoice() throws {
        let form = try Form()
        form.choose("Sonnet")
        form.choose("Custom…")
        form.model.focus(true, in: .custom)
        form.model.customDraft = "typed-but-not-kept"
        #expect(form.model.dismissTransient())
        #expect(!form.model.customEditing && form.model.customDraft.isEmpty && !form.model.textFocused)
        #expect(form.model.choice.model == "sonnet")
    }

    @Test func aBlurFromTheFieldThatLostFocusKeepsTheHoldOfTheOneThatGainedIt() throws {
        let form = try Form()
        var changes = 0
        form.model.holdsChanged = { changes += 1 }
        form.model.focus(true, in: .prompt)
        #expect(form.model.holdsOpen && changes == 1)
        form.model.focus(true, in: .custom)
        form.model.focus(false, in: .prompt)
        #expect(form.model.textFocused && form.model.holdsOpen, "the prompt's late blur cannot release the custom field's hold")
        form.model.focus(false, in: .custom)
        #expect(!form.model.textFocused && !form.model.holdsOpen && changes == 2)
        form.model.focus(true, in: .custom)
        form.model.focus(false)
        #expect(!form.model.textFocused, "the island closing releases whichever field has it")
    }

    @Test func launchingWithTheCustomFieldOpenKeepsItOnAnInvalidIDAndAcceptsAValidOne() throws {
        let form = try Form()
        form.choose("Custom…")
        form.model.customDraft = "bad id"
        #expect(form.launch().spec == nil)
        #expect(form.model.customEditing && form.model.message == NewTaskModel.invalidCustomMessage)
        form.model.customDraft = "good-id"
        #expect(form.launch().spec?.arguments == ["claude", "--model", "good-id", "hello there"])
    }

    // MARK: Codex states

    @Test func codexLoadingShowsDefaultAndCustomWithAStatusLineAndLaunchIsNotBlocked() throws {
        let form = try Form()
        form.model.select(.codex)
        form.model.toggleList(.model)
        #expect(form.names() == ["Agent default", "Custom…"])
        #expect(form.model.listLayout?.status == .init(text: "Loading models…"))
        #expect(form.launch().spec?.arguments == ["codex", "hello there"], "no -m while loading")
    }

    @Test func codexLoadedFailedAndBuiltInEachGiveTheRightEntriesAndStatus() throws {
        let account = try Form(codexAnswer: (0, accountList))
        account.model.toggleList(.model)
        #expect(account.names() == ["Default · GPT-6.2-Sol", "GPT-6.2-Sol", "GPT-6-Luna", "Custom…"])
        #expect(account.model.listLayout?.status == nil)

        let bundled = try Form(codexAnswer: (0, bundledList))
        bundled.model.toggleList(.model)
        #expect(bundled.names() == ["Agent default", "GPT-6.2-Sol", "GPT-6-Luna", "Custom…"])
        #expect(bundled.model.listLayout?.status == .init(text: "Built-in list. Your account's models didn't load."))

        let failed = try Form(codexAnswer: (4, ""))
        failed.model.toggleList(.model)
        #expect(failed.names() == ["Agent default", "Custom…"])
        #expect(failed.model.listLayout?.status == .init(text: "Couldn't load Codex's model list.", retry: true))
    }

    @Test func tryAgainAsksAgainAndTheLoadedListReplacesTheStatus() throws {
        let form = try Form(codexAnswer: (4, ""))
        form.model.toggleList(.model)
        let before = form.runner.calls
        form.model.retryModels()
        #expect(form.runner.calls == before + 1, "a forced refresh, not the one-minute throttle")
        #expect(form.model.listLayout?.status == .init(text: "Loading models…"))
        form.runner.answer(0, accountList)
        #expect(form.names().contains("GPT-6-Luna") && form.model.listLayout?.status == nil)
    }

    @Test func selectingCodexRefreshesTheCatalogAndClaudeDoesNot() throws {
        let form = try Form()
        #expect(form.runner.calls == 0, "Claude selected: no subcommand runs")
        form.model.select(.codex)
        #expect(form.runner.calls == 1)
        form.model.opened(sessions: [], history: [])
        #expect(form.runner.calls == 1, "still loading: not asked twice")
    }

    @Test func codexOptionsWhoseIDOrEffortsFailTheValidatorsAreNotShown() throws {
        let hostile = answerJSON(source: "account", [
            ("--sandbox", "Bad ID", ["low"], false),
            ("gpt-6.2-sol", "Fine", ["low", "HIGH"], false),
            ("good-one", "Good", ["low", "ultra"], true),
            ("sp ace", "Spaced", [], false),
        ])
        let form = try Form(codexAnswer: (0, hostile))
        form.model.toggleList(.model)
        #expect(form.names() == ["Default · Good", "Good", "Custom…"])
    }

    // MARK: Launch and memory

    @Test func aFailedLaunchKeepsPromptModelAndEffortAndSavesNothing() throws {
        let form = try Form()
        form.choose("Opus")
        form.choose("High", in: .effort)
        let (spec, reply) = form.launch(prompt: "Keep me")
        #expect(spec?.arguments == ["claude", "--model", "opus", "--effort", "high", "Keep me"])
        reply("Claude exited right away. Check Terminal.")
        #expect(form.model.prompt == "Keep me" && form.model.choice == TaskChoice(model: "opus", effort: "high"))
        #expect(form.model.message == "Claude exited right away. Check Terminal.")
        #expect(!FileManager.default.fileExists(atPath: form.memoryFile.path), "nothing remembered")
    }

    @Test func aConfirmedLaunchClearsThePromptAndRemembersTheChoicePerHarness() throws {
        let form = try Form()
        form.choose("Opus")
        form.choose("High", in: .effort)
        var closed = 0
        form.model.prompt = "Go"
        var reply: (String?) -> Void = { _ in }
        form.model.launch { _, _, done in reply = done } didLaunch: { closed += 1 }
        reply(nil)
        #expect(closed == 1 && form.model.prompt.isEmpty)
        let saved = TaskChoiceMemory(file: form.memoryFile).load()
        #expect(saved == [.claude: TaskChoice(model: "opus", effort: "high")])
    }

    @Test func rememberedChoicesAreOptionalInANewForm() throws {
        let form = try Form(remembered: [.claude: TaskChoice(model: "sonnet", effort: "low")])
        #expect(form.model.choice == TaskChoice())
        let inherited = form.launch()
        #expect(inherited.spec?.arguments == ["claude", "hello there"])
        inherited.reply(nil)
        form.choose("Last used · Sonnet · Low")
        #expect(form.model.choice == TaskChoice(model: "sonnet", effort: "low"))
        #expect(form.model.modelTitle == "Sonnet" && form.model.effortTitle == "Low")
    }

    @Test func theTilesDoNotChangeWhatTheFormStartsWithOrRemembers() throws {
        let form = try Form(remembered: [.codex: TaskChoice(model: "gpt-6.2-sol", effort: "low")],
                            codexAnswer: (0, accountList))
        #expect(form.model.liveHarnesses == [.claude, .codex])
        #expect(form.model.notes.map(\.text) == ["Antigravity · Not offered for Antigravity yet"])
        #expect(form.model.harness == .codex)
        form.choose("Last used · GPT-6.2-Sol · Low")
        let launched = form.launch()
        #expect(launched.spec?.harness == .codex)
        launched.reply(nil)
        let saved = TaskChoiceMemory(file: form.memoryFile).load()
        #expect(saved == [.codex: TaskChoice(model: "gpt-6.2-sol", effort: "low")])
    }

    @Test func aFormWithNoSourcesReadsAndWritesNothing() throws {
        let model = NewTaskModel()
        model.finishChoosing(TestEnv.support)
        #expect(model.modelTitle == "Agent default")
        model.toggleList(.model)
        #expect(model.listLayout?.rows.map(\.name) == ["Agent default", "Opus", "Sonnet", "Haiku", "Fable", "Custom…"])
        var reply: (String?) -> Void = { _ in }
        model.launch { _, _, done in reply = done } didLaunch: {}
        reply(nil)
        #expect(!FileManager.default.fileExists(atPath: TestEnv.support.appendingPathComponent("new-task.json").path))
        model.select(.codex)
        model.toggleList(.model)
        #expect(model.listLayout?.rows.map(\.name) == ["Agent default", "Custom…"])
    }

    @Test func aChoiceTheLaunchRulesRefuseGetsItsOwnMessageNotThePromptLengthOne() throws {
        let form = try Form(codexAnswer: (0, accountList))
        form.model.choices[.codex] = TaskChoice(model: "--sandbox", effort: nil)  // a value no form path produces
        let (spec, _) = form.launch(prompt: "short")
        #expect(spec == nil)
        #expect(form.model.message == NewTaskModel.choiceRefusedMessage)
        #expect(!(form.model.message ?? "").contains("prompt"))
        #expect(!form.model.launching)
    }

    @Test func promptAndFolderMessagesAreUnchanged() throws {
        let form = try Form()
        #expect(form.launch(prompt: "--sandbox").spec == nil)
        #expect(form.model.message?.contains("dash") == true)
        #expect(form.launch(prompt: String(repeating: "x", count: TaskLaunch.promptLimit + 1)).spec == nil)
        #expect(form.model.message?.contains("prompt up to") == true)
    }

    @Test func noChoiceTheFormCanMakeYieldsAForbiddenFlag() throws {
        for harness in TaskHarness.allCases {
            let form = try Form(codexAnswer: (0, accountList))
            form.model.select(harness)
            form.model.toggleList(.model)
            let rows = try #require(form.model.listLayout?.rows)
            for row in rows {
                if form.model.openList == nil { form.model.toggleList(.model) }
                form.model.pick(row.kind)
                if form.model.customEditing {
                    form.model.customDraft = "custom-model"
                    form.model.commitCustom()
                }
                for effort in form.model.effortValues {
                    form.model.toggleList(.effort)
                    form.model.pick(.effort(effort))
                    let (spec, reply) = form.launch()
                    reply("stop here")  // ends the launch so the next combination can start
                    let arguments = try #require(spec?.arguments)
                    #expect(forbiddenFlags.isDisjoint(with: arguments), "\(arguments)")
                    let options = arguments.dropFirst().filter { $0.hasPrefix("-") }
                    #expect(Set(options).isSubset(of: harness == .claude ? ["--model", "--effort"] : ["-m", "-c"]), "\(arguments)")
                    #expect(arguments.filter { $0 == "-c" }.count <= 1)
                    if let at = arguments.firstIndex(of: "-c") { #expect(arguments[at + 1].hasPrefix("model_reasoning_effort=\"")) }
                }
            }
        }
    }

    // MARK: Geometry

    @Test(arguments: [NewTaskDemo.foldersEmpty, .foldersRecent, .foldersLong, .codexLoading, .codexListFull, .effortList])
    func aChooserUsesTheSameSpaceRegardlessOfContents(_ demo: NewTaskDemo) {
        let ui = IslandUI()
        let model = NewTaskModel.demo(demo)
        ui.newTaskModel = model
        ui.newTaskOpen = true
        let open = Metrics.bodySize(.expanded, ui, [], []).height
        #expect(open == ui.notch.height + NewTaskView.height + 144)
        #expect(model.dismissTransient())
        #expect(Metrics.bodySize(.expanded, ui, [], []).height == ui.notch.height + NewTaskView.height)
    }

    @Test(arguments: [NewTaskDemo.foldersEmpty, .foldersRecent, .foldersLong])
    func theFolderChooserKeepsBrowseReachableAfterItsRecents(_ demo: NewTaskDemo) {
        let model = NewTaskModel.demo(demo)
        let expectedCount = demo == .foldersEmpty ? 0 : (demo == .foldersRecent ? 2 : 5)
        #expect(model.recent.count == expectedCount)
        #expect(model.listTargets == (0..<expectedCount).map { .newTask(.recentFolder($0)) } + [.newTask(.chooseFolder)])
        #expect(CGFloat(model.listTargets.count) * NewTaskView.lineHeight <= NewTaskView.regionHeight)
        let original = model.folder
        model.selectRecent(expectedCount)
        #expect(model.folder == original && model.openList == .folder)
        if expectedCount > 1 {
            model.selectRecent(1)
            #expect(model.folder == model.recent[1] && model.openList == nil)
            model.selectRecent(0)
            #expect(model.folder == model.recent[1], "a hidden recent row can't change the destination")
        }
    }

    @Test func cancellingBrowsePreservesTheFolderChooserAndItsDraft() throws {
        let form = try Form()
        let model = form.model
        model.prompt = "Keep the draft"
        model.toggleList(.folder)
        #expect(model.beginChoosing())
        model.finishChoosing(nil)
        #expect(!model.choosing && model.openList == .folder)
        #expect(model.folder == form.dir.path && model.prompt == "Keep the draft")
        #expect(model.beginChoosing())
        model.finishChoosing(form.dir)
        #expect(!model.choosing && model.openList == nil)
    }

    private func rows(_ count: Int, custom: Bool = true) -> [NewTaskListLayout.Row] {
        var rows = (0..<count).map { NewTaskListLayout.Row(kind: .model("m\($0)"), name: "Model \($0)", selected: $0 == 0) }
        if custom { rows.append(.init(kind: .custom, name: "Custom…", selected: false)) }
        return rows
    }

    @Test func listsFillSixToAColumnUpToThreeColumns() {
        let twelve = NewTaskListLayout.make(rows(11))
        #expect(twelve.columns == 2 && twelve.rowsPerColumn == 6 && twelve.status == nil)
        #expect(twelve.column(1).map(\.index) == [6, 7, 8, 9, 10, 11])
        let eighteen = NewTaskListLayout.make(rows(17))
        #expect(eighteen.rows.count == 18 && eighteen.columns == 3 && eighteen.status == nil)
    }

    @Test func aNineteenthEntryProducesTheShowingLineAndKeepsCustomLast() {
        let layout = NewTaskListLayout.make(rows(18))
        #expect(layout.status?.text == "Showing 15 of 19. Use Custom… for the rest.")
        #expect(layout.rows.count == 15 && layout.rows.last?.kind == .custom && layout.rowsPerColumn == 5)
        let plain = NewTaskListLayout.make(rows(30, custom: false))
        #expect(plain.status?.text == "Showing 15 of 30." && plain.rows.count == 15)
    }

    @Test func aStatusLineTakesTheSixthLineSoColumnsHoldFive() {
        let loading = NewTaskListLayout.make(rows(1), base: .init(text: "Loading models…"))
        #expect(loading.rowsPerColumn == 5 && loading.status?.text == "Loading models…")
        let sixteen = NewTaskListLayout.make(rows(15), base: .init(text: "Built-in list."))
        #expect(sixteen.rows.count == 15 && sixteen.status?.text.hasPrefix("Showing 15 of 16") == true,
                "a status line leaves room for 15, so a sixteenth is cut")
        let fifteen = NewTaskListLayout.make(rows(14), base: .init(text: "Built-in list."))
        #expect(fifteen.rows.count == 15 && fifteen.status?.text == "Built-in list.")
    }
}

/// The form through the controller: keys act only while a list is open, and Esc closes it before the panel.
@MainActor @Suite(.serialized) struct NewTaskPickerKeysTests {
    private struct Rig {
        let c: IslandController
        let form: Form

        init(useCatalog: Bool = false) throws {
            _ = TestEnv.support
            form = try Form(codexAnswer: nil)
            let usage = TaskUsage(codexRoot: form.dir, support: form.dir)
            c = IslandController(store: SessionStore(), history: HistoryStore(preview: []),
                                 codexHooks: fakeCodexHooks(), taskUsage: usage)
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            c.ui.taskUsage = usage
            c.ui.newTaskModel = c.newTaskModel
            c.ui.mode = .expanded
            c.scheduleClose = { _, _ in }
            c.newTaskModel.use(NewTaskSources(codex: useCatalog ? form.catalog : nil,
                                              memory: TaskChoiceMemory(file: form.memoryFile)))
            c.perform(.newTask(.open))
            c.newTaskModel.finishChoosing(form.dir)
        }

        var model: NewTaskModel { c.newTaskModel }
        func key(_ code: Int) { c.key(keyCode: code, characters: nil) }
    }

    @Test func arrowsAndReturnChooseFromAnOpenModelList() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.modelList))
        #expect(rig.model.openList == .model)
        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.hovered == .newTask(.pickChoice(.model(nil))), "nothing highlighted: the first row")
        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.hovered == .newTask(.pickChoice(.model("opus"))))
        rig.key(KeyPolicy.down)
        rig.key(KeyPolicy.up)
        #expect(rig.c.ui.hovered == .newTask(.pickChoice(.model("opus"))))
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.choice.model == "opus" && rig.model.openList == nil)
    }

    @Test func returnChoosesTheHighlightedFolderEvenIfTheCatalogAnswersWhileItIsOpen() throws {
        let rig = try Rig(useCatalog: true)
        let second = rig.form.dir.appendingPathComponent("a-very-long-directory-for-the-next-task")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let entries = [rig.form.dir, second].enumerated().map { index, directory in
            HistoryEntry(id: "\(index)", cwd: directory.path, title: "Fixture", lastActive: Date(timeIntervalSince1970: Double(2 - index)))
        }
        rig.model.opened(sessions: [], history: entries)
        rig.model.prompt = "Fix the pricing table"
        rig.c.perform(.newTask(.selectHarness(.codex)))
        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.hovered == .newTask(.folderList))
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.openList == .folder)
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.folder == rig.form.dir.path && rig.model.openList == .folder)
        rig.key(KeyPolicy.down)
        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.hovered == .newTask(.recentFolder(1)))

        let height = Metrics.bodySize(.expanded, rig.c.ui, [], []).height
        rig.form.runner.answer(0, accountList)
        #expect(Metrics.bodySize(.expanded, rig.c.ui, [], []).height == height)
        #expect(rig.c.ui.hovered == .newTask(.recentFolder(1)))
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.folder == second.path && rig.model.openList == nil)
        #expect(rig.model.prompt == "Fix the pricing table" && !rig.model.launching)
        #expect(rig.c.ui.hovered == nil)
    }

    @Test func escapeClosesTheFolderChooserBeforeTheComposer() throws {
        let rig = try Rig()
        rig.key(KeyPolicy.down)
        rig.key(KeyPolicy.space)
        #expect(rig.model.openList == .folder)
        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.hovered == .newTask(.chooseFolder))
        rig.model.focus(true, in: .prompt)
        #expect(rig.c.keyGoesToField(keyCode: KeyPolicy.down, action: .move(1)))
        #expect(rig.c.keyGoesToField(keyCode: KeyPolicy.returnKey, action: .activate))
        #expect(!rig.c.keyGoesToField(keyCode: KeyPolicy.escape, action: .close))
        rig.key(KeyPolicy.escape)
        #expect(rig.model.openList == nil && rig.c.ui.newTaskOpen && !rig.model.choosing)
        #expect(rig.c.ui.hovered == nil)
        #expect(rig.model.focusedField == .prompt)
        rig.key(KeyPolicy.escape)
        #expect(!rig.c.ui.newTaskOpen && rig.c.ui.mode == .expanded && !rig.model.textFocused)
    }

    @Test func returnStillOpensCustomWhenTheCatalogArrivesAfterHighlightingIt() throws {
        let rig = try Rig(useCatalog: true)
        rig.c.perform(.newTask(.selectHarness(.codex)))
        rig.c.perform(.newTask(.modelList))
        try #require(rig.form.catalog.state == .loading)
        try #require(rig.model.listLayout?.rows.map(\.kind) == [.model(nil), .custom])
        rig.key(KeyPolicy.down)
        rig.key(KeyPolicy.down)
        try #require(rig.c.ui.hovered == rig.model.listTargets.last)

        rig.form.runner.answer(0, accountList)
        try #require(rig.form.catalog.state == .loaded)
        try #require(rig.model.listLayout?.rows.map(\.kind) == [.model(nil), .model("gpt-6.2-sol"), .model("gpt-6-luna"), .custom])
        rig.key(KeyPolicy.returnKey)

        #expect(rig.model.customEditing && rig.model.openList == nil)
        #expect(rig.model.choice == TaskChoice())
    }

    @Test func spaceStillChoosesTheSameModelAfterTheCatalogReordersIt() throws {
        let rig = try Rig(useCatalog: true)
        rig.c.perform(.newTask(.selectHarness(.codex)))
        rig.form.runner.answer(0, accountList)
        rig.c.perform(.newTask(.modelList))
        for _ in 0..<3 { rig.key(KeyPolicy.down) }
        try #require(rig.model.listLayout?.rows.firstIndex(where: { $0.kind == .model("gpt-6-luna") }) == 2)
        try #require(rig.c.ui.hovered == rig.model.listTargets[2])

        rig.c.perform(.newTask(.retryModels))
        rig.form.runner.answer(0, answerJSON(source: "account", [
            ("gpt-6-luna", "GPT-6-Luna", ["low", "ultra"], false),
            ("gpt-6.2-sol", "GPT-6.2-Sol", ["low", "medium", "high"], true),
        ]))
        try #require(rig.model.listLayout?.rows.firstIndex(where: { $0.kind == .model("gpt-6-luna") }) == 1)
        #expect(rig.c.ui.hovered == rig.model.listTargets[1])
        rig.key(KeyPolicy.space)

        #expect(rig.model.choice == TaskChoice(model: "gpt-6-luna") && rig.model.openList == nil)
    }

    @Test func aRemovedHighlightCannotChooseItsReplacement() throws {
        let rig = try Rig(useCatalog: true)
        rig.c.perform(.newTask(.selectHarness(.codex)))
        rig.form.runner.answer(0, accountList)
        rig.c.perform(.newTask(.modelList))
        rig.key(KeyPolicy.down)
        rig.key(KeyPolicy.down)
        let removed = try #require(rig.c.ui.hovered)
        try #require(rig.model.listLayout?.rows.firstIndex(where: { $0.kind == .model("gpt-6.2-sol") }) == 1)
        try #require(removed == rig.model.listTargets[1])

        rig.c.perform(.newTask(.retryModels))
        rig.form.runner.answer(0, answerJSON(source: "account", [
            ("gpt-6-luna", "GPT-6-Luna", ["low", "ultra"], true),
        ]))
        try #require(rig.model.listLayout?.rows.firstIndex(where: { $0.kind == .model("gpt-6-luna") }) == 1)
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.choice == TaskChoice() && rig.model.openList == .model)
        rig.c.perform(removed)
        #expect(rig.model.choice == TaskChoice() && rig.model.openList == .model)

        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.hovered == rig.model.listTargets.first)
        rig.key(KeyPolicy.down)
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.choice == TaskChoice(model: "gpt-6-luna") && rig.model.openList == nil)
    }

    @Test func spaceChoosesTheHighlightedEffortAndTheListEndsDoNotWrap() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.effortList))
        for _ in 0..<20 { rig.key(KeyPolicy.down) }
        #expect(rig.c.ui.hovered == .newTask(.pickChoice(.effort("max"))), "Max is last")
        rig.key(KeyPolicy.space)
        #expect(rig.model.choice.effort == "max" && rig.model.openList == nil)
    }

    @Test func duplicateEffortsDoNotTrapArrowNavigation() throws {
        let rig = try Rig(useCatalog: true)
        rig.c.perform(.newTask(.selectHarness(.codex)))
        rig.form.runner.answer(0, answerJSON(source: "account", [
            ("gpt-6.2-sol", "GPT-6.2-Sol", ["low", "low", "medium"], true),
        ]))
        rig.c.perform(.newTask(.effortList))
        for _ in 0..<4 { rig.key(KeyPolicy.down) }
        rig.key(KeyPolicy.space)

        #expect(rig.model.choice.effort == "medium" && rig.model.openList == nil)
    }

    @Test func returnWithNothingHighlightedChoosesNothing() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.modelList))
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.openList == .model && rig.model.choice == TaskChoice())
    }

    @Test func returnAndSpaceNeedAKeyboardHighlightToOpenTheFolderChooser() throws {
        let rig = try Rig()
        rig.c.ui.hovered = .newTask(.folderList)
        rig.key(KeyPolicy.returnKey)
        rig.key(KeyPolicy.space)
        #expect(rig.model.openList == nil && rig.model.choice == TaskChoice())
        #expect(rig.c.ui.newTaskOpen && !rig.model.launching, "Return does not launch from the keyboard")
    }

    @Test func keyboardCanReachDestinationControlsAndReturnInThePromptDoesNotLaunch() throws {
        let rig = try Rig()
        rig.model.prompt = "Keep this draft"
        for _ in 0..<20 { rig.key(KeyPolicy.down) }
        let launchTarget = IslandTarget.newTask(.launch)
        rig.key(KeyPolicy.up)
        #expect(rig.c.ui.hovered == launchTarget)
        rig.model.focus(true, in: .prompt)
        #expect(rig.c.keyGoesToField(keyCode: KeyPolicy.returnKey, action: .activate))
        var launches = 0
        rig.c.startTask = { _, _, _ in launches += 1 }
        rig.key(KeyPolicy.returnKey)
        #expect(launches == 0)
        rig.key(KeyPolicy.tab)
        #expect(rig.c.ui.hovered == .newTask(.selectHarness(.claude)))
        let agent = try #require(rig.model.keyTargets.firstIndex(of: .newTask(.selectHarness(.claude))))
        let location = try #require(rig.model.keyTargets.firstIndex(of: .newTask(.destinationList(.location))))
        for _ in agent..<location { rig.key(KeyPolicy.tab) }
        #expect(rig.c.ui.hovered == .newTask(.destinationList(.location)))
        rig.key(KeyPolicy.returnKey)
        rig.key(KeyPolicy.tab)
        #expect(rig.c.ui.hovered == .newTask(.pickChoice(.location(.window))))
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.openList == nil && rig.model.prompt == "Keep this draft")
        rig.c.perform(.newTask(.back))
        rig.c.perform(.newTask(.open))
        #expect(rig.model.prompt == "Keep this draft" && rig.model.folder == rig.form.dir.path)
    }

    @Test func recoveryDoesNotTakeThePromptsVerticalArrowKeys() throws {
        let rig = try Rig()
        rig.c.ui.jumpRecovery = JumpRecovery(sessionID: "missing", issue: .automationDenied)
        rig.model.focus(true, in: .prompt)
        for (code, delta) in [(KeyPolicy.up, -1), (KeyPolicy.down, 1)] {
            #expect(rig.c.keyGoesToField(keyCode: code, action: .move(delta)))
            rig.key(code)
            #expect(rig.model.focusedField == .prompt && !rig.c.ui.keyHighlighted)
        }
        rig.model.focus(false)
        #expect(!rig.c.keyGoesToField(keyCode: KeyPolicy.down, action: .move(1)))
        rig.key(KeyPolicy.down)
        #expect(rig.c.ui.keyHighlighted, "recovery remains keyboard reachable")
    }

    @Test func tabFromThePromptReleasesTheEditorBeforeHighlightingAnOpenPicker() throws {
        let rig = try Rig()
        rig.model.prompt = "Keep this draft"
        rig.c.perform(.newTask(.destinationList(.location)))
        rig.model.focus(true, in: .prompt)
        #expect(rig.c.keyGoesToField(keyCode: KeyPolicy.tab, action: .tab(1), composing: true))
        #expect(!rig.c.keyGoesToField(keyCode: KeyPolicy.tab, action: .tab(1)))
        rig.key(KeyPolicy.tab)
        #expect(!rig.model.textFocused && rig.c.ui.hovered == .newTask(.pickChoice(.location(.window))))
        #expect(!rig.c.keyGoesToField(keyCode: KeyPolicy.returnKey, action: .activate))
        rig.key(KeyPolicy.returnKey)
        #expect(rig.model.openList == nil && rig.model.prompt == "Keep this draft")
    }

    @Test func escClosesTheListThenTheCustomFieldThenThePanelThenTheIsland() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.modelList))
        rig.key(KeyPolicy.escape)
        #expect(rig.model.openList == nil && rig.c.ui.newTaskOpen && rig.c.ui.mode == .expanded)
        rig.c.perform(.newTask(.modelList))
        rig.c.perform(.newTask(.pickChoice(.custom)))
        #expect(rig.model.customEditing)
        rig.key(KeyPolicy.escape)
        #expect(!rig.model.customEditing && rig.c.ui.newTaskOpen)
        rig.key(KeyPolicy.escape)
        #expect(!rig.c.ui.newTaskOpen && rig.c.ui.mode == .expanded)
        rig.key(KeyPolicy.escape)
        #expect(rig.c.ui.mode == .collapsed)
    }

    @Test func theControllerRoutesTheButtonsTilesAndRetryToTheForm() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.modelList))
        rig.c.perform(.newTask(.effortList))
        #expect(rig.model.openList == .effort)
        rig.c.perform(.newTask(.selectHarness(.codex)))
        #expect(rig.model.openList == nil && rig.form.runner.calls == 0, "this rig's sources have no catalog")
        rig.c.perform(.newTask(.modelList))
        rig.c.perform(.newTask(.pickChoice(.custom)))
        rig.model.customDraft = "gpt-x"
        rig.c.perform(.newTask(.commitCustom))
        #expect(!rig.model.customEditing && rig.model.choice.model == "gpt-x")
        rig.c.perform(.newTask(.retryModels))
    }

    @Test func closingThePanelClosesAListAndTheCustomField() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.modelList))
        rig.c.perform(.newTask(.back))
        #expect(rig.model.openList == nil)
        rig.c.perform(.newTask(.open))
        rig.c.perform(.newTask(.modelList))
        rig.c.perform(.newTask(.pickChoice(.custom)))
        rig.model.focus(true, in: .custom)
        rig.c.perform(.newTask(.back))
        #expect(!rig.model.customEditing && !rig.model.textFocused)
    }

    @Test func opusAndHighThroughTheControllerLaunchTheExpectedCommand() throws {
        let rig = try Rig()
        rig.c.perform(.newTask(.modelList))
        rig.c.perform(.newTask(.pickChoice(.model("opus"))))
        rig.c.perform(.newTask(.effortList))
        rig.c.perform(.newTask(.pickChoice(.effort("high"))))
        rig.model.prompt = "Fix the mobile pricing table."
        var request: TaskLaunch?
        rig.c.startTask = { spec, _, done in
            request = spec
            done(nil)
        }
        rig.c.perform(.newTask(.launch))
        #expect(request?.arguments == ["claude", "--model", "opus", "--effort", "high", "Fix the mobile pricing table."])
        #expect(TaskChoiceMemory(file: rig.form.memoryFile).load()[.claude] == TaskChoice(model: "opus", effort: "high"))
        #expect(rig.c.ui.mode == .collapsed)
    }
}

/// The two ways the live sources meet the outside world: the hook binary's output, and project files.
@Suite struct NewTaskLiveSourcesTests {
    init() { _ = TestEnv.support }

    private func scratch() throws -> URL {
        let dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    /// The app's own runner against a fake hook that prints its fallback note on stderr, then the
    /// bundled list on stdout, as `bellhop-hook codex-models` does when the account's list fails.
    @MainActor @Test func theLiveRunnerReadsStdoutOnlyWhenTheHookNotesOnStderr() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hook = dir.appendingPathComponent("fake-hook")
        let script = "#!/bin/sh\nprintf '%s\\n' \"bellhop-hook codex-models: app-server: not signed in; using the bundled catalog\" >&2\n"
            + "printf '%s' '\(bundledList)'\nexit 0\n"
        try script.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        let catalog = CodexModelCatalog(binary: hook.path, runner: NewTaskSources.hookRunner)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            catalog.onChange = { if catalog.state != .loading { catalog.onChange = nil; done.resume() } }
            catalog.refresh()
        }
        #expect(catalog.state == .loaded && catalog.source == .bundled)
        #expect(catalog.models.map(\.id) == ["gpt-6.2-sol", "gpt-6-luna"])
    }

    private func fifoAndLink(in dir: URL) throws -> (fifo: URL, link: URL, user: URL) {
        let fifo = dir.appendingPathComponent("settings.local.json")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let link = dir.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fifo)
        let user = dir.appendingPathComponent("user.json")
        try #"{"model":"opus"}"#.write(to: user, atomically: true, encoding: .utf8)
        return (fifo, link, user)
    }

    /// A project can name a FIFO, or a link to one, as its settings file; it counts as absent. The
    /// test holds a read end open and queues a settings document in the FIFO from a writer it then
    /// closes, so every read ends at once with data or end-of-file and nothing can block; a reader
    /// that skipped the regular-file check would return "evil".
    @Test func aFifoOrALinkToOneIsNotReadAndTheNextFileStillApplies() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (fifo, link, user) = try fifoAndLink(in: dir)
        let held = open(fifo.path, O_RDONLY | O_NONBLOCK)
        try #require(held >= 0)
        defer { close(held) }
        let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
        try #require(writer >= 0)
        let queued = Array(#"{"model":"evil"}"#.utf8)
        #expect(write(writer, queued, queued.count) == queued.count)
        close(writer)
        #expect(ClaudeModelSettings.read([fifo, link, user]) == ClaudeModelSettings(model: "opus"))
        #expect(ClaudeModelSettings.read([fifo, link]) == ClaudeModelSettings())
    }

    /// With no writer, a blocking open of a FIFO never returns. The reader must ask for O_NONBLOCK on
    /// every open, FIFO or not; the opener here adds the flag itself so a regression fails instead of hanging.
    @Test func everyOpenIsNonBlocking() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (fifo, link, user) = try fifoAndLink(in: dir)
        var asked: [(path: String, flags: Int32)] = []
        let result = ClaudeModelSettings.read([fifo, link, user]) { path, flags in
            asked.append((path, flags))
            return ClaudeModelSettings.systemOpen(path, flags | O_NONBLOCK)
        }
        #expect(result == ClaudeModelSettings(model: "opus"))
        #expect(asked.map(\.path) == [fifo.path, link.path, user.path])
        #expect(asked.allSatisfy { $0.flags & O_NONBLOCK != 0 }, "a settings file was opened without O_NONBLOCK")
    }

    @Test func aLinkToARegularSettingsFileIsStillRead() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.json")
        try #"{"model":"sonnet","deniedModels":["haiku"]}"#.write(to: real, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(ClaudeModelSettings.read([link]) == ClaudeModelSettings(model: "sonnet", denied: ["haiku"]))
    }
}

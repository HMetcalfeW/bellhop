import Foundation
import Testing
@testable import Bellhop

/// A throwaway defaults domain, so a test never reads or writes the owner's settings.
private final class TempDefaults {
    let suite = "bellhop-smart-settings-test-" + UUID().uuidString
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { defaults.removePersistentDomain(forName: suite) }
}

private func state(_ provider: SmartProvider, key: Bool = false, command: SmartCommandStatus = .none,
                   model: String = SmartModels.defaultID, problem: SmartProblem? = nil, today: Int = 0) -> SmartSettingsState {
    var value = SmartSettingsState()
    value.provider = provider
    value.model = model
    value.keyStatus = key ? .stored(hint: "3kQA") : .none
    value.commandStatus = command
    value.problem = problem
    value.requestsToday = today
    return value
}

private func fakeKey(length: Int = 48) -> String { "sk-ant-" + String(repeating: "a1B2", count: 64).prefix(length - 7) }

// MARK: - Models and cost

struct SmartSettingsModelsTests {
    @Test func theThreeBuiltInModelsAndTheirIDs() {
        #expect(SmartModels.builtIn.map(\.id) == ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5"])
        #expect(SmartModels.builtIn.map(\.name) == ["Claude Haiku 5.5", "Claude Sonnet 5.5", "Claude Opus 5.5"])
        #expect(SmartModels.builtIn.map(\.shortName) == ["Haiku 5.5", "Sonnet 5.5", "Opus 5.5"])
        #expect(SmartModels.defaultID == "claude-haiku-5-5")
    }

    @Test func theCostLinesRoundToOneFigure() {
        let lines = SmartModels.builtIn.map(SmartModels.costLine)
        #expect(lines == ["Recommended · about 10¢ per 1,000 titles",
                          "About $2 per 1,000 titles",
                          "About $4 per 1,000 titles"])
    }

    @Test func theCostIsComputedFromTheTokenTable() {
        let dollars = SmartModels.builtIn.map(SmartModels.dollarsPer1000)
        #expect(abs(dollars[0] - 0.105) < 1e-9)
        #expect(abs(dollars[1] - 2.1) < 1e-9)
        #expect(abs(dollars[2] - 4.2) < 1e-9)
    }

    @Test func aCostLineFollowsAChangedPrice() {
        let cheap = SmartBuiltInModel(id: "x", name: "X", inputPerMTok: 0.001, outputPerMTok: 0.001)
        let dear = SmartBuiltInModel(id: "y", name: "Y", inputPerMTok: 30, outputPerMTok: 150)
        #expect(SmartModels.costLine(cheap) == "Under 1¢ per 1,000 titles")
        #expect(SmartModels.costLine(dear) == "About $30 per 1,000 titles")
    }

    @Test(arguments: ["claude-haiku-5-5", "a", "A1", "claude-opus-5-6", "my.model:2@beta_x", "x-y", String(repeating: "a", count: 80)])
    func validModelIDsAreAccepted(_ id: String) {
        #expect(SmartModels.isValidID(id))
    }

    @Test(arguments: ["", " ", "has space", "a/b", "-leading", ".leading", "_leading", "trail\n", "new\nline", "tab\t", "é", "a;b",
                      "a\"b", String(repeating: "a", count: 81), " claude-x"])
    func invalidModelIDsAreRejected(_ id: String) {
        #expect(!SmartModels.isValidID(id))
    }

    @Test func shortNamesComeFromTheTableAndOtherIDsStayAsTyped() {
        #expect(SmartModels.shortName("claude-haiku-5-5") == "Haiku 5.5")
        #expect(SmartModels.shortName("claude-opus-5-5") == "Opus 5.5")
        #expect(SmartModels.shortName("claude-opus-5-6") == "claude-opus-5-6")
        #expect(SmartModels.builtIn(id: "nope") == nil)
    }
}

// MARK: - Key

struct SmartSettingsKeyTests {
    @Test func aKeyShapedStringIsPlausible() {
        #expect(SmartKey.isPlausible(fakeKey()))
        #expect(SmartKey.isPlausible(fakeKey(length: 40)))
        #expect(SmartKey.isPlausible(fakeKey(length: 256)))
    }

    @Test func otherTextIsNot() {
        #expect(!SmartKey.isPlausible(""))
        #expect(!SmartKey.isPlausible("hello"))
        #expect(!SmartKey.isPlausible(fakeKey(length: 39)))
        #expect(!SmartKey.isPlausible(fakeKey(length: 257)))
        #expect(!SmartKey.isPlausible("sk-" + String(repeating: "a", count: 60)))
        #expect(!SmartKey.isPlausible(" " + fakeKey()))
        #expect(!SmartKey.isPlausible(fakeKey() + "\n"))
        #expect(!SmartKey.isPlausible(fakeKey() + " extra"))
        #expect(!SmartKey.isPlausible(fakeKey() + "é"))
        #expect(!SmartKey.isPlausible(fakeKey() + "\t"))
    }

    @Test func theHintIsTheLastFourCharacters() {
        #expect(SmartKey.hint("sk-ant-" + "abcdefgh3kQA") == "3kQA")
        #expect(SmartKey.hint("abc") == "abc")
        #expect(SmartKey.hint("") == "")
    }
}

// MARK: - Prefs

struct SmartSettingsPrefsTests {
    @Test func theDefaultsAreOffHaikuAndNothingElse() {
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        #expect(prefs.provider == .off)
        #expect(prefs.model == "claude-haiku-5-5")
        #expect(prefs.commandPath == nil)
        #expect(prefs.commandModel == "")
        #expect(prefs.keyHint == nil)
    }

    @Test func everyValueRoundTripsThroughInjectedDefaults() {
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        for provider in SmartProvider.allCases {
            prefs.provider = provider
            #expect(SmartPrefs(defaults: temp.defaults).provider == provider)
        }
        prefs.model = "claude-opus-5-5"
        prefs.commandPath = "/Users/me/bin/classify.sh"
        prefs.commandModel = "llama3.2"
        prefs.keyHint = "3kQA"
        let again = SmartPrefs(defaults: temp.defaults)
        #expect(again.model == "claude-opus-5-5")
        #expect(again.commandPath == "/Users/me/bin/classify.sh")
        #expect(again.commandModel == "llama3.2")
        #expect(again.keyHint == "3kQA")
    }

    @Test func nothingIsWrittenToTheStandardDefaults() {
        let before = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("smart.") }
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        prefs.provider = .claudeAPI
        prefs.model = "claude-sonnet-5-5"
        prefs.keyHint = "abcd"
        let after = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("smart.") }
        #expect(Set(before) == Set(after))
    }

    @Test func anUnknownProviderAndAnInvalidModelFallBack() {
        let temp = TempDefaults()
        temp.defaults.set("teleport", forKey: SmartPrefs.providerKey)
        temp.defaults.set("not a model!", forKey: SmartPrefs.modelKey)
        let prefs = SmartPrefs(defaults: temp.defaults)
        #expect(prefs.provider == .off)
        #expect(prefs.model == SmartModels.defaultID)
    }

    @Test func anInvalidModelIsNotStored() {
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        prefs.model = "claude-sonnet-5-5"
        prefs.model = "bad id"
        prefs.model = ""
        #expect(prefs.model == "claude-sonnet-5-5")
    }

    @Test func onlyTheLastFourCharactersOfAKeyAreEverKept() {
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        let key = fakeKey()
        prefs.keyHint = key
        #expect(prefs.keyHint == String(key.suffix(4)))
        let stored = temp.defaults.dictionaryRepresentation().values.compactMap { $0 as? String }
        #expect(!stored.contains { $0.contains(String(key.dropLast(4))) })
        prefs.keyHint = nil
        #expect(prefs.keyHint == nil)
        prefs.keyHint = ""
        #expect(prefs.keyHint == nil)
    }

    @Test func theCommandPathClearsAndTheCommandModelIsOneTrimmedLine() {
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        prefs.commandPath = "/bin/x"
        prefs.commandPath = nil
        #expect(prefs.commandPath == nil)
        prefs.commandPath = ""
        #expect(prefs.commandPath == nil)
        prefs.commandModel = "  llama3.2\nsecond line  "
        #expect(prefs.commandModel == "llama3.2 second line")
        prefs.commandModel = String(repeating: "m", count: 200)
        #expect(prefs.commandModel.count == SmartPrefs.commandModelLimit)
        prefs.commandModel = ""
        #expect(prefs.commandModel == "")
    }

    @Test func theStateIsBuiltFromThePrefsAndTheCommandFileOnDisk() throws {
        let temp = TempDefaults()
        let prefs = SmartPrefs(defaults: temp.defaults)
        #expect(SmartSettingsState(prefs: prefs) == SmartSettingsState())

        let directory = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-smart-settings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runnable = directory.appendingPathComponent("run.sh")
        let plain = directory.appendingPathComponent("plain.sh")
        try Data("#!/bin/sh\n".utf8).write(to: runnable)
        try Data("#!/bin/sh\n".utf8).write(to: plain)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runnable.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plain.path)

        prefs.provider = .command
        prefs.keyHint = "3kQA"
        prefs.model = "claude-opus-5-5"
        prefs.commandModel = "llama3.2"
        for (path, expected) in [(runnable.path, SmartCommandStatus.chosen(fileName: "run.sh")),
                                 (plain.path, .notExecutable(fileName: "plain.sh")),
                                 (directory.path, .notFound(fileName: directory.lastPathComponent)),
                                 (directory.appendingPathComponent("gone.sh").path, .notFound(fileName: "gone.sh"))] {
            prefs.commandPath = path
            let built = SmartSettingsState(prefs: prefs)
            #expect(built.commandStatus == expected, "\(path)")
            #expect(built.provider == .command)
            #expect(built.model == "claude-opus-5-5")
            #expect(built.commandModel == "llama3.2")
            #expect(built.keyStatus == .stored(hint: "3kQA"))
        }
    }
}

// MARK: - State

struct SmartSettingsStateTests {
    @Test func readinessNeedsTheChosenProvidersInput() {
        #expect(!state(.off, key: true, command: .chosen(fileName: "x")).isReady)
        #expect(!state(.claudeAPI).isReady)
        #expect(state(.claudeAPI, key: true).isReady)
        #expect(!state(.claudeAPI, command: .chosen(fileName: "x")).isReady)
        #expect(!state(.command).isReady)
        #expect(!state(.command, command: .notFound(fileName: "x")).isReady)
        #expect(!state(.command, command: .notExecutable(fileName: "x")).isReady)
        #expect(state(.command, command: .chosen(fileName: "x")).isReady)
    }

    @Test func theDailyLimitAppearsAtTheCapAndASetProblemWins() {
        #expect(state(.claudeAPI, key: true, today: 499).effectiveProblem == nil)
        #expect(state(.claudeAPI, key: true, today: 500).effectiveProblem == .dailyLimit)
        #expect(state(.claudeAPI, key: true, problem: .keyRejected, today: 500).effectiveProblem == .keyRejected)
    }

    @Test func otherModelsAreNewestFirstAtMostFourAndWithoutTheBuiltIns() {
        func model(_ id: String, _ day: Double) -> ClaudeModel { ClaudeModel(id: id, name: id.uppercased(), created: Date(timeIntervalSince1970: day * 86_400)) }
        var value = state(.claudeAPI, key: true)
        #expect(value.otherModels.isEmpty)
        value.modelList = .failed
        #expect(value.otherModels.isEmpty)
        value.modelList = .loaded([model("claude-haiku-5-5", 9), model("a", 1), model("e", 5), model("c", 3), model("b", 2), model("d", 4),
                                   model("claude-opus-5-5", 8)])
        #expect(value.otherModels.map(\.id) == ["e", "d", "c", "b"])
    }
}

// MARK: - Copy

struct SmartSettingsCopyTests {
    private func root(_ s: SmartSettingsState) -> SmartLine { SmartCopy.rootValue(s) }

    @Test func theRootValueForEveryProviderAndStatus() {
        #expect(root(state(.off)) == SmartLine("Off"))
        #expect(root(state(.off, key: true, problem: .keyRejected)) == SmartLine("Off"))

        #expect(root(state(.claudeAPI)) == SmartLine("Needs a key", .warning))
        #expect(root(state(.claudeAPI, key: true)) == SmartLine("Haiku 5.5"))
        #expect(root(state(.claudeAPI, key: true, model: "claude-opus-5-5")) == SmartLine("Opus 5.5"))
        #expect(root(state(.claudeAPI, key: true, model: "claude-next-6")) == SmartLine("claude-next-6"))
        #expect(root(state(.claudeAPI, problem: .keyRejected)) == SmartLine("Needs a key", .warning))
        let problems: [(SmartProblem, String)] = [(.keyRejected, "Key rejected"), (.modelNotFound, "Model not found"),
                                                  (.keyUnreadable, "Couldn’t read Keychain key"),
                                                  (.keyAccessDenied, "Keychain access denied"),
                                                  (.modelRejected, "Model can't take this request"),
                                                  (.notResponding, "Not responding"), (.dailyLimit, "Daily limit reached")]
        for (problem, text) in problems {
            #expect(root(state(.claudeAPI, key: true, problem: problem)) == SmartLine(text, .error), "\(problem)")
            #expect(SmartCopy.problemText(problem) == text)
        }
        #expect(root(state(.claudeAPI, key: true, today: 500)) == SmartLine("Daily limit reached", .error))

        #expect(root(state(.command)) == SmartLine("Needs a command", .warning))
        #expect(root(state(.command, command: .chosen(fileName: "c.sh"))) == SmartLine("Custom"))
        #expect(root(state(.command, command: .notFound(fileName: "c.sh"))) == SmartLine("Not found", .error))
        #expect(root(state(.command, command: .notExecutable(fileName: "c.sh"))) == SmartLine("Not executable", .error))
        #expect(root(state(.command, command: .chosen(fileName: "c.sh"), problem: .notResponding)) == SmartLine("Not responding", .error))
        #expect(root(state(.command, command: .chosen(fileName: "c.sh"), today: 501)) == SmartLine("Daily limit reached", .error))
    }

    private func rows(_ s: SmartSettingsState) -> [SmartProvider: SmartProviderRow] {
        Dictionary(uniqueKeysWithValues: SmartCopy.providerRows(s).map { ($0.provider, $0) })
    }

    @Test func theProviderRowsAreOffClaudeAPIOnDeviceAndCustomCommandInThatOrder() {
        #expect(SmartCopy.providerRows(state(.off)).map(\.title) == ["Off", "Claude API", "On-Device", "Custom Command"])
        #expect(SmartCopy.providerRows(state(.off)).map(\.provider) == [.off, .claudeAPI, .onDevice, .command])
    }

    @Test func exactlyTheChosenProviderIsTicked() {
        for provider in SmartProvider.allCases {
            let ticked = SmartCopy.providerRows(state(provider)).filter(\.selected).map(\.provider)
            #expect(ticked == [provider])
        }
    }

    @Test func theOffRowNeverChanges() {
        for provider in SmartProvider.allCases {
            let off = rows(state(provider, key: true, command: .chosen(fileName: "x")))[.off]
            #expect(off?.disclosure == "Uses the agent’s title or your first prompt.")
            #expect(off?.setup == nil)
        }
    }

    @Test func theClaudeAPIRowForEveryKeyState() {
        let claude: (SmartSettingsState) -> SmartProviderRow? = { rows($0)[.claudeAPI] }
        #expect(claude(state(.off))?.detail == SmartLine("No API key"))
        #expect(claude(state(.off))?.setup?.label == "Paste Key")
        #expect(claude(state(.off))?.activation == nil)
        #expect(claude(state(.claudeAPI))?.detail == SmartLine("Needs an API key", .warning))
        #expect(claude(state(.claudeAPI))?.setup?.label == "Paste Key")
        #expect(claude(state(.claudeAPI, key: true))?.detail == SmartLine("Key ends in 3kQA"))
        #expect(claude(state(.claudeAPI, key: true))?.setup?.label == "Remove Key")
        #expect(claude(state(.off, key: true))?.detail == SmartLine("Key saved · ends in 3kQA"))
        #expect(claude(state(.off, key: true))?.activation?.action == .select(.claudeAPI))
        #expect(claude(state(.claudeAPI, key: true, problem: .keyRejected))?.detail == SmartLine("Key rejected", .error))
        #expect(claude(state(.claudeAPI, key: true, problem: .modelNotFound))?.detail == SmartLine("Key ends in 3kQA"))
        #expect(claude(state(.claudeAPI, key: true, problem: .keyUnreadable))?.detail
                == SmartLine("Couldn’t read Keychain key", .error))
        #expect(claude(state(.off, key: true, problem: .keyUnreadable))?.detail == SmartLine("Key saved · ends in 3kQA"))
        #expect(claude(state(.claudeAPI, key: true, problem: .keyAccessDenied))?.detail
                == SmartLine("Keychain access denied", .error))
        #expect(claude(state(.off, key: true, problem: .keyAccessDenied))?.detail == SmartLine("Key saved · ends in 3kQA"))
        var pasted = state(.claudeAPI)
        pasted.clipboardHadNoKey = true
        #expect(claude(pasted)?.detail == SmartLine("No key on the clipboard", .warning))
        #expect(claude(pasted)?.setup?.label == "Paste Key")
        pasted.clipboardHadNoKey = false
        pasted.keyStatus = .stored(hint: "3kQA")
        #expect(claude(pasted)?.detail == SmartLine("Key ends in 3kQA"))
    }

    @Test func theCommandRowForEveryCommandState() {
        let command: (SmartSettingsState) -> SmartProviderRow? = { rows($0)[.command] }
        #expect(command(state(.off))?.detail == SmartLine("None chosen"))
        #expect(command(state(.off))?.setup?.label == "Choose…")
        #expect(command(state(.off))?.activation == nil)
        #expect(command(state(.command))?.detail == SmartLine("Needs a command", .warning))
        #expect(command(state(.command))?.setup?.label == "Choose…")
        #expect(command(state(.command, command: .chosen(fileName: "classify.sh")))?.detail == SmartLine("classify.sh"))
        #expect(command(state(.command, command: .chosen(fileName: "classify.sh")))?.setup?.label == "Change…")
        #expect(command(state(.command, command: .notFound(fileName: "x")))?.detail == SmartLine("Not found", .error))
        #expect(command(state(.command, command: .notFound(fileName: "x")))?.setup?.label == "Change…")
        #expect(command(state(.off, command: .notExecutable(fileName: "x")))?.detail == SmartLine("Not executable", .error))
    }

    @Test func aPausedCommandShowsWhichProgramWillResumeWhileAReplacementIsSaved() {
        var value = state(.command, command: .chosen(fileName: "title-writer"), today: SmartSettingsState.dailyCap)
        value.pendingCommandStatus = .chosen(fileName: "new-writer")
        #expect(SmartCopy.activeSource(value) == "Paused · Daily limit reached · title-writer")
        #expect(rows(value)[.command]?.detail == SmartLine("Saved: new-writer"))
        value.problem = .notResponding
        #expect(SmartCopy.activeSource(value) == "Paused · Not responding · title-writer")
    }

    @Test func theModelRowIsAPickerForClaudeAndAFieldForACommand() {
        #expect(SmartCopy.modelRow(state(.claudeAPI, key: true)) ==
                SmartModelFieldRow(label: "Model", kind: .picker(value: "Haiku 5.5"), problem: nil))
        #expect(SmartCopy.modelRow(state(.claudeAPI, key: true, model: "claude-next-6"))?.kind == .picker(value: "claude-next-6"))
        #expect(SmartCopy.modelRow(state(.off)) == nil)
        #expect(SmartCopy.modelRow(state(.claudeAPI)) == nil)
        var command = state(.command, command: .chosen(fileName: "x"))
        command.commandModel = "llama3.2"
        #expect(SmartCopy.modelRow(command) ==
                SmartModelFieldRow(label: "Model", kind: .field(placeholder: "Optional", text: "llama3.2"), problem: nil))
        command.provider = .off
        #expect(SmartCopy.modelRow(command) == nil)
    }

    @Test func aModelTheAPIRefusedShowsOnTheModelRowOnlyForClaude() {
        #expect(SmartCopy.modelRow(state(.claudeAPI, key: true, problem: .modelNotFound))?.problem == SmartLine("Model not found", .error))
        #expect(SmartCopy.modelRow(state(.claudeAPI, key: true, problem: .modelRejected))?.problem == SmartLine("Model can't take this request", .error))
        #expect(SmartCopy.modelRow(state(.claudeAPI, key: true, problem: .keyRejected))?.problem == nil)
        #expect(SmartCopy.modelRow(state(.command, command: .chosen(fileName: "x"), problem: .modelNotFound))?.problem == nil)
    }

    @Test func theTestRowForEveryProviderAndTestState() {
        #expect(SmartCopy.sendTestRow(state(.off)) == SmartActionRow(label: "Send Test Request", value: nil, enabled: false))
        #expect(SmartCopy.sendTestRow(state(.claudeAPI)).enabled == false)
        #expect(SmartCopy.sendTestRow(state(.claudeAPI, key: true)).enabled)
        #expect(SmartCopy.sendTestRow(state(.command, command: .chosen(fileName: "x"))).enabled)
        #expect(SmartCopy.sendTestRow(state(.command, command: .notFound(fileName: "x"))).enabled == false)

        var ready = state(.claudeAPI, key: true)
        ready.test = .running
        #expect(SmartCopy.sendTestRow(ready) == SmartActionRow(label: "Send Test Request", value: SmartLine("Sending…"), enabled: false))
        ready.test = .passed(title: "Speed up island hover", seconds: 0.62)
        #expect(SmartCopy.sendTestRow(ready).value == SmartLine("\"Speed up island hover\" · 0.6 s"))
        #expect(SmartCopy.sendTestRow(ready).enabled)
        ready.test = .failed(reason: "Key rejected")
        #expect(SmartCopy.sendTestRow(ready).value == SmartLine("Key rejected", .error))
        ready.provider = .off
        ready.test = .passed(title: "x", seconds: 1)
        #expect(SmartCopy.sendTestRow(ready).enabled == false)
    }

    @Test func everyFailureHasAShortReason() {
        let failures: [SmartFailure] = [.keyRejected, .modelNotFound, .modelRejected, .rateLimited, .server, .timedOut, .transport,
                                        .badReply, .refused, .truncated, .commandMissing, .commandFailed, .tooMuchOutput,
                                        .keyUnreadable, .keyAccessDenied]
        let reasons = failures.map { SmartCopy.reason(for: $0, timeout: 20) }
        #expect(Set(reasons).count == failures.count)
        #expect(reasons.allSatisfy { !$0.isEmpty && $0.count <= 40 })
        #expect(SmartCopy.reason(for: .timedOut, timeout: 20) == "Timed out after 20 s")
        #expect(SmartCopy.reason(for: .timedOut, timeout: 10) == "Timed out after 10 s")
        #expect(SmartCopy.reason(for: .badReply, timeout: 10) == "Reply was not JSON")
        #expect(SmartCopy.reason(for: .keyRejected, timeout: 10) == "Key rejected")
        #expect(SmartCopy.reason(for: .keyUnreadable, timeout: 10) == "Couldn’t read Keychain key")
        #expect(SmartCopy.reason(for: .keyAccessDenied, timeout: 10) == "Keychain access denied")
        #expect(SmartCopy.reason(for: .modelNotFound, timeout: 10) == "Model not found")
        #expect(SmartCopy.reason(for: .truncated, timeout: 10) == "Reply was cut off")
        #expect(SmartCopy.reason(for: .commandError(String(repeating: "e", count: 90)), timeout: 20).count == 60)
        #expect(SmartCopy.reason(for: .commandError("not pulled"), timeout: 20) == "not pulled")
    }

    @Test func theTodayRowCountsAndTurnsRedAtTheCap() {
        #expect(SmartCopy.todayRow(state(.off, today: 42)).value == SmartLine("42 of 500 requests"))
        #expect(SmartCopy.todayRow(state(.off, today: 499)).value?.tone == .neutral)
        #expect(SmartCopy.todayRow(state(.off, today: 500)).value == SmartLine("500 of 500 requests", .error))
        #expect(SmartCopy.todayRow(state(.off)).label == "Today")
    }

    @Test func theModelPageHasTheThreeBuiltInRowsWithTheirCostLines() {
        let rows = SmartCopy.builtInModelRows(state(.claudeAPI, key: true))
        #expect(rows.map(\.title) == ["Claude Haiku 5.5", "Claude Sonnet 5.5", "Claude Opus 5.5"])
        #expect(rows.map(\.detail) == ["Recommended · about 10¢ per 1,000 titles", "About $2 per 1,000 titles", "About $4 per 1,000 titles"])
        #expect(rows.map(\.selected) == [true, false, false])
        #expect(rows.allSatisfy { !$0.dimmed })
        #expect(SmartCopy.builtInModelRows(state(.claudeAPI, key: true, model: "claude-opus-5-5")).map(\.selected) == [false, false, true])
        #expect(SmartCopy.builtInModelRows(state(.claudeAPI, key: true, model: "claude-next-6")).allSatisfy { !$0.selected })
    }

    @Test func aLoadedListThatLacksABuiltInDimsItsRow() {
        var value = state(.claudeAPI, key: true)
        value.modelList = .loaded([ClaudeModel(id: "claude-haiku-5-5", name: "Haiku", created: .distantPast),
                                   ClaudeModel(id: "claude-opus-5-5", name: "Opus", created: .distantPast)])
        let rows = SmartCopy.builtInModelRows(value)
        #expect(rows.map(\.dimmed) == [false, true, false])
        #expect(rows[1].detail == "Not available to this key")
        value.modelList = .failed
        #expect(SmartCopy.builtInModelRows(value).allSatisfy { !$0.dimmed })
        value.modelList = .notLoaded
        #expect(SmartCopy.builtInModelRows(value).allSatisfy { !$0.dimmed })
    }

    @Test func otherModelRowsShowNameAndIDAndTheTickedOne() {
        var value = state(.claudeAPI, key: true, model: "claude-next-6")
        value.modelList = .loaded([ClaudeModel(id: "claude-next-6", name: "Claude Next 6", created: Date(timeIntervalSince1970: 100)),
                                   ClaudeModel(id: "claude-old-4", name: "Claude Old 4", created: Date(timeIntervalSince1970: 50))])
        let rows = SmartCopy.otherModelRows(value)
        #expect(rows == [SmartModelOptionRow(id: "claude-next-6", title: "Claude Next 6", detail: "claude-next-6", selected: true, dimmed: false),
                         SmartModelOptionRow(id: "claude-old-4", title: "Claude Old 4", detail: "claude-old-4", selected: false, dimmed: false)])
        #expect(SmartCopy.otherModelRows(state(.claudeAPI, key: true)).isEmpty)
    }

    @Test func theModelIDFieldHoldsOnlyATypedID() {
        #expect(SmartCopy.modelIDRow(state(.claudeAPI, key: true)) ==
                SmartModelIDRow(label: "Model ID", placeholder: "claude-…", text: "", status: nil))
        #expect(SmartCopy.modelIDRow(state(.claudeAPI, key: true, model: "claude-next-6")).text == "claude-next-6")
        var listed = state(.claudeAPI, key: true, model: "claude-next-6")
        listed.modelList = .loaded([ClaudeModel(id: "claude-next-6", name: "Next", created: .distantPast)])
        #expect(SmartCopy.modelIDRow(listed).text == "")
        #expect(SmartCopy.modelIDRow(state(.claudeAPI, key: true, model: "claude-next-6", problem: .modelNotFound)).status == SmartLine("Not found", .error))
        #expect(SmartCopy.modelIDRow(state(.claudeAPI, key: true, model: "claude-next-6", problem: .modelRejected)).status
                == SmartLine("Can't take this request", .error))
        #expect(SmartCopy.modelIDRow(state(.claudeAPI, key: true, problem: .modelNotFound)).status == nil)
    }

    @Test func theModelFooterChangesOnlyWhenTheListFailed() {
        var value = state(.claudeAPI, key: true)
        #expect(SmartCopy.modelFooter(value) == "Costs are rough, at list prices. Other models are billed at their own rates, which Bellhop doesn't know.")
        value.modelList = .loaded([])
        #expect(SmartCopy.modelFooter(value) == SmartCopy.modelFooter)
        value.modelList = .failed
        #expect(SmartCopy.modelFooter(value) == "Couldn't load the models for your key. The three above still work, or enter a model ID.")
    }

    @Test func aKeyThatCouldNotBeReadHasItsOwnModelFooter() {
        let footer = "Bellhop couldn't read your API key from Keychain. Claude models won't work until it can."
        let denied = "Bellhop was refused access to your API key. To try again, use Send Test Request."
        var value = state(.claudeAPI, key: true)
        value.modelList = .keyUnavailable
        #expect(SmartCopy.modelFooter(value) == footer)
        // A list loaded earlier does not hide a refusal met since.
        var refused = state(.claudeAPI, key: true, problem: .keyAccessDenied)
        refused.modelList = .loaded([])
        #expect(SmartCopy.modelFooter(refused) == denied)
        // A locked Keychain met by a title request says nothing about the list.
        #expect(SmartCopy.modelFooter(state(.claudeAPI, key: true, problem: .keyUnreadable)) == SmartCopy.modelFooter)
        #expect(SmartCopy.modelFooter(SmartSettingsDemoState.modelKeyUnreadable.state) == footer)
        #expect(SmartCopy.modelFooter(SmartSettingsDemoState.modelKeyDenied.state) == denied)
        #expect(SmartCopy.modelFooter(SmartSettingsDemoState.modelListFailed.state) == SmartCopy.modelListFailedFooter)
    }

    @Test func whatGetsSentListsTheLastMessageAndWhatNeverLeaves() {
        #expect(SmartCopy.sent.map(\.title) == ["First Codex prompt", "Latest Codex prompt", "Current Smart Title", "Agent’s last message"])
        #expect(SmartCopy.sent.map(\.detail) == ["Up to 600 characters for a title.", "Up to 300 characters to update a title.",
                                                "Up to 60 characters with Claude API or Custom Command.",
                                                "1,200 characters max for Claude API or Custom Command turn lines."])
        #expect(SmartCopy.neverSent.map(\.title) == ["Tool output, files, plans and code blocks in agent messages",
                                                     "Text that looks like a secret", "Protected paths"])
        #expect(SmartCopy.neverSent[0].detail.isEmpty)
        #expect(SmartCopy.neverSent[1].detail == "Bellhop skips the request.")
        #expect(SmartCopy.neverSent[2].detail == "Bellhop replaces them with [path].")
    }

    @Test func whatGetsSentSaysThatCodeInPromptsAndInlineCodeCanBeSent() {
        #expect(SmartCopy.sentFooter.contains(
            "Bellhop may send code from your prompts and inline code from agent replies."
        ))
        #expect(SmartCopy.sentFooter.contains("Model lists use your key without session text."))
        #expect(!SmartCopy.sent.contains { $0.title.contains("question") })
    }

    @Test func noStringOnAnyPageCanHoldTheKeyOrMoreThanItsHint() {
        let key = fakeKey()
        var value = state(.claudeAPI, key: true)
        value.keyStatus = .stored(hint: SmartKey.hint(key))
        let lines = SmartCopy.providerRows(value).compactMap { $0.detail?.text } + [SmartCopy.rootValue(value).text]
        #expect(!lines.contains { $0.contains(String(key.dropLast(4))) })
    }

    @Test func theControlsDefaultToDoingNothing() {
        let controls = SmartControls()
        controls.select(.command)
        controls.pasteKey()
        controls.removeKey()
        controls.chooseCommand { _ in }
        controls.setModel("x")
        controls.setCommandModel("y")
        controls.sendTest()
        controls.loadModels()
    }
}

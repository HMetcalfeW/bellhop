@testable import BellhopSupport
import Foundation
import Testing

// No `@testable import Bellhop` here: the app target has its own internal `Harness` enum, and
// importing it would make `Harness` ambiguous with BellhopSupport's. Every value below is synthetic.

private typealias Projection = (readings: [HarnessReading], states: [String])

/// The three files, highest first (local, project, user). A nil argument is a missing file.
private func project(user: String? = nil, project: String? = nil, local: String? = nil,
                     agents: [String: [String]] = [:]) -> Projection {
    ClaudeSettingsProjection.readings(
        layers: [(.local, local.map { Data($0.utf8) }), (.project, project.map { Data($0.utf8) }),
                 (.user, user.map { Data($0.utf8) })],
        fileNames: agents)
}

private func pick(_ id: String, _ instance: String? = nil, in result: Projection) -> HarnessReading? {
    result.readings.first { $0.id == id && $0.instance == instance }
}

private func encoded(_ readings: [HarnessReading]) throws -> String {
    let snapshot = HarnessSnapshot(harness: .claude, readings: readings)
    return String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
}

// MARK: - Values

@Suite struct ClaudeSettingsProjectionReadTests {
    @Test func aScalarComesFromTheUserFileWithItsLayer() throws {
        let result = project(user: #"{"model":"opus","fastMode":true,"cleanupPeriodDays":30}"#)
        #expect(result.states == ["missing", "missing", "ok"])
        let model = try #require(pick("claude.model", in: result))
        #expect(model.value == .string("opus"))
        #expect(model.origin == .user)
        #expect(model.originDetail == nil)
        #expect(model.layers == [HarnessLayerValue(layer: .user, value: .string("opus"))])
        #expect(model.locked == false)
        #expect(pick("claude.fast", in: result)?.value == .bool(true))
        #expect(pick("claude.retention", in: result)?.value == .int(30))
    }

    @Test func aWrongTypeMakesOneKeyAbsentAndNotTheFileInvalid() throws {
        let result = project(user: #"{"model":{"a":1},"fastMode":[true],"cleanupPeriodDays":1.5,"effortCap":null,"maxEffortLevel":"high","outputStyle":{"a":1}}"#)
        #expect(result.states == ["missing", "missing", "ok"])
        #expect(pick("claude.model", in: result)?.value == nil)
        #expect(pick("claude.model", in: result)?.layers == [])
        #expect(pick("claude.fast", in: result)?.value == nil)
        #expect(pick("claude.retention", in: result)?.value == nil)
        #expect(pick("claude.outputStyle", in: result) == nil)   // set by no layer, and not shown when unset
        #expect(pick("claude.effortCap", in: result)?.value == .string("high"))
    }

    @Test func aScalarIsReadAsWrittenWhateverItsKind() throws {
        // The app shows an unknown raw value as it is, so a number under `model` is a number.
        let result = project(user: #"{"model":5,"fastMode":"yes","cleanupPeriodDays":true}"#)
        #expect(pick("claude.model", in: result)?.value == .int(5))
        #expect(pick("claude.fast", in: result)?.value == .string("yes"))
        #expect(pick("claude.retention", in: result)?.value == .bool(true))
    }

    @Test func numbersOutsideTheCatalogLeaveTheReadWhole() throws {
        let result = project(user: #"{"unrelated":1e400,"alsoUnrelated":12345678901234567890,"nested":{"x":-1.5E+300},"model":"sonnet"}"#)
        #expect(result.states[2] == "ok")
        #expect(pick("claude.model", in: result)?.value == .string("sonnet"))
    }

    @Test func aNumberThatDoesNotFitUnderACatalogKeyMakesOnlyThatKeyAbsent() throws {
        let result = project(user: #"{"cleanupPeriodDays":1e400,"autoCompactWindow":12345678901234567890,"model":"sonnet","maxEffortLevel":"max"}"#)
        #expect(result.states[2] == "ok")
        #expect(pick("claude.retention", in: result)?.value == nil)
        #expect(pick("claude.compactAt", in: result)?.value == nil)
        #expect(pick("claude.model", in: result)?.value == .string("sonnet"))
        #expect(pick("claude.effortCap", in: result)?.value == .string("max"))
    }

    @Test func aRowWithNoMemberAndNoLayerIsUnsetAndItsRowIsKept() throws {
        let result = project(user: #"{"model":"opus"}"#)
        let cap = try #require(pick("claude.effortCap", in: result))
        #expect(cap.value == nil)
        #expect(cap.origin == nil)
        #expect(cap.layers == [])
    }

    @Test func rowsThatShowOnlyWhenSetAreLeftOutOtherwise() throws {
        let result = project(user: #"{}"#)
        for id in ["claude.keyHelper", "claude.startAgent", "claude.hooksOff", "claude.effortAll"] {
            #expect(pick(id, in: result) == nil, "\(id)")
        }
        // The status line and the auto mode rules are shown with nothing set: a reading with no value.
        for id in ["claude.statusLine", "claude.autoRules"] {
            let unset = try #require(pick(id, in: result), "\(id)")
            #expect(unset.value == nil && unset.layers == [], "\(id)")
        }
        let set = project(user: #"{"agent":"reviewer","disableAllHooks":true,"effortLevel":"high"}"#)
        #expect(pick("claude.startAgent", in: set)?.value == .string("reviewer"))
        #expect(pick("claude.hooksOff", in: set)?.value == .bool(true))
        #expect(pick("claude.effortAll", in: set)?.value == .string("high"))
    }

    @Test func eachRowsHaveOneReadingPerModelTableSortedByID() throws {
        let user = """
        {"modelSettings":{
          "claude-opus-5-5":{"effortLevel":"high"},
          "claude-sonnet-5-5":{"effortLevel":"xhigh","autoCompactWindow":200000},
          "claude-haiku-5-5":{"autoCompactWindow":"auto"},
          "claude-fable-5-5":{},
          "not-a-table":"low"}}
        """
        let result = project(user: user)
        let efforts = result.readings.filter { $0.id == "claude.effort" }
        #expect(efforts.map(\.instance) == ["claude-fable-5-5", "claude-haiku-5-5", "claude-opus-5-5", "claude-sonnet-5-5"])
        #expect(efforts.map(\.value) == [nil, nil, .string("high"), .string("xhigh")])
        // a member with no level is still a reading, so it counts as existing
        #expect(pick("claude.effort", "claude-fable-5-5", in: result)?.layers == [])
        #expect(pick("claude.effort", "not-a-table", in: result) == nil)
        #expect(pick("claude.effort", in: result) == nil)
        let windows = result.readings.filter { $0.id == "claude.compactAtModel" }
        #expect(windows.map(\.instance) == ["claude-fable-5-5", "claude-haiku-5-5", "claude-opus-5-5", "claude-sonnet-5-5"])
        #expect(pick("claude.compactAtModel", "claude-sonnet-5-5", in: result)?.value == .int(200_000))
        #expect(pick("claude.compactAtModel", "claude-haiku-5-5", in: result)?.value == .string("auto"))
        #expect(pick("claude.effort", "claude-opus-5-5", in: result)?.origin == .user)
    }

    @Test func eachRowsTakeTheirMembersFromEveryLayer() throws {
        let result = project(user: #"{"modelSettings":{"claude-opus-5-5":{"effortLevel":"low"}}}"#,
                             project: #"{"modelSettings":{"claude-opus-5-5":{"effortLevel":"high"},"claude-haiku-5-5":{"effortLevel":"medium"}}}"#)
        #expect(result.readings.filter { $0.id == "claude.effort" }.map(\.instance) == ["claude-haiku-5-5", "claude-opus-5-5"])
        let opus = try #require(pick("claude.effort", "claude-opus-5-5", in: result))
        #expect(opus.value == .string("high"))
        #expect(opus.origin == .project)
        #expect(opus.layers.map(\.layer) == [.project, .user])
    }

    @Test func aMergedListIsTheUnionWithEachLayersItems() throws {
        let result = project(user: #"{"permissions":{"allow":["Bash(git status)","Read"],"deny":["Read(.env)"]}}"#,
                             project: #"{"permissions":{"allow":["Read","Bash(ls)"]}}"#,
                             local: #"{"permissions":{"ask":["Bash(rm *)"]}}"#)
        let allow = try #require(pick("claude.allow", in: result))
        #expect(allow.value == .list(["Read", "Bash(ls)", "Bash(git status)"]))
        #expect(allow.origin == .project)
        #expect(allow.layers == [HarnessLayerValue(layer: .project, value: .list(["Read", "Bash(ls)"])),
                                 HarnessLayerValue(layer: .user, value: .list(["Bash(git status)", "Read"]))])
        #expect(pick("claude.ask", in: result)?.layers.map(\.layer) == [.local])
        #expect(pick("claude.deny", in: result)?.value == .list(["Read(.env)"]))
        // an empty array that a layer sets is a value; no layer at all is not
        #expect(pick("claude.allow", in: project(user: #"{"permissions":{"allow":[]}}"#))?.value == .list([]))
        #expect(pick("claude.allow", in: project(user: #"{}"#))?.value == nil)
    }

    @Test func aFallbackChainComesWholeFromTheHighestLayerAndOtherListsMerge() throws {
        let result = project(user: #"{"fallbackModel":["opus"],"availableModels":["opus","sonnet"],"permissions":{"additionalDirectories":["/a"]}}"#,
                             project: #"{"fallbackModel":["sonnet","haiku"],"availableModels":["sonnet","haiku"]}"#)
        #expect(pick("claude.fallback", in: result)?.value == .list(["sonnet", "haiku"]))
        #expect(pick("claude.allowedModels", in: result)?.value == .list(["sonnet", "haiku", "opus"]))
        #expect(pick("claude.extraFolders", in: result)?.value == .list(["/a"]))
    }

    @Test func presenceRowsReadSetAndNeverTheValue() throws {
        let user = """
        {"statusLine":{"type":"command","command":"synthetic-status"},"apiKeyHelper":"synthetic-helper",
         "autoMemoryDirectory":"/synthetic/dir","env":{"ANTHROPIC_BASE_URL":"https://synthetic.invalid",
         "CLAUDE_CODE_USE_BEDROCK":"1","DISABLE_TELEMETRY":"1","DO_NOT_TRACK":"1"}}
        """
        let result = project(user: user)
        for id in ["claude.statusLine", "claude.keyHelper", "claude.memoryFolder", "claude.endpoint", "claude.bedrock",
                   "claude.telemetryOff", "claude.doNotTrack"] {
            let reading = try #require(pick(id, in: result), "\(id)")
            #expect(reading.value == .present, "\(id)")
            #expect(reading.layers == [HarnessLayerValue(layer: .user, value: .present)], "\(id)")
        }
        #expect(pick("claude.vertex", in: result) == nil)
        // null is not set
        #expect(pick("claude.statusLine", in: project(user: #"{"statusLine":null}"#))?.value == nil)
    }

    @Test func countRowsReadHowManyAndAddUpAcrossLayers() throws {
        let user = #"{"claudeMdExcludes":["a","b"],"extraKnownMarketplaces":{"one":{},"two":{},"three":{}},"autoMode":{"environment":["x","y"],"allow":["z"]}}"#
        let projectFile = #"{"claudeMdExcludes":["c"],"autoMode":{"soft_deny":["p","q","r"]},"sandbox":{"network":{"allowedDomains":["d"],"x":1}}}"#
        let result = project(user: user, project: projectFile)
        #expect(pick("claude.mdExcludes", in: result)?.value == .count(3))
        #expect(pick("claude.mdExcludes", in: result)?.layers.map(\.value) == [.count(1), .count(2)])
        #expect(pick("claude.marketplaces", in: result)?.value == .count(3))
        #expect(pick("claude.autoRules", in: result)?.value == .count(3), "a project's auto mode rules are skipped")
        #expect(pick("claude.sandboxNetwork", in: result)?.value == .count(2))
        #expect(pick("claude.mdExcludes", in: project(user: #"{"claudeMdExcludes":"a"}"#)) == nil)
    }

    @Test func pluginSwitchesMergeByNameWithTheHighestLayerWinning() throws {
        let result = project(user: #"{"enabledPlugins":{"a@m":true,"b@m":true}}"#,
                             project: #"{"enabledPlugins":{"b@m":false,"c@m":true}}"#)
        let plugins = try #require(pick("claude.plugins", in: result))
        #expect(plugins.value == .list(["on:a@m", "off:b@m", "on:c@m"]))
        #expect(plugins.origin == .project)
        #expect(plugins.layers.map(\.value) == [.list(["off:b@m", "on:c@m"]), .list(["on:a@m", "on:b@m"])])
        #expect(pick("claude.plugins", in: project(user: #"{"enabledPlugins":{"a@m":"yes"}}"#))?.value == nil)
    }

    @Test func hooksCountTheEntriesThatAreNotBellhops() throws {
        let user = """
        {"hooks":{
          "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"synthetic-one"},
                                                   {"type":"command","command":"/x/bellhop-hook claude pre"}]}],
          "Stop":[{"hooks":[{"type":"command","command":"/x/bellhop-hook claude stop"}]},
                  {"hooks":[{"type":"http","url":"https://synthetic.invalid"}]}],
          "Notification":[{"type":"command","command":"synthetic-flat"},{"type":"command","command":"bellhop-hook flat"}]}}
        """
        let hooks = try #require(pick("claude.hooks", in: project(user: user)))
        #expect(hooks.value == .count(3))
        #expect(hooks.layers == [HarnessLayerValue(layer: .user, value: .count(3))])
        let ours = project(user: #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/x/bellhop-hook claude stop"}]}]}}"#)
        #expect(pick("claude.hooks", in: ours)?.value == .count(0))
        #expect(pick("claude.hooks", in: project(user: #"{"hooks":[1,2]}"#))?.value == nil)
    }

    @Test func namedEnvMembersAreReadAsRowsAndOnlyThose() throws {
        let user = #"{"env":{"CLAUDE_CODE_SUBAGENT_MODEL":"haiku","CLAUDE_AUTOCOMPACT_PCT_OVERRIDE":"80","CLAUDE_CODE_SUBAGENT_EFFORT":"low","SOMETHING_ELSE":"x"}}"#
        let result = project(user: user)
        #expect(pick("claude.subagentModel", in: result)?.value == .string("haiku"))
        #expect(pick("claude.compactPct", in: result)?.value == .string("80"))
        #expect(pick("claude.subagentEffort", in: result)?.value == .string("low"))
        #expect(pick("claude.subagentModel", in: project(user: #"{"env":"x"}"#))?.value == nil)
    }

    @Test func agentFilesComeFromTheCallerPerLayerAndAreFiltered() throws {
        let result = project(user: #"{}"#, agents: [
            "user": ["b.md", "a.md", ".DS_Store", "notes.txt", "sub/c.md", ".hidden.md", ".md", "a.md"],
            "project": ["z.md"], "elsewhere": ["q.md"],
        ])
        let agents = try #require(pick("claude.agentFiles", in: result))
        #expect(agents.value == .list(["z.md", "a.md", "b.md"]))
        #expect(agents.origin == .project)
        #expect(agents.layers == [HarnessLayerValue(layer: .project, value: .list(["z.md"])),
                                  HarnessLayerValue(layer: .user, value: .list(["a.md", "b.md"]))])
        #expect(pick("claude.agentFiles", in: project(user: #"{}"#))?.value == nil)
        // a folder of agents is listed even when no settings file exists
        #expect(pick("claude.agentFiles", in: project(agents: ["user": ["a.md"]]))?.value == .list(["a.md"]))
    }

    @Test func withNoFilesOnlyTheAlwaysShownRowsAppearAndAllAreUnset() throws {
        let result = project()
        #expect(result.states == ["missing", "missing", "missing"])
        let expected = Set(HarnessCatalog.all.filter { $0.harness == .claude && $0.shownWhenUnset && !$0.path.contains(.each) }.map(\.id))
        #expect(Set(result.readings.map(\.id)) == expected)
        #expect(result.readings.allSatisfy { $0.value == nil && $0.origin == nil && $0.layers.isEmpty && $0.instance == nil })
        #expect(result.readings.allSatisfy { HarnessCatalog.setting($0.id)?.harness == .claude })
    }

    @Test func theReadingsEncodeAsAContractSnapshotThatTheAppAccepts() throws {
        let user = #"{"model":"opus","permissions":{"allow":["Read"]},"modelSettings":{"claude-opus-5-5":{"effortLevel":"high"}}}"#
        let result = project(user: user, agents: ["user": ["a.md"]])
        let snapshot = HarnessSnapshot(harness: .claude, version: ClaudeSettingsProjection.version(of: Data(user.utf8)),
                                       readings: result.readings, blind: ["managed", "shellEnvironment", "settingsFlag"])
        let data = try JSONEncoder().encode(snapshot)
        #expect(HarnessSnapshot.decode(data, expecting: .claude) == snapshot)
        #expect(HarnessSnapshot.decode(data, expecting: .codex) == nil)
    }
}

// MARK: - Exceptions to precedence

@Suite struct ClaudeSettingsProjectionExceptionTests {
    /// The value, its origin and the layers that are skipped, for the file contents given.
    private func expect(_ id: String, _ instance: String? = nil, user: String? = nil, project projectFile: String? = nil,
                        local: String? = nil, is value: HarnessValue?, from origin: HarnessLayer?,
                        ignoring ignored: [HarnessLayer] = [], sourceLocation: SourceLocation = #_sourceLocation) throws {
        let found = try #require(pick(id, instance, in: project(user: user, project: projectFile, local: local)),
                                 sourceLocation: sourceLocation)
        #expect(found.value == value, sourceLocation: sourceLocation)
        #expect(found.origin == origin, sourceLocation: sourceLocation)
        #expect(found.layers.filter(\.ignored).map(\.layer) == ignored, sourceLocation: sourceLocation)
        let files = [user, projectFile, local].compactMap { $0 }.count
        #expect(found.layers.count == files, sourceLocation: sourceLocation)
    }

    @Test func theLowestEffortCapWinsWhicheverFileHasIt() throws {
        func cap(_ word: String) -> String { #"{"maxEffortLevel":"\#(word)"}"# }
        let order = ["low", "medium", "high", "xhigh", "max"]
        for (index, lower) in order.enumerated() {
            for higher in order[(index + 1)...] {
                try expect("claude.effortCap", user: cap(lower), project: cap(higher), is: .string(lower), from: .user)
                try expect("claude.effortCap", user: cap(higher), project: cap(lower), is: .string(lower), from: .project)
            }
        }
        // The user's own file keeps a tie; between a project's two files the higher one does.
        try expect("claude.effortCap", user: cap("low"), project: cap("low"), local: cap("high"),
                   is: .string("low"), from: .user)
        try expect("claude.effortCap", user: cap("low"), project: cap("low"), local: cap("low"),
                   is: .string("low"), from: .user)
        try expect("claude.effortCap", user: cap("high"), project: cap("low"), local: cap("low"),
                   is: .string("low"), from: .local)
        try expect("claude.effortCap", user: cap("high"), project: cap("tiny"), is: .string("high"), from: .user)
        try expect("claude.effortCap", user: cap("tiny"), project: cap("small"), is: .string("tiny"), from: .user)
    }

    @Test(arguments: [
        ("claude.blockReads", #"{"permissions":{"blockReadsOutsideWorkingDirectories":V}}"#),
        ("claude.blockWrites", #"{"permissions":{"blockWritesOutsideWorkingDirectories":V}}"#),
        ("claude.remoteOff", #"{"disableRemoteControl":V}"#),
    ])
    func trueInAnyFileBeatsFalse(id: String, document: String) throws {
        let on = document.replacingOccurrences(of: "V", with: "true")
        let off = document.replacingOccurrences(of: "V", with: "false")
        try expect(id, user: on, project: off, local: off, is: .bool(true), from: .user)
        try expect(id, user: off, project: on, is: .bool(true), from: .project)
        try expect(id, user: on, project: on, is: .bool(true), from: .user)
        try expect(id, user: off, project: off, is: .bool(false), from: .user)
    }

    @Test func anOrdinarySwitchStillFollowsTheHighestFile() throws {
        try expect("claude.fast", user: #"{"fastMode":true}"#, project: #"{"fastMode":false}"#, is: .bool(false), from: .project)
    }

    @Test func crossSessionMessagesFollowTheStrictestWord() throws {
        func word(_ word: String) -> String { #"{"crossSessionInbound":"\#(word)"}"# }
        try expect("claude.crossSession", user: word("refuse"), project: word("hold"), is: .string("refuse"), from: .user)
        try expect("claude.crossSession", user: word("hold"), project: word("refuse"), is: .string("refuse"), from: .project)
        try expect("claude.crossSession", user: word("accept"), local: word("later"), is: .string("later"), from: .local)
        try expect("claude.crossSession", user: word("refuse"), local: word("later"), is: .string("refuse"), from: .user)
        // A project's value applies only when it is stricter than the user's.
        try expect("claude.crossSession", user: word("hold"), project: word("hold"), is: .string("hold"), from: .user)
        try expect("claude.crossSession", project: word("hold"), local: word("hold"), is: .string("hold"), from: .local)
        try expect("claude.crossSession", user: word("hold"), project: word("accept"), local: word("accept"),
                   is: .string("hold"), from: .user, ignoring: [.local, .project])
        try expect("claude.crossSession", project: word("accept"), is: nil, from: nil, ignoring: [.project])
        try expect("claude.crossSession", user: word("accept"), is: .string("accept"), from: .user)
    }

    @Test func aProjectCannotStartRemoteControlButCanKeepItOff() throws {
        let on = #"{"remoteControlAtStartup":true}"#, off = #"{"remoteControlAtStartup":false}"#
        try expect("claude.remoteStart", user: off, project: on, local: on, is: .bool(false), from: .user,
                   ignoring: [.local, .project])
        try expect("claude.remoteStart", user: on, project: off, is: .bool(false), from: .project)
        try expect("claude.remoteStart", project: on, is: nil, from: nil, ignoring: [.project])
    }

    @Test func settingsAProjectMayNotSetComeFromTheUsersFile() throws {
        let deny = #"{"permissions":{"denyInsteadOfPrompting":true}}"#
        try expect("claude.denyNoPrompt", user: deny, project: deny, local: deny, is: .bool(true), from: .user,
                   ignoring: [.local, .project])
        try expect("claude.denyNoPrompt", local: deny, is: nil, from: nil, ignoring: [.local])
        let rules = #"{"autoMode":{"allow":["a","b"]}}"#
        try expect("claude.autoRules", user: rules, project: rules, local: rules, is: .count(2), from: .user,
                   ignoring: [.local, .project])
        try expect("claude.autoRules", project: rules, is: nil, from: nil, ignoring: [.project])
    }

    @Test func theBypassWarningIsHiddenByTheUserOrLocalFileOnly() throws {
        let hide = #"{"skipDangerousModePermissionPrompt":true}"#, show = #"{"skipDangerousModePermissionPrompt":false}"#
        try expect("claude.warningHidden", project: hide, is: nil, from: nil, ignoring: [.project])
        try expect("claude.warningHidden", local: hide, is: .bool(true), from: .local)
        try expect("claude.warningHidden", user: hide, local: show, is: .bool(true), from: .user)
    }

    @Test func theDenyListCountsInNoFileBellhopReads() throws {
        let deny = #"{"deniedModels":["opus"]}"#
        try expect("claude.blockedModels", user: deny, project: deny, local: deny, is: nil, from: nil,
                   ignoring: [.local, .project, .user])
        try expect("claude.allowedModels", user: #"{"availableModels":["opus"]}"#, is: .list(["opus"]), from: .user)
    }

    @Test(arguments: ["commit", "pr"]) func attributionInAnyFileReplacesTheOldKey(key: String) throws {
        let old = #"{"includeCoAuthoredBy":false}"#
        try expect("claude.coAuthored", user: old, is: .bool(false), from: .user)
        let result = project(user: #"{"attribution":{"\#(key)":""}}"#, project: old)
        let found = try #require(pick("claude.coAuthored", in: result))
        #expect(found.value == nil)
        #expect(found.origin == nil)
        #expect(found.layers == [HarnessLayerValue(layer: .project, value: .bool(false), ignored: true)])
        let other = project(user: #"{"attribution":{"other":""}}"#, project: old)
        #expect(pick("claude.coAuthored", in: other)?.value == .bool(false))
    }

    @Test func aModelsEffortFollowsTheHighestFileThatSetsItOrAProjectsSharedEffort() throws {
        let model = "claude-opus-5-5"
        func own(_ word: String) -> String { #"{"modelSettings":{"claude-opus-5-5":{"effortLevel":"\#(word)"}}}"# }
        func all(_ word: String) -> String { #"{"effortLevel":"\#(word)"}"# }
        try expect("claude.effort", model, user: own("low"), project: all("high"), is: .string("high"), from: .project)
        try expect("claude.effort", model, user: own("low"), project: own("medium"), local: all("high"),
                   is: .string("high"), from: .local)
        try expect("claude.effort", model, user: own("low"), project: all("high"), local: own("medium"),
                   is: .string("medium"), from: .local)
        let both = #"{"effortLevel":"high","modelSettings":{"claude-opus-5-5":{"effortLevel":"medium"}}}"#
        try expect("claude.effort", model, project: both, is: .string("medium"), from: .project)

        // The user's own shared key gives a model nothing, and no shared key makes a model's row.
        let userShared = #"{"effortLevel":"high","modelSettings":{"claude-opus-5-5":{}}}"#
        let unset = try #require(pick("claude.effort", model, in: project(user: userShared)))
        #expect(unset.value == nil)
        #expect(unset.layers.isEmpty)
        #expect(unset.inUserFile == true)
        #expect(pick("claude.effort", model, in: project(project: all("high"))) == nil)
        #expect(pick("claude.effort", model, in: project(user: "{}", project: both))?.inUserFile == false)
    }

    @Test func theEffortVariableBeatsTheSharedKey() throws {
        let result = project(user: #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"low"}}"#, project: #"{"effortLevel":"high"}"#)
        let shared = try #require(pick("claude.effortAll", in: result))
        #expect(shared.value == .string("low"))
        #expect(shared.origin == .environment)
    }

    @Test func aMarketplaceTwoFilesNameCountsOnce() throws {
        try expect("claude.marketplaces", user: #"{"extraKnownMarketplaces":{"a":{},"b":{}}}"#,
                   project: #"{"extraKnownMarketplaces":{"b":{},"c":{}}}"#, is: .count(3), from: .project)
    }

    @Test func aServerAnyFileRejectsIsNotApproved() throws {
        let approved = #"{"enabledMcpjsonServers":["a","b"]}"#
        try expect("claude.mcpOn", user: approved, is: .list(["a", "b"]), from: .user)
        let some = project(user: #"{"disabledMcpjsonServers":["a"]}"#, project: approved)
        #expect(pick("claude.mcpOn", in: some)?.value == .list(["b"]))
        #expect(pick("claude.mcpOff", in: some)?.value == .list(["a"]))
        let every = try #require(pick("claude.mcpOn", in: project(user: #"{"disabledMcpjsonServers":["a","b"]}"#,
                                                                  project: approved)))
        #expect(every.value == nil)
        #expect(every.origin == nil)
        #expect(every.layers.map(\.value) == [.list(["a", "b"])])
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"])
    func theOldKeyOrAFalseAttributionTurnsTheTextsOff(id: String) throws {
        let old = #"{"includeCoAuthoredBy":false}"#, new = #"{"includeCoAuthoredBy":true}"#
        try expect(id, user: old, is: .string(""), from: .user)
        try expect(id, user: #"{"attribution":false}"#, is: .string(""), from: .user)
        #expect(pick(id, in: project(user: new))?.value == nil)
        #expect(pick(id, in: project(user: old, project: new))?.value == nil)
        #expect(pick(id, in: project(user: #"{"attribution":true}"#))?.value == nil)
        // Either text, in any file, ends the old key's say over both.
        let either = project(user: old, project: #"{"attribution":{"commit":"x"}}"#)
        #expect(pick("claude.commitTrailer", in: either)?.value == .string("x"))
        #expect(pick("claude.prLine", in: either)?.value == nil)
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"])
    func aTextAnotherKeyTurnsOffNamesThatKey(id: String) {
        func details(_ user: String, _ projectFile: String? = nil) -> [String?]? {
            pick(id, in: project(user: user, project: projectFile))?.layers.map(\.detail)
        }
        #expect(details(#"{"attribution":false}"#) == ["attribution"])
        #expect(details(#"{"includeCoAuthoredBy":false}"#) == ["includeCoAuthoredBy"])
        #expect(details(#"{"attribution":false,"includeCoAuthoredBy":false}"#) == ["attribution"])
        #expect(details(#"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#) == [nil])
        #expect(details("{}", #"{"attribution":false}"#) == ["attribution"])
    }

    @Test(arguments: [
        ("claude.compactOn", "DISABLE_AUTO_COMPACT", #""autoCompactEnabled":true"#, false),
        ("claude.idleCompact", "DISABLE_AUTO_COMPACT", #""idleCompaction":true"#, false),
        ("claude.memory", "CLAUDE_CODE_DISABLE_AUTO_MEMORY", #""autoMemoryEnabled":true"#, false),
        ("claude.fast", "CLAUDE_CODE_DISABLE_FAST_MODE", #""fastMode":true"#, false),
        ("claude.agentView", "CLAUDE_CODE_DISABLE_AGENT_VIEW", #""disableAgentView":false"#, true),
    ])
    func aVariableInAnyFileSettlesTheSwitch(id: String, name: String, setting: String, forced: Bool) throws {
        func variable(_ value: String) -> String { #"{"env":{"\#(name)":"\#(value)"}}"# }
        let found = try #require(pick(id, in: project(user: variable("1"), project: "{\(setting)}")))
        #expect(found.value == .bool(forced))
        #expect(found.origin == .environment)
        #expect(found.layers.map(\.layer) == [.environment, .project])
        #expect(pick(id, in: project(user: variable("maybe"), project: "{\(setting)}"))?.value == .bool(!forced))
        // A file that already holds that value is where it comes from.
        let same = setting.replacingOccurrences(of: "\(!forced)", with: "\(forced)")
        #expect(pick(id, in: project(user: variable("1"), project: "{\(same)}"))?.origin == .project)
    }

    @Test func theMemoryVariableAlsoTurnsMemoryOnAndTheOthersDoNot() {
        let memory = project(user: #"{"autoMemoryEnabled":false,"env":{"CLAUDE_CODE_DISABLE_AUTO_MEMORY":"0"}}"#)
        #expect(pick("claude.memory", in: memory)?.value == .bool(true))
        let compact = project(user: #"{"autoCompactEnabled":false,"env":{"DISABLE_AUTO_COMPACT":"0"}}"#)
        #expect(pick("claude.compactOn", in: compact)?.value == .bool(false))
        #expect(pick("claude.compactOn", in: compact)?.origin == .user)
    }

    @Test func theWindowVariableBeatsTheFilesUnlessClaudeCodeIgnoresIt() {
        func window(_ value: String) -> HarnessReading? {
            pick("claude.compactAt", in: project(user: #"{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"\#(value)"}}"#,
                                                 project: #"{"autoCompactWindow":300000}"#))
        }
        #expect(window("200000")?.value == .int(200_000))
        #expect(window("200000")?.origin == .environment)
        for ignored in ["5000", "many"] {
            #expect(window(ignored)?.value == .int(300_000), "\(ignored)")
            #expect(window(ignored)?.origin == .project, "\(ignored)")
        }
    }
}

// MARK: - Precedence

@Suite struct ClaudeSettingsProjectionPrecedenceTests {
    @Test func eachLayerBeatsTheOneBelow() throws {
        let all = project(user: #"{"model":"user"}"#, project: #"{"model":"project"}"#, local: #"{"model":"local"}"#)
        let model = try #require(pick("claude.model", in: all))
        #expect(model.value == .string("local"))
        #expect(model.origin == .local)
        #expect(model.layers.map(\.layer) == [.local, .project, .user])
        #expect(model.layers.map(\.value) == [.string("local"), .string("project"), .string("user")])

        let noLocal = project(user: #"{"model":"user"}"#, project: #"{"model":"project"}"#)
        #expect(pick("claude.model", in: noLocal)?.origin == .project)
        let onlyUser = project(user: #"{"model":"user"}"#, local: #"{}"#)
        #expect(pick("claude.model", in: onlyUser)?.origin == .user)
        let userAndLocal = project(user: #"{"model":"user"}"#, local: #"{"model":"local"}"#)
        #expect(pick("claude.model", in: userAndLocal)?.layers.map(\.layer) == [.local, .user])
    }

    @Test func anInvalidHigherLayerContributesNothingAndHidesNothing() throws {
        let result = project(user: #"{"model":"user"}"#, project: #"{"model":"project",}"#, local: nil)
        #expect(result.states == ["missing", "invalid", "ok"])
        let model = try #require(pick("claude.model", in: result))
        #expect(model.value == .string("user"))
        #expect(model.layers.map(\.layer) == [.user])
    }

    @Test func anEnvMemberBeatsItsKeyAndNamesItself() throws {
        let result = project(user: #"{"model":"opus","env":{"ANTHROPIC_MODEL":"haiku"}}"#, project: #"{"model":"sonnet"}"#)
        let model = try #require(pick("claude.model", in: result))
        #expect(model.value == .string("haiku"))
        #expect(model.origin == .environment)
        #expect(model.originDetail == "ANTHROPIC_MODEL")
        #expect(model.layers.map(\.layer) == [.environment, .project, .user])
        #expect(model.layers.first?.detail == "ANTHROPIC_MODEL")
        #expect(model.layers.first?.value == .string("haiku"))
        #expect(model.locked == false)

        // an env member in a higher layer beats one in a lower layer
        let twoEnv = project(user: #"{"env":{"ANTHROPIC_MODEL":"user-env"}}"#, project: #"{"env":{"ANTHROPIC_MODEL":"project-env"}}"#)
        #expect(pick("claude.model", in: twoEnv)?.value == .string("project-env"))
    }

    @Test func anEmptyOrWrongTypedEnvMemberDoesNotOverride() throws {
        for env in [#"{"ANTHROPIC_MODEL":""}"#, #"{"ANTHROPIC_MODEL":5}"#, #"{"ANTHROPIC_MODEL":null}"#, #"{"OTHER":"haiku"}"#] {
            let model = try #require(pick("claude.model", in: project(user: #"{"model":"opus","env":\#(env)}"#)))
            #expect(model.value == .string("opus"), "\(env)")
            #expect(model.origin == .user, "\(env)")
            #expect(model.originDetail == nil, "\(env)")
        }
    }

    @Test func theEffortEnvMemberOverridesEveryModelsEffort() throws {
        let result = project(user: #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"max"},"modelSettings":{"claude-opus-5-5":{"effortLevel":"low"},"claude-haiku-5-5":{}}}"#)
        for model in ["claude-opus-5-5", "claude-haiku-5-5"] {
            let effort = try #require(pick("claude.effort", model, in: result))
            #expect(effort.value == .string("max"))
            #expect(effort.origin == .environment)
            #expect(effort.originDetail == "CLAUDE_CODE_EFFORT_LEVEL")
        }
        // the row that has no override is not touched by the member
        #expect(pick("claude.compactAtModel", "claude-opus-5-5", in: result)?.origin == nil)
    }

    @Test(arguments: ["project", "local"]) func autoAndBypassFromAProjectFileAreIgnored(file: String) throws {
        for mode in ["auto", "bypassPermissions"] {
            let doc = #"{"permissions":{"defaultMode":"\#(mode)"}}"#
            let result = file == "project"
                ? project(user: #"{"permissions":{"defaultMode":"plan"}}"#, project: doc)
                : project(user: #"{"permissions":{"defaultMode":"plan"}}"#, local: doc)
            let reading = try #require(pick("claude.mode", in: result))
            #expect(reading.value == .string("plan"), "\(file) \(mode)")
            #expect(reading.origin == .user, "\(file) \(mode)")
            #expect(reading.layers.count == 2)
            #expect(reading.layers.first?.ignored == true)
            #expect(reading.layers.first?.value == .string(mode))
            #expect(reading.layers.last?.ignored == false)
        }
    }

    @Test func anIgnoredModeLeavesTheRowUnsetWhenNothingBelowSetsIt() throws {
        let reading = try #require(pick("claude.mode", in: project(project: #"{"permissions":{"defaultMode":"bypassPermissions"}}"#)))
        #expect(reading.value == nil)
        #expect(reading.origin == nil)
        #expect(reading.layers == [HarnessLayerValue(layer: .project, value: .string("bypassPermissions"), ignored: true)])
    }

    @Test func otherModesFromAProjectFileAndAnyModeFromTheUserFileCount() throws {
        for mode in ["plan", "default", "manual", "acceptEdits", "dontAsk"] {
            let reading = try #require(pick("claude.mode", in: project(user: #"{"permissions":{"defaultMode":"auto"}}"#,
                                                                       project: #"{"permissions":{"defaultMode":"\#(mode)"}}"#)))
            #expect(reading.value == .string(mode), "\(mode)")   // both spellings of ask are read as written
            #expect(reading.origin == .project, "\(mode)")
            #expect(reading.layers.allSatisfy { !$0.ignored }, "\(mode)")
        }
        for mode in ["auto", "bypassPermissions"] {
            let reading = try #require(pick("claude.mode", in: project(user: #"{"permissions":{"defaultMode":"\#(mode)"}}"#)))
            #expect(reading.value == .string(mode))
            #expect(reading.origin == .user)
            #expect(reading.layers.allSatisfy { !$0.ignored })
        }
    }

    @Test func theIgnoredRuleAppliesToTheModeRowAlone() throws {
        let result = project(project: #"{"model":"auto","permissions":{"defaultMode":"acceptEdits"},"effortCap":"auto","maxEffortLevel":"auto"}"#)
        #expect(pick("claude.model", in: result)?.origin == .project)
        #expect(pick("claude.effortCap", in: result)?.origin == .project)
    }

    @Test func autoModeOffIsFoundAtTheTopLevelOrUnderPermissions() throws {
        let top = try #require(pick("claude.autoModeOff", in: project(user: #"{"disableAutoMode":"disable"}"#)))
        #expect(top.value == .string("disable"))
        let nested = try #require(pick("claude.autoModeOff", in: project(user: #"{"permissions":{"disableAutoMode":"disable"}}"#)))
        #expect(nested.value == .string("disable"))
        #expect(nested.origin == .user)
        let split = project(user: #"{"disableAutoMode":"disable"}"#, project: #"{"permissions":{"disableAutoMode":"disable"}}"#)
        #expect(pick("claude.autoModeOff", in: split)?.layers.map(\.layer) == [.project, .user])
        #expect(pick("claude.autoModeOff", in: project(user: #"{"permissions":{}}"#)) == nil)
    }
}

// MARK: - Syntax

@Suite struct ClaudeSettingsProjectionValidityTests {
    @Test(arguments: [
        #"{"model":"opus",}"#, #"{"model":"opus"} x"#, "// c\n{}", "/* c */ {}", #"{"a":-}"#, #"{"a":01}"#, #"{"a":1.}"#,
        #"{"a":.5}"#, #"{"a":+1}"#, #"{"a":1e}"#, #"{"a":NaN}"#, #"{"a":Infinity}"#, #"{'a':1}"#, #"{a:1}"#,
        #"{"a":tru}"#, #"{"a":nul}"#, #"{"a":"\q"}"#, #"{"a":"\u12G4"}"#, #"{"a":"x"#, #"{"a":1"#, #"{"a" 1}"#,
        #"{"a":1 "b":2}"#, #"[1,]"#, "\u{0B}", "\u{A0}", " x ", "{", #"{"a":[}"#, "{\"a\":\"tab\there\"}", "{\"a\":\"line\nbreak\"}",
        #"{"model":"opus"}{"model":"sonnet"}"#,
        // valid JSON that is not an object has no settings in it
        "[]", #""text""#, "3", "true", "null",
    ]) func invalidTextIsInvalidAndReadsNothing(text: String) throws {
        let result = project(user: #"{"model":"user"}"#, project: text)
        #expect(result.states == ["missing", "invalid", "ok"], "\(text)")
        let model = try #require(pick("claude.model", in: result))
        #expect(model.layers.map(\.layer) == [.user], "\(text)")
    }

    @Test(arguments: [
        "{}", " \n\t\r{ }\n", #"{"model":"opus"}"#, #"{"a":[1,-2,0,0.5,-0.5e+3,1E5,2e-2,true,false,null,"x",{},[]]}"#,
        #"{"a":"\" \\ \/ \b \f \n \r \t é 😀"}"#, "{\"a\":\"é ☃ 😀\"}", "\u{FEFF}{\"model\":\"bom\"}",
        #"{"a":1e400,"b":12345678901234567890123}"#,
    ]) func validTextIsOk(text: String) {
        #expect(project(user: text).states == ["missing", "missing", "ok"], "\(text)")
    }

    /// A zero-byte or whitespace-only file is `{}`, in every layer, and never hides a lower layer.
    @Test(arguments: ["", " ", "\n", " \t\r\n \n"])
    func aBlankFileIsOkAndSetsNothingInEveryLayer(text: String) throws {
        let user = project(user: text)
        #expect(user.states == ["missing", "missing", "ok"], "user \(text.debugDescription)")
        #expect(user.readings.allSatisfy { $0.value == nil })

        let lower = #"{"model":"user"}"#
        let projectOnly = project(user: lower, project: text)
        #expect(projectOnly.states == ["missing", "ok", "ok"], "project \(text.debugDescription)")
        let localOnly = project(user: lower, local: text)
        #expect(localOnly.states == ["ok", "missing", "ok"], "local \(text.debugDescription)")
        for result in [projectOnly, localOnly] {
            let model = try #require(pick("claude.model", in: result))
            #expect(model.value == .string("user"))
            #expect(model.layers.map(\.layer) == [.user])
        }
    }

    @Test func aByteOrderMarkDoesNotHideTheValues() throws {
        let result = project(user: "\u{FEFF}{\"model\":\"bom\"}")
        #expect(pick("claude.model", in: result)?.value == .string("bom"))
    }

    @Test func invalidUTF8IsInvalid() {
        var bytes = Array(#"{"model":"a"#.utf8)
        bytes.append(0xFF)
        bytes += Array(#""}"#.utf8)
        let result = ClaudeSettingsProjection.readings(layers: [(.user, Data(bytes))], fileNames: [:])
        #expect(result.states == ["invalid"])
        #expect(result.readings.allSatisfy { $0.value == nil })
    }

    /// The reader and the editor take the same files: nesting past the editor's limit is invalid here, so a
    /// file that reads "ok" is never one every write would refuse as unparsable.
    @Test func nestingIsBoundedAndAnOverlongFileIsUnreadable() {
        func nested(_ levels: Int) -> String {
            #"{"a":"# + String(repeating: "[", count: levels) + String(repeating: "]", count: levels) + "}"
        }
        #expect(project(user: nested(JSONTextEdit.maxDepth)).states[2] == "ok")
        #expect(project(user: nested(JSONTextEdit.maxDepth + 1)).states[2] == "invalid")
        #expect(project(user: nested(300)).states[2] == "invalid")
        for levels in [JSONTextEdit.maxDepth, JSONTextEdit.maxDepth + 1, 100, 256, 257] {
            let text = nested(levels)
            let reads = project(user: text).states[2] == "ok"
            let writes = (try? JSONTextEdit.apply(.set(json: "1"), at: ["k"], to: Data(text.utf8))) != nil
            #expect(reads == writes, "\(levels) levels")
        }

        let edge = Data((#"{"pad":""#.utf8) + [UInt8](repeating: 0x61, count: HarnessContract.maxSnapshotBytes - 10) + (#""}"#.utf8))
        #expect(edge.count <= HarnessContract.maxSnapshotBytes)
        #expect(ClaudeSettingsProjection.readings(layers: [(.user, edge)], fileNames: [:]).states == ["ok"])
        let over = Data(repeating: 0x20, count: HarnessContract.maxSnapshotBytes + 1)
        let result = ClaudeSettingsProjection.readings(layers: [(.user, over)], fileNames: [:])
        #expect(result.states == ["unreadable"])
        #expect(result.readings.allSatisfy { $0.value == nil })
    }

    @Test func statesFollowTheOrderOfTheLayersGiven() {
        let result = ClaudeSettingsProjection.readings(
            layers: [(.user, Data("{}".utf8)), (.project, nil), (.local, Data("{".utf8))], fileNames: [:])
        #expect(result.states == ["ok", "missing", "invalid"])
        #expect(ClaudeSettingsProjection.readings(layers: [], fileNames: [:]).states == [])
    }
}

// MARK: - Secrecy

@Suite struct ClaudeSettingsProjectionSecrecyTests {
    private static let secrets = [
        "FAKE-ENV-SECRET-0001", "FAKE-ENV-SECRET-0002", "FAKE-ENDPOINT-0003", "FAKE-HELPER-0004", "FAKE-STATUS-0005",
        "FAKE-HOOK-0006", "FAKE-UNKNOWN-0007", "FAKE-DEEP-0008", "FAKE-AWS-0009", "FAKE-MEMORY-0010",
        "FAKE-EXCLUDE-0011", "FAKE-AUTORULE-0012", "FAKE-MARKET-0013", "FAKE-NETWORK-0014", "FAKE-HTTPHOOK-0015",
        "FAKE-OTEL-0016", "FAKE-WRONGTYPE-0017",
    ]

    private static let userFile = """
    {
      "model": "opus",
      "env": {
        "ANTHROPIC_API_KEY": "FAKE-ENV-SECRET-0001",
        "AWS_SECRET_ACCESS_KEY": "FAKE-ENV-SECRET-0002",
        "ANTHROPIC_BASE_URL": "https://FAKE-ENDPOINT-0003.invalid",
        "CLAUDE_CODE_USE_BEDROCK": "1",
        "CLAUDE_CODE_SUBAGENT_MODEL": "haiku"
      },
      "apiKeyHelper": "FAKE-HELPER-0004 --print",
      "statusLine": {"type": "command", "command": "FAKE-STATUS-0005"},
      "hooks": {
        "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "FAKE-HOOK-0006 --token x"},
                                                      {"type": "command", "command": "/x/bellhop-hook claude pre"}]}],
        "Stop": [{"hooks": [{"type": "http", "url": "https://FAKE-HTTPHOOK-0015.invalid"}]}]
      },
      "unknownKey": "FAKE-UNKNOWN-0007",
      "nested": {"deep": {"token": "FAKE-DEEP-0008"}},
      "awsAuthRefresh": "FAKE-AWS-0009",
      "autoMemoryDirectory": "/Users/FAKE-MEMORY-0010",
      "claudeMdExcludes": ["FAKE-EXCLUDE-0011"],
      "autoMode": {"environment": ["FAKE-AUTORULE-0012"]},
      "extraKnownMarketplaces": {"FAKE-MARKET-0013": {"source": {"url": "x"}}},
      "sandbox": {"network": {"allowedDomains": ["FAKE-NETWORK-0014"]}},
      "otelHeadersHelper": "FAKE-OTEL-0016",
      "cleanupPeriodDays": {"token": "FAKE-WRONGTYPE-0017"}
    }
    """

    @Test func noValueOutsideTheCatalogReachesTheEncodedSnapshot() throws {
        let text = try encoded(project(user: Self.userFile, project: Self.userFile).readings)
        for secret in Self.secrets {
            #expect(!text.contains(secret), "\(secret)")
        }
        // the names of the members around them are not read either
        for name in ["ANTHROPIC_API_KEY", "AWS_SECRET_ACCESS_KEY", "unknownKey", "awsAuthRefresh", "otelHeadersHelper"] {
            #expect(!text.contains(name), "\(name)")
        }
        // what the catalog names is still there
        #expect(text.contains("opus"))
        #expect(text.contains("haiku"))
    }

    @Test func presenceAndCountRowsCarryNoStringAnywhere() throws {
        let result = project(user: Self.userFile)
        for reading in result.readings {
            let row = try #require(HarnessCatalog.setting(reading.id))
            let values = [reading.value].compactMap { $0 } + reading.layers.map(\.value)
            switch row.read {
            case .presence: #expect(values.allSatisfy { $0 == .present }, "\(row.id)")
            case .count: #expect(values.allSatisfy { if case .count = $0 { return true } else { return false } }, "\(row.id)")
            default: break
            }
        }
        #expect(pick("claude.keyHelper", in: result)?.value == .present)
        #expect(pick("claude.statusLine", in: result)?.value == .present)
        #expect(pick("claude.endpoint", in: result)?.value == .present)
        #expect(pick("claude.bedrock", in: result)?.value == .present)
        #expect(pick("claude.memoryFolder", in: result)?.value == .present)
        #expect(pick("claude.mdExcludes", in: result)?.value == .count(1))
        #expect(pick("claude.marketplaces", in: result)?.value == .count(1))
        #expect(pick("claude.hooks", in: result)?.value == .count(2))
        #expect(pick("claude.subagentModel", in: result)?.value == .string("haiku"))
    }

    @Test func anEnvMemberThatOnlyOverridesCarriesItsValueAndNothingNextToIt() throws {
        let doc = #"{"env":{"ANTHROPIC_MODEL":"haiku","ANTHROPIC_AUTH_TOKEN":"FAKE-ENV-SECRET-0001","ANTHROPIC_BEDROCK_BASE_URL":"FAKE-ENDPOINT-0003"}}"#
        let text = try encoded(project(user: doc).readings)
        #expect(text.contains("haiku"))
        #expect(!text.contains("FAKE-ENV-SECRET-0001"))
        #expect(!text.contains("FAKE-ENDPOINT-0003"))
        #expect(!text.contains("ANTHROPIC_AUTH_TOKEN"))
    }

    @Test func aFileThatIsNotValidContributesNothingAndLeaksNothing() throws {
        let broken = Self.userFile.replacingOccurrences(of: "\"model\": \"opus\",", with: "\"model\": \"opus\",,")
        let result = project(user: broken)
        #expect(result.states == ["missing", "missing", "invalid"])
        let text = try encoded(result.readings)
        for secret in Self.secrets { #expect(!text.contains(secret), "\(secret)") }
        #expect(!text.contains("opus"))
    }

    @Test func aWrongTypedCatalogKeyDoesNotLeakItsContents() throws {
        let doc = #"{"model":{"token":"FAKE-WRONGTYPE-0017"},"permissions":{"allow":[{"rule":"FAKE-WRONGTYPE-0017"}]},"enabledPlugins":{"a@m":"FAKE-WRONGTYPE-0017"}}"#
        let text = try encoded(project(user: doc).readings)
        #expect(!text.contains("FAKE-WRONGTYPE-0017"))
    }

    @Test func theVersionIsAHashAndHoldsNoContent() {
        let version = ClaudeSettingsProjection.version(of: Data(Self.userFile.utf8))
        for secret in Self.secrets { #expect(!version.contains(secret)) }
        #expect(version.count == "sha256:".count + 64)
    }
}

// MARK: - Version

@Suite struct ClaudeSettingsProjectionVersionTests {
    @Test func theSameBytesGiveTheSameVersionAndOneByteMoreOrLessGivesAnother() {
        let a = Data(#"{"model":"opus"}"#.utf8)
        let sameCopy = Data(Array(a))
        #expect(ClaudeSettingsProjection.version(of: a) == ClaudeSettingsProjection.version(of: sameCopy))
        #expect(ClaudeSettingsProjection.version(of: a) != ClaudeSettingsProjection.version(of: Data(#"{"model":"opuz"}"#.utf8)))
        #expect(ClaudeSettingsProjection.version(of: a) != ClaudeSettingsProjection.version(of: a + [0x0A]))
        #expect(ClaudeSettingsProjection.version(of: a) != ClaudeSettingsProjection.version(of: Data()))
    }

    @Test func noFileIsTheEmptyVersionAndAnEmptyFileIsNot() {
        #expect(ClaudeSettingsProjection.version(of: nil) == "")
        #expect(ClaudeSettingsProjection.version(of: Data()) ==
                "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func theVersionIsTheSha256OfTheBytes() {
        #expect(ClaudeSettingsProjection.version(of: Data("abc".utf8)) ==
                "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

// MARK: - Limits

@Suite struct ClaudeSettingsProjectionLimitsTests {
    @Test func aStringIsCutAt512CharactersAndControlCharactersAreRemoved() throws {
        let long = String(repeating: "x", count: 600)
        let doc = #"{"model":"\#(long)","outputStyle":"a\u0007b\u001b[31mc d\ne","agent":"ok"}"#
        let result = project(user: doc)
        #expect(pick("claude.model", in: result)?.value == .string(String(repeating: "x", count: 512)))
        #expect(pick("claude.outputStyle", in: result)?.value == .string("ab[31mcde"))
        #expect(pick("claude.startAgent", in: result)?.value == .string("ok"))
    }

    @Test func aListIsCutAt500ItemsAndItsStringsAreCleaned() throws {
        let items = (0..<600).map { "\"rule-\($0)\"" }.joined(separator: ",")
        let result = project(user: #"{"permissions":{"allow":[\#(items)],"deny":["a\u0000b"]}}"#)
        guard case .list(let allow)? = pick("claude.allow", in: result)?.value else {
            Issue.record("allow is not a list")
            return
        }
        #expect(allow.count == 500)
        #expect(allow.first == "rule-0")
        #expect(allow.last == "rule-499")
        #expect(pick("claude.deny", in: result)?.value == .list(["ab"]))
    }

    /// A member is the user's when the user's file has its table, whether or not it sets the row's own value;
    /// a member that only a project or local file has is not.
    @Test func aMemberIsMarkedWhenTheUserFileHoldsIt() throws {
        let result = project(
            user: #"{"modelSettings":{"claude-mine":{"autoCompactWindow":100000},"claude-both":{"effortLevel":"low"}}}"#,
            project: #"{"modelSettings":{"claude-theirs":{"effortLevel":"high"},"claude-both":{"effortLevel":"high"}}}"#,
            local: #"{"modelSettings":{"claude-local":{}}}"#)
        func held(_ name: String, _ id: String = "claude.effort") -> Bool? { pick(id, name, in: result)?.inUserFile }
        #expect(held("claude-mine") == true, "a sibling key only")
        #expect(pick("claude.effort", "claude-mine", in: result)?.value == nil)
        #expect(held("claude-mine", "claude.compactAtModel") == true)
        #expect(held("claude-both") == true)
        #expect(held("claude-theirs") == false)
        #expect(held("claude-local") == false)
        #expect(pick("claude.model", in: result)?.inUserFile == nil)
        // No user file at all, or an invalid one: nothing is held.
        for user in [nil, "{"] {
            let other = project(user: user, project: #"{"modelSettings":{"claude-theirs":{}}}"#)
            #expect(pick("claude.effort", "claude-theirs", in: other)?.inUserFile == false)
        }
    }

    /// Cleaning keeps a zero-width space, so such a key reads like a model ID; the writer refuses it, so the
    /// reader must not say the user's file holds it.
    @Test(arguments: ["claude-opus-4\u{200B}", "claude\u{200B}-opus-4", "claude opus", "claude-\u{E9}", "-claude"])
    func aMemberNameTheWriterWouldRefuseIsNotHeld(name: String) throws {
        let result = project(user: #"{"modelSettings":{"\#(name)":{"effortLevel":"low"},"claude-ok":{"effortLevel":"low"}}}"#)
        #expect(pick("claude.effort", name, in: result)?.inUserFile == false, "\(name.debugDescription)")
        #expect(pick("claude.compactAtModel", name, in: result)?.inUserFile == false)
        #expect(pick("claude.effort", "claude-ok", in: result)?.inUserFile == true)
    }

    /// `JSONDecoder` keeps one of two equal keys, so the member reads, but the editor refuses a file in
    /// which the path repeats a key; the reader says the member is not held. Only the row whose own path
    /// repeats is affected, and spellings that unescape to the same key count as one key.
    @Test(arguments: [
        #"{"modelSettings":{"claude-a":{"effortLevel":"low"},"claude-a":{"effortLevel":"high"},"claude-b":{"effortLevel":"low"}}}"#,
        #"{"modelSettings":{"claude-a":{"effortLevel":"low"},"claude\u002da":{"effortLevel":"high"},"claude-b":{"effortLevel":"low"}}}"#,
        #"{"modelSettings":{"claude-a":{"x":1},"claude-a":{},"claude-b":{"effortLevel":"low"}}}"#,
    ]) func aMemberThatAppearsTwiceIsNotHeld(text: String) throws {
        let result = project(user: text)
        for id in ["claude.effort", "claude.compactAtModel"] {
            #expect(pick(id, "claude-a", in: result)?.inUserFile == false, "\(id) \(text)")
            #expect(pick(id, "claude-b", in: result)?.inUserFile == true, "\(id) \(text)")
        }
    }

    @Test func aRepeatedKeyUnderAMemberOnlyAffectsTheRowThatEditsIt() throws {
        let result = project(user: #"{"modelSettings":{"claude-a":{"effortLevel":"low","effortLevel":"high","autoCompactWindow":5}}}"#)
        #expect(pick("claude.effort", "claude-a", in: result)?.inUserFile == false)
        #expect(pick("claude.compactAtModel", "claude-a", in: result)?.inUserFile == true)
    }

    /// A repeat elsewhere in the file, or in a project file the editor never writes, changes nothing.
    @Test func aRepeatedKeyElsewhereDoesNotUnholdAMember() throws {
        let repeated = #"{"modelSettings":{"claude-a":{"effortLevel":"low"}},"env":{"A":"1","A":"2"},"model":"a","model":"b"}"#
        #expect(pick("claude.effort", "claude-a", in: project(user: repeated))?.inUserFile == true)
        let dup = #"{"modelSettings":{"claude-a":{"effortLevel":"low"},"claude-a":{}}}"#
        let other = project(user: #"{"modelSettings":{"claude-a":{"effortLevel":"low"}}}"#, project: dup)
        #expect(pick("claude.effort", "claude-a", in: other)?.inUserFile == true)
    }

    /// The reader's one pass names the members the editor would refuse for a repeated key, and no others.
    @Test(arguments: [
        #"{"modelSettings":{"claude-a":{"effortLevel":"low"},"claude-a":{},"claude-b":{"effortLevel":"low"}}}"#,
        #"{"modelSettings":{"claude-a":{"effortLevel":"low"},"claude\u002da":{}}}"#,
        #"{"modelSettings":{"claude-a":{"effortLevel":"low","effortLevel":"high"},"claude-b":{"autoCompactWindow":1}}}"#,
        #"{"modelSettings":{"claude-a":{"effortLevel":"low"}},"modelSettings":{"claude-b":{}}}"#,
        #"{"modelSettings":{"claude-a":{"x":{"effortLevel":1,"effortLevel":2}},"claude-b":{"effortLevel":"low"}}}"#,
        #"{"modelSettings":{"claude-a":{"effortLevel":"low"},"claude-b":{"effortLevel":"low"}},"env":{"A":1,"A":2}}"#,
        #"{"modelSettings":{"claude-a":[1],"claude-b":{"effortLevel":{"y":1,"y":2}}}}"#,
    ]) func theOnePassAgreesWithTheEditor(text: String) throws {
        let data = Data(text.utf8)
        let rows: [JSONTextEdit.MemberRow] = [(["modelSettings"], ["effortLevel"]), (["modelSettings"], ["autoCompactWindow"])]
        let found = try #require(JSONTextEdit.repeatedMembers(in: data, rows: rows))
        for (row, repeated) in zip(rows, found) {
            for member in ["claude-a", "claude-b"] {
                var refused = false
                do { _ = try JSONTextEdit.apply(.remove, at: row.table + [member] + row.suffix, to: data) }
                catch JSONTextEdit.Failure.duplicateKey { refused = true }
                catch {}
                #expect(refused == (repeated.everyMember || repeated.members.contains(member)),
                        "\(member) \(row.suffix) \(text)")
            }
        }
        #expect(JSONTextEdit.repeatedMembers(in: Data("[".utf8), rows: rows) == nil)
    }

    /// A user file at the size limit is parsed once for all its members and rows, however many members it has.
    @Test func aLargeFileWithManyMembersIsWalkedOnce() throws {
        let filler = String(repeating: "x", count: 1_800)
        var members = (0..<500).map { #""claude-m\#($0)":{"effortLevel":"low","note":"\#(filler)"}"# }
        members.append(#""claude-m499":{"effortLevel":"high"}"#)
        let text = #"{"modelSettings":{\#(members.joined(separator: ","))}}"#
        #expect(text.utf8.count > 900_000 && text.utf8.count <= HarnessContract.maxSnapshotBytes)

        var calls = 0
        let result = ClaudeSettingsProjection.readings(
            layers: [(.local, nil), (.project, nil), (.user, Data(text.utf8))], fileNames: [:],
            repeats: { data, rows in
                calls += 1
                return JSONTextEdit.repeatedMembers(in: data, rows: rows)
            })
        #expect(result.states == ["missing", "missing", "ok"])
        #expect(calls == 1)
        #expect(pick("claude.effort", "claude-m0", in: result)?.inUserFile == true)
        #expect(pick("claude.effort", "claude-m499", in: result)?.inUserFile == false)
        #expect(pick("claude.compactAtModel", "claude-m499", in: result)?.inUserFile == false)
    }

    @Test func theFileIsNotWalkedWhenItHasNoMembersOrIsNotTheUsersOwn() {
        var calls = 0
        let count: ClaudeSettingsProjection.RepeatFinder = { data, rows in
            calls += 1
            return JSONTextEdit.repeatedMembers(in: data, rows: rows)
        }
        _ = ClaudeSettingsProjection.readings(layers: [(.user, Data(#"{"model":"opus"}"#.utf8))], fileNames: [:], repeats: count)
        let held = #"{"modelSettings":{"claude-a":{}}}"#
        _ = ClaudeSettingsProjection.readings(
            layers: [(.local, Data(held.utf8)), (.project, Data(held.utf8)), (.user, nil)], fileNames: [:], repeats: count)
        #expect(calls == 0)
    }

    /// A byte-order mark with nothing but whitespace after it is `{}` for the reader as for the editor.
    @Test(arguments: ["\u{FEFF}", "\u{FEFF} ", "\u{FEFF}\n\t\r ", "\u{FEFF}{}"])
    func aByteOrderMarkAndWhitespaceIsAnEmptyDocumentInEveryLayer(text: String) {
        let user = project(user: text)
        #expect(user.states == ["missing", "missing", "ok"], "user \(text.debugDescription)")
        #expect(project(user: #"{"model":"user"}"#, project: text).states == ["missing", "ok", "ok"])
        #expect(project(user: #"{"model":"user"}"#, local: text).states == ["ok", "missing", "ok"])
    }

    @Test(arguments: ["\u{FEFF}x", "\u{FEFF}\u{FEFF}", "\u{FEFF}[]", " \u{FEFF}"])
    func aByteOrderMarkBeforeAnythingElseIsStillChecked(text: String) {
        let states = project(user: text).states
        #expect(states == ["missing", "missing", "invalid"], "\(text.debugDescription)")
    }

    /// The editor matches a file's raw keys, so a member whose name cleaning would alter is not offered:
    /// a write named after the cleaned name would create a second member beside the real one.
    @Test func aModelIDThatCleaningWouldAlterIsNotAnInstance() throws {
        let result = project(user: #"{"modelSettings":{"claude-a\u0007b":{"effortLevel":"low"},"claude-opus-4\u2028":{},"claude-ok":{"effortLevel":"high"}}}"#)
        #expect(result.readings.filter { $0.id == "claude.effort" }.map(\.instance) == ["claude-ok"])
        #expect(result.readings.filter { $0.id == "claude.compactAtModel" }.map(\.instance) == ["claude-ok"])
        let longKey = "claude-" + String(repeating: "x", count: 600)
        let long = project(user: #"{"modelSettings":{"\#(longKey)":{"effortLevel":"low"}}}"#)
        #expect(long.readings.filter { $0.id == "claude.effort" }.isEmpty)
    }
}

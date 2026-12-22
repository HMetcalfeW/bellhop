import Testing
@testable import Bellhop
@testable import BellhopSupport

private func reading(_ id: String, _ value: HarnessValue?, instance: String? = nil, origin: HarnessLayer = .user,
                     layers: [HarnessLayerValue]? = nil, locked: Bool = false,
                     inUserFile: Bool? = nil) -> HarnessReading {
    HarnessReading(id: id, instance: instance, value: value, origin: value == nil ? nil : origin,
                   layers: layers ?? value.map { [HarnessLayerValue(layer: origin, value: $0)] } ?? [],
                   locked: locked, inUserFile: inUserFile ?? (instance == nil ? nil : true))
}

private func text(_ id: String, _ raw: String, origin: HarnessLayer = .user) -> HarnessReading {
    reading(id, .string(raw), origin: origin)
}

/// A project or local value over a different one in the user's own file.
private func overridden(_ id: String, _ value: String, saved: String,
                        by layer: HarnessLayer = .project) -> HarnessReading {
    reading(id, .string(value), origin: layer, layers: [
        HarnessLayerValue(layer: layer, value: .string(value)),
        HarnessLayerValue(layer: .user, value: .string(saved)),
    ])
}

private func snap(_ harness: AgentHarness, _ readings: [HarnessReading] = [], blind: [String] = [],
                  requirements: HarnessRequirements? = nil) -> HarnessSnapshot {
    HarnessSnapshot(harness: harness, version: "sha256:t", readings: readings, requirements: requirements, blind: blind)
}

private func explanation(_ id: String) -> String? { HarnessCatalog.setting(id)?.explanation }

private func homeRow(_ topic: AgentsTopic, _ harness: AgentHarness, _ readings: [HarnessReading] = [],
                     folder: String? = nil) -> AgentHomeRow? {
    AgentTopics.home(harness, snap(harness, readings), folder: folder).rows.first { $0.topic == topic }
}

private func page(_ topic: AgentsTopic, _ harness: AgentHarness, _ readings: [HarnessReading] = [],
                  folder: String? = nil, writable: Bool = true) -> AgentTopicPage {
    AgentTopics.page(topic, harness: harness, snapshot: snap(harness, readings), folder: folder,
                     writable: writable, saving: nil)
}

private func detail(_ id: String, _ instance: String? = nil, _ readings: [HarnessReading] = [],
                    harness: AgentHarness? = nil, folder: String? = nil, writable: Bool = true) -> AgentDetailPage? {
    let harness = harness ?? (id.hasPrefix("codex.") ? .codex : .claude)
    return AgentTopics.detail(HarnessRowID(id, instance), harness: harness, snapshot: snap(harness, readings),
                              folder: folder, writable: writable, saving: nil)
}

/// A value for `setting` as a projection would report it, for a member when the row is per model.
private func configured(_ setting: HarnessSetting) -> HarnessReading {
    reading(setting.id, .string("x"), instance: setting.path.contains(.each) ? "claude-fable-5-2" : nil)
}

private let cantTell = "Bellhop can’t tell when this agent will ask."
private let claudeSource = "Managed settings, your shell environment or a --settings flag can override these "
    + "values. Bellhop can’t see them."
private let codexSource = "Codex reports these settings, including project and managed settings."
private let codexUnasked = "Bellhop can’t see project or managed settings yet."
private let ruleLists: Set<String> = ["claude.allow", "claude.ask", "claude.deny"]
private let topicCases: [(AgentHarness, AgentsTopic)] = AgentHarness.allCases.flatMap { harness in
    AgentsTopic.allCases.filter { $0 != .more }.map { (harness, $0) }
}

// MARK: - Home

@Suite struct AgentTopicsHomeTests {
    @Test func theHomeListsSixTopicsInOrder() {
        for harness in AgentHarness.allCases {
            let rows = AgentTopics.home(harness, snap(harness), folder: nil).rows
            #expect(rows.map(\.topic) == [.permissions, .model, .context, .subagents, .tools, .more])
            #expect(rows.map(\.title) == ["Permissions", "Model & effort", "Context & memory", "Subagents",
                                          "Tools & plugins", "More settings"])
        }
    }

    @Test(arguments: [
        ("plan", "Plan", "Claude can explore and plan before making changes."),
        ("default", "Manual", "Claude asks before actions that need your approval."),
        ("manual", "Manual", "Claude asks before actions that need your approval."),
        ("acceptEdits", "Accept edits", "Claude can edit files without asking. Rules can still restrict edits."),
        ("auto", "Auto", "Claude reviews actions automatically and may still ask you."),
    ])
    func eachClaudeModeHasItsNameAndSentence(raw: String, name: String, sentence: String) {
        let row = homeRow(.permissions, .claude, [text("claude.mode", raw)])
        #expect(row?.value == name)
        #expect(row?.sentence == sentence)
        #expect(row?.warnings == [])
    }

    @Test(arguments: [
        ("dontAsk", "Claude declines actions that would need approval without asking you."),
        ("bypassPermissions", "Claude skips permission prompts and can act without your approval."),
    ])
    func aNoPromptClaudeModeShowsItsWarningInPlaceOfTheName(raw: String, sentence: String) {
        let row = homeRow(.permissions, .claude, [text("claude.mode", raw)])
        #expect(row?.warnings == [.promptsOff])
        #expect(row?.value == "")
        #expect(row?.sentence == sentence)
    }

    @Test(arguments: [
        ("on-request", "On request", "Codex can request approval when it needs more access."),
        ("untrusted", "Untrusted only", "Codex asks before running commands it doesn’t classify as trusted."),
        ("granular", "Custom", "Your approval rules determine when Codex asks."),
    ])
    func eachCodexApprovalHasItsNameAndSentence(raw: String, name: String, sentence: String) {
        let row = homeRow(.permissions, .codex, [text("codex.approval", raw)])
        #expect(row?.value == name)
        #expect(row?.sentence == sentence)
        #expect(row?.warnings == [])
    }

    @Test(arguments: [HarnessValue?.none, .string("delegate"), .string(""), .bool(true), .present])
    func aMissingOrUnfamiliarModeNeverReadsManual(value: HarnessValue?) {
        let cases: [(AgentHarness, String)] = [(.claude, "claude.mode"), (.codex, "codex.approval")]
        for (harness, id) in cases {
            let row = homeRow(.permissions, harness, value.map { [reading(id, $0)] } ?? [])
            #expect(row?.value == "", "no name is shown")
            #expect(row?.sentence == cantTell)
            #expect(row?.sentence?.contains("Manual") == false)
        }
    }

    @Test func noWarningOneAndTwo() {
        let quiet = homeRow(.permissions, .codex, [text("codex.approval", "on-request"),
                                                   text("codex.sandbox", "workspace-write")])
        #expect(quiet?.warnings == [])
        #expect(quiet?.value == "On request")

        let never = homeRow(.permissions, .codex, [text("codex.approval", "never")])
        #expect(never?.warnings == [.promptsOff])
        #expect(never?.sentence == "Codex won’t ask for approval.")

        for access in [text("codex.sandbox", "danger-full-access"), text("codex.profile", ":danger-full-access")] {
            let open = homeRow(.permissions, .codex, [text("codex.approval", "on-request"), access])
            #expect(open?.warnings == [.fullAccess])
            #expect(open?.value == "")
            #expect(open?.sentence
                == "Codex can request approval when it needs more access. Commands run without a sandbox.")

            let both = homeRow(.permissions, .codex, [access, text("codex.approval", "never")])
            #expect(both?.warnings == [.promptsOff, .fullAccess])
            #expect(both?.sentence == "Codex won’t ask for approval. Its commands run without a sandbox.")

            let unknown = homeRow(.permissions, .codex, [access])
            #expect(unknown?.sentence == cantTell + " Commands run without a sandbox.")
        }
    }

    @Test func aCautionAddsNoDot() {
        let row = homeRow(.permissions, .claude, [
            text("claude.mode", "plan"),
            reading("claude.hooksOff", .bool(true)),
            reading("claude.warningHidden", .bool(true)),
        ])
        #expect(row?.warnings == [])
        #expect(row?.value == "Plan")
    }

    @Test func theModelValueIsTheModelRowsOwn() {
        let set = homeRow(.model, .claude, [text("claude.model", "claude-fable-5-2")])
        #expect(set?.value == "Fable 5.2")
        #expect(set?.valueIsFallback == false)
        let unset = homeRow(.model, .claude)
        #expect(unset?.value == "Default")
        #expect(unset?.valueIsFallback == true)
    }

    @Test func aProjectModelOverTheUsersSaysSo() {
        for layer in [HarnessLayer.project, .local] {
            let row = homeRow(.model, .claude, [
                overridden("claude.model", "sonnet", saved: "fable", by: layer),
                reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
            ])
            #expect(row?.value == "Sonnet")
            #expect(row?.sentence == "Your default is Fable. Changing it won’t affect this project.")
        }
    }

    @Test func aProjectModelThatOverridesNothingSaidMakesNoSuchClaim() {
        let same = homeRow(.model, .claude, [overridden("claude.model", "fable", saved: "fable")])
        #expect(same?.sentence == explanation("claude.model"))
        let noUserValue = homeRow(.model, .claude, [text("claude.model", "sonnet", origin: .project)])
        #expect(noUserValue?.sentence == explanation("claude.model"))
        let user = homeRow(.model, .claude, [text("claude.model", "sonnet")])
        #expect(user?.sentence == explanation("claude.model"))
    }

    @Test func theFirstTwoPerModelEffortsAreNamed() {
        let row = homeRow(.model, .claude, [
            reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
            reading("claude.effort", .string("xhigh"), instance: "claude-opus-5-5"),
            reading("claude.effort", .string("low"), instance: "claude-haiku-5-5"),
            text("claude.effortAll", "medium", origin: .project),
        ])
        #expect(row?.sentence == "Fable 5.2 uses High effort. Opus 5.5 uses Extra high effort.")
    }

    @Test func claudesSharedEffortInTheUsersFileIsNotClaimed() {
        let row = homeRow(.model, .claude, [text("claude.effortAll", "high")])
        #expect(row?.sentence == explanation("claude.model"))
        #expect(row?.sentence?.contains("New sessions use") == false)
    }

    @Test(arguments: [HarnessLayer.project, .local])
    func claudesSharedEffortFromAProjectIsClaimed(layer: HarnessLayer) {
        let row = homeRow(.model, .claude, [text("claude.effortAll", "high", origin: layer)])
        #expect(row?.sentence == "New sessions use High effort.")
    }

    @Test func codexsEffortIsClaimedAndUnsetIsNot() {
        #expect(homeRow(.model, .codex, [text("codex.effort", "high")])?.sentence == "New sessions use High effort.")
        #expect(homeRow(.model, .codex)?.sentence == explanation("codex.model"))
        #expect(homeRow(.model, .claude)?.sentence == explanation("claude.model"))
    }

    @Test(arguments: [
        (true, true, "Auto-compact and memory on"),
        (true, false, "Auto-compact on, memory off"),
        (false, true, "Auto-compact off, memory on"),
        (false, false, "Auto-compact and memory off"),
    ])
    func claudesContextNamesBothSwitches(compact: Bool, memory: Bool, value: String) {
        let row = homeRow(.context, .claude, [reading("claude.compactOn", .bool(compact)),
                                              reading("claude.memory", .bool(memory))])
        #expect(row?.value == value)
        #expect(row?.valueIsFallback == false)
    }

    @Test func claudesContextFromDefaultsAloneIsAFallback() {
        let row = homeRow(.context, .claude)
        #expect(row?.value == "Auto-compact and memory on")
        #expect(row?.valueIsFallback == true)
        #expect(homeRow(.context, .claude, [reading("claude.memory", .bool(false))])?.valueIsFallback == false)
    }

    @Test func codexsContextSaysTheTokenCountOrNothing() {
        let set = homeRow(.context, .codex, [reading("codex.compactAt", .int(200_000))])
        #expect(set?.value == "Compact at 200,000 tokens")
        #expect(homeRow(.context, .codex)?.value == "")
    }

    @Test func subagentsSayTheModelOrThatItFollowsTheSession() {
        for harness in AgentHarness.allCases {
            let unset = homeRow(.subagents, harness)
            #expect(unset?.value == "Same model as session")
            #expect(unset?.valueIsFallback == true)
        }
        let set = homeRow(.subagents, .claude, [text("claude.subagentModel", "claude-haiku-5-5")])
        #expect(set?.value == "Haiku 5.5")
        #expect(set?.valueIsFallback == false)
    }

    @Test func codexsSubagentsTurnedOffSayOff() {
        let model = text("codex.subagentModel", "gpt-6.2-sol")
        let off = homeRow(.subagents, .codex, [reading("codex.agentsOn", .bool(false)), model])
        #expect(off?.value == "Off")
        let on = homeRow(.subagents, .codex, [reading("codex.agentsOn", .bool(true)), model])
        #expect(on?.value == "gpt-6.2-sol")
    }

    @Test(arguments: [
        (["on:a", "on:b", "off:c"], 3, "2 plugins on · 3 hooks"),
        (["on:a"], 1, "1 plugin on · 1 hook"),
        (["off:a"], 2, "2 hooks"),
        (["on:a", "on:b"], 0, "2 plugins on"),
        ([], 0, ""),
    ])
    func claudesToolsCountPluginsAndHooks(plugins: [String], hooks: Int, value: String) {
        let row = homeRow(.tools, .claude, [reading("claude.plugins", .list(plugins)),
                                            reading("claude.hooks", .count(hooks))])
        #expect(row?.value == value)
    }

    @Test(arguments: [("cached", "Cached web search"), ("live", "Live web search"), ("disabled", "Web search off")])
    func codexsToolsSayWhatWebSearchIs(raw: String, value: String) {
        #expect(homeRow(.tools, .codex, [text("codex.web", raw)])?.value == value)
    }

    @Test func unsetToolsSayNothing() {
        #expect(homeRow(.tools, .codex)?.value == "")
        #expect(homeRow(.tools, .claude)?.value == "")
    }

    @Test func moreSettingsNamesItsFourTopics() {
        for harness in AgentHarness.allCases {
            #expect(homeRow(.more, harness)?.value == "Git, notifications, privacy, provider")
        }
    }

    @Test(arguments: [HarnessLayer.project, .local])
    func aProjectOrLocalValueMarksItsTopicOnly(layer: HarnessLayer) {
        let rows = AgentTopics.home(.claude, snap(.claude, [text("claude.model", "sonnet", origin: layer)]),
                                    folder: "~/work/site").rows
        #expect(rows.filter(\.projectOverride).map(\.topic) == [.model])
    }

    @Test(arguments: [HarnessLayer.user, .managed])
    func aUserOrManagedValueMarksNothing(layer: HarnessLayer) {
        let rows = AgentTopics.home(.claude, snap(.claude, [text("claude.model", "sonnet", origin: layer)]),
                                    folder: "~/work/site").rows
        #expect(rows.allSatisfy { !$0.projectOverride })
    }

    @Test(arguments: ["claude.commitTrailer", "claude.notify", "claude.retention", "claude.endpoint"])
    func moreSettingsIsMarkedForAnyOfItsFourGroups(id: String) {
        let row = homeRow(.more, .claude, [reading(id, .bool(false), origin: .project)])
        #expect(row?.projectOverride == true)
    }

    @Test func theSourceNoteSaysWhatEachReadCanSee() {
        let cases: [(AgentHarness, [String], String)] = [
            (.claude, ["managed"], claudeSource),
            (.codex, [], codexSource),
            (.codex, ["managed"], codexUnasked),
        ]
        for (harness, blind, note) in cases {
            let snapshot = snap(harness, blind: blind)
            #expect(AgentTopics.home(harness, snapshot, folder: nil).note == note)
            #expect(AgentTopics.home(harness, snapshot, folder: "~/work/site").note
                == "Changes go to your own settings. " + note)
        }
    }
}

// MARK: - Topic

@Suite struct AgentTopicsTopicTests {
    /// Catalog order, with each id once however many members it has.
    private func ids(_ rows: [AgentTopicRow]) -> [String] {
        rows.map(\.row.id.setting).filter { $0 != "claude.rules" && $0 != "claude.provider" }
            .reduce(into: []) { out, id in if out.last != id { out.append(id) } }
    }

    @Test(arguments: topicCases)
    func shownAndFoldedRowsPartitionTheGroupInCatalogOrder(harness: AgentHarness, topic: AgentsTopic) throws {
        let group = try #require(topic.group)
        let settings = HarnessCatalog.settings(harness, group)
        let catalogIDs = settings.map(\.id).filter { !ruleLists.contains($0) }
        let everySecond = settings.enumerated().filter { $0.offset % 2 == 0 }.map { configured($0.element) }
        for readings in [[], settings.map(configured), everySecond] {
            let built = page(topic, harness, readings)
            let shown = ids(built.rows), folded = ids(built.folded)
            #expect(Set(shown).isDisjoint(with: folded))
            #expect(shown == catalogIDs.filter(shown.contains))
            #expect(folded == catalogIDs.filter(folded.contains))
            #expect(Set(shown).union(folded) == Set(catalogIDs))
        }
    }

    @Test(arguments: HarnessCatalog.all.map(\.id))
    func aConfiguredSettingIsNeverFolded(id: String) throws {
        let setting = try #require(HarnessCatalog.setting(id))
        let topic = try #require(AgentTopics.topic(of: HarnessRowID(id)))
        let built = page(topic, setting.harness, [configured(setting)])
        let rowID = ruleLists.contains(id) ? "claude.rules" : id
        #expect(built.rows.contains { $0.row.id.setting == rowID })
        #expect(!built.folded.contains { $0.row.id.setting == rowID })
    }

    @Test func aValueOnlyAnIgnoredLayerSetsIsShown() {
        let ignored = reading("claude.blockReads", nil,
                              layers: [HarnessLayerValue(layer: .project, value: .bool(true), ignored: true)])
        #expect(page(.permissions, .claude, [ignored]).rows.contains { $0.row.id.setting == "claude.blockReads" })
        #expect(page(.permissions, .claude).folded.contains { $0.row.id.setting == "claude.blockReads" })
    }

    @Test func everyEssentialSettingExistsAndIsShownWhenUnset() throws {
        #expect(AgentTopics.essentialIDs.count == 15)
        for id in AgentTopics.essentialIDs {
            let setting = try #require(HarnessCatalog.setting(id), "\(id) is not in the catalog")
            let topic = try #require(AgentTopics.topic(of: HarnessRowID(id)))
            #expect(page(topic, setting.harness).rows.contains { $0.row.id.setting == id }, "\(id) folded")
        }
    }

    @Test func anUnsetClaudeModeIsShownAndNamesNoMode() throws {
        let built = page(.permissions, .claude)
        let mode = try #require(built.rows.first { $0.row.id == HarnessRowID("claude.mode") })
        #expect(!built.folded.contains { $0.row.id == HarnessRowID("claude.mode") })
        #expect(mode.row.value == "Default")
        #expect(mode.row.fullValue == "Default")
        #expect(mode.row.valueIsUnset)
        #expect(!mode.row.value.contains("Manual"))
        #expect(!mode.row.fullValue.contains("Manual"))
    }

    @Test func anEditableSettingIsShownWhenUnset() throws {
        let editable = HarnessCatalog.all.filter { $0.write != nil && !$0.path.contains(.each) }
        #expect(!editable.isEmpty)
        for setting in editable {
            let topic = try #require(AgentTopics.topic(of: HarnessRowID(setting.id)))
            #expect(page(topic, setting.harness).rows.contains { $0.row.id.setting == setting.id },
                    "\(setting.id) folded")
        }
    }

    @Test func aPerModelSettingWithNoMemberFoldsAndTheEffortPlaceholderDoesNot() {
        #expect(page(.context, .claude).folded.contains { $0.row.id == HarnessRowID("claude.compactAtModel") })
        #expect(page(.tools, .codex).folded.contains { $0.row.id == HarnessRowID("codex.mcp") })
        #expect(page(.model, .claude).rows.contains { $0.row.id == HarnessRowID("claude.effort") })
    }

    @Test func aSettingWithNoRowWhileUnsetGetsOneFromTheCatalog() throws {
        let hidden = HarnessCatalog.all.filter { !$0.shownWhenUnset }
        #expect(!hidden.isEmpty)
        for setting in hidden {
            let topic = try #require(AgentTopics.topic(of: HarnessRowID(setting.id)))
            let built = page(topic, setting.harness)
            let found = try #require((built.rows + built.folded).first { $0.row.id == HarnessRowID(setting.id) },
                                     "\(setting.id) has no row")
            #expect(found.row.label == setting.label)
            #expect(found.row.valueIsUnset)
            #expect(found.row.control == nil)
            #expect(found.detail == HarnessRowID(setting.id))
            #expect(found.explanation == setting.explanation)
        }
    }

    @Test func everyRowThatNamesADetailHasOne() {
        for (harness, topic) in topicCases {
            let built = page(topic, harness)
            for id in (built.rows + built.folded).compactMap(\.detail) {
                #expect(detail(id.setting, id.instance, harness: harness) != nil, "\(id.setting)")
            }
        }
    }

    @Test func theRulesAndFixedProviderRowsOpenNothing() throws {
        let rules = try #require(page(.permissions, .claude).rows.first { $0.row.id.setting == "claude.rules" })
        #expect(rules.detail == nil)
        #expect(rules.keyAction == nil)
        #expect(rules.explanation == "Open sessions pick up rule changes at once.")
        let provider = try #require(page(.provider, .claude).rows.first)
        #expect(provider.row.id == HarnessRowID("claude.provider"))
        #expect(provider.detail == nil)
        #expect(provider.keyAction == nil)
        #expect(provider.explanation == nil)
    }

    private func row(_ id: String, _ topic: AgentsTopic, _ readings: [HarnessReading] = [],
                     writable: Bool = true) -> AgentTopicRow? {
        let built = page(topic, id.hasPrefix("codex.") ? .codex : .claude, readings, writable: writable)
        return (built.rows + built.folded).first { $0.row.id.setting == id }
    }

    @Test func aSwitchsKeyRowIsTheSwitchAndAnyOtherRowsIsItsPage() {
        #expect(row("claude.fast", .model)?.keyAction == .toggle(HarnessRowID("claude.fast")))
        #expect(row("claude.fast", .model)?.detail == HarnessRowID("claude.fast"))
        #expect(row("claude.model", .model)?.keyAction == .open(HarnessRowID("claude.model")))
        #expect(row("claude.effortCap", .model)?.keyAction == .open(HarnessRowID("claude.effortCap")))
        #expect(row("claude.sandbox", .permissions)?.keyAction == .open(HarnessRowID("claude.sandbox")))
    }

    @Test func aSwitchThatCannotBeTurnedOpensItsPageInstead() {
        #expect(row("claude.fast", .model, writable: false)?.keyAction == .open(HarnessRowID("claude.fast")))
        let locked = reading("claude.fast", .bool(true), origin: .managed, locked: true)
        #expect(row("claude.fast", .model, [locked])?.keyAction == .open(HarnessRowID("claude.fast")))
    }

    @Test func aRowCarriesItsCatalogExplanation() {
        #expect(row("claude.model", .model)?.explanation == explanation("claude.model"))
        #expect(row("codex.profile", .permissions)?.explanation == explanation("codex.profile"))
        let sandboxed = row("codex.profile", .permissions, [text("codex.sandbox", "read-only")])
        #expect(sandboxed?.explanation == "Codex ignores the permission profile wherever Sandbox is set.")
    }

    @Test func theMetaLineNamesTheAgentAndTheFolder() {
        let defaults = page(.model, .claude)
        #expect(defaults.meta == "Claude Code · Your defaults")
        #expect(defaults.metaNote == nil)
        let folder = page(.model, .codex, folder: "~/work/site")
        #expect(folder.meta == "Codex · ~/work/site")
        #expect(folder.metaNote == "Changes go to your own settings.")
    }

    @Test(arguments: [(0, false, ""), (0, true, ""), (1, false, "1 more setting"), (1, true, "Hide 1 setting"),
                      (4, false, "4 more settings"), (4, true, "Hide 4 settings")])
    func theDisclosureCountsItsRows(count: Int, expanded: Bool, label: String) {
        #expect(AgentTopics.foldLabel(count: count, expanded: expanded) == label)
    }

    @Test func onlyClaudesModelTopicHasAHint() {
        for (harness, topic) in topicCases {
            let built = page(topic, harness)
            if harness == .claude, topic == .model {
                #expect(built.foldHint == "Model availability and the older effort setting.")
                #expect(built.folded.map(\.row.id.setting)
                    == ["claude.effortAll", "claude.fallback", "claude.allowedModels", "claude.blockedModels"])
            } else {
                #expect(built.foldHint == nil, "\(harness) \(topic)")
            }
        }
    }

    @Test func theHintGoesOnceTheOlderEffortSettingIsShown() {
        let built = page(.model, .claude, [text("claude.effortAll", "high")])
        #expect(built.rows.contains { $0.row.id == HarnessRowID("claude.effortAll") })
        #expect(!built.folded.isEmpty, "other settings are still behind the disclosure")
        #expect(built.foldHint == nil)
    }

    @Test func claudesModelTopicWithNothingFoldedHasNoHint() {
        let settings = HarnessCatalog.settings(.claude, .model)
        let built = page(.model, .claude, settings.map(configured))
        #expect(built.folded.isEmpty)
        #expect(built.foldHint == nil)
    }

    @Test func moreSettingsListsFourLinksWithCounts() {
        for harness in AgentHarness.allCases {
            let built = page(.more, harness)
            #expect(built.rows.isEmpty)
            #expect(built.folded.isEmpty)
            #expect(built.links.map(\.topic) == [.git, .notifications, .privacy, .provider])
            for link in built.links {
                let count = HarnessCatalog.all.filter { $0.harness == harness && $0.group == link.topic.group }.count
                #expect(link.value == (count == 1 ? "1 setting" : "\(count) settings"))
            }
        }
        #expect(page(.git, .claude).links.isEmpty)
    }

    @Test func everySettingBelongsToOneTopic() {
        for setting in HarnessCatalog.all {
            #expect(AgentTopics.topic(of: HarnessRowID(setting.id))?.group == setting.group)
        }
        #expect(AgentTopics.topic(of: HarnessRowID("claude.effort", "claude-fable-5-2")) == .model)
        #expect(AgentTopics.topic(of: HarnessRowID("claude.rules")) == .permissions)
        #expect(AgentTopics.topic(of: HarnessRowID("claude.provider")) == .provider)
        #expect(AgentTopics.topic(of: HarnessRowID("claude.nothing")) == nil)
    }

    @Test func theLastFourTopicsSitUnderMoreSettings() {
        for topic in AgentsTopic.allCases {
            #expect(topic.parent == (AgentsTopic.moreList.contains(topic) ? .more : nil))
            #expect(AgentsTopic.homeList.contains(topic) != AgentsTopic.moreList.contains(topic))
        }
        #expect(AgentsTopic.privacy.title == "Privacy & updates")
    }
}

// MARK: - Detail

@Suite struct AgentTopicsDetailTests {
    @Test func aChoiceSettingCarriesTheChoicePage() throws {
        let readings = [text("claude.model", "fable")]
        let built = try #require(detail("claude.model", nil, readings))
        let choices = try #require(AgentRows.choicePage(HarnessRowID("claude.model"), .claude,
                                                        in: snap(.claude, readings)))
        #expect(built.body == .choices(choices))
        #expect(!choices.locked)
        #expect(built.sources == choices.sources)
        #expect(built.explanation == explanation("claude.model"))
        #expect(built.timing == nil, "the choice footer says it once")
        #expect(built.metaNote == nil)
    }

    @Test func aSwitchSettingCarriesItsRow() throws {
        let built = try #require(detail("claude.fast"))
        guard case .toggle(let row) = built.body else {
            Issue.record("not a switch: \(built.body)")
            return
        }
        #expect(row.control == .toggle(on: false))
        #expect(row.enabled)
        #expect(built.timing == "Claude Code doesn’t specify when this takes effect.")
        let paused = try #require(detail("claude.fast", writable: false))
        guard case .toggle(let disabled) = paused.body else {
            Issue.record("not a switch: \(paused.body)")
            return
        }
        #expect(!disabled.enabled)
    }

    @Test func aListSettingCarriesItsItems() throws {
        let readings = [reading("claude.plugins", .list(["on:a", "off:b"]))]
        let built = try #require(detail("claude.plugins", nil, readings))
        let list = try #require(AgentRows.listPage(HarnessRowID("claude.plugins"), .claude,
                                                   in: snap(.claude, readings)))
        #expect(built.body == .list(list))
        #expect(built.metaNote == "Read-only")
    }

    @Test(arguments: ["claude.effort", "claude.compactAtModel", "codex.mcp"])
    func aPerModelSettingWithNoMemberHasNoEntries(id: String) {
        #expect(detail(id)?.body == .noEntries)
    }

    @Test func aMemberOnlyAProjectHoldsHasNoEntries() {
        let member = reading("claude.effort", .string("high"), instance: "claude-fable-5-2", origin: .project,
                             inUserFile: false)
        #expect(detail("claude.effort", "claude-fable-5-2", [member])?.body == .noEntries)
    }

    @Test func aPerModelChoiceWithNoMemberStillSaysWhenItApplies() {
        #expect(detail("claude.effort")?.timing == "Applies to new sessions.")
    }

    @Test func aReadOnlySettingOffersNothing() {
        for setting in HarnessCatalog.all where setting.write == nil && !ruleLists.contains(setting.id) {
            let built = detail(setting.id, nil, [configured(setting)])
            switch built?.body {
            case .list?, AgentDetailPage.Body.none?: break
            default: Issue.record("\(setting.id): \(String(describing: built?.body))")
            }
            #expect(built?.metaNote == "Read-only", "\(setting.id)")
        }
    }

    @Test func anUnsetSettingSaysSo() {
        let built = detail("claude.sandbox")
        #expect(built?.sources.map(\.layer) == ["No value in visible settings"])
        #expect(built?.sources.map(\.value) == ["Default"])
        #expect(detail("claude.sandbox", nil, [reading("claude.sandbox", .bool(true))])?.sources.map(\.layer)
            == ["settings.json"])
    }

    @Test func aLockedChoiceHasNoTarget() throws {
        let built = try #require(detail("codex.web", nil, [reading("codex.web", .string("cached"), origin: .managed,
                                                                   locked: true)]))
        guard case .choices(let choices) = built.body else {
            Issue.record("not a choice page: \(built.body)")
            return
        }
        #expect(choices.locked)
        #expect(built.metaNote == "Locked by managed settings.")
    }

    @Test func aLockedSwitchHasNoTarget() {
        let built = detail("claude.fast", nil, [reading("claude.fast", .bool(true), origin: .managed, locked: true)])
        #expect(built?.body == AgentDetailPage.Body.none)
        #expect(built?.metaNote == "Locked by managed settings.")
    }

    @Test func aReadOnlySettingSaysWhenItAppliesOnlyIfThatIsKnown() {
        #expect(detail("claude.mode")?.timing == "Applies to new sessions.")
        #expect(detail("claude.sandbox")?.timing == nil)
    }

    @Test func anUnknownTimingNamesTheAgent() {
        #expect(detail("claude.compactOn")?.timing == "Claude Code doesn’t specify when this takes effect.")
        let unknown = HarnessSetting(id: "codex.x", harness: .codex, group: .tools, label: "X", path: [.key("x")],
                                     kind: .toggle, tier: .toggle, read: .scalar,
                                     write: HarnessWrite(options: .onOff(on: .write(.bool(true)), off: .remove)))
        let built = AgentTopics.detail(HarnessRowID("codex.x"), harness: .codex, snapshot: snap(.codex),
                                       folder: nil, writable: true, saving: nil,
                                       catalog: { $0 == "codex.x" ? unknown : nil })
        #expect(built?.timing == "Codex doesn’t specify when this takes effect.")
    }

    @Test func everySettingButTheThreeRuleListsHasAPage() {
        for setting in HarnessCatalog.all {
            let built = detail(setting.id)
            #expect((built == nil) == ruleLists.contains(setting.id), "\(setting.id)")
            if let built { #expect(built.explanation == setting.explanation) }
        }
    }

    @Test func anIDWithNoPageIsNil() {
        #expect(detail("claude.rules") == nil)
        #expect(detail("claude.provider") == nil)
        #expect(detail("claude.nothing") == nil)
        #expect(detail("claude.model", harness: .codex) == nil)
        #expect(detail("claude.model", "claude-fable-5-2") == nil)
        #expect(detail("claude.effort", "claude-fable-5-2") == nil)
        let member = reading("claude.effort", .string("high"), instance: "claude-fable-5-2")
        #expect(detail("claude.effort", nil, [member]) == nil)
    }

    @Test func theHeaderShowsALabelOfSixteenCharactersAndNoMore() {
        #expect(AgentTopics.headerTitle("1234567890123456") == "1234567890123456")
        #expect(AgentTopics.headerTitle("12345678901234567") == "Setting")
    }

    @Test func theHeadingAppearsOnlyWhereTheHeaderDoesNotSayItAll() {
        #expect(detail("claude.model")?.headerTitle == "Model")
        #expect(detail("claude.model")?.heading == nil)
        let long = detail("claude.blockWrites")
        #expect(long?.headerTitle == "Setting")
        #expect(long?.heading == "Block writes outside the folder")
        let member = detail("claude.effort", "claude-fable-5-2",
                            [reading("claude.effort", .string("high"), instance: "claude-fable-5-2")])
        #expect(member?.headerTitle == "Effort")
        #expect(member?.heading == "Effort · Fable 5.2")
    }

    @Test func theFourPermissionSettingsSayWhatTheValueMeans() {
        #expect(detail("claude.mode", nil, [text("claude.mode", "default")])?.valueSentence
            == "Claude asks before actions that need your approval.")
        #expect(detail("codex.approval", nil, [text("codex.approval", "never")])?.valueSentence
            == "Codex won’t ask for approval.")
        #expect(detail("codex.reviewer", nil, [text("codex.reviewer", "guardian_subagent")])?.valueSentence
            == "Codex sends approval requests for automatic review.")
        #expect(detail("codex.reviewer", nil, [text("codex.reviewer", "user")])?.valueSentence
            == "Approval requests go to you.")
        for (raw, sentence) in [("read-only", "The sandbox prevents commands from changing files."),
                                ("workspace-write",
                                 "Commands can change files in the workspace and other writable folders."),
                                ("danger-full-access", "Commands run without a sandbox.")] {
            #expect(detail("codex.sandbox", nil, [text("codex.sandbox", raw)])?.valueSentence == sentence)
        }
    }

    @Test func aMissingOrUnfamiliarModeSaysBellhopCannotTell() {
        for id in ["claude.mode", "codex.approval"] {
            #expect(detail(id)?.valueSentence == cantTell)
            #expect(detail(id, nil, [text(id, "delegate")])?.valueSentence == cantTell)
        }
        #expect(detail("codex.reviewer")?.valueSentence == nil)
        #expect(detail("codex.sandbox")?.valueSentence == nil)
        #expect(detail("claude.model")?.valueSentence == nil)
    }

    @Test func aFixedNoteStandsInForAValueNothingCanRead() {
        let built = detail("codex.attribution")
        #expect(built?.valueSentence == "Set in your ChatGPT account. Bellhop can't read it.")
        #expect(built?.sources == [])
    }

    private func note(_ value: String) -> String {
        "This project sets it to \(value). Changing your default won’t change it here."
    }

    @Test(arguments: [HarnessLayer.project, .local])
    func aChoiceTheProjectSetsIsNotedInOneSentence(layer: HarnessLayer) {
        let readings = [overridden("claude.model", "sonnet", saved: "opus", by: layer)]
        #expect(detail("claude.model", nil, readings)?.overrideNote == note("Sonnet"))
    }

    @Test func aSwitchTheProjectSetsIsNotedAsOnOrOff() {
        for (effective, word) in [(true, "On"), (false, "Off")] {
            let readings = [reading("claude.fast", .bool(effective), origin: .project, layers: [
                HarnessLayerValue(layer: .project, value: .bool(effective)),
                HarnessLayerValue(layer: .user, value: .bool(!effective)),
            ])]
            #expect(detail("claude.fast", nil, readings)?.overrideNote == note(word))
        }
    }

    @Test func anUnsetDefaultOfOnesOwnIsStillNoted() {
        let readings = [reading("claude.model", .string("sonnet"), origin: .project)]
        #expect(detail("claude.model", nil, readings)?.overrideNote == note("Sonnet"))
    }

    @Test func aLongValueIsCutInTheNote() {
        let long = "custom-" + String(repeating: "a", count: 60) + "-tail"
        let readings = [overridden("claude.model", long, saved: "opus")]
        #expect(detail("claude.model", nil, readings)?.overrideNote == note(AgentRows.cut(long, limit: 40)))
        #expect(detail("claude.model", nil, readings)?.overrideNote?.contains(long) == false)
    }

    @Test func thereIsNoNoteWithoutAProjectOverride() {
        #expect(detail("claude.model")?.overrideNote == nil)
        #expect(detail("claude.model", nil, [text("claude.model", "opus")])?.overrideNote == nil)
        let same = [overridden("claude.model", "opus", saved: "opus")]
        #expect(detail("claude.model", nil, same)?.overrideNote == nil)
        #expect(detail("claude.fast", nil, [reading("claude.fast", .bool(true))])?.overrideNote == nil)
    }

    @Test func aMergedListHasNoOverrideNote() {
        let readings = [reading("claude.plugins", .list(["on:a", "on:b"]), origin: .project)]
        #expect(detail("claude.plugins", nil, readings)?.overrideNote == nil)
    }

    @Test func theMetaLineNamesTheAgentAndTheFolder() {
        #expect(detail("codex.model")?.meta == "Codex · Your defaults")
        #expect(detail("codex.model", folder: "~/work/site")?.meta == "Codex · ~/work/site")
    }
}

// MARK: - Entry

@Suite struct AgentTopicsEntryTests {
    @Test func aNamedAgentWinsOverAWarning() {
        #expect(AgentTopics.entryTab(named: .claude, claude: nil, codex: .promptsOff, last: .codex) == .claude)
        #expect(AgentTopics.entryTab(named: .codex, claude: .promptsOff, codex: nil, last: .claude) == .codex)
    }

    @Test func oneWarningSelectsItsAgent() {
        #expect(AgentTopics.entryTab(named: nil, claude: nil, codex: .fullAccess, last: .claude) == .codex)
        #expect(AgentTopics.entryTab(named: nil, claude: .promptsOff, codex: nil, last: .codex) == .claude)
    }

    @Test(arguments: AgentHarness.allCases)
    func twoWarningsAndNoneKeepTheLastViewed(last: AgentHarness) {
        #expect(AgentTopics.entryTab(named: nil, claude: .promptsOff, codex: .fullAccess, last: last) == last)
        #expect(AgentTopics.entryTab(named: nil, claude: nil, codex: nil, last: last) == last)
    }
}

// MARK: - What is in effect

private func layered(_ id: String, _ layers: [(HarnessLayer, HarnessValue)]) -> HarnessReading {
    reading(id, layers.first?.1, origin: layers.first?.0 ?? .user,
            layers: layers.map { HarnessLayerValue(layer: $0.0, value: $0.1) })
}

@Suite struct AgentTopicsSwitchLayerTests {
    private let fast = HarnessRowID("claude.fast")

    private func topicRow(_ readings: [HarnessReading]) -> AgentTopicRow? {
        let model = page(.model, .claude, readings)
        return (model.rows + model.folded).first { $0.row.id == fast }
    }

    @Test func aStateOnlyAProjectSetsIsAValueWithItsOriginAndNoSwitch() throws {
        let row = try #require(topicRow([layered("claude.fast", [(.project, .bool(true))])]))
        #expect(row.row.control == .choice)
        #expect(row.row.value == "On")
        #expect(row.row.origin == "Project")
        #expect(row.row.action == .open(fast))
        #expect(row.keyAction == .open(fast))
        #expect(row.detail == fast)
    }

    @Test func aStateTheUsersFileAgreesWithKeepsItsSwitch() throws {
        let row = try #require(topicRow([layered("claude.fast", [(.project, .bool(true)), (.user, .bool(true))])]))
        #expect(row.row.control == .toggle(on: true))
        #expect(row.keyAction == .toggle(fast))
    }

    @Test(arguments: [(true, Bool?.none, false, "Off"), (false, true, true, "On")])
    func theSettingsPageSwitchShowsTheUsersOwnValue(project: Bool, user: Bool?, on: Bool, value: String) throws {
        let layers: [(HarnessLayer, HarnessValue)] = [(.project, .bool(project))]
            + (user.map { [(.user, .bool($0))] } ?? [])
        let shown = try #require(detail("claude.fast", nil, [layered("claude.fast", layers)]))
        guard case .toggle(let row) = shown.body else { Issue.record("no switch: \(shown.body)"); return }
        #expect(row.control == .toggle(on: on))
        #expect(row.value == value)
        #expect(row.valueIsUnset == (user == nil))
        #expect(row.action == .toggle(fast))
    }
}

@Suite struct AgentTopicsIgnoredProfileTests {
    private let full = text("codex.profile", ":danger-full-access")
    private let readOnly = text("codex.sandbox", "read-only")

    private func shows(_ snapshot: HarnessSnapshot) -> (home: [AgentWarning], sentence: String?, row: AgentWarning?,
                                                        root: AgentWarning?, note: String?, explanation: String?) {
        let home = AgentTopics.home(.codex, snapshot, folder: nil).rows.first { $0.topic == .permissions }
        let topic = AgentTopics.page(.permissions, harness: .codex, snapshot: snapshot, folder: nil,
                                     writable: true, saving: nil)
        let row = (topic.rows + topic.folded).first { $0.row.id.setting == "codex.profile" }
        let own = AgentTopics.detail(HarnessRowID("codex.profile"), harness: .codex, snapshot: snapshot,
                                     folder: nil, writable: true, saving: nil)
        return (home?.warnings ?? [], home?.sentence, row?.row.warning, AgentRows.rootWarning(snapshot),
                own?.sources.first?.note, own?.explanation)
    }

    @Test func aProfileTheSandboxSettingOverridesWarnsNowhereAndSaysWhy() {
        let ignored = shows(snap(.codex, [text("codex.approval", "on-request"), full, readOnly]))
        #expect(ignored.home == [])
        #expect(ignored.sentence == "Codex can request approval when it needs more access.")
        #expect(ignored.row == nil)
        #expect(ignored.root == nil)
        #expect(ignored.note == "Ignored")
        #expect(ignored.explanation == AgentTopics.profileIgnored)
    }

    @Test(arguments: [
        snap(.codex, [text("codex.profile", ":danger-full-access")]),
        snap(.codex, [text("codex.profile", ":danger-full-access"), text("codex.sandbox", "read-only")],
             blind: ["managed"]),
        snap(.codex, [text("codex.profile", ":danger-full-access"), text("codex.sandbox", "read-only")],
             requirements: HarnessRequirements(allowedPermissionProfiles: [":danger-full-access": true])),
    ])
    func aProfileThatMayBeInUseStillWarns(snapshot: HarnessSnapshot) {
        let used = shows(snapshot)
        #expect(used.home == [.fullAccess])
        #expect(used.row == .fullAccess)
        #expect(used.root == .fullAccess)
        #expect(used.note == "In effect")
        #expect(used.explanation == explanation("codex.profile"))
    }

    @Test func aSandboxWithoutLimitsStillWarnsOverAnIgnoredProfile() {
        let open = shows(snap(.codex, [full, text("codex.sandbox", "danger-full-access")]))
        #expect(open.home == [.fullAccess])
        #expect(open.row == nil)
        #expect(open.root == .fullAccess)
    }
}

@Suite struct AgentTopicsSourceNoteTests {
    private func notes(_ id: String, _ readings: [HarnessReading]) -> [String?]? {
        detail(id, nil, readings)?.sources.map(\.note)
    }

    @Test func aMergedListMarksNoLayerAndOneLayerIsInEffect() {
        let top = HarnessValue.list(["/Users/you/a"]), lower = HarnessValue.list(["/Users/you/b"])
        let layers = [HarnessLayerValue(layer: .project, value: top), HarnessLayerValue(layer: .user, value: lower)]
        let union = reading("claude.extraFolders", .list(["/Users/you/a", "/Users/you/b"]), origin: .project,
                            layers: layers)
        #expect(notes("claude.extraFolders", [union]) == [nil, nil])
        #expect(notes("claude.extraFolders", [layered("claude.extraFolders", [(.user, top)])]) == ["In effect"])
    }

    @Test func aListTheTopLayerReplacesMarksThatLayer() {
        let top = HarnessValue.list(["sonnet"]), lower = HarnessValue.list(["haiku"])
        #expect(notes("claude.fallback", [layered("claude.fallback", [(.project, top), (.user, lower)])])
                == ["In effect", nil])
    }

    @Test func theUsersOwnEffortKeyIsNotMarkedAsInEffect() {
        let high = HarnessValue.string("high"), low = HarnessValue.string("low")
        #expect(notes("claude.effortAll", [layered("claude.effortAll", [(.user, high)])]) == [nil])
        for layer in [HarnessLayer.project, .local] {
            #expect(notes("claude.effortAll", [layered("claude.effortAll", [(layer, low), (.user, high)])])
                    == ["In effect", nil], "\(layer)")
        }
    }
}

@Suite struct AgentTopicsEffortCapTests {
    private let limited = "An effort cap limits every model to Low."

    private func sentence(_ readings: [HarnessReading], harness: AgentHarness = .claude) -> String? {
        homeRow(.model, harness, readings)?.sentence
    }

    private func perModel(_ word: String, _ model: String = "claude-opus-5-5") -> HarnessReading {
        reading("claude.effort", .string(word), instance: model)
    }

    @Test(arguments: ["medium", "xhigh", "max", "turbo"])
    func aNamedEffortAboveTheCapIsReplacedByTheCap(word: String) {
        #expect(sentence([perModel(word), text("claude.effortCap", "low")]) == limited)
    }

    @Test func oneOfTwoNamedEffortsAboveTheCapIsEnough() {
        let readings = [perModel("low", "claude-fable-5-2"), perModel("high"), text("claude.effortCap", "low")]
        #expect(sentence(readings) == limited)
    }

    @Test func theSharedSentenceIsReplacedToo() {
        let shared = text("claude.effortAll", "high", origin: .project)
        #expect(sentence([shared, text("claude.effortCap", "low")]) == limited)
        #expect(sentence([shared]) == "New sessions use High effort.")
    }

    @Test(arguments: [("low", "low"), ("medium", "high"), ("xhigh", "max")])
    func anEffortAtOrUnderTheCapIsStillNamed(word: String, cap: String) {
        let found = sentence([perModel(word), text("claude.effortCap", cap)])
        #expect(found == "Opus 5.5 uses \(AgentRows.effortName(word)) effort.")
    }

    @Test func anUnfamiliarCapCountsAsUnderEveryEffort() {
        #expect(sentence([perModel("low"), text("claude.effortCap", "tiny")])
                == "An effort cap limits every model to \(AgentRows.effortName("tiny")).")
    }

    @Test func codexHasNoCapSentence() {
        let found = sentence([text("codex.model", "gpt"), text("codex.effort", "high"),
                              text("claude.effortCap", "low")], harness: .codex)
        #expect(found == "New sessions use High effort.")
    }
}

@Suite struct AgentTopicsNoEntryTextTests {
    @Test func aMemberSaysItHasNoEntryAndAPlainRowKeepsItsText() {
        #expect(AgentTopics.noEntries(for: HarnessRowID("codex.mcp", "linear"))
                == "Your own settings have no entry for this one.")
        #expect(AgentTopics.noEntries(for: HarnessRowID("claude.effort"))
                == "No entries in your own settings. Bellhop can only change existing entries.")
    }
}

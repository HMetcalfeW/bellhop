import Testing
@testable import Bellhop
@testable import BellhopSupport
import AppKit
import Foundation
import SwiftUI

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

@Suite struct AgentTopicsSearchTests {
    @Test func searchMatchesFoldedSettingsExplanationsAndIndividualInstances() {
        let source = snap(.claude, [
            reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
            reading("claude.effort", .string("xhigh"), instance: "claude-opus-5-5"),
        ])
        func rows(_ query: String) -> [HarnessRowID] {
            AgentTopics.search(AgentSettingsFilter(query: query), in: source, stale: false).flatMap { $0.rows.map(\.id) }
        }
        #expect(page(.model, .claude).folded.contains { $0.id == HarnessRowID("claude.fallback") })
        #expect(rows("  FIRST one IS unavailable  ") == [HarnessRowID("claude.fallback")])
        #expect(rows("fable reasoning") == [HarnessRowID("claude.effort", "claude-fable-5-2")])
        #expect(rows("auto compact not-a-setting").isEmpty)
        #expect(rows("sandbox network") == [HarnessRowID("claude.sandboxNetwork")])
        #expect(rows("must refuse") == [AgentTopics.rulesRow])
        let privacy = AgentTopics.search(AgentSettingsFilter(query: "privacy"), in: source, stale: false)
        #expect(privacy.first { $0.topic == .privacy }?.rows.map(\.id).contains(HarnessRowID("claude.retention")) == true)
    }

    @Test func configuredKeepsExplicitFalseEmptyAndIgnoredValuesAtTheirOwnSetting() {
        let source = snap(.claude, [
            reading("claude.fast", .bool(false)),
            reading("claude.plugins", .list([])),
            reading("claude.deny", .list([])),
            reading("claude.effortAll", nil, layers: [HarnessLayerValue(layer: .user, value: .string("high"), ignored: true)]),
            reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
            reading("claude.effort", nil, instance: "claude-opus-5-5"),
        ])
        let filter = AgentSettingsFilter(configuredOnly: true)
        let rows = AgentTopics.search(filter, in: source, stale: false).flatMap(\.rows)
        #expect(Set(rows.map(\.id)) == [
            HarnessRowID("claude.fast"), HarnessRowID("claude.plugins"), AgentTopics.rulesRow,
            HarnessRowID("claude.effortAll"), HarnessRowID("claude.effort", "claude-fable-5-2"),
        ])
        #expect(rows.allSatisfy { $0.row.control == nil })
        #expect(rows.first { $0.id == HarnessRowID("claude.fast") }?.row.value == "Off")
        #expect(rows.first { $0.id == AgentTopics.rulesRow }?.row.valueIsUnset == false)

        let both = AgentSettingsFilter(query: "effort reasoning", configuredOnly: true)
        let matches = AgentTopics.search(both, in: source, stale: false).flatMap { $0.rows.map(\.id) }
        #expect(matches == [HarnessRowID("claude.effort", "claude-fable-5-2")])
    }

    @Test func configuredIgnoresBellhopsOwnHooksAndKeepsOtherHooks() {
        let hooks = HarnessRowID("claude.hooks")
        let ours = #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/fixture/bellhop-hook claude stop"}]}]}}"#
        let other = #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fixture-hook"}]}]}}"#
        func rows(_ json: String, configuredOnly: Bool) -> [AgentTopicRow] {
            let projected = ClaudeSettingsProjection.readings(layers: [(.user, Data(json.utf8))], fileNames: [:])
            let filter = AgentSettingsFilter(query: "hooks", configuredOnly: configuredOnly)
            return AgentTopics.search(filter, in: snap(.claude, projected.readings), stale: false).flatMap(\.rows)
        }

        #expect(!rows(ours, configuredOnly: true).contains { $0.id == hooks })
        #expect(rows(ours, configuredOnly: false).first { $0.id == hooks }?.row.value == "None")
        #expect(rows(other, configuredOnly: true).contains { $0.id == hooks })
    }

    @Test func directMatchesTakePriorityWithoutLosingTopicAndMixedQueries() {
        let source = snap(.claude, [reading("claude.effort", .string("high"), instance: "claude-fable-5-2")])
        func rows(_ query: String) -> [HarnessRowID] {
            AgentTopics.search(AgentSettingsFilter(query: query), in: source, stale: false).flatMap { $0.rows.map(\.id) }
        }
        #expect(rows("effort") == [HarnessRowID("claude.effort", "claude-fable-5-2"),
                                   HarnessRowID("claude.effortAll"), HarnessRowID("claude.effortCap"),
                                   HarnessRowID("claude.subagentEffort")])
        #expect(rows("effort fallback") == [HarnessRowID("claude.fallback")])
        #expect(rows("privacy transcripts") == [HarnessRowID("claude.retention")])
        #expect(rows("privacy").contains(HarnessRowID("claude.retention")))
    }

    @Test func combinedRulesKeepActionAndToolGroupsAndShowCountOnlyCategories() throws {
        let allowed = ["Read", "Bash(example one)", "Read(/demo/**)", "Bash(example two)", "mcp__docs__*", "unknown syntax"]
        let snapshot = snap(.claude, [
            reading("claude.allow", .list(allowed), layers: [
                HarnessLayerValue(layer: .managed, value: .list(["Read"]), ignored: true),
                HarnessLayerValue(layer: .project, value: .list(["Read", "Bash(example one)"])),
                HarnessLayerValue(layer: .user, value: .list(["Read", "Read(/demo/**)"])),
                HarnessLayerValue(layer: .local, value: .count(2)),
            ]),
            reading("claude.ask", .count(17)),
            reading("claude.deny", .list([])),
        ])
        let page = AgentRulesPage(snapshot)
        #expect(page.actions.map(\.action) == [.allow, .ask, .deny])
        #expect(page.actions.map(\.count) == [6, 17, 0])
        let allow = try #require(page.actions.first)
        #expect(allow.tools.map(\.name) == ["Bash", "Read", "mcp__docs__*", "Other rules"])
        #expect(allow.tools.first?.rules == [
            AgentListItem(text: "Bash(example one)", trailing: "Project"),
            AgentListItem(text: "Bash(example two)", trailing: nil),
        ])
        #expect(allow.tools[1].rules == [
            AgentListItem(text: "Read", trailing: "Project"),
            AgentListItem(text: "Read(/demo/**)", trailing: AgentRows.userFileName(.claude)),
        ])
        #expect(page.actions.dropFirst().allSatisfy { $0.tools.isEmpty })
    }

    @Test func aProjectionCappedRuleKeepsItsToolOnlyWithAValidStem() throws {
        let limit = ClaudeSettingsProjection.maxStringCharacters
        let pattern = String(repeating: "x", count: limit)
        let valid = "Bash(\(pattern))"
        let withBidiMark = "Bash(\u{202E}\(pattern))"
        let invalid = "Bash tools(\(pattern))"
        let short = String(valid.prefix(limit - 1))
        let data = try JSONSerialization.data(withJSONObject: ["permissions": [
            "allow": [valid, withBidiMark, invalid, short],
        ]])
        let projected = ClaudeSettingsProjection.readings(layers: [(.user, data)], fileNames: [:])
        let page = AgentRulesPage(snap(.claude, projected.readings))
        let allow = try #require(page.actions.first { $0.action == .allow })
        let source = AgentRows.userFileName(.claude)

        #expect(allow.count == 4)
        #expect(page.projectionNote?.contains("Rules may be incomplete") == true)
        #expect(allow.tools == [
            AgentRulesPage.Tool(name: "Bash", rules: [
                AgentListItem(text: String(valid.prefix(limit)), trailing: source),
                AgentListItem(text: short, trailing: source),
            ]),
            AgentRulesPage.Tool(name: "Other rules", rules: [
                AgentListItem(text: String(invalid.prefix(limit)), trailing: source),
                AgentListItem(text: short, trailing: source),
            ]),
        ])
    }

    @Test func theLongRulesFixturePreservesAll170Entries() throws {
        let snapshot = try #require(AgentsSettingsModel.demo(.rules).snapshot)
        let actions = AgentRulesPage(snapshot).actions
        #expect(actions.map(\.count) == [45, 17, 108])
        let rules = actions.flatMap(\.tools).flatMap(\.rules).map(\.text)
        #expect(rules.count == 170)
        #expect(Set(rules).count == 170)
        #expect(rules.last?.contains("appendices") == true)
    }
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
    func anUnsetOrUnfamiliarModeNeverReadsManual(value: HarnessValue?) {
        let cases: [(AgentHarness, String)] = [(.claude, "claude.mode"), (.codex, "codex.approval")]
        for (harness, id) in cases {
            let row = homeRow(.permissions, harness, [reading(id, value)])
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

            let unknown = homeRow(.permissions, .codex, [reading("codex.approval", nil), access])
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
        let built = page(.permissions, .claude, [reading("claude.mode", nil)])
        let mode = try #require(built.rows.first { $0.row.id == HarnessRowID("claude.mode") })
        #expect(!built.folded.contains { $0.row.id == HarnessRowID("claude.mode") })
        #expect(mode.row.value == "Provider default")
        #expect(mode.row.fullValue == "Provider default")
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
            #expect(found.row.label == (setting.id == "claude.autoModeOff" ? "Auto mode" : setting.label))
            #expect(found.row.valueIsUnset)
            #expect(found.row.control == nil)
            #expect(found.detail == HarnessRowID(setting.id))
            let explanation = setting.id == "claude.autoModeOff"
                ? "Shows whether these settings disable Auto mode." : setting.explanation
            #expect(found.explanation == explanation)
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

    @Test func rulesOpenTheCombinedPageAndTheFixedProviderRemainsInformationOnly() throws {
        let rules = try #require(page(.permissions, .claude).rows.first { $0.row.id.setting == "claude.rules" })
        #expect(rules.detail == AgentTopics.rulesRow)
        #expect(rules.keyAction == .open(AgentTopics.rulesRow))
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
            if let built {
                let explanation = setting.id == "claude.autoModeOff"
                    ? "Shows whether these settings disable Auto mode." : setting.explanation
                #expect(built.explanation == explanation)
            }
        }
    }

    @Test func anIDWithNoPageIsNil() {
        #expect(detail("claude.rules", harness: .codex) == nil)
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
            == "A separate reviewer can approve or decline requests that Codex sends. "
                + "Codex includes recent context with each request. "
                + "Keep reviewing requests yourself if you need to approve sensitive actions.")
        #expect(detail("codex.reviewer", nil, [text("codex.reviewer", "user")])?.valueSentence
            == "Requests that Codex sends go to you.")
        for (raw, sentence) in [("read-only", "The sandbox prevents commands from changing files."),
                                ("workspace-write",
                                 "Commands can change files in the workspace and other writable folders."),
                                ("danger-full-access", "Commands run without a sandbox.")] {
            #expect(detail("codex.sandbox", nil, [text("codex.sandbox", raw)])?.valueSentence == sentence)
        }
    }

    @Test func anUnsetModeUsesTheDefaultAndAnUnfamiliarModeIsUnknown() {
        for id in ["claude.mode", "codex.approval"] {
            #expect(detail(id, nil, [reading(id, nil)])?.sources.first?.value == "Provider default")
            #expect(detail(id, nil, [text(id, "delegate")])?.valueSentence
                == "Saved setting unknown. Bellhop doesn’t recognize this saved value.")
        }
        #expect(detail("codex.reviewer", nil, [reading("codex.reviewer", nil)])?.valueSentence == nil)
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

@Suite struct AgentTopicsReviewStatusTests {
    private func reviewRow(_ id: String, in snapshot: HarnessSnapshot, stale: Bool = false) -> AgentTopicRow? {
        let page = AgentTopics.page(.permissions, harness: snapshot.harness, snapshot: snapshot, folder: nil,
                                    writable: false, saving: nil, stale: stale)
        return (page.rows + page.folded).first { $0.id.setting == id }
    }

    @Test func sessionScopeIsVisibleOnlyOnPermissionsAndReviewDetails() {
        for harness in AgentHarness.allCases {
            #expect(page(.permissions, harness).reviewScope == "Current session · Unverified")
            #expect(page(.model, harness).reviewScope == nil)
        }
        for id in ["claude.mode", "claude.autoModeOff", "codex.reviewer", "codex.approval"] {
            #expect(detail(id)?.reviewScope == "Current session · Unverified")
            #expect(detail(id)?.body == AgentDetailPage.Body.none)
        }
        #expect(detail("codex.sandbox")?.reviewScope == nil)
    }

    @Test func visibleClaudeSettingsCarryTheirVisibilityLimit() throws {
        let snapshot = snap(.claude, [reading("claude.mode", nil)],
                            blind: ["managed", "shellEnvironment", "settingsFlag"])
        let page = AgentTopics.page(.permissions, harness: .claude, snapshot: snapshot, folder: nil,
                                    writable: false, saving: nil)
        let mode = HarnessRowID("claude.mode")
        let item = try #require(page.rows.first { $0.id == mode })
        let details = try #require(AgentTopics.detail(mode, harness: .claude, snapshot: snapshot, folder: nil,
                                                     writable: false, saving: nil))
        #expect(item.row.value == "Provider default")
        #expect(AgentsTopicRowView.spoken(item).contains("No value in visible settings"))
        #expect(page.reviewVisibility == AgentsSettingsModel.claudeFooter)
        #expect(details.reviewVisibility == page.reviewVisibility)
        let autoOff = try #require(page.folded.first { $0.id.setting == "claude.autoModeOff" })
        #expect(AgentsTopicRowView.spoken(autoOff).contains("Shows whether these settings disable Auto mode."))
    }

    @Test func theSavedReviewerIsIndependentOfWhetherRequestsAreSent() throws {
        let reviewer = text("codex.reviewer", "auto_review")
        let onRequest = snap(.codex, [reviewer, text("codex.approval", "on-request")])
        let never = snap(.codex, [reviewer, text("codex.approval", "never")])
        let custom = snap(.codex, [reviewer, text("codex.approval", "granular")])
        let row = try #require(reviewRow("codex.reviewer", in: never))
        #expect(row.row.label == "Saved reviewer")
        #expect(row.row.value == "Auto review")
        #expect(row.row.control == nil)
        #expect(row.keyAction == .open(HarnessRowID("codex.reviewer")))
        #expect(AgentsTopicRowView.spoken(row).contains("The saved approval policy sends no requests."))
        #expect(reviewRow("codex.reviewer", in: onRequest)?.explanation
            == "A separate reviewer can approve or decline requests that Codex sends.")
        #expect(reviewRow("codex.approval", in: custom)?.row.value == "Custom")
        #expect(reviewRow("codex.approval", in: custom)?.explanation
            == "Which requests are sent depends on the approval category.")
    }

    @Test(arguments: ["auto_review", "guardian_subagent"])
    func theReviewerDetailsSayWhatTheReviewerSees(_ alias: String) {
        let reviewer = text("codex.reviewer", alias)
        let disclosure = "Codex includes recent context with each request."
        let caution = "Keep reviewing requests yourself if you need to approve sensitive actions."
        let onRequest = detail(reviewer.id, nil, [reviewer, text("codex.approval", "on-request")])
        let never = detail(reviewer.id, nil, [reviewer, text("codex.approval", "never")])
        #expect(onRequest?.valueSentence?.contains(disclosure + " " + caution) == true)
        #expect(never?.valueSentence == "The saved approval policy sends no requests. "
            + "If Codex sent a request, the reviewer would see it and recent context.")
    }

    @Test func claudeModeRemainsSavedWhenAnExplicitDisableMakesItUnavailable() throws {
        let mode = text("claude.mode", "auto")
        let off = reading("claude.autoModeOff", .string("disable"))
        let snapshot = snap(.claude, [mode, off], blind: ["managed", "shellEnvironment", "settingsFlag"])
        let disabled = try #require(reviewRow(off.id, in: snapshot))
        #expect(disabled.row.value == "Unavailable")
        #expect(disabled.row.control == nil)
        #expect(AgentsTopicRowView.spoken(disabled).hasPrefix("Unavailable, from settings.json"))
        #expect(reviewRow(mode.id, in: snapshot)?.row.value == "Auto")
        #expect(reviewRow(mode.id, in: snapshot)?.explanation == "Auto mode is disabled in these settings.")
        let home = try #require(AgentTopics.home(.claude, snapshot, folder: nil).rows.first)
        #expect(home.value == "Auto")
        #expect(home.sentence == reviewRow(mode.id, in: snapshot)?.explanation)
        let unknown = snap(.claude, [mode, text(off.id, "unrecognized")])
        #expect(reviewRow(off.id, in: unknown)?.row.value == "Unknown")
        #expect(reviewRow(mode.id, in: unknown)?.explanation?.contains("disabled") == false)
        #expect(reviewRow(off.id, in: snap(.claude))?.row.value == "Provider default")
        #expect(detail(mode.id, nil, [mode])?.valueSentence?.contains("push to the current repository without a prompt") == true)
        #expect(detail(mode.id, nil, [mode, off])?.valueSentence == "Auto mode is disabled in these settings.")
    }

    @Test func conflictingIncompleteAndStaleEvidenceIsUnknown() {
        let policy = text("codex.approval", "on-request")
        let conflict = snap(.codex, [policy], requirements: HarnessRequirements(allowedApprovalPolicies: ["never"]))
        let missing = snap(.codex, blind: ["managed"])
        var unreadable = snap(.claude)
        unreadable.files = [HarnessFile(layer: .project, path: "/folder/.claude/settings.json", state: "unreadable")]
        let unresolved = reading("codex.reviewer", nil,
                                 layers: [HarnessLayerValue(layer: .project, value: .string("auto_review"))])

        #expect(reviewRow(policy.id, in: conflict)?.row.value == "Unknown")
        #expect(reviewRow(policy.id, in: conflict)?.explanation == "The saved value conflicts with managed policy.")
        let conflictDetails = AgentTopics.detail(HarnessRowID(policy.id), harness: .codex, snapshot: conflict, folder: nil,
                                                writable: false, saving: nil)
        #expect(conflictDetails?.sources == [AgentSource(layer: "config.toml", value: "On request", note: "Unconfirmed")])
        #expect(reviewRow(policy.id, in: snap(.codex, [policy]), stale: true)?.row.value == "Unknown")
        #expect(reviewRow("codex.reviewer", in: missing)?.row.value == "Unknown")
        #expect(reviewRow("claude.mode", in: unreadable)?.row.value == "Unknown")
        #expect(reviewRow(unresolved.id, in: snap(.codex, [unresolved]))?.row.value == "Unknown")
        let unreadRequirements = snap(.codex, [reading(policy.id, nil)], blind: ["requirements"])
        #expect(reviewRow(policy.id, in: unreadRequirements)?.row.value == "Provider default")
    }

    @Test(arguments: AgentHarness.allCases)
    func anOmittedReviewReadingIsUnknownWhileAProjectedEmptyReadingIsDefault(_ harness: AgentHarness) throws {
        let snapshot: HarnessSnapshot
        switch harness {
        case .claude:
            let projected = ClaudeSettingsProjection.readings(layers: [(.user, Data("{}".utf8))], fileNames: [:])
            snapshot = snap(.claude, projected.readings)
        case .codex:
            let empty: [String: Any] = [:]
            snapshot = try #require(CodexConfigProjection.snapshot(
                configRead: ["config": empty, "origins": empty], models: [], profiles: [],
                requirements: ["requirements": NSNull()], fileNames: [:], cwd: nil))
        }
        let ask = harness == .claude ? "claude.mode" : "codex.approval"
        let ids = harness == .claude ? [ask] : [ask, "codex.reviewer"]
        let missing = "Bellhop didn’t receive this saved setting."
        for id in ids {
            let unset = try #require(snapshot.readings.first { $0.id == id })
            #expect(unset.value == nil)
            #expect(reviewRow(id, in: snapshot)?.row.value == "Provider default")
            let details = try #require(AgentTopics.detail(HarnessRowID(id), harness: harness, snapshot: snapshot,
                                                          folder: nil, writable: false, saving: nil))
            #expect(details.sources == [AgentSource(layer: "No value in visible settings",
                                                     value: "Provider default", note: nil)])

            var incomplete = snapshot
            incomplete.readings.removeAll { $0.id == id }
            let row = try #require(reviewRow(id, in: incomplete))
            #expect(row.row.value == "Unknown")
            #expect(row.explanation == missing)
            #expect(!AgentsTopicRowView.spoken(row).contains("No value in visible settings"))
            let unknown = try #require(AgentTopics.detail(HarnessRowID(id), harness: harness, snapshot: incomplete,
                                                          folder: nil, writable: false, saving: nil))
            #expect(unknown.valueSentence == "Saved setting unknown. " + missing)
            #expect(unknown.sources.isEmpty)
            #expect(unknown.reviewScope == "Current session · Unverified")
            if id == ask {
                #expect(AgentTopics.home(harness, snapshot, folder: nil).rows.first?.sentence == cantTell)
                #expect(AgentTopics.home(harness, incomplete, folder: nil).rows.first?.sentence == missing)
            }
        }
    }

    @Test(arguments: [nil, "on-request"] as [String?])
    func codexSeparatesTheRequirementsReadFromSavedSettingsAndSessionScope(_ policy: String?) throws {
        var config: [String: Any] = ["approvals_reviewer": "user"]
        config["approval_policy"] = policy
        let name = ["type": "user", "file": "/Users/you/.codex/config.toml"]
        let origin: [String: Any] = ["name": name, "version": "sha256:u"]
        let reply: [String: Any] = [
            "config": config,
            "origins": Dictionary(uniqueKeysWithValues: config.keys.map { ($0, origin) }),
            "layers": [["name": name, "version": "sha256:u", "config": config]],
        ]
        let gap = "Couldn’t check managed requirements."
        let scope = "Current session · Unverified"
        let expectedValue = policy == nil ? "Provider default" : "On request"
        for answered in [false, true] {
            let requirements: [String: Any]? = answered ? ["requirements": NSNull()] : nil
            let snapshot = try #require(CodexConfigProjection.snapshot(
                configRead: reply, models: [], profiles: [], requirements: requirements, fileNames: [:], cwd: nil))
            let home = AgentTopics.home(.codex, snapshot, folder: nil)
            let page = AgentTopics.page(.permissions, harness: .codex, snapshot: snapshot, folder: nil,
                                        writable: false, saving: nil)
            let approval = try #require(page.rows.first { $0.id.setting == "codex.approval" })
            #expect(approval.row.value == expectedValue)
            if policy != nil {
                #expect(home.rows.first { $0.topic == .permissions }?.value == expectedValue)
            }
            #expect(home.note == (answered ? codexSource : gap))
            #expect(page.reviewVisibility == (answered ? nil : gap))
            #expect(page.reviewScope == scope)
            for (id, value) in [("codex.approval", expectedValue), ("codex.reviewer", "You")] {
                let details = try #require(AgentTopics.detail(HarnessRowID(id), harness: .codex, snapshot: snapshot,
                                                              folder: nil, writable: false, saving: nil))
                #expect(details.sources.first?.value == value)
                #expect(details.reviewScope == scope)
                #expect(details.reviewVisibility == (answered ? nil : gap))
            }
        }
    }

    @Test func codexDisclosesTheManagedGapWhenItHasntBeenSetUp() throws {
        let snapshot = CodexConfigProjection.notSetUp(userFile: "/Users/you/.codex/config.toml", cwd: nil)
        let home = AgentTopics.home(.codex, snapshot, folder: nil)
        let permissions = try #require(home.rows.first { $0.topic == .permissions })
        let page = AgentTopics.page(.permissions, harness: .codex, snapshot: snapshot, folder: nil,
                                    writable: false, saving: nil)
        let details = try #require(AgentTopics.detail(HarnessRowID("codex.approval"), harness: .codex, snapshot: snapshot,
                                                      folder: nil, writable: false, saving: nil))
        let gap = "Couldn’t check managed requirements."
        #expect(permissions.sentence?.contains(gap) == true)
        #expect(home.note == codexUnasked)
        #expect(page.reviewVisibility?.contains(gap) == true)
        #expect(page.reviewVisibility?.contains(codexUnasked) == true)
        #expect(details.reviewVisibility == page.reviewVisibility)
        #expect(details.reviewScope == "Current session · Unverified")
    }

    @Test func anIgnoredAutoRestrictionHasAReadableSourceWithoutChangingTheHeadline() throws {
        let id = "claude.autoModeOff"
        let ignored = HarnessLayerValue(layer: .project, value: .string("disable"), ignored: true)
        let snapshot = snap(.claude, [reading(id, nil, layers: [ignored])])
        #expect(reviewRow(id, in: snapshot)?.row.value == "Provider default")
        for stale in [false, true] {
            let details = try #require(AgentTopics.detail(HarnessRowID(id), harness: .claude, snapshot: snapshot,
                                                          folder: nil, writable: false, saving: nil, stale: stale))
            #expect(details.sources.first == AgentSource(layer: "Project", value: "Disabled", note: "Ignored"))
        }
    }

    @Test func anInvalidFileLabelsRetainedWarningsAsLastKnown() throws {
        let mode = text("codex.approval", "never")
        let locked = reading("codex.sandbox", .string("danger-full-access"), origin: .managed, locked: true)
        #expect(detail(locked.id, nil, [locked])?.metaNote == AgentTopics.lockedNote)
        var snapshot = snap(.codex, [mode, locked])
        snapshot.files = [HarnessFile(layer: .project, path: "/folder/config.toml", state: "invalid")]
        let home = try #require(AgentTopics.home(.codex, snapshot, folder: "folder").rows.first)
        let row = try #require(reviewRow(mode.id, in: snapshot))
        let sandbox = try #require(reviewRow("codex.sandbox", in: snapshot))
        #expect(home.warnings == [.promptsOff, .fullAccess])
        #expect(home.lastKnownWarnings == home.warnings)
        #expect(AgentsHomeRowView.spoken(home) == "Last known warnings, Prompts off, Full access, A settings file is invalid.")
        #expect(row.row.value == "Unknown")
        #expect(row.row.warning == .promptsOff)
        #expect(AgentsTopicRowView.spoken(row).contains("Last known · Prompts off."))
        #expect(row.explanation == "A settings file is invalid.")
        #expect(sandbox.lastKnownWarning == "Last known · Full access.")
        let details = try #require(AgentTopics.detail(HarnessRowID(locked.id), harness: .codex, snapshot: snapshot,
                                                      folder: "folder", writable: false, saving: nil))
        #expect(details.valueSentence == "Last known · Full access. A settings file is invalid.")
        #expect(details.metaNote == AgentTopics.readOnlyNote)
        #expect(details.sources.first?.note == "Unconfirmed")
    }

    @Test func anUnconfirmedPermissionRowHidesACautionWithoutAWarningLabel() throws {
        let hidden = reading("claude.warningHidden", .bool(true))
        var snapshot = snap(.claude, [hidden])
        let fresh = try #require(reviewRow(hidden.id, in: snapshot))
        #expect(fresh.row.warning == .caution)

        for stale in [true, false] {
            if !stale {
                snapshot.files = [HarnessFile(layer: .project, path: "/folder/.claude/settings.json", state: "invalid")]
            }
            let row = try #require(reviewRow(hidden.id, in: snapshot, stale: stale))
            #expect(row.row.value == "Unknown")
            #expect(row.row.warning == nil)
            #expect(row.lastKnownWarning == nil)
            #expect(AgentsTopicRowView.spoken(row) == (stale ? "Unknown, The latest read failed."
                : "Unknown, A settings file is invalid."))
        }
    }

    @Test(arguments: [AgentHarness.codex, .claude])
    func reviewDetailsQualifyRetainedWarningsUntilTheRetrySucceeds(_ harness: AgentHarness) throws {
        let isCodex = harness == .codex
        let id = HarnessRowID(isCodex ? "codex.approval" : "claude.mode")
        let mode = text(id.setting, isCodex ? "never" : "bypassPermissions")
        let snapshot = snap(harness, [mode], blind: isCodex ? ["requirements"] : ["managed"])
        let fake = FakeHarnessRunner()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
        let model = AgentsSettingsModel(store: store, home: "/Users/you")
        if isCodex { model.perform(.tab(.codex)) } else { model.pageDidOpen() }
        fake.answer(0, 0, harnessJSON(snapshot))
        let fresh = try #require(model.detail(id))
        #expect(fresh.valueSentence == (isCodex ? "Codex won’t ask for approval."
            : "Claude skips permission prompts and can act without your approval."))
        #expect(fresh.sources.map(\.note) == ["Configured"])
        #expect(fresh.reviewVisibility != nil)

        model.perform(.retry)
        fake.answer(1, 6)
        let failed = try #require(model.detail(id))
        let row = try #require(model.topicPage(.permissions)?.rows.first { $0.id == id })
        #expect(row.lastKnownWarning == "Last known · Prompts off.")
        #expect(failed.valueSentence == "Last known · Prompts off. Saved setting unknown. The latest read failed.")
        #expect(failed.sources.map(\.note) == ["Unconfirmed"])
        #expect(failed.reviewScope == "Current session · Unverified")
        #expect(failed.reviewVisibility == fresh.reviewVisibility)

        model.perform(.retry)
        #expect(model.detail(id) == failed)
        fake.answer(2, 0, harnessJSON(snapshot))
        #expect(model.detail(id) == fresh)

        var invalid = snapshot
        invalid.files = [HarnessFile(layer: .project, path: "/folder/settings", state: "invalid")]
        model.perform(.retry)
        fake.answer(3, 0, harnessJSON(invalid))
        let incomplete = try #require(model.detail(id))
        #expect(incomplete.valueSentence == "Last known · Prompts off. Saved setting unknown. A settings file is invalid.")
        #expect(incomplete.sources == failed.sources)
        #expect(incomplete.reviewScope == failed.reviewScope)
        #expect(incomplete.reviewVisibility == failed.reviewVisibility)
    }

    @Test(arguments: ["codex.sandbox", "codex.profile"])
    func aRetainedFullAccessDetailQualifiesTheWarningAndSources(_ id: String) throws {
        let setting = HarnessRowID(id)
        let full = id == "codex.sandbox" ? "danger-full-access" : ":danger-full-access"
        let restricted = id == "codex.sandbox" ? "read-only" : ":read-only"
        let snapshot = snap(.codex, [overridden(id, full, saved: restricted)])
        let fresh = try #require(detail(id, nil, snapshot.readings))
        #expect(fresh.sources.map(\.note) == ["In effect", nil])
        #expect(fresh.overrideNote != nil)

        let stale = try #require(AgentTopics.detail(setting, harness: .codex, snapshot: snapshot,
                                                   folder: nil, writable: false, saving: nil, stale: true))
        #expect(stale.valueSentence == "Last known · Full access. The latest read failed.")
        #expect(stale.sources == [
            AgentSource(layer: "Project", value: "Full access", note: "Unconfirmed"),
            AgentSource(layer: "config.toml", value: "Read only", note: "Unconfirmed"),
        ])
        #expect(stale.overrideNote == nil)
    }

    @Test func aRetainedSandboxCannotEstablishThatCodexIgnoresTheProfile() throws {
        let profile = text("codex.profile", ":danger-full-access")
        let snapshot = snap(.codex, [profile, text("codex.sandbox", "read-only"), text("codex.model", "some-model")])
        let fresh = try #require(detail(profile.id, nil, snapshot.readings))
        #expect(fresh.explanation == AgentTopics.profileIgnored)
        #expect(fresh.sources.first?.note == "Ignored")

        let stale = try #require(AgentTopics.detail(HarnessRowID(profile.id), harness: .codex, snapshot: snapshot,
                                                   folder: nil, writable: false, saving: nil, stale: true))
        #expect(stale.explanation == explanation(profile.id))
        #expect(stale.valueSentence == "The latest read failed.")
        #expect(stale.sources.first?.note == "Unconfirmed")

        let model = AgentTopics.detail(HarnessRowID("codex.model"), harness: .codex, snapshot: snapshot,
                                       folder: nil, writable: false, saving: nil, stale: true)
        #expect(model?.sources.first?.note == "In effect")
        #expect(model?.valueSentence == nil)
    }

    @Test(arguments: [
        ("codex.sandbox", .string("danger-full-access"), false, true),
        ("codex.sandbox", .string("read-only"), false, false),
        ("codex.profile", .string(":danger-full-access"), false, true),
        ("codex.profile", .string(":danger-full-access"), true, false),
        ("codex.sandboxNetwork", .bool(true), false, false),
        ("claude.sandbox", .bool(true), false, false),
        ("claude.blockWrites", .bool(true), false, false),
    ] as [(String, HarnessValue, Bool, Bool)])
    func permissionsStayUnconfirmedUntilTheRetryFinishes(id: String, value: HarnessValue, ignored: Bool, warns: Bool) throws {
        let setting = try #require(HarnessCatalog.setting(id))
        var readings = [reading(id, value, origin: .managed, locked: true)]
        if ignored { readings.append(text("codex.sandbox", "read-only")) }
        if id == "codex.sandboxNetwork" { readings.append(text("codex.sandbox", "workspace-write")) }
        let snapshot = snap(setting.harness, readings)
        let fake = FakeHarnessRunner()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
        let model = AgentsSettingsModel(store: store, home: "/Users/you")
        func row() -> AgentTopicRow? { model.topicPage(.permissions)?.rows.first { $0.id.setting == id } }

        if setting.harness == .claude { model.pageDidOpen() } else { model.perform(.tab(.codex)) }
        fake.answer(0, 0, harnessJSON(snapshot))
        let fresh = try #require(row())
        let freshDetail = try #require(model.detail(fresh.id))
        let spoken = AgentsTopicRowView.spoken(fresh)
        #expect(fresh.row.value != "Unknown")
        #expect(fresh.lastKnownWarning == nil)
        #expect(spoken.contains("from Managed, Locked by managed settings."))
        #expect(spoken.contains(AgentTopics.profileIgnored) == ignored)

        model.perform(.retry)
        let refreshing = try #require(row())
        #expect(AgentsTopicRowView.spoken(refreshing) == spoken)
        #expect(!refreshing.row.enabled)
        fake.answer(1, 6)
        let failed = try #require(row())
        #expect(failed.row.value == "Unknown")
        #expect(failed.row.fullValue == "Unknown")
        #expect(failed.row.origin == nil)
        #expect(failed.row.locked && !failed.showsLock)
        #expect(failed.keyAction == .open(HarnessRowID(id)))
        #expect(failed.lastKnownWarning == (warns ? "Last known · Full access." : nil))
        let failureSpeech = AgentsTopicRowView.spoken(failed)
        #expect(failureSpeech.hasPrefix("Unknown, "))
        #expect(failureSpeech.contains("The latest read failed."))
        #expect(failureSpeech.contains("Last known · Full access.") == warns)
        #expect(!failureSpeech.contains("Managed") && !failureSpeech.contains(AgentTopics.profileIgnored))
        let failedDetail = try #require(model.detail(failed.id))
        #expect(failedDetail.metaNote == AgentTopics.readOnlyNote)
        #expect(failedDetail.sources.map(\.note) == ["Unconfirmed"])

        model.perform(.retry)
        #expect(model.pageState == .refreshing)
        #expect(row() == failed)
        #expect(model.detail(failed.id) == failedDetail)
        fake.answer(2, 0, harnessJSON(snapshot))
        #expect(row() == fresh)
        #expect(model.detail(fresh.id) == freshDetail)
    }

    @Test func claudeRulesCountsRequireAConfirmedRead() throws {
        var snapshot = snap(.claude, [
            reading("claude.allow", .list(["Read"])),
            reading("claude.ask", .list(["Edit", "Write"])),
            reading("claude.deny", .list(["Bash"])),
        ])
        let fake = FakeHarnessRunner()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
        let model = AgentsSettingsModel(store: store, home: "/Users/you")
        func row() -> AgentTopicRow? { model.topicPage(.permissions)?.rows.first { $0.id.setting == "claude.rules" } }

        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snapshot))
        let fresh = try #require(row())
        #expect(fresh.row.value == "1 allow · 2 ask · 1 deny")
        #expect(AgentsTopicRowView.spoken(fresh) == "1 allow · 2 ask · 1 deny, Open sessions pick up rule changes at once.")

        model.perform(.retry)
        fake.answer(1, 6)
        let failed = try #require(row())
        #expect(failed.row.value == "Unknown")
        #expect(AgentsTopicRowView.spoken(failed) == "Unknown, The latest read failed.")
        #expect(failed.keyAction == .open(AgentTopics.rulesRow))
        #expect(model.detail(AgentTopics.rulesRow)?.body == AgentDetailPage.Body.none)
        #expect(model.detail(AgentTopics.rulesRow)?.valueSentence == "The latest read failed.")

        model.perform(.retry)
        #expect(model.pageState == .refreshing)
        #expect(row() == failed)
        fake.answer(2, 0, harnessJSON(snapshot))
        #expect(row() == fresh)

        snapshot.files = [HarnessFile(layer: .local, path: "/folder/.claude/settings.local.json", state: "invalid")]
        model.perform(.retry)
        fake.answer(3, 0, harnessJSON(snapshot))
        #expect(model.pageState == .loaded)
        let invalid = try #require(row())
        #expect(invalid.row.value == "Unknown")
        #expect(AgentsTopicRowView.spoken(invalid) == "Unknown, A settings file is invalid.")
        #expect(model.detail(AgentTopics.rulesRow)?.body == AgentDetailPage.Body.none)
    }

    @Test(arguments: ["invalid", "unreadable"])
    func anIncompleteReadHidesAPermissionOverrideBadge(localState: String) throws {
        let folder = "/Users/you/work/site"
        let project = Data(#"{"sandbox":{"enabled":true},"model":"sonnet"}"#.utf8)
        let user = Data(#"{"sandbox":{"enabled":false},"model":"opus"}"#.utf8)
        let readings = ClaudeSettingsProjection.readings(layers: [(.project, project), (.user, user)], fileNames: [:])
        var snapshot = snap(.claude, readings.readings)
        snapshot.files = [HarnessFile(layer: .project, path: "\(folder)/.claude/settings.json", state: "ok")]
        let confirmed = AgentTopics.home(.claude, snapshot, folder: folder)
        #expect(confirmed.rows.filter(\.projectOverride).map(\.topic) == [.permissions, .model])

        snapshot.files.append(HarnessFile(layer: .local, path: "\(folder)/.claude/settings.local.json", state: localState))
        let incomplete = AgentTopics.home(.claude, snapshot, folder: folder)
        #expect(incomplete.rows.filter(\.projectOverride).map(\.topic) == [.model])
        let permissions = try #require(incomplete.rows.first { $0.topic == .permissions })
        #expect(!AgentsHomeRowView.spoken(permissions).contains(AgentTopics.projectOverrideTag))
    }

    @Test func homeQualifiesAConflictingPolicyWithoutChangingTheCurrentSandboxWarning() throws {
        let policy = overridden("codex.approval", "never", saved: "on-request")
        var snapshot = snap(.codex, [policy, text("codex.sandbox", "danger-full-access")],
                            requirements: HarnessRequirements(allowedApprovalPolicies: ["on-request"]))
        let home = try #require(AgentTopics.home(.codex, snapshot, folder: nil).rows.first)
        #expect(!home.projectOverride)
        #expect(home.warnings == [.promptsOff, .fullAccess])
        #expect(home.lastKnownWarnings.isEmpty)
        #expect(home.savedWarning == .promptsOff)
        #expect(AgentsHomeRowView.spoken(home) == "Saved · Prompts off, Full access, "
            + "The saved value conflicts with managed policy. Commands run without a sandbox.")
        let approval = try #require(reviewRow(policy.id, in: snapshot))
        #expect(approval.lastKnownWarning == nil)
        #expect(approval.savedWarning == "Saved · Prompts off.")
        #expect(AgentsTopicRowView.spoken(approval).contains("Saved · Prompts off."))
        let approvalDetail = try #require(AgentTopics.detail(approval.id, harness: .codex, snapshot: snapshot,
                                                             folder: nil, writable: false, saving: nil))
        #expect(approvalDetail.valueSentence == "Saved · Prompts off. Effective setting unknown. "
            + "The saved value conflicts with managed policy.")
        #expect(approvalDetail.sources.map(\.note) == ["Unconfirmed", "Unconfirmed"])
        #expect(approvalDetail.overrideNote == nil)
        #expect(approvalDetail.reviewScope == "Current session · Unverified")
        #expect(reviewRow("codex.sandbox", in: snapshot)?.lastKnownWarning == nil)
        #expect(reviewRow("codex.sandbox", in: snapshot)?.savedWarning == nil)

        snapshot.readings[1] = overridden("codex.sandbox", "danger-full-access", saved: "workspace-write")
        let independent = try #require(AgentTopics.home(.codex, snapshot, folder: nil).rows.first)
        #expect(independent.projectOverride)
        #expect(AgentsHomeRowView.spoken(independent).contains(AgentTopics.projectOverrideTag))
        #expect(independent.lastKnownWarnings.isEmpty)
        #expect(independent.savedWarning == .promptsOff)
        #expect(independent.warnings == home.warnings)

        let stale = try #require(AgentTopics.home(.codex, snapshot, folder: nil, stale: true).rows.first)
        #expect(stale.lastKnownWarnings == [.promptsOff, .fullAccess])
        #expect(stale.savedWarning == nil)
        let staleApproval = try #require(reviewRow(policy.id, in: snapshot, stale: true))
        #expect(staleApproval.savedWarning == nil)
        #expect(staleApproval.lastKnownWarning == "Last known · Prompts off.")
        let staleDetail = try #require(AgentTopics.detail(staleApproval.id, harness: .codex, snapshot: snapshot,
                                                           folder: nil, writable: false, saving: nil, stale: true))
        #expect(staleDetail.valueSentence == "Last known · Prompts off. Saved setting unknown. The latest read failed.")
    }

    @Test func aFailedFolderRefreshHidesUnconfirmedOverrideBadgesUntilAMatchingReadSucceeds() throws {
        let folder = "/Users/you/work/site"
        let project = Data(#"{"permissions":{"defaultMode":"acceptEdits"},"model":"sonnet"}"#.utf8)
        let user = Data(#"{"permissions":{"defaultMode":"default"},"model":"opus"}"#.utf8)
        let readings = ClaudeSettingsProjection.readings(layers: [(.project, project), (.user, user)], fileNames: [:])
        var snapshot = snap(.claude, readings.readings)
        snapshot.cwd = folder
        let fake = FakeHarnessRunner()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
        let model = AgentsSettingsModel(store: store, folders: { [folder] }, home: "/Users/you")

        model.perform(.pickFolder(folder))
        fake.answer(0, 0, harnessJSON(snapshot))
        let confirmed = try #require(model.home)
        #expect(confirmed.rows.filter(\.projectOverride).map(\.topic) == [.permissions, .model])
        let confirmedModel = try #require(confirmed.rows.first { $0.topic == .model })
        #expect(confirmedModel.sentence == "Your default is Opus. Changing it won’t affect this project.")

        model.perform(.retry)
        #expect(model.home == confirmed, "the last successful read still holds while refreshing")
        fake.answer(1, 6)
        #expect(model.snapshot == snapshot)
        let failed = try #require(model.home)
        #expect(failed.rows.allSatisfy { !$0.projectOverride })
        #expect(failed.rows.allSatisfy { !AgentsHomeRowView.spoken($0).contains(AgentTopics.projectOverrideTag) })
        #expect(failed.rows.first?.sentence == "The latest read failed.")
        let failedModel = try #require(failed.rows.first { $0.topic == .model })
        #expect(failedModel.sentence == explanation("claude.model"))
        #expect(!AgentsHomeRowView.spoken(failedModel).contains("Changing it won’t affect this project."))

        model.perform(.retry)
        #expect(model.home == failed, "a retry does not confirm the old overrides")
        fake.answer(2, 0, harnessJSON(snapshot))
        #expect(model.home == confirmed)
    }

    @Test func aManagedReviewerRetainsItsLockAndSpokenSource() throws {
        let reviewer = reading("codex.reviewer", .string("auto_review"), origin: .managed, locked: true)
        let row = try #require(reviewRow(reviewer.id, in: snap(.codex, [reviewer])))
        #expect(row.row.locked)
        #expect(AgentsTopicRowView.spoken(row).contains("from Managed, Locked by managed settings."))
    }

    @Test func selectedFolderAndSavedSourceSurviveTheReviewerLabel() throws {
        let id = "codex.reviewer"
        let reading = overridden(id, "auto_review", saved: "user")
        let row = try #require(reviewRow(id, in: snap(.codex, [reading])))
        let page = try #require(detail(id, nil, [reading], folder: "Shared"))
        #expect(page.headerTitle == "Saved reviewer")
        #expect(page.meta == "Codex · Shared")
        #expect(AgentsTopicRowView.spoken(row).contains("Auto review, from Project"))
        #expect(page.sources == [
            AgentSource(layer: "Project", value: "Auto review", note: "Configured"),
            AgentSource(layer: "config.toml", value: "You", note: nil),
        ])
    }

    @Test func anIgnoredProjectAutoDoesNotCountAsConfigured() throws {
        let id = "claude.mode"
        let ignored = reading(id, nil, layers: [HarnessLayerValue(layer: .project, value: .string("auto"), ignored: true)])
        let row = try #require(reviewRow(id, in: snap(.claude, [ignored])))
        #expect(row.row.value == "Provider default")
        #expect(detail(id, nil, [ignored])?.sources.map(\.value) == ["Auto", "Provider default"])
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
                                                        root: AgentWarning?, note: String?, explanation: String?,
                                                        rowExplanation: String?) {
        let home = AgentTopics.home(.codex, snapshot, folder: nil).rows.first { $0.topic == .permissions }
        let topic = AgentTopics.page(.permissions, harness: .codex, snapshot: snapshot, folder: nil,
                                     writable: true, saving: nil)
        let row = (topic.rows + topic.folded).first { $0.row.id.setting == "codex.profile" }
        let own = AgentTopics.detail(HarnessRowID("codex.profile"), harness: .codex, snapshot: snapshot,
                                     folder: nil, writable: true, saving: nil)
        return (home?.warnings ?? [], home?.sentence, row?.row.warning, AgentRows.rootWarning(snapshot),
                own?.sources.first?.note, own?.explanation, row?.explanation)
    }

    @Test func aProfileTheSandboxSettingOverridesWarnsNowhereAndSaysWhy() {
        let ignored = shows(snap(.codex, [text("codex.approval", "on-request"), full, readOnly]))
        #expect(ignored.home == [])
        #expect(ignored.sentence == "Codex can request approval when it needs more access.")
        #expect(ignored.row == nil)
        #expect(ignored.root == nil)
        #expect(ignored.note == "Ignored")
        #expect(ignored.explanation == AgentTopics.profileIgnored)
        #expect(ignored.rowExplanation == AgentTopics.profileIgnored)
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
        #expect(used.rowExplanation == explanation("codex.profile"))
    }

    /// `config/read`'s reply for a user file with both keys, through the real projection.
    private func read(requirements: [String: Any]?) throws -> HarnessSnapshot {
        let config: [String: Any] = ["sandbox_mode": "workspace-write", "default_permissions": ":danger-full-access"]
        let name: [String: Any] = ["type": "user", "file": "/Users/you/.codex/config.toml"]
        let origin: [String: Any] = ["name": name, "version": "sha256:u"]
        let reply: [String: Any] = [
            "config": config, "origins": ["sandbox_mode": origin, "default_permissions": origin],
            "layers": [["name": name, "version": "sha256:u", "config": config]],
        ]
        return try #require(CodexConfigProjection.snapshot(
            configRead: reply, models: [], profiles: [], requirements: requirements, fileNames: [:], cwd: nil))
    }

    @Test func aFailedRequirementsReadKeepsTheFullAccessWarning() throws {
        let unanswered = shows(try read(requirements: nil))
        #expect(unanswered.home == [.fullAccess])
        #expect(unanswered.row == .fullAccess)
        #expect(unanswered.root == .fullAccess)
        #expect(unanswered.note == "In effect")

        let none = shows(try read(requirements: ["requirements": NSNull()]))
        #expect(none.home == [])
        #expect(none.row == nil)
        #expect(none.root == nil)
        #expect(none.note == "Ignored")
    }

    @Test(arguments: [("workspace-write", "In effect"), ("read-only", nil), (nil, nil)] as [(String?, String?)])
    func workspaceRulesAreInEffectOnlyInThatSandbox(mode: String?, note: String?) throws {
        var config: [String: Any] = ["sandbox_workspace_write": ["network_access": true, "writable_roots": ["/a"]]]
        config["sandbox_mode"] = mode
        let name: [String: Any] = ["type": "user", "file": "/Users/you/.codex/config.toml"]
        let origin: [String: Any] = ["name": name, "version": "sha256:u"]
        let keys = ["sandbox_mode", "sandbox_workspace_write.network_access", "sandbox_workspace_write.writable_roots",
                    "sandbox_workspace_write.writable_roots.0"]
        let reply: [String: Any] = [
            "config": config, "origins": Dictionary(uniqueKeysWithValues: keys.map { ($0, origin) }),
            "layers": [["name": name, "version": "sha256:u", "config": config]],
        ]
        let snapshot = try #require(CodexConfigProjection.snapshot(
            configRead: reply, models: [], profiles: [], requirements: ["requirements": NSNull()], fileNames: [:], cwd: nil))
        for id in ["codex.sandboxNetwork", "codex.sandboxFolders"] {
            let page = try #require(AgentTopics.detail(HarnessRowID(id), harness: .codex, snapshot: snapshot, folder: nil,
                                                       writable: true, saving: nil))
            #expect(page.sources.map(\.note) == [note], "\(id)")
        }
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
    private let limited = "An effort cap of Low is set."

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
                == "An effort cap of Tiny is set.")
    }

    @Test func codexHasNoCapSentence() {
        let found = sentence([text("codex.model", "gpt"), text("codex.effort", "high"),
                              text("claude.effortCap", "low")], harness: .codex)
        #expect(found == "New sessions use High effort.")
    }
}

/// What the pages say about Claude Code's settings files, through the real projection.
@Suite struct AgentTopicsClaudeRulesTests {
    private func files(user: String = "{}", project: String? = nil, local: String? = nil) -> [HarnessReading] {
        ClaudeSettingsProjection.readings(
            layers: [(.local, local.map { Data($0.utf8) }), (.project, project.map { Data($0.utf8) }),
                     (.user, Data(user.utf8))], fileNames: [:]).readings
    }

    private func notes(_ id: String, _ readings: [HarnessReading], model: String? = nil) -> [String?]? {
        detail(id, model, readings)?.sources.map(\.note)
    }

    private func home(_ topic: AgentsTopic, _ readings: [HarnessReading]) -> AgentHomeRow? {
        homeRow(topic, .claude, readings)
    }

    // MARK: The strictest value

    @Test func theLowerCapIsInEffectWhicheverFileHasIt() {
        let ownIsLower = files(user: #"{"maxEffortLevel":"low"}"#, project: #"{"maxEffortLevel":"high"}"#)
        #expect(notes("claude.effortCap", ownIsLower) == [nil, "In effect"])
        #expect(detail("claude.effortCap", nil, ownIsLower)?.overrideNote == nil)

        let projectIsLower = files(user: #"{"maxEffortLevel":"high"}"#, project: #"{"maxEffortLevel":"low"}"#)
        #expect(notes("claude.effortCap", projectIsLower) == ["In effect", nil])
        #expect(detail("claude.effortCap", nil, projectIsLower)?.overrideNote
                == "This project sets it to Low. The strictest value applies.")
    }

    @Test(arguments: [
        ("claude.blockReads", #"{"permissions":{"blockReadsOutsideWorkingDirectories":true}}"#, "On"),
        ("claude.blockWrites", #"{"permissions":{"blockWritesOutsideWorkingDirectories":true}}"#, "On"),
        ("claude.remoteOff", #"{"disableRemoteControl":true}"#, "On"),
        ("claude.crossSession", #"{"crossSessionInbound":"refuse"}"#, "Refuse"),
    ])
    func theNoteOfAStrictestValueSettingNeverSaysAChangeIsLost(id: String, project: String, word: String) throws {
        let note = try #require(detail(id, nil, files(project: project))?.overrideNote)
        #expect(note.lowercased() == "This project sets it to \(word). The strictest value applies.".lowercased())
    }

    @Test(arguments: [
        ("claude.effortCap", .model, #"{"maxEffortLevel":"low"}"#),
        ("claude.blockReads", .permissions, #"{"permissions":{"blockReadsOutsideWorkingDirectories":true}}"#),
        ("claude.blockWrites", .permissions, #"{"permissions":{"blockWritesOutsideWorkingDirectories":true}}"#),
        ("claude.remoteOff", .more, #"{"disableRemoteControl":true}"#),
        ("claude.crossSession", .subagents, #"{"crossSessionInbound":"refuse"}"#),
    ] as [(String, AgentsTopic, String)])
    func aProjectsEqualStrictValueOverridesNothing(id: String, topic: AgentsTopic, document: String) {
        let equal = files(user: document, project: document)
        #expect(notes(id, equal) == [nil, "In effect"])
        #expect(detail(id, nil, equal)?.overrideNote == nil)
        #expect(AgentTopics.home(.claude, snap(.claude, equal), folder: "~/x").rows.allSatisfy { !$0.projectOverride })
        let projectOnly = files(project: document)
        #expect(notes(id, projectOnly) == ["In effect"])
        #expect(home(topic, projectOnly)?.projectOverride == true)
    }

    @Test func anOrdinarySettingKeepsItsNote() {
        let readings = files(user: #"{"fastMode":false}"#, project: #"{"fastMode":true}"#)
        #expect(detail("claude.fast", nil, readings)?.overrideNote
                == "This project sets it to On. Changing your default won’t change it here.")
    }

    // MARK: Layers Claude Code skips

    @Test(arguments: [
        ("claude.crossSession", #"{"crossSessionInbound":"accept"}"#),
        ("claude.remoteStart", #"{"remoteControlAtStartup":true}"#),
        ("claude.denyNoPrompt", #"{"permissions":{"denyInsteadOfPrompting":true}}"#),
        ("claude.autoRules", #"{"autoMode":{"allow":["a"]}}"#),
        ("claude.warningHidden", #"{"skipDangerousModePermissionPrompt":true}"#),
    ])
    func aSkippedProjectValueIsIgnoredAndTheUsersOwnIsInEffect(id: String, document: String) {
        #expect(notes(id, files(project: document)) == ["Ignored"])
        #expect(detail(id, nil, files(project: document))?.overrideNote == nil)
        #expect(notes(id, files(user: document)) == ["In effect"])
    }

    @Test(arguments: [
        #"{"crossSessionInbound":"accept"}"#, #"{"remoteControlAtStartup":true}"#, #"{"deniedModels":["opus"]}"#,
        #"{"permissions":{"denyInsteadOfPrompting":true}}"#, #"{"autoMode":{"allow":["a"]}}"#,
        #"{"skipDangerousModePermissionPrompt":true}"#, #"{"includeCoAuthoredBy":true,"attribution":{"pr":""}}"#,
    ])
    func aSkippedValueTakesNoWarningOrSentenceOffTheHome(project: String) {
        let user = #"{"permissions":{"defaultMode":"bypassPermissions"},"skipDangerousModePermissionPrompt":true}"#
        func shown(_ readings: [HarnessReading]) -> [String] {
            AgentsTopic.allCases.compactMap { topic in
                home(topic, readings).map { "\(topic) \($0.value) \($0.sentence ?? "") \($0.warnings)" }
            }
        }
        let skipped = files(user: user, project: project)
        #expect(home(.permissions, skipped)?.warnings == [.promptsOff])
        #expect(shown(skipped) == shown(files(user: user)))
        #expect(rowWarning(skipped) == .caution)
    }

    @Test func aProjectsHiddenBypassWarningRaisesNoCaution() {
        let hidden = #"{"skipDangerousModePermissionPrompt":true}"#
        #expect(rowWarning(files(project: hidden)) == nil)
        #expect(rowWarning(files(local: hidden)) == .caution)
    }

    private func rowWarning(_ readings: [HarnessReading]) -> AgentWarning? {
        readings.first { $0.id == "claude.warningHidden" }
            .flatMap { AgentRows.warning($0, in: snap(.claude, readings)) }
    }

    @Test func aDenyListOutsideManagedSettingsIsIgnoredAndItsModelsAreStillNotOffered() throws {
        let readings = files(user: #"{"deniedModels":["opus"]}"#)
        #expect(notes("claude.blockedModels", readings) == ["Ignored"])
        guard case .choices(let choices)? = detail("claude.model", nil, readings)?.body else {
            Issue.record("the model page has no choices")
            return
        }
        #expect(!choices.rows.contains { $0.name == "Opus" })
        #expect(choices.rows.contains { $0.name == "Sonnet" })
    }

    @Test func theOldCoAuthoredKeyIsIgnoredOnceAttributionIsSet() {
        #expect(notes("claude.coAuthored", files(user: #"{"includeCoAuthoredBy":true}"#)) == ["In effect"])
        let both = files(user: #"{"includeCoAuthoredBy":true}"#, project: #"{"attribution":{"pr":""}}"#)
        #expect(notes("claude.coAuthored", both) == ["Ignored"])
    }

    // MARK: Prompts Claude Code denies

    private func mode(_ raw: String?, deny: String?) -> String {
        let parts = [raw.map { #""defaultMode":"\#($0)""# }, deny.map { #""denyInsteadOfPrompting":\#($0)"# }]
        return "{\"permissions\":{\(parts.compactMap { $0 }.joined(separator: ","))}}"
    }

    @Test(arguments: [("default", "Manual"), ("manual", "Manual"), ("delegate", ""), (nil, "")]
        as [(String?, String)])
    @MainActor func aModeThatWouldAskSaysClaudeDeclinesWhenPromptsAreDenied(raw: String?, name: String) throws {
        let declines = "Claude declines actions that would need approval without asking you."
        let readings = files(user: mode(raw, deny: "true"))
        let row = try #require(home(.permissions, readings))
        #expect(row.sentence == declines)
        #expect(row.warnings == [])
        #expect(row.value == name)
        #expect(AgentsHomeRowView.spoken(row).contains(declines))
        let permission = try #require(page(.permissions, .claude, readings).rows.first { $0.id.setting == "claude.mode" })
        #expect(AgentsTopicRowView.spoken(permission).contains(declines))
        let reason = "Saved setting unknown. Bellhop doesn’t recognize this saved value. "
        let detailSentence = raw == "delegate" ? reason + declines : declines
        #expect(detail("claude.mode", nil, readings)?.valueSentence == detailSentence)

        let stale = AgentTopics.page(.permissions, harness: .claude, snapshot: snap(.claude, readings),
                                     folder: nil, writable: false, saving: nil, stale: true)
        let staleMode = try #require(stale.rows.first { $0.id.setting == "claude.mode" })
        #expect(staleMode.row.value == "Unknown")
        #expect(!AgentsTopicRowView.spoken(staleMode).contains(declines))
    }

    @Test(arguments: [nil, "disable", "unrecognized"] as [String?])
    func autoExplainsWhatCanProceedAndWhichRequestsAreDeclined(_ off: String?) throws {
        let restriction = off.map { #"{"disableAutoMode":"\#($0)"}"# }
        let readings = files(user: mode("auto", deny: "true"), project: restriction)
        let disabled = off == "disable"
        let summary = (disabled ? "Auto mode is disabled in these settings."
            : "Auto can approve actions on supported models.") + " Claude declines requests that still need your approval."
        let push = "push to the current repository without a prompt"
        let id = HarnessRowID("claude.mode")
        let homePermissions = try #require(home(.permissions, readings))
        let row = try #require(page(.permissions, .claude, readings).rows.first { $0.id == id })
        let details = try #require(detail(id.setting, nil, readings))
        #expect(homePermissions.value == "Auto")
        #expect(homePermissions.warnings == [])
        #expect(homePermissions.sentence == summary)
        #expect(AgentsHomeRowView.spoken(homePermissions).contains(summary))
        #expect(row.row.value == "Auto")
        #expect(AgentsTopicRowView.spoken(row).contains(summary))
        #expect(details.valueSentence?.contains(summary) == true)
        #expect(details.valueSentence?.contains(push) == !disabled)
        #expect(details.reviewScope == "Current session · Unverified")

        let snapshot = snap(.claude, readings)
        let staleHome = try #require(AgentTopics.home(.claude, snapshot, folder: nil, stale: true).rows.first)
        let stalePage = AgentTopics.page(.permissions, harness: .claude, snapshot: snapshot, folder: nil,
                                         writable: false, saving: nil, stale: true)
        let staleDetails = try #require(AgentTopics.detail(id, harness: .claude, snapshot: snapshot, folder: nil,
                                                          writable: false, saving: nil, stale: true))
        #expect(staleHome.sentence == "The latest read failed.")
        #expect(stalePage.rows.first { $0.id == id }?.row.value == "Unknown")
        #expect(staleDetails.valueSentence == "Saved setting unknown. The latest read failed.")
        #expect(staleDetails.sources == [AgentSource(layer: "settings.json", value: "Auto", note: "Unconfirmed")])
        #expect(staleDetails.reviewScope == details.reviewScope)
    }

    @Test func autoRestrictionSourcesKeepTheirLabelsAcrossPrecedenceAndAFailedRefresh() throws {
        let disabled = #"{"disableAutoMode":"disable"}"#
        let id = HarnessRowID("claude.autoModeOff")
        let layered = files(user: disabled, project: disabled)
        let snapshot = snap(.claude, layered)
        let page = AgentTopics.page(.permissions, harness: .claude, snapshot: snapshot, folder: nil,
                                    writable: false, saving: nil)
        let row = (page.rows + page.folded).first { $0.id == id }
        #expect(row?.row.value == "Unavailable")
        let fresh = try #require(detail(id.setting, nil, layered))
        #expect(fresh.sources == [
            AgentSource(layer: "Project", value: "Disabled", note: "Configured"),
            AgentSource(layer: "settings.json", value: "Disabled", note: nil),
        ])
        let stale = try #require(AgentTopics.detail(id, harness: .claude, snapshot: snapshot, folder: nil,
                                                   writable: false, saving: nil, stale: true))
        #expect(stale.valueSentence == "Saved setting unknown. The latest read failed.")
        #expect(stale.sources == [
            AgentSource(layer: "Project", value: "Disabled", note: "Unconfirmed"),
            AgentSource(layer: "settings.json", value: "Disabled", note: "Unconfirmed"),
        ])
        let unavailable = files(user: #"{"disableAutoMode":"unrecognized"}"#, project: disabled)
        #expect(detail(id.setting, nil, unavailable)?.overrideNote
                == "This project sets it to Disabled. Changing your default won’t change it here.")
    }

    @Test(arguments: ["plan", "acceptEdits", "dontAsk", "bypassPermissions"])
    func aModeWhoseSentenceStaysTrueKeepsItWhenPromptsAreDenied(raw: String) {
        let plain = files(user: mode(raw, deny: nil)), denied = files(user: mode(raw, deny: "true"))
        #expect(home(.permissions, denied) == home(.permissions, plain))
        #expect(home(.permissions, denied)?.warnings
                == (["dontAsk", "bypassPermissions"].contains(raw) ? [.promptsOff] : []))
        #expect(detail("claude.mode", nil, denied)?.valueSentence == detail("claude.mode", nil, plain)?.valueSentence)
    }

    @Test(arguments: ["default", "manual", "auto", "delegate", nil] as [String?])
    func onlyATrueClaudeCodeReadsChangesTheModesSentence(raw: String?) {
        let plain = files(user: mode(raw, deny: nil))
        let others = [files(user: mode(raw, deny: "false")), files(user: mode(raw, deny: #""true""#)),
                      files(user: mode(raw, deny: nil), project: mode(nil, deny: "true"))]
        for readings in others {
            #expect(home(.permissions, readings)?.sentence == home(.permissions, plain)?.sentence)
            #expect(detail("claude.mode", nil, readings)?.valueSentence
                    == detail("claude.mode", nil, plain)?.valueSentence)
        }
    }

    @Test func codexKeepsItsSentenceWhenClaudeDeniesPrompts() {
        let readings = [text("codex.approval", "on-request"), reading("claude.denyNoPrompt", .bool(true))]
        let asks = "Codex can request approval when it needs more access."
        #expect(homeRow(.permissions, .codex, readings)?.sentence == asks)
        #expect(detail("codex.approval", nil, readings)?.valueSentence == asks)
    }

    // MARK: Attribution another key turns off

    private func attribution(_ id: String, _ readings: [HarnessReading]) throws -> (row: AgentTopicRow, page: AgentDetailPage) {
        let topic = page(.git, .claude, readings)
        return (try #require(topic.rows.first { $0.id.setting == id }), try #require(detail(id, nil, readings)))
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"],
          [(#"{"attribution":false}"#, "attribution"), (#"{"includeCoAuthoredBy":false}"#, "includeCoAuthoredBy")])
    func aTextAnotherKeyTurnsOffHasNoSwitchAndNamesTheKey(id: String, file: (document: String, key: String)) throws {
        let (row, page) = try attribution(id, files(user: file.document))
        #expect(row.row.control == nil)
        #expect(row.row.value == "Off" && !row.row.valueIsUnset)
        #expect(row.keyAction == .open(HarnessRowID(id)))
        #expect(page.body == .none)
        #expect(page.metaNote == "Turned off by “\(file.key)” in settings.json, which Bellhop can’t change.")
        #expect(page.sources == [AgentSource(layer: "settings.json", value: "Off", note: "In effect")])
    }

    @Test(arguments: [
        ("{}", true), (#"{"attribution":{"commit":"","pr":""}}"#, false),
        (#"{"attribution":{"commit":"Mine","pr":"Mine"}}"#, true),
        (#"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#, false),
    ])
    func aTextTheUserSetsKeepsItsSwitch(document: String, on: Bool) throws {
        for id in ["claude.commitTrailer", "claude.prLine"] {
            let (row, page) = try attribution(id, files(user: document))
            #expect(row.row.control == .toggle(on: on), "\(id)")
            #expect(row.keyAction == .toggle(HarnessRowID(id)), "\(id)")
            guard case .toggle(let own) = page.body else { Issue.record("\(id) has no switch"); continue }
            #expect(own.control == .toggle(on: on), "\(id)")
            #expect(page.metaNote == nil, "\(id)")
        }
    }

    private static let oldKeyNote = "Bellhop can’t turn this on while “includeCoAuthoredBy” is false."
    private static let commitOff = #"{"attribution":{"commit":""}}"#
    private static let prOff = #"{"attribution":{"pr":""}}"#
    private static let oldOff = #"{"includeCoAuthoredBy":false}"#

    @Test(arguments: [
        ("claude.commitTrailer", #"{"attribution":{"commit":""},"includeCoAuthoredBy":false}"#, nil),
        ("claude.prLine", #"{"attribution":{"pr":""},"includeCoAuthoredBy":false}"#, nil),
        ("claude.commitTrailer", commitOff, oldOff), ("claude.prLine", prOff, oldOff),
        ("claude.commitTrailer", commitOff, #"{"attribution":false,"includeCoAuthoredBy":false}"#),
        ("claude.prLine", prOff, #"{"attribution":false,"includeCoAuthoredBy":false}"#),
    ] as [(String, String, String?)])
    func aTextTheOldKeyWouldKeepOffHasNoSwitch(id: String, user: String, project: String?) throws {
        var readings = files(user: user, project: project)
        let (row, page) = try attribution(id, readings)
        #expect(row.row.control == nil)
        #expect(row.row.value == "Off" && !row.row.valueIsUnset)
        #expect(row.keyAction == .open(HarnessRowID(id)))
        #expect(page.body == .none)
        #expect(page.metaNote == Self.oldKeyNote)

        let index = try #require(readings.firstIndex { $0.id == id })
        readings[index].locked = true
        #expect(try attribution(id, readings).page.metaNote == "Locked by managed settings.")
    }

    @Test(arguments: [
        ("claude.commitTrailer", #"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#, nil, false),
        ("claude.prLine", #"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#, nil, false),
        ("claude.commitTrailer", #"{"attribution":{"commit":""},"includeCoAuthoredBy":true}"#, nil, false),
        ("claude.prLine", #"{"attribution":{"pr":""},"includeCoAuthoredBy":true}"#, nil, false),
        ("claude.commitTrailer", commitOff, nil, false), ("claude.prLine", prOff, nil, false),
        ("claude.commitTrailer", #"{"attribution":{"commit":"x"},"includeCoAuthoredBy":false}"#, nil, true),
        ("claude.prLine", #"{"attribution":{"pr":"x"},"includeCoAuthoredBy":false}"#, nil, true),
        ("claude.commitTrailer", #"{"attribution":{"commit":""},"includeCoAuthoredBy":false}"#, prOff, false),
        ("claude.prLine", #"{"attribution":{"pr":""},"includeCoAuthoredBy":false}"#, commitOff, false),
        ("claude.commitTrailer", #"{"attribution":{"commit":""},"includeCoAuthoredBy":false}"#,
         #"{"includeCoAuthoredBy":true}"#, false),
        ("claude.prLine", #"{"attribution":{"pr":""},"includeCoAuthoredBy":false}"#,
         #"{"includeCoAuthoredBy":true}"#, false),
    ] as [(String, String, String?, Bool)])
    func aTextTheOldKeyCannotReachKeepsItsSwitch(id: String, user: String, project: String?, on: Bool) throws {
        let (row, page) = try attribution(id, files(user: user, project: project))
        #expect(row.row.control == .toggle(on: on))
        #expect(row.keyAction == .toggle(HarnessRowID(id)))
        guard case .toggle(let own) = page.body else { Issue.record("no switch"); return }
        #expect(own.control == .toggle(on: on))
        #expect(page.metaNote == nil)
    }

    @MainActor private func asked(_ id: String, _ readings: [HarnessReading]) -> AgentsQuestion? {
        let fake = FakeHarnessRunner()
        let model = AgentsSettingsModel(store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner),
                                        home: "/Users/you")
        model.pageDidOpen()
        fake.answer(0, 0, harnessJSON(snap(.claude, readings)))
        model.perform(.toggle(HarnessRowID(id)))
        return model.question
    }

    /// The other text can turn on in either folder. It can turn off only in the folder without settings files.
    @Test @MainActor func everyOfferedAttributionSwitchNamesChangesToTheOtherText() async throws {
        let paths = ["claude.commitTrailer": ["attribution", "commit"], "claude.prLine": ["attribution", "pr"]]
        let labels = ["claude.commitTrailer": "Add Claude to commits", "claude.prLine": "Add Claude to pull requests"]
        func state(_ id: String, _ value: HarnessValue?) throws -> Bool {
            let setting = try #require(HarnessCatalog.setting(id))
            return try #require(AgentRows.switchState(setting, value) as Bool?)
        }
        func effective(_ id: String, _ readings: [HarnessReading]) throws -> Bool {
            try state(id, readings.first { $0.id == id }?.value)
        }
        var users: [String] = []
        for commit in [nil, "", "x"] as [String?] {
            for pr in [nil, "", "x"] as [String?] {
                for old in [nil, true, false] as [Bool?] {
                    let texts = [commit.map { #""commit":"\#($0)""# }, pr.map { #""pr":"\#($0)""# }].compactMap { $0 }
                    let members = [texts.isEmpty ? nil : "\"attribution\":{\(texts.joined(separator: ","))}",
                                   old.map { "\"includeCoAuthoredBy\":\($0)" }].compactMap { $0 }
                    users.append("{\(members.joined(separator: ","))}")
                }
            }
        }
        let folderFiles: [String?] = [
            nil, Self.oldOff, #"{"includeCoAuthoredBy":true}"#, #"{"attribution":false}"#, Self.commitOff,
            #"{"attribution":{"pr":"x"}}"#,
        ]
        var withheld: [String] = []
        var named: Set<String> = []
        var warned: Set<String> = []
        for user in users {
            // Lets the other main-actor tests in between the files.
            await Task.yield()
            for project in folderFiles {
                for local in folderFiles {
                    let before = files(user: user, project: project, local: local)
                    let userOnly = project == nil && local == nil
                    for (id, other) in [("claude.commitTrailer", "claude.prLine"),
                                        ("claude.prLine", "claude.commitTrailer")] {
                        let context: Comment = "\(id), user \(user), project \(project ?? "-"), local \(local ?? "-")"
                        let (row, page) = try attribution(id, before)
                        guard case .toggle(let own) = page.body, case .toggle(let on)? = own.control else {
                            #expect(page.body == .none, context)
                            #expect(asked(id, before) == nil, context)
                            if userOnly { withheld.append("\(id) \(user)") }
                            continue
                        }
                        let question = try #require(asked(id, before), context)
                        let path = try #require(paths[id])
                        #expect(question.request.id == id, context)
                        #expect(question.request.op == (on ? "set" : "unset"), context)
                        #expect(question.request.value == (on ? .string("") : nil), context)
                        let edit: JSONTextEdit.Change = question.request.op == "unset" ? .remove : .set(json: "\"\"")
                        let edited = try JSONTextEdit.apply(edit, at: path, to: Data(user.utf8))
                        let after = files(user: String(decoding: edited, as: UTF8.self), project: project, local: local)
                        #expect(try state(id, AgentRows.userValue(after.first { $0.id == id })) == !on, context)

                        let outsideBefore = files(user: user)
                        let outsideAfter = files(user: String(decoding: edited, as: UTF8.self))
                        let was = try effective(other, before), isNow = try effective(other, after)
                        let bare = try effective(other, outsideBefore), bareNow = try effective(other, outsideAfter)
                        let scope: String? = switch (!was && isNow, !bare && bareNow) {
                        case (true, false): "in this folder"
                        case (true, true): "in this folder and others"
                        case (false, true): "in other folders"
                        case (false, false): nil
                        }
                        #expect(question.detail.contains("Also turns on") == (scope != nil), context)
                        if let scope {
                            let sentence = "Also turns on \(try #require(labels[other])) \(scope). "
                            #expect(question.detail.hasPrefix(sentence), context)
                            named.insert("\(id) \(scope)")
                        }
                        if was != isNow { #expect(!was && isNow, context) }
                        #expect(question.detail.hasPrefix("In folders without overrides,") == (bare && !bareNow), context)
                        if bare && !bareNow {
                            #expect(question.confirm == "Turn On", context)
                            let staysOff = id == "claude.commitTrailer" ? "commits" : "pull requests"
                            let turnsOff = other == "claude.commitTrailer" ? "commits" : "pull requests"
                            let warning = "In folders without overrides, it stays off for \(staysOff) and turns off for \(turnsOff)."
                            #expect(question.detail == warning + " Claude Code doesn’t specify when this takes effect.",
                                    context)
                            #expect(try !effective(id, outsideBefore), context)
                            #expect(try !effective(id, outsideAfter), context)
                            #expect(was == isNow, context)
                            warned.insert(id)
                        }
                        if userOnly {
                            #expect(row.row.control == .toggle(on: on), context)
                            #expect(try effective(id, before) == on, context)
                            #expect(try effective(id, after) == !on, context)
                            #expect(was == isNow, context)
                        }
                    }
                }
            }
        }
        #expect(named == Set(["claude.commitTrailer", "claude.prLine"].flatMap { id in
            ["in this folder", "in this folder and others", "in other folders"].map { "\(id) \($0)" }
        }))
        #expect(warned == ["claude.commitTrailer", "claude.prLine"])
        #expect(withheld == [
            #"claude.commitTrailer {"includeCoAuthoredBy":false}"#, #"claude.prLine {"includeCoAuthoredBy":false}"#,
            #"claude.prLine {"attribution":{"pr":""},"includeCoAuthoredBy":false}"#,
            #"claude.commitTrailer {"attribution":{"commit":""},"includeCoAuthoredBy":false}"#,
        ])
    }

    @Test(arguments: [
        ("claude.commitTrailer", "Add Claude to pull requests"), ("claude.prLine", "Add Claude to commits"),
    ], [
        ("{}", #"{"includeCoAuthoredBy":false}"#, nil, "in this folder"),
        ("{}", nil, #"{"includeCoAuthoredBy":false}"#, "in this folder"),
        ("{}", #"{"includeCoAuthoredBy":true}"#, #"{"includeCoAuthoredBy":false}"#, "in this folder"),
        (#"{"includeCoAuthoredBy":true}"#, #"{"includeCoAuthoredBy":false}"#, nil, "in this folder"),
        (#"{"includeCoAuthoredBy":false}"#, #"{"includeCoAuthoredBy":false}"#, nil, "in this folder and others"),
        (#"{"includeCoAuthoredBy":false}"#, nil, #"{"includeCoAuthoredBy":false}"#, "in this folder and others"),
        (#"{"includeCoAuthoredBy":false}"#, #"{"includeCoAuthoredBy":true}"#, nil, "in other folders"),
        (#"{"includeCoAuthoredBy":false}"#, #"{"attribution":{"commit":""}}"#, nil, "in other folders"),
        (#"{"includeCoAuthoredBy":false}"#, nil, #"{"attribution":{"pr":"x"}}"#, "in other folders"),
        (#"{"includeCoAuthoredBy":false}"#, #"{"attribution":false,"includeCoAuthoredBy":true}"#, nil,
         "in other folders"),
    ] as [(String, String?, String?, String)])
    @MainActor func turningOffATextSaysTheOtherTurnsOnWhereOnlyTheOldKeyHeldIt(
        asking: (id: String, other: String),
        folder: (user: String, project: String?, local: String?, scope: String)) throws {
        let question = try #require(asked(asking.id, files(user: folder.user, project: folder.project,
                                                           local: folder.local)))
        #expect(question.confirm == "Turn Off")
        #expect(question.detail == "Also turns on \(asking.other) \(folder.scope). "
                + "Claude Code doesn’t specify when this takes effect.")
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"], [
        ("{}", nil, nil),
        ("{}", #"{"includeCoAuthoredBy":true}"#, nil),
        ("{}", #"{"includeCoAuthoredBy":false}"#, #"{"includeCoAuthoredBy":true}"#),
        ("{}", #"{"includeCoAuthoredBy":false}"#, #"{"attribution":{"commit":""}}"#),
        ("{}", #"{"includeCoAuthoredBy":false}"#, #"{"attribution":{"pr":"x"}}"#),
        ("{}", #"{"attribution":false,"includeCoAuthoredBy":false}"#, nil),
        ("{}", #"{"attribution":false}"#, #"{"includeCoAuthoredBy":false}"#),
        ("{}", #"{"includeCoAuthoredBy":false}"#, #"{"attribution":false}"#),
        (#"{"includeCoAuthoredBy":true}"#, #"{"includeCoAuthoredBy":true}"#, nil),
        (#"{"attribution":{"commit":"x"},"includeCoAuthoredBy":false}"#, nil, nil),
        (#"{"attribution":{"commit":"x"},"includeCoAuthoredBy":false}"#, #"{"includeCoAuthoredBy":true}"#, nil),
    ] as [(String, String?, String?)])
    @MainActor func theQuestionIsSilentAboutTheOtherTextWhereItDoesNotTurnOn(
        id: String, folder: (user: String, project: String?, local: String?)) throws {
        let question = try #require(asked(id, files(user: folder.user, project: folder.project, local: folder.local)))
        #expect(question.confirm == "Turn Off")
        #expect(question.detail.replacingOccurrences(of: "Replaces your custom text. ", with: "")
                == "Claude Code doesn’t specify when this takes effect.")
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"],
          [#"{"attribution":false}"#, #"{"attribution":false,"includeCoAuthoredBy":false}"#])
    @MainActor func theUsersOwnAttributionFalseOffersNoSwitchAndNoSentence(id: String, user: String) {
        for project in [nil, Self.oldOff, #"{"includeCoAuthoredBy":true}"#, Self.commitOff] as [String?] {
            let readings = files(user: user, project: project)
            #expect(asked(id, readings) == nil, "\(project ?? "-")")
            #expect(AgentRows.otherTextNote(id, turnOn: false, in: snap(.claude, readings)) == nil,
                    "\(project ?? "-")")
            #expect(AgentRows.otherTextNote(id, turnOn: true, in: snap(.claude, readings)) == nil,
                    "\(project ?? "-")")
        }
    }

    @Test(arguments: ["claude.commitTrailer", "claude.prLine"])
    @MainActor func keepingAUserAttributionTextLeavesTheOtherOneAloneWhenTurningOn(id: String) throws {
        let readings = files(project: Self.oldOff)
        let held = snap(.claude, readings)
        #expect(AgentRows.otherTextNote(id, turnOn: false, in: held) != nil)
        #expect(AgentRows.otherTextNote(id, turnOn: true, in: held) == nil)
        #expect(AgentRows.otherTextNote("claude.fast", turnOn: false, in: held) == nil)

        let elsewhere = snap(.claude, files(user: Self.oldOff, project: #"{"includeCoAuthoredBy":true}"#))
        #expect(AgentRows.otherTextNote(id, turnOn: false, in: elsewhere)?.hasSuffix(" in other folders.") == true)
        #expect(AgentRows.otherTextNote(id, turnOn: true, in: elsewhere) == nil)
        #expect(AgentRows.otherTextNote("claude.fast", turnOn: false, in: elsewhere) == nil)

        let question = try #require(asked(id, files(user: #"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#,
                                                    project: #"{"includeCoAuthoredBy":true}"#)))
        #expect(question.confirm == "Turn On")
        #expect(!question.detail.contains("Also turns"))
    }

    /// The list reads Off from the folder and draws no switch. The setting's own page draws the user's
    /// value, which is on, so the question there turns off what its switch shows.
    @Test(arguments: ["claude.commitTrailer", "claude.prLine"])
    @MainActor func theQuestionTurnsOffTheSwitchThatIsDrawnOn(id: String) throws {
        let readings = files(project: Self.oldOff)
        let (row, page) = try attribution(id, readings)
        #expect(row.row.value == "Off" && row.row.control == .choice)
        #expect(row.keyAction == .open(HarnessRowID(id)))
        guard case .toggle(let own) = page.body else { Issue.record("no switch"); return }
        #expect(own.control == .toggle(on: true))
        #expect(page.overrideNote == "This project sets it to Off. Changing your default won’t change it here.")
        let question = try #require(asked(id, readings))
        #expect(question.text == "Turn off \(own.label) for Claude Code?")
    }

    private func turnOnReadings(_ field: String, local: Bool) -> [HarnessReading] {
        let user = #"{"attribution":{"\#(field)":""},"includeCoAuthoredBy":false}"#
        let folder = #"{"includeCoAuthoredBy":true}"#
        return files(user: user, project: local ? nil : folder, local: local ? folder : nil)
    }

    @Test(arguments: [("claude.commitTrailer", "commit", "commits", "pull requests"),
                      ("claude.prLine", "pr", "pull requests", "commits")],
          [false, true])
    @MainActor func theTurnOnConfirmationSpeaksTheOtherAttributionWarning(
        text: (id: String, field: String, staysOff: String, turnsOff: String), local: Bool) async throws {
        _ = TestEnv.support
        let question = try #require(asked(text.id, turnOnReadings(text.field, local: local)))
        let warning = "In folders without overrides, it stays off for \(text.staysOff) and turns off for \(text.turnsOff)."
        #expect(question.confirm == "Turn On")
        #expect(question.detail == warning + " Claude Code doesn’t specify when this takes effect.")

        let view = AgentsQuestionView(question: question, place: .middle, ui: IslandUI(),
                                      targets: AgentsTargets(map: { .jump("agents:\($0)") }))
            .padding(.horizontal, SettingsGrid.inset)
            .frame(width: Metrics.expandedWidth)
            .environment(\.bellhopSnapshot, true)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: Metrics.expandedWidth, height: 48),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func spokenText() -> [String] {
            host.layoutSubtreeIfNeeded()
            var pending = NSAccessibility.unignoredChildrenForOnlyChild(from: host).compactMap { $0 as? NSObject }
            var visited = Set<ObjectIdentifier>()
            var spoken: [String] = []
            while let node = pending.popLast(), visited.count < 256 {
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                func attribute(_ name: String) -> Any? {
                    let selector = NSSelectorFromString(name)
                    return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
                }
                spoken += ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                    .compactMap { attribute($0) as? String }
                let children = attribute("accessibilityChildren") as? [Any] ?? []
                pending += NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject }
            }
            return spoken
        }
        var spoken: [String] = []
        // The question and its detail are one element. Waiting on the question ends even without the warning.
        try await mainActorWait {
            spoken = spokenText()
            return spoken.contains { $0.contains(question.text) }
        }
        #expect(spoken.contains { $0.contains(warning) }, "\(spoken)")
    }

    /// The row draws its detail on a limited number of lines and cuts off the rest, so the longest sentence
    /// is drawn whole only if its last character changes the picture.
    @Test(arguments: [("claude.commitTrailer", "commit"), ("claude.prLine", "pr")], [false, true])
    @MainActor func theQuestionsLongerDetailFitsItsTwoLines(text: (id: String, field: String), turnOn: Bool) throws {
        let readings = turnOn ? turnOnReadings(text.field, local: false) : files(user: Self.oldOff, project: Self.oldOff)
        let question = try #require(asked(text.id, readings))
        #expect(turnOn ? question.detail.hasPrefix("In folders without overrides,")
                       : question.detail.contains(" in this folder and others. "))
        func drawn(_ detail: String) throws -> Shot {
            let shown = AgentsQuestion(row: question.row, option: question.option, text: question.text,
                                       detail: detail, confirm: question.confirm, request: question.request,
                                       pointerOnly: question.pointerOnly)
            let view = AgentsQuestionView(question: shown, place: .middle, ui: IslandUI(),
                                          targets: AgentsTargets(map: { .jump("agents:\($0)") }))
                .padding(.horizontal, SettingsGrid.inset)
                .frame(width: Metrics.expandedWidth)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            return Shot(try #require(renderer.cgImage), scale: 2)
        }
        func drawsItsEnd(_ detail: String) throws -> Bool {
            let shot = try drawn(detail)
            #expect(shot.isEqual(to: try drawn(detail)), "one detail draws one way")
            return !shot.isEqual(to: try drawn(detail.dropLast() + "!"))
        }
        #expect(try drawsItsEnd(question.detail))
        #expect(try !drawsItsEnd([question.detail, question.detail, question.detail].joined(separator: " ")))
    }

    // MARK: Effort

    @Test func aProjectsSharedEffortIsInEffectForAModel() {
        let own = #"{"modelSettings":{"claude-opus-5-5":{"effortLevel":"low"}}}"#
        let shared = files(user: own, project: #"{"effortLevel":"high"}"#)
        #expect(notes("claude.effort", shared, model: "claude-opus-5-5") == ["In effect", nil])
        #expect(home(.model, shared)?.sentence == "Opus 5.5 uses High effort.")
        let userOnly = files(user: #"{"effortLevel":"high","modelSettings":{"claude-opus-5-5":{"effortLevel":"low"}}}"#)
        #expect(notes("claude.effort", userOnly, model: "claude-opus-5-5") == ["In effect"])
        #expect(home(.model, userOnly)?.sentence == "Opus 5.5 uses Low effort.")
    }

    @Test func theEffortVariableBeatsAProjectsSharedEffort() {
        let readings = files(user: #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"low"}}"#, project: #"{"effortLevel":"high"}"#)
        #expect(notes("claude.effortAll", readings) == ["In effect", nil])
        #expect(home(.model, readings)?.sentence == "New sessions use Low effort.")
        #expect(home(.model, files(user: #"{"effortLevel":"high"}"#))?.sentence == explanation("claude.model"))
    }

    @Test func theHomeNamesTheLowestCapAndMaxIsNoCap() {
        func capped(_ user: String, _ project: String) -> String? {
            home(.model, files(user: #"{"maxEffortLevel":"\#(user)","modelSettings":{"claude-opus-5-5":{"effortLevel":"turbo"}}}"#,
                               project: #"{"maxEffortLevel":"\#(project)"}"#))?.sentence
        }
        #expect(capped("low", "high") == "An effort cap of Low is set.")
        #expect(capped("max", "medium") == "An effort cap of Medium is set.")
        #expect(capped("max", "max") == "Opus 5.5 uses \(AgentRows.effortName("turbo")) effort.")
    }

    // MARK: A value another setting makes inert

    @Test func hooksAndTheStatusLineAreNotInEffectWhileAllHooksAreOff() {
        let set = #""hooks":{"Stop":[{"hooks":[{"type":"command","command":"x"}]}]},"statusLine":{"command":"y"}"#
        for (off, note) in [("true", nil), ("false", "In effect")] as [(String, String?)] {
            let readings = files(user: "{\(set),\"disableAllHooks\":\(off)}")
            #expect(notes("claude.hooks", readings) == [note], "\(off)")
            #expect(notes("claude.statusLine", readings) == [note], "\(off)")
            #expect(home(.tools, readings)?.value == (note == nil ? "" : "1 hook"), "\(off)")
        }
    }

    @Test func idleCompactionIsNotInEffectWhileAutoCompactIsOff() {
        #expect(notes("claude.idleCompact", files(user: #"{"idleCompaction":true,"autoCompactEnabled":false}"#)) == [nil])
        #expect(notes("claude.idleCompact", files(user: #"{"idleCompaction":false,"autoCompactEnabled":false}"#)) == ["In effect"])
        #expect(notes("claude.idleCompact", files(user: #"{"idleCompaction":true}"#)) == ["In effect"])
    }

    @Test func remoteControlAtStartupIsNotInEffectWhileRemoteControlIsOff() {
        for (start, off, note) in [("true", "true", nil), ("false", "true", "In effect"), ("true", "false", "In effect"),
                                   ("false", "false", "In effect")] as [(String, String, String?)] {
            let readings = files(user: #"{"remoteControlAtStartup":\#(start),"disableRemoteControl":\#(off)}"#)
            #expect(notes("claude.remoteStart", readings) == [note], "\(start) \(off)")
        }
        #expect(notes("claude.remoteStart", files(user: #"{"remoteControlAtStartup":true}"#)) == ["In effect"])
    }

    @Test func theMemoryFolderIsNotInEffectWhileMemoryIsOff() {
        for (tail, note) in [(#","autoMemoryEnabled":false"#, nil), (#","autoMemoryEnabled":true"#, "In effect"),
                             ("", "In effect")] as [(String, String?)] {
            let readings = files(user: "{\"autoMemoryDirectory\":\"~/m\"\(tail)}")
            #expect(notes("claude.memoryFolder", readings) == [note], "\(tail)")
        }
    }

    @Test func compactionLimitsAreNotInEffectWhileAutoCompactIsOff() {
        let limits = #""autoCompactWindow":300000,"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":200000}}"#
        for (tail, note) in [(#","autoCompactEnabled":false"#, nil), (#","env":{"DISABLE_AUTO_COMPACT":"1"}"#, nil),
                             ("", "In effect")] as [(String, String?)] {
            let readings = files(user: "{\(limits)\(tail)}")
            #expect(notes("claude.compactAt", readings) == [note], "\(tail)")
            #expect(notes("claude.compactAtModel", readings, model: "claude-opus-5-5") == [note], "\(tail)")
        }
    }

    @Test func aModelsWindowIsNotCalledInEffectUnderAHigherFilesGeneralOne() {
        let model = #"{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":200000}}}"#
        let general = #"{"autoCompactWindow":300000}"#
        #expect(notes("claude.compactAtModel", files(user: model, project: general), model: "claude-opus-5-5") == [nil])
        #expect(notes("claude.compactAtModel", files(user: general, project: model), model: "claude-opus-5-5")
                == ["In effect"])
    }

    @Test func sandboxRulesAreInEffectOnlyWithTheSandboxOn() {
        for (enabled, note) in [("true", "In effect"), ("false", nil)] as [(String, String?)] {
            let readings = files(user: #"{"sandbox":{"enabled":\#(enabled),"network":{"allowedDomains":["a"]},"filesystem":{"denyRead":["b"]}}}"#)
            #expect(notes("claude.sandboxNetwork", readings) == [note], "\(enabled)")
            #expect(notes("claude.sandboxFiles", readings) == [note], "\(enabled)")
        }
    }

    // MARK: Project override on the home

    @Test func aProjectThatTurnsOffTheUsersPluginOverridesIt() {
        func plugin(_ name: String, _ on: Bool) -> String { #"{"enabledPlugins":{"\#(name)":\#(on)}}"# }
        let tagged = { (project: String) in
            AgentsTopic.allCases.contains { home($0, files(user: plugin("a@m", true), project: project))?.projectOverride == true }
        }
        #expect(tagged(plugin("a@m", false)))
        #expect(!tagged(plugin("b@m", true)))
        #expect(!tagged(#"{"enabledPlugins":{"a@m":true,"b@m":true}}"#))
    }

    @Test func aSettingWhoseEveryLayerIsSkippedKeepsItsRow() {
        let snapshot = snap(.claude, files(project: #"{"crossSessionInbound":"accept"}"#))
        let pages = AgentsTopic.allCases.map {
            AgentTopics.page($0, harness: .claude, snapshot: snapshot, folder: nil, writable: true, saving: nil)
        }
        #expect(pages.contains { $0.rows.contains { $0.id.setting == "claude.crossSession" } })
    }

    private func hook(_ command: String) -> String {
        #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"\#(command)"}]}]}}"#
    }

    @Test func aProjectsHookBesideBellhopsOwnIsNoOverride() {
        let readings = files(user: hook("/x/bellhop-hook claude"), project: hook("lint"))
        #expect(home(.tools, readings)?.projectOverride == false)
        #expect(notes("claude.hooks", readings) == [nil, nil])
    }

    @Test func aMarketplaceTwoFilesShareIsNoOverride() {
        let shared = #"{"extraKnownMarketplaces":{"a":{}}}"#
        let readings = files(user: shared, project: shared)
        #expect(home(.tools, readings)?.projectOverride == false)
        #expect(notes("claude.marketplaces", readings) == [nil, nil])
    }

    @Test func aHookOnlyTheProjectSetsKeepsItsTagAndItsMark() {
        let readings = files(project: hook("lint"))
        #expect(home(.tools, readings)?.projectOverride == true)
        #expect(notes("claude.hooks", readings) == ["In effect"])
    }

    @Test func codexFoldersComeWholeFromTheHighestFile() {
        let one = HarnessValue.count(1)
        let folders = [layered("codex.sandboxFolders", [(.project, one), (.user, one)]),
                       text("codex.sandbox", "workspace-write")]
        #expect(homeRow(.permissions, .codex, folders)?.projectOverride == true)
        #expect(notes("codex.sandboxFolders", folders) == ["In effect", nil])
        let providers = [layered("codex.providers", [(.project, one), (.user, one)])]
        #expect(homeRow(.more, .codex, providers)?.projectOverride == false)
        #expect(notes("codex.providers", providers) == [nil, nil])
    }

    @Test func aListThatMergesWithTheUsersOwnIsNoOverride() {
        func folder(_ name: String) -> String { #"{"permissions":{"additionalDirectories":["\#(name)"]}}"# }
        #expect(home(.permissions, files(user: folder("/a"), project: folder("/b")))?.projectOverride == false)
        #expect(home(.permissions, files(project: folder("/b")))?.projectOverride == true)
        #expect(home(.model, files(user: #"{"fallbackModel":["opus"]}"#, project: #"{"fallbackModel":["haiku"]}"#))?
            .projectOverride == true)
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

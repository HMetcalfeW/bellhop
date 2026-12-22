import BellhopSupport
import Foundation
import Testing

// No `@testable import Bellhop` here: the app target has its own internal `Harness` enum, and
// importing it would make `Harness` ambiguous with BellhopSupport's.

private func pathText(_ path: [HarnessPathPart]) -> String {
    path.map { part -> String in
        switch part {
        case .key(let name): return name
        case .each: return "*"
        }
    }.joined(separator: ".")
}

private func line(_ setting: HarnessSetting) -> String {
    [setting.id, setting.label, pathText(setting.path), "\(setting.kind)", "\(setting.tier)"].joined(separator: "|")
}

private func lines(_ harness: Harness) -> [String] {
    HarnessCatalog.all.filter { $0.harness == harness }.map(line)
}

/// A row a test builds itself, since no shipped row has a `write` yet.
private func row(_ id: String, _ harness: Harness = .codex, path: [HarnessPathPart] = [.key("x")],
                 tier: HarnessTier = .edit, write: HarnessWrite?) -> HarnessSetting {
    HarnessSetting(id: id, harness: harness, group: .model, label: id, path: path, kind: .choice, tier: tier,
                   read: .scalar, write: write)
}

private func reading(_ id: String, instance: String? = nil, effective: HarnessValue? = nil,
                     user: HarnessValue? = nil) -> HarnessReading {
    HarnessReading(id: id, instance: instance, value: effective ?? user,
                   layers: user.map { [HarnessLayerValue(layer: .user, value: $0)] } ?? [])
}

private func values(_ options: [HarnessOption]) -> [HarnessValue?] { options.map(\.value) }
private func strings(_ options: [HarnessOption]) -> [String?] {
    options.map { option -> String? in
        guard case .string(let text)? = option.value else { return nil }
        return text
    }
}

@Suite struct HarnessCatalogShapeTests {
    @Test func claudeRowsAreAsPinned() {
        #expect(lines(.claude) == """
        claude.model|Model|model|choice|edit
        claude.effort|Effort|modelSettings.*.effortLevel|choice|edit
        claude.effortAll|Effort (all models)|effortLevel|info|view
        claude.effortCap|Effort cap|maxEffortLevel|choice|edit
        claude.fast|Fast mode|fastMode|toggle|toggle
        claude.fallback|Fallback models|fallbackModel|list|view
        claude.allowedModels|Allowed models|availableModels|list|view
        claude.blockedModels|Blocked models|deniedModels|list|view
        claude.compactAt|Compact at|autoCompactWindow|choice|edit
        claude.compactAtModel|Compact at|modelSettings.*.autoCompactWindow|choice|edit
        claude.compactOn|Auto-compact|autoCompactEnabled|toggle|toggle
        claude.compactPct|Compact at percent|env.CLAUDE_AUTOCOMPACT_PCT_OVERRIDE|info|view
        claude.idleCompact|Idle compaction|idleCompaction|toggle|toggle
        claude.memory|Auto memory|autoMemoryEnabled|toggle|toggle
        claude.memoryFolder|Memory folder|autoMemoryDirectory|info|never
        claude.mdExcludes|Excluded CLAUDE.md files|claudeMdExcludes|list|never
        claude.subagentModel|Subagent model|env.CLAUDE_CODE_SUBAGENT_MODEL|choice|edit
        claude.subagentEffort|Subagent effort|env.CLAUDE_CODE_SUBAGENT_EFFORT|info|view
        claude.agentFiles|Custom agents||list|view
        claude.startAgent|Starts as|agent|info|view
        claude.teammate|Teammate mode|teammateMode|info|view
        claude.bgIsolation|Background isolation|worktree.bgIsolation|info|view
        claude.crossSession|Cross-session messages|crossSessionInbound|info|view
        claude.agentView|Agent view off|disableAgentView|info|view
        claude.mode|Mode|permissions.defaultMode|choice|perm
        claude.allow|Allow|permissions.allow|list|perm
        claude.ask|Ask|permissions.ask|list|perm
        claude.deny|Deny|permissions.deny|list|perm
        claude.extraFolders|Extra folders|permissions.additionalDirectories|list|perm
        claude.blockBypass|Block bypass mode|permissions.disableBypassPermissionsMode|toggle|perm
        claude.autoModeOff|Auto mode off|disableAutoMode|info|view
        claude.denyNoPrompt|Deny instead of asking|permissions.denyInsteadOfPrompting|info|view
        claude.blockReads|Block reads outside the folder|permissions.blockReadsOutsideWorkingDirectories|info|view
        claude.blockWrites|Block writes outside the folder|permissions.blockWritesOutsideWorkingDirectories|info|view
        claude.warningHidden|Bypass warning hidden|skipDangerousModePermissionPrompt|info|never
        claude.autoRules|Auto mode rules|autoMode.environment|list|perm
        claude.sandbox|Sandbox|sandbox.enabled|info|view
        claude.sandboxNetwork|Sandbox network rules|sandbox.network|list|perm
        claude.sandboxFiles|Sandbox file rules|sandbox.filesystem|list|perm
        claude.plugins|Plugins|enabledPlugins|list|view
        claude.marketplaces|Extra marketplaces|extraKnownMarketplaces|list|never
        claude.projectMcp|All project MCP servers|enableAllProjectMcpServers|info|view
        claude.mcpOn|Approved project servers|enabledMcpjsonServers|list|view
        claude.mcpOff|Blocked project servers|disabledMcpjsonServers|list|view
        claude.hooks|Hooks|hooks|list|view
        claude.hooksOff|All hooks off|disableAllHooks|info|view
        claude.statusLine|Status line|statusLine|info|never
        claude.commitTrailer|Add Claude to commits|attribution.commit|toggle|toggle
        claude.prLine|Add Claude to pull requests|attribution.pr|toggle|toggle
        claude.coAuthored|Co-authored-by (old key)|includeCoAuthoredBy|info|view
        claude.notify|Notifications|preferredNotifChannel|choice|edit
        claude.outputStyle|Output style|outputStyle|info|view
        claude.remoteStart|Remote Control at startup|remoteControlAtStartup|info|view
        claude.remoteOff|Remote Control off|disableRemoteControl|info|view
        claude.retention|Keep transcripts|cleanupPeriodDays|info|view
        claude.telemetryOff|Telemetry off|env.DISABLE_TELEMETRY|info|view
        claude.doNotTrack|Do not track|env.DO_NOT_TRACK|info|view
        claude.errorsOff|Error reports off|env.DISABLE_ERROR_REPORTING|info|view
        claude.quietNetwork|Non-essential traffic off|env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC|info|view
        claude.updates|Update channel|autoUpdatesChannel|info|view
        claude.bedrock|Bedrock|env.CLAUDE_CODE_USE_BEDROCK|info|never
        claude.vertex|Vertex|env.CLAUDE_CODE_USE_VERTEX|info|never
        claude.endpoint|Custom endpoint|env.ANTHROPIC_BASE_URL|info|never
        claude.keyHelper|API key helper|apiKeyHelper|info|never
        """.split(separator: "\n").map(String.init))
    }

    @Test func codexRowsAreAsPinned() {
        #expect(lines(.codex) == """
        codex.model|Model|model|choice|edit
        codex.effort|Effort|model_reasoning_effort|choice|edit
        codex.planEffort|Plan mode effort|plan_mode_reasoning_effort|choice|edit
        codex.speed|Speed|service_tier|choice|edit
        codex.reviewModel|Review model|review_model|choice|edit
        codex.summary|Reasoning summary|model_reasoning_summary|info|view
        codex.verbosity|Verbosity|model_verbosity|info|view
        codex.compactAt|Compact at|model_auto_compact_token_limit|choice|edit
        codex.compactScope|Compaction counts|model_auto_compact_token_limit_scope|info|view
        codex.turnCompact|Compact after a turn|model_post_turn_compact_threshold_percent|info|view
        codex.window|Context window|model_context_window|info|view
        codex.toolOutput|Tool output limit|tool_output_token_limit|info|view
        codex.docBytes|Project doc limit|project_doc_max_bytes|info|view
        codex.docNames|Project doc names|project_doc_fallback_filenames|list|view
        codex.memories|Memories|features.memories|info|view
        codex.instructions|Custom instructions|developer_instructions|info|never
        codex.instructionsFile|Instructions file|model_instructions_file|info|never
        codex.compactPrompt|Compaction prompt|compact_prompt|info|never
        codex.subagentModel|Subagent model|agents.default_subagent_model|choice|edit
        codex.subagentEffort|Subagent effort|agents.default_subagent_reasoning_effort|choice|edit
        codex.maxThreads|Threads at once|agents.max_concurrent_threads_per_session|choice|edit
        codex.agentsOn|Subagents|agents.enabled|toggle|toggle
        codex.agentFiles|Custom agents||list|view
        codex.approval|Ask before acting|approval_policy|choice|perm
        codex.reviewer|Reviewed by|approvals_reviewer|choice|perm
        codex.profile|Permission profile|default_permissions|choice|perm
        codex.sandbox|Sandbox|sandbox_mode|info|view
        codex.sandboxNetwork|Network in the sandbox|sandbox_workspace_write.network_access|info|perm
        codex.sandboxFolders|Extra writable folders|sandbox_workspace_write.writable_roots|list|perm
        codex.rules|Rule files||list|perm
        codex.trusted|Folders with a trust setting|projects|list|view
        codex.autoReview|Auto review policy|auto_review.policy|info|view
        codex.shellEnv|Shell environment|shell_environment_policy.inherit|info|view
        codex.loginShell|Login shell|allow_login_shell|info|view
        codex.web|Web search|web_search|choice|edit
        codex.mcp|MCP server|mcp_servers.*.enabled|toggle|toggle
        codex.plugins|Plugins|plugins|list|view
        codex.apps|Apps|apps|list|view
        codex.features|Feature flags|features|list|view
        codex.notifyProgram|Notify program|notify|info|never
        codex.attribution|Commit attribution||info|view
        codex.notifications|Notifications|tui.notifications|toggle|toggle
        codex.notifyMethod|Notification method|tui.notification_method|info|view
        codex.notifyWhen|Notify when|tui.notification_condition|info|view
        codex.history|History|history.persistence|info|view
        codex.analytics|Analytics|analytics.enabled|info|view
        codex.feedback|Feedback|feedback.enabled|info|view
        codex.updateCheck|Update check|check_for_update_on_startup|info|view
        codex.telemetryExport|Telemetry export|otel.exporter|info|view
        codex.provider|Provider|model_provider|info|never
        codex.endpoint|Custom endpoint|openai_base_url|info|never
        codex.providers|Custom providers|model_providers|list|never
        """.split(separator: "\n").map(String.init))
    }

    @Test func idsAreUniquePrefixedByTheirHarnessAndFound() {
        let ids = HarnessCatalog.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        for setting in HarnessCatalog.all {
            #expect(setting.id.hasPrefix(setting.harness.rawValue + "."), "\(setting.id)")
            #expect(HarnessCatalog.setting(setting.id) == setting)
        }
        #expect(HarnessCatalog.setting("claude.nope") == nil)
        #expect(HarnessCatalog.setting("") == nil)
        #expect(HarnessCatalog.setting("model") == nil)
    }

    @Test(arguments: Harness.allCases) func everyGroupHasRowsForBothHarnesses(harness: Harness) {
        for group in HarnessGroup.allCases {
            #expect(!HarnessCatalog.settings(harness, group).isEmpty, "\(harness) has no \(group) row")
        }
    }

    @Test func groupsPartitionTheTableInOrder() {
        for harness in Harness.allCases {
            let regrouped = HarnessGroup.allCases.flatMap { HarnessCatalog.settings(harness, $0) }
            #expect(Set(regrouped.map(\.id)) == Set(HarnessCatalog.all.filter { $0.harness == harness }.map(\.id)))
            #expect(regrouped.count == HarnessCatalog.all.filter { $0.harness == harness }.count)
        }
        #expect(HarnessCatalog.settings(.claude, .model).map(\.id).first == "claude.model")
        #expect(HarnessCatalog.settings(.codex, .permissions).map(\.id)
            == ["codex.approval", "codex.reviewer", "codex.profile", "codex.sandbox", "codex.sandboxNetwork",
                "codex.sandboxFolders", "codex.rules", "codex.trusted", "codex.autoReview", "codex.shellEnv",
                "codex.loginShell"])
        #expect(HarnessCatalog.settings(.codex, .git).map(\.id) == ["codex.attribution"])
    }

    @Test func contextOpensWithCompactAtThenAutoCompact() {
        // The page's order: Compact at, Auto-compact, Idle compaction, Auto memory.
        let context = HarnessCatalog.settings(.claude, .context).map(\.id)
        #expect(context == ["claude.compactAt", "claude.compactAtModel", "claude.compactOn", "claude.compactPct",
                            "claude.idleCompact", "claude.memory", "claude.memoryFolder", "claude.mdExcludes"])
        let at = context.firstIndex(of: "claude.compactAt"), on = context.firstIndex(of: "claude.compactOn")
        #expect(at != nil && on != nil && at! < on!)
    }

    @Test func memberRowsAreExactlyTheEachPaths() {
        let each = HarnessCatalog.all.filter { $0.path.contains(.each) }.map(\.id)
        #expect(each == ["claude.effort", "claude.compactAtModel", "codex.mcp"])
        for setting in HarnessCatalog.all where setting.path.contains(.each) {
            #expect(setting.path.filter { $0 == .each }.count == 1)
            #expect(setting.path.first != .each && setting.path.last != .each, "\(setting.id)")
        }
    }

    @Test func rowsWithSeveralKeysKeepTheOthersInAlsoPaths() {
        let off = HarnessCatalog.setting("claude.autoModeOff")
        #expect(off?.alsoPaths == [[.key("permissions"), .key("disableAutoMode")]])
        let rules = HarnessCatalog.setting("claude.autoRules")
        #expect(rules?.alsoPaths.map(pathText) == ["autoMode.allow", "autoMode.soft_deny", "autoMode.hard_deny"])
        let withAlso = HarnessCatalog.all.filter { !$0.alsoPaths.isEmpty }.map(\.id)
        #expect(withAlso == ["claude.autoModeOff", "claude.autoRules"])
    }

    @Test func readsMatchTheTable() {
        func read(_ id: String) -> HarnessRead? { HarnessCatalog.setting(id)?.read }
        #expect(read("claude.agentFiles") == .fileNames(directory: "agents", suffix: ".md"))
        #expect(read("codex.agentFiles") == .fileNames(directory: "agents", suffix: ".toml"))
        #expect(read("codex.rules") == .fileNames(directory: "rules", suffix: ".rules"))
        #expect(read("codex.attribution") == .fixed("Set in your ChatGPT account. Bellhop can't read it."))
        #expect(read("claude.allow") == .merged)
        #expect(read("claude.plugins") == .enabledMembers)
        #expect(read("claude.hooks") == .count)
        #expect(read("claude.statusLine") == .presence)
        #expect(read("codex.telemetryExport") == .names)
    }

    @Test func overridesAndAppliesAreAsPinned() {
        func setting(_ id: String) -> HarnessSetting? { HarnessCatalog.setting(id) }
        #expect(setting("claude.model")?.envOverride == "ANTHROPIC_MODEL")
        #expect(setting("claude.effort")?.envOverride == "CLAUDE_CODE_EFFORT_LEVEL")
        #expect(HarnessCatalog.all.filter { $0.envOverride != nil }.map(\.id)
                == ["claude.model", "claude.effort", "claude.effortAll"])
        #expect(setting("claude.idleCompact")?.applies == .live)
        #expect(setting("claude.allow")?.applies == .live)
        #expect(setting("codex.mcp")?.applies == .reload)
        #expect(setting("codex.notifications")?.applies == .restart)
        #expect(setting("codex.model")?.applies == .newSessions)
        #expect(setting("claude.model")?.shownWhenUnset == true)
        #expect(setting("claude.effortAll")?.shownWhenUnset == false)
        #expect(setting("codex.sandbox")?.shownWhenUnset == true)
    }

    /// A row whose reading says "when set" appears only when some layer sets it
    /// (`shownWhenUnset` false); every other row is shown with nothing set.
    private static let shownOnlyWhenSet: Set<String> = [
        // Claude Code
        "claude.effortAll", "claude.allowedModels", "claude.blockedModels", "claude.compactPct",
        "claude.memoryFolder", "claude.mdExcludes", "claude.subagentEffort", "claude.startAgent",
        "claude.teammate", "claude.bgIsolation", "claude.crossSession", "claude.agentView",
        "claude.autoModeOff", "claude.denyNoPrompt", "claude.blockReads", "claude.blockWrites",
        "claude.warningHidden", "claude.sandboxNetwork", "claude.sandboxFiles", "claude.marketplaces",
        "claude.projectMcp", "claude.mcpOn", "claude.mcpOff", "claude.hooksOff", "claude.coAuthored",
        "claude.outputStyle", "claude.remoteStart", "claude.remoteOff", "claude.telemetryOff",
        "claude.doNotTrack", "claude.errorsOff", "claude.quietNetwork", "claude.bedrock", "claude.vertex",
        "claude.endpoint", "claude.keyHelper",
        // Codex
        "codex.summary", "codex.verbosity", "codex.compactScope", "codex.turnCompact", "codex.window",
        "codex.toolOutput", "codex.docBytes", "codex.docNames", "codex.memories", "codex.instructions",
        "codex.instructionsFile", "codex.compactPrompt", "codex.autoReview", "codex.shellEnv",
        "codex.loginShell", "codex.notifyProgram", "codex.notifyMethod", "codex.notifyWhen",
        "codex.telemetryExport", "codex.endpoint", "codex.providers",
    ]

    @Test func everyRowsShownWhenUnsetFollowsItsWhenSetNote() {
        let known = Set(HarnessCatalog.all.map(\.id))
        #expect(Self.shownOnlyWhenSet.isSubset(of: known), "a pinned id that is not in the catalog")
        for setting in HarnessCatalog.all {
            #expect(setting.shownWhenUnset == !Self.shownOnlyWhenSet.contains(setting.id), "\(setting.id)")
        }
    }

    @Test(arguments: ["claude.autoRules", "claude.statusLine", "codex.apps", "codex.features"])
    func aRowNotMarkedWhenSetShowsWithNothingSet(id: String) {
        #expect(HarnessCatalog.setting(id)?.shownWhenUnset == true)
    }

    // MARK: - Rules every row obeys

    @Test func tierAndWriteAgree() {
        for setting in HarnessCatalog.all {
            if setting.write != nil {
                #expect([HarnessTier.edit, .toggle, .perm].contains(setting.tier), "\(setting.id)")
            }
            if setting.tier == .view || setting.tier == .never {
                #expect(setting.write == nil, "\(setting.id)")
            }
        }
    }

    @Test func aTableRowWithAWriteOnAViewOrNeverTierWouldBeCaught() {
        // The agreement rule as a function, so the check above is shown to fail on a bad row.
        func agrees(_ setting: HarnessSetting) -> Bool {
            switch setting.tier {
            case .view, .never: return setting.write == nil
            case .edit, .toggle, .perm: return true
            }
        }
        let write = HarnessWrite(options: .fixed([]))
        #expect(!agrees(row("codex.bad", tier: .view, write: write)))
        #expect(!agrees(row("codex.bad", tier: .never, write: write)))
        #expect(agrees(row("codex.ok", tier: .edit, write: write)))
        #expect(agrees(row("codex.ok", tier: .view, write: nil)))
    }

    @Test func presenceAndCountReadsNeverHaveAWrite() {
        let guarded = HarnessCatalog.all.filter { $0.read == .presence || $0.read == .count }
        #expect(guarded.count >= 20)
        for setting in guarded { #expect(setting.write == nil, "\(setting.id)") }
    }

    @Test func onlyTheListedEntriesStartWithEnv() {
        let listed: Set<String> = [
            "claude.compactPct", "claude.subagentModel", "claude.subagentEffort", "claude.telemetryOff",
            "claude.doNotTrack", "claude.errorsOff", "claude.quietNetwork", "claude.bedrock", "claude.vertex",
            "claude.endpoint",
        ]
        let envRows = HarnessCatalog.all.filter { $0.path.first == .key("env") }
        #expect(Set(envRows.map(\.id)) == listed)
        #expect(envRows.allSatisfy { $0.harness == .claude && $0.path.count == 2 })
        #expect(HarnessCatalog.all.filter { $0.write != nil }.allSatisfy { $0.id == "claude.subagentModel" || $0.path.first != .key("env") })
    }

    @Test func sandboxAndTheCompactionPercentAreViewOnlyInformation() {
        for id in ["claude.compactPct", "codex.sandbox"] {
            let setting = HarnessCatalog.setting(id)
            #expect(setting?.kind == .info, "\(id)")
            #expect(setting?.tier == .view, "\(id)")
            #expect(setting?.write == nil, "\(id)")
        }
        #expect(HarnessCatalog.all.filter { $0.path.first == .key("sandbox_mode") }.allSatisfy { $0.write == nil })
        #expect(HarnessCatalog.setting("codex.sandbox")?.path == [.key("sandbox_mode")])
    }
}

@Suite struct HarnessCatalogWriteTests {
    /// Every row that can be written. Permission rows and rule lists are absent on purpose.
    static let writable: [String] = [
        "claude.model", "claude.effort", "claude.effortCap", "claude.fast", "claude.compactAt",
        "claude.compactAtModel", "claude.compactOn", "claude.idleCompact", "claude.memory",
        "claude.subagentModel", "claude.commitTrailer", "claude.prLine", "claude.notify",
        "codex.model", "codex.effort", "codex.planEffort", "codex.speed", "codex.reviewModel",
        "codex.compactAt", "codex.subagentModel", "codex.subagentEffort", "codex.maxThreads", "codex.agentsOn",
        "codex.web", "codex.mcp", "codex.notifications",
    ]

    private func writes(_ id: String) -> HarnessWrite? { HarnessCatalog.setting(id)?.write }

    private func fixed(_ id: String) -> [HarnessOption] {
        guard case .fixed(let options)? = writes(id)?.options else { return [] }
        return options
    }

    @Test func exactlyTheListedRowsAreWritable() {
        #expect(HarnessCatalog.all.filter { $0.write != nil }.map(\.id) == Self.writable)
    }

    @Test func everyEditAndToggleRowIsWritableAndNoPermissionRowIs() {
        for setting in HarnessCatalog.all {
            switch setting.tier {
            case .edit, .toggle: #expect(setting.write != nil, "\(setting.id) is waiting on nothing and must be writable")
            case .perm: #expect(setting.write == nil, "\(setting.id): permission writes are not enabled")
            case .view, .never: #expect(setting.write == nil, "\(setting.id)")
            }
        }
    }

    @Test func permissionAndRuleRowsStayReadOnly() {
        let ids = ["claude.mode", "claude.allow", "claude.ask", "claude.deny", "claude.extraFolders",
                   "claude.blockBypass", "claude.autoRules", "claude.sandboxNetwork", "claude.sandboxFiles",
                   "codex.approval", "codex.reviewer", "codex.profile", "codex.sandbox", "codex.sandboxNetwork",
                   "codex.sandboxFolders", "codex.rules"]
        for id in ids { #expect(writes(id) == nil, "\(id)") }
        #expect(HarnessCatalog.all.filter { $0.path.first == .key("permissions") }.allSatisfy { $0.write == nil })
        let keys: Set<String> = ["approval_policy", "sandbox_mode", "default_permissions", "approvals_reviewer"]
        for setting in HarnessCatalog.all {
            if case .key(let first)? = setting.path.first, keys.contains(first) { #expect(setting.write == nil, "\(setting.id)") }
        }
    }

    @Test func aRowThatRemovesItsKeyNamesTheEntryTheSameAsItsUnsetText() {
        for setting in HarnessCatalog.all {
            guard let name = setting.write?.unsetName else { continue }
            #expect(setting.unsetText == nil || setting.unsetText == name, "\(setting.id)")
        }
    }

    @Test func aMemberRowNeverCreatesAMemberAndNoOtherRowSaysSo() {
        for setting in HarnessCatalog.all {
            guard let write = setting.write else { continue }
            #expect(write.existingMembersOnly == setting.path.contains(.each), "\(setting.id)")
        }
    }

    @Test func aToggleSwitchesAndAChoiceChooses() {
        for setting in HarnessCatalog.all {
            guard let write = setting.write else { continue }
            if case .onOff = write.options {
                #expect(setting.kind == .toggle, "\(setting.id)")
                #expect(write.unsetName == nil, "\(setting.id): a switch has no separate unset entry")
            } else {
                #expect(setting.kind == .choice, "\(setting.id)")
            }
        }
    }

    @Test func exactlyTheseShippedRowsLoosen() {
        var loosening: [String: HarnessLoosens] = [:]
        for setting in HarnessCatalog.all {
            guard let write = setting.write, write.loosens != .never else { continue }
            loosening[setting.id] = write.loosens
        }
        #expect(loosening == ["codex.web": .toValue(.string("live")), "codex.mcp": .toValue(.bool(true))])
    }

    @Test func fixedChoicesHaveUniqueStringOrIntValuesAndNeverAnEmptyName() {
        for id in Self.writable {
            for option in fixed(id) {
                #expect(option.value != nil, "\(id): the unset entry comes from unsetName")
                #expect(!option.name.isEmpty, "\(id)")
            }
            let values = fixed(id).compactMap(\.value)
            #expect(values.count == Set(values.map { "\($0)" }).count, "\(id)")
        }
    }

    @Test func rowsThatFollowAModelNameARealRow() {
        for id in Self.writable {
            switch writes(id)?.options {
            case .efforts(let model)?, .serviceTiers(let model)?:
                #expect(HarnessCatalog.setting(model)?.write?.options == .models, "\(id) follows \(model)")
            default: break
            }
        }
    }

    @Test func claudeEffortOffersTheFourDocumentedLevelsAndTheCapAlsoOffersMax() {
        #expect(strings(fixed("claude.effort")) == ["low", "medium", "high", "xhigh"])
        #expect(fixed("claude.effort").map(\.name) == ["Low", "Medium", "High", "Extra high"])
        #expect(strings(fixed("claude.effortCap")) == ["low", "medium", "high", "xhigh", "max"])
        #expect(writes("claude.effortCap")?.unsetName == "None")
        #expect(writes("claude.effort")?.unsetName == "Default")
    }

    @Test func autoIsOfferedForAModelsCompactionWindowAndNotForTheTopLevelOne() {
        let counts: [HarnessValue?] = [100_000, 150_000, 200_000, 300_000, 400_000, 500_000, 750_000].map { .int($0) }
        #expect(fixed("claude.compactAt").map(\.value) == counts)
        #expect(fixed("claude.compactAtModel").map(\.value) == [.string("auto")] + counts)
        #expect(fixed("codex.compactAt").map(\.value) == counts)
        #expect(fixed("claude.compactAt").map(\.name) == ["100,000", "150,000", "200,000", "300,000", "400,000", "500,000", "750,000"])
        #expect(fixed("claude.compactAtModel").first?.name == "Auto")
    }

    @Test func switchesWriteTheSidesTheHarnessDocuments() {
        func sides(_ id: String) -> (HarnessSide, HarnessSide)? {
            guard case .onOff(let on, let off)? = writes(id)?.options else { return nil }
            return (on, off)
        }
        for id in ["claude.compactOn", "claude.idleCompact", "claude.memory", "codex.agentsOn"] {
            #expect(sides(id)?.0 == .remove && sides(id)?.1 == .write(.bool(false)), "\(id)")
        }
        #expect(sides("claude.fast")?.0 == .write(.bool(true)) && sides("claude.fast")?.1 == .remove)
        for id in ["claude.commitTrailer", "claude.prLine"] {
            #expect(sides(id)?.0 == .remove && sides(id)?.1 == .write(.string("")), "\(id)")
        }
        for id in ["codex.mcp", "codex.notifications"] {
            #expect(sides(id)?.0 == .write(.bool(true)) && sides(id)?.1 == .write(.bool(false)), "\(id)")
        }
    }

    @Test func notificationChannelsAreTheDocumentedOnesTheRowOffers() {
        #expect(strings(fixed("claude.notify")) == ["auto", "terminal_bell", "iterm2", "kitty", "ghostty", "notifications_disabled"])
        #expect(fixed("claude.notify").map(\.name) == ["Automatic", "Terminal bell", "iTerm2", "Kitty", "Ghostty", "Off"])
    }

    @Test func codexWebSearchAndThreadsAreTheDocumentedValues() {
        #expect(strings(fixed("codex.web")) == ["disabled", "cached", "indexed", "live"])
        #expect(fixed("codex.maxThreads").map(\.value) == [1, 2, 3, 4, 6, 8].map { HarnessValue.int($0) })
        #expect(writes("codex.maxThreads")?.unsetName == "Codex decides")
    }

    @Test func theSubagentModelRowsWriteTheNamedKeysOnly() {
        #expect(HarnessCatalog.setting("claude.subagentModel")?.path == [.key("env"), .key("CLAUDE_CODE_SUBAGENT_MODEL")])
        #expect(HarnessCatalog.setting("claude.subagentEffort")?.write == nil)
        #expect(HarnessCatalog.setting("claude.compactPct")?.write == nil)
        #expect(HarnessCatalog.setting("codex.sandbox")?.write == nil)
    }
}

@Suite struct HarnessCatalogAliasTests {
    /// The picker lists these in this order, and `TaskModelCatalogOptionsTests` feeds the same
    /// cases through `family` by way of `isDenied`.
    @Test func aliasListKeepsThePickersOrder() {
        #expect(ClaudeModelAliases.aliases == ["opus", "sonnet", "haiku", "fable"])
    }

    @Test(arguments: [
        ("opus", "opus"), ("sonnet", "sonnet"), ("haiku", "haiku"), ("fable", "fable"),
        ("OPUS", "opus"), (" opus ", "opus"),
        ("claude-opus-5-5", "opus"), ("claude-sonnet-5-5", "sonnet"), ("claude-haiku-5-5", "haiku"),
        ("claude-opus-4-1-20250805", "opus"), ("claude-sonnet-4-6[1m]", "sonnet"),
        ("Claude-Opus-5-5[1m]", "opus"), ("claude-fable-1", "fable"),
    ]) func familyOfAnAliasOrAClaudeID(id: String, expected: String) {
        #expect(ClaudeModelAliases.family(of: id) == expected)
    }

    @Test(arguments: [
        "", "claude", "claude-opus", "claude-5-5", "gpt-5", "my-gateway-model", "opus-5-5", "claude-mistral-1",
        "anthropic-opus-1", "opuss",
    ]) func noFamilyForAnythingElse(id: String) {
        #expect(ClaudeModelAliases.family(of: id) == nil)
    }
}

@Suite struct HarnessCatalogOptionsTests {
    private let on = HarnessSide.write(.bool(true))

    private func codex(models: [HarnessModel] = [], readings: [HarnessReading] = [], profiles: [HarnessProfile] = [],
                       requirements: HarnessRequirements? = nil) -> HarnessSnapshot {
        HarnessSnapshot(harness: .codex, models: models, profiles: profiles, requirements: requirements)
            .with(readings: readings)
    }

    private func claude(readings: [HarnessReading] = []) -> HarnessSnapshot {
        HarnessSnapshot(harness: .claude).with(readings: readings)
    }

    private let sol = HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "xhigh"],
                                   defaultEffort: "medium", tiers: [HarnessOptionName(id: "fast", name: "Fast")],
                                   isDefault: true)
    private let astra = HarnessModel(id: "gpt-6.2-astra", name: "GPT-6.2-Astra", efforts: ["high"], tiers: [])

    // MARK: Rows with no write

    @Test func aRowWithNoWriteHasNoChoices() {
        for setting in HarnessCatalog.all where setting.write == nil {
            let snapshot = HarnessSnapshot(harness: setting.harness)
            #expect(HarnessCatalog.options(for: setting, instance: nil, in: snapshot).isEmpty, "\(setting.id)")
        }
    }

    @Test func membersHaveNoChoicesOfTheirOwn() {
        let setting = row("claude.allow", .claude, write: HarnessWrite(options: .members, unsetName: "x"))
        #expect(HarnessCatalog.options(for: setting, instance: nil, in: claude()).isEmpty)
    }

    // MARK: Fixed lists and requirements

    private func approval(unset: String? = nil) -> HarnessSetting {
        row("codex.approval", path: [.key("approval_policy")], tier: .perm, write: HarnessWrite(
            options: .fixed([HarnessOption(value: .string("untrusted"), name: "Untrusted"),
                             HarnessOption(value: .string("on-request"), name: "On request")]), unsetName: unset))
    }

    @Test func fixedListComesWithItsUnsetEntryFirst() {
        let options = HarnessCatalog.options(for: approval(unset: "Default"), instance: nil, in: codex())
        #expect(values(options) == [nil, .string("untrusted"), .string("on-request")])
        #expect(options.first?.name == "Default")
        #expect(values(HarnessCatalog.options(for: approval(), instance: nil, in: codex()))
            == [.string("untrusted"), .string("on-request")])
    }

    @Test func requirementsNarrowApprovalPoliciesAndANilListRestrictsNothing() {
        let narrowed = codex(requirements: HarnessRequirements(allowedApprovalPolicies: ["on-request"]))
        #expect(values(HarnessCatalog.options(for: approval(unset: "Default"), instance: nil, in: narrowed))
            == [nil, .string("on-request")])
        let none = codex(requirements: HarnessRequirements(allowedApprovalPolicies: []))
        #expect(values(HarnessCatalog.options(for: approval(), instance: nil, in: none)).isEmpty)
        let open = codex(requirements: HarnessRequirements(allowedWebSearchModes: ["live"]))
        #expect(HarnessCatalog.options(for: approval(), instance: nil, in: open).count == 2)
        #expect(HarnessCatalog.options(for: approval(), instance: nil, in: codex(requirements: HarnessRequirements())).count == 2)
    }

    @Test func requirementsNarrowWebSearchAndNothingElse() {
        let web = row("codex.web", path: [.key("web_search")], write: HarnessWrite(options: .fixed(
            ["disabled", "cached", "indexed", "live"].map { HarnessOption(value: .string($0), name: $0) })))
        let narrowed = codex(requirements: HarnessRequirements(allowedWebSearchModes: ["disabled", "cached"]))
        #expect(strings(HarnessCatalog.options(for: web, instance: nil, in: narrowed)) == ["disabled", "cached"])
        // A row at another key keeps every value, whatever the lists say.
        let other = row("codex.other", path: [.key("model_verbosity")], write: HarnessWrite(options: .fixed(
            ["low", "high"].map { HarnessOption(value: .string($0), name: $0) })))
        #expect(HarnessCatalog.options(for: other, instance: nil, in: narrowed).count == 2)
        // `sandbox_mode`'s list is shown only; it narrows no choice.
        let sandbox = row("codex.sandbox", path: [.key("sandbox_mode")], write: HarnessWrite(options: .fixed(
            ["read-only", "workspace-write"].map { HarnessOption(value: .string($0), name: $0) })))
        let sandboxed = codex(requirements: HarnessRequirements(allowedSandboxModes: ["read-only"]))
        #expect(HarnessCatalog.options(for: sandbox, instance: nil, in: sandboxed).count == 2)
        // Claude has no requirements, and a Claude row at the same key is untouched.
        let claudeWeb = row("claude.web", .claude, path: [.key("web_search")], write: HarnessWrite(options: .fixed(
            ["disabled", "live"].map { HarnessOption(value: .string($0), name: $0) })))
        let withLists = HarnessSnapshot(harness: .claude, requirements: HarnessRequirements(allowedWebSearchModes: []))
        #expect(HarnessCatalog.options(for: claudeWeb, instance: nil, in: withLists).count == 2)
    }

    // MARK: Models

    @Test func codexModelsComeFromModelListAndKeepAHandSetValueOnce() {
        let setting = row("codex.model", path: [.key("model")], write: HarnessWrite(options: .models, unsetName: "Default"))
        let plain = codex(models: [sol, astra])
        let options = HarnessCatalog.options(for: setting, instance: nil, in: plain)
        #expect(strings(options) == [nil, "gpt-6.2-sol", "gpt-6.2-astra"])
        #expect(options[1].name == "GPT-6.2-Sol")

        let known = codex(models: [sol], readings: [reading("codex.model", user: .string("gpt-6.2-sol"))])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: known)) == [nil, "gpt-6.2-sol"])

        let handSet = codex(models: [sol], readings: [reading("codex.model", user: .string("my-model"))])
        let kept = HarnessCatalog.options(for: setting, instance: nil, in: handSet)
        #expect(strings(kept) == [nil, "gpt-6.2-sol", "my-model"])
        #expect(kept.last?.name == "my-model")

        // Only the user's own layer counts as the value a write replaces.
        let project = HarnessReading(id: "codex.model", value: .string("from-project"), origin: .project,
                                     layers: [HarnessLayerValue(layer: .project, value: .string("from-project"))])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: codex(models: [sol], readings: [project])))
            == [nil, "gpt-6.2-sol"])
    }

    @Test func modelIDsThatCouldNotBeFlagValuesAreNeverOffered() {
        let setting = row("codex.model", path: [.key("model")], write: HarnessWrite(options: .models))
        let hostile = ["--permission-mode", "bad id", "a\"b", "a\nb", "", String(repeating: "m", count: 129), "ünï"]
        let models = hostile.map { HarnessModel(id: $0, name: $0) } + [HarnessModel(id: "gpt-6.2-sol", name: "Sol")]
        let snapshot = codex(models: models, readings: [reading("codex.model", user: .string("--x"))])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: snapshot)) == ["gpt-6.2-sol"])
    }

    // MARK: Codex efforts and service tiers

    private func effort(of model: String = "codex.model", unset: String? = "Default") -> HarnessSetting {
        row("codex.effort", path: [.key("model_reasoning_effort")],
            write: HarnessWrite(options: .efforts(ofModel: model), unsetName: unset))
    }

    @Test func effortsFollowTheModelInEffect() {
        let snapshot = codex(models: [sol, astra], readings: [reading("codex.model", effective: .string("gpt-6.2-astra"))])
        let options = HarnessCatalog.options(for: effort(), instance: nil, in: snapshot)
        #expect(strings(options) == [nil, "high"])
        #expect(options.last?.name == "High")
    }

    @Test func effortsFollowTheDefaultModelWhenNoneIsSet() {
        let options = HarnessCatalog.options(for: effort(), instance: nil, in: codex(models: [astra, sol]))
        #expect(strings(options) == [nil, "low", "medium", "xhigh"])
        #expect(options.map(\.name) == ["Default", "Low", "Medium", "Extra high"])
    }

    @Test func anUnknownModelYieldsOnlyTheCurrentValue() {
        let readings = [reading("codex.model", effective: .string("gone-model")),
                        reading("codex.effort", user: .string("high"))]
        let options = HarnessCatalog.options(for: effort(), instance: nil, in: codex(models: [sol, astra], readings: readings))
        #expect(strings(options) == [nil, "high"])
        let bare = codex(models: [sol], readings: [reading("codex.model", effective: .string("gone-model"))])
        #expect(strings(HarnessCatalog.options(for: effort(), instance: nil, in: bare)) == [nil])
    }

    @Test func noDefaultModelAndNoModelYieldsOnlyTheCurrentValue() {
        let noDefault = codex(models: [astra], readings: [reading("codex.effort", user: .string("low"))])
        #expect(strings(HarnessCatalog.options(for: effort(), instance: nil, in: noDefault)) == [nil, "low"])
    }

    @Test func aHandSetEffortThatTheModelDoesNotListIsKeptAfterTheListedOnes() {
        let readings = [reading("codex.effort", user: .string("max"))]
        let options = HarnessCatalog.options(for: effort(), instance: nil, in: codex(models: [sol], readings: readings))
        #expect(strings(options) == [nil, "low", "medium", "xhigh", "max"])
    }

    @Test func effortWordsAreCheckedAndHostileOnesDropped() {
        let hostile = HarnessModel(id: "m", name: "M", efforts: ["low", "Low", "9x", "a b", "", "x\n", String(repeating: "a", count: 33)],
                                   isDefault: true)
        let readings = [reading("codex.effort", user: .string("ev\"il"))]
        let options = HarnessCatalog.options(for: effort(unset: nil), instance: nil, in: codex(models: [hostile], readings: readings))
        #expect(strings(options) == ["low"])
    }

    @Test func subagentEffortFollowsTheSubagentModelThenTheSessionThenTheDefault() {
        let setting = effort(of: "codex.subagentModel")
        let models = [sol, astra]
        let both = codex(models: models, readings: [reading("codex.subagentModel", effective: .string("gpt-6.2-astra")),
                                                    reading("codex.model", effective: .string("gpt-6.2-sol"))])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: both)) == [nil, "high"])
        let session = codex(models: models, readings: [reading("codex.model", effective: .string("gpt-6.2-astra"))])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: session)) == [nil, "high"])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: codex(models: models)))
            == [nil, "low", "medium", "xhigh"])
    }

    @Test func serviceTiersFollowTheModelToo() {
        let setting = row("codex.speed", path: [.key("service_tier")],
                          write: HarnessWrite(options: .serviceTiers(ofModel: "codex.model"), unsetName: "Default"))
        let options = HarnessCatalog.options(for: setting, instance: nil, in: codex(models: [astra, sol]))
        #expect(strings(options) == [nil, "fast"])
        #expect(options.last?.name == "Fast")
        let astraOnly = codex(models: [astra, sol], readings: [reading("codex.model", effective: .string("gpt-6.2-astra"))])
        #expect(strings(HarnessCatalog.options(for: setting, instance: nil, in: astraOnly)) == [nil])
        let unnamed = HarnessModel(id: "m", name: "M", tiers: [HarnessOptionName(id: "flex", name: "")], isDefault: true)
        #expect(HarnessCatalog.options(for: setting, instance: nil, in: codex(models: [unnamed])).last?.name == "flex")
    }

    // MARK: Claude models

    private func claudeModel() -> HarnessSetting {
        row("claude.model", .claude, path: [.key("model")], write: HarnessWrite(options: .models, unsetName: "Default"))
    }

    @Test func claudeModelsAreTheAliasesInOrder() {
        let options = HarnessCatalog.options(for: claudeModel(), instance: nil, in: claude())
        #expect(strings(options) == [nil, "opus", "sonnet", "haiku", "fable"])
        #expect(options.map(\.name) == ["Default", "Opus", "Sonnet", "Haiku", "Fable"])
    }

    @Test func claudeModelsAddTheModelSettingsKeysAndTheCurrentValueOnceEach() {
        let readings = [
            reading("claude.effort", instance: "claude-opus-5-5", user: .string("high")),
            reading("claude.compactAtModel", instance: "claude-opus-5-5", user: .int(200_000)),
            reading("claude.compactAtModel", instance: "claude-haiku-5-5", user: .int(100_000)),
            reading("claude.model", user: .string("claude-sonnet-5-5")),
        ]
        let options = HarnessCatalog.options(for: claudeModel(), instance: nil, in: claude(readings: readings))
        #expect(strings(options) == [nil, "opus", "sonnet", "haiku", "fable", "claude-opus-5-5", "claude-haiku-5-5", "claude-sonnet-5-5"])
        let alias = claude(readings: [reading("claude.model", user: .string("OPUS"))])
        #expect(strings(HarnessCatalog.options(for: claudeModel(), instance: nil, in: alias)).count == 5)
    }

    @Test func claudeModelsHonourTheDenyListLikeTheModelPicker() {
        func ids(denied: [String], extra: [HarnessReading] = []) -> [String?] {
            let readings = [reading("claude.blockedModels", effective: .list(denied))] + extra
            return strings(HarnessCatalog.options(for: claudeModel(), instance: nil, in: claude(readings: readings)))
        }
        #expect(ids(denied: ["opus", "fable"]) == [nil, "sonnet", "haiku"])
        #expect(ids(denied: ["OPUS"]) == [nil, "sonnet", "haiku", "fable"])
        #expect(ids(denied: ["claude-opus-4-1-20250805"]) == [nil, "sonnet", "haiku", "fable"])
        #expect(ids(denied: ["claude-sonnet-4-6[1m]"]) == [nil, "opus", "haiku", "fable"])
        #expect(ids(denied: []) == [nil, "opus", "sonnet", "haiku", "fable"])
        let inUse = [reading("claude.model", user: .string("claude-opus-5-5"))]
        #expect(ids(denied: ["opus"], extra: inUse) == [nil, "sonnet", "haiku", "fable"])
        // A denied full ID hides its family's alias, but not another version of the family.
        #expect(ids(denied: ["claude-opus-4-1"], extra: inUse) == [nil, "sonnet", "haiku", "fable", "claude-opus-5-5"])
    }

    @Test func claudeModelsHonourTheAllowListAndDenyWinsOverIt() {
        func ids(allowed: [String], denied: [String] = [], extra: [HarnessReading] = []) -> [String?] {
            let readings = [reading("claude.allowedModels", effective: .list(allowed)),
                            reading("claude.blockedModels", effective: .list(denied))] + extra
            return strings(HarnessCatalog.options(for: claudeModel(), instance: nil, in: claude(readings: readings)))
        }
        #expect(ids(allowed: ["haiku", "sonnet"]) == [nil, "sonnet", "haiku"])
        #expect(ids(allowed: ["claude-opus-5-5", "sonnet"]) == [nil, "sonnet", "claude-opus-5-5"])
        #expect(ids(allowed: []) == [nil])
        #expect(ids(allowed: ["opus", "sonnet", "claude-opus-4-1"], denied: ["opus"]) == [nil, "sonnet"])
        #expect(ids(allowed: ["--permission-mode", "opus", "bad id", "claude-opus-5-5", "\"quoted\""])
            == [nil, "opus", "claude-opus-5-5"])
        // A value the allow-list does not name is not offered, and neither is a modelSettings key it omits.
        let outside = [reading("claude.model", user: .string("my-model")),
                       reading("claude.effort", instance: "claude-haiku-5-5", user: .string("low"))]
        #expect(ids(allowed: ["sonnet"], extra: outside) == [nil, "sonnet"])
        let inside = [reading("claude.model", user: .string("sonnet"))]
        #expect(ids(allowed: ["sonnet"], extra: inside) == [nil, "sonnet"])
    }

    // MARK: Profiles

    private func profile() -> HarnessSetting {
        row("codex.profile", path: [.key("default_permissions")], tier: .perm, write: HarnessWrite(options: .profiles))
    }

    private let profiles = [
        HarnessProfile(id: "team", allowed: true),
        HarnessProfile(id: ":workspace", allowed: true),
        HarnessProfile(id: ":danger-full-access", allowed: true),
        HarnessProfile(id: ":read-only", allowed: true),
        HarnessProfile(id: "closed", allowed: false),
        HarnessProfile(id: "bad id", allowed: true),
        HarnessProfile(id: "a:b", allowed: true),
        HarnessProfile(id: "", allowed: true),
    ]

    @Test func profilesDropFullAccessAndWhatIsNotAllowedAndListBuiltInsFirst() {
        let options = HarnessCatalog.options(for: profile(), instance: nil, in: codex(profiles: profiles))
        #expect(strings(options) == [":workspace", ":read-only", "team"])
        #expect(options.map(\.name) == ["Workspace", "Read only", "team"])
    }

    @Test func requirementsNarrowProfilesByTheirOwnMap() {
        let map = ["team": true, ":workspace": false, ":read-only": true, "closed": true]
        let narrowed = codex(profiles: profiles, requirements: HarnessRequirements(allowedPermissionProfiles: map))
        // `:workspace` is mapped false and dropped; `closed` is allowed by the map but not by the list.
        #expect(strings(HarnessCatalog.options(for: profile(), instance: nil, in: narrowed)) == [":read-only", "team"])
        let missing = codex(profiles: profiles, requirements: HarnessRequirements(allowedPermissionProfiles: [":read-only": true]))
        #expect(strings(HarnessCatalog.options(for: profile(), instance: nil, in: missing)) == [":read-only"])
        let empty = codex(profiles: profiles, requirements: HarnessRequirements(allowedPermissionProfiles: [:]))
        #expect(HarnessCatalog.options(for: profile(), instance: nil, in: empty).isEmpty)
        let open = codex(profiles: profiles, requirements: HarnessRequirements(allowedApprovalPolicies: []))
        #expect(HarnessCatalog.options(for: profile(), instance: nil, in: open).count == 3)
    }

    @Test func aHandSetProfileIsNotAddedAsATarget() {
        let snapshot = codex(readings: [reading("codex.profile", user: .string(":danger-full-access"))], profiles: profiles)
        #expect(!strings(HarnessCatalog.options(for: profile(), instance: nil, in: snapshot)).contains(":danger-full-access"))
    }

    // MARK: Toggles

    @Test func aToggleOffersItsTwoSides() {
        let setting = row("claude.fast", .claude, write: HarnessWrite(options: .onOff(on: on, off: .remove)))
        let options = HarnessCatalog.options(for: setting, instance: nil, in: claude())
        #expect(values(options) == [.bool(true), nil])
        #expect(options.map(\.name) == ["On", "Off"])
        let swapped = row("claude.compactOn", .claude, write: HarnessWrite(options: .onOff(on: .remove, off: .write(.bool(false)))))
        #expect(values(HarnessCatalog.options(for: swapped, instance: nil, in: claude())) == [nil, .bool(false)])
    }

    @Test func aOneWaySwitchOffersOnlyItsOnSide() {
        let setting = row("claude.blockBypass", .claude, tier: .perm, write: HarnessWrite(
            options: .onOff(on: .write(.string("disable")), off: .notOffered)))
        let options = HarnessCatalog.options(for: setting, instance: nil, in: claude())
        #expect(values(options) == [.string("disable")])
        #expect(options.map(\.name) == ["On"])
        let neither = row("claude.x", .claude, write: HarnessWrite(options: .onOff(on: .notOffered, off: .notOffered)))
        #expect(HarnessCatalog.options(for: neither, instance: nil, in: claude()).isEmpty)
    }

    @Test func aMemberRowReadsTheCurrentValueOfItsOwnMember() {
        let setting = row("claude.effort", .claude, path: [.key("modelSettings"), .each, .key("effortLevel")],
                          write: HarnessWrite(options: .models, existingMembersOnly: true))
        let readings = [reading("claude.effort", instance: "claude-opus-5-5", user: .string("claude-haiku-5-5")),
                        reading("claude.effort", instance: "claude-haiku-5-5", user: .string("other-id"))]
        let options = HarnessCatalog.options(for: setting, instance: "claude-haiku-5-5", in: claude(readings: readings))
        #expect(strings(options).last == "other-id")
        #expect(strings(options).contains("claude-opus-5-5"))
    }
}

@Suite struct HarnessCatalogLoosensTests {
    private let modeRanks: [String: Int] = ["plan": 0, "default": 1, "manual": 1, "acceptEdits": 2, "auto": 3, "bypassPermissions": 4]

    private func mode() -> HarnessSetting {
        row("claude.mode", .claude, tier: .perm, write: HarnessWrite(
            options: .fixed([]), loosens: .byRank(modeRanks, unset: 1)))
    }

    private func approval() -> HarnessSetting {
        row("codex.approval", tier: .perm, write: HarnessWrite(
            options: .fixed([]), loosens: .byRank(["untrusted": 0, "on-request": 1, "never": 2], unset: nil)))
    }

    private func profile() -> HarnessSetting {
        row("codex.profile", tier: .perm, write: HarnessWrite(
            options: .profiles, loosens: .byRank([":read-only": 0, ":workspace": 1, ":danger-full-access": 2], unset: nil)))
    }

    private func s(_ text: String?) -> HarnessValue? { text.map { .string($0) } }

    @Test(arguments: [
        // A lower rank with both ends ranked is the one tightening.
        ("acceptEdits", "plan", false), ("auto", "default", false), ("auto", "manual", false),
        ("bypassPermissions", "acceptEdits", false),
        // A higher rank, the same rank and the very same value all loosen.
        ("plan", "acceptEdits", true), ("acceptEdits", "bypassPermissions", true),
        ("default", "manual", true), ("manual", "default", true), ("plan", "plan", true),
        // A hand-set value Bellhop cannot rank, on either end.
        ("dontAsk", "plan", true), ("plan", "dontAsk", true), ("dontAsk", "dontAsk", true),
    ] as [(String, String, Bool)]) func claudeModeByRank(from: String, to: String, loosens: Bool) {
        #expect(HarnessCatalog.loosens(mode(), from: s(from), to: s(to)) == loosens)
    }

    @Test func tighteningIsOnlyALowerRankWithBothEndsRanked() {
        #expect(!HarnessCatalog.loosens(mode(), from: s("acceptEdits"), to: s("plan")))
        #expect(!HarnessCatalog.loosens(mode(), from: s("auto"), to: s("default")))
        #expect(!HarnessCatalog.loosens(mode(), from: s("bypassPermissions"), to: s("acceptEdits")))
        #expect(HarnessCatalog.loosens(mode(), from: s("plan"), to: s("acceptEdits")))
        #expect(HarnessCatalog.loosens(mode(), from: s("acceptEdits"), to: s("bypassPermissions")))
        // The same rank, and the very same value, is not a tightening.
        #expect(HarnessCatalog.loosens(mode(), from: s("default"), to: s("manual")))
        #expect(HarnessCatalog.loosens(mode(), from: s("plan"), to: s("plan")))
    }

    @Test func aValueBellhopCannotRankLoosensInBothDirections() {
        #expect(HarnessCatalog.loosens(mode(), from: s("dontAsk"), to: s("plan")))
        #expect(HarnessCatalog.loosens(mode(), from: s("plan"), to: s("dontAsk")))
        #expect(HarnessCatalog.loosens(mode(), from: s("plan"), to: .bool(true)))
        #expect(HarnessCatalog.loosens(mode(), from: .list(["plan"]), to: s("plan")))
        #expect(HarnessCatalog.loosens(mode(), from: s(""), to: s("plan")))
    }

    @Test func theUnsetStateHasTheRankTheRowGivesIt() {
        // Claude Mode: unset is Ask, rank 1.
        #expect(!HarnessCatalog.loosens(mode(), from: nil, to: s("plan")))
        #expect(HarnessCatalog.loosens(mode(), from: nil, to: s("acceptEdits")))
        #expect(!HarnessCatalog.loosens(mode(), from: s("auto"), to: nil))
        #expect(HarnessCatalog.loosens(mode(), from: s("plan"), to: nil))
        #expect(HarnessCatalog.loosens(mode(), from: nil, to: nil))
    }

    @Test func anUnrankedUnsetStateAlwaysLoosens() {
        #expect(HarnessCatalog.loosens(approval(), from: nil, to: s("untrusted")))
        #expect(HarnessCatalog.loosens(approval(), from: nil, to: s("on-request")))
        #expect(HarnessCatalog.loosens(approval(), from: s("on-request"), to: nil))
        #expect(!HarnessCatalog.loosens(approval(), from: s("never"), to: s("on-request")))
        #expect(!HarnessCatalog.loosens(approval(), from: s("on-request"), to: s("untrusted")))
        #expect(HarnessCatalog.loosens(approval(), from: s("on-request"), to: s("never")))
        let granular = HarnessValue.string("granular")
        #expect(HarnessCatalog.loosens(approval(), from: granular, to: s("on-request")))
    }

    @Test func aNamedProfileIsNeverRankedSoAnyChangeToOrFromItLoosens() {
        #expect(HarnessCatalog.loosens(profile(), from: s("team"), to: s(":read-only")))
        #expect(HarnessCatalog.loosens(profile(), from: s(":read-only"), to: s("team")))
        #expect(HarnessCatalog.loosens(profile(), from: s("team"), to: s("other")))
        #expect(!HarnessCatalog.loosens(profile(), from: s(":workspace"), to: s(":read-only")))
        #expect(HarnessCatalog.loosens(profile(), from: s(":read-only"), to: s(":workspace")))
        #expect(!HarnessCatalog.loosens(profile(), from: s(":danger-full-access"), to: s(":workspace")))
        #expect(HarnessCatalog.loosens(profile(), from: nil, to: s(":read-only")))
    }

    private func shipped(_ id: String) throws -> HarnessSetting { try #require(HarnessCatalog.setting(id)) }

    @Test(arguments: [
        // Web search loosens only on the way to live, from any other value, the unset state included.
        (nil, "live", true), ("disabled", "live", true), ("cached", "live", true), ("indexed", "live", true),
        ("live", "cached", false), ("live", "disabled", false), ("live", "indexed", false), ("live", nil, false),
        ("cached", "indexed", false), ("disabled", "cached", false), (nil, "cached", false),
        // Default can supply live from another layer or the harness, so leaving a value for it loosens,
        // unless the user's value is already live.
        ("disabled", nil, true), ("cached", nil, true), ("indexed", nil, true), (nil, nil, true),
        // Staying on live is no change, so nothing widens.
        ("live", "live", false),
    ] as [(String?, String?, Bool)])
    func webSearchLoosensOnlyOnTheWayToLive(from: String?, to: String?, loosens: Bool) throws {
        #expect(HarnessCatalog.loosens(try shipped("codex.web"), from: s(from), to: s(to)) == loosens)
    }

    @Test(arguments: [
        // A server loosens only when it goes from off to on.
        (false, true, true), (true, false, false), (true, true, false), (false, false, false),
    ] as [(Bool, Bool, Bool)])
    func anMCPServerLoosensOnlyWhenTurnedOn(from: Bool, to: Bool, loosens: Bool) throws {
        #expect(HarnessCatalog.loosens(try shipped("codex.mcp"), from: .bool(from), to: .bool(to)) == loosens)
    }

    @Test func aServerWithNoValueInTheFileLoosensWhenTurnedOnAndNotWhenTurnedOff() throws {
        #expect(HarnessCatalog.loosens(try shipped("codex.mcp"), from: nil, to: .bool(true)))
        #expect(!HarnessCatalog.loosens(try shipped("codex.mcp"), from: nil, to: .bool(false)))
    }

    @Test func removingAServersEnabledKeyLoosensBecauseTheDefaultIsOn() throws {
        // `enabled = false` removed: the server then runs by default.
        #expect(HarnessCatalog.loosens(try shipped("codex.mcp"), from: .bool(false), to: nil))
        #expect(!HarnessCatalog.loosens(try shipped("codex.mcp"), from: .bool(true), to: nil), "already on")
    }

    @Test func aValueOfTheWrongKindNeverMatchesTheWideningOne() throws {
        #expect(!HarnessCatalog.loosens(try shipped("codex.web"), from: nil, to: .bool(true)))
        #expect(!HarnessCatalog.loosens(try shipped("codex.mcp"), from: nil, to: .string("live")))
    }

    @Test func everyOtherShippedRowStaysTightOrNeutralInBothDirections() throws {
        let widening: Set<String> = ["codex.web", "codex.mcp"]
        let values: [HarnessValue?] = [nil, .string("live"), .bool(true), .bool(false), .int(8)]
        for setting in HarnessCatalog.all where !widening.contains(setting.id) {
            for from in values {
                for to in values {
                    #expect(!HarnessCatalog.loosens(setting, from: from, to: to), "\(setting.id)")
                }
            }
        }
    }

    @Test func neverRowsAndRowsWithNoWriteDoNotLoosen() {
        let never = row("claude.model", .claude, write: HarnessWrite(options: .models, loosens: .never))
        #expect(!HarnessCatalog.loosens(never, from: s("opus"), to: s("haiku")))
        #expect(!HarnessCatalog.loosens(never, from: nil, to: s("opus")))
        let readOnly = row("codex.sandbox", path: [.key("sandbox_mode")], tier: .view, write: nil)
        #expect(!HarnessCatalog.loosens(readOnly, from: s("read-only"), to: s("danger-full-access")))
        for setting in HarnessCatalog.all {
            #expect(!HarnessCatalog.loosens(setting, from: nil, to: .string("anything")), "\(setting.id)")
        }
    }
}

private extension HarnessSnapshot {
    func with(readings: [HarnessReading]) -> HarnessSnapshot {
        var copy = self
        copy.readings = readings
        return copy
    }
}

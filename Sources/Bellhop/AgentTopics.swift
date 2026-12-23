import BellhopSupport
import Foundation

// What the Agent settings pages show, as values: the home, a topic and one setting's detail, built
// from a snapshot. Pure: no model state and no view lives here.

/// A page of settings under the home. Every one but `more` draws one catalog group.
enum AgentsTopic: String, CaseIterable, Hashable {
    case permissions, model, context, subagents, tools, more, git, notifications, privacy, provider

    static let homeList: [AgentsTopic] = [.permissions, .model, .context, .subagents, .tools, .more]
    static let moreList: [AgentsTopic] = [.git, .notifications, .privacy, .provider]

    var title: String {
        switch self {
        case .permissions: "Permissions"
        case .model: "Model & effort"
        case .context: "Context & memory"
        case .subagents: "Subagents"
        case .tools: "Tools & plugins"
        case .more: "More settings"
        case .git: "Git"
        case .notifications: "Notifications"
        case .privacy: "Privacy & updates"
        case .provider: "Provider"
        }
    }

    var group: HarnessGroup? {
        switch self {
        case .permissions: .permissions
        case .model: .model
        case .context: .context
        case .subagents: .subagents
        case .tools: .tools
        case .more: nil
        case .git: .git
        case .notifications: .notifications
        case .privacy: .privacy
        case .provider: .provider
        }
    }

    /// The topic that lists this one; nil for a topic the home lists.
    var parent: AgentsTopic? { Self.moreList.contains(self) ? .more : nil }
}

struct AgentHomeRow: Equatable, Identifiable {
    let topic: AgentsTopic
    let title: String
    /// Empty when the row has nothing to say, or when `warnings` are drawn in its place.
    let value: String
    /// The value comes from a default and no visible layer: it is tertiary.
    let valueIsFallback: Bool
    let sentence: String?
    /// Each is drawn with a dot of its own.
    let warnings: [AgentWarning]
    var lastKnownWarnings: [AgentWarning] = []
    var savedWarning: AgentWarning? = nil
    let projectOverride: Bool
    var id: AgentsTopic { topic }
}

struct AgentHomePage: Equatable {
    let rows: [AgentHomeRow]
    let note: String
}

struct AgentTopicRow: Equatable, Identifiable {
    let row: AgentRow
    let explanation: String?
    var lastKnownWarning: String? = nil
    var savedWarning: String? = nil
    var showsLock = true
    /// The setting whose page the row opens; nil for a row that states a fact and opens nothing.
    let detail: HarnessRowID?
    let keyAction: AgentsAction?
    var id: HarnessRowID { row.id }
}

/// A row of More settings that opens another topic.
struct AgentTopicLink: Equatable, Identifiable {
    let topic: AgentsTopic
    let value: String
    var id: AgentsTopic { topic }
}

struct AgentTopicPage: Equatable {
    let topic: AgentsTopic
    let meta: String
    let metaNote: String?
    let reviewScope: String?
    let reviewVisibility: String?
    let rows: [AgentTopicRow]
    /// The rows behind the disclosure.
    let folded: [AgentTopicRow]
    let foldHint: String?
    let links: [AgentTopicLink]
}

struct AgentSettingsFilter: Hashable {
    var query = ""
    var configuredOnly = false

    var terms: [Substring] { query.split(whereSeparator: \.isWhitespace) }
    var isActive: Bool { configuredOnly || !terms.isEmpty }
}

struct AgentSearchGroup: Equatable, Identifiable {
    let topic: AgentsTopic
    let rows: [AgentTopicRow]
    var id: AgentsTopic { topic }
}

struct AgentDetailPage: Equatable {
    enum Body: Equatable {
        case choices(AgentChoicePage)
        case toggle(AgentRow)
        case list(AgentListPage)
        case rules(AgentRulesPage)
        /// A per-model setting with no member in the user's own file.
        case noEntries
        case none
    }

    let headerTitle: String
    let heading: String?
    let group: HarnessGroup
    let meta: String
    let metaNote: String?
    let explanation: String
    let valueSentence: String?
    let reviewScope: String?
    let reviewVisibility: String?
    /// Nil where the choice page's footer says it.
    let timing: String?
    let sources: [AgentSource]
    let overrideNote: String?
    let body: Body
}

enum AgentTopics {
    static let projectOverrideTag = "Project override"
    static let ownSettingsNote = "Changes go to your own settings."
    static let noEntriesText = "No entries in your own settings. Bellhop can only change existing entries."
    static let noEntryText = "Your own settings have no entry for this one."
    static let unknownAsk = "Bellhop can’t tell when this agent will ask."
    static let neverWithoutSandbox = "Codex won’t ask for approval. Its commands run without a sandbox."
    static let rulesExplanation = "Open sessions pick up rule changes at once."
    static let profileIgnored = "Codex ignores the permission profile wherever Sandbox is set."
    static let claudeModelFoldHint = "Model availability and the older effort setting."
    static let readOnlyNote = "Read-only"
    static let lockedNote = "Locked by managed settings."
    static func offKeyNote(_ key: String) -> String {
        "Turned off by “\(key)” in settings.json, which Bellhop can’t change."
    }
    static let oldKeyNote = "Bellhop can’t turn this on while “includeCoAuthoredBy” is false."
    /// The longest label the header box holds at its font.
    static let headerLimit = 16

    static let rulesRow = HarnessRowID("claude.rules")
    private static let providerRow = HarnessRowID("claude.provider")
    private static let effortPlaceholder = HarnessRowID("claude.effort")
    private static let sharedEffortRow = HarnessRowID("claude.effortAll")
    private static let askRows: Set<String> = ["claude.mode", "codex.approval"]
    private static let reviewScope = "Current session · Unverified"

    /// Rows a topic shows although nothing sets them.
    static let essentialIDs: Set<String> = [
        "claude.mode", "claude.sandbox", "claude.subagentEffort", "claude.plugins", "claude.hooks", "claude.retention",
        "codex.sandbox", "codex.approval", "codex.reviewer", "codex.profile", "codex.rules", "codex.plugins",
        "codex.attribution", "codex.history", "codex.provider",
    ]

    private static let sentences: [String: [String: String]] = [
        "claude.mode": [
            "plan": "Claude can explore and plan before making changes.",
            "default": "Claude asks before actions that need your approval.",
            "manual": "Claude asks before actions that need your approval.",
            "acceptEdits": "Claude can edit files without asking. Rules can still restrict edits.",
            "auto": "Claude reviews actions automatically and may still ask you.",
            "dontAsk": "Claude declines actions that would need approval without asking you.",
            "bypassPermissions": "Claude skips permission prompts and can act without your approval.",
        ],
        "codex.approval": [
            "on-request": "Codex can request approval when it needs more access.",
            "untrusted": "Codex asks before running commands it doesn’t classify as trusted.",
            "granular": "Your approval rules determine when Codex asks.",
            "never": "Codex won’t ask for approval.",
        ],
        "codex.reviewer": [
            "user": "Requests that Codex sends go to you.",
            "auto_review": "A separate reviewer can approve or decline requests that Codex sends.",
            "guardian_subagent": "A separate reviewer can approve or decline requests that Codex sends.",
        ],
        "codex.sandbox": [
            "read-only": "The sandbox prevents commands from changing files.",
            "workspace-write": "Commands can change files in the workspace and other writable folders.",
            "danger-full-access": "Commands run without a sandbox.",
        ],
    ]

    // MARK: Home

    static func home(_ harness: AgentHarness, _ snapshot: HarnessSnapshot, folder: String?, stale: Bool = false) -> AgentHomePage {
        let rows = AgentsTopic.homeList.map { topic in
            let fact = fact(topic, harness, snapshot, stale: stale)
            return AgentHomeRow(topic: topic, title: topic.title, value: fact.value, valueIsFallback: fact.fallback,
                                sentence: fact.sentence, warnings: fact.warnings,
                                lastKnownWarnings: fact.lastKnownWarnings,
                                savedWarning: fact.savedWarning,
                                projectOverride: !stale && hasProjectOverride(topic, snapshot))
        }
        return AgentHomePage(rows: rows, note: sourceNote(harness, snapshot, folder: folder))
    }

    private struct Fact {
        var value = ""
        var fallback = false
        var sentence: String?
        var warnings: [AgentWarning] = []
        var lastKnownWarnings: [AgentWarning] = []
        var savedWarning: AgentWarning?
    }

    private static func fact(_ topic: AgentsTopic, _ harness: AgentHarness, _ snapshot: HarnessSnapshot, stale: Bool) -> Fact {
        switch topic {
        case .permissions: permissionsFact(harness, snapshot, stale: stale)
        case .model: modelFact(harness, snapshot, stale: stale)
        case .context: harness == .claude ? claudeContextFact(snapshot) : codexContextFact(snapshot)
        case .subagents: subagentsFact(harness, snapshot)
        case .tools: harness == .claude ? claudeToolsFact(snapshot) : codexToolsFact(snapshot)
        case .more: Fact(value: "Git, notifications, privacy, provider")
        case .git, .notifications, .privacy, .provider: Fact()
        }
    }

    private static func permissionsFact(_ harness: AgentHarness, _ snapshot: HarnessSnapshot, stale: Bool) -> Fact {
        let id = harness == .claude ? "claude.mode" : "codex.approval"
        let value = effective(id, snapshot)
        let found = snapshot.readings.filter { $0.instance == nil }
            .compactMap { AgentRows.warning($0, in: snapshot) }
        let warnings = [AgentWarning.promptsOff, .fullAccess].filter(found.contains)
        let review = reviewStatus(id, snapshot, stale: stale)
        // The home footer already describes the broader visibility gap when Codex hasn't been set up.
        let visibility = harness == .codex && snapshot.blind.contains("managed") ? " " + codexRequirementsGap : ""
        if let issue = review?.issue, issue != .unfamiliarValue {
            let incomplete = reviewReadIssue(snapshot, stale: stale) != nil
            let savedWarning: AgentWarning? = issue == .policyConflict && warnings.contains(.promptsOff) ? .promptsOff : nil
            let lastKnown = warnings.filter { incomplete || ($0 == .promptsOff && $0 != savedWarning) }
            let access = warnings.contains(.fullAccess) && !incomplete ? " Commands run without a sandbox." : ""
            return Fact(sentence: issue.sentence + access + visibility, warnings: warnings, lastKnownWarnings: lastKnown,
                        savedWarning: savedWarning)
        }
        var sentence = sentenceInEffect(id, value, snapshot) ?? unknownAsk
        if harness == .claude, value == .string("auto"),
           reviewValue(.autoModeOff, snapshot) == .unavailable || effective("claude.denyNoPrompt", snapshot) == .bool(true),
           let reviewSentence = review?.sentence {
            sentence = reviewSentence
        }
        if warnings.contains(.fullAccess) {
            if harness == .codex, value == .string("never") {
                sentence = neverWithoutSandbox
            } else if let access = tableSentence("codex.sandbox", .string("danger-full-access")) {
                sentence += " " + access
            }
        }
        // Only a value with a sentence of its own is named: an unfamiliar one says nothing reliable.
        var name = ""
        if warnings.isEmpty, tableSentence(id, value) != nil, let value, let setting = HarnessCatalog.setting(id) {
            name = AgentRows.valueText(setting, value, in: snapshot)
        }
        return Fact(value: name, sentence: sentence + visibility, warnings: warnings)
    }

    private static func modelFact(_ harness: AgentHarness, _ snapshot: HarnessSnapshot, stale: Bool) -> Fact {
        guard let setting = HarnessCatalog.setting("\(harness.rawValue).model"),
              let row = AgentRows.settingRows(setting, in: snapshot).first else { return Fact() }
        let sentence = (stale ? nil : overriddenDefault(setting, snapshot))
            ?? effortSentence(harness, snapshot)
            ?? setting.explanation
        return Fact(value: row.value, fallback: row.valueIsUnset, sentence: sentence)
    }

    private static func overriddenDefault(_ setting: HarnessSetting, _ snapshot: HarnessSnapshot) -> String? {
        let reading = AgentRows.lookup(setting.id, in: snapshot)
        guard let user = AgentRows.userValue(reading),
              let override = AgentRows.projectOverride(setting, reading: reading, user: user, in: snapshot)
        else { return nil }
        let saved = AgentRows.cut(override.savedValue, limit: 40)
        return "Your default is \(saved). Changing it won’t affect this project."
    }

    /// A sentence about effort and the raw words it names.
    private typealias EffortClaim = (sentence: String, words: [String])

    private static func effortSentence(_ harness: AgentHarness, _ snapshot: HarnessSnapshot) -> String? {
        let perModel = harness == .claude ? perModelEffort(snapshot) : nil
        guard let claim = perModel ?? sharedEffort(harness, snapshot) else { return nil }
        // `max` sets no cap, and a model can be exempted in a place Bellhop doesn't read.
        if harness == .claude, case .string(let cap)? = effective("claude.effortCap", snapshot), cap != "max",
           claim.words.contains(where: { exceeds($0, cap) }) {
            return "An effort cap of \(effort(cap)) is set."
        }
        return claim.sentence
    }

    /// An unfamiliar word on either side cannot be ranked, so it counts as above.
    private static func exceeds(_ word: String, _ cap: String) -> Bool {
        let order = ["low", "medium", "high", "xhigh", "max"]
        guard let rank = order.firstIndex(of: word), let limit = order.firstIndex(of: cap) else { return true }
        return rank > limit
    }

    private static func perModelEffort(_ snapshot: HarnessSnapshot) -> EffortClaim? {
        let found = snapshot.readings.filter { $0.id == "claude.effort" }
            .compactMap { reading -> (sentence: String, word: String)? in
                guard let instance = reading.instance, case .string(let word)? = reading.value else { return nil }
                let model = AgentRows.clean(instance)
                let name = AgentRows.cut(ModelNames.display(model) ?? model)
                return ("\(name) uses \(effort(word)) effort.", word)
            }.prefix(2)
        guard !found.isEmpty else { return nil }
        return (found.map(\.sentence).joined(separator: " "), found.map(\.word))
    }

    private static func sharedEffort(_ harness: AgentHarness, _ snapshot: HarnessSnapshot) -> EffortClaim? {
        let reading = AgentRows.lookup(harness == .claude ? "claude.effortAll" : "codex.effort", in: snapshot)
        // Claude Code ignores this key in the user's own file for current models, and follows a project's.
        if harness == .claude, reading?.origin == .user { return nil }
        guard case .string(let word)? = reading?.value else { return nil }
        return ("New sessions use \(effort(word)) effort.", [word])
    }

    private static func effort(_ word: String) -> String {
        AgentRows.cut(AgentRows.effortName(AgentRows.clean(word)))
    }

    private static func claudeContextFact(_ snapshot: HarnessSnapshot) -> Fact {
        guard let compact = switchState("claude.compactOn", snapshot),
              let memory = switchState("claude.memory", snapshot) else { return Fact() }
        let text = switch (compact, memory) {
        case (true, true): "Auto-compact and memory on"
        case (true, false): "Auto-compact on, memory off"
        case (false, true): "Auto-compact off, memory on"
        case (false, false): "Auto-compact and memory off"
        }
        let unset = effective("claude.compactOn", snapshot) == nil && effective("claude.memory", snapshot) == nil
        return Fact(value: text, fallback: unset)
    }

    private static func codexContextFact(_ snapshot: HarnessSnapshot) -> Fact {
        let tokens: Int? = switch effective("codex.compactAt", snapshot) {
        case .int(let number)?: number
        case .string(let text)?: Int(text)
        default: nil
        }
        return Fact(value: tokens.map { "Compact at \(AgentRows.grouped($0)) tokens" } ?? "")
    }

    private static func subagentsFact(_ harness: AgentHarness, _ snapshot: HarnessSnapshot) -> Fact {
        if harness == .codex, switchState("codex.agentsOn", snapshot) == false { return Fact(value: "Off") }
        guard let setting = HarnessCatalog.setting("\(harness.rawValue).subagentModel"),
              let row = AgentRows.settingRows(setting, in: snapshot).first else { return Fact() }
        return Fact(value: row.valueIsUnset ? "Same model as session" : row.value, fallback: row.valueIsUnset)
    }

    private static func claudeToolsFact(_ snapshot: HarnessSnapshot) -> Fact {
        var plugins = 0
        if case .list(let items)? = effective("claude.plugins", snapshot) {
            plugins = AgentRows.enabledMembers(items).filter { $0.on == true }.count
        }
        let hooksOff = AgentRows.holds("claude.hooksOff", true, in: snapshot)
        let hooks = switch hooksOff ? nil : effective("claude.hooks", snapshot) {
        case .count(let number)?: number
        case .list(let items)?: items.count
        default: 0
        }
        var parts: [String] = []
        if plugins > 0 { parts.append(counted(plugins, "plugin") + " on") }
        if hooks > 0 { parts.append(counted(hooks, "hook")) }
        return Fact(value: parts.joined(separator: " · "))
    }

    private static func codexToolsFact(_ snapshot: HarnessSnapshot) -> Fact {
        guard let setting = HarnessCatalog.setting("codex.web"),
              case .string(let mode)? = effective(setting.id, snapshot) else { return Fact() }
        if mode == "disabled" { return Fact(value: "Web search off") }
        let name = AgentRows.cut(AgentRows.valueText(setting, .string(mode), in: snapshot))
        return Fact(value: "\(name) web search")
    }

    private static func hasProjectOverride(_ topic: AgentsTopic, _ snapshot: HarnessSnapshot) -> Bool {
        if topic == .permissions, reviewReadIssue(snapshot, stale: false) != nil { return false }
        let groups = topic.group.map { [$0] } ?? AgentsTopic.moreList.compactMap(\.group)
        return snapshot.readings.contains { reading in
            guard reading.origin == .project || reading.origin == .local,
                  let setting = HarnessCatalog.setting(reading.id) else { return false }
            return groups.contains(setting.group) && overridesUser(setting, reading)
                && reviewStatus(setting.id, snapshot, stale: false)?.issue == nil
        }
    }

    /// A project's items that join the user's own override nothing, unless one of the user's is gone from the
    /// value in effect, such as a plugin the project turns off.
    private static func overridesUser(_ setting: HarnessSetting, _ reading: HarnessReading) -> Bool {
        guard !ClaudePrecedence.oneFileOnly.contains(setting.id), setting.kind == .list,
              case .list(let own)? = AgentRows.userValue(reading), case .list(let all)? = reading.value
        else { return !AgentRows.isMerged(setting, reading) }
        return !Set(own).isSubset(of: all)
    }

    private static func sourceNote(_ harness: AgentHarness, _ snapshot: HarnessSnapshot, folder: String?) -> String {
        let note: String
        if harness == .claude {
            note = AgentsSettingsModel.claudeFooter
        } else if snapshot.blind.contains("managed") {
            note = AgentsSettingsModel.codexUnaskedFooter
        } else {
            note = reviewVisibility(snapshot) ?? AgentsSettingsModel.codexFooter
        }
        return folder == nil ? note : "\(ownSettingsNote) \(note)"
    }

    // MARK: Topic

    static func searchReadNote(_ snapshot: HarnessSnapshot, stale: Bool) -> String? {
        reviewReadIssue(snapshot, stale: stale)?.sentence
    }

    static func search(_ filter: AgentSettingsFilter, in snapshot: HarnessSnapshot, stale: Bool) -> [AgentSearchGroup] {
        let terms = filter.terms.map(String.init)
        let groups = AgentRows.groups(snapshot.harness, snapshot, writable: false)
        return AgentsTopic.allCases.compactMap { topic in
            guard let group = topic.group else { return nil }
            let listed = groups.first { $0.group == group }?.rows ?? []
            let termsOutsideTopic = terms.filter { !topic.title.localizedStandardContains($0) }
            var direct: [AgentTopicRow] = []
            var throughTopic: [AgentTopicRow] = []
            for var row in groupRows(group, snapshot.harness, listed: listed) {
                guard !filter.configuredOnly || isConfigured(row.id, in: snapshot) else { continue }
                row.control = nil
                let item = topicRow(row, snapshot, stale: stale, showsReadIssue: false)
                let text = searchText(item)
                if terms.allSatisfy(text.localizedStandardContains) {
                    direct.append(item)
                } else if termsOutsideTopic.allSatisfy(text.localizedStandardContains) {
                    throughTopic.append(item)
                }
            }
            // A title can supply some words of a query, or open up the topic when no setting matches directly.
            let rows = direct.isEmpty || !termsOutsideTopic.isEmpty ? direct + throughTopic : direct
            return rows.isEmpty ? nil : AgentSearchGroup(topic: topic, rows: rows)
        }
    }

    private static func isConfigured(_ id: HarnessRowID, in snapshot: HarnessSnapshot) -> Bool {
        let ids = id == rulesRow ? AgentRuleAction.allCases.map(\.setting) : [id.setting]
        return ids.contains { setting in
            let reading = AgentRows.lookup(setting, id.instance, in: snapshot)
            // The hook count excludes Bellhop’s own entries.
            if setting == "claude.hooks", reading?.value == .count(0) { return false }
            return AgentRows.isConfigured(reading)
        }
    }

    private static func searchText(_ item: AgentTopicRow) -> String {
        let ids = item.id == rulesRow ? AgentRuleAction.allCases.map(\.setting) : [item.id.setting]
        let settings = ids.compactMap(HarnessCatalog.setting)
        let catalogText = settings.flatMap { [$0.label, $0.explanation] }
        return ([item.row.label, item.id.instance.map(AgentRows.clean), item.explanation].compactMap { $0 }
                + catalogText).joined(separator: " ")
    }

    /// `folder` is the folder on the page, already shortened; nil is "Your defaults".
    static func page(_ topic: AgentsTopic, harness: AgentHarness, snapshot: HarnessSnapshot, folder: String?,
                     writable: Bool, saving: HarnessRowID?, stale: Bool = false) -> AgentTopicPage {
        let rows = topic.group.map {
            groupRows($0, harness, snapshot, writable: writable, saving: saving)
        } ?? []
        let shown = rows.filter { isShown($0, snapshot) }.map { topicRow($0, snapshot, stale: stale) }
        let folded = rows.filter { !isShown($0, snapshot) }.map { topicRow($0, snapshot, stale: stale) }
        // The hint names the older effort setting, so it holds only while that one is behind the disclosure.
        let hinted = folded.contains { $0.id == sharedEffortRow }
        return AgentTopicPage(topic: topic, meta: meta(harness, folder),
                              metaNote: folder == nil ? nil : ownSettingsNote,
                              reviewScope: topic == .permissions ? reviewScope : nil,
                              reviewVisibility: topic == .permissions ? reviewVisibility(snapshot) : nil,
                              rows: shown, folded: folded, foldHint: hinted ? claudeModelFoldHint : nil,
                              links: topic == .more ? links(harness) : [])
    }

    /// The group's rows in catalog order, with a row for every setting that has none while unset.
    private static func groupRows(_ group: HarnessGroup, _ harness: AgentHarness, _ snapshot: HarnessSnapshot,
                                  writable: Bool, saving: HarnessRowID?) -> [AgentRow] {
        let listed = AgentRows.groups(harness, snapshot, writable: writable, saving: saving)
            .first { $0.group == group }?.rows ?? []
        return groupRows(group, harness, listed: listed)
    }

    private static func groupRows(_ group: HarnessGroup, _ harness: AgentHarness, listed: [AgentRow]) -> [AgentRow] {
        var rows = listed.filter { $0.id == providerRow }
        for setting in HarnessCatalog.settings(harness, group) {
            // The three rule lists are one row, listed where the first of them is.
            let action = AgentRuleAction.allCases.first { $0.setting == setting.id }
            if let action, action != .allow { continue }
            let listedAs = action == .allow ? rulesRow.setting : setting.id
            let found = listed.filter { $0.id.setting == listedAs }
            rows += found.isEmpty ? [unsetRow(setting)] : found
        }
        return rows
    }

    private static func unsetRow(_ setting: HarnessSetting) -> AgentRow {
        let text = AgentRows.unsetDescription(setting).text
        return AgentRow(id: HarnessRowID(setting.id), label: AgentRows.clean(setting.label), value: text,
                        fullValue: text, valueIsUnset: true, origin: nil, warning: nil, locked: false, opens: false)
    }

    private static func isShown(_ row: AgentRow, _ snapshot: HarnessSnapshot) -> Bool {
        if row.id.instance != nil || row.control != nil || essentialIDs.contains(row.id.setting) { return true }
        if [rulesRow, providerRow, effortPlaceholder].contains(row.id) { return true }
        // An ignored value is still one somebody set.
        return AgentRows.isConfigured(AgentRows.lookup(row.id.setting, in: snapshot))
    }

    private static func topicRow(_ row: AgentRow, _ snapshot: HarnessSnapshot, stale: Bool,
                                 showsReadIssue: Bool = true) -> AgentTopicRow {
        var row = row
        // A switch flips the user's own value, so a topic draws one only while that is also the value in effect.
        if case .toggle(let on)? = row.control, ownState(row.id, snapshot) != on { row.control = .choice }
        let detail = row.id == providerRow ? nil : row.id
        var keyAction = detail.map(AgentsAction.open)
        if case .toggle? = row.action { keyAction = row.action }
        let review = reviewStatus(row.id.setting, snapshot, stale: stale)
        let permissionReadIssue = topic(of: row.id) == .permissions ? reviewReadIssue(snapshot, stale: stale) : nil
        let issue = review?.issue ?? permissionReadIssue
        let warning = qualifiedWarning(row.warning, issue: issue)
        let conflict = issue == .policyConflict
        if review != nil || permissionReadIssue != nil {
            let value = review?.value ?? "Unknown"
            let origin = issue == nil ? row.origin : nil
            let dot = issue == nil || warning != nil ? row.warning : nil
            row = AgentRow(id: row.id, label: review?.title ?? row.label, value: value, fullValue: value,
                           valueIsUnset: review?.isDefault == true, origin: origin,
                           warning: dot, locked: row.locked, opens: row.opens,
                           control: row.control, enabled: row.enabled, saving: row.saving)
        }
        let status = showsReadIssue || permissionReadIssue == nil ? review?.topicSentence ?? permissionReadIssue?.sentence : nil
        let text = status ?? explanation(row.id, snapshot)
        let showsLock = permissionReadIssue == nil
        return AgentTopicRow(row: row, explanation: text, lastKnownWarning: conflict ? nil : warning,
                             savedWarning: conflict ? warning : nil, showsLock: showsLock, detail: detail,
                             keyAction: keyAction)
    }

    private static func qualifiedWarning(_ warning: AgentWarning?, issue: ReviewIssue?) -> String? {
        guard let issue, let phrase = warning.flatMap(AgentRows.phrase) else { return nil }
        return "\(issue == .policyConflict ? "Saved" : "Last known") · \(phrase)."
    }

    private static func explanation(_ id: HarnessRowID, _ snapshot: HarnessSnapshot) -> String? {
        if id == rulesRow { return rulesExplanation }
        if id.setting == "codex.profile", AgentRows.ignoresProfile(snapshot) { return profileIgnored }
        if id.setting == ReviewSetting.autoModeOff.rawValue { return autoModeExplanation }
        return HarnessCatalog.setting(id.setting)?.explanation
    }

    private static func links(_ harness: AgentHarness) -> [AgentTopicLink] {
        AgentsTopic.moreList.map { topic in
            let count = topic.group.map { HarnessCatalog.settings(harness, $0).count } ?? 0
            return AgentTopicLink(topic: topic, value: counted(count, "setting"))
        }
    }

    // MARK: Detail

    /// Nil for an id that has no page: another harness's setting, or a member the
    /// snapshot does not hold.
    static func detail(_ id: HarnessRowID, harness: AgentHarness, snapshot: HarnessSnapshot, folder: String?,
                       writable: Bool, saving: HarnessRowID?, stale: Bool = false,
                       catalog: (String) -> HarnessSetting? = { HarnessCatalog.setting($0) }) -> AgentDetailPage? {
        if id == rulesRow, harness == .claude {
            return rulesDetail(snapshot, folder: folder, stale: stale)
        }
        guard let setting = catalog(id.setting), setting.harness == harness,
              !AgentRuleAction.allCases.contains(where: { $0.setting == setting.id }) else { return nil }
        let reading = AgentRows.lookup(id.setting, id.instance, in: snapshot)
        if id.instance != nil {
            guard setting.path.contains(.each), reading != nil else { return nil }
        } else if setting.path.contains(.each) {
            guard !snapshot.readings.contains(where: { $0.id == setting.id && $0.instance != nil }) else { return nil }
        }
        let body = body(setting, id, snapshot, writable: writable, saving: saving, catalog: catalog)
        let permissionReadIssue = setting.group == .permissions ? reviewReadIssue(snapshot, stale: stale) : nil
        var note = setting.write == nil ? readOnlyNote : AgentRows.offKey(reading).map(offKeyNote)
        if AgentRows.fallsBackToOldKey(reading, in: snapshot) { note = oldKeyNote }
        if reading?.locked == true, permissionReadIssue == nil { note = lockedNote }
        var fixed: String?
        if case .fixed(let text) = setting.read { fixed = text }
        let review = reviewStatus(setting.id, snapshot, stale: stale)
        let issue = review?.issue ?? permissionReadIssue
        let warning = qualifiedWarning(reading.flatMap { AgentRows.warning($0, in: snapshot) }, issue: issue)
        let header = headerTitle(review?.title ?? AgentRows.clean(setting.label))
        let label = review?.title ?? AgentRows.rowLabel(setting, id.instance)
        let settingSources = fixed == nil ? AgentRows.settingSources(setting, reading, in: snapshot) : []
        let sources: [AgentSource]
        let valueSentence: String?
        if let review {
            sources = reviewSources(settingSources, review, id: setting.id)
            valueSentence = review.detailSentence(warning: warning)
        } else if let permissionReadIssue {
            sources = settingSources.filter { $0.status != .unset }.map {
                AgentSource(layer: $0.layer, value: $0.value, note: "Unconfirmed")
            }
            valueSentence = warning.map { "\($0) \(permissionReadIssue.sentence)" } ?? permissionReadIssue.sentence
        } else {
            sources = settingSources.map(\.display)
            valueSentence = fixed ?? sentenceInEffect(setting.id, reading?.value, snapshot)
        }
        return AgentDetailPage(
            headerTitle: header, heading: label == header ? nil : label, group: setting.group,
            meta: meta(harness, folder), metaNote: note,
            explanation: detailExplanation(setting, snapshot, confirmed: permissionReadIssue == nil),
            valueSentence: valueSentence,
            reviewScope: review == nil ? nil : reviewScope,
            reviewVisibility: review == nil ? nil : reviewVisibility(snapshot),
            timing: timing(setting, body),
            sources: sources,
            overrideNote: issue == nil ? overrideNote(setting, reading, snapshot) : nil, body: body)
    }

    private static func rulesDetail(_ snapshot: HarnessSnapshot, folder: String?, stale: Bool) -> AgentDetailPage {
        let issue = reviewReadIssue(snapshot, stale: stale)
        return AgentDetailPage(headerTitle: "Rules", heading: nil, group: .permissions,
                               meta: meta(.claude, folder), metaNote: readOnlyNote, explanation: rulesExplanation,
                               valueSentence: issue?.sentence, reviewScope: nil, reviewVisibility: reviewVisibility(snapshot),
                               timing: nil, sources: [], overrideNote: nil,
                               body: issue == nil ? .rules(AgentRulesPage(snapshot)) : .none)
    }

    private static func detailExplanation(_ setting: HarnessSetting, _ snapshot: HarnessSnapshot, confirmed: Bool) -> String {
        if confirmed, setting.id == "codex.profile", AgentRows.ignoresProfile(snapshot) { return profileIgnored }
        return setting.id == ReviewSetting.autoModeOff.rawValue ? autoModeExplanation : setting.explanation
    }

    private static func overrideNote(_ setting: HarnessSetting, _ reading: HarnessReading?,
                                     _ snapshot: HarnessSnapshot) -> String? {
        // A list merges its layers, so no one saved value stands against the one in effect.
        guard setting.kind != .list, let override = AgentRows.projectOverride(
            setting, reading: reading, user: AgentRows.userValue(reading), in: snapshot) else { return nil }
        let value = AgentRows.cut(reviewSourceValue(override.effectiveValue, id: setting.id), limit: 40)
        return "This project sets it to \(value). " + (ClaudePrecedence.strictestWins.contains(setting.id)
            ? "The strictest value applies." : "Changing your default won’t change it here.")
    }

    private static func body(_ setting: HarnessSetting, _ id: HarnessRowID, _ snapshot: HarnessSnapshot,
                             writable: Bool, saving: HarnessRowID?,
                             catalog: (String) -> HarnessSetting?) -> AgentDetailPage.Body {
        guard setting.write != nil else {
            return AgentRows.listPage(id, setting.harness, in: snapshot).map { .list($0) } ?? .none
        }
        let reading = AgentRows.lookup(id.setting, id.instance, in: snapshot)
        if setting.path.contains(.each), reading?.inUserFile != true { return .noEntries }
        if let page = AgentRows.choicePage(id, setting.harness, in: snapshot, catalog: catalog) {
            return .choices(page)
        }
        let own = AgentRows.ownRow(setting, id, in: snapshot, writable: writable, saving: saving)
        if case .toggle? = own.control { return .toggle(own) }
        return .none
    }

    private static func timing(_ setting: HarnessSetting, _ body: AgentDetailPage.Body) -> String? {
        if case .choices = body { return nil }
        guard setting.write != nil || setting.applies != .unknown else { return nil }
        return AgentRows.appliesText(setting.applies, harness: setting.harness)
    }

    // MARK: Saved review settings

    private static let autoModeExplanation = "Shows whether these settings disable Auto mode."
    private static let codexRequirementsGap = "Couldn’t check managed requirements."
    private static let autoDisabledLabel = "Disabled"

    private static func reviewVisibility(_ snapshot: HarnessSnapshot) -> String? {
        let managed = snapshot.blind.contains("managed")
        switch snapshot.harness {
        case .claude:
            return managed ? AgentsSettingsModel.claudeFooter : nil
        case .codex:
            if managed { return AgentsSettingsModel.codexUnaskedFooter + " " + codexRequirementsGap }
            return snapshot.blind.contains("requirements") ? codexRequirementsGap : nil
        }
    }

    private enum ReviewSetting: String {
        case mode = "claude.mode", autoModeOff = "claude.autoModeOff"
        case approval = "codex.approval", reviewer = "codex.reviewer"

        var title: String {
            switch self {
            case .mode: "Default mode"
            case .autoModeOff: "Auto mode"
            case .approval: "Approval policy"
            case .reviewer: "Saved reviewer"
            }
        }
    }

    private enum ReviewIssue: Equatable {
        case stale, schema, invalidFile, unreadableFile, missingRead, missingReading
        case unresolvedValue, unfamiliarValue, policyConflict

        var sentence: String {
            switch self {
            case .stale: "The latest read failed."
            case .schema: "Bellhop can’t read this settings format."
            case .invalidFile: "A settings file is invalid."
            case .unreadableFile: "A settings file couldn’t be read."
            case .missingRead: "Codex hasn’t reported these settings."
            case .missingReading: "Bellhop didn’t receive this saved setting."
            case .unresolvedValue: "No saved value could be resolved from these sources."
            case .unfamiliarValue: "Bellhop doesn’t recognize this saved value."
            case .policyConflict: "The saved value conflicts with managed policy."
            }
        }
    }

    private enum ReviewValue: Equatable {
        case configured(HarnessValue), providerDefault, unknown(ReviewIssue), unavailable
    }

    private struct ReviewStatus {
        let title: String
        let value: String
        let state: ReviewValue
        let sentence: String?
        let disclosure: String?
        let caution: String?
        var isDefault: Bool { state == .providerDefault }
        var sourceValue: String { state == .unavailable ? autoDisabledLabel : value }
        var issue: ReviewIssue? {
            if case .unknown(let issue) = state { return issue }
            return nil
        }

        var topicSentence: String? {
            let parts = [issue?.sentence, sentence].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }

        func detailSentence(warning: String?) -> String? {
            let reason = issue.map {
                let uncertainty = $0 == .policyConflict ? "Effective setting unknown." : "Saved setting unknown."
                return "\(uncertainty) \($0.sentence)"
            }
            let parts = [warning, reason, sentence, disclosure, caution].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    private static func reviewReadIssue(_ snapshot: HarnessSnapshot, stale: Bool) -> ReviewIssue? {
        if stale { return .stale }
        if snapshot.v != 1 { return .schema }
        if snapshot.files.contains(where: { $0.state == "invalid" }) { return .invalidFile }
        if snapshot.files.contains(where: { $0.state == "unreadable" }) { return .unreadableFile }
        return nil
    }

    private static func reviewValue(_ setting: ReviewSetting, _ snapshot: HarnessSnapshot) -> ReviewValue {
        let reading = AgentRows.lookup(setting.rawValue, in: snapshot)
        guard let value = reading?.value else {
            if snapshot.harness == .codex, snapshot.blind.contains("managed") { return .unknown(.missingRead) }
            if reading == nil, setting != .autoModeOff { return .unknown(.missingReading) }
            if reading?.locked == true || reading?.layers.contains(where: { !$0.ignored }) == true {
                return .unknown(.unresolvedValue)
            }
            return .providerDefault
        }
        if setting == .autoModeOff {
            return value == .string("disable") ? .unavailable : .unknown(.unfamiliarValue)
        }
        guard case .string(let raw) = value, tableSentence(setting.rawValue, value) != nil
        else { return .unknown(.unfamiliarValue) }
        if setting == .approval, snapshot.requirements?.allowedApprovalPolicies?.contains(raw) == false {
            return .unknown(.policyConflict)
        }
        return .configured(value)
    }

    private static func reviewStatus(_ id: String, _ snapshot: HarnessSnapshot, stale: Bool) -> ReviewStatus? {
        guard let setting = ReviewSetting(rawValue: id), let catalog = HarnessCatalog.setting(id) else { return nil }
        let readIssue = reviewReadIssue(snapshot, stale: stale)
        let fresh = readIssue == nil
        let state = readIssue.map(ReviewValue.unknown) ?? reviewValue(setting, snapshot)
        let deniesPrompts = fresh && setting == .mode && effective("claude.denyNoPrompt", snapshot) == .bool(true)
        let value: String
        var sentence: String?
        var caution: String?
        switch state {
        case .providerDefault: value = "Provider default"
        case .unknown: value = "Unknown"
        case .unavailable:
            value = "Unavailable"
            sentence = "Disabled in these settings."
        case .configured(let saved):
            value = AgentRows.valueText(catalog, saved, in: snapshot)
            sentence = sentenceInEffect(id, saved, snapshot)
            if setting == .mode, saved == .string("auto") {
                (sentence, caution) = claudeAutoBehavior(snapshot, deniesPrompts: deniesPrompts)
            }
            if setting == .approval, saved == .string("granular") {
                sentence = "Which requests are sent depends on the approval category."
            }
        }
        if deniesPrompts {
            switch state {
            case .providerDefault, .unknown: sentence = sentenceInEffect(id, nil, snapshot)
            case .configured, .unavailable: break
            }
        }
        let autoReview = setting == .reviewer &&
            (state == .configured(.string("auto_review")) || state == .configured(.string("guardian_subagent")))
        var disclosure: String?
        if fresh, setting == .reviewer, reviewValue(.approval, snapshot) == .configured(.string("never")) {
            sentence = "The saved approval policy sends no requests."
            if autoReview { disclosure = "If Codex sent a request, the reviewer would see it and recent context." }
        } else if autoReview {
            disclosure = "Codex includes recent context with each request."
            caution = "Keep reviewing requests yourself if you need to approve sensitive actions."
        }
        return ReviewStatus(title: setting.title, value: value, state: state, sentence: sentence,
                            disclosure: disclosure, caution: caution)
    }

    private static func claudeAutoBehavior(_ snapshot: HarnessSnapshot,
                                           deniesPrompts: Bool) -> (String, String?) {
        let fallback = deniesPrompts ? " Claude declines requests that still need your approval." : ""
        if reviewValue(.autoModeOff, snapshot) == .unavailable {
            return ("Auto mode is disabled in these settings." + fallback, nil)
        }
        if deniesPrompts {
            return ("Auto can approve actions on supported models." + fallback,
                    "Auto can let Claude push to the current repository without a prompt.")
        }
        return ("On supported models, Auto mode can approve or block actions.",
                "It can let Claude push to the current repository without a prompt. Use Manual if you need to review requests yourself.")
    }

    private static func reviewSourceValue(_ value: String, id: String) -> String {
        id == ReviewSetting.autoModeOff.rawValue && value == "disable" ? autoDisabledLabel : value
    }

    private static func reviewSources(_ sources: [AgentRows.SettingSource], _ review: ReviewStatus, id: String) -> [AgentSource] {
        let sources = sources.map { source in
            AgentRows.SettingSource(layer: source.layer, value: reviewSourceValue(source.value, id: id), status: source.status)
        }
        if review.issue != nil {
            return sources.filter { $0.status != .unset }.map { source in
                AgentSource(layer: source.layer, value: source.value, note: source.status == .ignored ? source.note : "Unconfirmed")
            }
        }
        if review.isDefault {
            let visible = sources.filter { $0.status == .ignored }.map(\.display)
            return visible + [AgentRows.SettingSource.unset(review.value).display]
        }
        if sources.count == 1, sources.first?.status == .unset {
            return [AgentSource(layer: "Source unknown", value: review.sourceValue, note: nil)]
        }
        return sources.map { source in
            guard source.status == .inEffect else { return source.display }
            return AgentSource(layer: source.layer, value: review.sourceValue, note: "Configured")
        }
    }

    // MARK: Small builders

    static func topic(of id: HarnessRowID) -> AgentsTopic? {
        // The two rows that are no setting's own stand where these settings do.
        let standIns = [rulesRow.setting: "claude.allow", providerRow.setting: "claude.bedrock"]
        guard let group = HarnessCatalog.setting(standIns[id.setting] ?? id.setting)?.group else { return nil }
        return AgentsTopic.allCases.first { $0.group == group }
    }

    static func noEntries(for id: HarnessRowID) -> String {
        id.instance == nil ? noEntriesText : noEntryText
    }

    static func headerTitle(_ label: String) -> String {
        label.count <= headerLimit ? label : "Setting"
    }

    /// Empty when nothing is folded: there is no disclosure then.
    static func foldLabel(count: Int, expanded: Bool) -> String {
        guard count > 0 else { return "" }
        if expanded { return "Hide \(counted(count, "setting"))" }
        return count == 1 ? "1 more setting" : "\(count) more settings"
    }

    static func entryTab(named: AgentHarness?, claude: AgentWarning?, codex: AgentWarning?,
                         last: AgentHarness) -> AgentHarness {
        if let named { return named }
        switch (claude, codex) {
        case (_?, nil): return .claude
        case (nil, _?): return .codex
        default: return last
        }
    }

    private static func meta(_ harness: AgentHarness, _ folder: String?) -> String {
        "\(AgentRows.agentName(harness)) · \(folder.map(AgentRows.clean) ?? AgentRows.defaultsName)"
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    private static func effective(_ id: String, _ snapshot: HarnessSnapshot) -> HarnessValue? {
        AgentRows.lookup(id, in: snapshot)?.value
    }

    private static func ownState(_ id: HarnessRowID, _ snapshot: HarnessSnapshot) -> Bool? {
        let own = AgentRows.userValue(AgentRows.lookup(id.setting, id.instance, in: snapshot))
        return HarnessCatalog.setting(id.setting).flatMap { AgentRows.switchState($0, own) }
    }

    private static func switchState(_ id: String, _ snapshot: HarnessSnapshot) -> Bool? {
        HarnessCatalog.setting(id).flatMap { AgentRows.switchState($0, effective(id, snapshot)) }
    }

    private static func tableSentence(_ id: String, _ value: HarnessValue?) -> String? {
        guard case .string(let raw)? = value else { return nil }
        return sentences[id]?[raw]
    }

    /// What the value in effect means. A missing or unfamiliar mode says so, and never reads as one.
    private static func valueSentence(_ id: String, _ value: HarnessValue?) -> String? {
        tableSentence(id, value) ?? (askRows.contains(id) ? unknownAsk : nil)
    }

    /// Claude modes whose sentence stays true when a call that would prompt is denied.
    private static let modesWithoutAskClaim: Set<String> = ["plan", "acceptEdits", "dontAsk", "bypassPermissions"]

    /// `valueSentence`, unless `claude.denyNoPrompt` has Claude Code decline what the mode would ask about.
    private static func sentenceInEffect(_ id: String, _ value: HarnessValue?, _ snapshot: HarnessSnapshot) -> String? {
        guard id == "claude.mode", effective("claude.denyNoPrompt", snapshot) == .bool(true) else {
            return valueSentence(id, value)
        }
        if case .string(let raw)? = value, modesWithoutAskClaim.contains(raw) { return valueSentence(id, value) }
        return tableSentence(id, .string("dontAsk"))
    }
}

import BellhopSupport
import Foundation
import Observation

// The Agents settings page's model: routes, actions, the tab and folder, key rows, the text of every
// row, the question a change asks and the write it sends, and the demo states the snapshots draw. No
// view lives here.
// A choice page is the `list` route of a row that has choices: one route for "a page a row opens".

struct HarnessRowID: Hashable {
    let setting: String
    let instance: String?
}

extension HarnessRowID {
    init(_ setting: String, _ instance: String? = nil) {
        self.init(setting: setting, instance: instance)
    }
}

enum AgentsRoute: Equatable {
    case home, folder, topic(AgentsTopic), list(HarnessRowID)
}

enum AgentsAction: Hashable {
    case tab(AgentHarness), openFolder, pickFolder(String?), open(HarnessRowID), retry, reveal(AgentHarness)
    case focusSearch, clearSearch, configuredOnly
    /// A row that opens a topic, and the disclosure of a topic's folded rows.
    case openTopic(AgentsTopic), fold(AgentsTopic)
    /// The choice at this position among the open choice page's choices, a switch, and the two buttons
    /// of the open question.
    case pick(Int), toggle(HarnessRowID), confirm, cancel
    /// The restart list: one session's Restart, the open question's Restart and Cancel, and an outcome
    /// row's "Resume Again" and "Dismiss". They stop and reopen a session, so a click or an accessibility
    /// press performs them and a key never does: none is a key row, and `keyActivation` makes each a no-op.
    case restart(String), confirmRestart, cancelRestart, resumeAgain(String), dismissRestart(String)

    /// A row of a scrolling list, so a row scrolled out of view cannot be clicked. The question's buttons
    /// scroll with the list. The segments and "Try Again" are not.
    var inList: Bool {
        switch self {
        case .openFolder, .pickFolder, .open, .reveal, .openTopic, .fold, .pick, .toggle, .confirm, .cancel,
             .restart, .confirmRestart, .cancelRestart, .resumeAgain, .dismissRestart: true
        case .tab, .retry, .focusSearch, .clearSearch, .configuredOnly: false
        }
    }

    /// A row the arrow keys reach. The segments and the question's buttons are reached by the pointer
    /// and by accessibility. Return and Esc act on the row that asks, except that Return and Space never
    /// confirm a loosening change.
    var isRow: Bool {
        switch self {
        case .openFolder, .pickFolder, .open, .reveal, .openTopic, .fold, .pick, .toggle, .focusSearch, .configuredOnly: true
        case .tab, .retry, .confirm, .cancel, .clearSearch,
             .restart, .confirmRestart, .cancelRestart, .resumeAgain, .dismissRestart: false
        }
    }

    /// The row opens a page: Right performs it.
    var hasChevron: Bool {
        switch self {
        case .openFolder, .open, .openTopic: true
        case .tab, .pickFolder, .retry, .reveal, .fold, .pick, .toggle, .confirm, .cancel, .focusSearch, .clearSearch,
             .configuredOnly,
             .restart, .confirmRestart, .cancelRestart, .resumeAgain, .dismissRestart: false
        }
    }
}

/// An amber dot before a value: a no-prompt value, a full-access value, or a setting the page flags.
enum AgentWarning: Equatable {
    case promptsOff, fullAccess, caution
}

enum AgentsDot: Equatable { case red, amber }

/// A read failure's status line: a dot, then the words.
struct AgentsReadStatus: Equatable {
    let text: String
    let dot: AgentsDot
}

/// What the page under the Folder group shows.
enum AgentsPageState: Equatable {
    case loading                          // nothing cached
    case loaded
    case refreshing                       // the last groups, unchanged
    case failed(AgentsReadStatus)         // nothing cached
    case failedStale(AgentsReadStatus)    // the last groups under a status line
}

/// What a row lets the page change.
enum AgentControl: Equatable {
    /// A page of choices, opened from the row.
    case choice
    /// A switch on the row.
    case toggle(on: Bool)
}

struct AgentRow: Equatable, Identifiable {
    let id: HarnessRowID
    let label: String
    /// The value as a row draws it: unknown raw values cut in the middle at `AgentRows.rowLimit`.
    let value: String
    /// The whole value, for a detail page.
    let fullValue: String
    /// Nothing is set: the value is tertiary.
    let valueIsUnset: Bool
    /// The layer the value comes from ("settings.json", "Project"), drawn as meta after the value.
    let origin: String?
    let warning: AgentWarning?
    /// A managed layer pins it: a lock, and no target.
    let locked: Bool
    /// A list with something in it: a chevron, and the row opens its list.
    let opens: Bool
    /// A choice or a switch the catalog lets the page change; nil for information and lists.
    var control: AgentControl?
    /// False while a write is running or a read has failed: the row shows its value and is no target.
    var enabled = true
    /// A write for this row is running: it reads `Saving…`.
    var saving = false

    var action: AgentsAction? {
        if opens { return .open(id) }
        guard enabled, !locked, let control else { return nil }
        switch control {
        case .choice: return .open(id)
        case .toggle: return .toggle(id)
        }
    }
}

struct AgentGroup: Equatable, Identifiable {
    let group: HarnessGroup
    let title: String
    let rows: [AgentRow]
    var id: String { group.rawValue }
}

struct AgentListItem: Equatable {
    let text: String
    /// `On` or `Off` for a member, else the item's origin.
    let trailing: String?
}

struct AgentListPage: Equatable {
    let title: String
    let items: [AgentListItem]
    let footer: String?
}

enum AgentRuleAction: String, CaseIterable {
    case allow = "Allow", ask = "Ask", deny = "Deny"

    var setting: String { "claude.\(rawValue.lowercased())" }
}

struct AgentRulesPage: Equatable {
    struct Action: Equatable {
        let action: AgentRuleAction
        let count: Int
        let tools: [Tool]
    }

    struct Tool: Equatable {
        let name: String
        let rules: [AgentListItem]
    }

    private static let otherTools = "Other rules"
    let actions: [Action]
    let projectionNote: String?

    init(_ snapshot: HarnessSnapshot) {
        let readings = AgentRuleAction.allCases.compactMap { action in
            AgentRows.lookup(action.setting, in: snapshot).map { (action, $0) }
        }
        let reachedLimit = readings.contains { _, reading in
            Self.reachesProjectionLimit(reading.value) || reading.layers.contains { Self.reachesProjectionLimit($0.value) }
        }
        projectionNote = reachedLimit ? Self.projectionLimitNote : nil
        actions = readings.compactMap { action, reading in
            switch reading.value {
            case .list(let rules)?:
                let grouped = Self.rulesByTool(rules, layers: reading.layers)
                let names = grouped.keys.sorted()
                var tools = names.filter { $0 != Self.otherTools }.compactMap { name in
                    grouped[name].map { Tool(name: name, rules: $0) }
                }
                if let other = grouped[Self.otherTools] { tools.append(Tool(name: Self.otherTools, rules: other)) }
                return Action(action: action, count: rules.count, tools: tools)
            case .count(let count)? where count >= 0:
                return Action(action: action, count: count, tools: [])
            default:
                return nil
            }
        }
    }

    private static let projectionLimitNote = "Rules may be incomplete. Bellhop shows up to "
        + "\(ClaudeSettingsProjection.maxListItems) rules per action and "
        + "\(ClaudeSettingsProjection.maxStringCharacters) characters per rule."

    private static func reachesProjectionLimit(_ value: HarnessValue?) -> Bool {
        guard case .list(let rules)? = value else { return false }
        return rules.count >= ClaudeSettingsProjection.maxListItems
            || rules.contains { $0.count >= ClaudeSettingsProjection.maxStringCharacters }
    }

    private static func rulesByTool(_ rules: [String], layers: [HarnessLayerValue]) -> [String: [AgentListItem]] {
        var sources: [String: HarnessLayer] = [:]
        for layer in layers where !layer.ignored {
            guard case .list(let items) = layer.value else { continue }
            for item in items where sources[item] == nil { sources[item] = layer.layer }
        }
        return rules.reduce(into: [:]) { groups, rule in
            let text = AgentRows.clean(rule)
            let origin = sources[rule].map { AgentRows.originName($0, .claude) }
            let name = tool(text, atProjectionLimit: rule.count == ClaudeSettingsProjection.maxStringCharacters)
            groups[name, default: []].append(AgentListItem(text: text, trailing: origin))
        }
    }

    private static func tool(_ rule: String, atProjectionLimit: Bool) -> String {
        let name: Substring
        // The projection may have cut off the closing parenthesis.
        if let open = rule.firstIndex(of: "("), rule.hasSuffix(")") || atProjectionLimit {
            name = rule[..<open]
        } else {
            name = rule[...]
        }
        let stem = name.hasPrefix("mcp__") && name.hasSuffix("__*") ? name.dropLast() : name
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard stem.first?.isLetter == true, stem.unicodeScalars.allSatisfy(allowed.contains) else { return otherTools }
        return String(name)
    }
}

struct AgentFolderRow: Equatable {
    /// nil is "Your defaults".
    let path: String?
    let title: String
    let selected: Bool
}

/// One line of a choice page.
struct AgentChoiceRow: Equatable {
    /// The choice's position among the row's choices, which `AgentsAction.pick` names. Nil for a value
    /// set by hand that the page does not offer: it is shown and is no target.
    let option: Int?
    let name: String
    let note: String?
    /// The value in the user's own file.
    let ticked: Bool
}

/// One layer that sets the row, for "WHERE IT COMES FROM".
struct AgentSource: Equatable {
    let layer: String
    let value: String
    /// `In effect` or `Configured` on the winning layer, `Ignored` on a skipped layer,
    /// and `Unconfirmed` when the read cannot establish the value in effect.
    let note: String?
}

struct AgentChoiceOverride: Equatable {
    let effectiveValue: String
    let savedValue: String
}

struct AgentChoicePage: Equatable {
    let id: HarnessRowID
    let title: String
    let rows: [AgentChoiceRow]
    let sources: [AgentSource]
    let footer: String
    /// A managed layer pins the row: nothing on the page is a target.
    let locked: Bool
}

/// The question a change asks before it is written: two lines and two buttons, under the row.
struct AgentsQuestion: Equatable {
    let row: HarnessRowID
    /// The choice's position on a choice page; nil for a switch.
    let option: Int?
    let text: String
    let detail: String
    let confirm: String
    let request: HarnessWriteRequest
    /// A loosening change: only a click on the button writes it, never Return.
    let pointerOnly: Bool
}

/// The write that is running.
struct AgentsSaving: Equatable {
    let row: HarnessRowID
    let option: Int?
}

/// What a write said, as a line under the page. No dot: a quiet line in tertiary.
struct AgentsResultStatus: Equatable {
    let text: String
    let dot: AgentsDot?
}

/// One button of a restart row. A button with no `action` is drawn and is not a target.
struct AgentsRestartButton: Equatable, Identifiable {
    let label: String
    let action: AgentsAction?
    /// What VoiceOver adds to a button that is not a target yet.
    let hint: String?
    let primary: Bool
    var id: String { label }
}

/// The question a Restart click opens, in the row it was clicked on.
struct AgentsRestartQuestion: Equatable {
    let text: String
    let detail: String
}

/// One session of "RESTART TO APPLY": what the row says, and the buttons it offers.
struct AgentsRestartLine: Equatable, Identifiable {
    let id: String
    let title: String
    var titleIsShortened = false
    var titleSuffix: String?
    var titleEnding: String { titleSuffix.map { " · \($0)" } ?? "" }
    var namedTitle: String { title + titleEnding }
    /// "Claude Code · ~/Projects/web-app": the first words of the second line.
    let place: String
    /// Where the restart stands: "Idle", "Working. Restart when it is idle.", "Stopping…".
    let state: String
    /// A failure puts its words on a line of their own, after this dot.
    let dot: AgentsDot?
    /// A finished restart reads in tertiary.
    let quiet: Bool
    let buttons: [AgentsRestartButton]
    /// Set while the owner is being asked: the row shows the question instead.
    let question: AgentsRestartQuestion?
    /// What VoiceOver reads for the row's text.
    let spoken: String
}

/// One segment of the Agents page's control: an agent of the roster, and the harness that reads and
/// writes its settings when this build has one.
struct AgentsTab: Equatable, Identifiable {
    let listing: AgentListing
    let harness: AgentHarness?
    var title: String { listing.descriptor.name }
    var id: AgentID { listing.id }
}

// MARK: - Row text

/// Turns a catalog row and its reading into text. Pure.
enum AgentRows {
    /// Characters of a raw value on a row.
    static let rowLimit = 28
    static let defaultsName = "Your defaults"

    static func agentName(_ harness: AgentHarness) -> String {
        switch harness {
        case .claude: AgentDescriptor.claude.name
        case .codex: AgentDescriptor.codex.name
        }
    }

    static func userFileName(_ harness: AgentHarness) -> String {
        switch harness {
        case .claude: "settings.json"
        case .codex: "config.toml"
        }
    }

    static func groupTitle(_ group: HarnessGroup) -> String {
        switch group {
        case .model: "MODEL"
        case .context: "CONTEXT"
        case .subagents: "SUBAGENTS"
        case .permissions: "PERMISSIONS"
        case .tools: "TOOLS"
        case .git: "GIT"
        case .notifications: "NOTIFICATIONS"
        case .privacy: "PRIVACY AND UPDATES"
        case .provider: "PROVIDER"
        }
    }

    static func originName(_ layer: HarnessLayer, _ harness: AgentHarness) -> String {
        switch layer {
        case .user: userFileName(harness)
        case .project: "Project"
        case .local: "Project (local)"
        case .environment: "Environment"
        case .managed: "Managed"
        case .flags: "Launch flags"
        }
    }

    /// Rows of file names come from a folder, not from the settings file `originName` names.
    static func originName(_ layer: HarnessLayer, of setting: HarnessSetting) -> String {
        guard case .fileNames = setting.read, layer == .user else { return originName(layer, setting.harness) }
        return setting.harness == .claude ? "Your Claude folder" : "Your Codex folder"
    }

    // MARK: Text hygiene

    /// Control characters, line and paragraph separators and the bidirectional overrides never reach a label.
    static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            default: break
            }
            return !(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value)
        }))
    }

    /// `clean`, then cut in the middle to `limit` characters.
    static func cut(_ text: String, limit: Int = rowLimit) -> String {
        RowText.truncateMiddle(clean(text), limit: limit)
    }

    /// `1234567` as `1,234,567`.
    static func grouped(_ number: Int) -> String {
        let digits = String(number.magnitude)
        var out = ""
        for (offset, digit) in digits.reversed().enumerated() {
            if offset > 0, offset % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return (number < 0 ? "-" : "") + String(out.reversed())
    }

    /// `None`, `1`, `n`.
    static func countText(_ count: Int) -> String { count <= 0 ? "None" : "\(count)" }

    static func effortName(_ word: String) -> String {
        switch word {
        case "xhigh": "Extra high"
        default: word.prefix(1).uppercased() + word.dropFirst()
        }
    }

    // MARK: Values

    struct Described {
        let text: String
        let unset: Bool
        /// Raw text from a harness file: cut on a row. A fixed note is not.
        let cuttable: Bool
    }

    private static let modelRows: Set<String> = ["claude.model", "claude.subagentModel"]
    private static let codexModelRows: Set<String> = ["codex.model", "codex.reviewModel", "codex.subagentModel"]
    private static let effortRows: Set<String> = [
        "claude.effort", "claude.effortAll", "claude.effortCap", "claude.subagentEffort",
        "codex.effort", "codex.planEffort", "codex.subagentEffort",
    ]
    private static let tokenRows: Set<String> = ["claude.compactAt", "claude.compactAtModel", "codex.compactAt"]
    private static let groupedRows: Set<String> = ["codex.window", "codex.toolOutput", "codex.docBytes"]

    private static func describe(_ setting: HarnessSetting, _ reading: HarnessReading?,
                                 in snapshot: HarnessSnapshot) -> Described {
        if case .fixed(let note) = setting.read { return Described(text: note, unset: false, cuttable: false) }
        guard let value = reading?.value else { return unsetDescription(setting) }
        return Described(text: valueText(setting, value, in: snapshot), unset: false, cuttable: true)
    }

    static func unsetDescription(_ setting: HarnessSetting) -> Described {
        func described(_ text: String) -> Described { Described(text: text, unset: true, cuttable: false) }
        // The catalog's own display text first (a toggle reads its default state), then the list's "None".
        if let text = setting.unsetText { return described(text) }
        if setting.kind == .list { return described("None") }
        if let write = setting.write {
            if let name = write.unsetName { return described(name) }
            if case .onOff(let on, let off) = write.options {
                if on == .remove { return described("On") }
                if off == .remove { return described("Off") }
            }
        }
        return described("Default")
    }

    static func valueText(_ setting: HarnessSetting, _ value: HarnessValue,
                                  in snapshot: HarnessSnapshot) -> String {
        switch value {
        case .present: return "Set"
        case .count(let count): return countText(count)
        case .list(let items):
            if setting.id == "codex.notifications" { return "Custom" }
            if setting.read == .enabledMembers {
                // Members arrive as `on:<name>` and `off:<name>`; the summary counts the ones that are on.
                return items.isEmpty ? "None" : "\(enabledMembers(items).filter { $0.on == true }.count) on"
            }
            return countText(items.count)
        case .bool(let on): return on ? "On" : "Off"
        case .int(let number): return numberText(setting, number)
        case .string(let raw): return stringText(setting, clean(raw), in: snapshot)
        }
    }

    private static func numberText(_ setting: HarnessSetting, _ number: Int) -> String {
        if tokenRows.contains(setting.id) || groupedRows.contains(setting.id) { return grouped(number) }
        if setting.id == "claude.retention" { return number == 1 ? "1 day" : "\(number) days" }
        return "\(number)"
    }

    private static func stringText(_ setting: HarnessSetting, _ raw: String, in snapshot: HarnessSnapshot) -> String {
        let id = setting.id
        if modelRows.contains(id) { return ModelNames.display(raw) ?? raw }
        if codexModelRows.contains(id) { return snapshot.models.first { $0.id == raw }?.name ?? raw }
        if effortRows.contains(id) { return effortName(raw) }
        if id == "codex.speed" {
            return snapshot.models.lazy.flatMap(\.tiers).first { $0.id == raw }?.name ?? raw
        }
        if tokenRows.contains(id) {
            if raw == "auto" { return "Auto" }
            if let number = Int(raw) { return grouped(number) }
            return raw
        }
        if groupedRows.contains(id), let number = Int(raw) { return grouped(number) }
        if id == "claude.retention", let number = Int(raw) { return numberText(setting, number) }
        if let named = namedValue(id, raw) { return named }
        if setting.kind != .choice, raw == "true" { return "On" }
        if setting.kind != .choice, raw == "false" { return "Off" }
        if id == "claude.commitTrailer" || id == "claude.prLine" { return raw.isEmpty ? "Off" : "Custom" }
        return raw
    }

    /// The fixed vocabularies, by row, since `auto` means three things.
    private static func namedValue(_ id: String, _ raw: String) -> String? {
        let table: [String: [String: String]] = [
            "claude.mode": ["plan": "Plan", "default": "Manual", "manual": "Manual", "acceptEdits": "Accept edits",
                            "auto": "Auto", "dontAsk": "Don't ask", "bypassPermissions": "Bypass permissions"],
            "codex.approval": ["on-request": "On request", "never": "Never ask", "untrusted": "Untrusted only",
                               "granular": "Custom"],
            "codex.reviewer": ["user": "You", "auto_review": "Auto review", "guardian_subagent": "Auto review"],
            "codex.sandbox": ["read-only": "Read only", "workspace-write": "Workspace write",
                              "danger-full-access": "Full access"],
            "codex.profile": [":read-only": "Read only", ":workspace": "Workspace",
                              ":danger-full-access": "Full access"],
            "codex.web": ["disabled": "Off", "cached": "Cached", "indexed": "Indexed", "live": "Live"],
            "claude.notify": ["auto": "Automatic", "terminal_bell": "Terminal bell", "iterm2": "iTerm2",
                              "kitty": "Kitty", "ghostty": "Ghostty", "notifications_disabled": "Off"],
        ]
        return table[id]?[raw]
    }

    // MARK: Warnings

    /// The amber dot a value in effect earns, if any.
    static func warning(_ id: String, _ value: HarnessValue?) -> AgentWarning? {
        guard let value else { return nil }
        switch (id, value) {
        case ("claude.mode", .string("bypassPermissions")), ("claude.mode", .string("dontAsk")),
             ("codex.approval", .string("never")):
            return .promptsOff
        case ("codex.sandbox", .string("danger-full-access")), ("codex.profile", .string(":danger-full-access")):
            return .fullAccess
        case ("claude.hooksOff", .bool(true)), ("claude.warningHidden", .bool(true)),
             ("claude.hooksOff", .string("true")), ("claude.warningHidden", .string("true")):
            return .caution
        default:
            return nil
        }
    }

    /// Codex takes `sandbox_mode` from any loaded config file over the permission profile, unless managed
    /// settings list the profiles it may use. A read that got no answer about those settings cannot rule that out.
    static func ignoresProfile(_ snapshot: HarnessSnapshot) -> Bool {
        lookup("codex.sandbox", in: snapshot)?.value != nil
            && snapshot.requirements?.allowedPermissionProfiles == nil
            && !snapshot.blind.contains { $0 == "managed" || $0 == "requirements" }
    }

    /// A reading's own dot: an ignored permission profile grants nothing.
    static func warning(_ reading: HarnessReading, in snapshot: HarnessSnapshot) -> AgentWarning? {
        if reading.id == "codex.profile", ignoresProfile(snapshot) { return nil }
        return warning(reading.id, reading.value)
    }

    /// What a harness's snapshot says about prompts and access: `promptsOff` beats `fullAccess`.
    static func rootWarning(_ snapshot: HarnessSnapshot) -> AgentWarning? {
        let found = snapshot.readings.filter { $0.instance == nil }
            .compactMap { warning($0, in: snapshot) }.filter { $0 != .caution }
        return found.contains(.promptsOff) ? .promptsOff : found.first
    }

    static func phrase(_ warning: AgentWarning) -> String? {
        switch warning {
        case .promptsOff: "Prompts off"
        case .fullAccess: "Full access"
        case .caution: nil
        }
    }

    /// The root row's value: empty with nothing to warn about.
    static func rootValue(claude: AgentWarning?, codex: AgentWarning?) -> String {
        let claudePhrase = claude.flatMap(phrase), codexPhrase = codex.flatMap(phrase)
        switch (claudePhrase, codexPhrase) {
        case (nil, nil): return ""
        case (let one?, nil): return "\(one) in Claude Code"
        case (nil, let one?): return "\(one) in Codex"
        case (let one?, let other?):
            if one == other { return "\(one) in both" }
            return "\(one) in Claude Code, \(other.prefix(1).lowercased() + other.dropFirst()) in Codex"
        }
    }

    // MARK: Rows

    static func lookup(_ id: String, _ instance: String? = nil, in snapshot: HarnessSnapshot) -> HarnessReading? {
        snapshot.readings.first { $0.id == id && $0.instance == instance }
    }

    static func isConfigured(_ reading: HarnessReading?) -> Bool {
        reading.map { $0.value != nil || !$0.layers.isEmpty } ?? false
    }

    /// The groups of one harness's page, in the order of `HarnessGroup`. A group with no row is left out.
    /// `writable` is false while a write runs or a read has failed: choices and switches then show their
    /// value and are no target. `saving` is the row a running write is for.
    static func groups(_ harness: AgentHarness, _ snapshot: HarnessSnapshot, writable: Bool = true,
                       saving: HarnessRowID? = nil) -> [AgentGroup] {
        HarnessGroup.allCases.compactMap { group in
            var rows = HarnessCatalog.settings(harness, group).flatMap {
                settingRows($0, in: snapshot, writable: writable, saving: saving)
            }
            if rows.isEmpty, harness == .claude, group == .provider {
                rows = [AgentRow(id: HarnessRowID("claude.provider"), label: "Provider", value: "Anthropic",
                                 fullValue: "Anthropic", valueIsUnset: false, origin: nil, warning: nil,
                                 locked: false, opens: false)]
            }
            return rows.isEmpty ? nil : AgentGroup(group: group, title: groupTitle(group), rows: rows)
        }
    }

    /// The value in the user's own file, the one a change writes.
    static func userValue(_ reading: HarnessReading?) -> HarnessValue? {
        reading?.layers.first { $0.layer == .user }?.value
    }

    /// The other key in the user's file that turns this setting off. Writing the setting's own key leaves
    /// that one in place, so no switch can turn it back on.
    static func offKey(_ reading: HarnessReading?) -> String? {
        reading?.layers.first { $0.layer == .user }?.detail
    }

    /// Whether removing the user's empty attribution text leaves no text set in any file while
    /// `includeCoAuthoredBy` is false. Claude Code then follows that key, which turns both texts off.
    static func fallsBackToOldKey(_ reading: HarnessReading?, in snapshot: HarnessSnapshot) -> Bool {
        let texts = ["claude.commitTrailer", "claude.prLine"]
        guard let reading, texts.contains(reading.id), offKey(reading) == nil, userValue(reading) == .string(""),
              // The key has no value in effect while a text is set, so its highest file says what would apply.
              lookup("claude.coAuthored", in: snapshot)?.layers.first?.value == .bool(false) else { return false }
        return !texts.contains { id in
            lookup(id, in: snapshot)?.layers.contains {
                $0.detail == nil && !(id == reading.id && $0.layer == .user)
            } ?? false
        }
    }

    /// What changing one attribution text does to the other one. Claude Code follows the old key when
    /// no file sets either text. Adding or removing a user text can change that in other folders too.
    static func otherTextNote(_ id: String, turnOn: Bool, in snapshot: HarnessSnapshot) -> String? {
        let texts = ["claude.commitTrailer", "claude.prLine"]
        guard texts.contains(id), let other = texts.first(where: { $0 != id }) else { return nil }
        let userOldKeyOff = userValue(lookup("claude.coAuthored", in: snapshot)) == .bool(false)
        if turnOn {
            // Removing the last user text lets the old key take over in folders without overrides.
            guard userOldKeyOff, userValue(lookup(id, in: snapshot)) == .string(""),
                  userValue(lookup(other, in: snapshot)) == nil else { return nil }
            let staysOff = id == "claude.commitTrailer" ? "commits" : "pull requests"
            let turnsOff = other == "claude.commitTrailer" ? "commits" : "pull requests"
            return "In folders without overrides, it stays off for \(staysOff) and turns off for \(turnsOff)."
        }
        guard let label = HarnessCatalog.setting(other)?.label else { return nil }
        // Any further layer, such as `attribution: false` in another file, would still hold it off here.
        let here = lookup(other, in: snapshot)?.layers.map(\.detail) == ["includeCoAuthoredBy"]
        // The user's file sets no text and no `attribution: false`, so its old key is what decides elsewhere.
        let elsewhere = userOldKeyOff && texts.allSatisfy {
            let reading = lookup($0, in: snapshot)
            return userValue(reading) == nil || offKey(reading) == "includeCoAuthoredBy"
        }
        let scope: String
        switch (here, elsewhere) {
        case (true, false): scope = "in this folder"
        case (true, true): scope = "in this folder and others"
        case (false, true): scope = "in other folders"
        case (false, false): return nil
        }
        return "Also turns on \(label) \(scope)."
    }

    /// A setting's row as the user's own file alone gives it, whatever another layer puts in effect.
    static func ownRow(_ setting: HarnessSetting, _ id: HarnessRowID, in snapshot: HarnessSnapshot, writable: Bool,
                       saving: HarnessRowID?) -> AgentRow {
        var own = lookup(id.setting, id.instance, in: snapshot)
            ?? HarnessReading(id: id.setting, instance: id.instance)
        own.value = userValue(own)
        own.origin = own.value == nil ? nil : .user
        return row(setting, id: id, label: rowLabel(setting, id.instance), reading: own, in: snapshot,
                   writable: writable, saving: saving)
    }

    static func settingRows(_ setting: HarnessSetting, in snapshot: HarnessSnapshot, writable: Bool = true,
                            saving: HarnessRowID? = nil) -> [AgentRow] {
        // Claude's three rule lists are one summary row, not a page each.
        if setting.id == "claude.ask" || setting.id == "claude.deny" { return [] }
        if setting.id == "claude.allow" { return [rulesSummary(snapshot)] }
        if setting.path.contains(.each) {
            return eachRows(setting, in: snapshot, writable: writable, saving: saving)
        }
        let reading = lookup(setting.id, in: snapshot)
        guard setting.shownWhenUnset || reading?.value != nil else { return [] }
        return [row(setting, id: HarnessRowID(setting.id), label: setting.label, reading: reading, in: snapshot,
                    writable: writable, saving: saving)]
    }

    /// A row of an `each` path: the label with the member after it, as the member is named on a row.
    static func rowLabel(_ setting: HarnessSetting, _ instance: String?) -> String {
        guard let instance else { return clean(setting.label) }
        return clean("\(setting.label) · \(ModelNames.display(clean(instance)) ?? clean(instance))")
    }

    private static func eachRows(_ setting: HarnessSetting, in snapshot: HarnessSnapshot, writable: Bool,
                                 saving: HarnessRowID?) -> [AgentRow] {
        let members = snapshot.readings.filter { $0.id == setting.id && $0.instance != nil }
        guard !members.isEmpty else {
            // With no per-model entry, Bellhop does not guess which ID an alias resolves to.
            guard setting.id == "claude.effort" else { return [] }
            return [AgentRow(id: HarnessRowID(setting.id), label: setting.label,
                             value: "Set per model with /effort in Claude Code",
                             fullValue: "Set per model with /effort in Claude Code", valueIsUnset: true,
                             origin: nil, warning: nil, locked: false, opens: false)]
        }
        return members.compactMap { member in
            guard let instance = member.instance else { return nil }
            return row(setting, id: HarnessRowID(setting.id, instance), label: rowLabel(setting, instance),
                       reading: member, in: snapshot, writable: writable, saving: saving)
        }
    }

    private static func row(_ setting: HarnessSetting, id: HarnessRowID, label: String, reading: HarnessReading?,
                            in snapshot: HarnessSnapshot, writable: Bool, saving: HarnessRowID?) -> AgentRow {
        let described = describe(setting, reading, in: snapshot)
        let locked = reading?.locked ?? false
        let isList = setting.kind == .list
        let origin = isList ? nil : reading?.origin.map { originName($0, setting.harness) }
        var built = AgentRow(id: id, label: clean(label),
                             value: described.cuttable ? cut(described.text) : described.text,
                             fullValue: described.text, valueIsUnset: described.unset, origin: origin,
                             warning: reading.flatMap { warning($0, in: snapshot) }, locked: locked,
                             opens: !locked && opensAPage(setting, reading))
        built.control = control(setting, reading, in: snapshot)
        built.enabled = writable
        // A one-way switch that is already on has no side to move to: it is shown and is no target.
        if case .toggle(let on)? = built.control, case .onOff(let onSide, let offSide)? = setting.write?.options,
           (on ? offSide : onSide) == .notOffered {
            built.enabled = false
        }
        built.saving = saving == id
        return built
    }

    // MARK: Controls

    /// A choice or a switch, when the catalog lets the page change the row and no managed layer pins it.
    /// A member row has a control only for a member the user's own file holds: a member that only a project
    /// file has would be refused, and a snapshot that does not say is treated as not holding it.
    private static func control(_ setting: HarnessSetting, _ reading: HarnessReading?,
                                in snapshot: HarnessSnapshot) -> AgentControl? {
        guard setting.write != nil, reading?.locked != true, offKey(reading) == nil,
              !fallsBackToOldKey(reading, in: snapshot) else { return nil }
        if setting.path.contains(.each), reading?.inUserFile != true { return nil }
        switch setting.kind {
        case .choice:
            return .choice
        case .toggle:
            return switchState(setting, reading?.value).map { .toggle(on: $0) }
        case .list, .info:
            return nil
        }
    }

    /// `"true"` and `"false"` read as the booleans they spell.
    private static func normalized(_ value: HarnessValue?) -> HarnessValue? {
        guard case .string(let text)? = value else { return value }
        switch text {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return value
        }
    }

    /// Whether a switch is on. Unset reads as the row's default state. A value that is neither side
    /// is on when the default is on (a custom attribution text counts as on) and off when the default
    /// is off; a value no switch can show, such as a list of events, has no state and so no switch.
    static func switchState(_ setting: HarnessSetting, _ value: HarnessValue?) -> Bool? {
        guard case .onOff(let on, let off)? = setting.write?.options else { return nil }
        func written(_ side: HarnessSide) -> HarnessValue? {
            if case .write(let value) = side { return value }
            return nil
        }
        guard let value = normalized(value) else {
            switch setting.unsetText {
            case "On": return true
            case "Off": return false
            default: return on == .remove ? true : (off == .remove ? false : nil)
            }
        }
        if let onValue = written(on), value == onValue { return true }
        if let offValue = written(off), value == offValue { return false }
        switch value {
        case .string, .bool, .int: break
        case .list, .count, .present: return nil
        }
        if on == .remove { return true }
        if off == .remove { return false }
        return nil
    }

    private static func rulesSummary(_ snapshot: HarnessSnapshot) -> AgentRow {
        func count(_ id: String) -> Int {
            switch lookup(id, in: snapshot)?.value {
            case .list(let items)?: items.count
            case .count(let number)?: number
            default: 0
            }
        }
        let (allow, ask, deny) = (count(AgentRuleAction.allow.setting), count(AgentRuleAction.ask.setting),
                                  count(AgentRuleAction.deny.setting))
        let none = allow == 0 && ask == 0 && deny == 0
        let configured = AgentRuleAction.allCases.contains { isConfigured(lookup($0.setting, in: snapshot)) }
        let text = none ? "None" : "\(allow) allow · \(ask) ask · \(deny) deny"
        return AgentRow(id: AgentTopics.rulesRow, label: "Rules", value: text, fullValue: text,
                        valueIsUnset: !configured, origin: nil, warning: nil, locked: false, opens: true)
    }

    // MARK: Lists

    /// A list with items to show, or `effortAll`, which lists the layers that set it.
    private static func opensAPage(_ setting: HarnessSetting, _ reading: HarnessReading?) -> Bool {
        if setting.id == "claude.effortAll" { return reading?.value != nil }
        guard setting.kind == .list else { return false }
        switch setting.read {
        case .names, .enabledMembers, .fileNames, .merged: return !members(of: reading).isEmpty
        case .scalar, .presence, .count, .fixed: return false
        }
    }

    private static func members(of reading: HarnessReading?) -> [String] {
        switch reading?.value {
        case .list(let items)?: items.map(clean)
        case .string(let item)?: [clean(item)]
        default: []
        }
    }

    /// `on:<name>` and `off:<name>`, in source order. An entry with neither prefix has no state.
    static func enabledMembers(_ items: [String]) -> [(name: String, on: Bool?)] {
        items.map { item in
            let text = clean(item)
            if text.hasPrefix("on:") { return (String(text.dropFirst(3)), true) }
            if text.hasPrefix("off:") { return (String(text.dropFirst(4)), false) }
            return (text, nil)
        }
    }

    /// The page a list row opens, or nil for a row that opens none.
    static func listPage(_ id: HarnessRowID, _ harness: AgentHarness, in snapshot: HarnessSnapshot) -> AgentListPage? {
        guard let setting = HarnessCatalog.setting(id.setting), setting.harness == harness else { return nil }
        let reading = lookup(id.setting, id.instance, in: snapshot)
        guard opensAPage(setting, reading), let reading else { return nil }
        if setting.id == "claude.effortAll" {
            let items = reading.layers.map {
                AgentListItem(text: effortText($0.value), trailing: originName($0.layer, of: setting))
            }
            return AgentListPage(title: setting.label, items: items,
                                 footer: "Current models ignore this in your own settings, but follow it in a project’s.")
        }
        if setting.read == .enabledMembers, case .list(let entries)? = reading.value {
            let items = enabledMembers(entries).map { member in
                AgentListItem(text: member.name, trailing: member.on.map { $0 ? "On" : "Off" })
            }
            return AgentListPage(title: setting.label, items: items, footer: nil)
        }
        let items = members(of: reading).map { name in
            AgentListItem(text: name, trailing: itemOrigin(name, in: reading).map { originName($0, of: setting) })
        }
        return AgentListPage(title: setting.label, items: items, footer: nil)
    }

    /// The layer an item comes from: the first layer, highest first, that is not ignored and whose
    /// value holds it. Both projections give one value per layer, a `.list` of the layer's items, and
    /// set no per-item detail. A list of file names read from the harness's own home has no layers,
    /// so the reading's own origin speaks for every item. An `on:` or `off:` prefix is not part of the name.
    private static func itemOrigin(_ item: String, in reading: HarnessReading) -> HarnessLayer? {
        func name(_ text: String) -> String { enabledMembers([text]).first?.name ?? text }
        func holds(_ value: HarnessValue) -> Bool {
            switch value {
            case .list(let entries): entries.contains { clean($0) == item || name($0) == name(item) }
            case .string(let entry): clean(entry) == item || name(entry) == name(item)
            default: false
            }
        }
        if reading.layers.isEmpty { return reading.origin }
        return reading.layers.first { !$0.ignored && holds($0.value) }?.layer
    }

    private static func effortText(_ value: HarnessValue) -> String {
        if case .string(let word) = value { return effortName(clean(word)) }
        return "Set"
    }

    // MARK: Choices

    /// What a change applies to, as the footer of a choice page and the end of a question.
    static func appliesText(_ applies: HarnessApplies, harness: AgentHarness) -> String {
        switch applies {
        case .newSessions: "Applies to new sessions."
        case .live: "Open sessions pick this up at once."
        case .reload: "Open Codex sessions reload it."
        case .restart: "Applies after Codex restarts."
        case .unknown: "\(agentName(harness)) doesn’t specify when this takes effect."
        }
    }

    private static let unlistedModelNote = "Codex didn't list this model's choices."

    /// The Codex model whose choices an effort or speed row lists: the one the named row holds, else the
    /// session's, else the one `model/list` marks as the default. Nil when the list does not know it.
    private static func advertisedModel(_ ofModel: String, in snapshot: HarnessSnapshot) -> HarnessModel? {
        func held(_ id: String) -> String? {
            if case .string(let value)? = lookup(id, in: snapshot)?.value { return value }
            return nil
        }
        guard let id = held(ofModel) ?? held("codex.model") else { return snapshot.models.first { $0.isDefault } }
        return snapshot.models.first { $0.id == id }
    }

    /// The model a row's choices follow, when the row's choices are a model's.
    private static func followedModel(_ write: HarnessWrite) -> String? {
        switch write.options {
        case .efforts(let ofModel), .serviceTiers(let ofModel): ofModel
        default: nil
        }
    }

    private static func choiceKey(_ value: HarnessValue?) -> String? {
        switch value {
        case .string(let text)?: text
        case .int(let number)?: "\(number)"
        case .bool(let flag)?: "\(flag)"
        default: nil
        }
    }

    /// True when `option` is what the user's own file holds: no value is the unset entry. A token count
    /// the harness wrote as text still matches the number.
    private static func isCurrent(_ option: HarnessValue?, _ user: HarnessValue?) -> Bool {
        guard let option else { return user == nil }
        guard user != nil else { return false }
        guard let left = choiceKey(option), let right = choiceKey(user) else { return false }
        return left == right
    }

    private static func choiceName(_ setting: HarnessSetting, _ option: HarnessOption) -> String {
        // A Claude model ID reads as its model's name; an alias already has one.
        if modelRows.contains(setting.id), case .string(let raw)? = option.value, option.name == raw {
            return clean(ModelNames.display(raw) ?? raw)
        }
        return clean(option.name)
    }

    /// The page a choice row opens: its choices with a tick on the user's own value, the layers that
    /// set it and what the change applies to. Nil for a row with no choices to offer. `catalog` finds a
    /// row by id; tests give it rows the shipped table does not have.
    static func choicePage(_ id: HarnessRowID, _ harness: AgentHarness, in snapshot: HarnessSnapshot,
                           catalog: (String) -> HarnessSetting? = { HarnessCatalog.setting($0) }) -> AgentChoicePage? {
        guard let setting = catalog(id.setting), setting.harness == harness, setting.kind == .choice,
              let write = setting.write, (id.instance != nil) == setting.path.contains(.each) else { return nil }
        let reading = lookup(id.setting, id.instance, in: snapshot)
        // A member row is for a member the user's own file holds: the write never creates one, and a
        // member that only a project file has would be refused.
        if id.instance != nil, reading?.inUserFile != true { return nil }
        let options = HarnessCatalog.options(for: setting, instance: id.instance, in: snapshot)
        let user = reading?.layers.first { $0.layer == .user }?.value
        let followed = followedModel(write).flatMap { advertisedModel($0, in: snapshot) }
        var rows = options.enumerated().map { index, option -> AgentChoiceRow in
            var note: String?
            if case .efforts = write.options, case .string(let word)? = option.value,
               word == followed?.defaultEffort {
                note = "Default for this model"
            }
            return AgentChoiceRow(option: index, name: choiceName(setting, option), note: note,
                                  ticked: isCurrent(option.value, user))
        }
        if let user, !rows.contains(where: \.ticked) {
            // A value set by hand that the page does not offer: listed after the unset entry, ticked, no target.
            let byHand = AgentChoiceRow(option: nil, name: valueText(setting, user, in: snapshot),
                                        note: "Set by hand", ticked: true)
            rows.insert(byHand, at: options.first?.value == nil && !options.isEmpty ? 1 : 0)
        }
        var footer = appliesText(setting.applies, harness: setting.harness)
        if followedModel(write) != nil, followed == nil { footer += " " + unlistedModelNote }
        return AgentChoicePage(id: id, title: rowLabel(setting, id.instance), rows: rows,
                               sources: sources(setting, reading, in: snapshot), footer: footer,
                               locked: reading?.locked ?? false)
    }

    static func projectOverride(_ setting: HarnessSetting, reading: HarnessReading?, user: HarnessValue?,
                                        in snapshot: HarnessSnapshot) -> AgentChoiceOverride? {
        guard let reading, let effective = reading.value, reading.origin == .project || reading.origin == .local,
              effective != user, !isCurrent(effective, user) else { return nil }

        var effectiveValue = valueText(setting, effective, in: snapshot)
        var savedValue = user.map { valueText(setting, $0, in: snapshot) } ?? "Not set"
        // Model names can omit a release date or context suffix that distinguishes the two IDs.
        if effectiveValue == savedValue, let effectiveKey = choiceKey(effective), let savedKey = choiceKey(user) {
            effectiveValue = clean(effectiveKey)
            savedValue = clean(savedKey)
        }
        return AgentChoiceOverride(effectiveValue: effectiveValue, savedValue: savedValue)
    }

    /// Whether several layers make a list's value, so that the top one does not hold it alone.
    static func isMerged(_ setting: HarnessSetting, _ reading: HarnessReading) -> Bool {
        let live = reading.layers.filter { !$0.ignored }
        guard setting.kind == .list, live.count > 1 else { return false }
        // Equal counts do not show that the top file holds every item: another file's may be zero or name the
        // same one. Codex takes an array whole from its highest file, so its folder count is that file's alone.
        if case .count = setting.read, setting.id != "codex.sandboxFolders" { return true }
        return live[0].value != reading.value
    }

    /// Whether some file sets the switch, and the value in effect is `on`. An unset switch holds neither side.
    static func holds(_ id: String, _ on: Bool, in snapshot: HarnessSnapshot) -> Bool {
        normalized(lookup(id, in: snapshot)?.value) == .bool(on)
    }

    /// Whether another setting keeps a value from doing anything, or leaves open which of the two does.
    private static func isInert(_ setting: HarnessSetting, _ reading: HarnessReading, in snapshot: HarnessSnapshot) -> Bool {
        switch setting.id {
        case "claude.hooks", "claude.statusLine":
            return holds("claude.hooksOff", true, in: snapshot)
        case "claude.idleCompact":
            return holds("claude.compactOn", false, in: snapshot) && !holds(setting.id, false, in: snapshot)
        case "claude.remoteStart":
            return holds("claude.remoteOff", true, in: snapshot) && !holds(setting.id, false, in: snapshot)
        case "claude.memoryFolder":
            return holds("claude.memory", false, in: snapshot)
        case "claude.compactAt", "claude.compactPct":
            return holds("claude.compactOn", false, in: snapshot)
        case "claude.compactAtModel":
            if holds("claude.compactOn", false, in: snapshot) { return true }
            // A model's own window beats the general one in the same file. Across files Claude Code's
            // reference does not say which wins.
            let highestFirst: [HarnessLayer] = [.environment, .local, .project, .user]
            guard let general = lookup("claude.compactAt", in: snapshot)?.origin.flatMap(highestFirst.firstIndex(of:)),
                  let own = reading.origin.flatMap(highestFirst.firstIndex(of:)) else { return false }
            return general < own
        case "claude.sandboxNetwork", "claude.sandboxFiles":
            return !holds("claude.sandbox", true, in: snapshot)
        case "codex.sandboxNetwork", "codex.sandboxFolders":
            // Both belong to Codex's `workspace-write` sandbox, and an unset mode does not say which one runs.
            return lookup("codex.sandbox", in: snapshot)?.value != .string("workspace-write")
        default:
            return false
        }
    }

    struct SettingSource {
        enum Status { case unmarked, inEffect, ignored, unset }

        let layer: String
        let value: String
        let status: Status

        static func unset(_ value: String) -> SettingSource {
            SettingSource(layer: "No value in visible settings", value: value, status: .unset)
        }

        var note: String? {
            switch status {
            case .inEffect: "In effect"
            case .ignored: "Ignored"
            case .unmarked, .unset: nil
            }
        }

        var display: AgentSource { AgentSource(layer: layer, value: value, note: note) }
    }

    static func sources(_ setting: HarnessSetting, _ reading: HarnessReading?, in snapshot: HarnessSnapshot) -> [AgentSource] {
        settingSources(setting, reading, in: snapshot).map(\.display)
    }

    /// "WHERE IT COMES FROM": every layer that sets the row, highest first, with the one that holds the
    /// value in effect marked. Nothing set anywhere reads as the row's unset state. No layer is marked on a
    /// merged list, on a value another setting makes inert, or on the user's own `effortLevel`, which
    /// current models ignore.
    static func settingSources(_ setting: HarnessSetting, _ reading: HarnessReading?,
                               in snapshot: HarnessSnapshot) -> [SettingSource] {
        var layers = reading?.layers ?? []
        if layers.isEmpty, let value = reading?.value, let origin = reading?.origin {
            layers = [HarnessLayerValue(layer: origin, detail: reading?.originDetail, value: value)]
        }
        guard let reading, !layers.isEmpty else {
            return [.unset(unsetDescription(setting).text)]
        }
        let skipped = setting.id == "codex.profile" && ignoresProfile(snapshot)
        let unmarked = isMerged(setting, reading) || isInert(setting, reading, in: snapshot)
        let winner = unmarked ? nil : layers.firstIndex {
            !$0.ignored && $0.layer == reading.origin && $0.value == reading.value
        }
        return layers.enumerated().map { index, layer in
            let status: SettingSource.Status
            if layer.ignored || skipped {
                status = .ignored
            } else if index == winner, !(setting.id == "claude.effortAll" && layer.layer == .user) {
                status = .inEffect
            } else {
                status = .unmarked
            }
            return SettingSource(layer: originName(layer.layer, of: setting),
                                 value: cut(valueText(setting, layer.value, in: snapshot), limit: 40), status: status)
        }
    }

    // MARK: Questions

    /// The consequence a change names in its question, before what it applies to. `switchOn` is a
    /// switch's new state, `current` what the user's file holds now.
    static func consequence(_ setting: HarnessSetting, to target: HarnessValue?, switchOn: Bool? = nil,
                            current: HarnessValue? = nil) -> String? {
        switch setting.id {
        case "claude.fast":
            return switchOn == true ? "Uses your limits faster." : nil
        case "codex.speed":
            return target == nil ? nil : "Uses your limits faster."
        case "claude.memory":
            return switchOn == false ? "Claude stops saving memories between sessions." : nil
        case "claude.commitTrailer", "claude.prLine":
            if switchOn == false, case .string(let text)? = current, !text.isEmpty { return "Replaces your custom text." }
            return nil
        case "claude.subagentModel":
            return "Every subagent uses it."
        case "claude.compactAt", "claude.compactAtModel", "codex.compactAt":
            if case .int(let tokens)? = target, tokens < 200_000 { return "A low limit compacts often." }
            return nil
        case "codex.maxThreads":
            if case .int(let threads)? = target, threads > 4 { return "More threads use your limits faster." }
            return nil
        case "codex.web":
            return target == .string("live") ? "Codex can read live web pages." : nil
        case "codex.mcp":
            return switchOn == true ? "Codex starts this server again." : nil
        default:
            return nil
        }
    }

    /// The sentence for a change that makes the agent ask less, or one Bellhop cannot rank. Nil for a
    /// change that is not loosening.
    static func looseningNote(_ setting: HarnessSetting, from current: HarnessValue?, to target: HarnessValue?,
                              agent: String) -> String? {
        guard HarnessCatalog.loosens(setting, from: current, to: target),
              case .byRank(let ranks, let unset)? = setting.write?.loosens else { return nil }
        func rank(_ value: HarnessValue?) -> Int? {
            guard let value else { return unset }
            guard case .string(let raw) = value else { return nil }
            return ranks[raw]
        }
        if let from = rank(current), let to = rank(target), to > from { return "\(agent) will ask you less." }
        return "Bellhop can't tell whether \(agent) will ask you less."
    }

    // MARK: Results

    /// What a write's answer says, in the words of the page. `folder` is the folder the page was
    /// showing, already shortened.
    static func resultStatus(_ result: HarnessWriteResult, request: HarnessWriteRequest,
                             snapshot: HarnessSnapshot?, folder: String?) -> AgentsResultStatus {
        // The file's name is the harness's own, never a string from the reply.
        let file = userFileName(request.harness)
        switch result.status {
        case "ok":
            if let version = result.version, version == request.version {
                return AgentsResultStatus(text: "Already set.", dot: nil)
            }
            // A file that did not exist has nothing to back up.
            let backup = request.version.isEmpty ? "" : " A backup is beside it."
            return AgentsResultStatus(text: "Saved to \(file).\(backup)", dot: nil)
        case "overridden":
            let layer = result.overriddenBy.map { originName($0, request.harness) } ?? "Another layer"
            let place = folder.map { " in \(clean($0))" } ?? ""
            var effective = ""
            if let value = result.effective, let setting = HarnessCatalog.setting(request.id) {
                let shown = valueText(setting, value, in: snapshot ?? HarnessSnapshot(harness: request.harness))
                effective = ": \(cut(shown, limit: 40)) stays in effect"
            }
            return AgentsResultStatus(text: "Saved, but \(layer) overrides it\(place)\(effective).", dot: .amber)
        case "conflict":
            return AgentsResultStatus(
                text: "\(file) changed while this page was open. Nothing was written. Check the values and try again.",
                dot: .amber)
        case "invalid":
            if request.harness == .codex, result.reason != .staleOption {
                // Codex's phrases already name Codex and the refusal, so one stands alone.
                let message = result.message.map { String(clean($0).prefix(160)) } ?? ""
                return AgentsResultStatus(text: message.isEmpty ? "Codex refused that value." : message, dot: .red)
            }
            return AgentsResultStatus(text: "That choice is no longer offered. Nothing was written.", dot: .amber)
        case "readonly":
            return AgentsResultStatus(text: "Managed settings lock this. Nothing was written.", dot: .amber)
        case "unparsable":
            return AgentsResultStatus(text: "settings.json isn't valid JSON, so Bellhop won't change it.", dot: .red)
        case "backupFailed":
            return AgentsResultStatus(text: "Couldn't back up \(file), so nothing was written.", dot: .red)
        case "refused":
            return AgentsResultStatus(text: "Bellhop doesn't write that setting.", dot: .red)
        default:
            return AgentsResultStatus(text: "Couldn't save to \(file).", dot: .red)
        }
    }

    // MARK: Failures

    static func failureStatus(_ failure: HarnessSettingsStore.Failure, _ harness: AgentHarness) -> AgentsReadStatus {
        switch (failure, harness) {
        case (.unparsable, .claude):
            AgentsReadStatus(text: "settings.json isn't valid JSON. Fix it in an editor; Bellhop won't change it.",
                             dot: .red)
        case (.unreadable, .claude):
            AgentsReadStatus(text: "Couldn't read settings.json.", dot: .red)
        case (.noProgram, .codex):
            AgentsReadStatus(text: "Codex isn't installed, or Bellhop can't find it.", dot: .amber)
        case (.noAnswer, .codex):
            AgentsReadStatus(text: "Codex didn't answer.", dot: .red)
        default:
            AgentsReadStatus(text: "Couldn't read these settings.", dot: .red)
        }
    }
}


// MARK: - Restart text

/// The words of the restart list. Pure: the model turns a row of `SessionRestartModel` into these.
enum AgentsRestartText {
    static let header = "RESTART TO APPLY"
    static let busyHint = "Available when it is idle"
    static let confirmDetail = "Stops it, then resumes it in a new Terminal window. Anything typed but not sent is lost."
    static let untitled = "New session"
    /// Characters of the folder in a row's second line: the rest is cut in the middle.
    static let folderLimit = 26

    /// "Model", "Model and Effort", "Model, Effort and Context".
    static func listed(_ labels: [String]) -> String {
        switch labels.count {
        case 0: return ""
        case 1: return labels[0]
        default: return labels.dropLast().joined(separator: ", ") + " and " + (labels.last ?? "")
        }
    }

    static func verdict(_ verdict: Verdict, phase: Phase) -> String {
        switch verdict {
        case .ready: return phase == .yourTurn ? "Your turn" : "Idle"
        case .busy(let reason): return busy(reason)
        case .unavailable(let reason): return unavailable(reason)
        }
    }

    static func busy(_ reason: BusyReason) -> String {
        switch reason {
        case .otherRestart: "Another restart is running."
        case .needsYou: "Waiting for you."
        case .working: "Working. Restart when it is idle."
        case .subagents(let count): count == 1 ? "Running 1 subagent." : "Running \(count) subagents."
        case .background: "Running a background command."
        case .failedTurn: "Last turn failed."
        case .justChanged: "Just changed."
        }
    }

    static func unavailable(_ reason: UnavailableReason) -> String {
        switch reason {
        case .unsupportedAgent: "Restart isn't available for this agent."
        case .editor: "Runs in VS Code. Restart it there."
        case .noTerminal: "No terminal. Restart it where it runs."
        case .unverifiable: "Bellhop can't confirm which process this is."
        }
    }

    /// A failed restart's words. A failure that left the session running says nothing was done.
    static func failure(_ failure: RestartFailure) -> (text: String, dot: AgentsDot) {
        switch failure {
        case .didNotExit: ("Asked it to stop, but it is still running. Nothing more was sent.", .amber)
        case .changed: ("It started working again, so Bellhop left it alone.", .amber)
        case .unverified: ("Bellhop couldn't confirm the process, so it left it alone.", .amber)
        case .denied: ("macOS wouldn't let Bellhop stop it.", .amber)
        case .preflight(let issue): (issue.message + " Nothing was stopped.", .amber)
        case .resume(let issue): ("Stopped, but Terminal didn't open it. " + issue.message, .red)
        }
    }

    /// A Codex session whose thread Bellhop could not prove it holds right now. Codex keeps no marker of
    /// its thread that Bellhop can read except the rollout it has open, so this is the plain outcome, not
    /// a fault: nothing was stopped, and Restart can be tried again once the session has run a turn.
    static let codexUnproven = "Bellhop can't tell which thread this Codex session is on, so it can't restart it safely."

    /// A stop that was not obeyed in time, whose session has left the store since: it did stop.
    static let stoppedLate = "Asked it to stop, and it has since exited. Open it again from here."

    /// The footer under the list: which settings the sessions predate and what Restart does.
    static func footer(labels: [String], sessions: Int) -> String {
        let named = listed(labels)
        let lead = sessions == 1
            ? "This session started before \(named) changed, so it may still use the old setting."
            : "These sessions started before \(named) changed, so they may still use the old setting."
        return lead + " Restart stops an idle session, then resumes it in a new Terminal window. "
            + "Anything typed but not sent is lost."
    }

    /// The quiet line of the choice page.
    static func notice(_ notice: SessionRestartNotice) -> String {
        let sessions = notice.count == 1 ? "1 open session may" : "\(notice.count) open sessions may"
        let them = notice.count == 1 ? "it" : "them"
        return "\(sessions) still use the old \(listed(notice.labels)). Restart \(them) from Agent settings."
    }
}

// MARK: - The sub-model

/// The Agents page's temporary UI state and its reads. The harness files stay the only copy: nothing
/// here is saved. Inert by default: `AgentsSettingsModel()` holds an inert store, an empty folder
/// list and a reveal that does nothing.
@Observable
final class AgentsSettingsModel {
    static let folderPageFooter = "Folders of your open sessions. A folder shows what its project settings change."
    static let claudeFooter = "Managed settings, your shell environment or a --settings flag can override these "
        + "values. Bellhop can’t see them."
    static let codexFooter = "Codex reports these settings, including project and managed settings."
    /// A Codex that has no settings folder was not asked, so nothing beyond the user's own file was read.
    static let codexUnaskedFooter = "Bellhop can’t see project or managed settings yet."
    /// Folders of live sessions: at most this many.
    static let maxFolders = 8
    /// Characters of the folder on its row.
    static let folderLimit = 34

    let store: HarnessSettingsStore
    /// Which open sessions still run on the settings a write changed, and the restart of each. A write's
    /// result reaches it through `didWrite`; the page only reads it and sends it the owner's clicks.
    let restart: SessionRestartModel
    private(set) var tab: AgentHarness = .claude
    /// The folder whose project layers are read; nil is "Your defaults". It returns there each time settings open.
    private(set) var folder: String?
    private(set) var filter = AgentSettingsFilter()
    let rulesScroll = AgentsRulesScroll()
    /// The question that is open: one at a time, and only on a page that can write.
    private(set) var question: AgentsQuestion?
    /// The write that is running. While it runs no choice or switch is a target.
    private(set) var saving: AgentsSaving?
    /// What the last write said, until the next action or page.
    private(set) var writeStatus: AgentsResultStatus?
    /// The write `writeStatus` speaks of.
    private var written: HarnessWriteRequest?
    /// The choice page that is open: the page `AgentsAction.pick` means.
    private(set) var openChoice: HarnessRowID?
    /// The topics whose folded rows are shown.
    private var expanded: Set<AgentsTopic> = []

    /// The agents the page lists, in the registry's order.
    let roster: [AgentDescriptor]

    private let liveFolders: () -> [String]
    private let homeDirectory: String
    private let fileExists: (String) -> Bool
    private let revealFile: (URL) -> Void
    private let catalog: (String) -> HarnessSetting?

    init(roster: [AgentDescriptor] = AgentDescriptor.all,
         store: HarnessSettingsStore = HarnessSettingsStore(),
         folders: @escaping () -> [String] = { [] },
         home: String = NSHomeDirectory(),
         fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
         reveal: @escaping (URL) -> Void = { _ in },
         catalog: @escaping (String) -> HarnessSetting? = { HarnessCatalog.setting($0) },
         restart: SessionRestartModel = SessionRestartModel()) {
        self.roster = roster
        self.store = store
        self.restart = restart
        liveFolders = folders
        homeDirectory = home
        self.fileExists = fileExists
        revealFile = reveal
        self.catalog = catalog
    }

    // MARK: Reading

    /// Settings became visible: the folder is back to "Your defaults" and each harness is read again
    /// unless a result under five minutes old exists, without `model/list`.
    func settingsDidOpen() {
        folder = nil
        expanded = []
        filter = AgentSettingsFilter()
        // The island closed on a question or a result: neither is there when it comes back. A restart that
        // is running, or failed, is not a question: it stays, and a finished one is dropped.
        question = nil
        writeStatus = nil
        restart.cancel()
        restart.settingsDidOpen()
        for harness in AgentHarness.allCases {
            store.refresh(harness, cwd: nil, force: false, models: false)
        }
    }

    /// The root row opened the page, or a caller that names an agent: choose the tab, then read.
    func enter(showing named: AgentHarness? = nil) {
        tab = AgentTopics.entryTab(named: named, claude: store.last[.claude].flatMap(AgentRows.rootWarning),
                                   codex: store.last[.codex].flatMap(AgentRows.rootWarning), last: tab)
        expanded = []
        filter = AgentSettingsFilter()
        pageDidOpen()
    }

    /// The Agents page opened: read the shown harness, forced, with `model/list`.
    func pageDidOpen() {
        question = nil
        writeStatus = nil
        restart.cancel()
        refreshPage()
    }

    private func refreshPage() { store.refresh(tab, cwd: folder, force: true, models: true) }

    // MARK: What the page shows

    /// The shown harness's last good snapshot for the folder on the page: a snapshot read for another
    /// folder is never drawn under this one.
    var snapshot: HarnessSnapshot? { store.snapshot(tab, cwd: folder) }

    var pageState: AgentsPageState {
        let cached = snapshot != nil
        switch store.load(tab) {
        case .idle: return cached ? .loaded : .loading
        case .loading: return cached ? .refreshing : .loading
        case .loaded: return .loaded
        case .failed(let failure):
            let status = AgentRows.failureStatus(failure, tab)
            return cached ? .failedStale(status) : .failed(status)
        }
    }

    /// Choices and switches are targets only while nothing is being written and the last read worked.
    private var canWrite: Bool {
        guard saving == nil, snapshot != nil else { return false }
        // While the page reads again its version is the old one: a write now would be a stale one.
        switch pageState {
        case .loaded: return true
        case .loading, .refreshing, .failed, .failedStale: return false
        }
    }

    /// One tab per agent of the roster. An agent with no harness to read is listed, dimmed, with its reason.
    var tabs: [AgentsTab] {
        AgentMenu.listings(.harnessSettings, in: roster, built: { AgentHarness(rawValue: $0.rawValue) != nil })
            .map { AgentsTab(listing: $0, harness: AgentHarness(rawValue: $0.id.rawValue)) }
    }

    /// "<name>: <reason>" for each tab that cannot be used, for the foot of the home list.
    var unavailableNotes: [String] {
        tabs.compactMap { item in item.listing.unavailable.map { "\(item.title): \($0)" } }
    }

    var readingText: String { "Reading \(tab == .claude ? "Claude Code's" : "Codex's") settings…" }

    /// The Folder row's value.
    var folderValue: String {
        folder.map { AgentRows.cut(shortPath($0), limit: Self.folderLimit) } ?? AgentRows.defaultsName
    }

    /// `~` for the home folder, so a path reads as the owner writes it.
    func shortPath(_ path: String) -> String {
        guard homeDirectory.count > 1 else { return path }
        if path == homeDirectory { return "~" }
        return path.hasPrefix(homeDirectory + "/") ? "~" + path.dropFirst(homeDirectory.count) : path
    }

    /// Distinct folders of live sessions, newest first, at most eight.
    var folderChoices: [String] {
        var seen = Set<String>()
        let distinct = liveFolders().filter { !$0.isEmpty && seen.insert($0).inserted }
        return Array(distinct.prefix(Self.maxFolders))
    }

    /// "Your defaults" first, then a row per folder. The chosen folder keeps its row after its session ends.
    var folderRows: [AgentFolderRow] {
        var paths = folderChoices
        if let folder, !paths.contains(folder) { paths.insert(folder, at: 0) }
        return [AgentFolderRow(path: nil, title: AgentRows.defaultsName, selected: folder == nil)]
            + paths.map {
                AgentFolderRow(path: $0, title: AgentRows.cut(shortPath($0), limit: Self.folderLimit),
                               selected: $0 == folder)
            }
    }

    func choicePage(_ id: HarnessRowID) -> AgentChoicePage? {
        snapshot.flatMap { AgentRows.choicePage(id, tab, in: $0, catalog: catalog) }
    }

    func title(for route: AgentsRoute) -> String {
        let page = "Agent settings"
        return switch route {
        case .home: page
        case .folder: "Folder"
        case .topic(let topic): topic.title
        case .list(let id): detail(id)?.headerTitle ?? page
        }
    }

    /// The last write's result as `route` draws it. Any page but the written setting's own names the setting,
    /// and the agent too when the shown tab is the other one's.
    func writeResult(on route: AgentsRoute) -> AgentsResultStatus? {
        guard let status = writeStatus, let written else { return writeStatus }
        if written.harness == tab, route == .list(HarnessRowID(written.id, written.instance)) { return status }
        var name = AgentRows.cut(catalog(written.id).map { AgentRows.rowLabel($0, written.instance) } ?? written.id)
        if written.harness != tab { name = "\(AgentRows.agentName(written.harness)) · \(name)" }
        return AgentsResultStatus(text: "\(name): \(status.text)", dot: status.dot)
    }

    // MARK: Home, topics and details

    /// The folder on the page as the builders draw it; nil is "Your defaults".
    private var shownFolder: String? { folder == nil ? nil : folderValue }

    private var reviewReadIsStale: Bool {
        store.isSnapshotStale(tab, cwd: folder)
    }

    var home: AgentHomePage? {
        snapshot.map { AgentTopics.home(tab, $0, folder: shownFolder, stale: reviewReadIsStale) }
    }

    var searchResults: [AgentSearchGroup] {
        guard filter.isActive, let snapshot else { return [] }
        return AgentTopics.search(filter, in: snapshot, stale: reviewReadIsStale)
    }

    func searchNote(isEmpty: Bool) -> String? {
        guard let snapshot else { return nil }
        // A failed refresh already shows its status and retry above the results.
        if case .failedStale = pageState { return nil }
        if let issue = AgentTopics.searchReadNote(snapshot, stale: reviewReadIsStale) { return issue }
        guard isEmpty else { return nil }
        return filter.terms.isEmpty ? "No configured settings" : "No matching settings"
    }

    func setSearchQuery(_ text: String) {
        guard filter.query != text else { return }
        restart.cancel()
        filter.query = text
    }

    func topicPage(_ topic: AgentsTopic) -> AgentTopicPage? {
        snapshot.map {
            AgentTopics.page(topic, harness: tab, snapshot: $0, folder: shownFolder, writable: canWrite,
                             saving: saving?.row, stale: reviewReadIsStale)
        }
    }

    /// The page of one setting, which the `list` route shows.
    func detail(_ id: HarnessRowID) -> AgentDetailPage? {
        snapshot.flatMap {
            AgentTopics.detail(id, harness: tab, snapshot: $0, folder: shownFolder, writable: canWrite,
                               saving: saving?.row, stale: reviewReadIsStale, catalog: catalog)
        }
    }

    func isExpanded(_ topic: AgentsTopic) -> Bool { expanded.contains(topic) }

    /// The setting rows the topic page draws now: the folded ones only while they are shown.
    private func drawnRows(_ topic: AgentsTopic) -> [AgentTopicRow] {
        guard let page = topicPage(topic) else { return [] }
        return page.rows + (isExpanded(topic) ? page.folded : [])
    }

    /// The first row the open disclosure shows; nil while it is closed.
    func firstRevealed(_ topic: AgentsTopic) -> AgentsAction? {
        isExpanded(topic) ? topicPage(topic)?.folded.first?.keyAction : nil
    }

    /// The row that opened `route`, as the page Back returns to draws it now; nil when it draws none.
    func opener(of route: AgentsRoute) -> AgentsAction? {
        switch route {
        case .home: nil
        case .folder: .openFolder
        case .topic(let topic): .openTopic(topic)
        case .list(let id):
            if filter.isActive {
                searchResults.lazy.flatMap(\.rows).first { $0.detail == id }?.keyAction
            } else {
                AgentTopics.topic(of: id).flatMap { drawnRows($0).first { $0.detail == id }?.keyAction }
            }
        }
    }

    /// The switch of a setting's own page, while it is a target.
    private func detailSwitch(_ id: HarnessRowID) -> AgentsAction? {
        guard case .toggle(let row)? = detail(id)?.body, row.action == .toggle(id) else { return nil }
        return row.action
    }

    /// Whether a choice page's choices are targets: not while a write runs, a read failed or a
    /// managed layer pins the row.
    func choicesAreTargets(_ page: AgentChoicePage) -> Bool { canWrite && !page.locked }

    // MARK: Root row

    /// The root row's value, empty until a snapshot says something to warn about. It reads only
    /// "Your defaults" snapshots: a folder's project files do not speak for the row.
    var rootValue: String {
        AgentRows.rootValue(claude: store.last[.claude].flatMap(AgentRows.rootWarning),
                            codex: store.last[.codex].flatMap(AgentRows.rootWarning))
    }

    /// The root row shows an amber dot before `rootValue`.
    var rootWarns: Bool { !rootValue.isEmpty }

    // MARK: Reveal

    private var userFile: HarnessFile? { snapshot?.files.first { $0.layer == .user } }

    /// The "Show settings.json in Finder" row: there is a user file to show.
    var revealTitle: String? {
        userFile?.state == "ok" ? "Show \(AgentRows.userFileName(tab)) in Finder" : nil
    }

    /// The user file named in the snapshot, only when its path is absolute, ends in `settings.json`
    /// or `config.toml`, and exists. Nothing is opened or run here.
    func revealTarget(_ harness: AgentHarness) -> URL? {
        guard harness == tab, let file = userFile, file.state == "ok" else { return nil }
        let url = URL(fileURLWithPath: file.path)
        guard file.path.hasPrefix("/"), ["settings.json", "config.toml"].contains(url.lastPathComponent),
              fileExists(file.path) else { return nil }
        return url
    }

    // MARK: Restart

    /// The sessions of the shown agent that still run on the old settings, or have a restart in view.
    /// Read from the store on every call: a busy session turns restartable when it goes idle.
    var restartLines: [AgentsRestartLine] { restart.rows(for: tab).map(restartLine) }

    /// Whether the shown agent lists this session.
    private func shows(_ id: String) -> Bool { restart.rows(for: tab).contains { $0.id == id } }

    /// Under the list: which settings the sessions predate, and what Restart does.
    func restartFooter(for lines: [AgentsRestartLine]) -> String {
        var labels: [String] = []
        for label in restart.rows(for: tab).flatMap(\.labels) where !labels.contains(label) { labels.append(label) }
        return AgentsRestartText.footer(labels: labels, sessions: lines.count)
    }

    /// The choice page's quiet line: how many open sessions may still use the old setting.
    var restartNotice: String? { restart.notice(for: tab).map(AgentsRestartText.notice) }

    private func restartLine(_ row: SessionRestartRow) -> AgentsRestartLine {
        let title = AgentRows.clean(row.title ?? AgentsRestartText.untitled)
        let folder = AgentRows.cut(shortPath(row.cwd), limit: AgentsRestartText.folderLimit)
        let place = "\(row.harnessLabel) · \(folder)"
        let titleEnding = row.titleSuffix.map { " · \($0)" } ?? ""
        let spokenPlace = "\(row.harnessLabel) session \(title)\(titleEnding)"
        func line(_ state: String, spoken: String, dot: AgentsDot? = nil, quiet: Bool = false,
                  buttons: [AgentsRestartButton] = [], question: AgentsRestartQuestion? = nil) -> AgentsRestartLine {
            AgentsRestartLine(id: row.id, title: title, titleIsShortened: row.projectedTitle?.isShortened == true,
                              titleSuffix: row.titleSuffix, place: place, state: state, dot: dot, quiet: quiet,
                              buttons: buttons, question: question, spoken: "\(spokenPlace), \(spoken)")
        }
        switch row.progress {
        case .confirming?:
            let ask = AgentsRestartQuestion(text: "Restart \"\(title)\(titleEnding)\"?", detail: AgentsRestartText.confirmDetail)
            return line("", spoken: "asking whether to restart it", question: ask)
        case .stopping?:
            return line("Stopping…", spoken: "stopping")
        case .resuming?:
            return line("Reopening in Terminal…", spoken: "reopening in Terminal")
        case .done?:
            let text = "Restarted. It is open in a new Terminal window."
            return line(text, spoken: "restarted, open in a new Terminal window", quiet: true)
        case .failed(.unverified)? where row.harness == .codex:
            return line(AgentsRestartText.codexUnproven, spoken: "not restarted, " + AgentsRestartText.codexUnproven,
                        dot: .amber, buttons: failureButtons(row, .unverified))
        case .failed(.didNotExit)? where !row.isOpen:
            return line(AgentsRestartText.stoppedLate, spoken: "stopped late, " + AgentsRestartText.stoppedLate,
                        dot: .amber, buttons: [
                            AgentsRestartButton(label: "Resume Again", action: .resumeAgain(row.id), hint: nil, primary: true),
                            AgentsRestartButton(label: "Dismiss", action: .dismissRestart(row.id), hint: nil, primary: false)])
        case .failed(let failure)?:
            let words = AgentsRestartText.failure(failure)
            return line(words.text, spoken: "failed, " + words.text, dot: words.dot,
                        buttons: failureButtons(row, failure))
        case nil:
            let state = AgentsRestartText.verdict(row.verdict, phase: row.phase)
            return line(state, spoken: row.verdict == .ready ? state.lowercased() : state,
                        buttons: idleButtons(row))
        }
    }

    private func restartButton(_ row: SessionRestartRow) -> AgentsRestartButton {
        let label = "Restart"
        if row.verdict == .ready {
            return AgentsRestartButton(label: label, action: .restart(row.id), hint: nil, primary: false)
        }
        return AgentsRestartButton(label: label, action: nil, hint: AgentsRestartText.busyHint, primary: false)
    }

    /// A session that has not been restarted: Restart when it is idle, the same button drawn dim when it
    /// is busy, and nothing when Bellhop cannot restart it.
    private func idleButtons(_ row: SessionRestartRow) -> [AgentsRestartButton] {
        if case .unavailable = row.verdict { return [] }
        return [restartButton(row)]
    }

    /// A failure can be tried again when the session is still there to be stopped, and dismissed when
    /// there is nothing to try. A failed resume has no session to stop: it resumes again or goes away.
    private func failureButtons(_ row: SessionRestartRow, _ failure: RestartFailure) -> [AgentsRestartButton] {
        let dismiss = AgentsRestartButton(label: "Dismiss", action: .dismissRestart(row.id), hint: nil, primary: false)
        switch failure {
        case .resume:
            return [AgentsRestartButton(label: "Resume Again", action: .resumeAgain(row.id), hint: nil, primary: true),
                    dismiss]
        case .didNotExit, .changed, .preflight:
            if case .unavailable = row.verdict { return [dismiss] }
            return [restartButton(row)]
        case .unverified where row.harness == .codex:
            // The proof can arrive (the session runs a turn and holds its rollout open), so Restart stays.
            if case .unavailable = row.verdict { return [dismiss] }
            return [restartButton(row)]
        case .unverified, .denied:
            return [dismiss]
        }
    }

    // MARK: Keys

    /// Every row of the page in order, on screen or not, for Down and Up. A topic lists its rows, the
    /// disclosure, the rows it shows, then on More settings its links and the reveal row.
    func keyRows(for route: AgentsRoute) -> [AgentsAction] {
        switch route {
        case .home:
            let settings = filter.isActive ? searchResults.flatMap { $0.rows.compactMap(\.keyAction) }
                : (home?.rows.map { .openTopic($0.topic) } ?? [])
            return [.focusSearch, .configuredOnly, .openFolder] + settings
        case .folder:
            return folderRows.map { .pickFolder($0.path) }
        case .topic(let topic):
            guard let page = topicPage(topic) else { return [] }
            var rows = page.rows.compactMap(\.keyAction)
            if !page.folded.isEmpty { rows.append(.fold(topic)) }
            if isExpanded(topic) { rows += page.folded.compactMap(\.keyAction) }
            rows += page.links.map { .openTopic($0.topic) }
            if topic == .more, revealTitle != nil { rows.append(.reveal(tab)) }
            return rows
        case .list(let id):
            guard let page = choicePage(id) else { return detailSwitch(id).map { [$0] } ?? [] }
            return choicesAreTargets(page) ? page.rows.compactMap(\.option).map { .pick($0) } : []
        }
    }

    /// What Right does on a highlighted row of `page`: what the row promises. A switch row of a topic
    /// opens its setting's page, so Right asks nothing.
    func rightAction(of action: AgentsAction, on page: AgentsRoute) -> AgentsAction? {
        if action.hasChevron { return action }
        switch (page, action) {
        case (.topic, .toggle(let id)): return .open(id)
        case (.topic, .fold(let topic)): return isExpanded(topic) ? nil : action
        default: return nil
        }
    }

    // MARK: Actions

    /// Does `action`. Returns the page to go to when it opens one; nil otherwise.
    @discardableResult
    func perform(_ action: AgentsAction) -> AgentsRoute? {
        switch action {
        case .focusSearch:
            return nil
        case .clearSearch:
            setSearchQuery("")
            return nil
        case .configuredOnly:
            restart.cancel()
            filter.configuredOnly.toggle()
            return nil
        case .confirm:
            confirmQuestion()
            return nil
        case .cancel:
            question = nil
            return nil
        case .pick(let index):
            ask(optionAt: index)
            return nil
        case .toggle(let id):
            restart.cancel()
            askToggle(id)
            return nil
        case .restart(let id):
            // The write's result stays: it says which setting the list is about.
            guard shows(id) else { return nil }
            question = nil
            restart.restart(id)
            return nil
        case .confirmRestart:
            guard restart.confirmingID.map(shows) == true else { return nil }
            restart.confirm()
            return nil
        case .cancelRestart:
            restart.cancel()
            return nil
        case .resumeAgain(let id):
            guard shows(id) else { return nil }
            restart.resumeAgain(id)
            return nil
        case .dismissRestart(let id):
            guard shows(id) else { return nil }
            restart.dismiss(id)
            return nil
        case .tab(let harness) where harness == tab:
            return nil
        default:
            break
        }
        // Every other step closes the question and clears the last result. A running write finishes, and
        // so does a restart: only its open question closes, and its outcome is still there on return.
        question = nil
        writeStatus = nil
        restart.cancel()
        switch action {
        case .tab(let harness):
            tab = harness
            expanded = []
            refreshPage()
            return nil
        case .openFolder:
            return .folder
        case .pickFolder(let path):
            guard path == nil || path == folder || folderChoices.contains(path ?? "") else { return nil }
            folder = path
            expanded = []
            refreshPage()
            return .home
        case .open(let id):
            guard detail(id) != nil else { return nil }
            openChoice = choicePage(id) == nil ? nil : id
            return .list(id)
        case .openTopic(let topic):
            return .topic(topic)
        case .fold(let topic):
            expanded.formSymmetricDifference([topic])
            return nil
        case .retry:
            refreshPage()
            return nil
        case .reveal(let harness):
            if let url = revealTarget(harness) { revealFile(url) }
            return nil
        case .confirm, .cancel, .pick, .toggle,
             .restart, .confirmRestart, .cancelRestart, .resumeAgain, .dismissRestart,
             .focusSearch, .clearSearch, .configuredOnly:
            return nil
        }
    }

    /// Back goes to the page that opened this one; nil from `home` leaves for the settings root. It
    /// closes the question and clears the result, and a write or a restart that is running still finishes.
    func back(from route: AgentsRoute) -> AgentsRoute? {
        question = nil
        writeStatus = nil
        restart.cancel()
        switch route {
        case .home:
            filter = AgentSettingsFilter()
            return nil
        case .folder:
            return .home
        case .topic(let topic):
            expanded.remove(topic)
            return topic.parent.map(AgentsRoute.topic) ?? .home
        case .list(let id):
            openChoice = nil
            if filter.isActive { return .home }
            return AgentTopics.topic(of: id).map(AgentsRoute.topic) ?? .home
        }
    }

    // MARK: Changes

    /// Whether `action` is valid on `page`: the one place that says which actions each Agents page draws a
    /// target for. A choice's actions belong to the choice page that is open, and a switch's question to
    /// the page that draws its row.
    func accepts(_ action: AgentsAction, on page: AgentsRoute) -> Bool {
        switch page {
        case .home:
            switch action {
            case .tab, .openFolder, .retry,
                 .focusSearch, .configuredOnly: true
            case .clearSearch: !filter.query.isEmpty
            case .restart, .confirmRestart, .cancelRestart, .resumeAgain, .dismissRestart: true
            case .openTopic(let topic): !filter.isActive && AgentsTopic.homeList.contains(topic)
            case .open(let id): searchResults.contains { $0.rows.contains { $0.detail == id } }
            default: false
            }
        case .folder:
            if case .pickFolder = action { true } else { false }
        case .topic(let topic):
            switch action {
            case .open(let id): drawnRows(topic).contains { $0.detail == id }
            case .toggle(let id): drawnRows(topic).contains { $0.row.action == .toggle(id) }
            case .fold(let folded): folded == topic && topicPage(topic)?.folded.isEmpty == false
            case .confirm, .cancel: asksSwitch(in: drawnRows(topic).map(\.id))
            case .openTopic(let child): child.parent == topic
            case .reveal: topic == .more
            case .retry: true
            default: false
            }
        case .list(let id):
            switch action {
            case .pick: id == openChoice
            case .confirm, .cancel: id == openChoice || asksSwitch(in: [id])
            case .toggle(let asked): asked == id && detailSwitch(id) != nil
            case .retry: true
            default: false
            }
        }
    }

    /// Whether the open question is a switch's, under one of these rows.
    private func asksSwitch(in rows: [HarnessRowID]) -> Bool {
        question.map { $0.option == nil && rows.contains($0.row) } ?? false
    }

    /// A choice was picked: when it is not what the user's file holds, the question opens under it. A
    /// pick on the current value, on one already asked, or on a page that cannot write does nothing.
    private func ask(optionAt index: Int) {
        guard canWrite, let id = openChoice, let snapshot, let page = choicePage(id), !page.locked,
              let setting = catalog(id.setting) else { return }
        let options = HarnessCatalog.options(for: setting, instance: id.instance, in: snapshot)
        guard options.indices.contains(index), let row = page.rows.first(where: { $0.option == index }),
              !row.ticked else { return }
        if question?.row == id, question?.option == index { return }
        let option = options[index]
        let current = AgentRows.lookup(id.setting, id.instance, in: snapshot)?.layers
            .first { $0.layer == .user }?.value
        let agent = AgentRows.agentName(tab)
        let note = AgentRows.looseningNote(setting, from: current, to: option.value, agent: agent)
            ?? AgentRows.consequence(setting, to: option.value, current: current)
        question = AgentsQuestion(
            row: id, option: index,
            text: "Set \(page.title) to \(AgentRows.cut(row.name)) for \(agent)?",
            detail: ([note, AgentRows.appliesText(setting.applies, harness: setting.harness)]
                .compactMap { $0 }).joined(separator: " "),
            confirm: "Set",
            request: HarnessWriteRequest(harness: tab, id: setting.id, instance: id.instance,
                                         op: option.value == nil ? "unset" : "set", value: option.value,
                                         version: snapshot.version, cwd: folder),
            pointerOnly: HarnessCatalog.loosens(setting, from: current, to: option.value))
    }

    /// A switch was clicked: the question opens under its row, and the switch stays where it is until the
    /// write succeeds. A second click on the switch that is asking closes the question.
    private func askToggle(_ id: HarnessRowID) {
        guard canWrite, let snapshot, let setting = catalog(id.setting), setting.harness == tab,
              setting.kind == .toggle, case .onOff(let onSide, let offSide)? = setting.write?.options,
              (id.instance != nil) == setting.path.contains(.each) else { return }
        if question?.row == id {
            question = nil
            return
        }
        let reading = AgentRows.lookup(id.setting, id.instance, in: snapshot)
        // A member row is for a member the user's own file holds: the write never creates one, and a
        // member that only a project file has would be refused.
        if id.instance != nil, reading?.inUserFile != true { return }
        let current = AgentRows.userValue(reading)
        guard reading?.locked != true, AgentRows.offKey(reading) == nil,
              !AgentRows.fallsBackToOldKey(reading, in: snapshot),
              let isOn = AgentRows.switchState(setting, current) else { return }
        let turnOn = !isOn
        let operation: (op: String, value: HarnessValue?)
        switch turnOn ? onSide : offSide {
        case .write(let value): operation = ("set", value)
        case .remove: operation = ("unset", nil)
        case .notOffered: return
        }
        let agent = AgentRows.agentName(tab)
        let label = AgentRows.rowLabel(setting, id.instance)
        let note = AgentRows.otherTextNote(id.setting, turnOn: turnOn, in: snapshot)
            ?? AgentRows.consequence(setting, to: operation.value, switchOn: turnOn, current: current)
        question = AgentsQuestion(
            row: id, option: nil,
            text: "Turn \(turnOn ? "on" : "off") \(label) for \(agent)?",
            detail: ([note, AgentRows.appliesText(setting.applies, harness: setting.harness)]
                .compactMap { $0 }).joined(separator: " "),
            confirm: turnOn ? "Turn On" : "Turn Off",
            request: HarnessWriteRequest(harness: tab, id: setting.id, instance: id.instance, op: operation.op,
                                         value: operation.value, version: snapshot.version, cwd: folder),
            pointerOnly: HarnessCatalog.loosens(setting, from: current, to: operation.value))
    }

    private func confirmQuestion() {
        guard let asked = question, canWrite else { return }
        question = nil
        writeStatus = nil
        saving = AgentsSaving(row: asked.row, option: asked.option)
        store.write(asked.request) { [weak self] result in self?.finish(asked.request, result) }
    }

    /// The page reads again after every result: it never edits its own snapshot.
    private func finish(_ request: HarnessWriteRequest, _ result: HarnessWriteResult) {
        saving = nil
        restart.didWrite(request, result)
        written = request
        writeStatus = AgentRows.resultStatus(
            result, request: request, snapshot: store.snapshot(request.harness, cwd: request.cwd),
            folder: request.cwd.map { AgentRows.cut(shortPath($0), limit: Self.folderLimit) })
        refreshPage()
        if request.harness != tab { store.refresh(request.harness, cwd: request.cwd, force: true, models: true) }
    }

    // MARK: Keys and the question

    /// What Return, Space and a click's key twin do on a highlighted row: confirm the question that row
    /// asks, unless the change loosens what the agent asks (then only a click on the button writes it),
    /// else the row's own action.
    func keyActivation(of action: AgentsAction) -> AgentsAction {
        switch action {
        case .restart, .confirmRestart, .cancelRestart, .resumeAgain, .dismissRestart:
            // Stopping a process is a click's or an accessibility press's alone: a key is the shown tab
            // again, a step that changes nothing.
            return .tab(tab)
        default:
            break
        }
        guard let question else { return action }
        if question.pointerOnly {
            // A key does nothing on a loosening question. The row's own action would close a switch's
            // question (and a second key reopen it), so a key on the asking switch is the shown tab again,
            // a step that changes nothing.
            if case .toggle(let id) = action, question.option == nil, question.row == id { return .tab(tab) }
            return action
        }
        switch action {
        case .pick(let index) where question.option == index && question.row == openChoice: return .confirm
        case .toggle(let id) where question.option == nil && question.row == id: return .confirm
        default: return action
        }
    }

    /// The keyboard highlight moved to `action`: a question under another row closes.
    func highlightMoved(to action: AgentsAction) {
        restart.cancel()
        guard let question else { return }
        let asked = question.option.map(AgentsAction.pick) ?? .toggle(question.row)
        if action != asked { self.question = nil }
    }

    /// Esc and Left close an open question before they go back. True when one was closed.
    func closeQuestion() -> Bool {
        let restarting = restart.confirmingID != nil
        guard question != nil || restarting else { return false }
        question = nil
        restart.cancel()
        return true
    }
}

// MARK: - Demo states

/// One case per Agents page snapshot. The raw value is the file name after `settings-`.
enum AgentsDemoState: String, CaseIterable {
    case rootWarning = "root-agents-warning"
    case claude = "agents-claude", codex = "agents-codex", project = "agents-project"
    case managed = "agents-managed", noPrompt = "agents-noprompt", long = "agents-long"
    /// Codex's permissions with a long permission profile name, which the `long` home does not show.
    case longProfile = "agents-long-profile"
    case claudeReview = "agents-claude-review"
    case loading = "agents-loading", failed = "agents-failed", failedStale = "agents-failed-stale"
    case invalid = "agents-invalid", noCodex = "agents-no-codex"
    case folder = "agents-folder", list = "agents-list"
    case search = "agents-search", searchEmpty = "agents-search-empty", configured = "agents-configured"
    case rules = "agents-rules", rulesEnd = "agents-rules-end", rulesCounts = "agents-rules-counts"
    // Topic pages: folded, open, the widest header title, More, and rows kept after a failed read.
    case topic = "agents-topic", topicOpen = "agents-topic-open", topicContext = "agents-topic-context"
    case more = "agents-more", topicFailedStale = "agents-topic-failed-stale"
    // One setting's page: read-only, unset, a switch, a choice with its timing, and a long name.
    case detailInfo = "agents-detail-info", detailUnset = "agents-detail-unset"
    case detailToggle = "agents-detail-toggle", detailMode = "agents-detail-mode", detailLong = "agents-detail-long"
    // Choice pages, the question a change asks, and what a write said.
    case choice = "agents-choice", choiceConfirm = "agents-choice-confirm", choiceSaving = "agents-choice-saving"
    case choiceSaved = "agents-choice-saved", choiceOverridden = "agents-choice-overridden"
    case choiceConflict = "agents-choice-conflict", choiceRefused = "agents-choice-refused"
    case choiceReadonly = "agents-choice-readonly", choiceModels = "agents-choice-models"
    case choiceCompact = "agents-choice-compact", choiceUnknownModel = "agents-choice-unknown-model"
    case toggleConfirm = "agents-toggle-confirm"
    /// A question only a click can confirm: Web search to Live.
    case choiceLoosen = "agents-choice-loosen"
    // The restart list after a write, in each state, and the choice page that points to it.
    case restart = "agents-restart", restartCodex = "agents-restart-codex"
    case restartConfirm = "agents-restart-confirm", restartStopping = "agents-restart-stopping"
    case restartDone = "agents-restart-done", restartFailedStop = "agents-restart-failed-stop"
    case restartFailedResume = "agents-restart-failed-resume", restartLong = "agents-restart-long"
    case choiceSavedStale = "agents-choice-saved-stale"

    var fileName: String { "settings-\(rawValue)" }

    /// The Agents page the shot shows; nil for the root's shot.
    var route: AgentsRoute? {
        switch self {
        case .rootWarning: nil
        case .folder: .folder
        case .list: .list(HarnessRowID("claude.plugins"))
        case .rules, .rulesEnd, .rulesCounts: .list(AgentTopics.rulesRow)
        case .choice, .choiceConfirm, .choiceSaving, .choiceSaved, .choiceOverridden, .choiceConflict,
             .choiceSavedStale:
            .list(HarnessRowID("claude.model"))
        case .choiceRefused, .choiceModels: .list(HarnessRowID("codex.model"))
        case .choiceReadonly, .choiceLoosen: .list(HarnessRowID("codex.web"))
        case .choiceCompact: .list(HarnessRowID("codex.compactAt"))
        case .choiceUnknownModel: .list(HarnessRowID("codex.effort"))
        case .topic, .topicOpen: .topic(.model)
        case .topicContext: .topic(.context)
        case .more: .topic(.more)
        case .managed, .toggleConfirm, .topicFailedStale: .topic(.tools)
        case .longProfile, .claudeReview: .topic(.permissions)
        case .detailInfo: .list(HarnessRowID("codex.sandbox"))
        case .detailUnset: .list(HarnessRowID("claude.sandbox"))
        case .detailToggle: .list(HarnessRowID("claude.fast"))
        case .detailMode: .list(HarnessRowID("claude.mode"))
        case .detailLong: .list(HarnessRowID("claude.blockWrites"))
        default: .home
        }
    }

    /// The list is scrolled to its end.
    var scrollsToEnd: Bool {
        switch self {
        // The restart list closes the home page, past the fold.
        case .choiceModels, .rulesEnd, .restart, .restartCodex, .restartConfirm, .restartStopping, .restartDone,
             .restartFailedStop, .restartFailedResume, .restartLong: true
        default: false
        }
    }

    /// The restart list's demo sessions this shot shows, nil for a shot with none.
    var restartDemo: SessionRestartModel.Demo? {
        switch self {
        case .restart, .choiceSavedStale: .overview
        case .restartCodex: .codex
        case .restartConfirm: .confirming
        case .restartStopping: .stopping
        case .restartDone: .done
        case .restartFailedStop: .failedStop
        case .restartFailedResume: .failedResume
        case .restartLong: .long
        default: nil
        }
    }
}

extension AgentsSettingsModel {
    /// Fixed data: nothing is read from this Mac and no process starts.
    static func demo(_ state: AgentsDemoState) -> AgentsSettingsModel {
        let claude = AgentsDemoData.claude(), codex = AgentsDemoData.codex()
        var loads: [AgentHarness: HarnessSettingsStore.Load] = [.claude: .loaded(claude), .codex: .loaded(codex)]
        var kept: [AgentHarness: HarnessSnapshot] = [:]
        var tab = AgentHarness.codex
        var folder: String?
        switch state {
        case .rootWarning:
            loads[.codex] = .loaded(AgentsDemoData.codex(approval: "never"))
            tab = .claude
        case .claude, .list, .topic, .topicOpen, .topicContext, .more, .detailUnset, .detailToggle: tab = .claude
        case .search, .searchEmpty, .configured: tab = .claude
        case .rules, .rulesEnd, .rulesCounts:
            loads[.claude] = .loaded(AgentsDemoData.rulesSnapshot(countOnly: state == .rulesCounts))
            tab = .claude
        case .claudeReview:
            var snapshot = AgentsDemoData.claude(mode: "auto")
            snapshot.readings.append(AgentsDemoData.reading("claude.autoModeOff", .string("disable")))
            loads[.claude] = .loaded(snapshot)
            tab = .claude
        case .detailMode:
            loads[.claude] = .loaded(AgentsDemoData.claude(mode: "default"))
            tab = .claude
        case .detailLong:
            var blocked = claude
            blocked.readings.append(AgentsDemoData.reading("claude.blockWrites", .bool(true)))
            loads[.claude] = .loaded(blocked)
            tab = .claude
        case .detailInfo: loads[.codex] = .loaded(AgentsDemoData.codex(sandbox: "danger-full-access"))
        case .topicFailedStale:
            loads[.codex] = .failed(.noAnswer)
            kept[.codex] = AgentsDemoData.codexMCP()
        case .codex: break
        case .project:
            loads[.codex] = .loaded(AgentsDemoData.codexProject())
            folder = AgentsDemoData.folders[1]
        case .managed: loads[.codex] = .loaded(AgentsDemoData.codex(webManaged: true))
        case .noPrompt: loads[.codex] = .loaded(AgentsDemoData.codex(approval: "never", sandbox: "danger-full-access"))
        case .long:
            loads[.codex] = .loaded(AgentsDemoData.codexLong())
            folder = AgentsDemoData.folders[0]
        case .longProfile:
            var snapshot = AgentsDemoData.codexLong()
            if let index = snapshot.readings.firstIndex(where: { $0.id == "codex.reviewer" }) {
                snapshot.readings[index] = AgentsDemoData.reading(
                    "codex.reviewer", .string("auto_review"), origin: .managed, locked: true)
            }
            loads[.codex] = .loaded(snapshot)
            folder = AgentsDemoData.folders[0]
        case .loading: loads[.codex] = .loading
        case .failed: loads[.codex] = .failed(.noAnswer)
        case .failedStale:
            loads[.codex] = .failed(.noAnswer)
            kept[.codex] = codex
        case .invalid:
            loads[.claude] = .failed(.unparsable)
            tab = .claude
        case .noCodex: loads[.codex] = .failed(.noProgram)
        case .choice, .choiceConfirm, .choiceSaving, .choiceConflict: tab = .claude
        case .choiceSaved, .choiceSavedStale:
            loads[.claude] = .loaded(AgentsDemoData.claude(model: "opus"))
            tab = .claude
        case .restart, .restartConfirm, .restartStopping, .restartDone, .restartFailedStop, .restartFailedResume,
             .restartLong:
            loads[.claude] = .loaded(AgentsDemoData.claude(model: "opus"))
            tab = .claude
        case .restartCodex:
            loads[.codex] = .loaded(AgentsDemoData.codex(model: "gpt-6.2-astra"))
        case .choiceOverridden:
            loads[.claude] = .loaded(AgentsDemoData.claudeProject())
            folder = AgentsDemoData.folders[1]
            tab = .claude
        case .choiceRefused, .choiceLoosen: break
        case .choiceReadonly: loads[.codex] = .loaded(AgentsDemoData.codex(webManaged: true))
        case .choiceModels: loads[.codex] = .loaded(AgentsDemoData.codexManyModels())
        case .choiceCompact: loads[.codex] = .loaded(AgentsDemoData.codex(compactAt: 350_000))
        case .choiceUnknownModel: loads[.codex] = .loaded(AgentsDemoData.codex(model: "gpt-6.2-unlisted"))
        case .toggleConfirm: loads[.codex] = .loaded(AgentsDemoData.codexMCP())
        case .folder:
            folder = AgentsDemoData.folders[1]
            tab = .claude
            var inFolder = claude
            inFolder.cwd = folder
            loads[.claude] = .loaded(inFolder)
        }
        // `.loading` and `.failed` hold nothing cached: only a loaded harness, or `kept`, has a last snapshot.
        let store = HarnessSettingsStore(demo: loads, kept: kept)
        let model = AgentsSettingsModel(store: store, folders: { AgentsDemoData.folders },
                                        home: AgentsDemoData.home,
                                        restart: state.restartDemo.map(SessionRestartModel.demo) ?? SessionRestartModel())
        model.tab = tab
        model.folder = folder
        model.applyDemoWrite(state)
        return model
    }

    /// The question or the result a shot shows, made by the same paths a click takes. A write is never
    /// sent: a demo store has no runner.
    private func applyDemoWrite(_ state: AgentsDemoState) {
        func pick(_ id: HarnessRowID, _ value: HarnessValue?) -> Int? {
            guard let snapshot, let setting = HarnessCatalog.setting(id.setting) else { return nil }
            return HarnessCatalog.options(for: setting, instance: id.instance, in: snapshot)
                .firstIndex { $0.value == value }
        }
        func result(_ result: HarnessWriteResult, _ id: String, value: HarnessValue?) -> AgentsResultStatus {
            let request = HarnessWriteRequest(harness: tab, id: id, op: "set", value: value, version: "sha256:demo",
                                              cwd: folder)
            written = request
            return AgentRows.resultStatus(result, request: request, snapshot: snapshot,
                                          folder: folder.map { AgentRows.cut(shortPath($0), limit: Self.folderLimit) })
        }
        switch state {
        case .toggleConfirm: perform(.toggle(HarnessRowID("codex.mcp", "linear")))
        case .topicOpen: perform(.fold(.model))
        case .search: setSearchQuery("effort")
        case .searchEmpty: setSearchQuery("weather")
        case .configured: perform(.configuredOnly)
        default: break
        }
        guard case .list(let id)? = state.route else { return }
        perform(.open(id))
        let opus = HarnessValue.string("opus")
        switch state {
        case .choiceConfirm:
            perform(.pick(pick(id, opus) ?? 0))
        case .choiceLoosen:
            perform(.pick(pick(id, .string("live")) ?? 0))
        case .choiceSaving:
            saving = AgentsSaving(row: id, option: pick(id, opus))
        case .choiceSaved, .choiceSavedStale:
            writeStatus = result(HarnessWriteResult(status: "ok", version: "sha256:next"), "claude.model", value: opus)
        case .choiceOverridden:
            writeStatus = result(HarnessWriteResult(status: "overridden", overriddenBy: .project,
                                                    effective: .string("sonnet")), "claude.model", value: opus)
        case .choiceConflict:
            writeStatus = result(HarnessWriteResult(status: "conflict"), "claude.model", value: opus)
        case .choiceRefused:
            // One of the fixed phrases `bellhop-hook` sends for a value Codex refused; it never relays Codex's text.
            writeStatus = result(HarnessWriteResult(status: "invalid", message: HarnessContract.codexValueRefused),
                                 "codex.model", value: .string("gpt-6.2-astra"))
        case .choiceReadonly:
            writeStatus = result(HarnessWriteResult(status: "readonly"), "codex.web", value: .string("live"))
        default:
            break
        }
    }
}

/// The fixtures behind the demo states: model names already used in the repository's tests, a home
/// of `/Users/you`, no vendor logo.
private enum AgentsDemoData {
    static let home = "/Users/you"
    static let folders = [
        "/Users/you/Projects/client-portal-redesign/packages/web-app",
        "/Users/you/work/site",
        "/Users/you/notes",
    ]
    static let longModel = "acme.codex-experimental-reasoning-model-2026-12-08-preview-1"
    static let longProfile = "team-sandbox-with-network-access-and-readonly-credentials"

    static func reading(_ id: String, _ value: HarnessValue, instance: String? = nil, origin: HarnessLayer = .user,
                        layers: [HarnessLayerValue]? = nil, locked: Bool = false) -> HarnessReading {
        HarnessReading(id: id, instance: instance, value: value, origin: origin,
                       layers: layers ?? [HarnessLayerValue(layer: origin, value: value)], locked: locked,
                       inUserFile: instance == nil ? nil : true)
    }

    static func rules(_ count: Int, _ tool: String) -> HarnessValue {
        .list((1...count).map { "\(tool)(command-\($0) *)" })
    }

    static func rulesSnapshot(countOnly: Bool) -> HarnessSnapshot {
        var snapshot = claude()
        let rules: [(AgentRuleAction, HarnessValue)] = countOnly
            ? [(.allow, .count(45)), (.ask, .count(17)), (.deny, .count(108))]
            : [
                (.allow, .list((1...21).map { "Bash(demo-command-\($0) *)" }
                               + (1...24).map { "Read(/demo/reference/folder-\($0)/**)" })),
                (.ask, .list((1...17).map { "Edit(/demo/drafts/file-\($0).md)" })),
                (.deny, .list((1...107).map { "Read(/demo/archive/folder-\($0)/**)" }
                              + ["Read(/demo/archive/quarterly-reports/2026/december/working-drafts/revisions/archived/appendices/**)"])),
            ]
        snapshot.readings.removeAll { reading in rules.contains { $0.0.setting == reading.id } }
        snapshot.readings += rules.map { reading($0.0.setting, $0.1) }
        return snapshot
    }

    static func members(_ id: String, _ states: [(String, Bool)]) -> HarnessReading {
        reading(id, .list(states.map { ($0.1 ? "on:" : "off:") + $0.0 }))
    }

    static func claude(model: String = "fable", mode: String = "acceptEdits") -> HarnessSnapshot {
        let plugins: [(String, Bool)] = [
            ("commit-commands", true), ("code-review", true), ("frontend-design", false), ("pr-review-toolkit", true),
            ("security-guidance", true), ("feature-dev", false), ("hookify", true), ("explanatory-output-style", false),
            ("learning-output-style", false), ("plugin-dev", true), ("agent-sdk-dev", false),
        ]
        return HarnessSnapshot(
            harness: .claude, version: "sha256:demo",
            files: [HarnessFile(layer: .user, path: "\(home)/.claude/settings.json", state: "ok")],
            readings: [
                reading("claude.model", .string(model)),
                reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
                reading("claude.effort", .string("xhigh"), instance: "claude-opus-5-5"),
                reading("claude.mode", .string(mode)),
                reading("claude.allow", rules(45, "Bash")),
                reading("claude.ask", rules(17, "Edit")),
                reading("claude.deny", rules(108, "Read")),
                reading("claude.extraFolders", .list(["\(home)/notes", "\(home)/Projects/shared"])),
                members("claude.plugins", plugins),
                reading("claude.hooks", .count(3)),
                reading("claude.commitTrailer", .bool(true)),
                reading("claude.retention", .int(30)),
            ],
            blind: ["managed", "shellEnvironment", "settingsFlag"])
    }

    /// A project file whose model wins over the user's own.
    static func claudeProject() -> HarnessSnapshot {
        var snapshot = claude(model: "opus")
        snapshot.cwd = folders[1]
        snapshot.files.insert(HarnessFile(layer: .project, path: "\(folders[1])/.claude/settings.json", state: "ok"),
                              at: 0)
        snapshot.readings[0] = reading(
            "claude.model", .string("sonnet"), origin: .project,
            layers: [HarnessLayerValue(layer: .project, value: .string("sonnet")),
                     HarnessLayerValue(layer: .user, value: .string("opus"))])
        return snapshot
    }

    static func codex(approval: String = "on-request", sandbox: String = "workspace-write",
                      webManaged: Bool = false, model: String = "gpt-6.2-sol",
                      compactAt: Int = 200_000) -> HarnessSnapshot {
        var readings = [
            reading("codex.model", .string(model)),
            reading("codex.effort", .string("high")),
            reading("codex.compactAt", .int(compactAt)),
            reading("codex.approval", .string(approval)),
            reading("codex.sandbox", .string(sandbox)),
            reading("codex.reviewer", .string("user")),
            reading("codex.rules", .list(["default.rules", "git.rules"])),
        ]
        readings.append(webManaged
            ? reading("codex.web", .string("cached"), origin: .managed, locked: true)
            : reading("codex.web", .string("cached")))
        return HarnessSnapshot(
            harness: .codex, version: "sha256:demo",
            files: [HarnessFile(layer: .user, path: "\(home)/.codex/config.toml", state: "ok")],
            readings: readings, models: models(), blind: [])
    }

    static func codexProject() -> HarnessSnapshot {
        var snapshot = codex()
        snapshot.cwd = folders[1]
        snapshot.files.insert(HarnessFile(layer: .project, path: "\(folders[1])/.codex/config.toml", state: "ok"), at: 0)
        snapshot.readings[0] = reading(
            "codex.model", .string("gpt-6.2-sol"), origin: .project,
            layers: [HarnessLayerValue(layer: .project, value: .string("gpt-6.2-sol")),
                     HarnessLayerValue(layer: .user, value: .string("gpt-6.2-astra"))])
        return snapshot
    }

    static func codexLong() -> HarnessSnapshot {
        var snapshot = codex()
        snapshot.cwd = folders[0]
        snapshot.readings[0] = reading("codex.model", .string(longModel))
        snapshot.readings.append(reading("codex.profile", .string(longProfile)))
        return snapshot
    }

    /// An MCP server that is on, for the switch that asks before it turns it off.
    static func codexMCP() -> HarnessSnapshot {
        var snapshot = codex()
        snapshot.readings.append(reading("codex.mcp", .bool(true), instance: "linear"))
        return snapshot
    }

    /// Eighteen models with long names, so a choice page scrolls and its names are cut.
    static func codexManyModels() -> HarnessSnapshot {
        var snapshot = codex()
        let names = ["Sol", "Astra", "Nova", "Lumen", "Vega", "Orion"]
        snapshot.models = (1...18).map { number in
            let name = "GPT-6.\(number % 5 + 1)-\(names[number % names.count])"
                + (number % 3 == 0 ? "-Experimental-Reasoning-Preview-\(number)" : "")
            return HarnessModel(id: "gpt-6-\(number)", name: name, efforts: ["low", "medium", "high"],
                                defaultEffort: "medium", isDefault: number == 1)
        }
        snapshot.readings[0] = reading("codex.model", .string("gpt-6-4"))
        return snapshot
    }

    static func models() -> [HarnessModel] {
        [HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "high"],
                      defaultEffort: "medium", tiers: [HarnessOptionName(id: "fast", name: "Fast")], isDefault: true),
         HarnessModel(id: "gpt-6.2-astra", name: "GPT-6.2-Astra", efforts: ["low", "medium", "high"],
                      defaultEffort: "medium")]
    }
}

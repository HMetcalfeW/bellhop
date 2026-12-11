import BellhopSupport
import Foundation
import Observation

// The Agents settings page's model: routes, actions, the tab and folder, key rows, the text of every
// row, and the demo states the snapshots draw. No view lives here.
// The page only reads: `AgentsRoute` and `AgentsAction` hold just the cases a read-only page needs.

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
    case home, folder, list(HarnessRowID)
}

enum AgentsAction: Hashable {
    case tab(AgentHarness), openFolder, pickFolder(String?), open(HarnessRowID), retry, reveal(AgentHarness)

    /// A row of a scrolling list, so a row scrolled out of view cannot be clicked. The segments and
    /// "Try Again" are not.
    var inList: Bool {
        switch self {
        case .openFolder, .pickFolder, .open, .reveal: true
        case .tab, .retry: false
        }
    }

    /// A row the arrow keys reach. The segments are reached by the pointer and by accessibility.
    var isRow: Bool { inList }

    /// The row opens a page: Right performs it.
    var hasChevron: Bool {
        switch self {
        case .openFolder, .open: true
        case .tab, .pickFolder, .retry, .reveal: false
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

    var action: AgentsAction? { opens ? .open(id) : nil }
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

struct AgentFolderRow: Equatable {
    /// nil is "Your defaults".
    let path: String?
    let title: String
    let selected: Bool
}

// MARK: - Row text

/// Turns a catalog row and its reading into text. Pure.
enum AgentRows {
    /// Characters of a raw value on a row.
    static let rowLimit = 28
    static let defaultsName = "Your defaults"

    static func agentName(_ harness: AgentHarness) -> String { harness == .claude ? "Claude Code" : "Codex" }

    static func userFileName(_ harness: AgentHarness) -> String { harness == .claude ? "settings.json" : "config.toml" }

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

    private struct Described {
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

    private static func unsetDescription(_ setting: HarnessSetting) -> Described {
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

    private static func valueText(_ setting: HarnessSetting, _ value: HarnessValue,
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
            "claude.mode": ["plan": "Plan", "default": "Ask", "manual": "Ask", "acceptEdits": "Accept edits",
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

    /// What a harness's snapshot says about prompts and access: `promptsOff` beats `fullAccess`.
    static func rootWarning(_ snapshot: HarnessSnapshot) -> AgentWarning? {
        let found = snapshot.readings.filter { $0.instance == nil }
            .compactMap { warning($0.id, $0.value) }.filter { $0 != .caution }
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

    /// The groups of one harness's page, in the order of `HarnessGroup`. A group with no row is left out.
    static func groups(_ harness: AgentHarness, _ snapshot: HarnessSnapshot) -> [AgentGroup] {
        HarnessGroup.allCases.compactMap { group in
            var rows = HarnessCatalog.settings(harness, group).flatMap { settingRows($0, in: snapshot) }
            if rows.isEmpty, harness == .claude, group == .provider {
                rows = [AgentRow(id: HarnessRowID("claude.provider"), label: "Provider", value: "Anthropic",
                                 fullValue: "Anthropic", valueIsUnset: false, origin: nil, warning: nil,
                                 locked: false, opens: false)]
            }
            return rows.isEmpty ? nil : AgentGroup(group: group, title: groupTitle(group), rows: rows)
        }
    }

    static func settingRows(_ setting: HarnessSetting, in snapshot: HarnessSnapshot) -> [AgentRow] {
        // Claude's three rule lists are one summary row, not a page each.
        if setting.id == "claude.ask" || setting.id == "claude.deny" { return [] }
        if setting.id == "claude.allow" { return [rulesSummary(snapshot)] }
        if setting.path.contains(.each) { return eachRows(setting, in: snapshot) }
        let reading = lookup(setting.id, in: snapshot)
        guard setting.shownWhenUnset || reading?.value != nil else { return [] }
        return [row(setting, id: HarnessRowID(setting.id), label: setting.label, reading: reading, in: snapshot)]
    }

    private static func eachRows(_ setting: HarnessSetting, in snapshot: HarnessSnapshot) -> [AgentRow] {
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
            let name = ModelNames.display(clean(instance)) ?? clean(instance)
            return row(setting, id: HarnessRowID(setting.id, instance), label: "\(setting.label) · \(name)",
                       reading: member, in: snapshot)
        }
    }

    private static func row(_ setting: HarnessSetting, id: HarnessRowID, label: String, reading: HarnessReading?,
                            in snapshot: HarnessSnapshot) -> AgentRow {
        let described = describe(setting, reading, in: snapshot)
        let locked = reading?.locked ?? false
        let isList = setting.kind == .list
        let origin = isList ? nil : reading?.origin.map { originName($0, setting.harness) }
        return AgentRow(id: id, label: clean(label),
                        value: described.cuttable ? cut(described.text) : described.text,
                        fullValue: described.text, valueIsUnset: described.unset, origin: origin,
                        warning: warning(setting.id, reading?.value), locked: locked,
                        opens: !locked && opensAPage(setting, reading))
    }

    private static func rulesSummary(_ snapshot: HarnessSnapshot) -> AgentRow {
        func count(_ id: String) -> Int {
            switch lookup(id, in: snapshot)?.value {
            case .list(let items)?: items.count
            case .count(let number)?: number
            default: 0
            }
        }
        let (allow, ask, deny) = (count("claude.allow"), count("claude.ask"), count("claude.deny"))
        let none = allow + ask + deny == 0
        let text = none ? "None" : "\(allow) allow · \(ask) ask · \(deny) deny"
        return AgentRow(id: HarnessRowID("claude.rules"), label: "Rules", value: text, fullValue: text,
                        valueIsUnset: none, origin: nil, warning: nil, locked: false, opens: false)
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
                AgentListItem(text: effortText($0.value), trailing: originName($0.layer, harness))
            }
            return AgentListPage(title: setting.label, items: items,
                                 footer: "Claude Code ignores this for current models. Effort is set per model.")
        }
        if setting.read == .enabledMembers, case .list(let entries)? = reading.value {
            let items = enabledMembers(entries).map { member in
                AgentListItem(text: member.name, trailing: member.on.map { $0 ? "On" : "Off" })
            }
            return AgentListPage(title: setting.label, items: items, footer: nil)
        }
        let items = members(of: reading).map { name in
            AgentListItem(text: name, trailing: itemOrigin(name, in: reading).map { originName($0, harness) })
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

// MARK: - The sub-model

/// The Agents page's temporary UI state and its reads. The harness files stay the only copy: nothing
/// here is saved. Inert by default: `AgentsSettingsModel()` holds an inert store, an empty folder
/// list and a reveal that does nothing.
@Observable
final class AgentsSettingsModel {
    static let folderFooter = "Changes are saved to your own settings, whichever folder is shown."
    static let folderPageFooter = "Folders of your open sessions. A folder shows what its project settings change."
    static let claudeFooter = "Read from settings.json and the folder's project files. Bellhop can't see managed "
        + "settings, your shell's environment or a --settings flag, and any of them can override these."
    static let codexFooter = "Read from Codex itself, so project files and managed settings are included."
    /// A Codex that has no settings folder was not asked, so nothing beyond the user's own file was read.
    static let codexUnaskedFooter = "Codex has no settings folder yet. Bellhop can't see project files or managed "
        + "settings until it does."
    /// Folders of live sessions: at most this many.
    static let maxFolders = 8
    /// Characters of the folder on its row.
    static let folderLimit = 34

    let store: HarnessSettingsStore
    private(set) var tab: AgentHarness = .claude
    /// The folder whose project layers are read; nil is "Your defaults". It returns there each time settings open.
    private(set) var folder: String?

    private let liveFolders: () -> [String]
    private let home: String
    private let fileExists: (String) -> Bool
    private let revealFile: (URL) -> Void

    init(store: HarnessSettingsStore = HarnessSettingsStore(),
         folders: @escaping () -> [String] = { [] },
         home: String = NSHomeDirectory(),
         fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
         reveal: @escaping (URL) -> Void = { _ in }) {
        self.store = store
        liveFolders = folders
        self.home = home
        self.fileExists = fileExists
        revealFile = reveal
    }

    // MARK: Reading

    /// Settings became visible: the folder is back to "Your defaults" and each harness is read again
    /// unless a result under five minutes old exists, without `model/list`.
    ///
    /// `pageIsOpen`: settings reopen onto the Agents page, whose `pageDidOpen` reads the shown harness
    /// again, forced. That harness's quiet read is skipped, so the page starts one read and not two.
    func settingsDidOpen(pageIsOpen: Bool = false) {
        folder = nil
        for harness in AgentHarness.allCases where !(pageIsOpen && harness == tab) {
            store.refresh(harness, cwd: nil, force: false, models: false)
        }
    }

    /// The Agents page opened: read the shown harness, forced, with `model/list`.
    func pageDidOpen() { refreshPage() }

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

    var groups: [AgentGroup] { snapshot.map { AgentRows.groups(tab, $0) } ?? [] }

    var tabTitles: [(harness: AgentHarness, title: String)] {
        AgentHarness.allCases.map { ($0, AgentRows.agentName($0)) }
    }

    var readingText: String { "Reading \(tab == .claude ? "Claude Code's" : "Codex's") settings…" }

    var footer: String {
        if tab == .claude { return Self.claudeFooter }
        return snapshot?.blind.contains("managed") == true ? Self.codexUnaskedFooter : Self.codexFooter
    }

    /// The Folder row's value.
    var folderValue: String {
        folder.map { AgentRows.cut(shortPath($0), limit: Self.folderLimit) } ?? AgentRows.defaultsName
    }

    /// `~` for the home folder, so a path reads as the owner writes it.
    func shortPath(_ path: String) -> String {
        guard home.count > 1, !home.isEmpty else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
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

    func listPage(_ id: HarnessRowID) -> AgentListPage? {
        snapshot.flatMap { AgentRows.listPage(id, tab, in: $0) }
    }

    func title(for route: AgentsRoute) -> String {
        switch route {
        case .home: "Agents"
        case .folder: "Folder"
        case .list(let id): listPage(id)?.title ?? "Agents"
        }
    }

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

    // MARK: Keys

    /// Every row of the page in order, on screen or not, for Down and Up: on `home`, the Folder row,
    /// every row that is a target, then the reveal row. Information and locked rows are skipped.
    func keyRows(for route: AgentsRoute) -> [AgentsAction] {
        switch route {
        case .home:
            return [.openFolder] + groups.flatMap(\.rows).compactMap(\.action)
                + (revealTitle == nil ? [] : [.reveal(tab)])
        case .folder:
            return folderRows.map { .pickFolder($0.path) }
        case .list:
            return []
        }
    }

    // MARK: Actions

    /// Does `action`. Returns the page to go to when it opens one; nil otherwise.
    @discardableResult
    func perform(_ action: AgentsAction) -> AgentsRoute? {
        switch action {
        case .tab(let harness):
            guard harness != tab else { return nil }
            tab = harness
            refreshPage()
            return nil
        case .openFolder:
            return .folder
        case .pickFolder(let path):
            guard path == nil || path == folder || folderChoices.contains(path ?? "") else { return nil }
            folder = path
            refreshPage()
            return .home
        case .open(let id):
            return listPage(id) == nil ? nil : .list(id)
        case .retry:
            refreshPage()
            return nil
        case .reveal(let harness):
            if let url = revealTarget(harness) { revealFile(url) }
            return nil
        }
    }

    /// Back goes to the page that opened this one; nil from `home` leaves for the settings root.
    func back(from route: AgentsRoute) -> AgentsRoute? {
        switch route {
        case .home: nil
        case .folder, .list: .home
        }
    }
}

// MARK: - Demo states

/// One case per Agents page snapshot. The raw value is the file name after `settings-`.
enum AgentsDemoState: String, CaseIterable {
    case rootWarning = "root-agents-warning"
    case claude = "agents-claude", codex = "agents-codex", project = "agents-project"
    case managed = "agents-managed", noPrompt = "agents-noprompt", long = "agents-long"
    /// The `long` page scrolled to the permission profile row, which the `long` shot does not reach.
    case longProfile = "agents-long-profile"
    case loading = "agents-loading", failed = "agents-failed", failedStale = "agents-failed-stale"
    case invalid = "agents-invalid", noCodex = "agents-no-codex", end = "agents-end"
    case folder = "agents-folder", list = "agents-list"

    var fileName: String { "settings-\(rawValue)" }

    /// The Agents page the shot shows; nil for the root's shot.
    var route: AgentsRoute? {
        switch self {
        case .rootWarning: nil
        case .folder: .folder
        case .list: .list(HarnessRowID("claude.plugins"))
        default: .home
        }
    }

    /// The list is scrolled to its end.
    var scrollsToEnd: Bool { self == .end }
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
        case .claude, .end, .list: tab = .claude
        case .codex: break
        case .project:
            loads[.codex] = .loaded(AgentsDemoData.codexProject())
            folder = AgentsDemoData.folders[1]
        case .managed: loads[.codex] = .loaded(AgentsDemoData.codex(webManaged: true))
        case .noPrompt: loads[.codex] = .loaded(AgentsDemoData.codex(approval: "never", sandbox: "danger-full-access"))
        case .long, .longProfile:
            loads[.codex] = .loaded(AgentsDemoData.codexLong())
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
                                        home: AgentsDemoData.home)
        model.tab = tab
        model.folder = folder
        return model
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
                       layers: layers ?? [HarnessLayerValue(layer: origin, value: value)], locked: locked)
    }

    static func rules(_ count: Int, _ tool: String) -> HarnessValue {
        .list((1...count).map { "\(tool)(command-\($0) *)" })
    }

    static func members(_ id: String, _ states: [(String, Bool)]) -> HarnessReading {
        reading(id, .list(states.map { ($0.1 ? "on:" : "off:") + $0.0 }))
    }

    static func claude() -> HarnessSnapshot {
        let plugins: [(String, Bool)] = [
            ("commit-commands", true), ("code-review", true), ("frontend-design", false), ("pr-review-toolkit", true),
            ("security-guidance", true), ("feature-dev", false), ("hookify", true), ("explanatory-output-style", false),
            ("learning-output-style", false), ("plugin-dev", true), ("agent-sdk-dev", false),
        ]
        return HarnessSnapshot(
            harness: .claude, version: "sha256:demo",
            files: [HarnessFile(layer: .user, path: "\(home)/.claude/settings.json", state: "ok")],
            readings: [
                reading("claude.model", .string("fable")),
                reading("claude.effort", .string("high"), instance: "claude-fable-5-2"),
                reading("claude.effort", .string("xhigh"), instance: "claude-opus-5-5"),
                reading("claude.mode", .string("acceptEdits")),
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

    static func codex(approval: String = "on-request", sandbox: String = "workspace-write",
                      webManaged: Bool = false) -> HarnessSnapshot {
        var readings = [
            reading("codex.model", .string("gpt-6.2-sol")),
            reading("codex.effort", .string("high")),
            reading("codex.compactAt", .int(200_000)),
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

    static func models() -> [HarnessModel] {
        [HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "high"],
                      defaultEffort: "medium", tiers: [HarnessOptionName(id: "fast", name: "Fast")], isDefault: true),
         HarnessModel(id: "gpt-6.2-astra", name: "GPT-6.2-Astra", efforts: ["low", "medium", "high"],
                      defaultEffort: "medium")]
    }
}

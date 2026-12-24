import BellhopSupport
import Carbon.HIToolbox
import Foundation

// The state and the words behind the settings menu's Hooks, General and About pages and the root's
// rows. Pure values and functions: nothing here reads a file, runs a command or draws.

// MARK: - Agents and their hook status

/// A hook command in flight for one agent.
enum HookCommand: Equatable {
    case installing, removing

    var statusText: String { self == .installing ? "Installing…" : "Removing…" }
}

// MARK: - State

/// Everything the Hooks, General and About pages and the root need to say what they say.
struct SystemSettingsState: Equatable {
    /// The agents the lists on these pages are drawn from, in order. A test passes its own.
    var roster: [AgentDescriptor] = AgentDescriptor.all
    /// The words of each agent that has a hook driver. An agent with no entry has none to drive.
    var hookWords: [AgentID: HookWords] = HookWords.all
    /// What each agent's hooks are; an agent with no entry has not answered yet.
    var hooks: [AgentID: HookState] = [:]
    /// The agents with a command running, and which. Normally at most one.
    var running: [AgentID: HookCommand] = [:]
    var soundsOn = true
    var soundVolumePercent = SoundSettings.percent(SoundSettings().volume)
    var openAtLogin = false
    /// Why the last Open at Login change did not take, shown under the first group on General.
    var loginError: String?
    var openOnHover = true
    var keepHistoryOpen = false
    /// The preference. The row reads on only while it is on and gh was found.
    var showPullRequests = true
    var showExternalSignals = false
    var githubCLIFound = false
    var shortcuts = ShortcutSettings()
    /// Whether the island shows Codex's usage line. A display preference: there is nothing to install.
    var showCodexUsage = true
    var refreshUsageWhileIdle = false
    var showProviderDetails = false
    var providerDetailsError: String?
    /// What Claude Code's `~/.claude/settings.json` holds for the status line, as last read. Nil until
    /// the first answer. The switch is on only while Bellhop's own status line is installed.
    var claudeUsage: TaskUsage.ClaudeStatus?
    var showClaudeCost = false {
        didSet {
            if oldValue && !showClaudeCost { claudeCostError = nil }
        }
    }
    var claudeCostError: String?
    /// An install or a removal is running; the switch waits for it.
    var claudeUsageBusy = false
    /// Why the last switch did not take, shown under the Usage group until the next try.
    var claudeUsageError: String?
    /// The Allow and Deny switches under the hook rows.
    var localApproval = LocalApprovalState()
    /// The socket approval requests arrive on is wanted and could not be opened.
    var approvalUnreachable = false
    /// The same three for Antigravity CLI's `~/.gemini/antigravity-cli/settings.json`.
    var agyUsage: TaskUsage.ClaudeStatus?
    var agyUsageBusy = false
    var agyUsageError: String?
    /// `CFBundleShortVersionString`, e.g. `0.1.0`.
    var version = "0.1.0"
    /// `CFBundleVersion`, e.g. `1`.
    var build = "1"
    /// The updater's phase. Nil when this build has no updater (a source build): About then draws no Updates group.
    var update: UpdatePhase?
    var recovery: RecoveryPhase = .unavailable

    var canQuit: Bool {
        if case .restoring = recovery { return false }
        return true
    }

    var soundsAtZero: Bool { soundVolumePercent == 0 }

    var updateIntent: UpdateIntent? {
        switch recovery {
        case .saving, .restoring: nil
        default: update?.intent
        }
    }

    var restoreTarget: RestoreTarget? {
        guard updateIntent != nil, case .available(let target) = recovery else { return nil }
        return target
    }
    /// The Check Automatically switch, as the updater holds it.
    var updateChecksAutomatically = true

    /// What the pull-request row shows: the preference, and gh to carry it out.
    var pullRequestsOn: Bool { showPullRequests && githubCLIFound }

    var claudeUsageOn: Bool { claudeUsage == .installed }

    var canToggleClaudeCost: Bool { showClaudeCost || (claudeUsageOn && !claudeUsageBusy) }

    var agyUsageOn: Bool { agyUsage == .installed }

    /// The Antigravity row shows once its status is known and there is something to switch: its hooks are
    /// on, or Bellhop's status line is still installed, so turning the hooks off never strands that line.
    var showsAgyUsage: Bool { agyUsage != nil && (hook(.agy).condition == .installed || agyUsageOn) }

    /// The Antigravity refusal that may draw: it belongs to the row, so it hides with the row. The view
    /// and the page height both read this, so they cannot disagree.
    var shownAgyUsageError: String? { showsAgyUsage ? agyUsageError : nil }

    /// A fresh read of the status line. The last refusal stands only while the file still reads as it
    /// did when it was refused: once it reads differently, the condition it described is gone.
    mutating func claudeStatusRead(_ status: TaskUsage.ClaudeStatus) {
        if status != claudeUsage { claudeUsageError = nil }
        claudeUsage = status
    }

    /// The same for Antigravity's status line.
    mutating func agyStatusRead(_ status: TaskUsage.ClaudeStatus) {
        if status != agyUsage { agyUsageError = nil }
        agyUsage = status
    }

    func command(for agent: AgentID) -> HookCommand? { running[agent] }

    func hook(_ agent: AgentID) -> HookState { hooks[agent] ?? HookState() }
}

// MARK: - Row types

/// A state's hue beside its words. Nothing is green or blue for being fine.
enum StatusDot: Equatable {
    case amber, red
}

/// How strongly a status line is drawn: a problem in secondary, a settled state in tertiary.
enum HookStatusLevel: Equatable {
    case secondary, tertiary
}

/// The colour of a root row's tile. The values live in the theme; this names which.
enum SettingsTileKind: Equatable {
    case sounds, phone, agents, hooks, smart, neutral
}

enum RootRowKind: Equatable, CaseIterable {
    case appearance, sounds, phone, hooks, agents, smart, general, usageAndCosts, about

    static let groups: [[Self]] = [
        [.appearance, .sounds, .phone],
        [.hooks, .agents, .smart],
        [.general, .usageAndCosts, .about],
    ]
}

struct RootRow: Equatable {
    var kind: RootRowKind
    var title: String
    var symbol: String
    var tile: SettingsTileKind
    var value: String?
    var dot: StatusDot?

    var accessibilityValue: String {
        guard let value else { return "" }
        if kind == .usageAndCosts, dot == .red { return value + " · Needs attention" }
        return value
    }
}

/// The value at the right of the root's Hooks row.
struct HooksSummary: Equatable {
    var text: String
    var dot: StatusDot?
}

/// One agent's row on the Hooks page.
struct HookRowModel: Equatable {
    var status: String
    var dot: StatusDot?
    var level: HookStatusLevel
    var switchOn: Bool
    /// False is drawn at 40 % and is not a target. A hook switch waits while the status is unknown or a
    /// command runs; an approval switch that is saved on never does.
    var switchEnabled: Bool
    var offersRepair: Bool
    /// Outdated but working: the quiet "Update" button, in the place Repair takes.
    var offersUpdate = false
    var detail: String? = nil
    /// The agent lacks what the row switches: the row says why, is drawn dimmed and is neither a
    /// target nor a key stop.
    var unavailable = false
}

/// A usage provider in registry order. Setup and status are shown in its own row.
struct UsageRow: Equatable, Identifiable {
    var id: AgentID { agent }
    var agent: AgentID
    var title: String
    var on: Bool
    var enabled: Bool
    var action: SettingsAction?
    var unavailable: String?
    var status: String? = nil
    var error: String? = nil

    var detail: String? { unavailable ?? error ?? status }
    var hasDetail: Bool { agent == .claude || agent == .agy || detail != nil }
}

/// A paragraph under the Allow and Deny group, and how many lines it takes at the page's width,
/// which the page's height is built from.
struct ApprovalFooter: Equatable {
    var text: String
    var lines: Int
}

/// The saved preference and the best place to answer based on the states the page already knows.
struct ApprovalAnswer: Equatable {
    var savedOn: Bool
    var destination: String
    var reason: String?
    var level: HookStatusLevel

    var savedLabel: String { savedOn ? "Saved · On" : "Saved · Off" }
    func spoken(switchOn: Bool, switchEnabled: Bool) -> String {
        var parts = [savedOn ? "Saved on" : "Saved off"]
        if !switchEnabled || switchOn != savedOn {
            parts.append(switchOn ? "Switch on" : "Switch off")
            if !switchEnabled { parts.append("Unavailable") }
        }
        parts.append(destination)
        if let reason { parts.append(reason) }
        return parts.joined(separator: ", ")
    }
}

/// The confirm line shown before a switch is turned off.
struct TurnOffPrompt: Equatable {
    var question: String
    var consequence: String
    var cancel = "Cancel"
    var confirm = "Turn Off"
}

enum AboutInfo {
    /// The https form of the repository's `origin` remote. A compile-time constant: the About row
    /// opens this and never a URL taken from data, so the openURL allow-list is not involved.
    static let repositoryURL = URL(string: "https://github.com/HMetcalfeW/bellhop")!
    static let feedbackURL = URL(string: "https://github.com/HMetcalfeW/bellhop/issues/new/choose")!
    static let license = "MIT"
    /// The repository's releases page, a compile-time constant like `repositoryURL`: About's Release
    /// Notes row opens this and never a URL from an appcast.
    static let releasesURL = URL(string: repositoryURL.absoluteString + "/releases")!
}

/// About's first Updates row and the line under the group, for one phase.
struct UpdateRow: Equatable {
    var title: String
    var value: String?
    var intent: UpdateIntent?
    var isTarget: Bool { intent != nil }
    var accessibilityLabel: String {
        if case .install(let offer) = intent { return offer.accessibilityLabel }
        return title
    }
    var footnote: String
    /// A failure's sentence is drawn in secondary grey, every other footnote in tertiary.
    var level: HookStatusLevel
}

// MARK: - Rows and copy

enum SystemRows {
    static let usageTitle = "Usage & Costs"
    static let claudeCostTitle = "Show estimated Claude session cost"
    static let claudeCostFootnote = "Claude’s session estimate can differ from your bill."
    static let missingGitHubCLI = "GitHub CLI required"

    static func claudeCostDetail(_ state: SystemSettingsState) -> String {
        if canSwitchClaudeCost(state) { return claudeCostFootnote }
        return "Requires Show Claude usage. " + claudeCostFootnote
    }

    /// What to say when switching Claude's usage did not take. `status` is what the settings file holds afterwards.
    static func claudeUsageError(status: TaskUsage.ClaudeStatus, installing: Bool) -> String {
        if status == .custom { return "Claude Code already has a status line of its own, so Bellhop left it alone." }
        return installing ? "Couldn’t add Bellhop’s status line to Claude Code’s settings."
                          : "Couldn’t remove Bellhop’s status line from Claude Code’s settings."
    }

    /// The same for Antigravity CLI.
    static func agyUsageError(status: TaskUsage.ClaudeStatus, installing: Bool) -> String {
        if status == .custom { return "Antigravity CLI already has a status line of its own, so Bellhop left it alone." }
        return installing ? "Couldn’t add Bellhop’s status line to Antigravity CLI’s settings."
                          : "Couldn’t remove Bellhop’s status line from Antigravity CLI’s settings."
    }

    // MARK: Root

    static func rootRows(_ state: SystemSettingsState, phoneValue: String = "Set up",
                         agentsValue: String = "",
                         smart: SmartLine = SmartLine("Off"),
                         palette: AppearancePreferences.Palette = .classic) -> [RootRow] {
        let hooks = hooksSummary(state)
        let sounds = state.soundsOn ? (state.soundsAtZero ? "Muted" : "\(state.soundVolumePercent)%") : "Off"
        let usage = usageSummary(state, showCostStatus: true)
        let about = if case .install = state.updateIntent { "Update available" } else { state.version }
        return [
            RootRow(kind: .appearance, title: "Appearance", symbol: "circle.lefthalf.filled", tile: .neutral,
                    value: palette.title, dot: nil),
            RootRow(kind: .sounds, title: "Sounds", symbol: "speaker.wave.2.fill", tile: .sounds,
                    value: sounds, dot: nil),
            RootRow(kind: .phone, title: "Phone", symbol: "iphone", tile: .phone, value: phoneValue, dot: nil),
            RootRow(kind: .hooks, title: agentConnectionsTitle, symbol: "link", tile: .hooks,
                    value: hooks.text, dot: hooks.dot),
            RootRow(kind: .agents, title: "Agent settings", symbol: "slider.horizontal.3", tile: .agents,
                    value: agentsValue.isEmpty ? "Models & permissions" : agentsValue, dot: agentsValue.isEmpty ? nil : .amber),
            RootRow(kind: .smart, title: "Smart Titles", symbol: "textformat", tile: .smart,
                    value: smart.text, dot: smartDot(smart.tone)),
            RootRow(kind: .general, title: "General", symbol: "gearshape.fill", tile: .neutral,
                    value: nil, dot: nil),
            RootRow(kind: .usageAndCosts, title: usageTitle, symbol: "chart.bar.xaxis", tile: .neutral,
                    value: usage.text, dot: usage.needsAttention ? .red : nil),
            RootRow(kind: .about, title: "About", symbol: "info", tile: .neutral,
                    value: about, dot: nil),
        ]
    }

    /// Smart Titles' value: an amber dot for what needs the user, a red one for what stopped.
    static func smartDot(_ tone: SmartTone) -> StatusDot? {
        switch tone {
        case .neutral: nil
        case .warning: .amber
        case .error: .red
        }
    }

    /// One agent's contribution to the root's Hooks value.
    struct HookSummaryEntry {
        var name: String
        var shortName: String
        var state: HookState
    }

    /// First match wins, over the agents that can install hooks and have a driver, in roster order. An
    /// agent that is listed dimmed adds nothing.
    /// `trustUnknown` counts as installed and fine here.
    static func hooksSummary(_ state: SystemSettingsState) -> HooksSummary {
        let entries = hookListings(state).filter(\.isAvailable).map {
            HookSummaryEntry(name: $0.descriptor.name, shortName: $0.descriptor.shortName, state: state.hook($0.id))
        }
        return hooksSummary(entries)
    }

    static func hooksSummary(_ entries: [HookSummaryEntry]) -> HooksSummary {
        let failed = entries.filter {
            switch $0.state.condition {
            case .failed, .nameTaken: true
            default: false
            }
        }
        if !failed.isEmpty {
            let text = failed.count == 1 ? "\(failed[0].name) failed" : "\(failed.count) failed"
            return HooksSummary(text: text, dot: .red)
        }
        if let reload = entries.first(where: { $0.state.condition == .needsReload }) {
            return HooksSummary(text: "Restart \(reload.shortName)", dot: .amber)
        }
        let repair = entries.filter { $0.state.condition == .partial || $0.state.condition == .untrusted }
        if !repair.isEmpty {
            let text = repair.count == 1 ? "\(repair[0].name) needs repair" : "\(repair.count) need repair"
            return HooksSummary(text: text, dot: .amber)
        }
        if entries.contains(where: { $0.state.condition == .unknown }) {
            return HooksSummary(text: "Checking…", dot: nil)
        }
        let installed = entries.filter { $0.state.condition == .installed || $0.state.condition == .trustUnknown }
        if installed.isEmpty {
            return HooksSummary(text: "Not installed", dot: .amber)
        }
        // Three names overflow the row.
        if installed.count >= 3 {
            return HooksSummary(text: "\(installed.count) agents", dot: nil)
        }
        return HooksSummary(text: installed.map(\.name).joined(separator: ", "), dot: nil)
    }

    // MARK: Hooks page

    static let agentConnectionsTitle = "Agent connections"

    /// Every agent of the roster, for the Hooks page's rows: one that cannot install hooks, or that this
    /// build has no driver for, is listed dimmed with its reason.
    static func hookListings(_ state: SystemSettingsState) -> [AgentListing] {
        AgentMenu.listings(.hookInstall, in: state.roster, built: { state.hookWords[$0] != nil })
    }

    /// Every agent of the roster, for the switches under Allow and Deny in Bellhop.
    static func approvalListings(_ state: SystemSettingsState) -> [AgentListing] {
        AgentMenu.listings(.localApproval, in: state.roster)
    }

    /// The row an agent gets when it lacks the feature: its reason as the status, nothing to press.
    private static func unavailableRow(_ reason: String) -> HookRowModel {
        HookRowModel(status: reason, dot: nil, level: .tertiary, switchOn: false, switchEnabled: false,
                     offersRepair: false, unavailable: true)
    }

    private static func reason(_ agent: AgentID, in listings: [AgentListing]) -> String? {
        listings.first { $0.id == agent }?.unavailable
    }

    /// An agent's name as the roster gives it; the raw name for one the roster does not list.
    static func name(_ agent: AgentID, in roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        roster.first { $0.id == agent }?.name ?? agent.rawValue
    }

    static func shortName(_ agent: AgentID, in roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        roster.first { $0.id == agent }?.shortName ?? agent.rawValue
    }

    static func connectionRow(agent: AgentID, _ state: SystemSettingsState, received: Bool) -> HookRowModel {
        var row = hookRow(agent: agent, state)
        if row.unavailable { return row }
        if let activity = hookActivity(agent: agent, state, received: received) {
            if row.level == .secondary {
                row.detail = activity
            } else {
                row.detail = row.status
                row.status = activity
                row.level = .secondary
            }
        } else if state.hook(agent).condition == .partial, state.hook(agent).events != nil, state.command(for: agent) == nil {
            row.detail = row.status
            row.status = "Some hooks are missing"
        }
        return row
    }

    /// A running command wins over the status it will replace. While an approval change rewrites the
    /// agent's config the row keeps its words and waits: dimmed, with no Repair or Update.
    static func hookRow(agent: AgentID, _ state: SystemSettingsState) -> HookRowModel {
        if let reason = reason(agent, in: hookListings(state)) { return unavailableRow(reason) }
        if let command = state.command(for: agent) {
            return HookRowModel(status: command.statusText, dot: nil, level: .tertiary,
                                switchOn: command == .installing, switchEnabled: false, offersRepair: false)
        }
        guard state.localApproval.busy(agent) else { return settledHookRow(agent: agent, state) }
        var row = settledHookRow(agent: agent, state)
        row.switchEnabled = false
        row.offersRepair = false
        row.offersUpdate = false
        return row
    }

    private static func settledHookRow(agent: AgentID, _ state: SystemSettingsState) -> HookRowModel {
        let hook = state.hook(agent)
        guard let words = state.hookWords[agent] else { return checkingRow }
        func make(_ status: String, dot: StatusDot? = nil, on: Bool = true, repair: Bool = false) -> HookRowModel {
            HookRowModel(status: status, dot: dot, level: dot == nil ? .tertiary : .secondary,
                         switchOn: on, switchEnabled: true, offersRepair: repair)
        }
        switch hook.condition {
        case .unknown:
            return checkingRow
        case .notInstalled:
            return notInstalledRow
        case .installed:
            if hook.outdated {
                var row = make(outdatedStatus)
                row.level = .secondary
                row.offersUpdate = true
                return row
            }
            return make(hook.events.map { "\($0.total) of \($0.total) events" } ?? words.installed)
        case .partial:
            return make(hook.events.map { "\($0.count) of \($0.total) events" } ?? "Needs repair", dot: .amber, repair: true)
        case .untrusted:
            return make("Not trusted", dot: .amber, repair: true)
        case .needsReload:
            return make("Restart \(shortName(agent, in: state.roster)) to load hooks", dot: .amber)
        case .trustUnknown:
            return make("Installed · trust not confirmed", repair: true)
        case .failed(let failure):
            let verb = failure == .read ? "read" : "update"
            return make("Couldn’t \(verb) \(words.file)", dot: .red, on: (hook.lastCount ?? 0) > 0, repair: true)
        case .nameTaken:
            // Repair rewrites Bellhop's own entry; it cannot free a name that is somebody else's.
            return make("Another hook is already named bellhop", dot: .red, on: false)
        }
    }

    static let outdatedStatus = "Update available: protects against a deleted Bellhop"

    static func hookActivity(agent: AgentID, _ state: SystemSettingsState, received: Bool) -> String? {
        guard state.command(for: agent) == nil, state.hook(agent).condition == .installed else { return nil }
        return received ? "Receiving events" : "Start or restart \(name(agent, in: state.roster)) to send the first event."
    }

    private static let checkingRow = HookRowModel(
        status: "Checking…", dot: nil, level: .tertiary, switchOn: false, switchEnabled: false, offersRepair: false)

    private static let notInstalledRow = HookRowModel(
        status: "Not installed", dot: nil, level: .tertiary, switchOn: false, switchEnabled: true, offersRepair: false)

    static func turnOffPrompt(agent: AgentID, in roster: [AgentDescriptor] = AgentDescriptor.all) -> TurnOffPrompt {
        TurnOffPrompt(question: "Turn off \(name(agent, in: roster)) hooks?",
                      consequence: "Bellhop will stop seeing \(shortName(agent, in: roster)) sessions.")
    }

    // MARK: Allow and Deny in Bellhop

    static let approvalHeader = "Allow and Deny in Bellhop"
    static let approvalFooter = "Bellhop shows the whole request and waits for your click. It never answers for you and never remembers an answer. Requests you don’t answer here stay in the terminal."
    static let approvalAppliesFooter = "Applies to sessions started from now on. Restart the ones already open."
    static let approvalCodexRestartFooter = "Restart Codex in VS Code or Terminal if it was open when you turned this on."
    static let approvalCodexFooter = "While a request waits here, Codex hides its own prompt for up to 2 minutes. Click Answer in Terminal to bring it back."
    static let approvalUnreachableReason = "Bellhop can’t receive requests. Switch off and on to retry."
    private static let approvalUnreachableWhileDisabled = "Bellhop can’t receive requests. After the hook check, turn this off and on."
    private static let configuredApprovalAnswer = "Set to answer in Bellhop for new sessions"
    private static let configuredCodexApprovalAnswer = "Answer in Bellhop if the approval hook has loaded"

    /// The standing promise and the additional guidance for switches that are on.
    static func approvalFooters(_ state: SystemSettingsState) -> [ApprovalFooter] {
        // A switch that reads "Needs ... hooks" is not on in any way that matters, so it adds no line.
        let available = Set(approvalListings(state).filter(\.isAvailable).map(\.id))
        let on = state.localApproval.on.intersection(available)
            .filter { hooksAreOn(agent: $0, state) == true }
        var footers = [ApprovalFooter(text: approvalFooter, lines: SettingsLayout.approvalFooterLines)]
        if on.contains(.codex) {
            let restart = on.contains(.claude)
                ? "Restart any Claude sessions and Codex hosts open when you turned this on."
                : approvalCodexRestartFooter
            footers.append(ApprovalFooter(text: restart, lines: 1))
            footers.append(ApprovalFooter(text: approvalCodexFooter, lines: 2))
        } else if !on.isEmpty {
            footers.append(ApprovalFooter(text: approvalAppliesFooter, lines: 1))
        }
        return footers
    }

    static func approvalAnswer(agent: AgentID, _ state: SystemSettingsState, row: HookRowModel) -> ApprovalAnswer? {
        guard !row.unavailable else { return nil }
        let savedOn = state.localApproval.on.contains(agent)
        func show(_ destination: String = "Answer in Terminal", reason: String? = nil,
                  level: HookStatusLevel? = nil) -> ApprovalAnswer {
            ApprovalAnswer(savedOn: savedOn, destination: destination, reason: reason, level: level ?? row.level)
        }
        guard savedOn else {
            return show(reason: row.switchEnabled && row.dot == nil ? nil : row.status)
        }

        let hook = state.hook(agent)
        let command = state.command(for: agent)
        // If the hook may be usable, restoring the listener comes first. The connection row
        // still shows its own hook status and Repair action.
        if state.approvalUnreachable, hook.condition != .notInstalled, hook.condition != .nameTaken {
            let reason = if command != nil || state.localApproval.busy(agent) {
                "Bellhop can’t receive requests. Wait for the hook change to finish."
            } else if hooksAreOn(agent: agent, state) != true, hookRow(agent: agent, state).offersRepair {
                "Bellhop can’t receive requests. Repair the hooks above first."
            } else {
                hooksAreOn(agent: agent, state) == true && row.switchOn
                    ? approvalUnreachableReason : approvalUnreachableWhileDisabled
            }
            return show(reason: reason, level: .secondary)
        }
        if state.localApproval.running.contains(agent) || command != nil {
            return show("Checking where to answer", reason: row.status)
        }
        if state.localApproval.syncing.contains(agent) {
            return show("Checking where to answer", reason: "Updating the approval hook…")
        }
        if row.offersRepair {
            return show("Bellhop availability unknown", reason: "\(row.status). Choose Repair.")
        }
        let agentName = name(agent, in: state.roster)
        switch hook.condition {
        case .untrusted:
            // One untrusted hook of any kind gives this status, so the approval hook may still run.
            return show("Bellhop availability unknown",
                        reason: "\(agentName) hasn’t trusted Bellhop’s hooks. Use Repair above.", level: .secondary)
        case .trustUnknown:
            return show("Bellhop availability unknown", reason: "Couldn’t confirm hook trust. Use Repair above.", level: .secondary)
        case .needsReload:
            return show(configuredCodexApprovalAnswer,
                        reason: "Use Codex’s prompt where it still needs a restart.", level: .secondary)
        case .partial:
            return show("Bellhop availability unknown", reason: "Some hooks are missing or changed. Use Repair above.", level: .secondary)
        case .failed(let failure):
            let verb = failure == .read ? "read" : "update"
            return show("Bellhop availability unknown", reason: "Couldn’t \(verb) \(agentName)’s hooks. Use Repair above.", level: .secondary)
        case .nameTaken:
            return show(reason: "Another hook is already named bellhop.", level: .secondary)
        case .notInstalled:
            // Codex gives this status for any missing event hook, and the approval hook is a separate
            // entry that may still run, unless hooks.json names no Bellhop hook. With the listener down,
            // no request can arrive.
            if agent == .codex, !state.approvalUnreachable, !hook.absentFromFile {
                return show("Bellhop availability unknown", reason: row.status, level: .secondary)
            }
            return show(reason: row.status, level: .secondary)
        case .unknown:
            return show("Checking where to answer")
        case .installed:
            if row.dot != nil { return show(reason: row.status) }
            return show(agent == .codex ? configuredCodexApprovalAnswer : configuredApprovalAnswer)
        }
    }

    /// Whether the agent's hooks are on, which the approval entry rides on. Unknown while the status has not
    /// arrived. False for an agent that cannot be answered in the island, whatever its hooks say.
    static func hooksAreOn(agent: AgentID, _ state: SystemSettingsState) -> Bool? {
        guard agent.support(.localApproval).isAvailable else { return false }
        return state.hook(agent).entriesPresent
    }

    /// One agent's row in the group. A running change wins over what it will replace, as on the hook rows.
    static func approvalRow(agent: AgentID, _ state: SystemSettingsState) -> HookRowModel {
        if let reason = reason(agent, in: approvalListings(state)) { return unavailableRow(reason) }
        let local = state.localApproval
        let agentName = name(agent, in: state.roster)
        let on = local.on.contains(agent)
        if local.running.contains(agent) {
            // Turning on can be called off, since off is only a saved setting that the entry follows.
            return HookRowModel(status: on ? "Turning on…" : "Turning off…", dot: nil, level: .tertiary,
                                switchOn: on, switchEnabled: on, offersRepair: false)
        }
        // A hooks command is rewriting the same file: the entry waits for it and for the change that
        // follows it. A switch that is on can still be turned off, because that is only a saved
        // setting and the island must stop offering at once; the entry catches up when the command ends.
        if state.command(for: agent) != nil {
            return HookRowModel(status: "Waiting for \(agentName) hooks…", dot: nil, level: .tertiary,
                                switchOn: on, switchEnabled: on, offersRepair: false)
        }
        // Without the hooks a saved switch still shows on and can be turned off. Turning on needs them.
        let canTurnOff = on && LocalApprovalSetting.agents.contains(agent)
        switch hooksAreOn(agent: agent, state) {
        case nil:
            var row = checkingRow
            row.switchOn = canTurnOff
            row.switchEnabled = canTurnOff
            return row
        case false?:
            return HookRowModel(status: "Needs \(agentName) hooks", dot: nil, level: .tertiary,
                                switchOn: canTurnOff, switchEnabled: canTurnOff, offersRepair: false)
        case true?:
            break
        }
        if local.failed.contains(agent) {
            return HookRowModel(status: "Couldn’t update \(agentName)’s settings", dot: .red, level: .secondary,
                                switchOn: false, switchEnabled: true, offersRepair: false)
        }
        guard on else { return HookRowModel(status: "Off", dot: nil, level: .tertiary,
                                            switchOn: false, switchEnabled: true, offersRepair: false) }
        if local.untrusted.contains(agent) {
            return HookRowModel(status: "Approval hook trust is unconfirmed", dot: .amber, level: .secondary,
                                switchOn: true, switchEnabled: true, offersRepair: true)
        }
        return HookRowModel(status: "On", dot: nil, level: .tertiary,
                            switchOn: true, switchEnabled: true, offersRepair: false)
    }

    static func turnOnPrompt(agent: AgentID, in roster: [AgentDescriptor] = AgentDescriptor.all) -> TurnOffPrompt {
        let agentName = name(agent, in: roster)
        return TurnOffPrompt(question: "Answer \(agentName)’s permission requests in Bellhop?",
                             consequence: "Adds a hook to \(agentName)’s settings. Nothing is ever allowed for you.",
                             confirm: "Turn On")
    }

    // MARK: Usage & Costs

    static let idleUsageFootnote = "Enabled Claude, Codex and Antigravity CLIs may contact their providers to check limits."
    static let providerDetailsTitle = "Show plans and credits"
    static let providerDetailsFootnote = "Codex reports plan and credits during idle checks. Antigravity reports its plan from the status line. Details stay in memory on this Mac."
    static let providerDetailsSaveError = "Couldn’t turn on plans and credits. Check Bellhop’s usage folder permissions."
    static let providerDetailsRevokeError = "Details are paused. To turn off plans and credits, check Bellhop’s usage folder permissions and try again."

    /// The provider rows, one for each agent of the roster in its order. Claude, Codex and Antigravity
    /// carry their own switch (Antigravity's only once there is something to switch); an agent without
    /// usage, or one this build cannot read, is a dimmed row with its reason.
    static func usageRows(_ state: SystemSettingsState) -> [UsageRow] {
        let listings = AgentMenu.listings(.usage, in: state.roster, built: { UsageSource(rawValue: $0.rawValue) != nil })
        return listings.compactMap { listing -> UsageRow? in
            let agent = listing.id
            let title = "Show \(listing.descriptor.shortName) usage"
            if let reason = listing.unavailable {
                return UsageRow(agent: agent, title: title, on: false, enabled: false, action: nil, unavailable: reason)
            }
            switch UsageSource(rawValue: agent.rawValue) {
            case .claude:
                return UsageRow(agent: agent, title: title, on: state.claudeUsageOn,
                                enabled: state.claudeUsage != nil && !state.claudeUsageBusy,
                                action: .toggleClaudeUsage, unavailable: nil,
                                status: usageStatus(state.claudeUsage, busy: state.claudeUsageBusy, provider: "Claude Code"),
                                error: state.claudeUsageError)
            case .codex:
                return UsageRow(agent: agent, title: title, on: state.showCodexUsage, enabled: true,
                                action: .toggleCodexUsage, unavailable: nil)
            case .agy:
                guard state.showsAgyUsage else { return nil }
                return UsageRow(agent: agent, title: title, on: state.agyUsageOn, enabled: !state.agyUsageBusy,
                                action: .toggleAgyUsage, unavailable: nil,
                                status: usageStatus(state.agyUsage, busy: state.agyUsageBusy, provider: "Antigravity CLI",
                                                    timing: state.agyUsageOn && state.refreshUsageWhileIdle
                                                        ? " Idle checks can also update quota." : ""),
                                error: state.shownAgyUsageError)
            case nil:
                return UsageRow(agent: agent, title: title, on: false, enabled: false, action: nil,
                                unavailable: AgentMenu.notBuilt)
            }
        }
    }

    static func usageSummary(_ state: SystemSettingsState, showCostStatus: Bool = false) -> (text: String, needsAttention: Bool) {
        let rows = usageRows(state)
        let count = rows.count(where: \.on)
        let usage = count == 0 ? "Off" : count == 1 ? "1 agent" : "\(count) agents"
        let needsAttention = state.providerDetailsError != nil || rows.contains { $0.error != nil }
            || (claudeCostAvailable(state) && state.claudeCostError != nil)
        if showCostStatus {
            return (usage + (state.showClaudeCost ? " · Estimates on" : " · Estimates off"), needsAttention)
        }
        return (needsAttention ? usage + " · Needs attention" : usage, needsAttention)
    }

    /// An existing opt-in remains revocable even if the registry no longer offers Claude usage.
    static func claudeCostAvailable(_ state: SystemSettingsState) -> Bool {
        state.showClaudeCost || usageRows(state).contains { $0.action == .toggleClaudeUsage }
    }

    static func canSwitchClaudeCost(_ state: SystemSettingsState) -> Bool {
        state.canToggleClaudeCost && claudeCostAvailable(state)
    }

    private static func usageStatus(_ status: TaskUsage.ClaudeStatus?, busy: Bool,
                                    provider: String, timing: String = "") -> String {
        if busy { return status == .installed ? "Removing status line…" : "Adding status line…" }
        switch status {
        case nil: return "Checking status line…"
        case .installed: return "Bellhop’s status line is installed." + timing
        case .absent: return "Adds Bellhop’s status line to \(provider)." + timing
        case .custom: return "\(provider) already has a status line of its own."
        case .unavailable: return "Couldn’t read \(provider)’s status line."
        }
    }

    // MARK: About and General

    static let updateChecksFootnote = "Bellhop checks GitHub once a day."
    static let updateChecksOffFootnote = "Automatic checks are off."

    /// The Check for Updates row for a phase, and the footnote under the group.
    static func updateRow(_ phase: UpdatePhase, automaticChecks: Bool) -> UpdateRow {
        let quiet = automaticChecks ? updateChecksFootnote : updateChecksOffFootnote
        func row(_ title: String, value: String? = nil, footnote: String? = nil,
                 level: HookStatusLevel = .tertiary) -> UpdateRow {
            UpdateRow(title: title, value: value, intent: phase.intent, footnote: footnote ?? quiet, level: level)
        }
        switch phase {
        case .idle: return row("Check for Updates")
        case .checking: return row("Checking…")
        case .upToDate: return row("Check for Updates", value: "Up to date")
        case .available(let offer):
            return row("Update & Restart", value: offer.version, footnote: UpdateOffer.restartDetail)
        case .downloading(let version, let fraction):
            return row("Downloading \(version)…", value: UpdatePhase.percentage(fraction))
        case .preparing(let version, let fraction):
            return row("Preparing \(version)…", value: UpdatePhase.percentage(fraction))
        case .installing(let version):
            return row("Installing \(version)…", footnote: UpdateOffer.restartDetail)
        case .failed(let failure):
            return row("Try Again", footnote: failure.sentence, level: .secondary)
        }
    }

    static func recoveryUpdateRow(_ phase: UpdatePhase, state: SystemSettingsState) -> UpdateRow {
        var row = updateRow(phase, automaticChecks: state.updateChecksAutomatically)
        switch state.recovery {
        case .saving:
            row = UpdateRow(title: "Saving Previous Version…", intent: nil,
                            footnote: UpdateOffer.restartDetail, level: .tertiary)
        case .restoring(let target):
            row = UpdateRow(title: "Restoring Bellhop \(restoreVersion(target, state: state))…", intent: nil,
                            footnote: UpdateOffer.restartDetail, level: .tertiary)
        case .failed:
            if case .failed = phase { row.title = "Check for Updates" }
            row.footnote = "Couldn’t restore Bellhop. Open Release Notes for previous versions."
            row.level = .secondary
        default: break
        }
        return row
    }

    static func restoreVersion(_ target: RestoreTarget, state: SystemSettingsState) -> String {
        target.version == state.version ? "\(target.version) (build \(target.build))" : target.version
    }

    /// Includes the build number when the bundle carries one.
    static func versionLine(_ state: SystemSettingsState) -> String {
        state.build.isEmpty ? "Version \(state.version)" : "Version \(state.version) (\(state.build))"
    }

    static func shortcutAccessibilityLabel(_ shortcut: WaitingShortcut) -> String {
        guard let combination = shortcut.combination else { return "Off" }
        return hotKeyAccessibilityLabel(keyCode: combination.keyCode, modifiers: combination.modifiers)
    }

    /// The hot key's caps in the system's order (control, option, shift, command, then the key).
    static func hotKeyCaps(keyCode: UInt32 = HotKey.keyCode, modifiers: UInt32 = HotKey.modifiers) -> [String] {
        modifierGlyphs(modifiers).map(\.glyph) + [keyName(keyCode)]
    }

    /// The line under the shortcuts when Open island could not be registered, named and worded like the
    /// waiting shortcut's own "is unavailable" line. Carbon's refusal does not say why, so it only suggests another app.
    static func openIslandUnavailableLine(keyCode: UInt32 = HotKey.keyCode, modifiers: UInt32 = HotKey.modifiers) -> String {
        "\(hotKeyAccessibilityLabel(keyCode: keyCode, modifiers: modifiers)) is unavailable. Another app may be using it."
    }

    /// What VoiceOver reads for the caps: `Control Option B`.
    static func hotKeyAccessibilityLabel(keyCode: UInt32 = HotKey.keyCode, modifiers: UInt32 = HotKey.modifiers) -> String {
        (modifierGlyphs(modifiers).map(\.name) + [keyName(keyCode)]).joined(separator: " ")
    }

    private static func modifierGlyphs(_ modifiers: UInt32) -> [(glyph: String, name: String)] {
        let all: [(flag: Int, glyph: String, name: String)] = [
            (controlKey, "⌃", "Control"), (optionKey, "⌥", "Option"),
            (shiftKey, "⇧", "Shift"), (cmdKey, "⌘", "Command"),
        ]
        return all.filter { modifiers & UInt32($0.flag) != 0 }.map { ($0.glyph, $0.name) }
    }

    /// ANSI letter keys by virtual key code; anything else reads as `?`.
    private static let letters: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z",
    ]

    private static func keyName(_ keyCode: UInt32) -> String { letters[Int(keyCode)] ?? "?" }
}

// MARK: - Demo states

extension SystemSettingsState {
    private static let claudeFull = HookState.counted(13, of: 13)
    private static let installed = HookState(condition: .installed)
    private static let notInstalled = HookState(condition: .notInstalled)

    /// Claude and Codex installed and fine; Antigravity, which is switched on by choice, not installed.
    static let healthy = SystemSettingsState(
        hooks: [.claude: claudeFull, .codex: installed, .agy: notInstalled], githubCLIFound: true)
    /// All three agents installed and fine.
    static let allInstalled = SystemSettingsState(
        hooks: [.claude: claudeFull, .codex: installed, .agy: installed], githubCLIFound: true)
    /// Claude fine, Codex installed but not trusted.
    static let codexUntrusted = SystemSettingsState(
        hooks: [.claude: claudeFull, .codex: HookState(condition: .untrusted), .agy: notInstalled])
    /// Claude with 9 of 13 events, Codex fine.
    static let claudePartial = SystemSettingsState(
        hooks: [.claude: .counted(9, of: 13), .codex: installed, .agy: notInstalled])
    /// No agent installed.
    static let nothingInstalled = SystemSettingsState(
        hooks: [.claude: .counted(0, of: 13), .codex: notInstalled, .agy: notInstalled])
    /// Nothing has answered yet.
    static let checking = SystemSettingsState(hooks: [.claude: HookState(), .codex: HookState(), .agy: HookState()])
    /// Claude's install is running.
    static let running = SystemSettingsState(
        hooks: [.claude: .counted(0, of: 13), .codex: installed, .agy: notInstalled], running: [.claude: .installing])
    /// Claude's and Codex's hooks are in 0.1.0's form: working, with an Update on each.
    static let outdated = SystemSettingsState(
        hooks: [.claude: HookState(condition: .installed, events: .init(count: 13, total: 13), lastCount: 13, outdated: true),
                .codex: HookState(condition: .installed, outdated: true), .agy: notInstalled])
    /// Claude's last update failed on a full install, so its switch stays on.
    static let failed = SystemSettingsState(
        hooks: [.claude: HookState(condition: .failed(.update), lastCount: 13), .codex: installed, .agy: notInstalled])

    /// The hooks as `base` has them (Claude and Codex fine unless said), with the Allow and Deny switches as given.
    static func approval(base: SystemSettingsState = .healthy, on: Set<AgentID> = [], running: Set<AgentID> = [],
                         syncing: Set<AgentID> = [], failed: Set<AgentID> = [],
                         untrusted: Set<AgentID> = []) -> SystemSettingsState {
        var state = base
        state.localApproval = LocalApprovalState(on: on, running: running, syncing: syncing, failed: failed,
                                                 untrusted: untrusted)
        return state
    }
}

extension SystemSettingsState {
    /// A release build, which has an updater, in the given phase. The installed version is 0.3.0.
    static func release(_ phase: UpdatePhase, version: String = "0.3.0", build: String = "3",
                        automaticChecks: Bool = true, recovery: RecoveryPhase = .unavailable) -> SystemSettingsState {
        var state = SystemSettingsState.healthy
        state.version = version
        state.build = build
        state.update = phase
        state.recovery = recovery
        state.updateChecksAutomatically = automaticChecks
        return state
    }
}

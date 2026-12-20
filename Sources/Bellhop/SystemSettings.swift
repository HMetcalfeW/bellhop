import BellhopSupport
import Carbon.HIToolbox
import Foundation

// The state and the words behind the settings menu's Hooks, General and About pages and the root's
// rows. Pure values and functions: nothing here reads a file, runs a command or draws.

// MARK: - Agents and their hook status

/// The agents whose hooks Bellhop installs. The raw value is the harness name `AgentIcon` uses.
enum HookAgent: String, CaseIterable, Equatable, Hashable {
    case claude, codex, agy

    /// The agents the first-run guide offers. Antigravity is switched on from Settings → Hooks only.
    static let guided: [HookAgent] = [.claude, .codex]

    var descriptor: AgentDescriptor {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .agy: .agy
        }
    }

    var name: String { descriptor.name }
}

/// A hook command in flight for one agent.
enum HookCommand: Equatable {
    case installing, removing

    var statusText: String { self == .installing ? "Installing…" : "Removing…" }
}

/// Why a Claude hook command counts as failed.
enum ClaudeFailure: Equatable {
    /// `status` printed something that is not a status line.
    case read
    /// `install` or `uninstall` exited non-zero.
    case update
}

/// What `bellhop-hook status` said about Claude Code's `~/.claude/settings.json`.
enum ClaudeHookStatus: Equatable {
    /// Not asked yet, or the answer has not arrived.
    case unknown
    /// `count` of `total` events carry Bellhop's hook.
    case installed(count: Int, total: Int)
    /// A command failed. `last` is the count read before it, so the switch can stay as it was.
    case failed(ClaudeFailure, last: Int?)

    /// Parses `Bellhop hooks: n/m events installed`. The exit code is deliberately ignored when
    /// the line parses: `status` exits 1 for "some but not all", which is a count, not a failure.
    /// Output that does not parse (including the installer's `Could not parse ...settings.json`)
    /// is a read failure; `previous` supplies the count to carry.
    init(output: String, exitCode: Int32, previous: ClaudeHookStatus = .unknown) {
        guard let (count, total) = Self.count(in: output) else {
            self = .failed(.read, last: previous.lastCount)
            return
        }
        self = .installed(count: count, total: total)
    }

    /// Whether `status` said the entries are in the bare form 0.1.0 wrote: they count as installed
    /// (the line above reads 13/13) and still work, but would break if Bellhop were deleted. A line
    /// of its own, so nothing that reads the count changes.
    static func isOutdated(output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Bellhop hooks: outdated") }
    }

    /// The status after an install or uninstall exited non-zero, keeping what was last read.
    func afterUpdateFailure() -> ClaudeHookStatus { .failed(.update, last: lastCount) }

    /// The count last read, through a failure.
    var lastCount: Int? {
        switch self {
        case .installed(let count, _): count
        case .failed(_, let last): last
        case .unknown: nil
        }
    }

    private static let prefix = "Bellhop hooks: "
    private static let suffix = " events installed"

    private static func count(in output: String) -> (Int, Int)? {
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix(prefix), text.hasSuffix(suffix) else { continue }
            let fraction = text.dropFirst(prefix.count).dropLast(suffix.count)
            let parts = fraction.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let n = digits(parts[0]), let of = digits(parts[1]), of > 0, n <= of else { return nil }
            return (n, of)
        }
        return nil
    }

    private static func digits(_ text: Substring) -> Int? {
        text.isEmpty || !text.allSatisfy({ $0 >= "0" && $0 <= "9" }) ? nil : Int(text)
    }

    /// Every event is installed.
    var isComplete: Bool {
        if case .installed(let count, let total) = self { return count >= total }
        return false
    }

    /// Some but not all events are installed.
    var isPartial: Bool {
        if case .installed(let count, let total) = self { return count > 0 && count < total }
        return false
    }

    /// At least one event is installed.
    var hasAny: Bool {
        if case .installed(let count, _) = self { return count > 0 }
        return false
    }
}

// MARK: - State

/// Everything the Hooks, General and About pages and the root need to say what they say.
struct SystemSettingsState: Equatable {
    var claude: ClaudeHookStatus = .unknown
    var codex: CodexHookState = .unknown
    var agy: AgyHookState = .unknown
    /// The agents with a command running, and which. Normally at most one.
    var running: [HookAgent: HookCommand] = [:]
    var soundsOn = true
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
    /// The hooks are in 0.1.0's bare form: Connected and working, with an optional Update (never a
    /// Repair). Only meaningful while the agent reads as complete.
    var claudeOutdated = false
    var codexOutdated = false
    /// What Claude Code's `~/.claude/settings.json` holds for the status line, as last read. Nil until
    /// the first answer. The switch is on only while Bellhop's own status line is installed.
    var claudeUsage: TaskUsage.ClaudeStatus?
    var showClaudeCost = false
    /// An install or a removal is running; the switch waits for it.
    var claudeUsageBusy = false
    /// Why the last switch did not take, shown under the Usage group until the next try.
    var claudeUsageError: String?
    /// The Allow and Deny switches under the hook rows.
    var localApproval = LocalApprovalState()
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
    /// The Check Automatically switch, as the updater holds it.
    var updateChecksAutomatically = true

    /// What the pull-request row shows: the preference, and gh to carry it out.
    var pullRequestsOn: Bool { showPullRequests && githubCLIFound }

    var claudeUsageOn: Bool { claudeUsage == .installed }

    var canToggleClaudeCost: Bool { claudeUsageOn && !claudeUsageBusy }

    var agyUsageOn: Bool { agyUsage == .installed }

    /// The Antigravity row shows once its status is known and there is something to switch: its hooks are
    /// on, or Bellhop's status line is still installed, so turning the hooks off never strands that line.
    var showsAgyUsage: Bool { agyUsage != nil && (agy == .installed || agyUsageOn) }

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

    func command(for agent: HookAgent) -> HookCommand? { running[agent] }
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
    case sounds, phone, hooks, agents, smart, general, appearance, about
}

struct RootRow: Equatable {
    var kind: RootRowKind
    var title: String
    var symbol: String
    var tile: SettingsTileKind
    var value: String?
    var dot: StatusDot?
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
    /// False while the status is unknown or a command runs: drawn at 40 % and not a target.
    var switchEnabled: Bool
    var offersRepair: Bool
    /// Outdated but working: the quiet "Update" button, in the place Repair takes.
    var offersUpdate = false
    var detail: String? = nil
}

/// A paragraph under the Allow and Deny group, and how many lines it takes at the page's width,
/// which the page's height is built from.
struct ApprovalFooter: Equatable {
    var text: String
    var lines: Int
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
    static let license = "MIT"
    /// The repository's releases page, a compile-time constant like `repositoryURL`: About's Release
    /// Notes row opens this and never a URL from an appcast.
    static let releasesURL = URL(string: repositoryURL.absoluteString + "/releases")!
}

/// About's first Updates row and the line under the group, for one phase.
struct UpdateRow: Equatable {
    var title: String
    var value: String?
    /// False while a step runs: the row is drawn at 40 % and is not a target.
    var isTarget: Bool
    var footnote: String
    /// A failure's sentence is drawn in secondary grey, every other footnote in tertiary.
    var level: HookStatusLevel
}

// MARK: - Rows and copy

enum SystemRows {
    static let usageFootnote = "Estimated session cost requires Show Claude usage, which installs Bellhop’s status line."
    static let claudeCostFootnote = "Claude’s session estimate can differ from your bill."
    /// Antigravity's status line is known to run in a session that starts after the switch; whether a running
    /// session picks it up is untested, and a payload without quota never produces a reading. So the line says when
    /// usage is read, never that numbers will appear.
    static let usageFootnoteWithAgy = "Estimated session cost requires Show Claude usage. "
        + "Bellhop adds each agent’s status line when switched on. Antigravity usage is read when a new session starts."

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
        return [
            RootRow(kind: .sounds, title: "Sounds", symbol: "speaker.wave.2.fill", tile: .sounds,
                    value: state.soundsOn ? "On" : "Off", dot: nil),
            RootRow(kind: .phone, title: "Phone", symbol: "iphone", tile: .phone, value: phoneValue, dot: nil),
            RootRow(kind: .hooks, title: agentConnectionsTitle, symbol: "link", tile: .hooks,
                    value: hooks.text, dot: hooks.dot),
            RootRow(kind: .agents, title: "Agent defaults", symbol: "slider.horizontal.3", tile: .agents,
                    value: agentsValue.isEmpty ? "Models & permissions" : agentsValue, dot: agentsValue.isEmpty ? nil : .amber),
            RootRow(kind: .smart, title: "Smart Titles", symbol: "textformat", tile: .smart,
                    value: smart.text, dot: smartDot(smart.tone)),
            RootRow(kind: .general, title: "General", symbol: "gearshape.fill", tile: .neutral,
                    value: nil, dot: nil),
            RootRow(kind: .appearance, title: "Appearance", symbol: "circle.lefthalf.filled", tile: .neutral,
                    value: palette.title, dot: nil),
            RootRow(kind: .about, title: "About", symbol: "info", tile: .neutral,
                    value: state.version, dot: nil),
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

    /// First match wins. `trustUnknown` counts as installed and fine here.
    static func hooksSummary(_ state: SystemSettingsState) -> HooksSummary {
        let failed = failedAgents(state)
        if !failed.isEmpty {
            let text = failed.count == 1 ? "\(failed[0].name) failed" : "\(failed.count) failed"
            return HooksSummary(text: text, dot: .red)
        }
        if state.codex == .needsReload {
            return HooksSummary(text: "Restart Codex", dot: .amber)
        }
        let repair = repairAgents(state)
        if !repair.isEmpty {
            let text = repair.count == 1 ? "\(repair[0].name) needs repair" : "\(repair.count) need repair"
            return HooksSummary(text: text, dot: .amber)
        }
        if state.claude == .unknown || state.codex == .unknown || state.agy == .unknown {
            return HooksSummary(text: "Checking…", dot: nil)
        }
        let installed = installedAgents(state)
        if installed.isEmpty {
            return HooksSummary(text: "Not installed", dot: .amber)
        }
        // Three names overflow the row.
        if installed.count == HookAgent.allCases.count {
            return HooksSummary(text: "\(installed.count) agents", dot: nil)
        }
        return HooksSummary(text: installed.map(\.name).joined(separator: ", "), dot: nil)
    }

    private static func failedAgents(_ state: SystemSettingsState) -> [HookAgent] {
        var agents: [HookAgent] = []
        if case .failed = state.claude { agents.append(.claude) }
        if state.codex == .error { agents.append(.codex) }
        if state.agy == .error || state.agy == .nameTaken { agents.append(.agy) }
        return agents
    }

    private static func repairAgents(_ state: SystemSettingsState) -> [HookAgent] {
        var agents: [HookAgent] = []
        if state.claude.isPartial { agents.append(.claude) }
        if state.codex == .untrusted { agents.append(.codex) }
        if state.agy == .partial { agents.append(.agy) }
        return agents
    }

    private static func installedAgents(_ state: SystemSettingsState) -> [HookAgent] {
        var agents: [HookAgent] = []
        if state.claude.isComplete { agents.append(.claude) }
        if state.codex.installed { agents.append(.codex) }
        if state.agy == .installed { agents.append(.agy) }
        return agents
    }

    // MARK: Hooks page

    static let agentConnectionsTitle = "Agent connections"

    static func connectionRow(agent: HookAgent, _ state: SystemSettingsState, received: Bool) -> HookRowModel {
        var row = hookRow(agent: agent, state)
        if let activity = hookActivity(agent: agent, state, received: received) {
            if row.level == .secondary {
                row.detail = activity
            } else {
                row.detail = row.status
                row.status = activity
                row.level = .secondary
            }
        } else if agent == .claude, state.claude.isPartial, state.command(for: agent) == nil {
            row.detail = row.status
            row.status = "Some hooks are missing"
        }
        return row
    }

    /// A running command wins over the status it will replace. While an approval change rewrites the
    /// agent's config the row keeps its words and waits: dimmed, with no Repair or Update.
    static func hookRow(agent: HookAgent, _ state: SystemSettingsState) -> HookRowModel {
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

    private static func settledHookRow(agent: HookAgent, _ state: SystemSettingsState) -> HookRowModel {
        switch agent {
        case .claude:
            let row = claudeRow(state.claude)
            return state.claudeOutdated && state.claude.isComplete ? outdatedRow(row) : row
        case .codex:
            let row = codexRow(state.codex)
            return state.codexOutdated && state.codex == .active ? outdatedRow(row) : row
        case .agy:
            return agyRow(state.agy)
        }
    }

    /// The row of hooks that work in 0.1.0's form: still on, with a quiet line and an Update button.
    private static func outdatedRow(_ row: HookRowModel) -> HookRowModel {
        var row = row
        row.status = outdatedStatus
        row.level = .secondary
        row.offersUpdate = true
        return row
    }

    static let outdatedStatus = "Update available: protects against a deleted Bellhop"

    static func hookActivity(agent: HookAgent, _ state: SystemSettingsState, received: Bool) -> String? {
        guard state.command(for: agent) == nil else { return nil }
        switch agent {
        case .claude:
            guard state.claude.isComplete else { return nil }
        case .codex:
            guard state.codex == .active else { return nil }
        case .agy:
            guard state.agy == .installed else { return nil }
        }
        return received ? "Receiving events" : "Start or restart \(agent.name) to send the first event."
    }

    private static func claudeRow(_ status: ClaudeHookStatus) -> HookRowModel {
        switch status {
        case .unknown:
            return checkingRow
        case .failed(let kind, let last):
            return HookRowModel(status: kind == .read ? "Couldn’t read settings.json" : "Couldn’t update settings.json",
                                dot: .red, level: .secondary,
                                switchOn: (last ?? 0) > 0, switchEnabled: true, offersRepair: true)
        case .installed(let count, let total):
            if count <= 0 { return notInstalledRow }
            if count >= total {
                return HookRowModel(status: "\(total) of \(total) events", dot: nil, level: .tertiary,
                                    switchOn: true, switchEnabled: true, offersRepair: false)
            }
            return HookRowModel(status: "\(count) of \(total) events", dot: .amber, level: .secondary,
                                switchOn: true, switchEnabled: true, offersRepair: true)
        }
    }

    private static func codexRow(_ state: CodexHookState) -> HookRowModel {
        switch state {
        case .unknown:
            return checkingRow
        case .notInstalled:
            return notInstalledRow
        case .active:
            return HookRowModel(status: "Trusted", dot: nil, level: .tertiary,
                                switchOn: true, switchEnabled: true, offersRepair: false)
        case .untrusted:
            return HookRowModel(status: "Not trusted", dot: .amber, level: .secondary,
                                switchOn: true, switchEnabled: true, offersRepair: true)
        case .needsReload:
            return HookRowModel(status: "Restart Codex to load hooks", dot: .amber, level: .secondary,
                                switchOn: true, switchEnabled: true, offersRepair: false)
        case .trustUnknown:
            return HookRowModel(status: "Installed · trust not confirmed", dot: nil, level: .tertiary,
                                switchOn: true, switchEnabled: true, offersRepair: true)
        case .error:
            return HookRowModel(status: "Couldn’t read hooks.json", dot: .red, level: .secondary,
                                switchOn: false, switchEnabled: true, offersRepair: true)
        }
    }

    private static func agyRow(_ state: AgyHookState) -> HookRowModel {
        switch state {
        case .unknown:
            return checkingRow
        case .notInstalled:
            return notInstalledRow
        case .installed:
            return HookRowModel(status: "Installed", dot: nil, level: .tertiary,
                                switchOn: true, switchEnabled: true, offersRepair: false)
        case .partial:
            return HookRowModel(status: "Needs repair", dot: .amber, level: .secondary,
                                switchOn: true, switchEnabled: true, offersRepair: true)
        case .error:
            return HookRowModel(status: "Couldn’t read hooks.json", dot: .red, level: .secondary,
                                switchOn: false, switchEnabled: true, offersRepair: true)
        case .nameTaken:
            // Repair rewrites Bellhop's own entry; it cannot free a name that is somebody else's.
            return HookRowModel(status: "Another hook is already named bellhop", dot: .red, level: .secondary,
                                switchOn: false, switchEnabled: true, offersRepair: false)
        }
    }

    private static let checkingRow = HookRowModel(
        status: "Checking…", dot: nil, level: .tertiary, switchOn: false, switchEnabled: false, offersRepair: false)

    private static let notInstalledRow = HookRowModel(
        status: "Not installed", dot: nil, level: .tertiary, switchOn: false, switchEnabled: true, offersRepair: false)

    static func turnOffPrompt(agent: HookAgent) -> TurnOffPrompt {
        TurnOffPrompt(question: "Turn off \(agent.name) hooks?",
                      consequence: "Bellhop will stop seeing \(agent.descriptor.shortName) sessions.")
    }

    // MARK: Allow and Deny in Bellhop

    static let approvalHeader = "Allow and Deny in Bellhop"
    static let approvalFooter = "Bellhop shows the whole request and waits for your click. It never answers for you and never remembers an answer. Requests you don’t answer here stay in the terminal."
    static let approvalAppliesFooter = "Applies to sessions started from now on. Restart the ones already open."
    static let approvalCodexFooter = "While a request waits here, Codex hides its own prompt for up to 2 minutes. Click Answer in Terminal to bring it back."

    /// The footer lines under the group, top to bottom: the standing promise, then what the
    /// switches that are on add to it.
    static func approvalFooters(_ state: SystemSettingsState) -> [ApprovalFooter] {
        // A switch that reads "Needs ... hooks" is not on in any way that matters, so it adds no line.
        let on = state.localApproval.on.intersection(LocalApprovalSetting.agents)
            .filter { hooksAreOn(agent: $0, state) == true }
        var footers = [ApprovalFooter(text: approvalFooter, lines: SettingsLayout.approvalFooterLines)]
        if !on.isEmpty { footers.append(ApprovalFooter(text: approvalAppliesFooter, lines: 1)) }
        if on.contains(.codex) { footers.append(ApprovalFooter(text: approvalCodexFooter, lines: 2)) }
        return footers
    }

    /// Whether the agent's hooks are on, which the approval entry rides on. Unknown while the status has not arrived.
    static func hooksAreOn(agent: HookAgent, _ state: SystemSettingsState) -> Bool? {
        switch agent {
        case .claude:
            return state.claude == .unknown ? nil : (state.claude.lastCount ?? 0) > 0
        case .codex:
            return state.codex == .unknown ? nil : state.codex.installed
        case .agy:
            return false
        }
    }

    /// One agent's row in the group. A running change wins over what it will replace, as on the hook rows.
    static func approvalRow(agent: HookAgent, _ state: SystemSettingsState) -> HookRowModel {
        let local = state.localApproval
        let on = local.on.contains(agent)
        if local.running.contains(agent) {
            return HookRowModel(status: on ? "Turning on…" : "Turning off…", dot: nil, level: .tertiary,
                                switchOn: on, switchEnabled: false, offersRepair: false)
        }
        // A hooks command is rewriting the same file: the entry waits for it and for the change that
        // follows it. A switch that is on can still be turned off, because that is only a saved
        // setting and the island must stop offering at once; the entry catches up when the command ends.
        if state.command(for: agent) != nil {
            return HookRowModel(status: "Waiting for \(agent.name) hooks…", dot: nil, level: .tertiary,
                                switchOn: on, switchEnabled: on, offersRepair: false)
        }
        switch hooksAreOn(agent: agent, state) {
        case nil:
            return checkingRow
        case false?:
            return HookRowModel(status: "Needs \(agent.name) hooks", dot: nil, level: .tertiary,
                                switchOn: false, switchEnabled: false, offersRepair: false)
        case true?:
            break
        }
        if local.failed.contains(agent) {
            return HookRowModel(status: "Couldn’t update \(agent.name)’s settings", dot: .red, level: .secondary,
                                switchOn: false, switchEnabled: true, offersRepair: false)
        }
        guard on else { return HookRowModel(status: "Off", dot: nil, level: .tertiary,
                                            switchOn: false, switchEnabled: true, offersRepair: false) }
        if local.untrusted.contains(agent) {
            return HookRowModel(status: "\(agent.name) hasn’t trusted the hook yet", dot: .amber, level: .secondary,
                                switchOn: true, switchEnabled: true, offersRepair: true)
        }
        return HookRowModel(status: "On", dot: nil, level: .tertiary,
                            switchOn: true, switchEnabled: true, offersRepair: false)
    }

    static func turnOnPrompt(agent: HookAgent) -> TurnOffPrompt {
        TurnOffPrompt(question: "Answer \(agent.name)’s permission requests in Bellhop?",
                      consequence: "Adds a hook to \(agent.name)’s settings. Nothing is ever allowed for you.",
                      confirm: "Turn On")
    }

    // MARK: About and General

    static let updateChecksFootnote = "Bellhop checks GitHub once a day."
    static let updateChecksOffFootnote = "Automatic checks are off."
    static let restartFootnote = "Bellhop closes for a moment and your sessions keep running. If you quit instead, the update installs then."

    /// The Check for Updates row for a phase, and the footnote under the group.
    static func updateRow(_ phase: UpdatePhase, automaticChecks: Bool) -> UpdateRow {
        let quiet = automaticChecks ? updateChecksFootnote : updateChecksOffFootnote
        func row(_ title: String, value: String? = nil, target: Bool, footnote: String? = nil,
                 level: HookStatusLevel = .tertiary) -> UpdateRow {
            UpdateRow(title: title, value: value, isTarget: target, footnote: footnote ?? quiet, level: level)
        }
        switch phase {
        case .idle: return row("Check for Updates", target: true)
        case .checking: return row("Checking…", target: false)
        case .upToDate: return row("Check for Updates", value: "Up to date", target: true)
        case .available(let version): return row("Update to \(version)", value: "Update", target: true)
        case .downloading(let version, let fraction):
            return row("Downloading \(version)…", value: fraction.map { "\(Int(($0 * 100).rounded()))%" }, target: false)
        case .preparing(let version): return row("Preparing \(version)…", target: false)
        case .ready(let version):
            return row("Restart to Update", value: version, target: true, footnote: restartFootnote)
        case .installing(let version):
            return row("Installing \(version)…", target: false, footnote: restartFootnote)
        case .failed(let failure):
            return row("Check for Updates", target: true, footnote: failure.sentence, level: .secondary)
        }
    }

    /// `Version 0.1.0 (1)`; without a build number, `Version 0.1.0`.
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
    /// Claude and Codex installed and fine; Antigravity, which is switched on by choice, not installed.
    static let healthy = SystemSettingsState(claude: .installed(count: 13, total: 13), codex: .active, agy: .notInstalled,
                                             githubCLIFound: true)
    /// All three agents installed and fine.
    static let allInstalled = SystemSettingsState(claude: .installed(count: 13, total: 13), codex: .active, agy: .installed,
                                                  githubCLIFound: true)
    /// Claude fine, Codex installed but not trusted.
    static let codexUntrusted = SystemSettingsState(claude: .installed(count: 13, total: 13), codex: .untrusted,
                                                    agy: .notInstalled)
    /// Claude with 9 of 13 events, Codex fine.
    static let claudePartial = SystemSettingsState(claude: .installed(count: 9, total: 13), codex: .active,
                                                   agy: .notInstalled)
    /// No agent installed.
    static let nothingInstalled = SystemSettingsState(claude: .installed(count: 0, total: 13), codex: .notInstalled,
                                                      agy: .notInstalled)
    /// Nothing has answered yet.
    static let checking = SystemSettingsState(claude: .unknown, codex: .unknown, agy: .unknown)
    /// Claude's install is running.
    static let running = SystemSettingsState(claude: .installed(count: 0, total: 13), codex: .active, agy: .notInstalled,
                                             running: [.claude: .installing])
    /// Claude's and Codex's hooks are in 0.1.0's form: working, with an Update on each.
    static let outdated = SystemSettingsState(claude: .installed(count: 13, total: 13), codex: .active, agy: .notInstalled,
                                              claudeOutdated: true, codexOutdated: true)
    /// Claude's last update failed on a full install, so its switch stays on.
    static let failed = SystemSettingsState(claude: .failed(.update, last: 13), codex: .active, agy: .notInstalled)

    /// The hooks as `base` has them (Claude and Codex fine unless said), with the Allow and Deny switches as given.
    static func approval(base: SystemSettingsState = .healthy, on: Set<HookAgent> = [], running: Set<HookAgent> = [],
                         syncing: Set<HookAgent> = [], failed: Set<HookAgent> = [],
                         untrusted: Set<HookAgent> = []) -> SystemSettingsState {
        var state = base
        state.localApproval = LocalApprovalState(on: on, running: running, syncing: syncing, failed: failed,
                                                 untrusted: untrusted)
        return state
    }
}

extension SystemSettingsState {
    /// A release build, which has an updater, in the given phase. The installed version is 0.3.0.
    static func release(_ phase: UpdatePhase, version: String = "0.3.0", build: String = "3",
                        automaticChecks: Bool = true) -> SystemSettingsState {
        var state = SystemSettingsState.healthy
        state.version = version
        state.build = build
        state.update = phase
        state.updateChecksAutomatically = automaticChecks
        return state
    }
}

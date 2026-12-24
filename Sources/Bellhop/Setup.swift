import BellhopSupport
import Foundation

// The first-run guide's model: what the island's empty state says while an agent is not connected,
// and the rules for when it shows. Pure values and functions.
// Nothing here draws, runs a command or reads a file; `AgentDetection` reads only
// through closures. The controller feeds `SetupInputs` in, and the view draws the `SetupGuide`.

// MARK: - Actions

/// What a click in the guide asks for. A target in the island's table, so `Hashable`.
enum SetupAction: Hashable {
    /// The row's button: Connect, Try Again and Repair all run the install command.
    case connect(AgentID)
    /// Opens the README's "What Connect changes".
    case openDetails
    /// Opens the README's "Nothing showing?".
    case openTroubleshooting
    /// The Open at Login switch in the connected guide.
    case toggleLogin
}

/// Why an install did not take, read from its output.
enum ConnectFailure: Equatable {
    /// `Could not parse ...`: the file is not valid JSON, so the installer left it alone.
    case invalidFile
    /// `Could not write ...` or `Could not back up ...`.
    case notWritable
    /// Anything else, including no output at all (a crash, the binary missing).
    case other

    init(output: String) {
        if output.contains("Could not parse") {
            self = .invalidFile
        } else if output.contains("Could not write") || output.contains("Could not back up") {
            self = .notWritable
        } else {
            self = .other
        }
    }
}

// MARK: - Shared hook state and inputs

/// The controller's one copy of the hook state. Settings → Hooks, the right-click menu and the
/// guide all read it, and one function changes it.
struct SharedHooks: Equatable {
    var states: [AgentID: HookState] = [:]
    /// The command running for each agent.
    var running: [AgentID: HookCommand] = [:]
}

/// Whether each agent's file mentions `bellhop-hook`: the free check, no process started.
struct HookPresence: Equatable {
    var claude = false
    var codex = false

    func contains(_ agent: AgentID) -> Bool {
        switch agent {
        case .claude: claude
        case .codex: codex
        default: false
        }
    }
}

/// The Open at Login switch as the guide shows it: what the login item is now, and why the last change failed.
struct SetupLogin: Equatable {
    var on = false
    var error: String?
}

/// Everything the guide's words depend on.
struct SetupInputs: Equatable {
    /// `bellhop-hook` has 13 events; the count the free check stands in for when nothing is installed.
    static let eventTotal = 13
    static let claudePath = "~/.claude/settings.json"
    static let defaultCodexPath = "~/.codex/hooks.json"
    static let agyPath = "~/.gemini/config/hooks.json"

    var agents = SetupGuide.roster()

    var hooks: [AgentID: HookState] = [:]
    var running: [AgentID: HookCommand] = [:]
    /// The agents detection found on this Mac. A hint, never a gate.
    var found: Set<AgentID> = []
    /// The user has seen a session, or had hooks when Bellhop first launched.
    var setupDone = false
    /// `CodexHooks.defaultHooksURL()` with the home directory written as `~`.
    var codexPath = SetupInputs.defaultCodexPath
    /// The agents that have sent a live hook event since they were last connected.
    var received: Set<AgentID> = []
    /// The Open at Login row; nil leaves it out (it shows only once an agent is connected).
    var login: SetupLogin?

    func hook(_ agent: AgentID) -> HookState { hooks[agent] ?? HookState() }

    /// A settled install is complete, including trusted Codex hooks waiting for a restart.
    static func connected(_ hook: HookState, for agent: AgentID) -> Bool {
        hook.condition == .installed || (agent == .codex && hook.condition == .needsReload)
    }

    /// `url` with the home directory written as `~`, so `CODEX_HOME` shows as the user set it.
    static func displayPath(_ url: URL, home: URL) -> String {
        let path = url.standardizedFileURL.path
        let root = home.standardizedFileURL.path
        guard path == root || path.hasPrefix(root + "/") else { return path }
        return "~" + path.dropFirst(root.count)
    }
}

// MARK: - Layout

enum SetupLayout {
    static let lead: CGFloat = 28
    static let row: CGFloat = 48
    static let footer: CGFloat = 24

    static func height(rows: Int) -> CGFloat { lead + CGFloat(rows) * row + footer }
}

// MARK: - The guide

/// A run of the lead's text; `mono` draws it in the mono face.
struct SetupPiece: Equatable {
    var text: String
    var mono = false
}

enum SetupButtonStyle: Equatable {
    /// The white button, for an agent that was found or a retry.
    case primary
    /// The grey button: an undetected agent, or Repair.
    case group
}

enum SetupButtonKind: Equatable {
    case connect, tryAgain, repair

    var label: String {
        switch self {
        case .connect: "Connect"
        case .tryAgain: "Try Again"
        case .repair: "Repair"
        }
    }
}

enum SetupControl: Equatable {
    case none
    /// `live` is false while a command runs: the button stays at 40 % and is not a target.
    case button(SetupButtonKind, SetupButtonStyle, live: Bool)
    /// A check and "Connected".
    case connected
}

struct SetupRow: Equatable {
    var agent: AgentID
    var name: String
    var status: String
    var dot: StatusDot?
    var level: HookStatusLevel
    var control: SetupControl

    /// The target the row's button registers, nil when it has no live button.
    var action: SetupAction? {
        if case .button(_, _, true) = control { .connect(agent) } else { nil }
    }

    var isConnecting: Bool {
        if case .button(_, _, false) = control { true } else { false }
    }

    /// Something to fix. A Codex that only needs a restart is connected, so its amber dot is not one.
    var isProblem: Bool { dot != nil && control != .connected }

    /// What VoiceOver reads for the button: "Connect Claude Code", "Try again, Codex", "Connecting Codex".
    var controlLabel: String? {
        guard case .button(let kind, _, _) = control else { return nil }
        if isConnecting { return "Connecting \(name)" }
        return kind == .tryAgain ? "Try again, \(name)" : "\(kind.label) \(name)"
    }

    var buttonAccess: SetupButtonAccess? {
        guard case .button(_, _, let live) = control, let label = controlLabel else { return nil }
        return SetupButtonAccess(label: label, live: live, connecting: isConnecting)
    }
}

/// How the row's button meets accessibility. While its command runs it stays in the tree, disabled, so
/// VoiceOver is not dropped from the button just pressed.
struct SetupButtonAccess: Equatable {
    var label: String
    var enabled: Bool
    var hidden: Bool

    init(label: String, live: Bool, connecting: Bool) {
        self.label = label
        enabled = live
        hidden = !live && !connecting
    }
}

struct SetupLink: Equatable {
    var label: String
    var action: SetupAction
}

enum SetupState: Equatable {
    case notConnected, connecting, connectedWaiting, failed
}

struct SetupLoginRow: Equatable {
    var on: Bool
    var status: String
    /// Red when the login item could not be changed.
    var dot: StatusDot?

    static let name = "Open at Login"
}

struct SetupGuide: Equatable {
    /// "Welcome to Bellhop" until setup is done; then nil, and the header reads as it always did.
    var header: String?
    var lead: [SetupPiece]
    var rows: [SetupRow]
    var footer: String
    /// The footer says what to try: secondary, not tertiary.
    var footerIsProblem: Bool
    var link: SetupLink
    var state: SetupState
    /// Open at Login, under the agents once one is connected.
    var login: SetupLoginRow?
    private let connectedCount: Int

    static let welcome = "Welcome to Bellhop"

    static func roster(in descriptors: [AgentDescriptor] = AgentDescriptor.all,
                       driven: (AgentID) -> Bool = { _ in true }) -> [AgentDescriptor] {
        AgentMenu.listings(.hookInstall, in: descriptors) { HookWords.all[$0] != nil && driven($0) }
            .filter(\.isAvailable).map(\.descriptor)
    }

    init(_ inputs: SetupInputs) {
        let connected = inputs.agents.filter {
            inputs.running[$0.id] == nil && SetupInputs.connected(inputs.hook($0.id), for: $0.id)
        }
        connectedCount = connected.count
        header = inputs.setupDone ? nil : Self.welcome
        lead = Self.lead(inputs, connected: connected)
        rows = inputs.agents.map { Self.row($0, inputs) }
        let footer = Self.footer(inputs, connected: !connected.isEmpty)
        self.footer = footer.text
        footerIsProblem = footer.problem
        link = footer.link
        if inputs.agents.contains(where: { inputs.running[$0.id] != nil }) {
            state = .connecting
        } else if footer.problem {
            state = .failed
        } else {
            state = connected.isEmpty ? .notConnected : .connectedWaiting
        }
        login = connected.isEmpty ? nil : inputs.login.map(Self.loginRow)
    }

    var height: CGFloat { SetupLayout.height(rows: rows.count + (login == nil ? 0 : 1)) }

    var leadText: String { lead.map(\.text).joined() }

    var accessibleLeadText: String {
        switch connectedCount {
        case 0: return leadText
        case 1: return "Connected. \(leadText)"
        default: return "\(connectedCount) agents connected. \(leadText)"
        }
    }

    /// The live buttons, top to bottom: the keyboard's order.
    var liveTargets: [IslandTarget] {
        rows.compactMap(\.action).map { .setup($0) } + (login == nil ? [] : [.setup(.toggleLogin)])
    }

    private static func loginRow(_ login: SetupLogin) -> SetupLoginRow {
        if let error = login.error { return SetupLoginRow(on: login.on, status: error, dot: .red) }
        return SetupLoginRow(on: login.on,
                             status: login.on ? "Bellhop opens when you log in" : "Bellhop won’t open after a restart",
                             dot: nil)
    }

    // MARK: Lead

    private static func lead(_ i: SetupInputs, connected: [AgentDescriptor]) -> [SetupPiece] {
        if connected.count > 1 {
            let reload = connected.contains { $0.id == .codex } && i.hook(.codex).condition == .needsReload
            return [.init(text: reload ? "Start a new session, or restart Codex."
                                       : "Start a new session to see it here.")]
        }
        if let agent = connected.first {
            if agent.id == .codex {
                return [.init(text: i.hook(.codex).condition == .needsReload
                              ? "Restart Codex to see its sessions here."
                              : "Start a new Codex session to see it here.")]
            }
            return [.init(text: "Start a new "), .init(text: agent.id.rawValue, mono: true),
                    .init(text: " session to see it here.")]
        }
        if i.agents.contains(where: { i.hook($0.id).condition == .unknown && i.running[$0.id] == nil }) {
            return [.init(text: "Checking agent connections…")]
        }
        if i.setupDone {
            if i.agents.contains(where: { i.running[$0.id] == nil && i.hook($0.id).condition == .failed(.read) }) {
                return [.init(text: "Couldn’t verify agent connections.")]
            }
            return [.init(text: "No agent is connected. Connect one to see its sessions here.")]
        }
        let found = i.agents.filter { i.found.contains($0.id) }
        if found.count > 1 { return [.init(text: "Connect the agents you use on this Mac.")] }
        if let agent = found.first { return [.init(text: "Found \(agent.name) on this Mac.")] }
        return [.init(text: "Install an agent, then connect it here.")]
    }

    // MARK: Rows

    private static func row(_ agent: AgentDescriptor, _ i: SetupInputs) -> SetupRow {
        let style: SetupButtonStyle = i.found.contains(agent.id) ? .primary : .group
        let path = configPath(agent.id, i)
        func make(_ status: String, _ control: SetupControl, dot: StatusDot? = nil) -> SetupRow {
            SetupRow(agent: agent.id, name: agent.name, status: status, dot: dot,
                     level: dot == nil ? .tertiary : .secondary, control: control)
        }
        if let command = i.running[agent.id] {
            switch command {
            case .installing: return make("Connecting…", .button(.connect, style, live: false))
            case .removing: return make("Disconnecting…", .none)
            }
        }
        switch i.hook(agent.id).condition {
        case .unknown:
            return make("Checking…", .none)
        case .notInstalled:
            let adds: String
            switch agent.id {
            case .agy: adds = "Adds the “bellhop” hook to \(path)"
            case .codex: adds = "Adds Bellhop’s hooks to \(path) and has Codex trust them"
            default: adds = "Adds Bellhop’s hooks to \(path)"
            }
            return make(style == .primary ? adds : "Not found on this Mac", .button(.connect, style, live: true))
        case .installed:
            return make(i.received.contains(agent.id) ? "Receiving events" : "Waiting for the first event…", .connected)
        case .partial:
            let status = agent.id == .agy ? "The “bellhop” hook needs repair" : "Some hooks are missing"
            return make(status, .button(.repair, .group, live: true), dot: .amber)
        case .needsReload:
            return make("Restart Codex to load the hooks", .connected, dot: .amber)
        case .trustUnknown:
            return make("Couldn’t confirm Codex trusts the hooks", .button(.tryAgain, .primary, live: true), dot: .amber)
        case .untrusted:
            return make("Codex hasn’t trusted the hooks yet", .button(.tryAgain, .primary, live: true), dot: .amber)
        case .failed(let kind):
            let verb: String
            switch agent.id {
            case .codex, .agy: verb = "read or write"
            default: verb = kind == .read ? "read" : "update"
            }
            return make("Couldn’t \(verb) \(path)", .button(.tryAgain, .primary, live: true), dot: .red)
        case .nameTaken:
            return make("Another hook is already named bellhop", .none, dot: .red)
        }
    }

    private static func configPath(_ agent: AgentID, _ i: SetupInputs) -> String {
        switch agent {
        case .claude: SetupInputs.claudePath
        case .codex: i.codexPath
        case .agy: SetupInputs.agyPath
        default: HookWords.all[agent]?.file ?? "settings"
        }
    }

    // MARK: Footer

    private static let details = SetupLink(label: "Details", action: .openDetails)
    private static let troubleshooting = SetupLink(label: "Troubleshooting", action: .openTroubleshooting)

    private static func footer(_ i: SetupInputs, connected: Bool) -> (text: String, problem: Bool, link: SetupLink) {
        for agent in i.agents.map(\.id) where i.running[agent] == nil {
            let hook = i.hook(agent)
            switch hook.condition {
            case .nameTaken:
                return ("Bellhop left the other hook untouched. See", true, troubleshooting)
            case .failed:
                return (failureAdvice(hook, agent: agent), true, troubleshooting)
            case .untrusted:
                return ("Try again. If it stays untrusted, see", true, troubleshooting)
            case .trustUnknown:
                return ("Bellhop couldn’t reach Codex to confirm trust. Try again, or see", true, troubleshooting)
            default:
                continue
            }
        }
        if connected {
            return ("Sessions that were already open won’t show until you restart them.", false, details)
        }
        return ("Bellhop saves a backup first and changes nothing else.", false, details)
    }

    private static func failureAdvice(_ hook: HookState, agent: AgentID) -> String {
        if agent == .codex || agent == .agy {
            return "Check that hooks.json is readable, writable and valid JSON."
        }
        switch hook.connectFailure ?? .other {
        case .invalidFile:
            return "The file isn’t valid JSON, so Bellhop left it untouched. Fix it, then try again."
        case .notWritable:
            return "Bellhop couldn’t write the file. Check its permissions, then try again."
        case .other:
            return "Try again. If it keeps failing, see"
        }
    }

}

// MARK: - VoiceOver

/// What VoiceOver hears on the lead, and when it is taken there. Built from one guide to the next,
/// since only the change says which row a command has just ended on.
struct SetupVoiceOver: Equatable {
    private(set) var guide: SetupGuide
    /// The rows a command has just ended on in a problem, for as long as they read the same.
    private var problems: [SetupRow] = []
    /// Goes up each time VoiceOver should move to the lead.
    private(set) var moves = 0

    init(_ guide: SetupGuide) { self.guide = guide }

    var text: String {
        problems.map { "\($0.name): \($0.status). " }.joined() + guide.accessibleLeadText
    }

    mutating func show(_ next: SetupGuide) {
        let connecting = Set(guide.rows.filter(\.isConnecting).map(\.agent))
        // Only the end of a connection moves VoiceOver. A status read that settles by itself, or a
        // command starting, rewords the lead under a user who is on some other control.
        let ended = next.rows.filter { connecting.contains($0.agent) && ($0.control == .connected || $0.isProblem) }
        if ended.isEmpty {
            problems = problems.filter(next.rows.contains)
        } else {
            problems = ended.filter(\.isProblem)
            moves += 1
        }
        guide = next
    }
}

// MARK: - When the guide shows

/// Each rule is one function, so each has its own test.
enum SetupPolicy {
    /// What `setupDone` is at launch. A stored value stands; with none, a hook already present or a
    /// session restored from the spool means this is an upgrade, which never sees the guide.
    static func doneAtFirstLaunch(stored: Bool?, hookPresent: Bool, hasSessions: Bool) -> Bool {
        stored ?? (hookPresent || hasSessions)
    }

    /// An empty session list shows the guide until setup is done, and again whenever no hook is
    /// present.
    static func showsGuide(done: Bool, hookPresent: Bool) -> Bool {
        !done || !hookPresent
    }

    /// The island opens by itself at launch only while nothing is set up and nothing is happening.
    static func opensAtLaunch(done: Bool, hookPresent: Bool, hasSessions: Bool) -> Bool {
        !done && !hookPresent && !hasSessions
    }

    /// The first session ever seen peeks once, and only when the island is collapsed.
    static func peeksFirstSession(done: Bool, collapsed: Bool) -> Bool {
        !done && collapsed
    }
}

// MARK: - Detection

/// Which agents look installed on this Mac. A hint for the buttons and the lead, never a gate.
enum AgentDetection {
    /// Claude Code: `~/.claude/` or a `claude` executable in the directories `CodexLocator` searches.
    /// Not `Marks`' icon order, which also matches the Claude desktop app and the editor extension.
    /// Codex: `CodexLocator.resolve` or its home directory (`$CODEX_HOME`, else `~/.codex`).
    /// Antigravity CLI: an `agy` executable or its CLI-specific directory.
    static func found(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        systemBinDirs: [String] = CodexLocator.systemBinDirs,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> Set<AgentID> {
        var agents: Set<AgentID> = []
        let binDirs = systemBinDirs + CodexLocator.homeBinDirs.map { home.appendingPathComponent($0).path }
        let claudeBinary = binDirs.contains { isExecutable(($0 as NSString).appendingPathComponent("claude")) }
        if claudeBinary || fileExists(home.appendingPathComponent(".claude").path) { agents.insert(.claude) }

        let custom = environment["CODEX_HOME"] ?? ""
        let codexHome = custom.isEmpty ? home.appendingPathComponent(".codex").path : custom
        let located = CodexLocator.resolve(environment: environment, home: home, systemBinDirs: systemBinDirs,
                                           isExecutable: isExecutable)
        if located != nil || fileExists(codexHome) { agents.insert(.codex) }
        let agyBinary = binDirs.contains { isExecutable(($0 as NSString).appendingPathComponent("agy")) }
        if agyBinary || fileExists(home.appendingPathComponent(".gemini/antigravity-cli").path) { agents.insert(.agy) }
        return agents
    }
}

// MARK: - Links

/// The two README anchors the guide's links open: compile-time constants on `AboutInfo.repositoryURL`,
/// never a URL from data, so the settings allow-list is not involved.
enum SetupLinks {
    static let details = URL(string: AboutInfo.repositoryURL.absoluteString + "#what-connect-changes")!
    static let troubleshooting = URL(string: AboutInfo.repositoryURL.absoluteString + "#nothing-showing")!
}

// MARK: - The stored flag

/// Reads and writes `setupDone`. Tests replace it, so none touches `UserDefaults.standard`.
struct SetupStore {
    var load: () -> Bool?
    var save: (Bool) -> Void
    /// Whether a connection confirmed in the visible guide has already offered Open at Login.
    /// The offer happens once, so turning it off sticks.
    var loginOffered: () -> Bool = { false }
    var markLoginOffered: () -> Void = {}
}

// MARK: - Demo inputs

/// One per rendered state of the guide (the `5-setup-*` snapshots).
enum SetupDemo: String, CaseIterable {
    case notConnected = "not-connected"
    case notConnectedHover = "not-connected-hover"
    case notConnectedNoHistory = "not-connected-no-history"
    case oneFound = "one-found"
    case noneFound = "none-found"
    case checking
    case connecting
    case connected
    case connectedBoth = "connected-both"
    case connectedCodexOnly = "connected-codex-only"
    case connectedAgyOnly = "connected-agy-only"
    case agyRepair = "agy-repair"
    case agyNameConflict = "agy-name-conflict"
    case connectedLoginOff = "connected-login-off"
    case connectedLoginError = "connected-login-error"
    case codexTrustUnconfirmed = "codex-trust-unconfirmed"
    case failed
    case failedUnwritable = "failed-unwritable"
    case failedCodex = "failed-codex"
    case repairAndCodexError = "repair-codex-error"
    case returning
    case returningReadFailure = "returning-read-failure"
    case longCodexPath = "long-codex-path"

    var fileName: String { "5-setup-\(rawValue)" }

    var hover: IslandTarget? {
        self == .notConnectedHover ? .setup(.connect(.claude)) : nil
    }

    /// Whether the shot has history beside the guide.
    var hasHistory: Bool {
        switch self {
        case .notConnectedNoHistory, .noneFound: false
        default: true
        }
    }

    var inputs: SetupInputs {
        let found: Set<AgentID> = Set(SetupGuide.roster().map(\.id))
        let none = HookState.counted(0, of: SetupInputs.eventTotal)
        let full = HookState.counted(SetupInputs.eventTotal, of: SetupInputs.eventTotal)
        let codexNone = HookState(condition: .notInstalled)
        let base = SetupInputs(hooks: [.claude: none, .codex: codexNone, .agy: codexNone], found: found)
        switch self {
        case .notConnected, .notConnectedHover, .notConnectedNoHistory:
            return base
        case .oneFound:
            var inputs = base
            inputs.found = [.claude]
            return inputs
        case .noneFound:
            var inputs = base
            inputs.found = []
            return inputs
        case .checking:
            return SetupInputs(hooks: [.claude: HookState(), .codex: HookState(), .agy: HookState()], found: found)
        case .connecting:
            var inputs = base
            inputs.running = [.claude: .installing]
            return inputs
        case .connected:
            var inputs = base
            inputs.hooks[.claude] = full
            inputs.login = SetupLogin(on: true)
            return inputs
        case .connectedBoth:
            var inputs = base
            inputs.hooks[.claude] = full
            inputs.hooks[.codex] = HookState(condition: .needsReload)
            inputs.login = SetupLogin(on: true)
            return inputs
        case .connectedCodexOnly:
            var inputs = base
            inputs.hooks[.codex] = HookState(condition: .installed)
            inputs.login = SetupLogin(on: true)
            return inputs
        case .connectedAgyOnly:
            var inputs = base
            inputs.hooks[.agy] = HookState(condition: .installed)
            inputs.login = SetupLogin(on: true)
            return inputs
        case .agyRepair:
            var inputs = base
            inputs.hooks[.agy] = HookState(condition: .partial)
            return inputs
        case .agyNameConflict:
            var inputs = base
            inputs.hooks[.agy] = HookState(condition: .nameTaken)
            return inputs
        case .connectedLoginOff:
            var inputs = base
            inputs.hooks[.claude] = full
            inputs.login = SetupLogin(on: false)
            return inputs
        case .connectedLoginError:
            var inputs = base
            inputs.hooks[.claude] = full
            inputs.login = SetupLogin(on: false, error: "Couldn’t add Bellhop to Login Items")
            return inputs
        case .codexTrustUnconfirmed:
            var inputs = base
            inputs.hooks[.claude] = full
            inputs.hooks[.codex] = HookState(condition: .trustUnknown)
            inputs.login = SetupLogin(on: true)
            return inputs
        case .failed:
            var inputs = base
            inputs.hooks[.claude] = HookState(condition: .failed(.update), connectFailure: .invalidFile)
            return inputs
        case .failedUnwritable:
            var inputs = base
            inputs.hooks[.claude] = HookState(condition: .failed(.update), connectFailure: .notWritable)
            return inputs
        case .failedCodex:
            var inputs = base
            inputs.hooks[.claude] = full
            inputs.hooks[.codex] = HookState(condition: .untrusted)
            inputs.login = SetupLogin(on: true)
            return inputs
        case .repairAndCodexError:
            var inputs = base
            inputs.hooks[.claude] = .counted(9, of: SetupInputs.eventTotal)
            inputs.hooks[.codex] = HookState(condition: .failed(.read))
            return inputs
        case .returning, .returningReadFailure:
            var inputs = base
            inputs.setupDone = true
            if self == .returningReadFailure { inputs.hooks[.agy] = HookState(condition: .failed(.read)) }
            return inputs
        case .longCodexPath:
            var inputs = base
            inputs.codexPath = "~/Library/Application Support/Work Machines/codex-profiles/shared-team-profile/hooks.json"
            return inputs
        }
    }
}

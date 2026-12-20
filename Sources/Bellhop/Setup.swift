import BellhopSupport
import Foundation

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
    case rescan
    case connectPhone
    case done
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

    var any: Bool { claude || codex }
}

/// The Open at Login switch as the guide shows it: what the login item is now, and why the last change failed.
struct SetupLogin: Equatable {
    var on = false
    var error: String?
}

struct SetupReceipt: Equatable {
    let agent: AgentID
    let sessionID: String
    let time: Date
}

/// Everything the guide's words depend on.
struct SetupInputs: Equatable {
    /// `bellhop-hook` has 13 events; the count the free check stands in for when nothing is installed.
    static let eventTotal = 13
    static let claudePath = "~/.claude/settings.json"
    static let defaultCodexPath = "~/.codex/hooks.json"

    var hooks: [AgentID: HookState] = [:]
    var running: [AgentID: HookCommand] = [:]
    /// The agents detection found on this Mac. A hint, never a gate.
    var found: Set<AgentID> = []
    /// The user finished setup, or had hooks when Bellhop first launched.
    var setupDone = false
    /// `CodexHooks.defaultHooksURL()` with the home directory written as `~`.
    var codexPath = SetupInputs.defaultCodexPath
    /// The agents that have sent a live hook event since they were last connected.
    var received: Set<AgentID> = []
    /// The Open at Login row; nil leaves it out (it shows only once an agent is connected).
    var login: SetupLogin?
    var receipt: SetupReceipt?

    func hook(_ agent: AgentID) -> HookState { hooks[agent] ?? HookState() }

    /// Every event installed, by `bellhop-hook status`'s exact count. A partial install is Repair, not Connected.
    var claudeConnected: Bool { hook(.claude).condition == .installed }

    /// Installed and trusted, or trusted and waiting for a restart. Trust Bellhop could not confirm
    /// (`trustUnknown`: no Codex found, no answer), `untrusted` and a failure are not: Connected is proven.
    var codexConnected: Bool {
        switch hook(.codex).condition {
        case .installed, .needsReload: true
        case .unknown, .notInstalled, .partial, .untrusted, .trustUnknown, .failed, .nameTaken: false
        }
    }

    var anyConnected: Bool { claudeConnected || codexConnected }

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
    static let success: CGFloat = 56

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

    /// What VoiceOver reads for the button: "Connect Claude Code", "Try again, Codex".
    var controlLabel: String? {
        guard case .button(let kind, _, _) = control else { return nil }
        return kind == .tryAgain ? "Try again, \(name)" : "\(kind.label) \(name)"
    }
}

struct SetupLink: Equatable {
    var label: String
    var action: SetupAction
}

enum SetupState: Equatable {
    case notConnected, connecting, connectedWaiting, receiving, failed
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
    var receipt: SetupReceipt?
    var canRescan: Bool

    static let welcome = "Welcome to Bellhop"

    /// The agents the first-run guide offers. Antigravity is switched on from Settings → Hooks only.
    static let guided: [AgentID] = [.claude, .codex]

    init(_ inputs: SetupInputs) {
        header = inputs.setupDone ? nil : Self.welcome
        receipt = inputs.setupDone ? nil : inputs.receipt
        if receipt != nil {
            lead = []
            rows = []
            footer = ""
            footerIsProblem = false
            link = Self.details
            state = .receiving
            login = inputs.login.map(Self.loginRow)
            canRescan = false
            return
        }
        lead = Self.lead(inputs)
        rows = Self.guided.map { Self.row($0, inputs) }
        let footer = Self.footer(inputs)
        self.footer = footer.text
        footerIsProblem = footer.problem
        link = footer.link
        state = Self.state(inputs, rows: rows)
        login = inputs.anyConnected ? inputs.login.map(Self.loginRow) : nil
        canRescan = !inputs.setupDone && !inputs.anyConnected && inputs.found.isEmpty
            && inputs.hook(.claude).condition != .unknown && inputs.hook(.codex).condition != .unknown
    }

    var showsWithSessions: Bool { header != nil }

    var height: CGFloat {
        let loginHeight = login == nil ? 0 : SetupLayout.row
        if receipt != nil { return SetupLayout.success + loginHeight }
        return SetupLayout.height(rows: rows.count) + loginHeight
    }

    var leadText: String { lead.map(\.text).joined() }

    /// The live buttons, top to bottom: the keyboard's order.
    var liveTargets: [IslandTarget] {
        let loginTargets: [IslandTarget] = login == nil ? [] : [.setup(.toggleLogin)]
        if receipt != nil { return [.setup(.connectPhone), .setup(.done)] + loginTargets }
        let rescanTargets: [IslandTarget] = canRescan ? [.setup(.rescan)] : []
        return rows.compactMap(\.action).map { .setup($0) } + loginTargets + rescanTargets
    }

    private static func loginRow(_ login: SetupLogin) -> SetupLoginRow {
        if let error = login.error { return SetupLoginRow(on: login.on, status: error, dot: .red) }
        return SetupLoginRow(on: login.on,
                             status: login.on ? "Bellhop opens when you log in" : "Bellhop stays closed when you log in",
                             dot: nil)
    }

    // MARK: Lead

    private static func lead(_ i: SetupInputs) -> [SetupPiece] {
        let both = i.claudeConnected && i.codexConnected
        if both, i.hook(.codex).condition == .needsReload {
            return [.init(text: "Connected. Start a new "), .init(text: "claude", mono: true),
                    .init(text: " session, or restart Codex, and it appears here.")]
        }
        if both {
            return [.init(text: "Connected. Start a new "), .init(text: "claude", mono: true),
                    .init(text: " or Codex session and it appears here.")]
        }
        if i.claudeConnected {
            return [.init(text: "Connected. Start a new "), .init(text: "claude", mono: true),
                    .init(text: " session in a terminal and it appears here.")]
        }
        if i.codexConnected {
            return [.init(text: i.hook(.codex).condition == .needsReload
                          ? "Connected. Restart Codex and its sessions appear here."
                          : "Connected. Start a new Codex session and it appears here.")]
        }
        if i.hook(.claude).condition == .unknown || i.hook(.codex).condition == .unknown {
            return [.init(text: "Checking for Claude Code and Codex…")]
        }
        if i.setupDone {
            return [.init(text: "No agent is connected. Connect one to see its sessions here.")]
        }
        switch (i.found.contains(.claude), i.found.contains(.codex)) {
        case (true, true): return [.init(text: "Found Claude Code and Codex on this Mac. Connect the ones you use.")]
        case (true, false): return [.init(text: "Found Claude Code on this Mac. Connect it to see its sessions here.")]
        case (false, true): return [.init(text: "Found Codex on this Mac. Connect it to see its sessions here.")]
        case (false, false): return [.init(text: "No agent found on this Mac. Install Claude Code or Codex, then connect it.")]
        }
    }

    // MARK: Rows

    private static func row(_ agent: AgentID, _ i: SetupInputs) -> SetupRow {
        let style: SetupButtonStyle = i.found.contains(agent) ? .primary : .group
        if let command = i.running[agent] {
            switch command {
            case .installing:
                return make(agent, "Connecting…", .button(.connect, style, live: false))
            case .removing:
                return make(agent, "Disconnecting…", .none)
            }
        }
        switch agent {
        case .claude: return claudeRow(i, style: style)
        case .codex: return codexRow(i, style: style)
        default: return make(agent, "Connect in Settings", .none)
        }
    }

    private static func make(_ agent: AgentID, _ status: String, _ control: SetupControl,
                             dot: StatusDot? = nil) -> SetupRow {
        SetupRow(agent: agent, name: SystemRows.name(agent), status: status, dot: dot,
                 level: dot == nil ? .tertiary : .secondary, control: control)
    }

    private static func notConnected(_ agent: AgentID, _ adds: String, style: SetupButtonStyle) -> SetupRow {
        make(agent, style == .primary ? adds : "Not found on this Mac", .button(.connect, style, live: true))
    }

    private static func claudeRow(_ i: SetupInputs, style: SetupButtonStyle) -> SetupRow {
        let adds = "Adds Bellhop’s hooks to \(SetupInputs.claudePath)"
        switch i.hook(.claude).condition {
        case .failed(let kind):
            let status = kind == .read ? "Couldn’t read \(SetupInputs.claudePath)" : "Couldn’t update \(SetupInputs.claudePath)"
            return make(.claude, status, .button(.tryAgain, .primary, live: true), dot: .red)
        case .notInstalled:
            return notConnected(.claude, adds, style: style)
        case .installed:
            return make(.claude, receipt(.claude, i), .connected)
        case .partial:
            return make(.claude, "Some hooks are missing", .button(.repair, .group, live: true), dot: .amber)
        case .unknown, .untrusted, .needsReload, .trustUnknown, .nameTaken:
            return make(.claude, "Checking…", .none)
        }
    }

    /// What a connected row says: the hooks are in and trusted, and the receipt says whether an event came.
    private static func receipt(_ agent: AgentID, _ i: SetupInputs) -> String {
        i.received.contains(agent) ? "Receiving events" : "Waiting for the first event…"
    }

    private static func codexRow(_ i: SetupInputs, style: SetupButtonStyle) -> SetupRow {
        let path = i.codexPath
        switch i.hook(.codex).condition {
        case .unknown, .partial, .nameTaken:
            return make(.codex, "Checking…", .none)
        case .notInstalled:
            return notConnected(.codex, "Adds Bellhop’s hooks to \(path) and has Codex trust them", style: style)
        case .installed:
            return make(.codex, receipt(.codex, i), .connected)
        case .needsReload:
            return make(.codex, "Restart Codex to load the hooks", .connected, dot: .amber)
        case .trustUnknown:
            return make(.codex, "Couldn’t confirm Codex trusts the hooks",
                        .button(.tryAgain, .primary, live: true), dot: .amber)
        case .untrusted:
            return make(.codex, "Codex hasn’t trusted the hooks yet", .button(.tryAgain, .primary, live: true), dot: .amber)
        case .failed:
            return make(.codex, "Couldn’t update \(path)", .button(.tryAgain, .primary, live: true), dot: .red)
        }
    }

    // MARK: Footer

    private static let details = SetupLink(label: "Details", action: .openDetails)
    private static let troubleshooting = SetupLink(label: "Troubleshooting", action: .openTroubleshooting)

    private static func footer(_ i: SetupInputs) -> (text: String, problem: Bool, link: SetupLink) {
        if case .failed = i.hook(.claude).condition, i.running[.claude] == nil {
            switch i.hook(.claude).connectFailure ?? .other {
            case .invalidFile:
                return ("The file isn’t valid JSON, so Bellhop left it untouched. Fix it, then try again.", true, troubleshooting)
            case .notWritable:
                return ("Bellhop couldn’t write the file. Check its permissions, then try again.", true, troubleshooting)
            case .other:
                return ("Try again. If it keeps failing, see", true, troubleshooting)
            }
        }
        if case .failed = i.hook(.codex).condition, i.running[.codex] == nil {
            return ("Check that \(i.codexPath) is valid JSON and writable, then try again.", true, troubleshooting)
        }
        if i.hook(.codex).condition == .untrusted, i.running[.codex] == nil {
            return ("Try again. If it stays untrusted, see", true, troubleshooting)
        }
        if i.hook(.codex).condition == .trustUnknown, i.running[.codex] == nil {
            return ("Bellhop couldn’t reach Codex to confirm trust. Try again, or see", true, troubleshooting)
        }
        if i.hook(.codex).condition == .needsReload {
            return ("Restart Codex or use Developer: Reload Window in the editor.", false, details)
        }
        if i.anyConnected {
            return ("Sessions that were already open won’t show until you restart them.", false, details)
        }
        if !i.setupDone, i.found.isEmpty, i.hook(.claude).condition != .unknown, i.hook(.codex).condition != .unknown {
            return ("Rescan after installing an agent.", false, SetupLink(label: "Setup help", action: .openTroubleshooting))
        }
        return ("Connect backs up existing configuration before installing hooks.", false, details)
    }

    // MARK: State

    private static func state(_ i: SetupInputs, rows: [SetupRow]) -> SetupState {
        // Antigravity's switch lives in Settings, so its command is not the guide's to show.
        if i.running.keys.contains(where: SetupGuide.guided.contains) { return .connecting }
        let failed = rows.contains { row in
            if case .button(let kind, _, _) = row.control { return kind == .tryAgain }
            return false
        }
        if failed { return .failed }
        return i.anyConnected ? .connectedWaiting : .notConnected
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
    /// Whether Open at Login has been offered once: it is switched on the first time an agent is
    /// connected, and never again, so turning it off sticks.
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
    case connectedLoginOff = "connected-login-off"
    case connectedLoginError = "connected-login-error"
    case codexTrustUnconfirmed = "codex-trust-unconfirmed"
    case failed
    case failedUnwritable = "failed-unwritable"
    case failedCodex = "failed-codex"
    case repairAndCodexError = "repair-codex-error"
    case returning
    case longCodexPath = "long-codex-path"

    var fileName: String { "5-setup-\(rawValue)" }

    var hover: IslandTarget? {
        self == .notConnectedHover ? .setup(.connect(.claude)) : nil
    }

    /// Whether the shot has history beside the guide; the no-history shots are 213 pt tall.
    var hasHistory: Bool {
        switch self {
        case .notConnectedNoHistory, .noneFound: false
        default: true
        }
    }

    var inputs: SetupInputs {
        let both: Set<AgentID> = [.claude, .codex]
        let none = HookState.counted(0, of: SetupInputs.eventTotal)
        let full = HookState.counted(SetupInputs.eventTotal, of: SetupInputs.eventTotal)
        let codexNone = HookState(condition: .notInstalled)
        let base = SetupInputs(hooks: [.claude: none, .codex: codexNone], found: both)
        switch self {
        case .notConnected, .notConnectedHover, .notConnectedNoHistory:
            return base
        case .oneFound:
            return SetupInputs(hooks: [.claude: none, .codex: codexNone], found: [.claude])
        case .noneFound:
            return SetupInputs(hooks: [.claude: none, .codex: codexNone], found: [])
        case .checking:
            return SetupInputs(found: both)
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
        case .returning:
            var inputs = base
            inputs.setupDone = true
            return inputs
        case .longCodexPath:
            var inputs = base
            inputs.codexPath = "~/Library/Application Support/Work Machines/codex-profiles/shared-team-profile/hooks.json"
            return inputs
        }
    }
}

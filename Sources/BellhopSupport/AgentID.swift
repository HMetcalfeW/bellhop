/// Which coding agent a session, hook event or request belongs to. This is the agent's own name as
/// it travels in envelopes and relay lines, not a subagent's id: `Session.swift` and
/// `AgentSession.agentID(_:)` use "agent id" for the subagents a session spawns.
///
/// It is a struct and not an enum because the name can come from outside (an envelope, an audit
/// line) and Bellhop keeps an unknown one as it came; `descriptor` is nil for those. There is no
/// string-literal conformance on purpose, so a misspelt name cannot compile into an unknown agent.
public struct AgentID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let claude = AgentID(rawValue: "claude")
    public static let codex = AgentID(rawValue: "codex")
    public static let agy = AgentID(rawValue: "agy")

    /// Nil for an agent Bellhop does not know.
    public var descriptor: AgentDescriptor? { AgentDescriptor.all.first { $0.id == self } }

    /// What this agent supports; every feature of an unknown agent is unsupported.
    public func support(_ feature: AgentDescriptor.Feature) -> AgentDescriptor.Support {
        descriptor?.support[feature] ?? .unsupported("unknown agent")
    }

    public var description: String { rawValue }
}

/// What Bellhop knows about one agent, as data and names only. Installers, launch builders and icon
/// lookups stay in the target that owns them and switch on the identity.
public struct AgentDescriptor: Equatable, Sendable {
    public enum ProcessModel: Equatable, Sendable {
        /// Each session is its own process.
        case ownProcess
        /// Sessions run inside one long-lived process.
        case sharedHost
    }

    public enum Support: Equatable, Sendable {
        case native
        case emulated(String)
        case unsupported(String)

        public var isAvailable: Bool {
            switch self {
            case .native, .emulated: true
            case .unsupported: false
            }
        }
    }

    public enum Feature: String, CaseIterable, Sendable {
        // Hook scenarios: the rows of the conformance matrix.
        case sessionStart, prompt, shell, edit, permissionRequest, question, subagent, stop
        // App contracts.
        case hookInstall, phoneAlerts, phoneApprovals, launch, resume, harnessSettings
        // Answering a request in the island, and reading the agent's usage windows.
        case localApproval, usage

        public static let hookScenarios: [Feature] = [
            .sessionStart, .prompt, .shell, .edit, .permissionRequest, .question, .subagent, .stop,
        ]
    }

    public let id: AgentID
    /// "Claude Code", "Codex", "Antigravity CLI".
    public let name: String
    /// "Claude", "Codex", "Antigravity".
    public let shortName: String
    public let processModel: ProcessModel
    /// Nil exactly when `phoneApprovals` is unsupported.
    public let approvalTiming: DecisionWire.Timing?
    /// Every `Feature`, with no defaults: a missing one is a bug a test catches.
    public let support: [Feature: Support]

    public static let claude = AgentDescriptor(
        id: .claude, name: "Claude Code", shortName: "Claude", processModel: .ownProcess,
        approvalTiming: DecisionWire.claude,
        support: Dictionary(uniqueKeysWithValues: Feature.allCases.map { ($0, claudeSupport($0)) }))

    public static let codex = AgentDescriptor(
        id: .codex, name: "Codex", shortName: "Codex", processModel: .sharedHost,
        approvalTiming: DecisionWire.codex,
        support: Dictionary(uniqueKeysWithValues: Feature.allCases.map { ($0, codexSupport($0)) }))

    public static let agy = AgentDescriptor(
        id: .agy, name: "Antigravity CLI", shortName: "Antigravity", processModel: .ownProcess,
        approvalTiming: nil,
        support: Dictionary(uniqueKeysWithValues: Feature.allCases.map { ($0, agySupport($0)) }))

    // Each table lists every feature and has no `default`, so a new `Feature` does not compile
    // until each agent says whether it supports it.
    private static func claudeSupport(_ feature: Feature) -> Support {
        switch feature {
        case .sessionStart, .prompt, .shell, .edit, .permissionRequest, .question, .subagent, .stop,
             .hookInstall, .phoneAlerts, .phoneApprovals, .launch, .resume, .harnessSettings,
             .localApproval, .usage:
            .native
        }
    }

    private static func codexSupport(_ feature: Feature) -> Support {
        switch feature {
        case .sessionStart, .prompt, .shell, .edit, .permissionRequest, .stop,
             .hookInstall, .phoneAlerts, .phoneApprovals, .launch, .resume, .harnessSettings,
             .localApproval, .usage:
            .native
        case .question:
            .unsupported("Codex sends no question event; Bellhop shows none")
        case .subagent:
            .emulated("workers report the parent's session_id; Bellhop tells them apart by transcript path")
        }
    }

    private static func agySupport(_ feature: Feature) -> Support {
        switch feature {
        case .sessionStart, .stop, .hookInstall, .usage:
            .native
        case .prompt:
            .emulated("PreInvocation with invocationNum 0 is the user's prompt")
        case .shell:
            .emulated("run_command is shown as Bash once it finishes (PostToolUse); no running-tool line or approval-wait state is shown")
        case .edit:
            .unsupported("edit tools are undocumented; they show under their native name")
        case .permissionRequest:
            .unsupported("agy sends no event while it waits for approval")
        case .question:
            .unsupported("agy has no question event")
        case .subagent:
            .unsupported("a subagent conversation sends its own events with the parent as rootConversationId; they are dropped so only the parent gets a row")
        case .phoneAlerts, .launch, .resume, .harnessSettings:
            .unsupported("not offered for Antigravity yet")
        case .phoneApprovals:
            .unsupported("comes with notch approvals")
        case .localApproval:
            .unsupported("Antigravity sends no event while it waits for approval")
        }
    }

    public static let all: [AgentDescriptor] = [.claude, .codex, .agy]
}

import Foundation
import Testing
@testable import BellhopSupport

/// Problems with the rule that answering in the island needs the agent to report the wait and the
/// hook to hold the request; empty when every descriptor obeys it.
private func localApprovalProblems(_ descriptors: [AgentDescriptor]) -> [String] {
    descriptors.compactMap { descriptor in
        guard descriptor.support[.localApproval]?.isAvailable == true else { return nil }
        guard descriptor.support[.permissionRequest]?.isAvailable == true else {
            return "\(descriptor.id.rawValue): localApproval without permissionRequest"
        }
        guard descriptor.approvalTiming != nil else {
            return "\(descriptor.id.rawValue): localApproval without approvalTiming"
        }
        return nil
    }
}

@Suite struct AgentIdentityTests {
    // MARK: Raw values and coding

    @Test func theKnownAgentsKeepTheirPersistedRawValues() {
        #expect(AgentID.claude.rawValue == "claude")
        #expect(AgentID.codex.rawValue == "codex")
        #expect(AgentID.agy.rawValue == "agy")
        #expect(AgentID.agy.description == "agy")
        #expect(AgentID.agy != AgentID.claude)
        #expect(AgentID.agy != AgentID.codex)
        #expect(AgentID.claude.description == "claude")
        #expect(AgentID.claude != AgentID.codex)
    }

    @Test func anAgentEncodesAsABareString() throws {
        let data = try JSONEncoder().encode([AgentID.claude, .codex, .agy])
        #expect(String(decoding: data, as: UTF8.self) == #"["claude","codex","agy"]"#)
        struct Holder: Codable { let agent: AgentID }
        let holder = try JSONEncoder().encode(Holder(agent: .codex))
        #expect(String(decoding: holder, as: UTF8.self) == #"{"agent":"codex"}"#)
    }

    @Test func aKnownNameDecodesToTheKnownAgent() throws {
        let decoded = try JSONDecoder().decode([AgentID].self, from: Data(#"["claude","codex","agy"]"#.utf8))
        #expect(decoded == [.claude, .codex, .agy])
        #expect(decoded.allSatisfy { $0.descriptor != nil })
    }

    @Test func anUnknownNameDecodesAndIsKeptAsItCame() throws {
        let decoded = try JSONDecoder().decode([AgentID].self, from: Data(#"["future","Claude",""]"#.utf8))
        #expect(decoded.map(\.rawValue) == ["future", "Claude", ""])
        #expect(decoded.allSatisfy { $0.descriptor == nil })
        let again = try JSONEncoder().encode(decoded)
        #expect(String(decoding: again, as: UTF8.self) == #"["future","Claude",""]"#)
    }

    @Test func aNonStringFailsToDecode() {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([AgentID].self, from: Data("[1]".utf8)) }
    }

    // MARK: Descriptors

    @Test func everyDescriptorDeclaresEveryFeature() {
        for descriptor in AgentDescriptor.all {
            #expect(Set(descriptor.support.keys) == Set(AgentDescriptor.Feature.allCases), "\(descriptor.id)")
        }
    }

    @Test func theTimingIsPresentExactlyWhenPhoneApprovalsAreSupported() {
        for descriptor in AgentDescriptor.all {
            #expect((descriptor.approvalTiming != nil) == descriptor.support[.phoneApprovals]?.isAvailable, "\(descriptor.id)")
        }
        #expect(AgentDescriptor.claude.approvalTiming == DecisionWire.claude)
        #expect(AgentDescriptor.codex.approvalTiming == DecisionWire.codex)
        #expect(AgentDescriptor.agy.approvalTiming == nil)
    }

    @Test func localApprovalNeedsAPermissionRequestAndATiming() {
        #expect(localApprovalProblems(AgentDescriptor.all).isEmpty)
    }

    @Test func aDescriptorWithLocalApprovalAndNoPermissionRequestOrTimingIsReported() {
        func descriptor(unsupported: AgentDescriptor.Feature?, timing: DecisionWire.Timing?) -> AgentDescriptor {
            var support = AgentDescriptor.claude.support
            if let unsupported { support[unsupported] = .unsupported("test") }
            return AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future", shortName: "Future",
                                   processModel: .ownProcess, approvalTiming: timing, support: support)
        }
        #expect(localApprovalProblems([descriptor(unsupported: .permissionRequest, timing: DecisionWire.claude)])
                == ["future: localApproval without permissionRequest"])
        #expect(localApprovalProblems([descriptor(unsupported: nil, timing: nil)])
                == ["future: localApproval without approvalTiming"])
        #expect(localApprovalProblems([descriptor(unsupported: nil, timing: DecisionWire.claude)]).isEmpty)
    }

    @Test func theKnownAgentsAreTheseThreeInOrder() {
        #expect(AgentDescriptor.all.map(\.id) == [.claude, .codex, .agy])
        #expect(AgentID.claude.descriptor == .claude)
        #expect(AgentID.codex.descriptor == .codex)
        #expect(AgentID.agy.descriptor == .agy)
    }

    @Test func namesAndProcessModels() {
        #expect(AgentDescriptor.claude.name == "Claude Code")
        #expect(AgentDescriptor.claude.shortName == "Claude")
        #expect(AgentDescriptor.claude.processModel == .ownProcess)
        #expect(AgentDescriptor.codex.name == "Codex")
        #expect(AgentDescriptor.codex.shortName == "Codex")
        #expect(AgentDescriptor.codex.processModel == .sharedHost)
        #expect(AgentDescriptor.agy.name == "Antigravity CLI")
        #expect(AgentDescriptor.agy.shortName == "Antigravity")
        #expect(AgentDescriptor.agy.processModel == .ownProcess)
    }

    @Test func theHookScenariosAreTheFirstEightFeaturesInOrder() {
        #expect(AgentDescriptor.Feature.hookScenarios == Array(AgentDescriptor.Feature.allCases.prefix(8)))
        #expect(AgentDescriptor.Feature.hookScenarios.map(\.rawValue) ==
                ["sessionStart", "prompt", "shell", "edit", "permissionRequest", "question", "subagent", "stop"])
    }

    // The expected tables switch with no `default`, so adding a `Feature` stops this file compiling
    // until the new case is declared for each agent here too.
    private static func expectedClaude(_ feature: AgentDescriptor.Feature) -> AgentDescriptor.Support {
        switch feature {
        case .sessionStart: .native
        case .prompt: .native
        case .shell: .native
        case .edit: .native
        case .permissionRequest: .native
        case .question: .native
        case .subagent: .native
        case .stop: .native
        case .hookInstall: .native
        case .phoneAlerts: .native
        case .phoneApprovals: .native
        case .launch: .native
        case .resume: .native
        case .harnessSettings: .native
        case .localApproval: .native
        case .usage: .native
        }
    }

    private static func expectedCodex(_ feature: AgentDescriptor.Feature) -> AgentDescriptor.Support {
        switch feature {
        case .sessionStart: .native
        case .prompt: .native
        case .shell: .native
        case .edit: .native
        case .permissionRequest: .native
        case .question: .unsupported("Codex sends no question event; Bellhop shows none")
        case .subagent: .emulated("workers report the parent's session_id; Bellhop tells them apart by transcript path")
        case .stop: .native
        case .hookInstall: .native
        case .phoneAlerts: .native
        case .phoneApprovals: .native
        case .launch: .native
        case .resume: .native
        case .harnessSettings: .native
        case .localApproval: .native
        case .usage: .native
        }
    }

    private static func expectedAgy(_ feature: AgentDescriptor.Feature) -> AgentDescriptor.Support {
        switch feature {
        case .sessionStart: .native
        case .prompt: .emulated("PreInvocation with invocationNum 0 is the user's prompt")
        case .shell: .emulated("run_command is shown as Bash once it finishes (PostToolUse); no running-tool line or approval-wait state is shown")
        case .edit: .unsupported("edit tools are undocumented; they show under their native name")
        case .permissionRequest: .unsupported("agy sends no event while it waits for approval")
        case .question: .unsupported("agy has no question event")
        case .subagent: .unsupported("a subagent conversation sends its own events with the parent as rootConversationId; they are dropped so only the parent gets a row")
        case .stop: .native
        case .hookInstall: .native
        case .phoneAlerts: .unsupported("not offered for Antigravity yet")
        case .phoneApprovals: .unsupported("comes with notch approvals")
        case .launch: .unsupported("not offered for Antigravity yet")
        case .resume: .unsupported("not offered for Antigravity yet")
        case .harnessSettings: .unsupported("not offered for Antigravity yet")
        case .localApproval: .unsupported("Antigravity sends no event while it waits for approval")
        case .usage: .native
        }
    }

    @Test(arguments: AgentDescriptor.Feature.allCases)
    func claudeSupportMatchesTheDeclaredTable(feature: AgentDescriptor.Feature) {
        #expect(AgentID.claude.support(feature) == Self.expectedClaude(feature))
    }

    @Test(arguments: AgentDescriptor.Feature.allCases)
    func codexSupportMatchesTheDeclaredTable(feature: AgentDescriptor.Feature) {
        #expect(AgentID.codex.support(feature) == Self.expectedCodex(feature))
    }

    @Test(arguments: AgentDescriptor.Feature.allCases)
    func antigravitySupportMatchesTheDeclaredTable(feature: AgentDescriptor.Feature) {
        #expect(AgentID.agy.support(feature) == Self.expectedAgy(feature))
    }

    @Test(arguments: AgentDescriptor.Feature.allCases)
    func anUnknownAgentSupportsNothing(feature: AgentDescriptor.Feature) {
        #expect(AgentID(rawValue: "future").support(feature) == .unsupported("unknown agent"))
    }

    @Test func antigravityCanBeSeenButNotLaunchedOrApproved() {
        let available = AgentDescriptor.Feature.allCases.filter { AgentID.agy.support($0).isAvailable }
        #expect(available == [.sessionStart, .prompt, .shell, .stop, .hookInstall, .usage])
        #expect(DecisionWire.timing(for: .agy) == nil)
    }

    @Test func availabilityIsTrueForNativeAndEmulatedOnly() {
        #expect(AgentDescriptor.Support.native.isAvailable)
        #expect(AgentDescriptor.Support.emulated("why").isAvailable)
        #expect(!AgentDescriptor.Support.unsupported("why").isAvailable)
    }

    // MARK: Unknown agents

    @Test(arguments: ["Claude", "", "claude ", "gemini", "future", "AGY", "agy ", "other", "CODEX"])
    func anUnknownNameHasNoDescriptorAndSupportsNothing(name: String) {
        let agent = AgentID(rawValue: name)
        #expect(agent.descriptor == nil)
        for feature in AgentDescriptor.Feature.allCases {
            #expect(agent.support(feature) == .unsupported("unknown agent"), "\(name) \(feature)")
            #expect(!agent.support(feature).isAvailable)
        }
        #expect(DecisionWire.timing(for: agent) == nil)
    }

    // MARK: Launch contract

    @Test func aTaskHarnessKeepsItsRawValuesAndTakesItsNameFromTheDescriptor() {
        #expect(TaskHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(TaskHarness(rawValue: "agy") == nil)
        #expect(TaskHarness.claude.descriptor == .claude)
        #expect(TaskHarness.codex.descriptor == .codex)
        #expect(TaskHarness.claude.name == "Claude")
        #expect(TaskHarness.codex.name == "Codex")
    }

    @Test func everyTaskHarnessIsAKnownAgentThatCanLaunch() {
        for harness in TaskHarness.allCases {
            #expect(AgentID(rawValue: harness.rawValue).support(.launch).isAvailable, "\(harness)")
        }
    }

    @Test(arguments: TaskHarness.allCases)
    func aLaunchKeepsTheHarnessRawValueInItsJSON(harness: TaskHarness) throws {
        let launch = TaskLaunch(harness: harness, cwd: "/tmp", prompt: "hi")
        let json = String(decoding: try JSONEncoder().encode(launch), as: UTF8.self)
        #expect(json.contains(#""harness":"\#(harness.rawValue)""#))
        #expect(try JSONDecoder().decode(TaskLaunch.self, from: Data(json.utf8)) == launch)
    }

    @Test func aLaunchWithAnUnknownHarnessDoesNotDecode() {
        let json = #"{"v":1,"harness":"future","cwd":"/tmp","prompt":"hi","created":0}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(TaskLaunch.self, from: Data(json.utf8)) }
    }

    struct ArgvCase: Sendable, CustomTestStringConvertible {
        let harness: TaskHarness
        let model: String?
        let effort: String?
        let expected: [String]
        var testDescription: String { "\(harness) \(model ?? "-") \(effort ?? "-")" }
    }

    @Test(arguments: [
        ArgvCase(harness: .claude, model: nil, effort: nil, expected: ["claude", " hello"]),
        ArgvCase(harness: .claude, model: "opus", effort: nil, expected: ["claude", "--model", "opus", " hello"]),
        ArgvCase(harness: .claude, model: nil, effort: "high", expected: ["claude", "--effort", "high", " hello"]),
        ArgvCase(harness: .claude, model: "opus", effort: "max",
                 expected: ["claude", "--model", "opus", "--effort", "max", " hello"]),
        ArgvCase(harness: .codex, model: nil, effort: nil, expected: ["codex", " hello"]),
        ArgvCase(harness: .codex, model: "gpt-6", effort: nil, expected: ["codex", "-m", "gpt-6", " hello"]),
        ArgvCase(harness: .codex, model: nil, effort: "low",
                 expected: ["codex", "-c", #"model_reasoning_effort="low""#, " hello"]),
        ArgvCase(harness: .codex, model: "gpt-6", effort: "high",
                 expected: ["codex", "-m", "gpt-6", "-c", #"model_reasoning_effort="high""#, " hello"]),
    ])
    func theCommandLineIsUnchanged(_ item: ArgvCase) {
        let launch = TaskLaunch(harness: item.harness, cwd: "/tmp", prompt: "hello", model: item.model, effort: item.effort)
        #expect(launch.arguments == item.expected)
    }

    @Test func aPromptWithSpacesGetsNoLeadingSpaceAndAnEmptyOneNoPromptAtAll() {
        #expect(TaskLaunch(harness: .claude, cwd: "/tmp", prompt: "fix the build").arguments == ["claude", "fix the build"])
        #expect(TaskLaunch(harness: .codex, cwd: "/tmp", prompt: "  \n").arguments == ["codex"])
    }
}

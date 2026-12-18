import AppKit
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// One closed enum that opts in to a feature: its raw values must be exactly the known agents whose
/// descriptor marks that feature available.
private struct Contract {
    let name: String
    let feature: AgentDescriptor.Feature
    let rawValues: Set<String>
}

private enum ContractCheck {
    /// Problems; empty when every contract lists exactly the agents that declare its feature, and
    /// every agent's approval timing is present exactly when phone approvals are available.
    static func problems(_ descriptors: [AgentDescriptor], _ contracts: [Contract]) -> [String] {
        var found: [String] = []
        for contract in contracts {
            let declared = Set(descriptors.filter { $0.support[contract.feature]?.isAvailable == true }.map(\.id.rawValue))
            for missing in declared.subtracting(contract.rawValues).sorted() {
                found.append("\(contract.name) has no case for \(missing), which declares \(contract.feature)")
            }
            for extra in contract.rawValues.subtracting(declared).sorted() {
                found.append("\(contract.name) has \(extra), which does not declare \(contract.feature)")
            }
        }
        for descriptor in descriptors {
            let approves = descriptor.support[.phoneApprovals]?.isAvailable == true
            if approves != (descriptor.approvalTiming != nil) {
                found.append("\(descriptor.id.rawValue): approvalTiming and phoneApprovals disagree")
            }
        }
        return found
    }
}

private func raw<T: RawRepresentable & CaseIterable>(_ type: T.Type) -> Set<String> where T.RawValue == String {
    Set(T.allCases.map(\.rawValue))
}

private let contracts = [
    Contract(name: "HookAgent", feature: .hookInstall, rawValues: raw(HookAgent.self)),
    Contract(name: "PhoneAlertAgent", feature: .phoneAlerts, rawValues: raw(PhoneAlertAgent.self)),
    Contract(name: "TaskHarness", feature: .launch, rawValues: raw(TaskHarness.self)),
    Contract(name: "Harness", feature: .harnessSettings, rawValues: raw(AgentHarness.self)),
]

/// A copy of Claude's descriptor under another name, as a future agent would be declared.
private func synthetic(_ name: String, unsupported: Set<AgentDescriptor.Feature> = [],
                       timing: DecisionWire.Timing? = DecisionWire.claude) -> AgentDescriptor {
    var support = AgentDescriptor.claude.support
    for feature in unsupported { support[feature] = .unsupported("test") }
    return AgentDescriptor(id: AgentID(rawValue: name), name: name, shortName: name, processModel: .ownProcess,
                           approvalTiming: timing, support: support)
}

@Suite struct AgentContractTests {
    @Test func everyContractListsExactlyTheAgentsThatDeclareIt() {
        #expect(ContractCheck.problems(AgentDescriptor.all, contracts).isEmpty)
    }

    @Test func rawValuesOfEveryContractAreUnchanged() {
        #expect(HookAgent.allCases.map(\.rawValue) == ["claude", "codex", "agy"])
        #expect(PhoneAlertAgent.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(TaskHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(AgentHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(SoundAgent.buckets == ["claude", "codex", "other"])
    }

    @Test func eachContractCaseResolvesToTheDescriptorOfTheSameName() {
        for agent in HookAgent.allCases { #expect(agent.descriptor.id.rawValue == agent.rawValue) }
        for agent in PhoneAlertAgent.allCases { #expect(agent.descriptor.id.rawValue == agent.rawValue) }
        for harness in TaskHarness.allCases { #expect(harness.descriptor.id.rawValue == harness.rawValue) }
    }

    @Test func displayNamesComeFromTheDescriptorAndKeepTheirWords() {
        #expect(HookAgent.claude.name == "Claude Code" && HookAgent.codex.name == "Codex")
        #expect(HookAgent.agy.name == "Antigravity CLI")
        #expect(PhoneAlertAgent.claude.label == "Claude" && PhoneAlertAgent.codex.label == "Codex")
        #expect(TaskHarness.claude.name == "Claude" && TaskHarness.codex.name == "Codex")
        #expect(SoundAgent.label("claude") == "Claude" && SoundAgent.label("codex") == "Codex")
        #expect(SystemRows.turnOffPrompt(agent: .claude).consequence == "Bellhop will stop seeing Claude sessions.")
        #expect(SystemRows.turnOffPrompt(agent: .codex).consequence == "Bellhop will stop seeing Codex sessions.")
        #expect(SystemRows.turnOffPrompt(agent: .agy).consequence == "Bellhop will stop seeing Antigravity sessions.")
    }

    @Test func timingIsPresentExactlyWhenPhoneApprovalsAre() {
        for descriptor in AgentDescriptor.all {
            #expect(descriptor.support[.phoneApprovals]?.isAvailable == (descriptor.approvalTiming != nil))
        }
        #expect(DecisionWire.timing(for: .agy) == nil)
        #expect(DecisionWire.timing(for: AgentID(rawValue: "future")) == nil)
    }

    @Test func antigravityIsKnownButOffersNoAlertsLaunchResumeOrApprovals() {
        #expect(AgentDescriptor.all.contains(.agy))
        for feature: AgentDescriptor.Feature in [.phoneAlerts, .phoneApprovals, .launch, .resume, .harnessSettings] {
            #expect(!AgentID.agy.support(feature).isAvailable, "\(feature)")
        }
        #expect(AgentID.agy.support(.hookInstall).isAvailable)
        #expect(PhoneAlertAgent(rawValue: "agy") == nil)
        #expect(TaskHarness(rawValue: "agy") == nil)
        #expect(AgentHarness(rawValue: "agy") == nil)
    }

    @Test func soundsPutAntigravityInTheOtherBucket() {
        #expect(SoundAgent.bucket("agy") == "other")
        #expect(SoundAgent.label("agy") == "Other agents")
    }

    @Test func theIslandNamesAndDrawsAntigravity() {
        #expect(Harness.label(agent: "agy", origin: .unknown) == "Antigravity CLI")
        #expect(AgentIcon.fallbackSymbol(agent: "agy") == "atom")
        // Its own app is the only source; there is no editor extension to fall back to.
        #expect(AgentIcon.order(agent: "agy") == [.app("com.google.antigravity")])
        let withApp = AgentIcon.Lookup(
            app: { $0 == "com.google.antigravity" ? NSImage(size: NSSize(width: 4, height: 4)) : nil },
            extensionIcon: { _ in NSImage() })
        let found = AgentIcon.resolve(agent: "agy", lookup: withApp)
        #expect(found != nil)
        #expect(found?.fullBleed == false)
        #expect(AgentIcon.resolve(agent: "agy", lookup: .init(app: { _ in nil }, extensionIcon: { _ in NSImage() })) == nil)
    }

    // MARK: The check itself must fail when an agent is added without deciding each contract.

    @Test func anAgentDeclaringPhoneAlertsWithoutACaseIsReported() {
        let problems = ContractCheck.problems(AgentDescriptor.all + [synthetic("future")], contracts)
        #expect(problems.contains("PhoneAlertAgent has no case for future, which declares phoneAlerts"))
        #expect(problems.contains("HookAgent has no case for future, which declares hookInstall"))
        #expect(problems.contains("TaskHarness has no case for future, which declares launch"))
        #expect(problems.contains("Harness has no case for future, which declares harnessSettings"))
    }

    @Test func anAgentThatDeclaresNothingIsNotReportedForAbsentContracts() {
        let silent = synthetic("future", unsupported: [.hookInstall, .phoneAlerts, .phoneApprovals, .launch, .harnessSettings],
                               timing: nil)
        #expect(ContractCheck.problems(AgentDescriptor.all + [silent], contracts).isEmpty)
    }

    @Test func aContractCaseForAnAgentThatDoesNotDeclareItIsReported() {
        let withoutCodexAlerts = AgentDescriptor.all.map { descriptor in
            descriptor.id == .codex ? synthetic("codex", unsupported: [.phoneAlerts]) : descriptor
        }
        let problems = ContractCheck.problems(withoutCodexAlerts, contracts)
        #expect(problems.contains("PhoneAlertAgent has codex, which does not declare phoneAlerts"))
    }

    @Test func timingWithoutApprovalsAndApprovalsWithoutTimingAreBothReported() {
        let timedOnly = synthetic("future", unsupported: [.phoneApprovals])
        #expect(ContractCheck.problems([timedOnly], []) == ["future: approvalTiming and phoneApprovals disagree"])
        let approvesOnly = synthetic("future", timing: nil)
        #expect(ContractCheck.problems([approvesOnly], []) == ["future: approvalTiming and phoneApprovals disagree"])
    }
}

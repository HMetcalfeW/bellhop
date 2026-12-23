import AppKit
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct AgentContractTests {
    @Test func rawValuesOfEveryContractAreUnchanged() {
        #expect(TaskHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(AgentHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(UsageSource.allCases.map(\.rawValue) == ["claude", "codex", "agy"])
    }

    @Test func displayNamesComeFromTheDescriptorAndKeepTheirWords() {
        #expect(TaskHarness.claude.name == "Claude" && TaskHarness.codex.name == "Codex")
        #expect(SoundAgent.label("claude") == "Claude" && SoundAgent.label("codex") == "Codex")
        #expect(SoundAgent.label("agy") == "Antigravity" && SoundAgent.label("other") == "Other agents")
        #expect(SystemRows.turnOffPrompt(agent: .claude).consequence == "Bellhop will stop seeing Claude sessions.")
        #expect(SystemRows.turnOffPrompt(agent: .codex).consequence == "Bellhop will stop seeing Codex sessions.")
        #expect(SystemRows.turnOffPrompt(agent: .agy).consequence == "Bellhop will stop seeing Antigravity sessions.")
        #expect(AgentDescriptor.all.map(\.name) == ["Claude Code", "Codex", "Antigravity CLI"])
        #expect(AgentDescriptor.all.map(\.shortName) == ["Claude", "Codex", "Antigravity"])
        #expect(AgentDescriptor.all.map { SystemRows.turnOffPrompt(agent: $0.id).question }
                == ["Turn off Claude Code hooks?", "Turn off Codex hooks?", "Turn off Antigravity CLI hooks?"])
        #expect(AgentDescriptor.all.map { SoundAgent.label($0.id.rawValue) } == AgentDescriptor.all.map(\.shortName),
                "a shipped agent's Sounds section is named for its short name")
    }

    @Test func timingIsPresentExactlyWhenPhoneApprovalsAre() {
        for descriptor in AgentDescriptor.all {
            #expect(descriptor.support[.phoneApprovals]?.isAvailable == (descriptor.approvalTiming != nil))
        }
        #expect(DecisionWire.timing(for: .agy) == nil)
        #expect(DecisionWire.timing(for: AgentID(rawValue: "future")) == nil)
    }

    @Test func antigravityOffersPhoneAlertsButNoLaunchResumeOrApprovals() {
        #expect(AgentDescriptor.all.contains(.agy))
        #expect(AgentID.agy.support(.phoneAlerts) == .native)
        for feature: AgentDescriptor.Feature in [.phoneApprovals, .launch, .resume, .harnessSettings] {
            #expect(!AgentID.agy.support(feature).isAvailable, "\(feature)")
        }
        #expect(AgentID.agy.support(.hookInstall).isAvailable)
        #expect(TaskHarness(rawValue: "agy") == nil)
        #expect(AgentHarness(rawValue: "agy") == nil)
    }

    @Test func soundsGiveAntigravityItsOwnBucketAndLeaveUnknownAgentsInOther() {
        #expect(SoundAgent.bucket("agy") == "agy")
        #expect(SoundAgent.label("agy") == "Antigravity")
        for unknown in ["future", "gemini", "", "Claude"] {
            #expect(SoundAgent.bucket(unknown) == "other", "\(unknown)")
            #expect(SoundAgent.label(unknown) == "Other agents", "\(unknown)")
        }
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

    // MARK: The registry and what drives it agree

    private typealias Feature = AgentDescriptor.Feature

    /// Why a feature the descriptor declares has nothing behind it, or something stands behind a
    /// feature it does not declare. Nil when the two agree.
    private func disagreement(_ agent: AgentID, _ feature: Feature, driver: String, present: Bool) -> String? {
        let declared = agent.support(feature).isAvailable
        if declared && !present {
            return "\(agent) declares \(feature.rawValue) but this build has no \(driver) for it"
        }
        if !declared && present {
            return "\(agent) has a \(driver) but its descriptor does not declare \(feature.rawValue)"
        }
        return nil
    }

    @MainActor @Test func everyShippedAgentDeclaresAFeatureExactlyWhenThisBuildCanDriveIt() {
        let controller = AgyAppTests.Rig().c
        let problems = AgentDescriptor.all.map(\.id).flatMap { agent in
            [disagreement(agent, .hookInstall, driver: "entry in HookWords.all", present: HookWords.all[agent] != nil),
             disagreement(agent, .hookInstall, driver: "hook driver in the controller's hookDrivers",
                          present: controller.hookDrivers[agent] != nil),
             disagreement(agent, .launch, driver: "TaskHarness case", present: TaskHarness(rawValue: agent.rawValue) != nil),
             disagreement(agent, .harnessSettings, driver: "Harness case", present: AgentHarness(rawValue: agent.rawValue) != nil),
             disagreement(agent, .usage, driver: "UsageSource case", present: UsageSource(rawValue: agent.rawValue) != nil)]
        }.compactMap { $0 }
        #expect(problems.isEmpty, "\(problems.joined(separator: "; "))")
    }

    @Test func aDeclaredFeatureWithNothingBehindItAndTheReverseAreEachNamed() {
        let missing = disagreement(.claude, .launch, driver: "TaskHarness case", present: false)
        #expect(missing == "claude declares launch but this build has no TaskHarness case for it")
        let extra = disagreement(.agy, .usage, driver: "UsageSource case", present: false)
        #expect(extra == "agy declares usage but this build has no UsageSource case for it")
        let undeclared = disagreement(.agy, .launch, driver: "TaskHarness case", present: true)
        #expect(undeclared == "agy has a TaskHarness case but its descriptor does not declare launch")
        #expect(disagreement(.agy, .launch, driver: "TaskHarness case", present: false) == nil)
        #expect(disagreement(.codex, .launch, driver: "TaskHarness case", present: true) == nil)
    }

    @Test func eachDriverBelongsToAnAgentThatDeclaresItsFeature() {
        let driven: [(Feature, String, Set<String>)] = [
            (.hookInstall, "HookWords", Set(HookWords.all.keys.map(\.rawValue))),
            (.launch, "TaskHarness", Set(TaskHarness.allCases.map(\.rawValue))),
            (.harnessSettings, "Harness", Set(AgentHarness.allCases.map(\.rawValue))),
            (.usage, "UsageSource", Set(UsageSource.allCases.map(\.rawValue))),
        ]
        for (feature, driver, names) in driven {
            let declared = Set(AgentDescriptor.all.filter { $0.support[feature]?.isAvailable == true }.map(\.id.rawValue))
            #expect(names == declared, "\(driver) \(names.sorted()) and the agents declaring \(feature.rawValue) \(declared.sorted()) differ")
        }
    }

    // MARK: Pins that change only on purpose

    @Test func theSoundsPageHasOneSectionForEachShippedAgentThenOtherAgents() {
        #expect(SoundAgent.buckets() == ["claude", "codex", "agy", "other"])
        #expect(SoundAgent.buckets() == AgentDescriptor.all.map(\.id.rawValue) + ["other"])
    }

    @Test func onlyClaudeAndCodexCanBeApprovedAndAddingAnAgentNeedsASecurityReview() {
        let review = Comment(rawValue: "Who can be approved on the island or from a phone needs a security review "
            + "(AGENTS.md, Safety: local approval, phone approval). Do not widen these sets to make a menu show a new agent.")
        let local = AgentDescriptor.all.filter { $0.support[.localApproval]?.isAvailable == true }.map(\.id)
        let phone = AgentDescriptor.all.filter { $0.support[.phoneApprovals]?.isAvailable == true }.map(\.id)
        #expect(local == [.claude, .codex], review)
        #expect(phone == [.claude, .codex], review)
        #expect(LocalApprovalSetting.agents == [.claude, .codex], review)
        #expect(AgentDescriptor.all.filter { $0.approvalTiming != nil }.map(\.id) == [.claude, .codex], review)
    }
}

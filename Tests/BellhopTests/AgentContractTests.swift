import AppKit
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct AgentContractTests {
    @Test func rawValuesOfEveryContractAreUnchanged() {
        #expect(TaskHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(AgentHarness.allCases.map(\.rawValue) == ["claude", "codex"])
        #expect(SoundAgent.buckets() == ["claude", "codex", "agy", "other"])
    }

    @Test func displayNamesComeFromTheDescriptorAndKeepTheirWords() {
        #expect(TaskHarness.claude.name == "Claude" && TaskHarness.codex.name == "Codex")
        #expect(SoundAgent.label("claude") == "Claude" && SoundAgent.label("codex") == "Codex")
        #expect(SoundAgent.label("agy") == "Antigravity" && SoundAgent.label("other") == "Other agents")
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
}

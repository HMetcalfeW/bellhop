import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct AgentMenuTests {
    /// A copy of Claude's descriptor under another name, as a future agent would be declared.
    private static func future(support: [AgentDescriptor.Feature: AgentDescriptor.Support]? = nil) -> AgentDescriptor {
        AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                        processModel: .ownProcess, approvalTiming: nil,
                        support: support ?? AgentDescriptor.claude.support)
    }

    @Test func anAgentThatSupportsTheFeatureIsListedAvailable() {
        let claude = AgentMenu.listings(.launch).first { $0.id == .claude }
        #expect(claude?.unavailable == nil)
        #expect(claude?.isAvailable == true)
        #expect(claude?.descriptor == .claude)
    }

    @Test func anEmulatedFeatureCountsAsAvailable() {
        let codex = AgentMenu.listings(.subagent).first { $0.id == .codex }
        #expect(codex?.isAvailable == true)
    }

    @Test func anUnsupportedFeatureShowsTheRegistryReasonWithACapital() {
        let listings = AgentMenu.listings(.localApproval)
        let agy = listings.first { $0.id == .agy }
        #expect(agy?.unavailable == "Antigravity sends no event while it waits for approval")
        #expect(agy?.isAvailable == false)
        #expect(listings.filter(\.isAvailable).map(\.id) == [.claude, .codex])

        let launch = AgentMenu.listings(.launch).first { $0.id == .agy }
        #expect(launch?.unavailable == "Not offered for Antigravity yet")
    }

    @Test func aDeclaredFeatureWithNothingToDriveItIsListedAsNotBuilt() {
        let listings = AgentMenu.listings(.launch, built: { $0 == .claude })
        #expect(listings.first { $0.id == .claude }?.unavailable == nil)
        #expect(listings.first { $0.id == .codex }?.unavailable == AgentMenu.notBuilt)
        #expect(AgentMenu.notBuilt == "Not available in this version of Bellhop")
    }

    @Test func theBuiltCheckDoesNotReplaceTheReasonOfAnUnsupportedAgent() {
        let agy = AgentMenu.listings(.launch, built: { _ in false }).first { $0.id == .agy }
        #expect(agy?.unavailable == "Not offered for Antigravity yet")
    }

    @Test func aDescriptorThatDoesNotMentionTheFeatureIsUnavailable() {
        var support = AgentDescriptor.claude.support
        support[.usage] = nil
        let listings = AgentMenu.listings(.usage, in: [Self.future(support: support)])
        #expect(listings.map(\.unavailable) == ["Not offered"])
    }

    @Test func listingsFollowTheRosterOrder() {
        let reversed = Array(AgentDescriptor.all.reversed())
        #expect(AgentMenu.listings(.usage).map(\.id) == AgentDescriptor.all.map(\.id))
        #expect(AgentMenu.listings(.usage, in: reversed).map(\.id) == reversed.map(\.id))
        #expect(AgentMenu.listings(.usage, in: []).isEmpty)
    }

    @Test func anAgentAddedToTheRosterIsListed() {
        let roster = AgentDescriptor.all + [Self.future()]
        let listings = AgentMenu.listings(.launch, in: roster)
        #expect(listings.map(\.id.rawValue) == ["claude", "codex", "agy", "future"])
        #expect(listings.last?.isAvailable == true)
        let unbuilt = AgentMenu.listings(.launch, in: roster, built: { $0.rawValue != "future" })
        #expect(unbuilt.last?.unavailable == AgentMenu.notBuilt)
    }

    @Test func displayUpperCasesOnlyTheFirstLetter() {
        #expect(AgentMenu.display("not offered for Antigravity yet") == "Not offered for Antigravity yet")
        #expect(AgentMenu.display("agy sends no event") == "Agy sends no event")
        #expect(AgentMenu.display("Already Capital, iOS stays") == "Already Capital, iOS stays")
        #expect(AgentMenu.display("é and Ünder") == "É and Ünder")
        #expect(AgentMenu.display("") == "")
    }
}

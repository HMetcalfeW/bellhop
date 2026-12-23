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

    @Test func everyShippedAgentIsListedLiveForPhoneAlerts() {
        let listings = AgentMenu.listings(.phoneAlerts)
        #expect(listings.map(\.id) == [.claude, .codex, .agy])
        #expect(listings.allSatisfy { $0.isAvailable })
    }

    @Test func antigravityReportsHowATurnEndsButNotThatItWaits() {
        let moments = AgentMenu.moments(for: .agy)
        #expect(moments.map(\.moment) == [.attention, .finished, .error])
        #expect(moments.map(\.unavailable) == ["Antigravity doesn’t report this", nil, nil])
        #expect(moments.map(\.isAvailable) == [false, true, true])
    }

    @Test func claudeAndCodexReportEveryMoment() {
        for descriptor in [AgentDescriptor.claude, .codex] {
            #expect(AgentMenu.moments(for: descriptor).allSatisfy { $0.isAvailable }, "\(descriptor.id)")
        }
    }

    typealias Support = AgentDescriptor.Support

    @Test(arguments: [(Support.native, Support.unsupported("no"), true), (.unsupported("no"), .native, true),
                      (.emulated("how"), .unsupported("no"), true), (.unsupported("no"), .emulated("how"), true),
                      (.unsupported("no"), .unsupported("no"), false), (nil, nil, false)])
    func anApprovalOrAQuestionIsEnoughToReportThatASessionNeedsYou(permission: Support?, question: Support?,
                                                                   reports: Bool) {
        var support = AgentDescriptor.claude.support
        support[.permissionRequest] = permission
        support[.question] = question
        let moments = AgentMenu.moments(for: Self.future(support: support))
        #expect(moments.map(\.isAvailable) == [reports, true, true])
        #expect(moments.first?.unavailable == (reports ? nil : "Future doesn’t report this"))
    }

    @Test func theMomentsFollowTheDeclarationAndNotTheAgentsName() {
        let agy = AgentDescriptor.agy
        var support = agy.support
        support[.permissionRequest] = .native
        let asking = AgentDescriptor(id: agy.id, name: agy.name, shortName: agy.shortName,
                                     processModel: agy.processModel, approvalTiming: nil, support: support)
        #expect(AgentMenu.moments(for: asking).allSatisfy { $0.isAvailable })
    }

    @Test func displayUpperCasesOnlyTheFirstLetter() {
        #expect(AgentMenu.display("not offered for Antigravity yet") == "Not offered for Antigravity yet")
        #expect(AgentMenu.display("agy sends no event") == "Agy sends no event")
        #expect(AgentMenu.display("Already Capital, iOS stays") == "Already Capital, iOS stays")
        #expect(AgentMenu.display("é and Ünder") == "É and Ünder")
        #expect(AgentMenu.display("") == "")
    }
}

import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// Who may be approved or alerted keys on the agent's own name checked against the static
/// registry, never on the sound bucket. Each gate is pinned for a known agent that cannot be
/// approved (`agy`), the sound bucket name (`other`), an agent nobody has added (`future`), the
/// empty name and a wrong-case name.
private enum Gate {
    static let names = ["agy", "other", "future", "", "Claude"]
    static let unalertable = ["other", "future", "", "Claude"]
    static let approvable = ["claude", "codex"]
    /// Every name that must not pass a gate, listed in an approval set to prove the set alone is not enough.
    static let pinned: Set<String> = ["claude", "codex", "other", "agy", "future", "", "Claude"]
}

private func gateRequest(agent: String) -> ApprovalRequest {
    ApprovalRequest(agent: agent, sessionId: "01a24721-2116-74f2-9ae4-2f61b5d05648", cwd: "/Users/tester/work/proj",
                    permissionMode: "default", toolName: "Edit",
                    toolInput: ["file_path": "/Users/tester/work/proj/a.txt", "old_string": "a", "new_string": "b"],
                    oversize: false, title: "Fix the build")
}

private func gateEvaluate(agent: String, agents: Set<String>) -> Eligibility {
    let config = ApprovalPolicyConfig(hasPhoneKey: true, paused: false, approvalAgents: agents,
                                      edits: true, reads: true, net: false)
    return ApprovalPolicy.evaluate(request: gateRequest(agent: agent), config: config, away: true,
                                   home: "/Users/tester", resolve: { $0 }, isDirectory: { _ in true })
}

private func isEligible(_ eligibility: Eligibility) -> Bool {
    if case .eligible = eligibility { return true }
    return false
}

@Suite struct AgentGatePolicyTests {
    @Test(arguments: Gate.names)
    func theGateRefusesAnAgentThatCannotBeApprovedEvenWhenItsNameIsInTheApprovalSet(_ name: String) {
        #expect(gateEvaluate(agent: name, agents: Gate.pinned) == .no(.approvalOff))
    }

    @Test(arguments: Gate.approvable)
    func theGateStillPassesClaudeAndCodex(_ name: String) {
        #expect(isEligible(gateEvaluate(agent: name, agents: [name])))
        #expect(gateEvaluate(agent: name, agents: []) == .no(.approvalOff))
    }
}

@MainActor
@Suite struct AgentGateCoordinatorTests {
    @Test(arguments: Gate.names)
    func theCoordinatorConcludesALineFromTheAgentWithNoDecisionAndOffersNothingLocally(_ name: String) async throws {
        let approval = Dictionary(uniqueKeysWithValues: Gate.pinned.map { ($0, true) })
        let rig = try ApprovalRig(approval: approval, localOn: Gate.pinned)
        for line in [rig.editLine(agent: name), rig.bashLine(agent: name)] {
            let probe = rig.send(line)
            #expect(probe.unanswered)
            await approvalSettle()
            #expect(probe.unanswered)
        }
        #expect(rig.coordinator.waitingCount == 0)
        #expect(rig.coordinator.localRequests.isEmpty)
        #expect(rig.log.localLists.allSatisfy { $0.isEmpty })
        #expect(rig.transport.published.isEmpty)
    }

    @Test(arguments: Gate.approvable)
    func aLineFromClaudeOrCodexIsStillWaitedOn(_ name: String) async throws {
        let rig = try ApprovalRig(approval: [name: true])
        let probe = rig.send(rig.editLine(agent: name))
        try #require(await approvalEventually { rig.coordinator.waitingCount == 1 && !rig.transport.streamCalls.isEmpty })
        #expect(probe.finishes.isEmpty)
    }
}

@MainActor
@Suite struct AgentGatePhoneTests {
    private func transition(_ rig: ApprovalRig, agent: String, to phase: Phase = .attention,
                            from old: Phase = .working) -> Task<Result<Void, PhoneNotifications.Failure>, Never>? {
        var session = AgentSession(id: "session-1", at: rig.scheduler.now)
        session.agent = agent
        session.phase = phase
        return rig.notifications.transition(session, from: old)
    }

    @Test(arguments: Gate.unalertable)
    func aTransitionForTheAgentSendsNothingEvenWithEveryMomentSavedOn(_ name: String) async throws {
        var config = ApprovalRig.qrConfig(FakePhone(), approval: [:])
        config.alerts[name] = Dictionary(uniqueKeysWithValues: SoundMoment.allCases.map { ($0.rawValue, true) })
        let rig = try ApprovalRig(config: config, start: false)
        for (phase, old) in [(Phase.attention, Phase.working), (.yourTurn, .working), (.error, .working)] {
            #expect(transition(rig, agent: name, to: phase, from: old) == nil)
        }
        await approvalSettle()
        #expect(rig.transport.publishes(on: rig.keys.alertTopic).isEmpty && rig.scheduler.sleepRequests.isEmpty)
    }

    @Test(arguments: [Phase.yourTurn, .error])
    func antigravityAlertsOnlyForAMomentThatIsSavedOn(_ phase: Phase) async throws {
        let moment = try #require(SoundMoment(phase: phase, from: .working))
        let silent = try ApprovalRig(approval: [:], start: false)
        #expect(transition(silent, agent: "agy", to: phase) == nil)

        var config = ApprovalRig.qrConfig(FakePhone(), approval: [:])
        config.alerts["agy"] = [moment.rawValue: true]
        let rig = try ApprovalRig(config: config, start: false)
        let task = try #require(transition(rig, agent: "agy", to: phase))
        try await task.value.get()
        #expect(rig.transport.publishes(on: rig.keys.alertTopic).count == 1)
        #expect(silent.transport.publishes(on: silent.keys.alertTopic).isEmpty)
    }

    @Test(arguments: Gate.approvable)
    func aTransitionForClaudeOrCodexStillAlerts(_ name: String) async throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        let task = try #require(transition(rig, agent: name))
        try await task.value.get()
        #expect(rig.transport.publishes(on: rig.keys.alertTopic).count == 1)
    }

    @Test(arguments: Gate.names)
    func approvalCanNeverBeSwitchedOnAndNothingIsWritten(_ name: String) throws {
        let rig = try ApprovalRig(approval: [:], start: false)
        let before = rig.secrets.data
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try rig.notifications.setApprovalEnabled(true, bucket: name)
        }
        #expect(rig.secrets.data == before)
    }
}

@Suite struct AgentGateDefaultsTests {
    @Test(arguments: Gate.names)
    func anAbsentMomentIsOffForAnyOtherAgent(_ name: String) {
        for moment in SoundMoment.allCases {
            #expect(!RelayConfig.alertEnabled([:], bucket: name, moment: moment.rawValue))
        }
    }

    @Test(arguments: Gate.approvable)
    func anAbsentMomentIsStillOnForClaudeAndCodex(_ name: String) {
        for moment in SoundMoment.allCases {
            #expect(RelayConfig.alertEnabled([:], bucket: name, moment: moment.rawValue))
        }
    }

    @Test(arguments: Gate.names + Gate.approvable)
    func aSavedChoiceReadsAsSavedForEveryAgent(_ name: String) {
        for moment in SoundMoment.allCases {
            #expect(RelayConfig.alertEnabled([name: [moment.rawValue: true]], bucket: name, moment: moment.rawValue))
            #expect(!RelayConfig.alertEnabled([name: [moment.rawValue: false]], bucket: name, moment: moment.rawValue))
        }
        // A saved moment does not turn on the agent's other moments.
        #expect(RelayConfig.alertEnabled([name: ["finished": false]], bucket: name, moment: "attention")
                == RelayConfig.alertsOnUnlessSaved.contains(name))
    }

    @Test func theAgentsThatDefaultOnAreExactlyClaudeAndCodex() {
        #expect(RelayConfig.alertsOnUnlessSaved == ["claude", "codex"])
    }

    @Test func theInstanceReadsTheSameDefault() {
        let config = RelayConfig(secret: RelayVectors.secret, phoneKey: nil)
        #expect(config.alertEnabled(bucket: "claude", moment: "attention"))
        #expect(!config.alertEnabled(bucket: "future", moment: "attention"))
    }
}

struct AgentGateAuditTests {
    private func written(_ agent: String) throws -> String? {
        let data = try RelayAudit.encode(RelayAuditEntry(.alertDropped, agent: agent), at: Date(timeIntervalSince1970: 0))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["agent"] as? String
    }

    @Test(arguments: ["claude", "codex", "agy"])
    func aRegistryNameIsWrittenAsItself(_ name: String) throws {
        #expect(try written(name) == name)
    }

    @Test(arguments: ["other", "future", "", "Claude", "claude "])
    func anyOtherNameIsWrittenAsOther(_ name: String) throws {
        #expect(try written(name) == "other")
    }
}

/// `SoundAgent.bucket(` decides which sound section an agent plays. It is looked for in `Sources/Bellhop`
/// so that no other code uses it to decide who may be approved or alerted.
private enum BucketScan {
    /// The sources that may call it.
    static let allowed: Set<String> = [
        "SoundSettings.swift", "SoundPlayer.swift", "SoundLibrary.swift", "SettingsView.swift",
        "SettingsModel.swift",
    ]

    static let needle = "SoundAgent." + "bucket("

    /// True when `source`, read from the file called `file`, calls it where it is not allowed.
    static func offends(_ source: String, file: String) -> Bool {
        !allowed.contains(file) && source.contains(needle)
    }

    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Bellhop")

    static let files: [String] = {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".swift") }.sorted()
    }()
}

@Suite struct SoundBucketScopeTests {
    @Test(arguments: BucketScan.files)
    func aSourceOutsideTheSoundCodeNeverCallsTheBucket(file: String) throws {
        let source = try String(contentsOf: BucketScan.directory.appendingPathComponent(file), encoding: .utf8)
        #expect(!BucketScan.offends(source, file: file), "\(file) calls the sound bucket")
    }

    @Test func theScanReadsTheAppSources() {
        #expect(BucketScan.files.count > 50)
        #expect(BucketScan.files.contains("ApprovalCoordinator.swift"))
        #expect(BucketScan.files.contains("SoundSettings.swift"))
    }

    @Test func theCheckerFlagsACallFromAnotherFile() {
        let source = "let bucket = " + BucketScan.needle + "session.agent)"
        #expect(BucketScan.offends(source, file: "RelayPolicy.swift"))
        #expect(!BucketScan.offends(source, file: "SoundPlayer.swift"))
        #expect(!BucketScan.offends("let name = session.agent", file: "RelayPolicy.swift"))
    }
}

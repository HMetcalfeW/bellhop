import CryptoKit
import Foundation
import Observation
import Testing
@testable import Bellhop

@Suite
@MainActor
struct CompanionTests {
    @Test(arguments: [false, true], [false, true])
    func bothComparisonsAreRequired(macFirst: Bool, upgrading: Bool) async throws {
        let rig = try CompanionRig()
        let source = upgrading ? try rig.installLegacy(approvals: true) : nil
        let previous = rig.store.data
        let pairing = PhonePairing(clock: rig.clock, randomBytes: { RelayVectors.secret },
                                   sleep: { try await rig.clock.sleep($0) }, makeTransport: { _, _ in rig.relay })
        pairing.startCompanion(options: .init(server: " HTTPS://Relay.Example:443/base/ "),
                               upgradingFrom: source?.pairingId)
        rig.relay.emitOpen()
        try #require(await approvalEventually {
            if case .scan = pairing.state { return true }
            return false
        })
        guard case .scan(let url) = pairing.state else { return }
        #expect(String(url.absoluteString.split(separator: "#")[0]) == PhonePairing.companionURL.absoluteString)
        #expect(url.absoluteString.hasSuffix("&u=https%3A%2F%2Frelay.example%2Fbase"))
        let hello = try Hello.make(pid: rig.keys.pid, phonePublicKey: rig.phone.publicKey,
                                   pairingNonce: Data(repeating: 7, count: 32), keys: rig.keys)
        rig.relay.emit(ApprovalLines.ntfy(message: String(decoding: try hello.encoded(), as: UTF8.self)))
        try #require(await approvalEventually {
            if case .compare = pairing.state { return true }
            return false
        })
        let nonce = CompanionRig.nonce(8)
        let confirm = try rig.control(["v": 1, "t": "confirm", "nonce": nonce])
        let forged = try rig.control(["v": 1, "t": "confirm", "nonce": nonce], signer: RelayTestPhone())
        rig.relay.emit(forged)
        if macFirst { pairing.confirmCompanion(using: rig.notifications) } else { rig.relay.emit(confirm) }
        await approvalSettle()
        #expect(rig.store.data == previous)
        #expect(rig.notifications.companionUpgradeStatus == nil)
        #expect(!rig.responses("paired").contains { $0["nonce"] as? String == nonce })
        #expect(pairing.isAwaitingCompanion == macFirst)
        if macFirst { rig.relay.emit(confirm) } else { pairing.confirmCompanion(using: rig.notifications) }
        try #require(await approvalEventually { rig.responses("paired").count == 1 })
        if upgrading {
            #expect(rig.store.data == previous)
            #expect(rig.notifications.companionUpgradeStatus == .waitingForSubscription)
            #expect(rig.notifications.companionStatus == nil)
            #expect(rig.notifications.approvalLink?.config == source)
            return
        }
        let stored = try rig.stored()
        #expect(stored.server == "https://relay.example/base" && stored.token == nil)
        #expect(stored.companion?.subscription == nil)
        #expect(stored.approval.isEmpty)
        #expect(stored.phoneKey == rig.phone.publicKey)
        #expect(rig.notifications.companionStatus == .waitingForSubscription)
        #expect(rig.notifications.approvalLink == nil)
        #expect(rig.responses("paired").first?["nonce"] as? String == nonce)
    }

    @Test(arguments: ["http://relay.example", "https://ntfy.sh", "https://NTFY.SH.:443/", "https://x.ntfy.sh",
                       "https://user:pass@relay.example", "https://relay.example?", "https://relay.example#",
                       "https://relay.example/?token=example", "https://relay.example:0"])
    func companionRequiresACredentialFreeHTTPSRelay(_ server: String) {
        let pairing = PhonePairing(makeTransport: { _, _ in
            Issue.record("Invalid relay must be rejected before networking")
            throw PhonePairing.Failure.unavailable
        })
        pairing.startCompanion(options: .init(server: server))
        #expect(pairing.state == .failed(.companionRelayRequired))
    }

    @Test func companionRejectsAccessTokensBeforeNetworking() {
        let pairing = PhonePairing(makeTransport: { _, _ in
            Issue.record("Companion access tokens must be rejected before networking")
            throw PhonePairing.Failure.unavailable
        })
        pairing.startCompanion(options: .init(server: "https://relay.example", token: "example"))
        #expect(pairing.state == .failed(.companionRelayRequired))
    }

    @Test func companionRelayMatchesTheScannerCapacity() throws {
        let server = "https://relay.example/" + String(repeating: "a", count: 44)
        #expect(try PhonePairing.companionRelay(server) == server)
        #expect(throws: PhonePairing.Failure.companionRelayTooLong) {
            try PhonePairing.companionRelay(server + "a")
        }
    }

    @Test func cancellationAndAnExpiredComparisonCannotSave() async throws {
        let rig = try CompanionRig()
        let pairing = PhonePairing(clock: rig.clock, randomBytes: { RelayVectors.secret },
                                   sleep: { try await rig.clock.sleep($0) }, makeTransport: { _, _ in rig.relay })
        for expire in [false, true] {
            pairing.startCompanion(options: .init(server: "https://relay.example"))
            rig.relay.emitOpen()
            try #require(await approvalEventually {
                if case .scan = pairing.state { return true }
                return false
            })
            let hello = try Hello.make(pid: rig.keys.pid, phonePublicKey: rig.phone.publicKey,
                                       pairingNonce: Data(repeating: 7, count: 32), keys: rig.keys)
            rig.relay.emit(ApprovalLines.ntfy(message: String(decoding: try hello.encoded(), as: UTF8.self)))
            try #require(await approvalEventually {
                if case .compare = pairing.state { return true }
                return false
            })
            pairing.confirmCompanion(using: rig.notifications)
            if expire { rig.clock.jumpWithoutWaking(by: 120) } else { pairing.cancel() }
            rig.relay.emit(try rig.control(["v": 1, "t": "confirm", "nonce": CompanionRig.nonce(8)]))
            await approvalSettle()
            #expect(rig.store.data == nil)
            #expect(rig.responses("paired").isEmpty)
            #expect(!pairing.isAwaitingCompanion)
        }
    }

    @Test(arguments: ["allow", "deny", "forged", "stale", "save-failed", "readback-failed"])
    func practiceOnlyMakesReadyAfterAnUnexpiredVerifiedAllowAndSave(mode: String) async throws {
        let rig = try CompanionRig()
        try rig.install()
        rig.relay.emitOpen()
        let coordinator = rig.approvals()
        let challenge = try await rig.confirm(10)
        let subscription = CompanionRig.subscription()
        let subscribe = try rig.subscribe(challenge, subscription: subscription)
        rig.relay.emit(subscribe)
        try #require(await approvalEventually { rig.pushes.bodies.count == 1 })
        let practice = try #require(rig.practice())
        #expect(practice.detail.t == "practice")
        #expect(practice.detail.sid == "practice")
        #expect(practice.detail.cat == "read")
        #expect(practice.detail.digest == contentDigest(Data(practice.detail.show.utf8)))
        #expect(rig.relay.publishes(on: rig.keys.alertTopic).isEmpty)
        #expect(rig.pushes.bodies[0] == ["v": "1", "kind": "practice", "rid": practice.detail.rid])
        #expect(rig.notifications.companionStatus == .practicing)
        #expect(coordinator.waitingCount == 0)
        #expect(rig.listening.isEmpty)
        let phone = mode == "forged" ? FakePhone() : rig.phone
        if mode == "stale" { rig.clock.jumpWithoutWaking(by: 120) }
        if mode == "save-failed" { rig.store.failSave = true }
        if mode == "readback-failed" {
            let previous = rig.store.data
            rig.store.onLoad = { [weak store = rig.store] in store?.data = previous }
        }
        let answer = phone.reply(practice, decision: mode == "deny" ? "deny" : "allow")
        rig.relay.emit(answer)
        if ["allow", "deny", "save-failed"].contains(mode) {
            let expected = mode == "allow" ? "applied" : "rejected"
            try #require(await approvalEventually { rig.acknowledgements().contains { $0.r == expected } })
        }
        if mode == "readback-failed" {
            try #require(await approvalEventually { rig.notifications.state == .unavailable })
        }
        rig.relay.emit(answer)
        rig.relay.emit(subscribe)
        await approvalSettle()
        let stored = try rig.stored()
        #expect(stored.companion?.ready == (mode == "allow"))
        #expect(!stored.approvalEnabled(bucket: "claude"))
        #expect(!stored.approvalEnabled(bucket: "codex"))
        #expect(rig.acknowledgements().filter { $0.r == "applied" }.count == (mode == "allow" ? 1 : 0))
        if mode == "readback-failed" { #expect(rig.acknowledgements().isEmpty) }
        #expect(rig.responses("subscribed").count == 1)
        #expect(rig.listening.isEmpty)
    }

    @Test(arguments: [false, true])
    func upgradeKeepsLegacyDeliveryUntilTheCurrentSignedPracticeSucceeds(approvals: Bool) async throws {
        let rig = try CompanionRig()
        let source = try rig.installLegacy(approvals: approvals)
        let sourceID = try #require(source.pairingId)
        let sourceTopic = try #require(source.keys?.alertTopic)
        let originalSubscription = rig.notifications.subscription
        var departingOwners: [Set<String>] = []
        rig.notifications.onCompanionApprovalOwnersChange = { departingOwners.append($0) }

        rig.pushes.suspend = true
        defer { rig.pushes.finishPendingSend(.failed) }
        let practice = try await rig.startUpgrade(from: sourceID)
        let generation = rig.notifications.companionGeneration
        #expect(try rig.stored() == source)
        #expect(rig.notifications.subscription == originalSubscription)
        #expect(rig.notifications.companionPairingID == nil)
        #expect(rig.notifications.companionStatus == nil)
        #expect(rig.notifications.approvalLink?.config == (approvals ? source : nil))

        try rig.notifications.setAwayMinutes(9)
        try rig.notifications.setOnlyWhenAway(false)
        try rig.notifications.setSessionNameOnLockScreen(true)
        try rig.notifications.setAlertEnabled(false, bucket: "claude", moment: .attention)
        let latest = try rig.stored()
        #expect(rig.notifications.companionGeneration == generation)
        try await rig.notifications.sendTestAlert()
        #expect(rig.relay.publishes(on: sourceTopic).count == 1)
        #expect(rig.pushes.bodies.count == 1)
        #expect(departingOwners.isEmpty)

        rig.relay.emit(rig.phone.reply(practice))
        await approvalSettle()
        #expect(try rig.stored() == latest)
        #expect(rig.acknowledgements().isEmpty)
        rig.pushes.suspend = false
        rig.pushes.finishPendingSend(.accepted)

        try #require(await approvalEventually { rig.acknowledgements().map(\.r) == ["applied"] })
        let stored = try rig.stored()
        #expect(stored.companion?.ready == true)
        #expect(stored.pairingId == rig.keys.pid)
        #expect(stored.secret != source.secret)
        #expect(stored.server == RelayConfig.defaultServer)
        #expect(stored.token == nil)
        #expect(stored.phoneKey == rig.phone.publicKey)
        #expect(stored.alerts == latest.alerts)
        #expect(stored.onlyWhenAway == latest.onlyWhenAway)
        #expect(stored.awayMinutes == latest.awayMinutes)
        #expect(stored.sessionNameOnLockScreen == latest.sessionNameOnLockScreen)
        #expect(stored.categories == latest.categories)
        #expect(stored.paused == latest.paused)
        #expect(stored.approval.isEmpty)
        #expect(rig.notifications.subscription == nil)
        #expect(rig.notifications.companionUpgradeStatus == nil)
        #expect(rig.notifications.companionStatus == .ready)
        #expect(rig.notifications.didCompleteCompanionUpgrade(from: sourceID))
        #expect(rig.notifications.companionGeneration == generation)
        #expect(departingOwners == (approvals ? [Set(["claude", "codex"])] : []))
        try await rig.notifications.sendTestAlert()
        #expect(rig.relay.publishes(on: sourceTopic).count == 1)
        #expect(rig.pushes.bodies.last?["kind"] == "bellhop")
    }

    @Test(arguments: ["deny", "push-failed", "save-failed", "readback-failed", "reconnect", "pause", "sleep"])
    func upgradeCanRetryWithoutSwitchingOnAnEarlierPractice(mode: String) async throws {
        let rig = try CompanionRig()
        let source = try rig.installLegacy(approvals: true)
        let sourceID = try #require(source.pairingId)
        if mode == "push-failed" { rig.pushes.result = .failed }
        let old = try await rig.startUpgrade(from: sourceID)
        let generation = rig.notifications.companionGeneration
        switch mode {
        case "reconnect":
            rig.relay.failStream(since: "0s")
            try #require(await approvalEventually {
                rig.notifications.companionGeneration != generation && rig.clock.sleepRequests.contains(1)
            })
            rig.clock.advance(by: 1)
            try #require(await approvalEventually { rig.relay.streamCalls.count == 2 })
            rig.relay.emitOpen()
        case "pause":
            try rig.notifications.setPaused(true)
            rig.relay.emit(rig.phone.reply(old))
            rig.notifications.startCompanionUpgradePractice()
            #expect(rig.pushes.bodies.count == 1)
            try rig.notifications.setPaused(false)
            rig.relay.emitOpen()
        case "sleep":
            rig.notifications.companionSleepChanged(true)
            rig.relay.emit(rig.phone.reply(old))
            rig.notifications.startCompanionUpgradePractice()
            #expect(rig.pushes.bodies.count == 1)
            rig.notifications.companionSleepChanged(false)
            rig.relay.emitOpen()
        default:
            if mode == "save-failed" { rig.store.failSave = true }
            if mode == "readback-failed" { rig.failUpgradeReadback() }
            rig.relay.emit(rig.phone.reply(old, decision: mode == "deny" ? "deny" : "allow"))
            try #require(await approvalEventually {
                rig.notifications.companionUpgradeStatus == .practiceFailed
            })
            rig.store.failSave = false
            rig.store.onLoad = nil
            rig.pushes.result = .accepted
        }
        #expect(try rig.stored() == source)
        #expect(rig.acknowledgements().allSatisfy { $0.r != "applied" })
        rig.notifications.startCompanionUpgradePractice()
        try #require(await approvalEventually { rig.pushes.bodies.count == 2 })
        let current = try #require(rig.practice())
        #expect(current.detail.rid != old.detail.rid)
        rig.relay.emit(rig.phone.reply(old))
        rig.relay.emit(rig.phone.reply(current))
        try #require(await approvalEventually { rig.acknowledgements().last?.r == "applied" })
        #expect(rig.acknowledgements().filter { $0.r == "applied" }.map(\.rid) == [current.detail.rid])
    }

    @Test func expiredUpgradeSubscriptionNeedsANewEndpointBeforePractice() async throws {
        let rig = try CompanionRig()
        let source = try rig.installLegacy(approvals: false)
        let sourceID = try #require(source.pairingId)
        let expired = CompanionRig.subscription()
        rig.pushes.result = .expired
        let old = try await rig.startUpgrade(from: sourceID, subscription: expired)
        try #require(await approvalEventually { rig.notifications.companionUpgradeStatus == .subscriptionExpired })
        #expect(try rig.stored() == source)

        rig.pushes.result = .accepted
        let staleChallenge = try await rig.confirm(39)
        rig.relay.emit(try rig.subscribe(staleChallenge, subscription: expired))
        await approvalSettle()
        #expect(rig.notifications.companionUpgradeStatus == .subscriptionExpired)
        #expect(rig.responses("subscribed").count == 1)
        #expect(rig.pushes.bodies.count == 1)

        let newChallenge = try await rig.confirm(40)
        let renewed = CompanionRig.subscription("renewed")
        rig.relay.emit(try rig.subscribe(newChallenge, subscription: renewed))
        try #require(await approvalEventually { rig.pushes.bodies.count == 2 })
        let current = try #require(rig.practice())
        #expect(current.detail.rid != old.detail.rid)
        rig.relay.emit(rig.phone.reply(old))
        rig.relay.emit(rig.phone.reply(current))
        try #require(await approvalEventually { rig.acknowledgements().map(\.r) == ["applied"] })
        #expect(try rig.stored().companion?.subscription == renewed)
    }

    @Test(arguments: ["cancel", "stale-source", "disconnect", "failed-stop"])
    func discardedOrStoppedUpgradesCannotPromoteWithAnInFlightAllow(mode: String) async throws {
        let rig = try CompanionRig()
        let source = try rig.installLegacy(approvals: true)
        let sourceID = try #require(source.pairingId)
        rig.pushes.suspend = true
        defer { rig.pushes.finishPendingSend(.failed) }
        let practice = try await rig.startUpgrade(from: sourceID)
        rig.relay.emit(rig.phone.reply(practice))
        await approvalSettle()

        var replacement: RelayConfig? = source
        switch mode {
        case "cancel":
            rig.notifications.cancelCompanionUpgrade()
        case "stale-source":
            replacement = RelayConfig(secret: Data(repeating: 35, count: 32))
            rig.store.data = try StrictJSON.encode(replacement)
        case "disconnect":
            try rig.notifications.unpair()
            replacement = nil
        default:
            rig.store.failSave = true
            #expect(throws: PhoneNotifications.Failure.pauseFailed) { try rig.notifications.setPaused(true) }
            #expect(rig.notifications.pendingStop == .pause)
        }
        rig.pushes.finishPendingSend(.accepted)
        rig.relay.emit(rig.phone.reply(practice))
        if mode == "stale-source" {
            try #require(await approvalEventually { rig.notifications.companionUpgradeStatus == nil })
        } else {
            await approvalSettle()
        }
        #expect(rig.notifications.companionStatus == nil)
        #expect(rig.notifications.companionUpgradeStatus == (mode == "failed-stop" ? .needsPractice : nil))
        #expect(!rig.notifications.didCompleteCompanionUpgrade(from: sourceID))
        #expect(rig.acknowledgements().isEmpty)
        #expect(try rig.store.data.map { try JSONDecoder().decode(RelayConfig.self, from: $0) } == replacement)
    }

    @Test(arguments: [false, true])
    func uncertainReadbackWithholdsSuccessAndReloadNeverReplacesAnUnrelatedRecord(unrelated: Bool) async throws {
        let rig = try CompanionRig()
        let source = try rig.installLegacy(approvals: false)
        let sourceID = try #require(source.pairingId)
        let practice = try await rig.startUpgrade(from: sourceID)
        let other = RelayConfig(secret: Data(repeating: 35, count: 32))
        rig.failUpgradeReadback(replacement: unrelated ? try StrictJSON.encode(other) : nil, failRollback: !unrelated)
        rig.relay.emit(rig.phone.reply(practice))

        try #require(await approvalEventually { rig.notifications.state == .unavailable })
        #expect(rig.notifications.pairingNeedsVerification)
        #expect(rig.notifications.companionUpgradeStatus == nil)
        #expect(rig.notifications.companionPairingID == nil)
        #expect(rig.acknowledgements().isEmpty)
        if unrelated { #expect(try rig.stored() == other) }

        rig.store.onLoad = nil
        rig.store.failSave = false
        rig.notifications.reload()
        #expect(try rig.stored() == (unrelated ? other : source))
        #expect(rig.notifications.companionStatus == nil)
        #expect(!rig.notifications.pairingNeedsVerification)
        #expect(!rig.notifications.didCompleteCompanionUpgrade(from: sourceID))
    }

    @Test func upgradeCannotStageOnFreshOrStaleRecordsOrWithPrearmedCredentials() throws {
        let rig = try CompanionRig()
        let source = try rig.installLegacy(approvals: false)
        let sourceID = try #require(source.pairingId)
        var candidate = rig.candidateConfig()
        #expect(throws: PhoneNotifications.Failure.alreadyPaired) { try rig.notifications.installPairing(candidate) }
        #expect(throws: PhoneNotifications.Failure.notPaired) {
            try rig.notifications.stageCompanionUpgrade(candidate, from: "stale")
        }
        candidate.secret = source.secret
        #expect(throws: PhoneNotifications.Failure.invalidPairing) {
            try rig.notifications.stageCompanionUpgrade(candidate, from: sourceID)
        }
        candidate = rig.candidateConfig()
        candidate.approval["claude"] = true
        #expect(throws: PhoneNotifications.Failure.invalidPairing) {
            try rig.notifications.stageCompanionUpgrade(candidate, from: sourceID)
        }
        candidate = rig.candidateConfig(subscription: CompanionRig.subscription())
        #expect(throws: PhoneNotifications.Failure.invalidPairing) {
            try rig.notifications.stageCompanionUpgrade(candidate, from: sourceID)
        }
        #expect(try rig.stored() == source)
        #expect(rig.relay.streamCalls.isEmpty)
    }

    @Test func lostResponsesCanBeRetriedWithoutReplacingAReadySubscription() async throws {
        let rig = try CompanionRig()
        let original = CompanionRig.subscription()
        try rig.install(subscription: original, ready: true)
        rig.relay.emitOpen()
        let stale = try await rig.confirm(10)
        let current = try await rig.confirm(11)
        rig.relay.emit(try rig.control(["v": 1, "t": "confirm", "nonce": CompanionRig.nonce(10)]))
        rig.relay.emit(try rig.subscribe(stale, subscription: original))
        rig.relay.emit(try rig.subscribe(current, subscription: CompanionRig.subscription("replacement")))
        await approvalSettle()
        #expect(rig.responses("paired").count == 2)
        #expect(rig.responses("subscribed").isEmpty)
        let retry = try await rig.confirm(12)
        rig.relay.emit(try rig.subscribe(retry, subscription: original))
        try #require(await approvalEventually { rig.responses("subscribed").count == 1 })
        #expect(rig.notifications.companionStatus == .ready)
        #expect(try rig.stored().companion?.subscription == original)
        #expect(rig.pushes.bodies.isEmpty)
    }

    @Test func directEnrollmentInvalidatesWaitingStatusOnlyAfterSaving() async throws {
        let rig = try CompanionRig()
        try rig.install()
        rig.relay.emitOpen()
        let first = try await rig.confirm(10)
        let subscription = CompanionRig.subscription()
        final class Counter: @unchecked Sendable { var value = 0 }
        let changes = Counter()
        let initialStatus = withObservationTracking {
            rig.notifications.companionStatus
        } onChange: {
            changes.value += 1
        }
        #expect(initialStatus == .waitingForSubscription)

        rig.store.failSave = true
        rig.relay.emit(try rig.subscribe(first, subscription: subscription))
        let retry = try await rig.confirm(11)
        #expect(rig.notifications.companionStatus == .waitingForSubscription)
        #expect(rig.responses("subscribed").isEmpty)
        #expect(changes.value == 0)

        rig.store.failSave = false
        rig.relay.failPublishes { $0.topic == rig.keys.dataTopic }
        rig.relay.emit(try rig.subscribe(retry, subscription: subscription))
        try #require(await approvalEventually { rig.responses("subscribed").count == 1 })
        #expect(changes.value == 1)
        #expect(rig.notifications.companionStatus == .needsPractice)
    }

    @Test func failedSubscriptionReceiptStartsPracticeOnSuccessfulRetryOnlyOnce() async throws {
        let rig = try CompanionRig()
        try rig.install()
        rig.relay.emitOpen()
        let first = try await rig.confirm(10)
        let subscription = CompanionRig.subscription()
        rig.relay.failPublishes { $0.topic == rig.keys.dataTopic }
        rig.relay.emit(try rig.subscribe(first, subscription: subscription))
        try #require(await approvalEventually { rig.responses("subscribed").count == 1 })
        #expect(try rig.stored().companion?.subscription == subscription)
        #expect(rig.notifications.companionStatus == .needsPractice)
        #expect(rig.pushes.bodies.isEmpty)

        rig.relay.failPublishes(where: nil)
        let second = try await rig.confirm(11)
        rig.relay.emit(try rig.subscribe(second, subscription: subscription))
        try #require(await approvalEventually { rig.pushes.bodies.count == 1 })
        let practice = try #require(rig.practice())

        let third = try await rig.confirm(12)
        rig.relay.emit(try rig.subscribe(third, subscription: subscription))
        try #require(await approvalEventually { rig.responses("subscribed").count == 3 })
        #expect(rig.practice()?.detail.rid == practice.detail.rid)

        rig.relay.emit(rig.phone.reply(practice, decision: "deny"))
        try #require(await approvalEventually { rig.notifications.companionStatus == .practiceFailed })
        let fourth = try await rig.confirm(13)
        rig.relay.emit(try rig.subscribe(fourth, subscription: subscription))
        try #require(await approvalEventually { rig.responses("subscribed").count == 4 })
        #expect(rig.pushes.bodies.count == 1)
        #expect(rig.notifications.companionStatus == .practiceFailed)
        #expect(try !rig.stored().approvalEnabled(bucket: "claude"))
    }

    @Test func appearanceIsLimitedAndPausingClosesControlAndDisarmsApproval() async throws {
        let rig = try CompanionRig()
        try rig.install(subscription: CompanionRig.subscription(), ready: true)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        rig.notifications.companionAppearance = {
            AppearancePreferences(palette: .custom, finish: .mist, light: .init(rawValue: 55)!)
        }
        rig.relay.emitOpen()
        let theme = try rig.control(["v": 1, "t": "themeRequest", "nonce": CompanionRig.nonce(14)])
        rig.relay.emit(theme)
        try #require(await approvalEventually { rig.responses("theme").count == 1 })
        let response = try #require(rig.responses("theme").first)
        #expect(Set(response.keys) == ["v", "t", "nonce", "palette", "finish", "light"])
        #expect(response["palette"] as? String == "classic")
        #expect(response["finish"] as? String == "mist")
        #expect(response["light"] as? Int == 55)
        try rig.notifications.setPaused(true)
        rig.relay.emit(try rig.control(["v": 1, "t": "themeRequest", "nonce": CompanionRig.nonce(15)]))
        await approvalSettle()
        #expect(rig.responses("theme").count == 1)
        #expect(rig.notifications.approvalLink == nil)
        try rig.notifications.setPaused(false)
        #expect(rig.notifications.approvalLink?.config.approvalEnabled(bucket: "claude") == false)
    }

    @Test func expiredPushDropsTheSubscriptionAndNeverUsesNtfyAsFallback() async throws {
        let rig = try CompanionRig()
        try rig.install(subscription: CompanionRig.subscription(), ready: true)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        rig.pushes.result = .expired
        let result = try await rig.notifications.queueTestAlert().value
        #expect((try? result.get()) == nil)
        #expect(rig.notifications.companionStatus == .subscriptionExpired)
        #expect(rig.notifications.approvalLink == nil)
        #expect(try rig.stored().companion?.subscription == nil)
        #expect(try rig.stored().approval.isEmpty)
        #expect(rig.relay.publishes(on: rig.keys.alertTopic).isEmpty)
    }

    @Test func retryingAFailedTurnOffCannotTurnApprovalBackOn() throws {
        let rig = try CompanionRig()
        try rig.install(subscription: CompanionRig.subscription(), ready: true)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        try rig.notifications.setApprovalEnabled(true, bucket: "codex")
        rig.store.failSave = true
        #expect(throws: PhoneNotifications.Failure.saveFailed) {
            try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        }
        #expect(rig.notifications.companionApprovalNeedsSave(bucket: "claude"))
        #expect(rig.notifications.approvalLink?.config.approvalEnabled(bucket: "claude") == false)
        #expect(rig.notifications.approvalLink?.config.approvalEnabled(bucket: "codex") == true)
        rig.store.failSave = false
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        }
        try rig.notifications.setApprovalEnabled(false, bucket: "claude")
        #expect(!rig.notifications.companionApprovalNeedsSave(bucket: "claude"))
        #expect(try rig.stored().approvalEnabled(bucket: "claude") == false)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        #expect(try rig.stored().approvalEnabled(bucket: "claude") == true)
    }

    @Test(arguments: ["allow", "deny", "returned", "withdrawn", "local-wins", "expired-push"])
    func aRealRequestCompletesExactlyOnceWithACompanionReceipt(mode: String) async throws {
        let rig = try CompanionRig()
        try rig.install(subscription: CompanionRig.subscription(), ready: true)
        rig.relay.emitOpen()
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        if mode == "expired-push" { rig.pushes.result = .expired }
        let coordinator = rig.approvals(locally: mode == "local-wins")
        let project = TestEnv.temporaryDirectory.appendingPathComponent("companion-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        let file = project.appendingPathComponent("sample.txt")
        try Data("old text".utf8).write(to: file)
        let probe = WaiterProbe()
        probe.gone = coordinator.receive(
            ApprovalLines.waiter(tool: "Edit", input: ["file_path": file.path, "old_string": "old text",
                                                       "new_string": "updated sample"], cwd: project.path),
            finish: probe.record)
        try #require(await approvalEventually { rig.relay.streamCalls.count == 2 })
        rig.relay.emitOpen()
        try #require(await approvalEventually { rig.pushes.bodies.count == 1 })
        let opened = try #require(rig.detail())
        #expect(rig.pushes.bodies[0] == ["v": "1", "kind": "claude", "rid": opened.detail.rid])
        #expect(rig.relay.publishes(on: rig.keys.alertTopic).isEmpty)
        if mode == "returned" { rig.presence.away = false }
        if mode == "withdrawn" { probe.gone?() }
        if mode == "local-wins" {
            #expect(coordinator.decideLocally(opened.detail.rid, .deny))
        }
        let reply = rig.phone.reply(opened, decision: mode == "deny" ? "deny" : "allow")
        rig.relay.emit(reply)
        rig.relay.emit(reply)
        try #require(await approvalEventually { rig.acknowledgements().count == 1 && probe.finishes.count == 1 })
        let expectedDecisions: [ReplyDecision] = mode == "allow" ? [.allow] : (mode == "local-wins" ? [.deny] : [])
        #expect(probe.decisions == expectedDecisions)
        let expected = ["allow", "deny"].contains(mode) ? "applied" : "late"
        #expect(rig.acknowledgements().map(\.r) == [expected])
        if mode == "allow" || mode == "deny" {
            let events = rig.audit.filter { $0.event == .replyAccepted || $0.event == .decisionDelivered }
            #expect(events.map(\.event) == [.replyAccepted, .decisionDelivered])
            #expect(events.allSatisfy { $0.rid == opened.detail.rid && $0.decision == nil })
        }
    }

    @Test(arguments: [false, true])
    func controlStreamInterruptionClosesOnlyThePhoneChannel(locally: Bool) async throws {
        let rig = try CompanionRig()
        try rig.install(subscription: CompanionRig.subscription(), ready: true)
        rig.relay.emitOpen()
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        let coordinator = rig.approvals(locally: locally)
        let project = TestEnv.temporaryDirectory.appendingPathComponent("companion-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        let file = project.appendingPathComponent("sample.txt")
        try Data("sample text".utf8).write(to: file)
        let request = ApprovalLines.waiter(tool: "Read", input: ["file_path": file.path], cwd: project.path)
        let first = WaiterProbe()
        _ = coordinator.receive(request, finish: first.record)
        try #require(await approvalEventually { rig.relay.streamCalls.count == 2 })
        rig.relay.emitOpen()
        try #require(await approvalEventually { rig.pushes.bodies.count == 1 })
        let old = try #require(rig.detail())

        let generation = rig.notifications.companionGeneration
        rig.relay.failStream(since: "0s")
        try #require(await approvalEventually {
            rig.acknowledgements().count == 1 && rig.relay.streamsEnded == 2
        })
        #expect(rig.notifications.companionGeneration != generation)
        #expect(rig.acknowledgements().map(\.r) == ["late"])
        #expect(coordinator.localRequests.map(\.id) == (locally ? [old.detail.rid] : []))
        #expect(locally ? first.finishes.isEmpty : first.unanswered)

        try #require(await approvalEventually { rig.clock.sleepRequests.contains(1) })
        rig.clock.advance(by: 1)
        try #require(await approvalEventually { rig.relay.streamCalls.count == 3 })
        rig.relay.emitOpen()

        let second = WaiterProbe()
        _ = coordinator.receive(request, finish: second.record)
        try #require(await approvalEventually { rig.relay.streamCalls.count == 4 })
        rig.relay.emitOpen()
        try #require(await approvalEventually { rig.pushes.bodies.count == 2 })
        let current = try #require(rig.detail())
        #expect(current.detail.rid != old.detail.rid)
        rig.relay.emit(rig.phone.reply(old))
        rig.relay.emit(rig.phone.reply(current))
        try #require(await approvalEventually { second.decisions == [.allow] })
        try #require(await approvalEventually { rig.acknowledgements().count == 2 })
        #expect(rig.acknowledgements().map(\.r) == ["late", "applied"])
        if locally {
            #expect(first.finishes.isEmpty)
            #expect(coordinator.decideLocally(old.detail.rid, .deny))
            #expect(first.decisions == [.deny])
        } else {
            #expect(first.unanswered)
        }
    }

    @Test func anArmedPairingRefusesShellAndNonReadEditTools() async throws {
        let rig = try CompanionRig()
        try rig.install(subscription: CompanionRig.subscription(), ready: true)
        try rig.notifications.setApprovalEnabled(true, bucket: "claude")
        let coordinator = rig.approvals()
        for tool in ["Bash", "WebFetch", "shell_command"] {
            let probe = WaiterProbe()
            _ = coordinator.receive(ApprovalLines.waiter(tool: tool, input: [:], cwd: "/sample"), finish: probe.record)
            #expect(probe.unanswered)
        }
        #expect(rig.relay.streamCalls.count == 1)
        #expect(rig.relay.published.isEmpty)
        #expect(rig.pushes.bodies.isEmpty)
    }

    @Test func theWebFixtureOpensOnlyWithTheExpectedSigningKey() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/remote/app/interop.json")
        let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: source)) as? [String: Any])
        let secret = try #require(Base64URL.decode(fixture["deriveInput"] as? String ?? ""))
        let key = try #require(Base64URL.decode(fixture["publicKey"] as? String ?? ""))
        let keys = try RelayKeys(secret: secret)
        let envelope = try #require(fixture["envelope"] as? [String: Any])
        let body = String(decoding: try JSONSerialization.data(withJSONObject: envelope), as: UTF8.self)
        let nonce = try #require((fixture["confirm"] as? [String: Any])?["nonce"] as? String)
        #expect(CompanionControl.open(ApprovalLines.ntfy(message: body), keys: keys, phoneKey: key) == .confirm(nonce: nonce))
        #expect(CompanionControl.open(ApprovalLines.ntfy(message: body), keys: keys, phoneKey: FakePhone().publicKey) == nil)
        let pairedBox = try #require(fixture["pairedBox"] as? String)
        let paired = try RelayBox.open(pairedBox, key: keys.encKey, pid: keys.pid, kind: .companion)
        let pairedFields = try #require(JSONSerialization.jsonObject(with: paired) as? [String: Any])
        #expect(pairedFields["nonce"] as? String == nonce)
    }

    @Test func onlyCompanionEnvelopesMayUseTheExtendedReplyLimit() throws {
        let rig = try CompanionRig()
        let challenge = CompanionRig.nonce(54)
        let subscription = CompanionRig.subscription(String(repeating: "a", count: 1_450))
        let line = try rig.subscribe(challenge, subscription: subscription)
        #expect(NtfyLine.body(line) == nil)
        #expect(Hello.parse(line: line) == nil)
        #expect(Reply.parse(line: line) == nil)
        #expect(CompanionControl.open(line, keys: rig.keys, phoneKey: rig.phone.publicKey)
                == .subscribe(challenge: challenge, subscription))

        let body = try #require(NtfyLine.companionBody(line))
        let duplicate = String(decoding: body.dropLast(), as: UTF8.self) + #","t":"companion"}"#
        #expect(CompanionControl.open(ApprovalLines.ntfy(message: duplicate), keys: rig.keys, phoneKey: rig.phone.publicKey) == nil)
        let missing = try rig.control(["v": 1, "t": "confirm"])
        let extra = try rig.control(["v": 1, "t": "confirm", "nonce": challenge, "approval": true])
        let padded = try rig.control(["v": 1, "t": "confirm", "nonce": challenge + "="])
        let boolean = try rig.control(["v": true, "t": "confirm", "nonce": challenge])
        for invalid in [missing, extra, padded, boolean] {
            #expect(CompanionControl.open(invalid, keys: rig.keys, phoneKey: rig.phone.publicKey) == nil)
        }
    }
}

@MainActor
final class CompanionRig {
    final class Pushes {
        var bodies: [[String: String]] = []
        var result: WebPushResult = .accepted
        var counter: UInt8 = 20
        var suspend = false
        var pending: CheckedContinuation<WebPushResult, Never>?

        func finishPendingSend(_ result: WebPushResult) {
            let send = pending
            pending = nil
            send?.resume(returning: result)
        }
    }

    let clock = ManualScheduler()
    let relay = FakeRelayTransport()
    let phone = FakePhone()
    let store = MemorySecretStore()
    let presence = SettablePresence()
    let pushes = Pushes()
    let notifications: PhoneNotifications
    var listening: [Bool] = []
    var audit: [RelayAuditEntry] = []
    var keys: RelayKeys { phone.keys }

    init() throws {
        let (clock, relay, pushes) = (clock, relay, pushes)
        notifications = PhoneNotifications(secrets: store, presence: presence, clock: clock,
                                           makeTransport: { _, _ in relay }, sleep: { try await clock.sleep($0) },
                                           companionRandom: {
                                               pushes.counter += 1
                                               return Data(repeating: pushes.counter, count: $0)
                                           }, companionSender: { _, _, data in
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            pushes.bodies.append(json?.mapValues { String(describing: $0) } ?? [:])
            if pushes.suspend { return await withCheckedContinuation { pushes.pending = $0 } }
            return pushes.result
        })
    }

    static func nonce(_ byte: UInt8) -> String { Base64URL.encode(Data(repeating: byte, count: 16)) }

    static func subscription(_ token: String = "synthetic") -> WebPushSubscription {
        WebPushSubscription(endpoint: "https://web.push.apple.com/\(token)",
                            p256dh: Base64URL.encode(P256.KeyAgreement.PrivateKey().publicKey.x963Representation),
                            auth: nonce(12))
    }

    func candidateConfig(subscription: WebPushSubscription? = nil, ready: Bool = false) -> RelayConfig {
        var config = RelayConfig(secret: RelayVectors.secret, phoneKey: phone.publicKey)
        config.pageURL = PhonePairing.companionURL.absoluteString
        config.companion = CompanionEnrollment(vapidKey: P256.Signing.PrivateKey().rawRepresentation,
                                               subscription: subscription, practiced: ready)
        return config
    }

    func install(subscription: WebPushSubscription? = nil, ready: Bool = false) throws {
        let config = candidateConfig(subscription: subscription, ready: ready)
        if ready {
            store.data = try StrictJSON.encode(config)
            notifications.reload()
        } else {
            #expect(try notifications.installPairing(config) == .verified)
        }
    }

    func installLegacy(approvals: Bool) throws -> RelayConfig {
        var config = RelayConfig(secret: Data(repeating: 33, count: 32),
                                 phoneKey: approvals ? RelayTestPhone().publicKey : nil)
        config.server = "https://legacy.example"
        config.token = "synthetic"
        config.categories = ["read": false]
        if approvals { config.approval = ["claude": true, "codex": true] }
        try #require(notifications.installPairing(config) == .verified)
        return config
    }

    func startUpgrade(from sourceID: String, subscription: WebPushSubscription? = nil) async throws -> FakePhone.Opened {
        try notifications.stageCompanionUpgrade(candidateConfig(), from: sourceID)
        relay.emitOpen()
        let challenge = try await confirm(38)
        relay.emit(try subscribe(challenge, subscription: subscription ?? Self.subscription()))
        try #require(await approvalEventually { pushes.bodies.count == 1 && (!pushes.suspend || pushes.pending != nil) })
        return try #require(practice())
    }

    func failUpgradeReadback(replacement: Data? = nil, failRollback: Bool = false) {
        var loads = 0
        var attempted: Data?
        store.onLoad = { [weak store] in
            guard let store else { return }
            loads += 1
            switch loads {
            case 2:
                attempted = store.data
                store.data = replacement ?? Data()
            case 3:
                if replacement == nil { store.data = attempted }
                if failRollback { store.failSave = true }
            default: break
            }
        }
    }

    func stored() throws -> RelayConfig {
        try JSONDecoder().decode(RelayConfig.self, from: #require(store.data))
    }

    func approvals(locally: Bool = false) -> ApprovalCoordinator {
        let coordinator = ApprovalCoordinator(
            notifications: notifications, presence: presence, clock: clock, sleep: { [clock] in try await clock.sleep($0) },
            title: { _ in "Private title" }, audit: { [weak self] in self?.audit.append($0) },
            setListening: { [weak self] in self?.listening.append($0) },
            local: { _ in locally }, sessionKnown: { _, _ in true })
        coordinator.start()
        return coordinator
    }

    func control(_ fields: [String: Any], signer: RelayTestPhone? = nil) throws -> Data {
        let box = try #require(CompanionControl.box(fields, keys: keys))
        let key = signer?.key ?? phone.signer.key
        let sig = try key.signature(for: CompanionControl.signedMessage(pid: keys.pid, box: box))
        let body: [String: Any] = ["v": 1, "t": "companion", "p": keys.pid, "box": box,
                                   "sig": Base64URL.encode(sig.rawRepresentation)]
        return ApprovalLines.ntfy(message: String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
    }

    func confirm(_ byte: UInt8) async throws -> String {
        let nonce = Self.nonce(byte)
        relay.emit(try control(["v": 1, "t": "confirm", "nonce": nonce]))
        func response() -> [String: Any]? { responses("paired").last { $0["nonce"] as? String == nonce } }
        try #require(await approvalEventually { response() != nil })
        return try #require(response()?["challenge"] as? String)
    }

    func subscribe(_ challenge: String, subscription: WebPushSubscription) throws -> Data {
        try control(["v": 1, "t": "subscribe", "challenge": challenge, "endpoint": subscription.endpoint,
                     "p256dh": subscription.p256dh, "auth": subscription.auth])
    }

    func responses(_ type: String) -> [[String: Any]] {
        relay.publishes(on: keys.dataTopic).compactMap { item in
            guard let box = item.message,
                  let decoded = try? RelayBox.open(box, key: keys.encKey, pid: keys.pid, kind: .companion),
                  let values = (try? JSONSerialization.jsonObject(with: decoded)) as? [String: Any],
                  values["t"] as? String == type else { return nil }
            return values
        }
    }

    func acknowledgements() -> [Ack] {
        relay.publishes(on: keys.dataTopic).compactMap {
            guard let message = $0.message else { return nil }
            return Ack.parse(body: Data(message.utf8), keys: keys)
        }
    }

    func detail() -> FakePhone.Opened? {
        relay.publishes(on: keys.dataTopic).compactMap { $0.message.flatMap(phone.open) }.last
    }

    func practice() -> FakePhone.Opened? {
        relay.publishes(on: keys.dataTopic).compactMap { item -> FakePhone.Opened? in
            guard let box = item.message,
                  let plain = try? RelayBox.open(box, key: keys.encKey, pid: keys.pid, kind: .practice),
                  let detail = try? JSONDecoder().decode(RequestDetail.self, from: plain) else { return nil }
            return FakePhone.Opened(detail: detail, ct: contentDigest(plain))
        }.last
    }
}

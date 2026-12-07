import Foundation
import Observation
import Testing
@testable import Bellhop

@MainActor
@Suite(.timeLimit(.minutes(1))) struct PhonePairingTests {
    private let keys = try! RelayKeys(secret: RelayVectors.secret)

    @Test func opensStreamAndCommitsBeforeShowingQRThenConfirmsAfterReveal() async throws {
        let commitGate = PairingGate()
        let revealGate = PairingGate()
        let transport = PairingTransport(gates: [commitGate, revealGate])
        let clock = PairingClock()
        let pairing = makePairing(with: [transport], clock: clock)
        defer { pairing.cancel(); commitGate.release(); revealGate.release() }
        pairing.startQR()

        #expect(pairing.state == .preparing)
        #expect(pairing.confirm() == nil)
        #expect(transport.subscription == .init(topic: keys.replyTopic, since: "30s"))
        #expect(transport.published.isEmpty)

        transport.open()
        try await transport.waitForChange { $0.published.count == 1 }
        let commit = transport.published[0]
        #expect(commit.topic == keys.dataTopic)
        #expect(commit.fields == ["message"])
        #expect(PairingHandshake.openCommit(commit.message, keys: keys) == RelayVectors.commitment)
        #expect(pairing.state == .preparing)
        #expect(pairing.confirm() == nil)

        // Processing a reply checks the deadline on the main actor. Wait for that read
        // while the commitment is still suspended, then check for a queued reveal.
        let (replyReads, signalReplyRead) = AsyncStream<Void>.makeStream()
        clock.onRead = {
            signalReplyRead.yield(())
            signalReplyRead.finish()
        }
        transport.yield(try sealedHelloLine(nonce: Data(repeating: 19, count: 32)))
        var reads = replyReads.makeAsyncIterator()
        try #require(await reads.next() != nil)
        clock.onRead = nil

        commitGate.release()
        let url = try await scanURL(pairing)
        #expect(transport.published.count == 1)
        #expect(url.absoluteString == RelayConfig.defaultPageURL + "#v=1&s=" + Base64URL.encode(RelayVectors.secret))
        #expect(pairing.confirm() == nil)

        transport.yield(Data("invalid".utf8))
        transport.yield(try helloLine(pid: "0000000000000000"))
        transport.yield(try helloLine(box: "invalid"))
        transport.yield(try helloLine())
        try await transport.waitForChange { $0.published.count == 2 }
        let reveal = transport.published[1]
        #expect(reveal.topic == keys.dataTopic)
        #expect(reveal.fields == ["message"])
        #expect(PairingHandshake.openReveal(reveal.message, keys: keys) == RelayVectors.nMac)
        #expect(pairing.state == .connected)
        #expect(pairing.confirm() == nil)

        revealGate.release()
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        let config = try #require(pairing.confirm())
        #expect(config.secret == RelayVectors.secret)
        #expect(config.phoneKey == Base64URL.decode(RelayVectors.phoneKey))
        #expect(config.approval.isEmpty)
        #expect(pairing.state == .idle)
        #expect(pairing.confirm() == nil)
        try await transport.waitForChange { $0.closed }
    }

    @Test func customQRUsesBrowserFragmentEncoding() async throws {
        let transport = PairingTransport()
        var accessedServer: URL?
        var accessedToken: String?
        let pairing = makePairing(with: [transport], onConnect: { server, token in
            accessedServer = server
            accessedToken = token
        })
        defer { pairing.cancel() }
        let server = "https://relay.example:444/base%2Bpath"
        let page = "https://page.example/remote/"
        let token = "fixture+&=%#"
        pairing.startQR(options: .init(server: " HTTPS://Relay.Example:444/base%2Bpath// ", token: token, pageURL: page))
        transport.open()
        let link = try await scanURL(pairing)
        let fragment = "#v=1&s=\(Base64URL.encode(RelayVectors.secret))"
            + "&u=https%3A%2F%2Frelay.example%3A444%2Fbase%252Bpath&t=fixture%2B%26%3D%25%23"

        #expect(link.absoluteString == page + fragment)
        #expect(accessedServer?.absoluteString == server)
        #expect(accessedToken == token)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        let config = try #require(pairing.confirm())
        #expect(config.server == server)
        #expect(config.pageURL == page)
        #expect(config.token == token)
    }

    @Test(arguments: [false, true]) func secondDeviceAbortsAndReplayDoesNotRestartReveal(afterReveal: Bool) async throws {
        let gate = PairingGate()
        let transport = PairingTransport(gates: [nil, gate])
        let timers = PairingTimers()
        let pairing = makePairing(with: [transport], sleep: timers.sleep)
        defer { pairing.cancel(); gate.release(); timers.releaseAll() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)

        let first = try helloLine()
        transport.yield(first)
        try await transport.waitForChange { $0.published.count == 2 }
        transport.yield(first)
        transport.yield(try sealedHelloLine(nonce: RelayVectors.nPhone))

        if afterReveal {
            gate.release()
            try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
            try await timers.waitForCalls(2)
            // A replay after the number is shown must not restart the compare limit again.
            transport.yield(first)
            await settle()
            #expect(pairing.state == .compare(code: RelayVectors.code))
        }
        #expect(timers.delays.count == (afterReveal ? 2 : 1))
        transport.yield(try sealedHelloLine(nonce: Data(repeating: 19, count: 32)))
        try await waitForState(pairing) { $0 == .failed(.multipleDevices) }
        #expect(timers.delays.count == (afterReveal ? 2 : 1))
        #expect(pairing.confirm() == nil)
        #expect(transport.published.count == 2)
        try await transport.waitForChange { $0.closed }
    }

    @Test(arguments: [(0, PhonePairing.Failure.unreachable), (1, PhonePairing.Failure.interrupted)])
    func publishFailureNeverAllowsConfirmation(publication: Int, failure: PhonePairing.Failure) async throws {
        let transport = PairingTransport(failedPublication: publication)
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        if publication == 1 {
            _ = try await scanURL(pairing)
            transport.yield(try helloLine())
        }

        try await waitForState(pairing) { $0 == .failed(failure) }
        #expect(pairing.confirm() == nil)
        #expect(transport.published.count == publication + 1)
        try await transport.waitForChange { $0.closed }
    }

    @Test func streamFailureClosesConfirmation() async throws {
        let transport = PairingTransport()
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        transport.fail()

        try await waitForState(pairing) { $0 == .failed(.interrupted) }
        #expect(pairing.confirm() == nil)
    }

    @Test func replyFloodClosesConfirmation() async throws {
        let transport = PairingTransport()
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        for _ in 0..<65 { transport.yield(Data("invalid".utf8)) }

        try await waitForState(pairing) { $0 == .failed(.interrupted) }
        #expect(pairing.confirm() == nil)
        try await transport.waitForChange { $0.closed }
    }

    @Test func expiresWithNoPhoneAndClosesTheStream() async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let timer = PairingGate()
        var delay: TimeInterval?
        let pairing = makePairing(with: [transport], clock: clock, sleep: { interval in
            delay = interval
            await timer.wait()
        })
        defer { pairing.cancel(); timer.release() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)

        clock.uptime = 120
        timer.release()

        try await waitForState(pairing) { $0 == .failed(.expired) }
        #expect(delay == 120)
        try await transport.waitForChange { $0.closed }
        #expect(pairing.confirm() == nil)
    }

    @Test func deadlineAlreadyPassedWhenPressingConfirm() async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let pairing = makePairing(with: [transport], clock: clock)
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        clock.uptime = 120

        #expect(pairing.confirm() == nil)
        #expect(pairing.state == .failed(.expired))
    }

    @Test func cancellationAndRenewalDiscardOldHelloAndInFlightReveal() async throws {
        let oldReveal = PairingGate()
        let oldTransport = PairingTransport(gates: [nil, oldReveal])
        let renewed = PairingTransport()
        let newSecret = Data(0x60..<0x80)
        let newNonce = Data(0x80..<0xA0)
        let newKeys = try RelayKeys(secret: newSecret)
        let pairing = makePairing(with: [oldTransport, renewed], values: [RelayVectors.secret, RelayVectors.nMac, newSecret, newNonce])
        defer { pairing.cancel(); oldReveal.release() }
        pairing.startQR()
        oldTransport.open()
        let oldURL = try await scanURL(pairing)
        oldTransport.yield(try helloLine())
        try await oldTransport.waitForChange { $0.published.count == 2 }

        pairing.cancel()
        #expect(pairing.state == .idle)
        #expect(pairing.confirm() == nil)
        try await oldTransport.waitForChange { $0.closed }

        pairing.startQR()
        renewed.open()
        let newURL = try await scanURL(pairing)
        #expect(newURL != oldURL)
        #expect(renewed.subscription?.topic == newKeys.replyTopic)
        #expect(renewed.published.first?.topic == newKeys.dataTopic)

        oldReveal.release()
        try await oldTransport.waitForChange { $0.completed == 2 }
        renewed.yield(try helloLine())
        renewed.yield(try sealedHelloLine(nonce: RelayVectors.nPhone, keys: newKeys))
        let publicKey = try #require(Base64URL.decode(RelayVectors.phoneKey))
        let newCode = try #require(PairingCode.code(nMac: newNonce, nPhone: RelayVectors.nPhone, phoneKey: publicKey))
        try await waitForState(pairing) { $0 == .compare(code: newCode) }
        #expect(renewed.published.count == 2)
        #expect(pairing.confirm()?.secret == newSecret)
    }

    @Test func manualPairingNeedsNoPageOrTransportAndRotatesTopics() throws {
        let otherSecret = Data(0x20..<0x40)
        let clock = PairingClock()
        let pairing = makePairing(with: [], clock: clock, values: [RelayVectors.secret, otherSecret])
        defer { pairing.cancel() }
        pairing.startManual(options: .init(server: "https://ntfy.sh:443///", token: "", pageURL: ""))

        let setup = PhonePairing.ManualSetup(server: RelayConfig.defaultServer, topic: keys.alertTopic)
        #expect(pairing.state == .manual(setup))
        clock.uptime = 120
        let config = try #require(pairing.confirm())
        #expect(config.secret == RelayVectors.secret)
        #expect(config.server == setup.server)
        #expect(config.pageURL == RelayConfig.defaultPageURL)
        #expect(config.token == nil)
        #expect(config.phoneKey == nil)
        #expect(!config.canApprove)
        #expect(config.approval.isEmpty)
        #expect(pairing.state == .idle)

        pairing.startManual()
        let second = try #require(pairing.confirm())
        #expect(second.secret == otherSecret)
        #expect(second.keys?.alertTopic != config.keys?.alertTopic)
        #expect(!second.canApprove)
    }

    @Test func manualCancellationClearsTopicAndConfig() {
        let pairing = makePairing(with: [])
        pairing.startManual()
        pairing.cancel()
        #expect(pairing.state == .idle)
        #expect(pairing.confirm() == nil)
    }

    @Test(arguments: ["http://relay.example", "https://", "https://test@relay.example", "https://relay.example?cfg=1",
                      "https://relay.example#somewhere", "https://relay.example\\other.example", "https://relay.example:65536"])
    func serverMustBePlainHTTPS(server: String) {
        let pairing = makePairing(with: [])
        pairing.startManual(options: .init(server: server))
        #expect(pairing.state == .failed(.invalidServer))
        #expect(pairing.confirm() == nil)
    }

    @Test func validatesQRPageTokenAndGeneratedMaterialsBeforeConnecting() {
        let pairing = makePairing(with: [])
        pairing.startQR(options: .init(pageURL: "https://page.example/#existing"))
        #expect(pairing.state == .failed(.invalidPage))
        pairing.startManual(options: .init(token: "fixture\r\ninvalid"))
        #expect(pairing.state == .failed(.invalidToken))

        let badSeed = makePairing(with: [], values: [Data()])
        badSeed.startManual()
        #expect(badSeed.state == .failed(.setup))
        let badNonce = makePairing(with: [], values: [RelayVectors.secret, Data()])
        badNonce.startQR()
        #expect(badNonce.state == .failed(.setup))
    }

    // MARK: Connected

    @Test func connectedSitsBetweenTheScanAndTheNumberAndOffersNoConfirmation() async throws {
        let revealGate = PairingGate()
        let transport = PairingTransport(gates: [nil, revealGate])
        var comparisons = 0
        let pairing = makePairing(with: [transport])
        pairing.onComparison = { comparisons += 1 }
        defer { pairing.cancel(); revealGate.release() }
        pairing.startQR()
        #expect(pairing.state == .preparing)
        transport.open()
        _ = try await scanURL(pairing)

        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .connected }
        try await transport.waitForChange { $0.published.count == 2 }
        #expect(pairing.confirm() == nil)
        #expect(pairing.state == .connected)
        #expect(comparisons == 0)

        revealGate.release()
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        #expect(comparisons == 1)
    }

    @Test func aHelloBeforeTheScanIsShownIsNotAcceptedAsConnected() async throws {
        let commitGate = PairingGate()
        let transport = PairingTransport(gates: [commitGate])
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel(); commitGate.release() }
        pairing.startQR()
        transport.open()
        try await transport.waitForChange { $0.published.count == 1 }

        transport.yield(try helloLine())
        await settle()

        #expect(pairing.state == .preparing)
        #expect(transport.published.count == 1)
    }

    // MARK: Unreachable and interrupted

    @Test(arguments: [true, false]) func aStreamThatNeverOpensIsUnreachable(fails: Bool) async throws {
        let transport = PairingTransport()
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        #expect(pairing.state == .preparing)

        if fails { transport.fail() } else { transport.finish() }

        try await waitForState(pairing) { $0 == .failed(.unreachable) }
        #expect(transport.published.isEmpty)
        #expect(pairing.confirm() == nil)
        try await transport.waitForChange { $0.closed }
    }

    @Test func aTransportThatCannotBeBuiltIsUnreachable() {
        let pairing = makePairing(with: [])
        pairing.startQR()
        #expect(pairing.state == .failed(.unreachable))
        #expect(pairing.confirm() == nil)
    }

    @Test func aReplyFloodBeforeTheScanIsInterruptedNotUnreachable() async throws {
        let transport = PairingTransport()
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        for _ in 0..<65 { transport.yield(Data("invalid".utf8)) }

        try await waitForState(pairing) { $0 == .failed(.interrupted) }
        try await transport.waitForChange { $0.closed }
    }

    @Test(arguments: [PhonePairing.State.scan(URL(string: "https://pairing.example/")!), .connected, .compare(code: RelayVectors.code)])
    func aStreamThatEndsAfterTheScanIsInterrupted(stage: PhonePairing.State) async throws {
        let revealGate = PairingGate()
        let transport = PairingTransport(gates: [nil, revealGate])
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel(); revealGate.release() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        switch stage {
        case .connected:
            transport.yield(try helloLine())
            try await waitForState(pairing) { $0 == .connected }
        case .compare:
            revealGate.release()
            transport.yield(try helloLine())
            try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        default: break
        }

        transport.finish()

        try await waitForState(pairing) { $0 == .failed(.interrupted) }
        #expect(pairing.confirm() == nil)
        try await transport.waitForChange { $0.closed }
    }

    @Test func aFailedRevealPublishIsInterruptedWhileConnected() async throws {
        let transport = PairingTransport(failedPublication: 1)
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())

        try await waitForState(pairing) { $0 == .failed(.interrupted) }
        #expect(pairing.confirm() == nil)
    }

    @Test func aReplyFloodWhileConnectedIsInterrupted() async throws {
        let revealGate = PairingGate()
        let transport = PairingTransport(gates: [nil, revealGate])
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel(); revealGate.release() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .connected }

        for _ in 0..<65 { transport.yield(Data("invalid".utf8)) }

        try await waitForState(pairing) { $0 == .failed(.interrupted) }
    }

    @Test func aRetryAfterEveryFailureIsANewAttemptWithANewCode() async throws {
        let first = PairingTransport()
        let second = PairingTransport()
        let newSecret = Data(0x60..<0x80)
        let pairing = makePairing(with: [first, second],
                                  values: [RelayVectors.secret, RelayVectors.nMac, newSecret, Data(0x80..<0xA0)])
        defer { pairing.cancel() }
        pairing.startQR()
        first.open()
        let oldURL = try await scanURL(pairing)
        first.fail()
        try await waitForState(pairing) { $0 == .failed(.interrupted) }

        pairing.startQR()
        second.open()
        let newURL = try await scanURL(pairing)
        #expect(newURL != oldURL)
        #expect(second.subscription?.topic == (try RelayKeys(secret: newSecret)).replyTopic)
    }

    @Test func theFailuresReadDifferentlyAndNameTheirCause() {
        let unreachable = PhonePairing.Failure.unreachable.localizedDescription
        let interrupted = PhonePairing.Failure.interrupted.localizedDescription
        #expect(unreachable != interrupted)
        #expect(unreachable.contains("internet connection"))
        #expect(interrupted.contains("Nothing was paired"))
        // A failure on this Mac names neither the network nor scanning.
        let setup = PhonePairing.Failure.setup.localizedDescription
        #expect(!setup.localizedCaseInsensitiveContains("internet") && !setup.localizedCaseInsensitiveContains("scan"))
        #expect(!setup.localizedCaseInsensitiveContains("network") && setup != interrupted)
        #expect(PhonePairing.Failure.expired.localizedDescription.contains("expired"))
        #expect(PhonePairing.Failure.multipleDevices.localizedDescription.contains("More than one"))
    }

    // MARK: Expiry

    @Test func expiresBeforeTheScanIsShown() async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let timers = PairingTimers()
        let pairing = makePairing(with: [transport], clock: clock, sleep: timers.sleep)
        defer { pairing.cancel(); timers.releaseAll() }
        pairing.startQR()
        #expect(pairing.state == .preparing)

        clock.uptime = 120
        timers.release(0)

        try await waitForState(pairing) { $0 == .failed(.expired) }
        try await transport.waitForChange { $0.closed }
        #expect(pairing.confirm() == nil)
    }

    @Test func expiresWhileConnectedWithoutRestartingTheLimit() async throws {
        let revealGate = PairingGate()
        let transport = PairingTransport(gates: [nil, revealGate])
        let clock = PairingClock()
        let timers = PairingTimers()
        let pairing = makePairing(with: [transport], clock: clock, sleep: timers.sleep)
        defer { pairing.cancel(); revealGate.release(); timers.releaseAll() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        clock.uptime = 100
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .connected }
        try await timers.waitForCalls(1)

        clock.uptime = 120
        timers.release(0)

        try await waitForState(pairing) { $0 == .failed(.expired) }
        #expect(timers.delays == [120])
        revealGate.release()
        try await transport.waitForChange { $0.completed == 2 }
        await settle()
        #expect(pairing.state == .failed(.expired))
        #expect(pairing.confirm() == nil)
    }

    @Test func theCompareStepGetsItsOwnTwoMinutes() async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let timers = PairingTimers()
        let pairing = makePairing(with: [transport], clock: clock, sleep: timers.sleep)
        defer { pairing.cancel(); timers.releaseAll() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        clock.uptime = 100
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        try await timers.waitForCalls(2)
        #expect(timers.delays == [120, 120])

        // 120 s after the scan, but only 25 s after the number.
        clock.uptime = 125
        timers.release(0)
        await settle()
        #expect(pairing.state == .compare(code: RelayVectors.code))

        clock.uptime = 219
        #expect(pairing.state == .compare(code: RelayVectors.code))

        clock.uptime = 220
        timers.release(1)
        try await waitForState(pairing) { $0 == .failed(.expired) }
        try await transport.waitForChange { $0.closed }
        #expect(pairing.confirm() == nil)
    }

    @Test(arguments: [(119.0, true), (120.0, false)])
    func confirmHonoursTheCompareLimitCountedFromTheNumber(elapsed: TimeInterval, confirms: Bool) async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let pairing = makePairing(with: [transport], clock: clock)
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        clock.uptime = 100
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        clock.uptime = 100 + elapsed

        let config = pairing.confirm()
        #expect((config != nil) == confirms)
        #expect(pairing.state == (confirms ? .idle : .failed(.expired)))
        #expect(config?.phoneKey == (confirms ? Base64URL.decode(RelayVectors.phoneKey) : nil))
    }

    @Test func aSecondDeviceStillEndsTheCompareStepAfterItsLimitWasRestarted() async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let pairing = makePairing(with: [transport], clock: clock)
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        clock.uptime = 100
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        clock.uptime = 150
        transport.yield(try sealedHelloLine(nonce: Data(repeating: 19, count: 32)))

        try await waitForState(pairing) { $0 == .failed(.multipleDevices) }
        #expect(pairing.confirm() == nil)
    }

    // MARK: The phone's side, as the Mac sees it

    @Test func theMacSavesOnConfirmWhetherOrNotThePhoneEverConfirmed() async throws {
        let transport = PairingTransport()
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        // The phone sends nothing after "They Match", so the Mac has no way to wait for it.
        #expect(transport.published.count == 2)
        #expect(pairing.confirm()?.phoneKey == Base64URL.decode(RelayVectors.phoneKey))
        #expect(pairing.state == .idle)
    }

    @Test func aPhoneThatNeverConfirmsLeavesNothingSavedWhenTheMacDoesNotConfirmEither() async throws {
        let transport = PairingTransport()
        let clock = PairingClock()
        let timers = PairingTimers()
        let pairing = makePairing(with: [transport], clock: clock, sleep: timers.sleep)
        defer { pairing.cancel(); timers.releaseAll() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        try await timers.waitForCalls(2)

        clock.uptime = 120
        timers.release(1)

        try await waitForState(pairing) { $0 == .failed(.expired) }
        #expect(pairing.confirm() == nil)
        #expect(transport.published.count == 2)
    }

    @Test func theyDifferLeavesTheMacComparingUntilItIsCancelled() async throws {
        let transport = PairingTransport()
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel() }
        pairing.startQR()
        transport.open()
        _ = try await scanURL(pairing)
        transport.yield(try helloLine())
        try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }

        // "They Differ" publishes nothing, so the Mac sees nothing and waits for its own Cancel.
        await settle()
        #expect(pairing.state == .compare(code: RelayVectors.code))
        #expect(transport.published.count == 2)

        pairing.cancel()

        #expect(pairing.state == .idle)
        #expect(pairing.confirm() == nil)
        try await transport.waitForChange { $0.closed }
    }

    // MARK: Cancel at each step

    enum Step: CaseIterable { case preparing, scan, connected, compare, manual }

    @Test(arguments: Step.allCases) func cancelAtEveryStepDiscardsTheAttempt(step: Step) async throws {
        let revealGate = PairingGate()
        let transport = PairingTransport(gates: [nil, revealGate])
        let pairing = makePairing(with: [transport])
        defer { pairing.cancel(); revealGate.release() }
        switch step {
        case .manual:
            pairing.startManual()
        case .preparing:
            pairing.startQR()
        case .scan:
            pairing.startQR()
            transport.open()
            _ = try await scanURL(pairing)
        case .connected:
            pairing.startQR()
            transport.open()
            _ = try await scanURL(pairing)
            transport.yield(try helloLine())
            try await waitForState(pairing) { $0 == .connected }
        case .compare:
            pairing.startQR()
            transport.open()
            _ = try await scanURL(pairing)
            revealGate.release()
            transport.yield(try helloLine())
            try await waitForState(pairing) { $0 == .compare(code: RelayVectors.code) }
        }

        pairing.cancel()

        #expect(pairing.state == .idle)
        #expect(pairing.confirm() == nil)
        if step != .manual { try await transport.waitForChange { $0.closed } }

        // A late reveal completion or reply does not bring the attempt back.
        revealGate.release()
        transport.yield(try helloLine())
        await settle()
        #expect(pairing.state == .idle)
        #expect(pairing.confirm() == nil)
    }

    private func settle() async {
        for _ in 0..<5 { await Task.yield() }
    }

    private func makePairing(with transports: [PairingTransport], clock: PairingClock = PairingClock(),
                             values: [Data] = [RelayVectors.secret, RelayVectors.nMac],
                             sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                             onConnect: @escaping (URL, String?) -> Void = { _, _ in }) -> PhonePairing {
        var servers = transports.makeIterator()
        var randomValues = values.makeIterator()
        return PhonePairing(clock: clock, randomBytes: { randomValues.next() ?? Data() }, sleep: sleep,
                            makeTransport: { server, token in
            onConnect(server, token)
            guard let transport = servers.next() else { throw PairingTransport.Offline() }
            return transport
        })
    }

    private func scanURL(_ pairing: PhonePairing) async throws -> URL {
        try await waitForState(pairing) {
            if case .scan = $0 { return true }
            return false
        }
        guard case .scan(let url) = pairing.state else { throw PairingTransport.Offline() }
        return url
    }

    private func waitForState(_ pairing: PhonePairing, matching condition: (PhonePairing.State) -> Bool) async throws {
        while !condition(pairing.state) {
            let (changes, signal) = AsyncStream<Void>.makeStream()
            withObservationTracking {
                _ = pairing.state
            } onChange: {
                signal.yield(())
                signal.finish()
            }
            var iterator = changes.makeAsyncIterator()
            try #require(await iterator.next() != nil)
        }
    }

    private func helloLine(pid: String = RelayVectors.pid, box: String = RelayVectors.helloBox) throws -> Data {
        try ntfyLine(Hello(p: pid, box: box))
    }

    private func sealedHelloLine(nonce: Data, keys: RelayKeys? = nil) throws -> Data {
        let keys = keys ?? self.keys
        let phoneKey = try #require(Base64URL.decode(RelayVectors.phoneKey))
        return try ntfyLine(Hello.make(pid: keys.pid, phonePublicKey: phoneKey, pairingNonce: nonce, keys: keys))
    }

    private func ntfyLine(_ hello: Hello) throws -> Data {
        let body = String(decoding: try hello.encoded(), as: UTF8.self)
        return try JSONSerialization.data(withJSONObject: ["event": "message", "message": body])
    }
}

private final class PairingClock: RelayClock {
    var now: Date { Date(timeIntervalSince1970: 0) }
    private var time: TimeInterval = 0
    var onRead: (() -> Void)?
    var uptime: TimeInterval {
        get {
            onRead?()
            return time
        }
        set { time = newValue }
    }
}

/// A controllable suspension that can complete after cancellation, like a late transport response.
private final class PairingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        await withCheckedContinuation { waiter in
            lock.withLock {
                if released {
                    waiter.resume()
                } else {
                    continuation = waiter
                }
            }
        }
    }

    func release() {
        lock.withLock {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }
}

private final class PairingTransport: AlertTransport, @unchecked Sendable {
    struct Offline: Error {}
    struct Subscription: Equatable {
        let topic: String
        let since: String
    }
    struct Publication {
        let topic: String
        let message: String
        let fields: Set<String>
    }

    private let lock = NSLock()
    private let streamPair = AsyncThrowingStream<Data, Error>.makeStream()
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let gates: [PairingGate?]
    private let failedPublication: Int?
    private var calls: [Publication] = []
    private var subscribed: Subscription?
    private var ended = false
    private var completedCount = 0

    var subscription: Subscription? { lock.withLock { subscribed } }
    var published: [Publication] { lock.withLock { calls } }
    var closed: Bool { lock.withLock { ended } }
    var completed: Int { lock.withLock { completedCount } }

    init(gates: [PairingGate?] = [], failedPublication: Int? = nil) {
        self.gates = gates
        self.failedPublication = failedPublication
    }

    @MainActor
    func waitForChange(matching condition: (PairingTransport) -> Bool) async throws {
        var iterator = changes.stream.makeAsyncIterator()
        while !condition(self) {
            try #require(await iterator.next() != nil)
        }
    }

    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        lock.withLock { subscribed = Subscription(topic: topic, since: since) }
        streamPair.continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.ended = true }
            self.changes.continuation.yield(())
        }
        return streamPair.stream
    }

    func publish(topic: String, json: [String: Any]) async throws {
        let index = lock.withLock {
            let index = calls.count
            calls.append(Publication(topic: topic, message: json["message"] as? String ?? "", fields: Set(json.keys)))
            return index
        }
        changes.continuation.yield(())
        if gates.indices.contains(index), let gate = gates[index] { await gate.wait() }
        lock.withLock { completedCount += 1 }
        changes.continuation.yield(())
        if index == failedPublication { throw Offline() }
    }

    func open() { yield(Data(#"{"event":"open"}"#.utf8)) }
    func yield(_ line: Data) { streamPair.continuation.yield(line) }
    func fail() { streamPair.continuation.finish(throwing: Offline()) }
    func finish() { streamPair.continuation.finish() }
}

/// Stands in for `Task.sleep`: every timer waits on its own gate until the test releases it.
private final class PairingTimers: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [PairingGate] = []
    private var requested: [TimeInterval] = []
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var delays: [TimeInterval] { lock.withLock { requested } }

    var sleep: (TimeInterval) async throws -> Void {
        { [self] interval in
            let gate = lock.withLock { () -> PairingGate in
                requested.append(interval)
                return gateLocked(at: requested.count - 1)
            }
            changes.continuation.yield(())
            await gate.wait()
        }
    }

    func release(_ index: Int) {
        lock.withLock { gateLocked(at: index) }.release()
    }

    func releaseAll() {
        lock.withLock { gates }.forEach { $0.release() }
    }

    @MainActor
    func waitForCalls(_ count: Int) async throws {
        var iterator = changes.stream.makeAsyncIterator()
        while delays.count < count {
            try #require(await iterator.next() != nil)
        }
    }

    private func gateLocked(at index: Int) -> PairingGate {
        while gates.count <= index { gates.append(PairingGate()) }
        return gates[index]
    }
}

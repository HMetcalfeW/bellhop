import Foundation
import Observation
import Testing
@testable import Bellhop

@MainActor private final class RecoveryTestEngine: UpdateEngine {
    var automaticallyChecks = true
    var canCheck = true
    private(set) var checks = 0

    func start() throws {}
    func check() { checks += 1 }
}

@MainActor private final class RecoveryProbe {
    let engine = RecoveryTestEngine()
    let saves = AsyncStream<String>.makeStream()
    let saveResults = AsyncStream<Bool>.makeStream()
    let restores = AsyncStream<RestoreTarget>.makeStream()
    let exchanges = AsyncStream<Bool>.makeStream()
    let restartResults = AsyncStream<Bool>.makeStream()
    let cleanup = AsyncStream<Void>.makeStream()
    let termination = AsyncStream<Void>.makeStream()
    var builds: [String] = []
    var restoredTargets: [RestoreTarget] = []
    var replies: [UpdateChoice] = []
    var restartAttempts = 0
    var canRestart = true
    var terminations = 0
    var replayRestart: (@MainActor @Sendable () -> Bool)?
    var previous = RestoreTarget(version: "0.3.0", build: "30", id: UUID())

    lazy var model = UpdateModel(
        engine: engine,
        recovery: UpdateRecovery(
            previous: { [unowned self] in await self.previous },
            save: { [unowned self] build in await self.save(build) },
            restore: { [unowned self] target, restart in await self.restore(target, restart: restart) }
        ),
        restart: { [unowned self] in
            self.restartAttempts += 1
            return self.canRestart
        },
        terminate: { [unowned self] in
            self.terminations += 1
            self.termination.continuation.yield(())
        }
    )

    private func save(_ build: String) async -> Bool {
        builds.append(build)
        saves.continuation.yield(build)
        var results = saveResults.stream.makeAsyncIterator()
        return await results.next() == true
    }

    private func restore(_ target: RestoreTarget, restart: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        restoredTargets.append(target)
        restores.continuation.yield(target)
        replayRestart = restart
        var exchange = exchanges.stream.makeAsyncIterator()
        guard await exchange.next() == true else { return false }
        let restarted = restart()
        restartResults.continuation.yield(restarted)
        guard restarted else { return false }
        var cleaned = cleanup.stream.makeAsyncIterator()
        return await cleaned.next() != nil
    }

    func offer(stage: UpdateStage = .notDownloaded, build: String = "32",
               extraReply: ((UpdateChoice) -> Void)? = nil) throws -> UpdateIntent {
        model.found(version: "0.3.2", build: build, stage: stage) { [unowned self] choice in
            replies.append(choice)
            extraReply?(choice)
        }
        return try #require(model.phase.intent)
    }

    func waitUntil(_ condition: () -> Bool) async {
        let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { changes.continuation.finish() }
        var events = changes.stream.makeAsyncIterator()
        while !withObservationTracking(condition, onChange: { changes.continuation.yield(()) }) {
            _ = await events.next()
        }
    }
}

@MainActor @Suite struct RecoveryCoordinatorTests {
    private func prepared() async -> RecoveryProbe {
        let probe = RecoveryProbe()
        probe.model.refreshRecovery()
        await probe.waitUntil { probe.model.recoveryPhase == .available(probe.previous) }
        return probe
    }

    @Test(arguments: [UpdateStage.notDownloaded, .downloaded, .installing])
    func theExactBuildIsSavedBeforeTheFirstInstallReply(_ stage: UpdateStage) async throws {
        let probe = await prepared()
        let expected: UpdatePhase = switch stage {
        case .notDownloaded: .downloading("0.3.2", fraction: nil)
        case .downloaded: .preparing("0.3.2")
        case .installing: .installing("0.3.2")
        }
        let intent = try probe.offer(stage: stage, build: "302") { _ in
            #expect(probe.model.phase == expected)
            probe.model.readyToInstall { probe.replies.append($0) }
        }
        probe.model.perform(intent)
        #expect(probe.model.recoveryPhase == .saving)
        var saves = probe.saves.stream.makeAsyncIterator()
        #expect(await saves.next() == "302")
        probe.model.readyToInstall { probe.replies.append($0) }
        probe.model.installing()
        probe.model.perform(intent)
        probe.model.perform(.check)
        probe.model.restore(probe.previous)
        #expect(probe.model.phase == expected)
        #expect(probe.replies.isEmpty && probe.restoredTargets.isEmpty && probe.engine.checks == 0)
        probe.saveResults.continuation.yield(true)
        await probe.waitUntil { probe.model.recoveryPhase != .saving }
        #expect(probe.builds == ["302"])
        #expect(probe.replies == (stage == .installing ? [.install] : [.install, .install]))
        #expect(probe.model.phase == .installing("0.3.2"))
    }

    @Test func savingIsBestEffortAndAForwardFailurePreservesThePreviousTarget() async throws {
        let probe = await prepared()
        let intent = try probe.offer { _ in probe.model.failed(.noPermission) {} }
        probe.model.perform(intent)
        var saves = probe.saves.stream.makeAsyncIterator()
        #expect(await saves.next() == "32")
        probe.saveResults.continuation.yield(false)
        await probe.waitUntil { probe.model.recoveryPhase != .saving }
        #expect(probe.replies == [.install])
        #expect(probe.model.phase == .failed(.noPermission))
        #expect(probe.model.recoveryPhase == .available(probe.previous))
    }

    @Test(arguments: ["ended", "failed", "superseded"])
    func anInvalidatedSaveNeverAnswersItsHeldReply(_ event: String) async throws {
        let probe = await prepared()
        let old = try probe.offer()
        probe.model.perform(old)
        var saves = probe.saves.stream.makeAsyncIterator()
        #expect(await saves.next() == "32")
        switch event {
        case "ended": probe.model.sessionEnded()
        case "failed": probe.model.failed(.unreachable) {}
        default: _ = try probe.offer(build: "33")
        }
        let phase = probe.model.phase
        probe.saveResults.continuation.yield(true)
        await probe.waitUntil { probe.model.recoveryPhase != .saving }
        #expect(probe.replies.isEmpty && probe.model.phase == phase)
        probe.model.perform(old)
        #expect(probe.builds == ["32"])
    }

    @Test func checksOffersAndAnEndedAcceptanceCannotDispatchStorage() async throws {
        let probe = await prepared()
        probe.model.perform(.check)
        #expect(probe.model.recoveryPhase == .unavailable)
        probe.model.restore(probe.previous)
        let superseded = try probe.offer()
        let accepted = try probe.offer()
        probe.model.perform(superseded)
        #expect(probe.model.recoveryPhase == .available(probe.previous))
        probe.model.perform(accepted)
        probe.model.sessionEnded()
        await probe.waitUntil { probe.model.recoveryPhase != .saving }
        #expect(probe.engine.checks == 1)
        #expect(probe.builds.isEmpty && probe.replies.isEmpty && probe.restoredTargets.isEmpty)
    }

    @Test func aNormalOfferAllowsRestoreAndDuplicateOrForwardActionsCannotCompete() async throws {
        let probe = await prepared()
        let install = try probe.offer(stage: .downloaded)
        probe.model.restore(probe.previous)
        var restores = probe.restores.stream.makeAsyncIterator()
        #expect(await restores.next() == probe.previous)
        #expect(probe.model.recoveryPhase == .restoring(probe.previous))
        probe.model.perform(install)
        probe.model.perform(.check)
        probe.model.restore(probe.previous)
        probe.model.readyToInstall { probe.replies.append($0) }
        probe.exchanges.continuation.yield(true)
        var restart = probe.restartResults.stream.makeAsyncIterator()
        #expect(await restart.next() == true)
        #expect(probe.replayRestart?() == false)
        #expect(probe.restartAttempts == 1 && probe.terminations == 0)
        #expect(probe.replies.isEmpty && probe.builds.isEmpty && probe.engine.checks == 0)
        probe.cleanup.continuation.yield(())
        var terminated = probe.termination.stream.makeAsyncIterator()
        #expect(await terminated.next() != nil)
        #expect(probe.restoredTargets == [probe.previous] && probe.terminations == 1)
        #expect(probe.replayRestart?() == false)
    }

    @Test(arguments: [false, true])
    func restoreFailureLeavesTheOrdinaryForwardOfferUsable(_ attemptsRestart: Bool) async throws {
        let probe = await prepared()
        let install = try probe.offer { _ in probe.model.failed(.noPermission) {} }
        probe.canRestart = false
        probe.model.restore(probe.previous)
        var restores = probe.restores.stream.makeAsyncIterator()
        #expect(await restores.next() == probe.previous)
        probe.exchanges.continuation.yield(attemptsRestart)
        await probe.waitUntil { probe.model.recoveryPhase == .failed }
        #expect(probe.restartAttempts == (attemptsRestart ? 1 : 0))
        #expect(probe.terminations == 0 && probe.replayRestart?() == false)
        #expect(probe.model.phase.intent == install)
        probe.model.perform(install)
        var saves = probe.saves.stream.makeAsyncIterator()
        #expect(await saves.next() == "32")
        probe.saveResults.continuation.yield(true)
        await probe.waitUntil { probe.model.recoveryPhase != .saving }
        #expect(probe.replies == [.install])
        #expect(probe.model.phase == .failed(.noPermission))
        try #require(probe.model.recoveryPhase != .failed)
        await probe.waitUntil { probe.model.recoveryPhase == .available(probe.previous) }
        #expect(probe.restoredTargets == [probe.previous] && probe.builds == ["32"])
    }

    @Test func aCheckTheEngineRefusesKeepsTheRestoreFailureVisible() async {
        let probe = await prepared()
        probe.model.restore(probe.previous)
        var restores = probe.restores.stream.makeAsyncIterator()
        #expect(await restores.next() == probe.previous)
        probe.exchanges.continuation.yield(false)
        await probe.waitUntil { probe.model.recoveryPhase == .failed }
        probe.engine.canCheck = false
        probe.model.perform(.check)
        #expect(probe.model.phase == .idle && probe.model.recoveryPhase == .failed)
        #expect(probe.engine.checks == 0)
    }

    @Test func anInstallingOfferMakesRestoreUnavailableIncludingAtRestart() async throws {
        let probe = await prepared()
        _ = try probe.offer(stage: .installing)
        #expect(probe.model.recoveryPhase == .unavailable)
        probe.model.restore(probe.previous)
        probe.model.sessionEnded()
        probe.model.restore(probe.previous)
        var restores = probe.restores.stream.makeAsyncIterator()
        #expect(await restores.next() == probe.previous)
        _ = try probe.offer(stage: .installing)
        #expect(probe.model.recoveryPhase == .restoring(probe.previous))
        probe.exchanges.continuation.yield(true)
        await probe.waitUntil { probe.model.recoveryPhase != .restoring(probe.previous) }
        #expect(probe.restoredTargets == [probe.previous])
        #expect(probe.restartAttempts == 0 && probe.terminations == 0 && probe.replies.isEmpty)
        probe.model.sessionEnded()
        #expect(probe.model.recoveryPhase == .failed)
    }

    @Test func aReplacementWithTheSameVersionAndBuildInvalidatesAStaleTarget() async {
        let probe = await prepared()
        let stale = probe.previous
        probe.previous = RestoreTarget(version: stale.version, build: stale.build, id: UUID())
        probe.model.refreshRecovery()
        await probe.waitUntil { probe.model.recoveryPhase == .available(probe.previous) }
        probe.model.restore(stale)
        probe.model.restore(probe.previous)
        var restores = probe.restores.stream.makeAsyncIterator()
        #expect(await restores.next() == probe.previous)
        probe.exchanges.continuation.yield(false)
        await probe.waitUntil { probe.model.recoveryPhase == .failed }
        #expect(probe.restoredTargets == [probe.previous])
        #expect(probe.restartAttempts == 0 && probe.terminations == 0)
    }
}

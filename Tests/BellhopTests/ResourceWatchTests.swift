import Dispatch
import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct ResourceWatchTests {
    private typealias Disk = MacResourceSampler.DiskSpace
    private typealias Ticks = MacResourceSampler.HostTicks

    private static let gibibyte: Int64 = 1_024 * 1_024 * 1_024
    private static let lowDisk = Disk(totalBytes: 200 * gibibyte, freeBytes: 2 * gibibyte)

    @Test func diskNeedsBothStrictThresholdsForOneMinute() {
        let fixture = Fixture()
        fixture.watch.start()
        let tenGiB = Disk(totalBytes: 1_000 * Self.gibibyte, freeBytes: 10 * Self.gibibyte)
        let fivePercent = Disk(totalBytes: 100 * Self.gibibyte, freeBytes: 5 * Self.gibibyte)
        for (start, disk) in [(0, tenGiB), (90, fivePercent)] {
            for second in stride(from: start, through: start + 60, by: 30) {
                fixture.sample(second, disk: disk)
            }
            #expect(fixture.watch.concern == nil)
        }

        fixture.sample(180, disk: Self.lowDisk)
        fixture.sample(210, disk: Self.lowDisk)
        fixture.sample(239, disk: Self.lowDisk)
        #expect(fixture.watch.concern == nil)
        fixture.sample(240, disk: Self.lowDisk)
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))
        fixture.sample(270, disk: fivePercent)
        #expect(fixture.watch.concern == nil)
    }

    @Test func diskGapsMissingDataAndInvalidDataLoseContinuity() {
        let fixture = Fixture()
        fixture.watch.start()
        fixture.sample(0, disk: Self.lowDisk)
        fixture.sample(30, disk: Self.lowDisk)
        fixture.sample(76, disk: Self.lowDisk)
        fixture.sample(106, disk: Self.lowDisk)
        #expect(fixture.watch.concern == nil)
        fixture.sample(136, disk: Self.lowDisk)
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))
        fixture.sample(166)
        #expect(fixture.watch.concern == nil)

        fixture.sample(196, disk: Self.lowDisk)
        fixture.sample(226, disk: Disk(totalBytes: Self.lowDisk.totalBytes, freeBytes: -1))
        fixture.sample(256, disk: Self.lowDisk)
        #expect(fixture.watch.concern == nil)
    }

    @Test func memoryUsesUnresolvedSystemWarningAndCriticalEvents() {
        let fixture = Fixture()
        fixture.watch.start()
        fixture.memory(1, .warning)
        fixture.sample(30)
        fixture.memory(31, .normal)
        fixture.sample(60)
        #expect(fixture.watch.concern == nil)

        fixture.memory(61, .warning)
        fixture.memory(89, .critical)
        fixture.sample(120)
        #expect(fixture.watch.concern == nil)
        fixture.sample(121)
        #expect(fixture.watch.concern == .memory)
        fixture.memory(122, [.normal, .warning])
        #expect(fixture.watch.concern == nil)
        fixture.sample(190)
        #expect(fixture.watch.concern == nil)
    }

    @Test func cpuNeedsThreeMinutesOfContiguousBusyIntervals() {
        let fixture = Fixture()
        fixture.watch.start()
        for interval in 0...5 {
            fixture.sample(interval * 30, ticks: Self.busyTicks(interval))
        }
        #expect(fixture.watch.concern == nil)
        fixture.sample(180, ticks: Self.busyTicks(6))
        #expect(fixture.watch.concern == .cpu)
        // The next interval is 89% busy.
        fixture.sample(210, ticks: .init(user: 629, system: 0, nice: 0, idle: 71))
        #expect(fixture.watch.concern == nil)
    }

    @Test func cpuZerosResetsMissingTicksAndGapsLoseEvidence() {
        let fixture = Fixture()
        fixture.watch.start()
        fixture.sample(0, ticks: Self.busyTicks(0))
        fixture.sample(30, ticks: Self.busyTicks(1))
        fixture.sample(60, ticks: Self.busyTicks(0))
        fixture.sample(90, ticks: Self.busyTicks(1))
        fixture.sample(120, ticks: Self.busyTicks(1))
        fixture.sample(150)
        for interval in 0...5 {
            fixture.sample(180 + interval * 30, ticks: Self.busyTicks(interval))
        }
        fixture.sample(376, ticks: Self.busyTicks(6))
        #expect(fixture.watch.concern == nil)
        for interval in 1...5 {
            fixture.sample(376 + interval * 30, ticks: Self.busyTicks(6 + interval))
        }
        #expect(fixture.watch.concern == nil)
        fixture.sample(556, ticks: Self.busyTicks(12))
        #expect(fixture.watch.concern == .cpu)
        fixture.sample(586)
        #expect(fixture.watch.concern == nil)
    }

    @Test func independentlyTracksSignalsInDiskMemoryCPUPriority() {
        let fixture = Fixture()
        fixture.watch.start()
        fixture.memory(0, .critical)
        for interval in 0...6 {
            fixture.sample(interval * 30, ticks: Self.busyTicks(interval), disk: Self.lowDisk)
        }
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))
        fixture.sample(210, ticks: Self.busyTicks(7))
        #expect(fixture.watch.concern == .memory)
        fixture.memory(211, .normal)
        #expect(fixture.watch.concern == .cpu)
        fixture.sample(240)
        #expect(fixture.watch.concern == nil)
    }

    @Test func memoryEventsDoNotCarryForwardStaleDiskOrCPUEvidence() {
        for disk in [nil, Self.lowDisk] as [Disk?] {
            let fixture = Fixture()
            fixture.watch.start()
            for interval in 0...6 {
                fixture.sample(interval * 30, ticks: Self.busyTicks(interval), disk: disk)
            }
            let expected = disk.map { ResourceConcern.disk(freeBytes: $0.freeBytes) } ?? .cpu
            #expect(fixture.watch.concern == expected)
            fixture.memory(226, .warning)
            #expect(fixture.watch.concern == nil)
            fixture.memory(286, .critical)
            #expect(fixture.watch.concern == .memory)
        }
    }

    @Test func diskAndCPUConcernsExpireWithoutAnotherMonitorEvent() {
        for disk in [nil, Self.lowDisk] as [Disk?] {
            let fixture = Fixture()
            fixture.watch.start()
            fixture.sample(0, ticks: Self.busyTicks(0), disk: disk)
            #expect(fixture.expiries.isEmpty)
            for interval in 1...6 {
                fixture.sample(interval * 30, ticks: Self.busyTicks(interval), disk: disk)
            }
            let expected = disk.map { ResourceConcern.disk(freeBytes: $0.freeBytes) } ?? .cpu
            #expect(fixture.expiries.last?.deadline == fixture.instant(225))
            fixture.advance(to: 224)
            #expect(fixture.watch.concern == expected)
            fixture.advance(to: 225)
            #expect(fixture.watch.concern == nil)
            fixture.sample(226, ticks: Self.busyTicks(7), disk: disk)
            #expect(fixture.watch.concern == nil)
        }
    }

    @Test func refreshedDiskDeadlineIgnoresLateExpiryAndFallsBackToMemory() throws {
        let fixture = Fixture()
        fixture.watch.start()
        fixture.memory(30, .critical)
        for second in [30, 60, 90] {
            fixture.sample(second, disk: Self.lowDisk)
        }
        let first = try #require(fixture.expiries.first)
        #expect(first.deadline == fixture.instant(135))
        fixture.memory(91, .warning)
        #expect(fixture.expiries.count == 1)
        fixture.sample(120, disk: Self.lowDisk)
        #expect(first.cancellations.count == 1)
        first.fire(fixture.instant(165))
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))
        fixture.advance(to: 165)
        #expect(fixture.watch.concern == .memory)
        fixture.advance(to: 210)
        #expect(fixture.watch.concern == .memory)
        #expect(fixture.expiries.count == 2)
    }

    @Test func lifecycleIsInertAndIdempotentAndDiscardsStaleCallbacksAcrossSleepAndStop() {
        let fixture = Fixture()
        #expect(fixture.deliveries.isEmpty)
        fixture.watch.setSleeping(true)
        fixture.watch.start()
        #expect(fixture.deliveries.isEmpty)
        fixture.watch.setSleeping(false)
        fixture.watch.setSleeping(false)
        fixture.watch.start()
        #expect(fixture.deliveries.count == 1)
        fixture.memory(0, .warning)
        fixture.sample(0, ticks: Self.busyTicks(0), disk: Self.lowDisk)
        fixture.sample(30, ticks: Self.busyTicks(1), disk: Self.lowDisk)
        fixture.sample(60, ticks: Self.busyTicks(2), disk: Self.lowDisk)
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))

        fixture.watch.setSleeping(true)
        fixture.watch.setSleeping(true)
        #expect(fixture.cancellations.count == 1)
        #expect(fixture.expiries.first?.cancellations.count == 1)
        #expect(fixture.watch.concern == nil)
        fixture.watch.setSleeping(false)
        #expect(fixture.deliveries.count == 2)
        fixture.memory(61, .critical, session: 0)
        fixture.sample(90, ticks: Self.busyTicks(3), disk: Self.lowDisk, session: 0)
        fixture.sample(120, ticks: Self.busyTicks(4), disk: Self.lowDisk)
        fixture.sample(150, ticks: Self.busyTicks(5), disk: Self.lowDisk)
        #expect(fixture.watch.concern == nil)
        fixture.sample(180, ticks: Self.busyTicks(6), disk: Self.lowDisk)
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))
        fixture.expiries.first?.fire(fixture.instant(226))
        #expect(fixture.watch.concern == .disk(freeBytes: Self.lowDisk.freeBytes))

        fixture.watch.stop()
        fixture.watch.stop()
        #expect(fixture.cancellations.count == 2)
        #expect(fixture.expiries.last?.cancellations.count == 1)
        #expect(fixture.watch.concern == nil)
        fixture.watch.start()
        #expect(fixture.deliveries.count == 3)
        fixture.memory(180, .critical, session: 1)
        fixture.sample(210)
        fixture.sample(240)
        #expect(fixture.watch.concern == nil)
    }

    private static func busyTicks(_ interval: Int) -> Ticks {
        Ticks(user: UInt32(interval * 90), system: 0, nice: 0, idle: UInt32(interval * 10))
    }

    @MainActor private final class Fixture {
        struct Expiry {
            let deadline: ContinuousClock.Instant
            let fire: ResourceWatch.ExpiryDelivery
            let cancellations: Cancellations
        }

        private let origin = ContinuousClock.now
        let cancellations = Cancellations()
        private(set) var deliveries: [ResourceWatch.Delivery] = []
        private(set) var expiries: [Expiry] = []
        lazy var watch = ResourceWatch(monitor: { [weak self] delivery in
            self?.deliveries.append(delivery)
            return { [cancellations = self?.cancellations] in cancellations?.increment() }
        }, scheduleExpiry: { [weak self] deadline, fire in
            let cancellations = Cancellations()
            self?.expiries.append(Expiry(deadline: deadline, fire: fire, cancellations: cancellations))
            return { cancellations.increment() }
        })

        func instant(_ seconds: Int) -> ContinuousClock.Instant {
            origin.advanced(by: .seconds(seconds))
        }

        func advance(to seconds: Int) {
            let time = instant(seconds)
            for expiry in expiries where expiry.deadline <= time && expiry.cancellations.count == 0 {
                expiry.fire(time)
            }
        }

        func sample(_ seconds: Int, ticks: Ticks? = nil, disk: Disk? = nil, session: Int? = nil) {
            deliveries[session ?? deliveries.count - 1](.sample(time: instant(seconds), ticks: ticks, disk: disk))
        }

        func memory(_ seconds: Int, _ pressure: DispatchSource.MemoryPressureEvent, session: Int? = nil) {
            deliveries[session ?? deliveries.count - 1](.memory(time: instant(seconds), pressure: pressure))
        }
    }

    private final class Cancellations: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }

        func increment() { lock.withLock { value += 1 } }
    }
}

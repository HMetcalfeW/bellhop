import BellhopSupport
import Foundation
import os
import Testing
@testable import Bellhop

@Suite struct MacResourceSamplerTests {
    private typealias Sampler = MacResourceSampler

    @Test func convertsAvailableBlocksToBytesAndUsesLargerValidCapacity() throws {
        let capacity = Sampler.DiskCapacity(total: 1_000, available: 250)
        let blockSize: UInt64 = 4_096
        let fallback = try #require(capacity.diskSpace(blockSize: blockSize, importantAvailable: nil))
        #expect(fallback.totalBytes == 4_096_000)
        #expect(fallback.freeBytes == 1_024_000)
        #expect(capacity.diskSpace(blockSize: blockSize, importantAvailable: 2_000_000)?.freeBytes == 2_000_000)
        #expect(capacity.diskSpace(blockSize: blockSize, importantAvailable: 500_000)?.freeBytes == fallback.freeBytes)
        #expect(capacity.diskSpace(blockSize: blockSize, importantAvailable: 0)?.freeBytes == fallback.freeBytes)
        #expect(capacity.diskSpace(blockSize: blockSize, importantAvailable: -1)?.freeBytes == fallback.freeBytes)
        #expect(capacity.diskSpace(blockSize: blockSize, importantAvailable: 4_096_001)?.freeBytes == fallback.freeBytes)
        #expect(capacity.used == 75)
    }

    @Test func reportsZeroWhenNoCapacityIsAvailable() {
        let capacity = Sampler.DiskCapacity(total: 1_000, available: 0)
        #expect(capacity.diskSpace(blockSize: 4_096, importantAvailable: nil)?.freeBytes == 0)
        #expect(capacity.diskSpace(blockSize: 4_096, importantAvailable: 0)?.freeBytes == 0)
    }

    @Test func rejectsInvalidOrOverflowingDiskBlockCounts() {
        #expect(Sampler.DiskCapacity(total: 0, available: 0).diskSpace(blockSize: 1, importantAvailable: nil) == nil)
        #expect(Sampler.DiskCapacity(total: 1, available: 0).diskSpace(blockSize: 0, importantAvailable: nil) == nil)
        #expect(Sampler.DiskCapacity(total: 1, available: 2).diskSpace(blockSize: 4_096, importantAvailable: 0) == nil)
        #expect(Sampler.DiskCapacity(total: .max, available: 1).diskSpace(blockSize: 2, importantAvailable: nil) == nil)
        #expect(Sampler.DiskCapacity(total: .max, available: 1).diskSpace(blockSize: 1, importantAvailable: nil) == nil)
    }

    private static let claude = process(10, name: "2.1.350")
    private static let codex = process(11, name: "codex")
    private static let agy = process(12, name: "antigravity")
    private static let paths: [Int32: String] = [
        10: "/fixture/claude/versions/2.1.350",
        11: "/fixture/Codex.app/Contents/Resources/codex",
        12: "/opt/homebrew/Caskroom/antigravity-cli/2.0/antigravity",
    ]

    @Test func warmupAndDeltasUseIndependentDenominators() async throws {
        let fixture = Fixture()
        let sampler = fixture.sampler(secondsPerCPUTick: 0.25)
        let processes = [Self.agy, Self.codex, Self.claude]
        fixture.set(Frame(time: 1, host: Self.host(ticks: .init(user: 10, system: 30, nice: 5, idle: 100)),
                          table: processes, paths: Self.paths,
                          counters: [10: Self.counters(4, 8, 100, 7, 8), 11: Self.counters(12, 4, 200, 10, 20)]))
        let first = await sampler.sample()
        #expect(first.isMeasuring)
        #expect(first.cpu == nil)
        #expect(first.memory == 50)
        #expect(first.diskUsed == 75)
        #expect(first.agents == [
            .init(agent: .claude, cpu: nil, memory: 10, diskIO: nil),
            .init(agent: .codex, cpu: nil, memory: 20, diskIO: nil),
            .init(agent: .agy, cpu: nil, memory: nil, diskIO: nil),
        ])

        fixture.set(Frame(time: 3, host: Self.host(ticks: .init(user: 12, system: 33, nice: 10, idle: 130)),
                          table: processes, paths: Self.paths, counters: [
                              10: Self.counters(8, 12, 500, 7, 18),
                              11: Self.counters(14, 6, 250, 30, 30),
                              12: Self.counters(1_000, 1_000, 20, 1_000, 1_000),
                          ]))
        let second = await sampler.sample()
        #expect(!second.isMeasuring)
        #expect(second.cpu == 25)
        #expect(second.agents == [
            .init(agent: .claude, cpu: 25, memory: 50, diskIO: 25),
            .init(agent: .codex, cpu: 12.5, memory: 25, diskIO: 75),
            .init(agent: .agy, cpu: nil, memory: 2, diskIO: nil),
        ])
    }

    @Test func measuresDirectAgyCLIFromTwoSamples() async {
        let fixture = Fixture()
        let sampler = fixture.sampler()
        let agy = Self.process(12, name: "agy")
        let paths: [Int32: String] = [12: "/fixture/agy"]
        fixture.set(Frame(time: 1, table: [agy], paths: paths, counters: [12: Self.counters(1, 2, 100, 20, 30)]))
        let first = await sampler.sample()
        #expect(first.agents == [.init(agent: .agy, cpu: nil, memory: 10, diskIO: nil)])

        fixture.set(Frame(time: 2, table: [agy], paths: paths, counters: [12: Self.counters(2, 3, 120, 24, 36)]))
        let second = await sampler.sample()
        #expect(second.agents == [.init(agent: .agy, cpu: 50, memory: 12, diskIO: 100)])
    }

    @Test func assignsNearestRootOnceAndFindsSharedHosts() async throws {
        let fixture = Fixture()
        let sampler = fixture.sampler()
        let nested = Self.process(11, parent: 10, seconds: 2, name: "codex")
        let extraCodex = Self.process(13, name: "codex-aarch64-ap")
        let tool = Self.process(14, parent: 11, seconds: 3, name: "git")
        let wrapper = Self.process(15, parent: 10, seconds: 3, name: "agy")
        let unrelated = Self.process(16, name: "node")
        let reusedParent = Self.process(17, parent: 11, seconds: 1)
        let own = Self.process(99, parent: 10, seconds: 3, name: "codex")
        let otherBellhop = Self.process(98, parent: 10, seconds: 3, name: "Bellhop")
        let agentPaths = Self.paths.merging([
            13: "/fixture/codex-aarch64-apple-darwin", 15: "/bin/zsh", 16: "/fixture/agy", 99: "/fixture/codex",
        ]) { first, _ in first }
        fixture.set(Frame(time: 1, table: [Self.claude, nested, extraCodex, tool, wrapper, unrelated, reusedParent,
                                          own, otherBellhop, Self.process(97, parent: 98, seconds: 4)], paths: agentPaths,
                          counters: [10: Self.counters(0, 0, 100, 0, 0), 11: Self.counters(0, 0, 40, 0, 0),
                                     13: Self.counters(0, 0, 40, 0, 0), 14: Self.counters(0, 0, 20, 0, 0),
                                     15: Self.counters(0, 0, 50, 0, 0)]))
        let reading = await sampler.sample()
        #expect(reading.agents == [
            .init(agent: .claude, cpu: nil, memory: 15, diskIO: nil),
            .init(agent: .codex, cpu: nil, memory: 10, diskIO: nil),
        ])
        #expect(fixture.counterReads == [10, 11, 13, 14, 15])
        #expect(fixture.pathReads == [10, 11, 13, 15])
    }

    @Test func refusesUncertainWrappersAndUnrelatedExecutables() async {
        let fixture = Fixture()
        fixture.set(Frame(time: 1, table: [
            Self.process(10, name: "2.1.350"), Self.process(11, name: "claude"),
            Self.process(12, name: "antigravity"), Self.process(13, name: "codex"),
            Self.process(14, name: "agy"), Self.process(15, name: "2.1.350"),
        ], paths: [10: "/fixture/other/versions/2.1.350", 11: "/opt/homebrew/bin/node",
                   12: "/Applications/Antigravity.app/Contents/MacOS/antigravity", 13: "/bin/sh",
                   14: "relative/agy", 15: "/fixture/claude/versions/2.1.351"]))
        let reading = await fixture.sampler().sample()
        #expect(reading.agents == [])
        #expect(fixture.counterReads.isEmpty)
    }

    @Test func rejectsCyclesAndDuplicatePIDs() async {
        let fixture = Fixture()
        fixture.set(Frame(time: 1, table: [Self.claude,
            Self.process(20, parent: 21), Self.process(21, parent: 20),
            Self.process(22, parent: 10), Self.process(22, parent: 30),
            Self.process(23, parent: 22), Self.process(24, parent: 24),
        ], paths: Self.paths))
        let reading = await fixture.sampler().sample()
        #expect(reading.agents == [.init(agent: .claude, cpu: nil, memory: nil, diskIO: nil)])
        #expect(fixture.counterReads == [10])
    }

    @Test func rejectsReusedPIDAndReparentingAcrossTheCounterRead() async {
        let fixture = Fixture()
        let sampler = fixture.sampler()
        let child = Self.process(20, parent: 10, seconds: 2)
        let tool = Self.process(21, parent: 20, seconds: 3)
        let otherTool = Self.process(22, parent: 10, seconds: 3)
        let reused = Self.process(22, parent: 10, seconds: 3, micros: 1)
        let reparented = Self.process(20, parent: 11, seconds: 2)
        let counters: [Int32: Sampler.Counters] = [
            10: Self.counters(0, 0, 100, 0, 0), 11: Self.counters(0, 0, 100, 0, 0),
            20: Self.counters(0, 0, 100, 0, 0), 21: Self.counters(0, 0, 100, 0, 0),
            22: Self.counters(0, 0, 100, 0, 0),
        ]
        let table = [Self.claude, Self.codex, child, tool, otherTool]
        fixture.set(Frame(time: 1, table: table, paths: Self.paths, counters: counters))
        _ = await sampler.sample()
        fixture.set(Frame(time: 2, table: table, after: [Self.claude, Self.codex, reparented, tool, reused], paths: Self.paths,
                          counters: [20: Self.counters(12, 1, 800, 99, 99), 21: Self.counters(12, 1, 800, 99, 99),
                                     22: Self.counters(12, 1, 800, 99, 99)]))
        let unstable = await sampler.sample()
        #expect(unstable.agents == [
            .init(agent: .claude, cpu: nil, memory: nil, diskIO: nil),
            .init(agent: .codex, cpu: nil, memory: nil, diskIO: nil),
        ])
    }

    @Test func matchingDeltasRequireExactStartAndUnchangedOwnerAcrossSamples() async {
        let fixture = Fixture()
        let sampler = fixture.sampler()
        fixture.set(Frame(time: 1, table: [Self.claude, Self.codex, Self.process(20, parent: 10, seconds: 2),
                                           Self.process(21, parent: 10, seconds: 3)], paths: Self.paths,
                          counters: [20: Self.counters(1, 1, 100, 1, 1), 21: Self.counters(1, 1, 100, 1, 1)]))
        _ = await sampler.sample()
        fixture.set(Frame(time: 2, table: [Self.claude, Self.codex, Self.process(20, parent: 11, seconds: 2),
                                           Self.process(21, parent: 10, seconds: 3, micros: 1)], paths: Self.paths,
                          counters: [20: Self.counters(2, 2, 100, 2, 2), 21: Self.counters(2, 2, 100, 2, 2)]))
        let reading = await sampler.sample()
        #expect(reading.agents == [
            .init(agent: .claude, cpu: nil, memory: 10, diskIO: nil),
            .init(agent: .codex, cpu: nil, memory: 10, diskIO: nil),
        ])
    }

    @Test func excludesMissingPairsButIncludesMeasuredZero() async {
        let fixture = Fixture()
        let sampler = fixture.sampler(secondsPerCPUTick: 1)
        fixture.set(Frame(time: 1, table: [Self.claude, Self.codex, Self.agy], paths: Self.paths,
                          counters: [10: Self.counters(5, 5, 100, 20, 20), 11: Self.counters(4, 5, 100, 20, 20)]))
        _ = await sampler.sample()
        fixture.set(Frame(time: 2, table: [Self.claude, Self.codex, Self.agy], paths: Self.paths,
                          counters: [10: Self.counters(5, 5, 100, 20, 20),
                                     11: Self.counters(3, 6, 100, 21, 20), 12: Self.counters(4, 5, 100, 21, 20)]))
        let reading = await sampler.sample()
        #expect(reading.agents == [
            .init(agent: .claude, cpu: 0, memory: 10, diskIO: 0),
            .init(agent: .codex, cpu: nil, memory: 10, diskIO: 100),
            .init(agent: .agy, cpu: nil, memory: 10, diskIO: nil),
        ])
    }

    @Test func resetsBaselinesAfterSleepFailedReadsOrNonfiniteClock() async {
        let fixture = Fixture()
        let sampler = fixture.sampler()
        for (time, hasTable, hasCounters, isMeasuring) in [(1.0, true, true, true), (7.1, true, true, true),
            (8, false, false, false), (9, true, true, false), (10, true, false, false), (11, true, true, false),
            (.nan, true, true, true), (12, true, true, true)] {
            fixture.set(Frame(time: time, table: hasTable ? [Self.claude] : nil, paths: Self.paths,
                              counters: hasCounters ? [10: Self.counters(4, 5, 100, 20, 20)] : [:]))
            let reading = await sampler.sample()
            #expect(reading.isMeasuring == isMeasuring)
            #expect(reading.agents == (hasTable ? [
                .init(agent: .claude, cpu: nil, memory: hasCounters ? 10 : nil, diskIO: nil),
            ] : nil))
        }
    }

    @Test func zeroDiskActivityAndRegressionsAreIndependentOfCurrentMemory() async {
        let fixture = Fixture()
        let sampler = fixture.sampler(secondsPerCPUTick: 0.5)
        let table = [Self.claude, Self.codex]
        fixture.set(Frame(time: 1, host: Self.host(ticks: .init(user: 10, system: 10, nice: 0, idle: 100)),
                          table: table, paths: Self.paths, counters: [10: Self.counters(5, 5, 100, 20, 20)]))
        _ = await sampler.sample()
        fixture.set(Frame(time: 2, host: Self.host(ticks: .init(user: 9, system: 15, nice: 0, idle: 180)),
                          table: table, paths: Self.paths, counters: [10: Self.counters(5, 7, 150, 20, 20)]))
        let idle = await sampler.sample()
        #expect(idle.cpu == nil)
        #expect(!idle.isMeasuring)
        #expect(idle.agents == [
            .init(agent: .claude, cpu: 25, memory: 15, diskIO: nil, diskIOIdle: true),
            .init(agent: .codex, cpu: nil, memory: nil, diskIO: nil),
        ])
        fixture.set(Frame(time: 3, host: Self.host(ticks: .init(user: 9, system: 15, nice: 0, idle: 200)),
                          table: table, paths: Self.paths,
                          counters: [10: Self.counters(7, 7, 150, 19, 50), 11: Self.counters(0, 0, 100, 100, 100)]))
        let regressed = await sampler.sample()
        #expect(regressed.cpu == 0)
        #expect(regressed.agents == [
            .init(agent: .claude, cpu: 25, memory: 15, diskIO: nil),
            .init(agent: .codex, cpu: nil, memory: 10, diskIO: nil),
        ])

        fixture.set(Frame(time: 4, table: table, paths: Self.paths,
                          counters: [10: Self.counters(7, 7, 150, 19, 50), 11: Self.counters(0, 0, 100, 101, 100)]))
        let active = await sampler.sample()
        #expect(active.agents == [
            .init(agent: .claude, cpu: 0, memory: 15, diskIO: 0),
            .init(agent: .codex, cpu: 0, memory: 10, diskIO: 100),
        ])
    }

    @Test func validatesHostCountersAndDenominatorsIndependently() async {
        let fixture = Fixture()
        let sampler = fixture.sampler(secondsPerCPUTick: .infinity)
        let pages = Sampler.MemoryPages(active: 4, wired: 2, compressed: 1, purgeable: 2, pageBytes: 100)
        let badPages = Sampler.MemoryPages(active: 4, wired: 2, compressed: 1, purgeable: 8, pageBytes: 100)
        let bad = Sampler.Host(ticks: nil, pages: badPages, physicalBytes: 1_000, activeCores: 0,
                               disk: .init(total: 10, available: 11))
        fixture.set(Frame(time: 1, host: bad, table: [Self.claude], paths: Self.paths,
                          counters: [10: Self.counters(1, 1, 300, 10, 10)]))
        let first = await sampler.sample()
        #expect(first.memory == nil)
        #expect(first.diskUsed == nil)
        #expect(first.agents == [.init(agent: .claude, cpu: nil, memory: 30, diskIO: nil)])

        let noRAM = Sampler.Host(ticks: nil, pages: pages, physicalBytes: 0, activeCores: 4,
                                 disk: .init(total: 100, available: 100))
        fixture.set(Frame(time: 2, host: noRAM, table: [Self.claude], paths: Self.paths,
                          counters: [10: Self.counters(2, 2, 300, 11, 10)]))
        let next = await sampler.sample()
        #expect(next.memory == nil)
        #expect(next.diskUsed == 0)
        #expect(next.agents == [.init(agent: .claude, cpu: nil, memory: nil, diskIO: 100)])
    }

    @Test func distinguishesEmptyAndUnavailableTables() async {
        let fixture = Fixture()
        let sampler = fixture.sampler()
        fixture.set(Frame(time: 1, table: []))
        let empty = await sampler.sample()
        #expect(empty.agents == [])
        fixture.set(Frame(time: 2, table: nil))
        let unavailable = await sampler.sample()
        #expect(unavailable.agents == nil)
        #expect(unavailable.memory == 50)
        #expect(unavailable.diskUsed == 75)
    }

    private static func process(_ pid: Int32, parent: Int32 = 1, seconds: Int64 = 1, micros: Int32 = 0,
                                name: String = "tool") -> Sampler.Process {
        .init(pid: pid, parent: parent, start: .init(tvSec: seconds, tvUsec: micros), name: name)
    }

    private static func counters(_ user: UInt64, _ system: UInt64, _ footprint: UInt64,
                                 _ read: UInt64, _ written: UInt64) -> Sampler.Counters {
        .init(cpuTicks: .init(first: user, second: system), footprint: footprint,
              diskBytes: .init(first: read, second: written))
    }

    private static func host(ticks: Sampler.HostTicks? = nil) -> Sampler.Host {
        .init(ticks: ticks, pages: .init(active: 4, wired: 2, compressed: 1, purgeable: 2, pageBytes: 100),
              physicalBytes: 1_000, activeCores: 4, disk: .init(total: 1_000, available: 250))
    }

    private struct Frame {
        let time: TimeInterval
        var host = MacResourceSamplerTests.host()
        let table: [Sampler.Process]?
        var after: [Sampler.Process]? = nil
        var paths: [Int32: String] = [:]
        var counters: [Int32: Sampler.Counters] = [:]
    }

    private struct Fixture {
        private struct State {
            var frame = Frame(time: 0, table: [])
            var reads = 0
            var paths: Set<Int32> = []
            var counters: Set<Int32> = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var pathReads: Set<Int32> { state.withLock { $0.paths } }
        var counterReads: Set<Int32> { state.withLock { $0.counters } }

        func set(_ frame: Frame) {
            state.withLock { $0 = State(frame: frame) }
        }

        func sampler(secondsPerCPUTick: Double? = 1) -> Sampler {
            Sampler(sources: .init(now: { state.withLock { $0.frame.time } }, host: { state.withLock { $0.frame.host } },
                                   processes: { state.withLock {
                                       $0.reads += 1
                                       if $0.reads > 1, let after = $0.frame.after { return after }
                                       return $0.frame.table
                                   } }, executable: { pid in state.withLock {
                                       $0.paths.insert(pid)
                                       return $0.frame.paths[pid]
                                   } }, counters: { pid in state.withLock {
                                       $0.counters.insert(pid)
                                       return $0.frame.counters[pid]
                                   } }, ownPID: 99, secondsPerCPUTick: secondsPerCPUTick))
        }
    }
}

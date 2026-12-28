import AppKit
import BellhopSupport
import SwiftUI
import Testing
@testable import Bellhop

@Suite @MainActor struct MacResourcesViewTests {
    private let locale = Locale(identifier: "en_US")
    private let populated = MacResourceReading(cpu: 21.4, memory: 62, diskUsed: 47, agents: [
        AgentResourceReading(agent: .codex, cpu: 0.05, memory: 1.8, diskIO: nil),
        AgentResourceReading(agent: .claude, cpu: 0, memory: nil, diskIO: 100),
    ])
    private let unavailable = MacResourceReading(cpu: nil, memory: 62, diskUsed: nil, agents: nil)
    private let empty = MacResourceReading(cpu: 15, memory: 62, diskUsed: 47, agents: [])

    @Test func zeroSmallValuesAndInvalidReadingsHaveDifferentLabels() {
        let display = MacResourceDisplay(reading: populated)
        #expect(display.mac.map { $0.display(locale: locale) } == ["21.4%", "62%", "47%"])
        #expect(display.mac.first?.display(locale: Locale(identifier: "fr_FR")).contains("21,4") == true)
        let invalidReadings: [Double] = [-1, 101, .nan, .infinity, -.infinity]
        for invalid in invalidReadings {
            let metric = MacResourceDisplay.Metric(label: "CPU", value: invalid)
            #expect(metric.display(locale: locale) == "—")
            #expect(metric.spoken(locale: locale) == "CPU, no current reading.")
        }
    }

    @Test func rowsStayInDescriptorOrderWithNamedAccessibilityValues() {
        let display = MacResourceDisplay(reading: populated)
        let rows = display.rows
        #expect(rows.map(\.id) == [.claude, .codex, .agy])
        #expect(rows.map(\.agent.name) == ["Claude Code", "Codex", "Antigravity CLI"])
        #expect(rows.map { $0.metrics.map { $0.display(locale: locale) } } ==
                [["0%", "—", "100%"], ["<0.1%", "1.8%", "—"], ["—", "—", "—"]])
        #expect(rows.map { $0.spoken(locale: locale) } == [
            "CPU, 0%. Estimated memory footprint, no current reading. Disk input and output, share of bytes read and written across measured agents, 100%.",
            "CPU, less than 0.1%. Estimated memory footprint, 1.8%. Disk input and output, no current reading.",
            "Not detected.",
        ])
    }

    @Test func agentActivityHelpExplainsTheDiskIOByteShare() {
        #expect(MacResourcesView.activityHelp.hasSuffix("Disk I/O is a share of bytes read and written across measured agents."))
    }

    @Test func idleDiskIsDistinctFromZeroShareAndUnavailable() throws {
        let reading = MacResourceReading(cpu: 20, memory: 62, diskUsed: 47, agents: [
            .init(agent: .claude, cpu: 0, memory: 1, diskIO: nil, diskIOIdle: true),
            .init(agent: .codex, cpu: 0, memory: 2, diskIO: nil),
        ])
        let rows = MacResourceDisplay(reading: reading).rows
        let idle = try #require(rows[0].metrics.last)
        let unavailable = try #require(rows[1].metrics.last)
        let zero = MacResourceDisplay.Metric(label: "Disk I/O", value: 0)
        #expect([idle, unavailable, zero].map { $0.display(locale: locale) } == ["Idle", "—", "0%"])
        #expect(idle.spoken(locale: locale) == "Disk input and output, idle.")
        #expect(unavailable.spoken(locale: locale) == "Disk input and output, no current reading.")
    }

    @Test func statusMeasuresThroughTheFirstIntervalEvenWhenMemoryIsAvailable() {
        let agents = [AgentResourceReading(agent: .claude, cpu: nil, memory: 1, diskIO: nil)]
        let first = MacResourceReading(cpu: nil, memory: 62, diskUsed: 47, agents: agents, isMeasuring: true)
        let waiting = MacResourceDisplay(reading: first)
        #expect(waiting.status == "Measuring…")
        #expect(waiting.mac.map { $0.display(locale: locale) } == ["—", "62%", "47%"])
        #expect(waiting.mac.first?.spoken(locale: locale) == "CPU, measuring.")
        #expect(waiting.rows.first?.spoken(locale: locale) ==
                "CPU, measuring. Estimated memory footprint, 1%. Disk input and output, measuring.")

        let second = MacResourceReading(cpu: nil, memory: 62, diskUsed: 47, agents: agents)
        let measured = MacResourceDisplay(reading: second)
        #expect(measured.status == nil)
        #expect(measured.mac.first?.spoken(locale: locale) == "CPU, no current reading.")
        #expect(measured.rows.first?.spoken(locale: locale) ==
                "CPU, no current reading. Estimated memory footprint, 1%. Disk input and output, no current reading.")
    }

    @Test func waitingEmptyAndUnavailableKeepTheSameLayout() {
        let waiting = MacResourceDisplay(reading: nil)
        #expect(waiting.status == "Measuring…")
        #expect(waiting.rows.map(\.status) == Array(repeating: .measuring, count: 3))
        let failed = MacResourceDisplay(reading: unavailable)
        #expect(failed.status == "Readings unavailable")
        #expect(failed.rows.map(\.status) == Array(repeating: .unavailable, count: 3))
        #expect(failed.mac.map { $0.display(locale: locale) } == ["—", "62%", "—"])
        let noAgents = MacResourceDisplay(reading: empty)
        #expect(noAgents.status == "No agents detected")
        #expect(noAgents.rows.map(\.status) == Array(repeating: .notDetected, count: 3))

        let first = empty
        let heights = [nil, unavailable, empty, populated].map { reading in
            NSHostingView(rootView: MacResourcesView(fixture: reading, makeSample: { { first } })
                .frame(width: Metrics.expandedWidth - 36)
                .environment(\.locale, locale)).fittingSize.height
        }
        #expect(heights.allSatisfy { $0 > 0 && $0 == heights.first })
    }

    @Test func planAndMacPagesRenderOnlyTheirOwnReadings() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support,
                              claudeStatus: .absent, agyStatus: .absent, showCodex: true)
        func render(mac: Bool, reading: MacResourceReading) throws -> Shot {
            let view = UsagePanel(usage: usage, now: now, resourceSnapshot: reading, showsMacResources: mac)
                .frame(width: Metrics.expandedWidth)
                .background(Color.black)
                .environment(\.colorScheme, .dark)
                .environment(\.bellhopSnapshot, true)
            return Shot(try #require(Snapshot.render(view, scale: 1)))
        }

        let plan = try render(mac: false, reading: populated)
        let mac = try render(mac: true, reading: populated)
        #expect(try render(mac: false, reading: unavailable).isEqual(to: plan))
        #expect(try !render(mac: true, reading: unavailable).isEqual(to: mac))

        let window = try #require(LimitWindow(minutes: 300, used: 36, reset: now.timeIntervalSince1970 + 1_800))
        usage.record(UsageReading(windows: [window], seenAt: now), for: .codex)
        #expect(try !render(mac: false, reading: populated).isEqual(to: plan))
        #expect(try render(mac: true, reading: populated).isEqual(to: mac))
    }

    @Test func readsImmediatelyAndOnlyTakesAnotherReadingAfterThePause() async {
        let monitor = MacResourceMonitor()
        var factories = 0
        var readings = [populated, empty]
        let counter = SampleCounter(readings)
        await monitor.run(makeSample: {
            factories += 1
            return { await counter.next() }
        }, pause: {
            let expected = readings.removeFirst()
            #expect(monitor.reading == expected)
            if readings.isEmpty { throw CancellationError() }
        })
        #expect(factories == 1)
        #expect(readings.isEmpty)
        #expect(monitor.reading == nil)
    }

    @Test func cancellationAndReopenRejectThePreviousRunsLateReading() async throws {
        let monitor = MacResourceMonitor()
        let firstReading = empty
        let gate = SampleGate(first: firstReading, late: unavailable)
        let first = Task {
            await monitor.run(makeSample: { { await gate.wait() } }, pause: {
                #expect(monitor.reading == firstReading)
            })
        }
        defer {
            first.cancel()
            gate.finish()
        }
        try await mainActorWait { gate.isWaiting }
        #expect(monitor.reading == firstReading)
        first.cancel()
        try await mainActorWait { monitor.reading == nil }

        let fresh = populated
        let second = Task { await monitor.run(makeSample: { { fresh } }) }
        defer { second.cancel() }
        try await mainActorWait { monitor.reading == fresh }
        gate.finish()
        await first.value
        #expect(monitor.reading == fresh)
        second.cancel()
        await second.value
        #expect(monitor.reading == nil)
    }

    private actor SampleCounter {
        private var samples: [MacResourceReading]
        init(_ samples: [MacResourceReading]) { self.samples = samples }
        func next() -> MacResourceReading { samples.removeFirst() }
    }

    @MainActor private final class SampleGate {
        private var first: MacResourceReading?
        private let late: MacResourceReading
        private var continuation: CheckedContinuation<MacResourceReading, Never>?
        private var finished = false
        var isWaiting: Bool { continuation != nil }

        init(first: MacResourceReading, late: MacResourceReading) {
            self.first = first
            self.late = late
        }

        func wait() async -> MacResourceReading {
            if let first {
                self.first = nil
                return first
            }
            if finished { return late }
            return await withCheckedContinuation { continuation = $0 }
        }

        func finish() {
            finished = true
            continuation?.resume(returning: late)
            continuation = nil
        }
    }
}

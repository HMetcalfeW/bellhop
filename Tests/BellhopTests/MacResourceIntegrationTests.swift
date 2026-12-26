import AppKit
import Darwin
import SwiftUI
import Testing
@testable import Bellhop

@Suite @MainActor struct MacResourceIntegrationTests {
    @Test func liveSourcesReadMacAndTestProcessStats() throws {
        let sources = MacResourceSampler.Sources.live()
        let host = sources.host()
        #expect(host.physicalBytes > 0)
        #expect(host.activeCores > 0)
        let ticks = try #require(host.ticks)
        #expect(ticks.user > 0 || ticks.system > 0 || ticks.idle > 0)
        let pages = try #require(host.pages)
        #expect(pages.pageBytes > 0)
        #expect(pages.wired > 0)

        let counters = try #require(sources.counters(getpid()))
        let footprint = try #require(counters.footprint)
        #expect(footprint > 0)
        #expect(counters.cpuTicks != nil)
        #expect(counters.diskBytes != nil)
    }

    @Test func removingHostedResourcesCancelsTheInFlightSample() async throws {
        let probe = SampleProbe()
        let host = NSHostingView(rootView: AnyView(MacResourcesView(fixture: nil, makeSample: {
            { await probe.sample() }
        })))
        let frame = CGRect(x: 0, y: 0, width: 440, height: 220)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer {
            window.contentView = nil
            probe.finish()
        }

        host.layoutSubtreeIfNeeded()
        try await mainActorWait { probe.calls > 0 }
        try #require(probe.calls == 1)
        #expect(probe.cancelledCalls == 0)

        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { probe.cancelledCalls > 0 }
        #expect(probe.cancelledCalls == 1)
        #expect(probe.calls == 1)
    }

    @MainActor private final class SampleProbe {
        private let gate = AsyncStream<Void>.makeStream()
        private(set) var calls = 0
        private(set) var cancelledCalls = 0

        func sample() async -> MacResourceReading {
            calls += 1
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled { cancelledCalls += 1 }
            return MacResourceReading(cpu: 12, memory: 34, diskUsed: 56, agents: [])
        }

        func finish() { gate.continuation.finish() }
    }
}

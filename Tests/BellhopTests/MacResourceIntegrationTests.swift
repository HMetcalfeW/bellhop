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
        let resources = AnyView(MacResourcesView(fixture: nil, makeSample: {
            { await probe.sample() }
        }))
        let host = NSHostingView(rootView: resources)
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
        #expect(probe.inFlightCalls == 1)
        #expect(probe.cancelledCalls == 0)

        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { probe.cancelledCalls > 0 }
        #expect(probe.cancelledCalls == 1)
        #expect(probe.calls == 1)

        host.rootView = resources
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { probe.calls > 1 }
        #expect(probe.calls == 2)
        #expect(probe.inFlightCalls == 1)
        #expect(probe.cancelledCalls == 1)
    }

    @Test func onlyThisMacMountsTheResourceSampler() async throws {
        let probe = SampleProbe()
        defer { probe.finish() }
        let folders = try StorageTestFolders()
        defer { folders.remove() }
        let storage = StorageWatch(support: folders.support, home: folders.home, dependencies: .init(polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: folders.home.appendingPathComponent("Library/Caches"))
        let usage = tempTaskUsage()
        let controller = IslandController(store: Snapshot.demoStore(), history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: usage,
                                          makeResourceSample: { { await probe.sample() } }, usageMonitoring: monitoring)
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.pointerLocation = { CGPoint(x: -5000, y: -5000) }
        controller.ui.taskUsage = usage
        controller.ui.usageConcernFixture = .resource(.disk(freeBytes: 1_000))
        let panel = IslandPanel(frame: CGRect(x: 0, y: 0, width: 200, height: 32))
        panel.ordersFront = false
        controller.buildWindow(using: panel)
        controller.set(.expanded, opener: .click)
        let host = try #require(panel.contentView)
        let ui = controller.ui

        func waitFor(_ target: IslandTarget) async throws {
            try await mainActorWait {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                return ui.targets.contains { $0.target == target && !$0.rect.isEmpty }
            }
        }

        try await waitFor(.openUsage)
        controller.perform(.openUsage)
        try await waitFor(.navigationBack(.usage))
        #expect(probe.calls == 0)
        #expect(!ui.usageStorageExpanded)
        #expect(!ui.targets.contains { $0.target.isUsageControl })

        controller.handle(.close)
        try await waitFor(.openMacResources)
        controller.perform(.openMacResources)
        try await waitFor(.usage(.storage))
        try await mainActorWait { probe.calls > 0 }
        #expect(probe.calls == 1)
        #expect(probe.inFlightCalls == 1)
        #expect(probe.cancelledCalls == 0)
        #expect(ui.usageStorageExpanded)

        controller.perform(.navigationBack(.macResources))
        try await waitFor(.openMacResources)
        try await mainActorWait { probe.cancelledCalls > 0 }
        #expect(probe.cancelledCalls == 1)
        #expect(probe.calls == 1)
        #expect(probe.inFlightCalls == 0)
        #expect(ui.navigationFocus?.focus == .target(.openMacResources))
    }

    @Test(arguments: [false, true])
    func storageOptOutShowsFeedbackOnlyWhenQuitIsDeclined(_ blocksClear: Bool) async throws {
        let folders = try StorageTestFolders()
        defer { folders.remove() }
        let storage = StorageWatch(support: folders.support, home: folders.home, dependencies: .init(polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: folders.home.appendingPathComponent("Library/Caches"))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        await storage.waitForPersistence()
        let store = StorageHistoryStore(support: folders.support)
        try #require(try store.load(home: folders.home).enabled)

        let ordinaryQuit = AppDelegate.storageTerminationReply(monitoring: monitoring, reply: { _ in
            Issue.record("An ordinary quit should not need a deferred reply")
        }, showBlockedQuit: { _ in
            Issue.record("An ordinary quit should not present a Storage alert")
        })
        #expect(ordinaryQuit == .terminateNow)

        if blocksClear {
            let moved = folders.base.appendingPathComponent("MovedSupport")
            try FileManager.default.moveItem(at: folders.support, to: moved)
            try FileManager.default.removeItem(at: moved.appendingPathComponent("StorageWatch.revoked"))
            try Data().write(to: folders.support)
        }
        monitoring.setEnabled(false)

        var replies: [Bool] = []
        var messages: [String] = []
        let deferredQuit = AppDelegate.storageTerminationReply(monitoring: monitoring, reply: { replies.append($0) },
                                                               showBlockedQuit: { message in
            #expect(replies == [false])
            messages.append(message)
        })
        #expect(deferredQuit == .terminateLater)
        #expect(replies.isEmpty)
        try await mainActorWait { !replies.isEmpty }
        #expect(replies == [!blocksClear])
        #expect(storage.revocationUnconfirmed == blocksClear)
        if blocksClear {
            try #require(messages.count == 1)
            #expect(messages[0].contains("This Mac"))
            #expect(messages[0].contains("expand Storage"))
            #expect(messages[0].contains("Try Again"))
        } else {
            #expect(messages.isEmpty)
        }
    }

    @MainActor private final class SampleProbe {
        private var pending: [Int: AsyncStream<Void>.Continuation] = [:]
        private var finished = false
        private(set) var calls = 0
        private(set) var cancelledCalls = 0
        var inFlightCalls: Int { pending.count }

        func sample() async -> MacResourceReading {
            let reading = MacResourceReading(cpu: 12, memory: 34, diskUsed: 56, agents: [])
            guard !finished else { return reading }
            calls += 1
            let call = calls
            // Cancelling an iterator ends its stream, so each invocation needs its own gate.
            let gate = AsyncStream<Void>.makeStream()
            pending[call] = gate.continuation
            defer { pending[call] = nil }
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled { cancelledCalls += 1 }
            return reading
        }

        func finish() {
            finished = true
            for gate in pending.values { gate.finish() }
        }
    }
}

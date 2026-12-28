import Dispatch
import Observation

enum ResourceConcern: Equatable, Sendable {
    case disk(freeBytes: Int64)
    case memory
    case cpu
}

@MainActor @Observable
final class ResourceWatch {
    typealias Delivery = @MainActor @Sendable (Event) -> Void
    typealias Monitor = @MainActor (_ deliver: @escaping Delivery) -> (@Sendable () -> Void)
    typealias ExpiryDelivery = @MainActor @Sendable (ContinuousClock.Instant) -> Void
    typealias ExpiryScheduler = @MainActor (
        _ deadline: ContinuousClock.Instant, _ fire: @escaping ExpiryDelivery
    ) -> (@Sendable () -> Void)

    enum Event: Sendable {
        case sample(time: ContinuousClock.Instant, ticks: MacResourceSampler.HostTicks?, disk: MacResourceSampler.DiskSpace?)
        case memory(time: ContinuousClock.Instant, elevated: Bool)

        static func memory(time: ContinuousClock.Instant, pressure: DispatchSource.MemoryPressureEvent) -> Event {
            // A coalesced normal event breaks continuity even if pressure was also elevated.
            let elevated = !pressure.contains(.normal) && !pressure.intersection([.warning, .critical]).isEmpty
            return .memory(time: time, elevated: elevated)
        }
    }

    private struct LowSpace {
        let since: ContinuousClock.Instant
        let last: ContinuousClock.Instant
        let freeBytes: Int64
    }

    private static let maximumSampleGap: Duration = .seconds(45)
    private static let pressureDuration: Duration = .seconds(60)
    private static let busyDuration: Duration = .seconds(180)
    private static let lowSpaceLimit: Int64 = 10 * 1_024 * 1_024 * 1_024

    private(set) var concern: ResourceConcern?
    private let monitor: Monitor
    private let scheduleExpiry: ExpiryScheduler
    @ObservationIgnored private var cancelMonitoring: (@Sendable () -> Void)?
    @ObservationIgnored private var expiry: (deadline: ContinuousClock.Instant, cancel: @Sendable () -> Void)?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var lowSpace: LowSpace?
    @ObservationIgnored private var memoryPressureSince: ContinuousClock.Instant?
    @ObservationIgnored private var previousCPU: (time: ContinuousClock.Instant, ticks: MacResourceSampler.HostTicks)?
    @ObservationIgnored private var cpuBusySince: ContinuousClock.Instant?

    convenience init(monitor: @escaping Monitor = ResourceWatch.monitorHost) {
        self.init(monitor: monitor, scheduleExpiry: Self.scheduleLiveExpiry)
    }

    init(monitor: @escaping Monitor, scheduleExpiry: @escaping ExpiryScheduler) {
        self.monitor = monitor
        self.scheduleExpiry = scheduleExpiry
    }

    deinit {
        cancelMonitoring?()
        expiry?.cancel()
    }

    func start() {
        guard !started else { return }
        started = true
        beginMonitoring()
    }

    func stop() {
        guard started else { return }
        started = false
        reset()
    }

    func setSleeping(_ sleeping: Bool) {
        guard self.sleeping != sleeping else { return }
        self.sleeping = sleeping
        if sleeping {
            reset()
        } else {
            beginMonitoring()
        }
    }

    private func beginMonitoring() {
        guard started, !sleeping else { return }
        let generation = generation
        cancelMonitoring = monitor { [weak self] event in
            guard let self, self.generation == generation else { return }
            self.receive(event)
        }
    }

    private func reset() {
        generation &+= 1
        cancelMonitoring?()
        cancelMonitoring = nil
        updateExpiry(nil)
        lowSpace = nil
        memoryPressureSince = nil
        previousCPU = nil
        cpuBusySince = nil
        if concern != nil { concern = nil }
    }

    private func receive(_ event: Event) {
        let now: ContinuousClock.Instant
        switch event {
        case let .sample(time, ticks, disk):
            now = time
            recordDisk(disk, at: time)
            recordCPU(ticks, at: time)
        case let .memory(time, elevated):
            now = time
            memoryPressureSince = elevated ? (memoryPressureSince ?? time) : nil
        }
        updateConcern(at: now)
    }

    private func updateConcern(at now: ContinuousClock.Instant) {
        let next: (concern: ResourceConcern?, deadline: ContinuousClock.Instant?)
        if let lowSpace, lowSpace.last.duration(to: now) < Self.maximumSampleGap,
           lowSpace.since.duration(to: lowSpace.last) >= Self.pressureDuration {
            next = (.disk(freeBytes: lowSpace.freeBytes), lowSpace.last.advanced(by: Self.maximumSampleGap))
        } else if let memoryPressureSince, memoryPressureSince.duration(to: now) >= Self.pressureDuration {
            next = (.memory, nil)
        } else if let cpuBusySince, let previousCPU, previousCPU.time.duration(to: now) < Self.maximumSampleGap,
                  cpuBusySince.duration(to: previousCPU.time) >= Self.busyDuration {
            next = (.cpu, previousCPU.time.advanced(by: Self.maximumSampleGap))
        } else {
            next = (nil, nil)
        }
        if next.concern != concern { concern = next.concern }
        updateExpiry(next.deadline)
    }

    private func updateExpiry(_ deadline: ContinuousClock.Instant?) {
        guard expiry?.deadline != deadline else { return }
        expiry?.cancel()
        expiry = nil
        guard let deadline else { return }
        let generation = generation
        let cancel = scheduleExpiry(deadline) { [weak self] now in
            guard let self, self.generation == generation, self.expiry?.deadline == deadline else { return }
            self.updateConcern(at: now)
        }
        expiry = (deadline, cancel)
    }

    private static func scheduleLiveExpiry(
        _ deadline: ContinuousClock.Instant, _ fire: @escaping ExpiryDelivery
    ) -> @Sendable () -> Void {
        // Sampling can stall its utility queue, so the deadline uses the clock independently.
        let task = Task {
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled else { return }
            fire(.now)
        }
        return { task.cancel() }
    }

    private func recordDisk(_ disk: MacResourceSampler.DiskSpace?, at time: ContinuousClock.Instant) {
        // Compare to a strict 5% limit without rounding or multiplying potentially large byte counts.
        guard let disk, disk.totalBytes > 0, disk.freeBytes >= 0,
              disk.freeBytes < Self.lowSpaceLimit, disk.freeBytes <= (disk.totalBytes - 1) / 20 else {
            lowSpace = nil
            return
        }
        let since = lowSpace.flatMap { Self.contiguous($0.last, time) ? $0.since : nil } ?? time
        lowSpace = LowSpace(since: since, last: time, freeBytes: disk.freeBytes)
    }

    private func recordCPU(_ ticks: MacResourceSampler.HostTicks?, at time: ContinuousClock.Instant) {
        let previous = previousCPU
        previousCPU = ticks.map { (time, $0) }
        guard let previous, Self.contiguous(previous.time, time),
              let busy = ticks?.busy(since: previous.ticks), busy >= 90 else {
            cpuBusySince = nil
            return
        }
        cpuBusySince = cpuBusySince ?? previous.time
    }

    private static func contiguous(_ previous: ContinuousClock.Instant, _ next: ContinuousClock.Instant) -> Bool {
        let interval = previous.duration(to: next)
        return interval > .zero && interval <= maximumSampleGap
    }

    private nonisolated static func monitorHost(deliver: @escaping Delivery) -> @Sendable () -> Void {
        let queue = DispatchQueue(label: "bellhop.resource-watch", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let memory = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(30), leeway: .seconds(5))
        timer.setEventHandler {
            let sample = MacResourceSampler.Sources.readPressureSample()
            let event = Event.sample(time: .now, ticks: sample.ticks, disk: sample.disk)
            DispatchQueue.main.async { deliver(event) }
        }
        memory.setEventHandler {
            let event = Event.memory(time: .now, pressure: memory.data)
            DispatchQueue.main.async { deliver(event) }
        }
        timer.activate()
        memory.activate()
        return {
            timer.cancel()
            memory.cancel()
        }
    }
}

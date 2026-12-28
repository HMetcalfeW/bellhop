import BellhopSupport
import Darwin
import Foundation

struct AgentResourceReading: Equatable, Sendable {
    let agent: AgentID
    let cpu: Double?
    let memory: Double?
    let diskIO: Double?
    let diskIOIdle: Bool

    init(agent: AgentID, cpu: Double?, memory: Double?, diskIO: Double?, diskIOIdle: Bool = false) {
        self.agent = agent
        self.cpu = cpu
        self.memory = memory
        self.diskIO = diskIO
        self.diskIOIdle = diskIOIdle
    }
}

struct MacResourceReading: Equatable, Sendable {
    let cpu: Double?
    let memory: Double?
    let diskUsed: Double?
    let agents: [AgentResourceReading]?
    let isMeasuring: Bool

    init(cpu: Double?, memory: Double?, diskUsed: Double?, agents: [AgentResourceReading]?, isMeasuring: Bool = false) {
        self.cpu = cpu
        self.memory = memory
        self.diskUsed = diskUsed
        self.agents = agents
        self.isMeasuring = isMeasuring
    }
}

actor MacResourceSampler {
    struct HostTicks: Sendable {
        let user, system, nice, idle: UInt32

        func busy(since previous: Self) -> Double? {
            guard user >= previous.user, system >= previous.system,
                  nice >= previous.nice, idle >= previous.idle else { return nil }
            let busy = Double(user - previous.user) + Double(system - previous.system) + Double(nice - previous.nice)
            return MacResourceSampler.percent(busy, of: busy + Double(idle - previous.idle))
        }
    }

    struct MemoryPages: Sendable {
        let active, wired, compressed, purgeable: UInt32
        let pageBytes: UInt64

        func used(of physicalBytes: Double) -> Double? {
            let pages = UInt64(active) + UInt64(wired) + UInt64(compressed)
            guard pageBytes > 0, UInt64(purgeable) <= pages else { return nil }
            let used = Double(pages - UInt64(purgeable)) * Double(pageBytes)
            guard used <= physicalBytes else { return nil }
            return MacResourceSampler.percent(used, of: physicalBytes)
        }
    }

    struct DiskCapacity: Sendable {
        let total, available: UInt64

        var used: Double? {
            guard available <= total else { return nil }
            return MacResourceSampler.percent(Double(total - available), of: Double(total))
        }

        func diskSpace(blockSize: UInt64, importantAvailable: Int64?) -> DiskSpace? {
            guard total > 0, available <= total, blockSize > 0 else { return nil }
            let (totalBytes, overflow) = total.multipliedReportingOverflow(by: blockSize)
            guard !overflow, let totalBytes = Int64(exactly: totalBytes) else { return nil }
            // Valid available blocks are bounded by the total, whose conversion succeeded.
            let availableBytes = Int64(available * blockSize)
            let importantBytes = importantAvailable.flatMap { (0...totalBytes).contains($0) ? $0 : nil }
            // Important-usage capacity can count purgeable space, but may underreport free blocks.
            return DiskSpace(totalBytes: totalBytes, freeBytes: max(availableBytes, importantBytes ?? availableBytes))
        }
    }

    struct DiskSpace: Sendable {
        let totalBytes, freeBytes: Int64
    }

    struct Host: Sendable {
        let ticks: HostTicks?
        let pages: MemoryPages?
        let physicalBytes: UInt64
        let activeCores: Int
        let disk: DiskCapacity?
    }

    struct Process: Equatable, Sendable {
        let pid, parent: pid_t
        let start: ProcessTree.KernelStartTime
        let name: String
    }

    struct CounterPair: Sendable {
        let first, second: UInt64

        func delta(since previous: Self?) -> Double? {
            guard let previous, first >= previous.first, second >= previous.second else { return nil }
            return Double(first - previous.first) + Double(second - previous.second)
        }
    }

    struct Counters: Sendable {
        let cpuTicks: CounterPair?
        let footprint: UInt64?
        let diskBytes: CounterPair?
    }

    struct Sources: Sendable {
        let now: @Sendable () -> TimeInterval
        let host: @Sendable () -> Host
        let processes: @Sendable () -> [Process]?
        let executable: @Sendable (pid_t) -> String?
        let counters: @Sendable (pid_t) -> Counters?
        let ownPID: pid_t
        let secondsPerCPUTick: Double?
    }

    private struct Owner: Equatable {
        let agent: AgentID
        let root: pid_t
        let start: ProcessTree.KernelStartTime
    }

    private struct Root: Equatable {
        let owner: Owner
        let executable: String
    }

    private struct Observation {
        let start: ProcessTree.KernelStartTime
        let owner: Owner
        let counters: Counters
    }

    private struct AgentSample {
        let detected: Set<AgentID>
        let observations: [pid_t: Observation]
    }

    private struct Baseline {
        let time: TimeInterval
        let ticks: HostTicks?
        let observations: [pid_t: Observation]
    }

    private struct Totals {
        var cpuTicks: Double?
        var footprint: Double?
        var diskBytes: Double?

        mutating func add(_ counters: Counters, since previous: Counters?) {
            if let ticks = counters.cpuTicks?.delta(since: previous?.cpuTicks) {
                cpuTicks = (cpuTicks ?? 0) + ticks
            }
            if let bytes = counters.footprint {
                footprint = (footprint ?? 0) + Double(bytes)
            }
            if let bytes = counters.diskBytes?.delta(since: previous?.diskBytes) {
                diskBytes = (diskBytes ?? 0) + bytes
            }
        }
    }

    private let sources: Sources
    private var baseline: Baseline?

    init() {
        sources = .live()
    }

    init(sources: Sources) {
        self.sources = sources
    }

    func sample() -> MacResourceReading {
        let now = sources.now()
        let host = sources.host()
        let agents = readAgents()
        let previous = baseline
        let elapsed = previous.map { now - $0.time }
        let interval = elapsed.flatMap { $0 > 0 && $0 <= 6 ? $0 : nil }
        baseline = now.isFinite ? Baseline(time: now, ticks: host.ticks,
                                           observations: agents?.observations ?? [:]) : nil

        return MacResourceReading(
            cpu: interval.flatMap { _ in previous?.ticks.flatMap { host.ticks?.busy(since: $0) } },
            memory: host.pages?.used(of: Double(host.physicalBytes)),
            diskUsed: host.disk?.used,
            agents: agents.map { readings(for: $0, previous: interval == nil ? [:] : previous?.observations ?? [:],
                                          host: host, interval: interval) },
            isMeasuring: interval == nil
        )
    }

    private func readings(for sample: AgentSample, previous: [pid_t: Observation],
                          host: Host, interval: TimeInterval?) -> [AgentResourceReading] {
        var totals = Dictionary(uniqueKeysWithValues: sample.detected.map { ($0, Totals()) })
        for (pid, reading) in sample.observations {
            let prior = previous[pid].flatMap {
                $0.start == reading.start && $0.owner == reading.owner ? $0.counters : nil
            }
            totals[reading.owner.agent, default: Totals()].add(reading.counters, since: prior)
        }

        let allDiskBytes = totals.values.compactMap(\.diskBytes).reduce(0, +)
        let cpuCapacity = (interval ?? 0) * Double(host.activeCores)
        let tickSeconds = sources.secondsPerCPUTick.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return AgentDescriptor.all.compactMap { descriptor in
            guard let total = totals[descriptor.id] else { return nil }
            return AgentResourceReading(
                agent: descriptor.id,
                cpu: tickSeconds.flatMap { scale in Self.percent(total.cpuTicks.map { $0 * scale }, of: cpuCapacity) },
                memory: Self.percent(total.footprint, of: Double(host.physicalBytes)),
                diskIO: Self.percent(total.diskBytes, of: allDiskBytes),
                diskIOIdle: total.diskBytes == 0 && allDiskBytes == 0
            )
        }
    }

    private static func percent(_ value: Double?, of capacity: Double) -> Double? {
        guard let value, value.isFinite, value >= 0, capacity.isFinite, capacity > 0 else { return nil }
        return 100 * (min(value, capacity) / capacity)
    }

    private func readAgents() -> AgentSample? {
        guard let before = processTable() else { return nil }
        let initialRoots = roots(in: before)
        guard !initialRoots.isEmpty else { return AgentSample(detected: [], observations: [:]) }
        let initialOwners = Self.owners(in: before, roots: initialRoots)
        let counters = initialOwners.keys.reduce(into: [pid_t: Counters]()) { found, pid in
            found[pid] = sources.counters(pid)
        }

        // The two tables bracket every counter read and check each intervening parent, so a
        // replaced or reparented process cannot inherit another's work.
        guard let after = processTable() else { return nil }
        let stable = before.filter { after[$0.key] == $0.value }
        let finalRoots = roots(in: stable)
        let verifiedRoots = initialRoots.filter { finalRoots[$0.key] == $0.value }
        let finalOwners = Self.owners(in: stable, roots: finalRoots)
        let observations = counters.reduce(into: [pid_t: Observation]()) { found, entry in
            let (pid, reading) = entry
            guard let process = stable[pid], let owner = finalOwners[pid], initialOwners[pid] == owner,
                  verifiedRoots[owner.root] != nil else { return }
            found[pid] = Observation(start: process.start, owner: owner, counters: reading)
        }
        return AgentSample(detected: Set(verifiedRoots.values.map(\.owner.agent)), observations: observations)
    }

    private func processTable() -> [pid_t: Process]? {
        guard let processes = sources.processes() else { return nil }
        var duplicates: Set<pid_t> = []
        var table: [pid_t: Process] = [:]
        for process in processes where process.pid > 1 && process.pid != sources.ownPID
            && process.parent != process.pid && process.start.tvSec > 0 && (0..<1_000_000).contains(process.start.tvUsec)
            && !Self.bellhopNames.contains(process.name) {
            if table.updateValue(process, forKey: process.pid) != nil { duplicates.insert(process.pid) }
        }
        for pid in duplicates { table.removeValue(forKey: pid) }
        return table
    }

    private func roots(in table: [pid_t: Process]) -> [pid_t: Root] {
        table.values.reduce(into: [:]) { roots, process in
            guard Self.isCandidate(process.name), let executable = sources.executable(process.pid),
                  let agent = Self.agent(name: process.name, executable: executable) else { return }
            roots[process.pid] = Root(owner: Owner(agent: agent, root: process.pid, start: process.start),
                                      executable: executable)
        }
    }

    private static func owners(in table: [pid_t: Process], roots: [pid_t: Root]) -> [pid_t: Owner] {
        var owners = roots.mapValues(\.owner)
        var unattributed: Set<pid_t> = []
        for process in table.values where owners[process.pid] == nil && !unattributed.contains(process.pid) {
            var path: Set<pid_t> = []
            var current = process
            while owners[current.pid] == nil && !unattributed.contains(current.pid)
                && path.insert(current.pid).inserted {
                guard let parent = table[current.parent], Self.couldBeParent(parent, of: current) else { break }
                current = parent
            }
            if let owner = owners[current.pid] {
                for pid in path { owners[pid] = owner }
            } else {
                unattributed.formUnion(path)
            }
        }
        return owners
    }

    private static func couldBeParent(_ parent: Process, of child: Process) -> Bool {
        let start = parent.start
        let later = child.start
        return (start.tvSec, start.tvUsec) <= (later.tvSec, later.tvUsec)
    }

    private static let bellhopNames: Set<String> = ["Bellhop", "bellhop", "bellhop-hook"]
    private static let codexNames: Set<String> = ["codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin"]
    private static let candidateNames = Set(codexNames.map { String($0.prefix(Int(MAXCOMLEN))) })
        .union(["claude", "agy", "antigravity"])

    private static func isCandidate(_ name: String) -> Bool {
        candidateNames.contains(name) || isVersion(name)
    }

    private static func isVersion(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
    }

    private static func agent(name: String, executable: String) -> AgentID? {
        guard executable.hasPrefix("/") else { return nil }
        let components = executable.split(separator: "/")
        guard let file = components.last, name == String(file.prefix(Int(MAXCOMLEN))) else { return nil }
        if codexNames.contains(String(file)) { return .codex }
        if file == "claude" || (isVersion(String(file)) && components.dropLast().suffix(2) == ["claude", "versions"]) {
            return .claude
        }
        if file == "agy" || (file == "antigravity" && components.dropLast().dropLast().suffix(2) == ["Caskroom", "antigravity-cli"]) {
            return .agy
        }
        return nil
    }
}

extension MacResourceSampler.Sources {
    private static let dataVolume = "/System/Volumes/Data"

    static func live() -> Self {
        let origin = ContinuousClock.now
        let ownPID = getpid()
        var timebase = mach_timebase_info_data_t()
        let validTimebase = mach_timebase_info(&timebase) == KERN_SUCCESS && timebase.denom > 0 && timebase.numer > 0
        // proc_pid_rusage reports CPU time in Mach absolute ticks, including on Apple Silicon.
        let secondsPerTick = validTimebase ? Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000 : nil
        return Self(now: {
            let elapsed = origin.duration(to: .now).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }, host: { readHost() }, processes: { readProcesses(ownPID: ownPID) },
        executable: { SessionStop.processPath($0) }, counters: { readCounters($0) },
        ownPID: ownPID, secondsPerCPUTick: secondsPerTick)
    }

    private static func readProcesses(ownPID: pid_t) -> [MacResourceSampler.Process]? {
        let uid = getuid()
        let processes = ProcessTree.kernelProcesses(uid: uid)
        // The app must appear in a successful same-user read. ProcessTree also uses [] for errors.
        guard processes.contains(where: { $0.kp_proc.p_pid == ownPID }) else { return nil }
        return processes.compactMap { info in
            guard info.kp_eproc.e_ucred.cr_uid == uid, let start = ProcessTree.kernelStartTime(of: info) else { return nil }
            return MacResourceSampler.Process(pid: info.kp_proc.p_pid, parent: info.kp_eproc.e_ppid,
                                              start: start, name: ProcessTree.name(of: info))
        }
    }

    private static func readCounters(_ pid: pid_t) -> MacResourceSampler.Counters? {
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0 else { return nil }
        return MacResourceSampler.Counters(cpuTicks: .init(first: usage.ri_user_time, second: usage.ri_system_time),
                                           footprint: usage.ri_phys_footprint,
                                           diskBytes: .init(first: usage.ri_diskio_bytesread, second: usage.ri_diskio_byteswritten))
    }

    private static func readHost() -> MacResourceSampler.Host {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let system = ProcessInfo.processInfo
        return MacResourceSampler.Host(ticks: readHostTicks(host), pages: readMemoryPages(host),
                                       physicalBytes: system.physicalMemory, activeCores: system.activeProcessorCount,
                                       disk: readDiskCapacity()?.capacity)
    }

    static func readPressureSample() -> (ticks: MacResourceSampler.HostTicks?, disk: MacResourceSampler.DiskSpace?) {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ticks = readHostTicks(host)
        guard let (capacity, blockSize) = readDiskCapacity() else { return (ticks, nil) }
        let values = try? URL(fileURLWithPath: dataVolume, isDirectory: true)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let disk = capacity.diskSpace(blockSize: blockSize, importantAvailable: values?.volumeAvailableCapacityForImportantUsage)
        return (ticks, disk)
    }

    private static func readHostTicks(_ host: host_t) -> MacResourceSampler.HostTicks? {
        var info = host_cpu_load_info_data_t()
        let capacity = MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == capacity else { return nil }
        let (user, system, idle, nice) = info.cpu_ticks
        return MacResourceSampler.HostTicks(user: user, system: system, nice: nice, idle: idle)
    }

    private static func readMemoryPages(_ host: host_t) -> MacResourceSampler.MemoryPages? {
        var info = vm_statistics64_data_t()
        let wordSize = MemoryLayout<integer_t>.size
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / wordSize
        // Through rev1: the next field after compressor and file/anonymous page counts.
        guard let revision1Bytes = MemoryLayout<vm_statistics64_data_t>.offset(of: \.swapped_count) else { return nil }
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        guard result == KERN_SUCCESS, count >= revision1Bytes / wordSize,
              host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        return MacResourceSampler.MemoryPages(active: info.active_count, wired: info.wire_count,
                                              compressed: info.compressor_page_count, purgeable: info.purgeable_count,
                                              pageBytes: UInt64(pageSize))
    }

    private static func readDiskCapacity() -> (capacity: MacResourceSampler.DiskCapacity, blockSize: UInt64)? {
        var space = statfs()
        guard statfs(dataVolume, &space) == 0 else { return nil }
        let mountedOn = withUnsafeBytes(of: space.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard mountedOn == dataVolume, space.f_flags & UInt32(MNT_LOCAL) != 0, space.f_bsize > 0 else { return nil }
        return (.init(total: space.f_blocks, available: space.f_bavail), UInt64(space.f_bsize))
    }
}

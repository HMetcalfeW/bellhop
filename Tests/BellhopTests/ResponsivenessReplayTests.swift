import BellhopSupport
import Foundation
import Observation
import Testing
@testable import Bellhop

@Suite(.serialized) @MainActor struct ResponsivenessReplayTests {
    private struct Worker: Equatable {
        let id: String
        let parent: String?
        let label: String
        let startedAt: Date
    }

    private struct Row: Equatable {
        let id: String
        let phase: Phase
        let attention: AttentionKind?
        let attentionFrom: String?
        let shells: [BackgroundShell]
        let workers: [Worker]
    }

    private struct Question: Equatable {
        let session: String
        let worker: String?
        let receipt: UInt64?
    }

    private struct Frame: Equatable {
        let rows: [Row]
        let questions: [Question]
        let callbacks: [String]
        let receipts: [Int]
        let scans: [Int32]
    }

    private final class InvalidatingOperationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    private final class Replay {
        let store: SessionStore
        let home: URL
        private var callbacks: [String] = []
        private var scans: [Int32] = []
        private var events = 0, ticks = 0, reads = 0, metadataJobs = 0, scanTotal = 0
        private let invalidatingOperations = InvalidatingOperationCounter()
        private var armedAt: Int?
        private(set) var frames: [Frame] = []
        private(set) var timings: ReplayTimings?
        var time = 0.0

        init(measure: Bool) throws {
            _ = TestEnv.support
            home = TestEnv.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"),
                                                    withIntermediateDirectories: true)
            let jobs = Jobs()
            store = SessionStore(metadataWork: { jobs.work.append($0) }, metadataDelivery: { $0() },
                                 metadataRetry: { jobs.retries.append($0) }, scheduleRolloutFallback: { _ in })
            self.jobs = jobs
            store.clock = { [unowned self] in at(self.time) }
            store.exactProcessStartLookup = { _ in nil }
            store.codexHome = home
            store.codexSpoolDirectory = home.appendingPathComponent("spool")
            store.onAdd = { [unowned self] in self.callbacks.append("add \($0.id)") }
            store.onLiveEvent = { [unowned self] in self.callbacks.append("event \($0.id) \($1)") }
            store.onTransition = { [unowned self] row, old in
                self.callbacks.append("phase \(row.id) \(old.rawValue) \(row.phase.rawValue)")
            }
            timings = measure ? ReplayTimings() : nil
        }

        // The callbacks remain synchronous. The fixture decides when queued work can run.
        private final class Jobs {
            var work: [() -> Void] = []
            var retries: [() -> Void] = []
        }
        private let jobs: Jobs

        func clean() { try? FileManager.default.removeItem(at: home) }

        @discardableResult
        func send(_ name: String, to id: String, agent: String, pid: Int? = nil,
                  timestamp: Double? = nil, fields: [String: Any] = [:], replay: Bool = false) -> Frame {
            time += 0.25
            let event = agentEnvelope(name, session: id, agent: agent, ts: timestamp ?? time, pid: pid, extra: fields)
            events += 1
            armObservation()
            measure("ingest") { store.ingest(event, replay: replay) }
            flushMetadata()
            return capture()
        }

        func prune(descendants: [Int32: [ProcessTree.Descendant]]) -> Frame {
            time += 4
            ticks += 1
            armObservation()
            measure("housekeeping") {
                store.prune(now: at(time), alive: { $0 > 0 }, descendants: { pid in
                    scans.append(pid)
                    scanTotal += 1
                    return descendants[pid, default: []]
                }, startOf: { _ in nil })
            }
            return capture()
        }

        func rollout(_ id: String, parent: String, root: String) throws -> String {
            let file = rolloutURL(id)
            let record: [String: Any] = ["type": "session_meta", "payload": [
                "id": id, "session_id": root, "parent_thread_id": parent, "source": "cli",
            ]]
            var line = try JSONSerialization.data(withJSONObject: record)
            line.append(10)
            try line.write(to: file)
            return file.path
        }

        func rolloutURL(_ id: String) -> URL { home.appendingPathComponent("sessions/rollout-\(id).jsonl") }

        func deliverRetries() -> Frame {
            armObservation()
            let pending = jobs.retries
            jobs.retries.removeAll()
            pending.forEach { $0() }
            flushMetadata()
            return capture()
        }

        private func flushMetadata() {
            guard !jobs.work.isEmpty else { return }
            measure("fixture-metadata") {
                while !jobs.work.isEmpty {
                    let pending = jobs.work
                    jobs.work.removeAll()
                    metadataJobs += pending.count
                    pending.forEach { $0() }
                }
            }
        }

        private func armObservation() {
            let count = invalidatingOperations.value
            guard armedAt != count else { return }
            armedAt = count
            withObservationTracking({ _ = store.sessions }, onChange: { [invalidatingOperations] in
                invalidatingOperations.increment()
            })
        }

        private func measure<T>(_ label: StaticString, _ operation: () -> T) -> T {
            guard timings != nil else { return operation() }
            let start = DispatchTime.now().uptimeNanoseconds
            let result = operation()
            timings?.record(label, nanoseconds: DispatchTime.now().uptimeNanoseconds - start)
            return result
        }

        private func capture() -> Frame {
            func workers(_ nodes: [SubagentNode], parent: String? = nil) -> [Worker] {
                nodes.flatMap { node in
                    [Worker(id: node.id, parent: parent, label: node.agent.displayLabel, startedAt: node.agent.startedAt)]
                        + workers(node.children, parent: node.id)
                }
            }
            reads += 1
            let frame = measure("session-projection") {
                let rows = store.ordered.map { row in
                    Row(id: row.id, phase: row.phase, attention: row.attention?.kind, attentionFrom: row.attentionFrom,
                        shells: row.shells, workers: workers(row.subagentTree))
                }
                let questions = store.questionIndex.entries.map {
                    Question(session: $0.sessionID, worker: $0.workerID, receipt: $0.receiptOrder)
                }
                return Frame(rows: rows, questions: questions, callbacks: callbacks,
                             receipts: [.claude, .codex, .agy].map(store.hookReceiptRevision(for:)), scans: scans.sorted())
            }
            callbacks.removeAll()
            scans.removeAll()
            frames.append(frame)
            return frame
        }

        var workCounts: [Int] { [events, ticks, reads, metadataJobs, scanTotal, invalidatingOperations.value] }

        func addCounts(to report: inout ReplayTimings) {
            report.count("hook-envelopes", total: events)
            report.count("housekeeping-ticks", total: ticks)
            report.count("session-projections", total: reads)
            report.count("fixture-metadata-jobs", total: metadataJobs)
            report.count("fixture-descendant-scans", total: scanTotal)
            report.count("invalidating-operations", total: invalidatingOperations.value)
        }
    }

    @Test(arguments: [(0, 0), (1, 1), (7, 0), (7, 1), (7, 3)])
    func shellChecksAndGrace(sessionCount: Int, eligible: Int) throws {
        let replay = try Replay(measure: false)
        defer { replay.clean() }
        shellWorkload(replay, sessions: sessionCount, eligible: eligible)
    }

    @Test(arguments: [1, 2]) func workerOwnershipAndOrder(rootCount: Int) throws {
        let replay = try Replay(measure: false)
        defer { replay.clean() }
        try workerWorkload(replay, roots: rootCount, workersPerRoot: 4)
    }

    // Run with BELLHOP_REPLAY=1 and add `--configuration release` to BELLHOP_SWIFTPM_FLAGS.
    @Test(.enabled(if: ReplayTimings.enabled)) func profile() throws {
        try compare("idle") { shellWorkload($0, sessions: 0, eligible: 0) }
        try compare("single") { shellWorkload($0, sessions: 1, eligible: 1) }
        try compare("mixed-no-eligible-shells") { shellWorkload($0, sessions: 7, eligible: 0) }
        try compare("mixed-one-eligible-shell") { shellWorkload($0, sessions: 7, eligible: 1) }
        try compare("mixed-three-eligible-shells") { shellWorkload($0, sessions: 7, eligible: 3) }
        try compare("workers-one-root") { try workerWorkload($0, roots: 1, workersPerRoot: 32) }
        try compare("workers-eight-roots") { try workerWorkload($0, roots: 8, workersPerRoot: 4) }
    }

    private func compare(_ label: StaticString, run: (Replay) throws -> Void) throws {
        for measure in [false, true] {
            let warmup = try Replay(measure: measure)
            defer { warmup.clean() }
            try run(warmup)
        }

        var measured = ReplayTimings(), control = ReplayTimings()
        for pair in 0..<4 {
            let observed = try Replay(measure: true)
            defer { observed.clean() }
            let unmeasured = try Replay(measure: false)
            defer { unmeasured.clean() }
            for replay in pair.isMultiple(of: 2) ? [observed, unmeasured] : [unmeasured, observed] {
                let start = DispatchTime.now().uptimeNanoseconds
                try run(replay)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                if let stages = replay.timings {
                    measured.merge(stages)
                    measured.record("whole-workload", nanoseconds: elapsed)
                    replay.addCounts(to: &measured)
                } else {
                    control.record("whole-workload", nanoseconds: elapsed)
                    replay.addCounts(to: &control)
                }
            }
            #expect(observed.frames == unmeasured.frames)
            #expect(observed.workCounts == unmeasured.workCounts)
        }
        print("replay \(label) probes=on")
        measured.report()
        print("replay \(label) probes=off")
        control.report()
    }

    private func shellWorkload(_ replay: Replay, sessions: Int, eligible: Int) {
        let agents = Array(["claude", "claude", "claude", "codex", "codex", "codex", "agy"].prefix(sessions))
        let ids = agents.indices.map { "session-\($0)" }
        let shell = "go test ./..."
        let pids = (0..<eligible).map { Int32(6100 + $0) }
        for index in agents.indices {
            let frame = replay.send("SessionStart", to: ids[index], agent: agents[index], pid: 6100 + index)
            #expect(frame.rows.map(\.id) == Array(ids.prefix(index + 1)))
            #expect(frame.callbacks == ["add \(ids[index])", "event \(ids[index]) SessionStart"])
        }
        let wrapper = "/bin/zsh -c source /fixture/.claude/shell-snapshots/snapshot-zsh-fixture.sh"
            + " 2>/dev/null || true && eval '\(shell)' < /dev/null && pwd -P >| /tmp/claude-fixture-cwd"
        for (index, pid) in pids.enumerated() {
            let tool: [String: Any] = ["tool_name": "Bash", "tool_use_id": "call-\(index)",
                                       "tool_input": ["command": shell, "run_in_background": true]]
            replay.send("UserPromptSubmit", to: ids[index], agent: "claude", pid: Int(pid))
            replay.send("PreToolUse", to: ids[index], agent: "claude", pid: Int(pid), fields: tool)
            replay.send("PostToolUse", to: ids[index], agent: "claude", pid: Int(pid), fields: tool)
            let frame = replay.send("Stop", to: ids[index], agent: "claude", pid: Int(pid), fields: [
                "background_tasks": [["id": "shell-\(index)", "type": "shell", "status": "running", "command": shell]],
            ])
            #expect(frame.rows.first { $0.id == ids[index] }?.phase == .working)
        }
        let tickStart = replay.time
        for tick in 1...28 {
            var processes: [Int32: [ProcessTree.Descendant]] = [:]
            for (index, pid) in pids.enumerated() where tick <= index + 1 {
                processes[pid] = [.init(pid: pid + 100, command: wrapper,
                                        started: at(tickStart))]
            }
            let frame = replay.prune(descendants: processes)
            #expect(frame.scans == pids)
            #expect(frame.receipts == [min(sessions, 3) + 4 * eligible, max(0, min(3, sessions - 3)), sessions == 7 ? 1 : 0])
            #expect(frame.rows.map(\.id) == ids)
            for index in pids.indices {
                let row = frame.rows[index]
                let ended = index + 3
                let finished = ended + 23
                #expect(row.phase == (tick < finished ? .working : .yourTurn))
                #expect(row.shells.map(\.id) == (tick < finished ? ["shell-\(index)"] : []))
                let endedAt = (ended..<finished).contains(tick) ? at(tickStart + Double(ended * 4)) : nil
                #expect(row.shells.first?.endedAt == endedAt)
            }
            let expected = pids.indices.filter { tick == $0 + 26 }.map { "phase \(ids[$0]) working yourTurn" }
            #expect(frame.callbacks == expected)
        }
    }

    private func workerWorkload(_ replay: Replay, roots: Int, workersPerRoot: Int) throws {
        let rootIDs = (0..<roots).map { "root-\($0)" }
        let workers = rootIDs.map { root in
            ["\(root)-aabcdef", "\(root)-babcdef"] + (2..<workersPerRoot).map { "\(root)-worker-\(100000 + $0)" }
        }
        for (index, root) in rootIDs.enumerated() {
            let frame = replay.send("SessionStart", to: root, agent: "codex")
            #expect(frame.rows.map(\.id) == Array(rootIDs.prefix(index + 1)))
        }
        for (root, group) in zip(rootIDs, workers) {
            for (index, child) in group.enumerated() {
                let parent = index == 0 ? group[1] : index == 1 ? group[0] : group[index - 1]
                let path = index == 2 ? replay.rolloutURL(child).path : try replay.rollout(child, parent: parent, root: root)
                let frame = replay.send("SubagentStart", to: root, agent: "codex", fields: [
                    "agent_id": child, "agent_type": "default", "turn_id": "worker-turn", "transcript_path": path,
                ])
                let row = try #require(frame.rows.first { $0.id == root })
                #expect(Set(row.workers.map(\.id)) == Set(group.prefix(index + 1)))
                #expect(row.workers.filter { $0.parent == nil }.map(\.id) == Array(group.prefix(min(index + 1, 3)).reversed()))
                #expect(Set(row.workers.map(\.label)).count == index + 1)
            }
            _ = try replay.rollout(group[2], parent: group[1], root: root)
            let frame = replay.deliverRetries()
            let row = try #require(frame.rows.first { $0.id == root })
            #expect(row.workers.map(\.id) == Array(group.dropFirst()) + [group[0]])
            #expect(row.workers.map(\.parent) == [nil] + group[1..<(group.count - 1)].map(Optional.some) + [nil])
            #expect(row.workers.first?.label == "Subagent babcdef")
            #expect(row.workers.last?.label == "Subagent aabcdef")
        }
        #expect(replay.store.runningSubagentTotal == roots * workersPerRoot)

        let root = rootIDs[0], worker = workers[0][3], other = workers[0][2]
        let ask: [String: Any] = ["tool_name": "AskUserQuestion", "tool_use_id": "ask",
                                  "tool_input": ["questions": [["question": "Which fixture?"]]]]
        let permit = ["tool_name": "Read", "tool_use_id": "permit"]
        func send(_ name: String, child: String, fields: [String: Any] = [:], stale: Double? = nil) -> Frame {
            var event = fields
            event["agent_id"] = child
            event["turn_id"] = "worker-turn"
            return replay.send(name, to: root, agent: "codex", timestamp: stale, fields: event, replay: stale != nil)
        }
        let blocked = send("PermissionRequest", child: worker, fields: permit)
        #expect(blocked.rows.first?.id == root)
        #expect(blocked.rows.first?.attentionFrom == worker)
        #expect(blocked.rows.first?.attention == .permission)
        #expect(blocked.callbacks == ["phase \(root) working attention"])
        let questioned = send("PermissionRequest", child: other, fields: ask)
        let question = try #require(questioned.questions.first)
        #expect(question.session == root && question.worker == other && question.receipt != nil)
        #expect(questioned.questions.count == 1)
        #expect(questioned.callbacks.isEmpty)
        let completion = send("PostToolUse", child: worker, fields: permit)
        #expect(completion.questions == [question])
        #expect(completion.rows.first?.attentionFrom == other)
        let stoppedAt = replay.time
        let stopped = send("SubagentStop", child: other)
        #expect(stopped.questions.isEmpty)
        #expect(stopped.callbacks == ["phase \(root) attention working"])
        #expect(stopped.rows.flatMap(\.workers).count == roots * workersPerRoot - 1)
        let late = send("PermissionRequest", child: other, fields: ask, stale: stoppedAt)
        #expect(late == Frame(rows: stopped.rows, questions: [], callbacks: [], receipts: stopped.receipts, scans: []))
        let replayedStop = replay.send("SubagentStop", to: root, agent: "codex", fields: [
            "agent_id": worker, "turn_id": "worker-turn",
        ], replay: true)
        #expect(replayedStop.rows.flatMap(\.workers).count == roots * workersPerRoot - 2)
        #expect(replayedStop.callbacks.isEmpty && replayedStop.receipts == late.receipts)
    }
}

import Darwin
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// "foobar" is in lock slot 8, "a" in slot 12, "b" in slot 5, "c" in slot 18 and "d" in slot 19, so no two
// share a lock.
@Suite struct CodexSpoolTests {
    private struct Folder {
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var spool: URL { home.appendingPathComponent("spool", isDirectory: true) }
        var pendingFolder: URL { spool.appendingPathComponent(".codex-pending", isDirectory: true) }

        init() throws {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("spool/.codex-pending"),
                                                    withIntermediateDirectories: true)
        }

        func clean() { try? FileManager.default.removeItem(at: home) }

        func file(_ id: String) -> URL { spool.appendingPathComponent("\(id).json") }
        func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

        func pending() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: pendingFolder.path).sorted()
        }

        func save(_ name: String, _ id: String, at time: Double) throws {
            try CodexSpool.save(agentEnvelope(name, session: id, agent: "codex", ts: time), in: spool, home: home)
        }

        /// Leaves the deferred record a hook writes when it finds its lock busy.
        func deferEvent(_ name: String, _ id: String, at time: Double) throws {
            try CodexSpool.withLock(for: file(id), wait: .zero) { try save(name, id, at: time) }
        }

        @discardableResult
        func writePending(_ text: String) throws -> URL {
            let file = pendingFolder.appendingPathComponent("\(UUID().uuidString).json")
            try Data(text.utf8).write(to: file)
            return file
        }

        func writeUnreadablePending() throws -> URL {
            let file = try writePending("{}")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            return file
        }

        /// An end mark old enough to be collected.
        func expiredEndMark(_ id: String) throws -> URL {
            try save("SessionEnd", id, at: 1)
            let mark = spool.appendingPathComponent(".codex-ended-roots/\(id).json")
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-25 * 3600)],
                                                  ofItemAtPath: mark.path)
            return mark
        }

        func timestamp(of id: String) -> Date? { CodexSpool.read(file(id)).flatMap(CodexSpool.timestamp) }
    }

    /// A lock a test can release in the middle of a call.
    private final class Lock {
        struct Taken: Error {}
        private let handle: FileHandle

        init(_ file: URL) throws {
            if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
            handle = try FileHandle(forUpdating: file)
            guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw Taken() }
        }

        func release() { flock(handle.fileDescriptor, LOCK_UN) }
        deinit { try? handle.close() }
    }

    // MARK: - Locks

    @Test func anIDsSlotIsTheSameInEveryProcess() throws {
        let folder = try Folder()
        defer { folder.clean() }
        // FNV-1a's published 32-bit values for "a" and "foobar" are 0xe40c292c and 0xbf9cf968.
        #expect(CodexSpool.lockSlot("a") == 12)
        #expect(CodexSpool.lockSlot("foobar") == 8)
        #expect(CodexSpool.lockSlot("019a2b3c-4d5e-7f80-9a1b-2c3d4e5f6a7b") == 14)
        #expect(CodexSpool.lockFile(for: folder.file("foobar")).lastPathComponent == ".codex-spool-8.lock")
    }

    @Test func manyIDsShareAFixedSetOfLockFiles() throws {
        let folder = try Folder()
        defer { folder.clean() }
        for index in 0..<200 { try folder.save("SessionStart", "session-\(index)", at: 1) }
        let slots = try FileManager.default.contentsOfDirectory(atPath: folder.spool.path)
            .filter { $0.hasPrefix(".codex-spool-") }
        #expect(Set(slots) == Set((0..<32).map { ".codex-spool-\($0).lock" }))
    }

    @Test func aHeldLockDelaysOnlyItsOwnSlot() throws {
        let folder = try Folder()
        defer { folder.clean() }
        try CodexSpool.withLock(for: folder.file("foobar")) {
            var ran = false
            try CodexSpool.withLock(for: folder.file("a"), wait: .zero) { ran = true }
            #expect(ran)
            #expect(throws: CodexSpool.Failure.self) {
                try CodexSpool.withLock(for: folder.file("foobar"), wait: .zero) {}
            }
            try folder.save("SessionStart", "a", at: 1)
            #expect(folder.exists(folder.file("a")))
            #expect(try folder.pending().isEmpty)
            try folder.save("SessionStart", "foobar", at: 1)
            #expect(!folder.exists(folder.file("foobar")))
            #expect(try folder.pending().count == 1)
        }
        try CodexSpool.withLock(for: folder.file("foobar"), wait: .zero) {}
    }

    @Test func twoSpellingsOfAnIDShareALock() throws {
        let folder = try Folder()
        defer { folder.clean() }
        #expect(CodexSpool.lockSlot("FooBar") == CodexSpool.lockSlot("foobar"))
        #expect(CodexSpool.lockSlot("FOOBAR") == CodexSpool.lockSlot("foobar"))
        // ASCII case never moves an id to another slot; other letters' case can.
        #expect(CodexSpool.lockSlot("\u{3A0}") == CodexSpool.lockSlot("\u{3C0}"))
        try CodexSpool.withLock(for: folder.file("FooBar")) {
            #expect(throws: CodexSpool.Failure.self) {
                try CodexSpool.withLock(for: folder.file("foobar"), wait: .zero) {}
            }
        }
    }

    @Test func aWriterThatLocksTheWholeFolderStillShutsOutEveryID() throws {
        let folder = try Folder()
        defer { folder.clean() }
        let whole = folder.spool.appendingPathComponent(".codex-root-spool.lock")
        let lock = try Lock(whole)
        for id in ["a", "foobar"] {
            #expect(throws: CodexSpool.Failure.self) { try CodexSpool.withLock(for: folder.file(id), wait: .zero) {} }
        }
        lock.release()
        try CodexSpool.withLock(for: folder.file("a"), wait: .zero) {
            #expect(throws: Lock.Taken.self) { _ = try Lock(whole) }
        }
        _ = try Lock(whole)
    }

    /// A process being spawned shares the lock descriptors until it execs. The duplicates stand in for it.
    @Test(arguments: [false, true])
    func aSharedDescriptorDoesNotKeepALockTaken(bodyThrows: Bool) throws {
        struct Stop: Error {}
        let folder = try Folder()
        defer { folder.clean() }
        let locks = [folder.spool.appendingPathComponent(".codex-root-spool.lock"),
                     CodexSpool.lockFile(for: folder.file("a"))]
        var shared: [Int32] = []
        defer { shared.forEach { close($0) } }
        let write = {
            try CodexSpool.withLock(for: folder.file("a"), wait: .zero) {
                shared = locks.flatMap(Self.duplicates(of:))
                if bodyThrows { throw Stop() }
            }
        }

        if bodyThrows { #expect(throws: Stop.self) { try write() } } else { try write() }

        #expect(shared.count == 2)
        for lock in locks { _ = try Lock(lock) }
    }

    @Test(arguments: [false, true])
    func aBusyLockLeavesNoDescriptorOpen(slotIsBusy: Bool) throws {
        let folder = try Folder()
        defer { folder.clean() }
        let locks = [folder.spool.appendingPathComponent(".codex-root-spool.lock"),
                     CodexSpool.lockFile(for: folder.file("a"))]
        let held = try Lock(locks[slotIsBusy ? 1 : 0])
        defer { held.release() }

        #expect(throws: CodexSpool.Failure.self) {
            try CodexSpool.withLock(for: folder.file("a"), wait: .zero) {}
        }

        #expect(folder.exists(locks[0]))
        // The one left is the test's own, on the lock it holds.
        #expect(locks.flatMap(Self.descriptors(on:)).count == 1)
    }

    private static func descriptors(on file: URL) -> [Int32] {
        var wanted = stat()
        guard stat(file.path, &wanted) == 0 else { return [] }
        return (0..<getdtablesize()).filter { descriptor in
            var found = stat()
            return fstat(descriptor, &found) == 0 && found.st_dev == wanted.st_dev && found.st_ino == wanted.st_ino
        }
    }

    /// A duplicate of each descriptor this process has open on `file`.
    private static func duplicates(of file: URL) -> [Int32] {
        // The scan is over before the first duplicate, or it would reach its own.
        descriptors(on: file).map { dup($0) }
    }

    // MARK: - Recovery

    @Test(arguments: [
        "not json",
        "[1, 2]",
        #"{"id": "root"}"#,
        #"{"id": "root", "envelope": {"agent": "claude", "ts": 1, "event": {}}}"#,
        #"{"id": "root", "envelope": {"agent": "codex", "event": {}}}"#,
        #"{"id": "root", "envelope": {"agent": "codex", "ts": 1}}"#,
        #"{"id": "../root", "envelope": {"agent": "codex", "ts": 1, "event": {}}}"#,
    ])
    func aPendingFileThatCanNeverBeUsedIsRemoved(contents: String) throws {
        let folder = try Folder()
        defer { folder.clean() }
        try folder.writePending(contents)
        try CodexSpool.recover(in: folder.spool, home: folder.home)
        #expect(try folder.pending().isEmpty)
    }

    @Test func aPendingFileThatCannotBeReadIsKept() throws {
        let folder = try Folder()
        defer { folder.clean() }
        let unreadable = try folder.writeUnreadablePending()
        try CodexSpool.recover(in: folder.spool, home: folder.home)
        #expect(try folder.pending() == [unreadable.lastPathComponent])
    }

    @Test func oneBadFileDoesNotStopTheRest() throws {
        let folder = try Folder()
        defer { folder.clean() }
        // A folder where the spool file belongs makes this id's save fail for good.
        try folder.deferEvent("SessionStart", "a", at: 1)
        // The id's end would apply on its own, so it has to wait behind the event that failed.
        try folder.deferEvent("SessionEnd", "a", at: 3)
        try FileManager.default.createDirectory(at: folder.file("a").appendingPathComponent("in-the-way"),
                                                withIntermediateDirectories: true)
        let failing = try folder.pending()
        #expect(failing.count == 2)
        try folder.writePending("not json")
        let unreadable = try folder.writeUnreadablePending()
        try folder.deferEvent("SessionStart", "foobar", at: 2)

        var caught: Error?
        do { try CodexSpool.recover(in: folder.spool, home: folder.home) } catch { caught = error }

        #expect(caught != nil && !(caught is CodexSpool.Failure))
        #expect(folder.timestamp(of: "foobar") == at(2))
        #expect(try folder.pending() == (failing + [unreadable.lastPathComponent]).sorted())
    }

    @Test func aBusyIDKeepsItsOrderWhileTheOthersCarryOn() throws {
        let folder = try Folder()
        defer { folder.clean() }
        // Two spellings of one id.
        try folder.deferEvent("SessionStart", "FooBar", at: 1)
        try folder.deferEvent("UserPromptSubmit", "foobar", at: 2)
        let waiting = try folder.pending()
        try folder.deferEvent("SessionStart", "a", at: 3)
        let lock = try Lock(CodexSpool.lockFile(for: folder.file("foobar")))
        var found = 0

        // The lock is free again straight away: the later event for the id must still wait its turn.
        #expect(throws: CodexSpool.Failure.self) {
            try CodexSpool.recover(in: folder.spool, home: folder.home) { _ in
                found += 1
                lock.release()
            }
        }

        #expect(found == 1)
        #expect(!folder.exists(folder.file("foobar")))
        #expect(folder.timestamp(of: "a") == at(3))
        #expect(try folder.pending() == waiting)
        try CodexSpool.recover(in: folder.spool, home: folder.home)
        #expect(folder.timestamp(of: "foobar") == at(2))
        #expect(try folder.pending().isEmpty)
    }

    @Test func afterOneBusyIDTheRestOfThePassDoesNotWait() throws {
        let folder = try Folder()
        defer { folder.clean() }
        // A failure other than a busy lock comes first: it must leave the wait alone.
        try folder.deferEvent("SessionStart", "c", at: 1)
        try FileManager.default.createDirectory(at: folder.file("c").appendingPathComponent("in-the-way"),
                                                withIntermediateDirectories: true)
        try folder.deferEvent("SessionStart", "a", at: 2)
        // A worker's event, so both kinds of save meet a busy lock.
        try CodexSpool.withLock(for: folder.file("foobar"), wait: .zero) {
            try CodexSpool.save(agentEnvelope("PreToolUse", session: "root", agent: "codex", ts: 3,
                                              extra: ["agent_id": "foobar"]), in: folder.spool, home: folder.home)
        }
        // A root's again, so each kind of save has a try that must not wait.
        try folder.deferEvent("SessionStart", "d", at: 4)
        let waiting = try folder.pending()
        try folder.deferEvent("SessionStart", "b", at: 5)
        let locks = try ["a", "foobar", "d"].map { try Lock(CodexSpool.lockFile(for: folder.file($0))) }
        defer { locks.forEach { $0.release() } }
        var waits: [Duration] = []

        #expect(throws: CodexSpool.Failure.self) {
            try CodexSpool.recover(in: folder.spool, home: folder.home) { waits.append($0) }
        }

        #expect(waits == [.milliseconds(25), .zero, .zero])
        #expect(folder.timestamp(of: "b") == at(5))
        #expect(try folder.pending() == waiting)
    }

    @Test func endMarksArePrunedOnceNothingIsPending() throws {
        let folder = try Folder()
        defer { folder.clean() }
        let mark = try folder.expiredEndMark("gone")
        try folder.writePending("not json")
        CodexSpool.pruneEndMarks(in: folder.spool)
        #expect(folder.exists(mark))
        try CodexSpool.recover(in: folder.spool, home: folder.home)
        CodexSpool.pruneEndMarks(in: folder.spool)
        #expect(!folder.exists(mark))
    }

    @Test func endMarksStayWhileAFileCannotBeRead() throws {
        let folder = try Folder()
        defer { folder.clean() }
        let mark = try folder.expiredEndMark("gone")
        _ = try folder.writeUnreadablePending()
        try CodexSpool.recover(in: folder.spool, home: folder.home)
        CodexSpool.pruneEndMarks(in: folder.spool)
        #expect(folder.exists(mark))
    }

    // MARK: - The sweep while the app runs

    private final class Jobs {
        private var waiting: [() -> Void] = []
        var count: Int { waiting.count }
        func add(_ job: @escaping () -> Void) { waiting.append(job) }
        func drain() { while !waiting.isEmpty { waiting.removeFirst()() } }
        func runLast() { waiting.removeLast()() }
    }

    private final class Clock {
        var now = Date()
    }

    private struct App {
        let folder: Folder
        let store: SessionStore
        let jobs = Jobs()
        let clock = Clock()
        /// Recent enough for a load to restore, in the fixtures' offsets from `t0`.
        let start = Date().timeIntervalSince(t0) - 30

        init() throws {
            _ = TestEnv.support
            folder = try Folder()
            store = SessionStore(metadataWork: jobs.add, metadataDelivery: { $0() },
                                 metadataRetry: { _ in }, scheduleRolloutFallback: { _ in })
            store.clock = { [clock] in clock.now }
            store.codexHome = folder.home
            store.codexSpoolDirectory = folder.spool
        }

        /// What the app does at launch.
        func load() {
            store.loadSpool(at: folder.spool)
            jobs.drain()
        }

        /// A tool event queues no metadata work of its own, so a queued job is a sweep or a load.
        func deliver(_ id: String = "live", agent: String = "codex", replay: Bool = false, synthetic: Bool = false) {
            var envelope = agentEnvelope("PreToolUse", session: id, agent: agent, ts: start)
            if synthetic { envelope["synthetic"] = true }
            store.ingest(envelope, replay: replay)
        }

        func deferEvent(_ id: String) throws { try folder.deferEvent("SessionStart", id, at: start) }
    }

    @Test func aLiveEventSweepsAtMostOnceAMinute() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        try app.deferEvent("one")

        app.deliver()
        #expect(app.jobs.count == 1)
        #expect(try app.folder.pending().count == 1)
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
        #expect(app.folder.exists(app.folder.file("one")))
        // The socket delivers events; the sweep only files them.
        #expect(app.store.sessions["one"] == nil)

        try app.deferEvent("two")
        app.clock.now += 59
        app.deliver()
        #expect(app.jobs.count == 0)
        #expect(try app.folder.pending().count == 1)
        app.clock.now += 1
        app.deliver()
        #expect(app.jobs.count == 1)
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
    }

    @Test func aClockMovedBackDoesNotHoldSweepsOff() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        app.deliver()
        app.jobs.drain()
        try app.deferEvent("late")
        app.clock.now -= 3600
        app.deliver()
        #expect(app.jobs.count == 1)
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
        // The minute is counted again from the new time.
        app.deliver()
        #expect(app.jobs.count == 0)
    }

    @Test func onlyOneSweepRunsAtATime() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        app.deliver()
        app.clock.now += 600
        app.deliver()
        #expect(app.jobs.count == 1)
        app.jobs.drain()
        app.deliver()
        #expect(app.jobs.count == 1)
    }

    @Test func onlyALiveCodexHookEventSweeps() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.deliver()
        #expect(app.jobs.count == 0, "a store that loaded no spool has none to sweep")
        app.load()
        app.deliver("claude-live", agent: "claude")
        app.deliver(replay: true)
        app.deliver(synthetic: true)
        #expect(app.jobs.count == 0)
        app.deliver()
        #expect(app.jobs.count == 1)
    }

    @Test func noSweepRunsDuringTheLaunchRecovery() throws {
        let app = try App()
        defer { app.folder.clean() }
        try app.deferEvent("late")
        app.store.loadSpool(at: app.folder.spool)
        #expect(app.jobs.count == 1)
        app.deliver()
        #expect(app.jobs.count == 1)
        app.jobs.drain()
        #expect(app.store.sessions["late"] != nil)
        app.deliver()
        #expect(app.jobs.count == 1)
    }

    @Test func aLoadDuringASweepStillReplays() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        try app.folder.save("SessionStart", "kept", at: app.start)
        app.deliver()
        #expect(app.jobs.count == 1)
        app.store.loadSpool(at: app.folder.spool)
        #expect(app.store.sessions["kept"] != nil)
    }

    @Test func aRecoveringLoadDuringASweepStillReplays() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        try app.deferEvent("late")
        app.deliver()
        app.store.loadSpool(at: app.folder.spool)
        #expect(app.jobs.count == 2)
        // The recovery may run first: it owes the store a replay either way.
        app.jobs.runLast()
        #expect(app.store.sessions["late"] != nil)
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
    }

    @Test func aSweepThatFindsALockBusyLeavesItForTheNext() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        try app.deferEvent("foobar")
        let lock = try Lock(CodexSpool.lockFile(for: app.folder.file("foobar")))
        app.deliver()
        app.jobs.drain()
        #expect(try app.folder.pending().count == 1)
        lock.release()
        app.clock.now += 60
        app.deliver()
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
    }

    @Test func aSweepThatFailsDoesNotStopTheNext() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        try app.deferEvent("a")
        // A folder where the spool file belongs makes this id's save fail.
        try FileManager.default.createDirectory(at: app.folder.file("a").appendingPathComponent("in-the-way"),
                                                withIntermediateDirectories: true)
        app.deliver()
        app.jobs.drain()
        #expect(try app.folder.pending().count == 1)
        try FileManager.default.removeItem(at: app.folder.file("a"))
        app.clock.now += 60
        app.deliver()
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
    }

    @Test func aSweepPrunesEndMarksOnceNothingIsPending() throws {
        let app = try App()
        defer { app.folder.clean() }
        app.load()
        let mark = try app.folder.expiredEndMark("gone")
        try app.folder.writePending("not json")
        app.deliver()
        app.jobs.drain()
        #expect(try app.folder.pending().isEmpty)
        #expect(!app.folder.exists(mark))
    }
}

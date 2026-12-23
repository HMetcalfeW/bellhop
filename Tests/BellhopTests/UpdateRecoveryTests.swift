import Darwin
import Foundation
import Testing
@testable import Bellhop

@Suite struct UpdateRecoveryTests {
    @Test @MainActor func pendingBecomesPreviousOnlyAfterTheMatchingUpgrade() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.install("9")
        #expect(await fixture.recovery(running: "9").save("10"))
        #expect(await fixture.recovery(running: "9").previous() == nil)

        try fixture.install("10")
        let release10 = fixture.recovery(running: "10")
        let before = try #require(await release10.previous())
        #expect(before.build == "9")
        #expect(await release10.save("11"))
        #expect(await release10.previous() == before)

        try fixture.install("11")
        let release11 = fixture.recovery(running: "11")
        let after = try #require(await release11.previous())
        #expect(after.build == "10")
        #expect(after.id != before.id)
        #expect(await !release11.restore(before) { Issue.record("Stale restore called restart"); return true })
        #expect(fixture.installedBuild == "11")
        let relaunch = RelaunchProbe()
        #expect(await release11.restore(after) { relaunch.call(at: fixture, succeed: true) })
        #expect(relaunch.builds == ["10"])
        #expect(fixture.installedBuild == "10")
        #expect(try fixture.stages().isEmpty)
        #expect(await release10.previous() == nil)
        #expect(await !release11.restore(after) { Issue.record("Repeated restore called restart"); return true })
    }

    @Test(arguments: [false, true])
    func savePromotesThePriorUpgradeBeforeReplacingPending(_ completeNextUpgrade: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.install("9")
        try #require(await fixture.recovery(running: "9").save("10"))
        try fixture.install("10")
        let release10 = fixture.recovery(running: "10")

        try #require(await release10.save("11"))
        if completeNextUpgrade {
            try fixture.install("11")
            #expect(await fixture.recovery(running: "11").previous()?.build == "10")
        } else {
            #expect(await release10.previous()?.build == "9")
            #expect(await fixture.recovery(running: "10").previous()?.build == "9")
        }
    }

    @Test func failedPromotionKeepsTheEligiblePendingCopy() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.install("9")
        try #require(await fixture.recovery(running: "9").save("10"))
        try fixture.install("10")
        let release10 = fixture.recovery(running: "10")
        let obstruction = fixture.storage.appendingPathComponent("Previous")
        try Data().write(to: obstruction)

        #expect(await !release10.save("11"))
        try FileManager.default.removeItem(at: obstruction)
        #expect(await release10.previous()?.build == "9")
    }

    @Test func lookupAndSaveOnTheSameHandleBothSucceed() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.install("9")
        try #require(await fixture.recovery(running: "9").save("10"))
        try fixture.install("10")
        let release10 = fixture.recovery(running: "10")

        async let previous = release10.previous()
        async let saved = release10.save("11")
        let (target, didSave) = await (previous, saved)
        #expect(didSave)
        #expect(target?.build == "9")
        try fixture.install("11")
        #expect(await fixture.recovery(running: "11").previous()?.build == "10")
    }

    @Test(arguments: [false, true])
    func restoreStagesPrivatelyAndReapsAnInterruptedCopy(_ readyForExchange: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (recovery, target) = try await fixture.upgrade()
        let hold = fixture.root.appendingPathComponent("interrupted")
        let strand: @Sendable (URL) throws -> Void = { stage in
            // Move the stage out of reach of the transaction's normal cleanup.
            try FileManager.default.moveItem(at: stage, to: hold)
            try Data(stage.path.utf8).write(to: hold.appendingPathComponent("stage-path"))
        }
        var store = fixture.store(running: "10")
        if readyForExchange {
            store.exchange = { _, _, _, _ in
                let names = try? FileManager.default.contentsOfDirectory(atPath: fixture.storage.path)
                if let name = names?.first(where: { $0.hasPrefix(".Bellhop-Exchange-") }) {
                    try? strand(fixture.storage.appendingPathComponent(name))
                }
                return false
            }
        } else {
            store.copy = { source, destination in
                try FileManager.default.copyItem(at: source, to: destination)
                try strand(destination.deletingLastPathComponent())
                throw CocoaError(.fileWriteUnknown)
            }
        }
        #expect(await !store.operations.restore(target) { Issue.record("Interrupted copy called restart"); return true })
        let original = try String(contentsOf: hold.appendingPathComponent("stage-path"), encoding: .utf8)
        let originalStage = URL(fileURLWithPath: original, isDirectory: true)
        #expect(originalStage.deletingLastPathComponent().path == fixture.storage.path)
        let stranded = fixture.storage.appendingPathComponent(originalStage.lastPathComponent)
        try FileManager.default.moveItem(at: hold, to: stranded)
        let unrelated = fixture.storage.appendingPathComponent(".Bellhop-Recovery-unrelated")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        #expect(try fixture.stages().map(\.path) == [stranded.path])
        #expect(await recovery.previous() == target)
        #expect(!FileManager.default.fileExists(atPath: stranded.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(fixture.installedBuild == "10")
        #expect(try fixture.stages().isEmpty)
    }

    @Test func failedUndoPreservesTheDisplacedAppOnLookup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (_, target) = try await fixture.upgrade()
        var store = fixture.store(running: "10")
        store.exchange = { from, oldName, to, newName in
            guard fixture.installedBuild == "10" else { return false }
            return renameatx_np(from, oldName, to, newName, UInt32(RENAME_SWAP)) == 0
        }

        #expect(await !store.operations.restore(target) { false })
        #expect(fixture.installedBuild == "9")
        #expect(await fixture.recovery(running: "9").previous() == nil)
        let stages = try fixture.stages()
        #expect(stages.count == 1)
        let protected = try #require(stages.first)
        #expect(protected.deletingLastPathComponent().path == fixture.storage.path)
        #expect(protected.lastPathComponent.hasPrefix(".Bellhop-Exchange-"))
        #expect(Fixture.inspect(protected.appendingPathComponent("Bellhop.app"))?.build == "10")
    }

    @Test @MainActor func failedRestartSwapsBackAndKeepsTheSlotForRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (recovery, target) = try await fixture.upgrade()
        let relaunch = RelaunchProbe()
        #expect(await !recovery.restore(target) { relaunch.call(at: fixture, succeed: false) })
        #expect(relaunch.builds == ["9"])
        #expect(fixture.installedBuild == "10")
        #expect(try fixture.stages().isEmpty)
        #expect(await recovery.previous() == target)
        #expect(await recovery.restore(target) { relaunch.call(at: fixture, succeed: true) })
        #expect(relaunch.builds == ["9", "9"])
    }

    @Test func failedCopyOrExchangeLeavesTheInstalledAppAndPriorSlot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (recovery, target) = try await fixture.upgrade()
        var store = fixture.store(running: "10")
        store.copy = { _, destination in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        #expect(await !store.operations.save("11"))
        #expect(await !store.operations.restore(target) { Issue.record("Failed copy called restart"); return true })
        #expect(await recovery.previous() == target)

        store = fixture.store(running: "10")
        store.exchange = { _, _, _, _ in false }
        #expect(await !store.operations.restore(target) { Issue.record("Failed exchange called restart"); return true })
        #expect(try fixture.stages().isEmpty)
        #expect(await recovery.previous() == target)
        #expect(fixture.installedBuild == "10")
    }

    @Test(arguments: ["equal", "downgrade", "malformed", "too long", "bad copy", "replaced during capture",
                      "wrong running code"])
    func badCapturePublishesNoPending(_ reason: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.install("9")
        var store = fixture.store(running: "9")
        var target = "10"
        switch reason {
        case "equal": target = "9"
        case "downgrade": target = "8"
        case "malformed": target = "010"
        case "too long": target = String(repeating: "9", count: 33)
        case "bad copy":
            store.copy = { _, destination in try Fixture.writeBundle(at: destination, build: "8") }
        case "replaced during capture":
            store.copy = { source, destination in
                try FileManager.default.copyItem(at: source, to: destination)
                try fixture.install("8")
            }
        case "wrong running code":
            store = fixture.store(running: "9", isRunning: { _ in false })
        default: Issue.record("Unknown fixture")
        }
        #expect(await !store.operations.save(target))
        try fixture.install("10")
        #expect(await fixture.recovery(running: "10").previous() == nil)
    }

    @Test(arguments: ["missing record", "malformed record", "manifest link", "slot link", "copy link", "hash",
                      "team", "key", "feed", "older metadata", "symlink destination", "changed path",
                      "changed installed build", "changed UUID", "bad storage permissions", "storage link"])
    func invalidTargetCannotBeRestored(_ reason: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (recovery, target) = try await fixture.upgrade()
        let fileManager = FileManager.default
        let slot = fixture.storage.appendingPathComponent("Previous")
        let name = "Bellhop.app"
        let retained = slot.appendingPathComponent(name)
        let manifest = slot.appendingPathComponent("Release.json")
        var contender = recovery
        var requested = target
        switch reason {
        case "missing record": try fileManager.removeItem(at: manifest)
        case "malformed record": try Data("garbage".utf8).write(to: manifest)
        case "manifest link": try fixture.replaceWithLink(manifest)
        case "slot link": try fixture.replaceWithLink(slot)
        case "copy link": try fixture.replaceWithLink(retained)
        case "hash": try Fixture.writeBundle(at: retained, build: "9", overrides: ["Hash": Data([0])])
        case "team": try Fixture.writeBundle(at: retained, build: "9", overrides: ["Team": "OTHERTEAM1"])
        case "key": try Fixture.writeBundle(at: retained, build: "9", overrides: ["Key": "OtherPublicKey"])
        case "feed": try Fixture.writeBundle(at: retained, build: "9", overrides: ["Feed": "https://example.com/other"])
        case "older metadata":
            var fields = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
            fields["build"] = "10"
            try JSONSerialization.data(withJSONObject: fields).write(to: manifest)
        case "symlink destination": try fixture.replaceWithLink(fixture.installed)
        case "changed path":
            let moved = fixture.root.appendingPathComponent(name)
            try fileManager.moveItem(at: fixture.installed, to: moved)
            contender = fixture.store(running: "10", installed: moved).operations
        case "changed installed build": try fixture.install("11")
        case "changed UUID": requested = RestoreTarget(version: target.version, build: target.build, id: UUID())
        case "bad storage permissions":
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.storage.path)
        case "storage link": try fixture.replaceWithLink(fixture.storage)
        default: Issue.record("Unknown fixture")
        }
        if reason != "changed UUID" { #expect(await contender.previous() == nil) }
        #expect(await !contender.restore(requested) { Issue.record("Invalid target called restart"); return true })
        #expect(try Data(contentsOf: fixture.unrelated) == Data("keep".utf8))
        #expect(try fixture.stages().isEmpty)
    }

    @Test func lockedStoreRefusesASecondWriter() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (recovery, target) = try await fixture.upgrade()
        let fd = open(fixture.storage.path, O_RDONLY | O_DIRECTORY)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(await recovery.previous() == nil)
        #expect(await !recovery.save("11"))
        #expect(await !recovery.restore(target) { Issue.record("Locked restore called restart"); return true })
        #expect(fixture.installedBuild == "10")
    }

    @Test(arguments: ["previous", "save", "restore"])
    func aChildSharingTheLockDescriptorDoesNotKeepTheStoreLocked(_ operation: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (recovery, target) = try await fixture.upgrade()
        let child = InheritedDescriptor()
        defer { child.close() }
        let storage = fixture.storage
        // Only a copy inside the store is inspected while the store is locked.
        let transaction = fixture.store(running: "10", inspect: { url in
            if url.path.hasPrefix(storage.path + "/") { child.inherit(storage) }
            return Fixture.inspect(url)
        }).operations

        switch operation {
        case "previous": #expect(await transaction.previous() == target)
        case "save": #expect(await transaction.save("11"))
        case "restore": #expect(await !transaction.restore(target) { false })
        default: Issue.record("Unknown fixture")
        }

        #expect(child.isOpen)
        #expect(child.secondWriterWasRefused)
        #expect(await recovery.previous() == target)
    }

    @Test func liveRequirementCompilesAndRejectsUnsignedCode() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.install("9")
        #expect(RecoverySignature.requirement("identifier \"dev.bellhop.app\"") != nil)
        #expect(RecoverySignature.requirement("""
            identifier "dev.bellhop.app" and cdhash H"0000000000000000000000000000000000000000"
                and certificate leaf[subject.OU] = "ABCDEFGHIJ"
            """) != nil)
        #expect(RecoverySignature.inspect(fixture.installed) == nil)
    }
}

@MainActor private final class RelaunchProbe {
    private(set) var builds: [String?] = []

    func call(at fixture: Fixture, succeed: Bool) -> Bool {
        builds.append(fixture.installedBuild)
        return succeed
    }
}

/// What a subprocess holds between its start and its exec: a second descriptor for the same open file.
private final class InheritedDescriptor: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    private var refused = false

    var isOpen: Bool { lock.withLock { descriptor != nil } }
    var secondWriterWasRefused: Bool { lock.withLock { refused } }

    func inherit(_ directory: URL) {
        lock.withLock {
            guard descriptor == nil else { return }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
            guard let held = names.compactMap({ Int32($0) }).first(where: {
                fcntl($0, F_GETPATH, &path) == 0 && strcmp(path, directory.path) == 0
            }) else { return }
            let other = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            refused = other >= 0 && flock(other, LOCK_EX | LOCK_NB) != 0
            Darwin.close(other)
            let copy = fcntl(held, F_DUPFD_CLOEXEC, 0)
            if copy >= 0 { descriptor = copy }
        }
    }

    func close() {
        lock.withLock {
            if let descriptor { Darwin.close(descriptor) }
            descriptor = nil
        }
    }
}

private struct Fixture: Sendable {
    let root: URL
    let installed: URL
    let storage: URL
    let unrelated: URL

    init() throws {
        // Foundation keeps the /var spelling, which contains the system's symlink.
        let temporary = try #require(realpath(TestEnv.temporaryDirectory.path, nil))
        defer { free(temporary) }
        let root = URL(fileURLWithPath: String(cString: temporary), isDirectory: true)
            .appendingPathComponent("bellhop-recovery-\(UUID().uuidString)", isDirectory: true)
        self.root = root
        installed = root.appendingPathComponent("Applications/Bellhop.app", isDirectory: true)
        storage = root.appendingPathComponent("Support/UpdateRecovery", isDirectory: true)
        unrelated = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("keep".utf8).write(to: unrelated)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    var installedBuild: String? { Self.inspect(installed)?.build }

    func install(_ build: String) throws { try Self.writeBundle(at: installed, build: build) }

    func upgrade() async throws -> (UpdateRecovery, RestoreTarget) {
        try install("9")
        try #require(await recovery(running: "9").save("10"))
        try install("10")
        let recovery = recovery(running: "10")
        let target = try #require(await recovery.previous())
        return (recovery, target)
    }

    func store(running: String, installed: URL? = nil,
               inspect: @escaping @Sendable (URL) -> RecoveryRelease? = { Fixture.inspect($0) },
               isRunning: @escaping @Sendable (RecoveryRelease) -> Bool = { _ in true }) -> UpdateRecoveryStore {
        UpdateRecoveryStore(installed: installed ?? self.installed, runningBuild: running,
                            runningVersion: "1.0.\(running)", storage: storage,
                            inspect: inspect, isRunning: isRunning)
    }

    func recovery(running: String) -> UpdateRecovery { store(running: running).operations }

    func stages() throws -> [URL] {
        let prefixes = [".Bellhop-Recovery-", ".Bellhop-Exchange-"]
        return try [installed.deletingLastPathComponent(), storage].flatMap { directory -> [URL] in
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else {
                let failure = errno
                if [ENOENT, ELOOP, ENOTDIR].contains(failure) { return [] }
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            defer { close(fd) }
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap { name in
                guard let prefix = prefixes.first(where: { name.hasPrefix($0) }),
                      UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
                else { return nil }
                return directory.appendingPathComponent(name, isDirectory: true)
            }
        }
    }

    func replaceWithLink(_ url: URL) throws {
        let fileManager = FileManager.default
        let destination = root.appendingPathComponent(UUID().uuidString)
        try fileManager.moveItem(at: url, to: destination)
        try fileManager.createSymbolicLink(at: url, withDestinationURL: destination)
    }

    static func writeBundle(at url: URL, build: String, overrides: [String: Any] = [:]) throws {
        let macOS = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let fields: [String: Any] = [
            "CFBundleExecutable": "Bellhop",
            "CFBundleIdentifier": "dev.bellhop.app",
            "CFBundleVersion": build,
            "CFBundleShortVersionString": "1.0.\(build)",
            "Feed": "https://example.com/appcast.xml",
            "Key": "FixturePublicKey",
            "Team": "ABCDEFGHIJ",
            "Hash": Data(build.utf8)
        ]
        let info = try PropertyListSerialization.data(fromPropertyList: fields.merging(overrides) { _, override in override },
                                                      format: .xml, options: 0)
        try info.write(to: url.appendingPathComponent("Contents/Info.plist"))
        // A system executable makes the bundle parseable, while its signature cannot satisfy Bellhop's requirement.
        let executable = macOS.appendingPathComponent("Bellhop")
        if !FileManager.default.fileExists(atPath: executable.path) {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        }
    }

    static func inspect(_ url: URL) -> RecoveryRelease? {
        guard let contents = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let fields = try? PropertyListSerialization.propertyList(from: contents, format: nil) as? [String: Any],
              let version = fields["CFBundleShortVersionString"] as? String,
              let build = fields["CFBundleVersion"] as? String,
              let feed = fields["Feed"] as? String, let key = fields["Key"] as? String,
              let team = fields["Team"] as? String, let hash = fields["Hash"] as? Data
        else { return nil }
        return RecoveryRelease(version: version, build: build, feed: feed, updateKey: key, team: team, codeHash: hash)
    }
}

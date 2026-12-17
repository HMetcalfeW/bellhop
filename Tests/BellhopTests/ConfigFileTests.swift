import BellhopSupport
import Darwin
import Foundation
import Testing

/// A fresh directory in the temporary folder, removed by the caller. Nothing here touches a real home.
private func tempDirectory() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("config-file-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func names(in directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

private let pretty: JSONSerialization.WritingOptions = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]

@Suite struct ConfigFileLoadTests {
    @Test func anAbsentFileIsAnEmptyObject() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ConfigFile.loadObject(at: dir.appendingPathComponent("settings.json"))?.isEmpty == true)
    }

    @Test func anEmptyFileIsAnEmptyObject() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data().write(to: file)
        #expect(ConfigFile.loadObject(at: file)?.isEmpty == true)
    }

    @Test func aJSONObjectIsReturned() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data(#"{"a":1,"hooks":{}}"#.utf8).write(to: file)
        let object = try #require(ConfigFile.loadObject(at: file))
        #expect(object["a"] as? Int == 1)
        #expect(object["hooks"] is [String: Any])
    }

    @Test(arguments: ["[1,2]", "42", "\"text\"", "not json", "{\"a\":", "null"])
    func anythingElseIsNilSoItIsNeverOverwritten(text: String) throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data(text.utf8).write(to: file)
        #expect(ConfigFile.loadObject(at: file) == nil)
    }

    @Test func aDanglingSymlinkIsAnEmptyObject() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing/settings.json")
        #expect(ConfigFile.loadObject(at: link)?.isEmpty == true)
    }

    @Test func anUnreadableFileIsNil() throws {
        guard getuid() != 0 else { return }
        let dir = try tempDirectory()
        let file = dir.appendingPathComponent("settings.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try Data(#"{"keep":true}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        #expect(ConfigFile.loadObject(at: file) == nil)
    }

    @Test func aDirectoryIsNil() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("settings.json", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(ConfigFile.loadObject(at: folder) == nil)
    }

    @Test func aFifoIsNilWithoutBlocking() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fifo = dir.appendingPathComponent("settings.json")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        #expect(ConfigFile.loadObject(at: fifo) == nil)
    }

    @Test func aSymlinkLoopIsNil() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.json")
        let b = dir.appendingPathComponent("b.json")
        try FileManager.default.createSymbolicLink(atPath: a.path, withDestinationPath: "b.json")
        try FileManager.default.createSymbolicLink(atPath: b.path, withDestinationPath: "a.json")
        #expect(ConfigFile.loadObject(at: a) == nil)
    }

    @Test func aNonDirectoryParentComponentIsNil() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocker = dir.appendingPathComponent("regularFile")
        try Data("{}".utf8).write(to: blocker)
        #expect(ConfigFile.loadObject(at: blocker.appendingPathComponent("settings.json")) == nil)
    }

    @Test func aTrailingSlashSymlinkToARegularFileIsNil() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.json")
        try Data(#"{"keep":true}"#.utf8).write(to: real)
        let link = dir.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.json/")
        #expect(ConfigFile.loadObject(at: link) == nil)
    }
}

@Suite struct ConfigFileTargetTests {
    @Test func aPlainFileResolvesToItself() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        #expect(ConfigFile.resolvedTarget(file) == file.standardizedFileURL)
    }

    @Test func absoluteAndRelativeLinksAreFollowed() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real/settings.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: real)
        let absolute = dir.appendingPathComponent("absolute.json")
        try FileManager.default.createSymbolicLink(atPath: absolute.path, withDestinationPath: real.path)
        let relative = dir.appendingPathComponent("relative.json")
        try FileManager.default.createSymbolicLink(atPath: relative.path, withDestinationPath: "real/settings.json")
        #expect(ConfigFile.resolvedTarget(absolute) == real.standardizedFileURL)
        #expect(ConfigFile.resolvedTarget(relative) == real.standardizedFileURL)
    }

    @Test func aDanglingLinkResolvesToWhereItPoints() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing/target.json")
        #expect(ConfigFile.resolvedTarget(link) == dir.appendingPathComponent("missing/target.json").standardizedFileURL)
    }

    @Test func aLinkLoopStopsInsteadOfSpinning() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.json")
        let b = dir.appendingPathComponent("b.json")
        try FileManager.default.createSymbolicLink(atPath: a.path, withDestinationPath: "b.json")
        try FileManager.default.createSymbolicLink(atPath: b.path, withDestinationPath: "a.json")
        _ = ConfigFile.resolvedTarget(a)
    }
}

@Suite struct ConfigFileBackupTests {
    private func stamped(_ seconds: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(seconds)) }

    @Test func aBackupIsACopyBesideTheFile() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data("{\"a\":1}".utf8).write(to: file)
        #expect(ConfigFile.backUp(file, at: stamped(0)))
        let backups = names(in: dir).filter { $0.hasPrefix("settings.json.bellhop-backup-") }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent(backups[0])) == Data("{\"a\":1}".utf8))
        #expect(try Data(contentsOf: file) == Data("{\"a\":1}".utf8))
    }

    @Test func twoBackupsInTheSameSecondGetDifferentNames() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: file)
        #expect(ConfigFile.backUp(file, at: stamped(0)))
        #expect(ConfigFile.backUp(file, at: stamped(0)))
        #expect(names(in: dir).filter { $0.contains(".bellhop-backup-") }.count == 2)
    }

    @Test func aMissingFileCannotBeBackedUp() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!ConfigFile.backUp(dir.appendingPathComponent("settings.json"), at: stamped(0)))
        #expect(names(in: dir).isEmpty)
    }

    @Test func onlyTheNewestThreeBackupsAreKeptAndOtherFilesStay() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: file)
        let others = ["settings.json.bellhop-backup-not-a-stamp", "hooks.json.bellhop-backup-2026-01-01T000000Z",
                      "my-settings.json.bellhop-backup-2026-01-01T000000Z", "settings.json.orig"]
        for name in others { try Data("x".utf8).write(to: dir.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("settings.json.bellhop-backup-2026-01-02T000000Z"),
            withIntermediateDirectories: false)

        for second in 0..<5 { #expect(ConfigFile.backUp(file, at: stamped(second))) }

        let all = names(in: dir)
        let ours = BackupNames.newestFirst(
            all.filter { name in
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path, isDirectory: &isDirectory)
                return !isDirectory.boolValue
            }, name: "settings.json")
        #expect(ours.count == ConfigFile.backupsKept)
        #expect(ConfigFile.backupsKept == 3)
        for name in others + ["settings.json", "settings.json.bellhop-backup-2026-01-02T000000Z"] {
            #expect(all.contains(name), "\(name) must not be pruned")
        }
        // The kept ones are the newest three, never the oldest.
        let stamps = ours.compactMap { BackupNames.parse(String($0.dropFirst("settings.json.bellhop-backup-".count)))?.stamp }
        #expect(stamps == stamps.sorted(by: >))
        #expect(stamps.count == 3 && Set(stamps).count == 3)
    }

    @Test func aLinkedFileIsBackedUpBesideItsTargetNotTheLink() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: real.appendingPathComponent("settings.json"))
        let link = dir.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/settings.json")
        #expect(ConfigFile.backUp(link, at: stamped(0)))
        #expect(names(in: real).contains { $0.hasPrefix("settings.json.bellhop-backup-") })
        #expect(!names(in: dir).contains { $0.contains(".bellhop-backup-") })
    }
}

@Suite struct ConfigFileWriteTests {
    @Test func writesTheObjectAndBacksUpTheOldFile() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("hooks.json")
        try Data(#"{"old":true}"#.utf8).write(to: file)
        #expect(ConfigFile.writeObject(["new": 1], to: file, options: pretty, backup: .required) == nil)
        #expect(ConfigFile.loadObject(at: file)?["new"] as? Int == 1)
        let backups = names(in: dir).filter { $0.hasPrefix("hooks.json.bellhop-backup-") }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent(backups[0])) == Data(#"{"old":true}"#.utf8))
    }

    @Test func aNewFileInANewFolderIsCreatedWithoutABackup() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a/b/hooks.json")
        #expect(ConfigFile.writeObject(["k": "v"], to: file, options: pretty, backup: .required) == nil)
        #expect(ConfigFile.loadObject(at: file)?["k"] as? String == "v")
        #expect(names(in: file.deletingLastPathComponent()) == ["hooks.json"])
    }

    @Test func theOptionsDecideTheBytes() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("hooks.json")
        let object: [String: Any] = ["b": "/x", "a": 1]
        #expect(ConfigFile.writeObject(object, to: file, options: [.sortedKeys, .withoutEscapingSlashes], backup: .required) == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == #"{"a":1,"b":"/x"}"#)
    }

    @Test func aLinkIsWrittenThroughAndStaysALink() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.json")
        try Data("{}".utf8).write(to: real)
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.json")
        #expect(ConfigFile.writeObject(["k": 1], to: link, options: pretty, backup: .required) == nil)
        #expect(ConfigFile.loadObject(at: real)?["k"] as? Int == 1)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "real.json")
    }

    /// A file the process cannot read cannot be copied, but its folder is writable, so the write itself works.
    private func unreadableFile(in dir: URL) throws -> URL {
        let file = dir.appendingPathComponent("settings.json")
        try Data(#"{"keep":"me"}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        return file
    }

    @Test func aRequiredBackupThatFailsLeavesTheFileUntouched() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try unreadableFile(in: dir)
        guard getuid() != 0 else { return }
        let failure = try #require(ConfigFile.writeObject(["new": 1], to: file, options: pretty, backup: .required))
        guard case .backup(let target) = failure else {
            Issue.record("expected a backup failure, got \(failure)")
            return
        }
        #expect(target.lastPathComponent == "settings.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == Data(#"{"keep":"me"}"#.utf8))
        #expect(!names(in: dir).contains { $0.contains(".bellhop-backup-") })
    }

    @Test func aBestEffortBackupThatFailsStillWrites() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try unreadableFile(in: dir)
        guard getuid() != 0 else { return }
        #expect(ConfigFile.writeObject(["new": 1], to: file, options: pretty, backup: .bestEffort) == nil)
        // The rewritten file keeps the old mode, so it is made readable again to look at it.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(ConfigFile.loadObject(at: file)?["new"] as? Int == 1)
    }

    @Test func aParentFolderThatIsALinkIsWrittenThroughAndStaysALink() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data(#"{"old":true}"#.utf8).write(to: real.appendingPathComponent("settings.json"))
        let link = dir.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")

        #expect(ConfigFile.writeObject(["new": 1], to: link.appendingPathComponent("settings.json"),
                                       options: pretty, backup: .required) == nil)

        #expect(ConfigFile.loadObject(at: real.appendingPathComponent("settings.json"))?["new"] as? Int == 1)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "real")
        let backups = names(in: real).filter { $0.hasPrefix("settings.json.bellhop-backup-") }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: real.appendingPathComponent(backups[0])) == Data(#"{"old":true}"#.utf8))
        #expect(names(in: dir) == ["link", "real"])
    }

    @Test func aMissingFileInALinkedParentFolderIsCreatedThereWithoutABackup() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")

        #expect(ConfigFile.writeObject(["k": 1], to: link.appendingPathComponent("hooks.json"),
                                       options: pretty, backup: .required) == nil)
        #expect(names(in: real) == ["hooks.json"])
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "real")
    }

    @Test func aFolderThatCannotBeCreatedIsAWriteFailure() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocker = dir.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)
        let failure = ConfigFile.writeObject(["k": 1], to: blocker.appendingPathComponent("hooks.json"),
                                             options: pretty, backup: .required)
        guard case .write? = failure else {
            Issue.record("expected a write failure, got \(String(describing: failure))")
            return
        }
        #expect(try Data(contentsOf: blocker) == Data("x".utf8))
    }

    @Test func theFailureMessagesNameTheRightFile() {
        let shown = URL(fileURLWithPath: "/home/u/.claude/settings.json")
        let resolved = URL(fileURLWithPath: "/home/u/dotfiles/settings.json")
        #expect(ConfigFile.WriteFailure.backup(resolved).message(for: shown)
                == "Could not back up /home/u/dotfiles/settings.json; not touching it.")
        struct Boom: Error, CustomStringConvertible { var description: String { "boom" } }
        #expect(ConfigFile.WriteFailure.write(Boom()).message(for: shown)
                == "Could not write /home/u/.claude/settings.json: boom")
    }
}

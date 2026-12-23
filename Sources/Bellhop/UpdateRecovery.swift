import Foundation
import Darwin
import Security

struct RestoreTarget: Hashable, Sendable {
    let version: String
    let build: String
    let id: UUID
}

struct UpdateRecovery: Sendable {
    var previous: @Sendable () async -> RestoreTarget?
    var save: @Sendable (_ targetBuild: String) async -> Bool
    var restore: @Sendable (RestoreTarget, @escaping @MainActor @Sendable () -> Bool) async -> Bool

    static func live(bundle: Bundle) -> UpdateRecovery {
        guard bundle.bundleURL == Bundle.main.bundleURL,
              bundle.bundleIdentifier == RecoverySignature.identifier,
              UpdateConfig.from(info: bundle.infoDictionary, bundleURL: bundle.bundleURL) != nil,
              let build = bundle.infoDictionary?["CFBundleVersion"] as? String,
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        else {
            return UpdateRecovery(previous: { nil }, save: { _ in false }, restore: { _, _ in false })
        }
        return UpdateRecoveryStore(
            installed: bundle.bundleURL, runningBuild: build, runningVersion: version,
            storage: Paths.support.appendingPathComponent("UpdateRecovery", isDirectory: true),
            inspect: { RecoverySignature.inspect($0) }, isRunning: { RecoverySignature.isRunning($0) }
        ).operations
    }
}

struct RecoveryRelease: Equatable, Sendable {
    let version: String
    let build: String
    let feed: String
    let updateKey: String
    let team: String
    let codeHash: Data

    func matchesPolicy(of release: Self) -> Bool {
        team == release.team && feed == release.feed && updateKey == release.updateKey
    }

    static func validBuild(_ build: String) -> Bool {
        guard build.utf8.count <= 32, let first = build.utf8.first, (49...57).contains(first) else { return false }
        return build.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func precedes(_ earlier: String, _ later: String) -> Bool {
        guard validBuild(earlier), validBuild(later) else { return false }
        if earlier.count != later.count { return earlier.count < later.count }
        return earlier < later
    }
}

enum RecoverySignature {
    static let identifier = "dev.bellhop.app"
    private static let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        | kSecCSStrictValidate | kSecCSRestrictSymlinks)

    static func inspect(_ url: URL) -> RecoveryRelease? {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/Bellhop")
        var code: SecStaticCode?
        guard RecoveryDirectory.regularFile(contents.appendingPathComponent("Info.plist")),
              RecoveryDirectory.regularFile(executable),
              let check = requirement("identifier \"\(identifier)\""),
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, check) == errSecSuccess
        else { return nil }
        var signing: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signing)
                == errSecSuccess,
              let info = signing as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.utf8.count == 10,
              team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              let hash = info[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty,
              let plist = info[kSecCodeInfoPList as String] as? [String: Any],
              plist["CFBundleIdentifier"] as? String == identifier,
              plist["CFBundleExecutable"] as? String == "Bellhop",
              let version = plist["CFBundleShortVersionString"] as? String, version.utf8.count <= 64,
              version.range(of: #"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z"#,
                            options: .regularExpression) != nil,
              let build = plist["CFBundleVersion"] as? String, RecoveryRelease.validBuild(build),
              UpdateConfig.from(info: plist, bundleURL: url) != nil,
              let feed = plist["SUFeedURL"] as? String, let key = plist["SUPublicEDKey"] as? String
        else { return nil }
        return RecoveryRelease(version: version, build: build, feed: feed, updateKey: key,
                               team: team, codeHash: hash)
    }

    static func isRunning(_ release: RecoveryRelease) -> Bool {
        let hash = release.codeHash.map { String(format: "%02x", $0) }.joined()
        guard let requirement = requirement("""
            identifier "\(identifier)" and cdhash H"\(hash)" and certificate leaf[subject.OU] = "\(release.team)"
            """)
        else { return false }
        var code: SecCode?
        return SecCodeCopySelf([], &code) == errSecSuccess && code.map {
            SecCodeCheckValidity($0, [], requirement) == errSecSuccess
        } == true
    }

    static func requirement(_ identity: String) -> SecRequirement? {
        let developerID = """
            \(identity) and anchor apple generic
            and certificate 1[field.1.2.840.113635.100.6.2.6] exists
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
            """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess
        else { return nil }
        return requirement
    }
}

struct UpdateRecoveryStore: Sendable {
    let installed: URL
    let runningBuild: String
    let runningVersion: String
    let storage: URL
    let inspect: @Sendable (URL) -> RecoveryRelease?
    let isRunning: @Sendable (RecoveryRelease) -> Bool
    var copy: @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    var exchange: @Sendable (Int32, String, Int32, String) -> Bool = { from, oldName, to, newName in
        renameatx_np(from, oldName, to, newName, UInt32(RENAME_SWAP)) == 0
    }

    private struct Record: Codable {
        let appPath: String
        let destinationBuild: String
        let version: String
        let build: String
        let codeHash: Data
        let id: UUID

        var target: RestoreTarget { RestoreTarget(version: version, build: build, id: id) }

        func matches(_ release: RecoveryRelease) -> Bool {
            version == release.version && build == release.build && codeHash == release.codeHash
        }
    }

    private static let slot = "Previous"
    private static let pending = "Pending"
    private static let manifest = "Release.json"

    private actor Worker {
        let store: UpdateRecoveryStore

        init(_ store: UpdateRecoveryStore) { self.store = store }

        func previous() -> RestoreTarget? { store.previous() }

        func save(_ build: String) -> Bool { store.save(for: build) }
    }

    var operations: UpdateRecovery {
        let worker = Worker(self)
        return UpdateRecovery(
            previous: { await worker.previous() },
            save: { await worker.save($0) },
            restore: { target, relaunch in await Task.detached { await restore(target, relaunch: relaunch) }.value }
        )
    }

    private var appName: String { installed.lastPathComponent }

    private func previous() -> RestoreTarget? {
        guard let live = openInstalled() else { return nil }
        defer { live.close() }
        guard let root = openStorage(for: live.parent) else { return nil }
        defer { root.close() }
        return available(in: root, installedRelease: live.release)?.target
    }

    private func save(for targetBuild: String) -> Bool {
        guard RecoveryRelease.precedes(runningBuild, targetBuild), let live = openInstalled() else { return false }
        defer { live.close() }
        guard let root = openStorage(for: live.parent, create: true) else { return false }
        defer { root.close() }
        // Accepting another update can race the startup lookup that advances the previous slot.
        if case .blocked = promotePending(in: root, installedRelease: live.release) { return false }
        guard let stage = root.stage() else { return false }
        defer { stage.remove(); stage.close() }
        let retained = stage.url.appendingPathComponent(appName, isDirectory: true)
        let record = Record(appPath: installed.path, destinationBuild: targetBuild, version: live.release.version,
                            build: runningBuild, codeHash: live.release.codeHash, id: UUID())
        do {
            try copy(installed, retained)
            guard inspect(retained) == live.release, inspect(installed) == live.release, isRunning(live.release),
                  live.bundle.matchesPath, stage.matchesPath, root.matchesPath
            else { return false }
            try stage.write(JSONEncoder().encode(record), name: Self.manifest)
            return publish(stage, as: Self.pending, in: root)
        } catch {
            return false
        }
    }

    private func publish(_ stage: RecoveryDirectory, as name: String, in root: RecoveryDirectory) -> Bool {
        guard stage.matchesPath, root.matchesPath else { return false }
        if let old = root.open(name, requirePrivate: true) {
            defer { old.close() }
            guard old.matchesPath, root.rename(stage.name, to: name, flags: UInt32(RENAME_SWAP)) else {
                return false
            }
            old.remove(as: stage.url)
            return true
        }
        return root.rename(stage.name, to: name, flags: UInt32(RENAME_EXCL))
    }

    private func restore(_ target: RestoreTarget, relaunch: @MainActor @Sendable () -> Bool) async -> Bool {
        guard let live = openInstalled() else { return false }
        defer { live.close() }
        guard let root = openStorage(for: live.parent) else { return false }
        defer { root.close() }
        guard let record = available(in: root, installedRelease: live.release), record.target == target,
              let stage = root.stage()
        else { return false }
        var mayContainDisplacedApp = false
        defer {
            if !mayContainDisplacedApp { stage.remove() }
            stage.close()
        }

        let retained = root.url.appendingPathComponent(Self.slot).appendingPathComponent(appName)
        let copied = stage.url.appendingPathComponent(appName, isDirectory: true)
        do { try copy(retained, copied) } catch { return false }
        guard let candidate = stage.open(appName) else { return false }
        defer { candidate.close() }
        guard let proof = inspect(copied), record.matches(proof), proof.matchesPolicy(of: live.release),
              let protected = root.protect(stage, candidate: candidate)
        else { return false }
        mayContainDisplacedApp = true
        defer { protected.close() }
        let staged = protected.url.appendingPathComponent(appName, isDirectory: true)
        guard root.matchesPath, protected.matchesPath, candidate.matches(staged),
              inspect(installed) == live.release, isRunning(live.release),
              live.bundle.matchesPath, live.parent.matchesPath
        else { return false }
        guard exchange(live.parent.fd, appName, protected.fd, appName) else {
            if live.bundle.matchesPath, candidate.matches(staged) { protected.remove() }
            return false
        }

        // If another writer replaced either name, deleting or exchanging it would affect that writer's app.
        func exchangedNamesMatch() -> Bool {
            live.parent.matchesPath && protected.matchesPath && candidate.matches(installed) && live.bundle.matches(staged)
        }
        guard exchangedNamesMatch() else { return false }
        if await relaunch() {
            if let slot = root.open(Self.slot, requirePrivate: true) {
                slot.remove()
                slot.close()
            }
            if let pending = root.open(Self.pending, requirePrivate: true) {
                if self.record(in: pending)?.appPath == installed.path { pending.remove() }
                pending.close()
            }
            if exchangedNamesMatch() { protected.remove() }
            return true
        }

        if exchangedNamesMatch(), exchange(live.parent.fd, appName, protected.fd, appName),
           live.bundle.matchesPath, candidate.matches(staged) {
            protected.remove()
        } else {
            NSLog("Bellhop: could not undo the restore exchange; kept the displaced app")
        }
        return false
    }

    private enum Promotion {
        case none, promoted(Record), blocked
    }

    private func promotePending(in root: RecoveryDirectory, installedRelease: RecoveryRelease) -> Promotion {
        guard let pending = root.open(Self.pending, requirePrivate: true) else { return .none }
        defer { pending.close() }
        guard let record = record(in: pending), record.appPath == installed.path else { return .none }
        if verified(record, in: pending, installedRelease: installedRelease) {
            return publish(pending, as: Self.slot, in: root) ? .promoted(record) : .blocked
        }
        if record.build != runningBuild { pending.remove() }
        return .none
    }

    private func available(in root: RecoveryDirectory, installedRelease: RecoveryRelease) -> Record? {
        if case let .promoted(record) = promotePending(in: root, installedRelease: installedRelease) { return record }
        guard let slot = root.open(Self.slot, requirePrivate: true) else { return nil }
        defer { slot.close() }
        guard let record = record(in: slot) else { return nil }
        if record.appPath == installed.path, record.destinationBuild != runningBuild {
            slot.remove()
            return nil
        }
        return verified(record, in: slot, installedRelease: installedRelease) ? record : nil
    }

    private func record(in directory: RecoveryDirectory) -> Record? {
        guard let bytes = directory.read(Self.manifest) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: bytes)
    }

    private func verified(_ record: Record, in slot: RecoveryDirectory, installedRelease: RecoveryRelease) -> Bool {
        guard record.appPath == installed.path, record.destinationBuild == runningBuild,
              RecoveryRelease.precedes(record.build, runningBuild),
              let bundle = slot.open(appName)
        else { return false }
        defer { bundle.close() }
        guard let candidate = inspect(bundle.url) else { return false }
        return record.matches(candidate) && candidate.matchesPolicy(of: installedRelease)
            && bundle.matchesPath && slot.matchesPath
    }

    private func openStorage(for installParent: RecoveryDirectory, create: Bool = false) -> RecoveryDirectory? {
        let parent = storage.deletingLastPathComponent()
        if create {
            let ancestor = parent.deletingLastPathComponent()
            guard RecoveryDirectory.canonical(ancestor) else { return nil }
            _ = mkdir(parent.path, 0o700)
        }
        guard let support = RecoveryDirectory.open(parent) else { return nil }
        defer { support.close() }
        if create { _ = mkdirat(support.fd, storage.lastPathComponent, 0o700) }
        guard let root = support.open(storage.lastPathComponent, requirePrivate: true) else { return nil }
        // Lock the directory, so replacing a lock file cannot start a second transaction.
        guard root.hasSameDevice(as: installParent), root.writableLocalVolume,
              flock(root.fd, LOCK_EX | LOCK_NB) == 0, root.matchesPath
        else {
            root.close()
            return nil
        }
        root.removeAbandonedStages(appName: appName)
        return root
    }

    private struct Installed {
        let parent: RecoveryDirectory
        let bundle: RecoveryDirectory
        let release: RecoveryRelease

        func close() {
            bundle.close()
            parent.close()
        }
    }

    private func openInstalled() -> Installed? {
        guard installed.pathExtension == "app", !installed.pathComponents.contains("AppTranslocation"),
              !storage.path.hasPrefix(installed.path + "/"), !installed.path.hasPrefix(storage.path + "/"),
              let parent = RecoveryDirectory.open(installed.deletingLastPathComponent())
        else { return nil }
        guard parent.writableLocalVolume, let bundle = parent.open(appName) else {
            parent.close()
            return nil
        }
        guard let release = inspect(installed), release.build == runningBuild, release.version == runningVersion,
              isRunning(release), parent.matchesPath, bundle.matchesPath, parent.hasSameDevice(as: bundle)
        else {
            bundle.close()
            parent.close()
            return nil
        }
        return Installed(parent: parent, bundle: bundle, release: release)
    }
}

private struct RecoveryDirectory {
    private static let stagePrefix = ".Bellhop-Recovery-"
    private static let protectedPrefix = ".Bellhop-Exchange-"
    private static let receipt = "Candidate.json"
    let fd: Int32
    let url: URL
    private let identity: stat

    private struct EntryIdentity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let createdSeconds: Int
        let createdNanoseconds: Int

        init(_ identity: stat) {
            device = identity.st_dev
            inode = identity.st_ino
            createdSeconds = identity.st_birthtimespec.tv_sec
            createdNanoseconds = identity.st_birthtimespec.tv_nsec
        }
    }

    var name: String { url.lastPathComponent }

    static func canonical(_ url: URL) -> Bool {
        guard url.isFileURL, let resolved = realpath(url.path, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == url.path
    }

    static func regularFile(_ url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    static func open(_ url: URL) -> Self? {
        guard canonical(url) else { return nil }
        return Self(Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC), url: url)
    }

    private init?(_ fd: Int32, url: URL, requirePrivate: Bool = false) {
        guard fd >= 0 else { return nil }
        var identity = stat()
        guard fstat(fd, &identity) == 0,
              !requirePrivate || (identity.st_uid == geteuid() && identity.st_mode & 0o777 == 0o700)
        else {
            Darwin.close(fd)
            return nil
        }
        self.fd = fd
        self.url = url
        self.identity = identity
    }

    func open(_ name: String, requirePrivate: Bool = false) -> Self? {
        Self(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
             url: url.appendingPathComponent(name, isDirectory: true), requirePrivate: requirePrivate)
    }

    var matchesPath: Bool { matches(url) }

    func matches(_ url: URL) -> Bool {
        var disk = stat()
        return Self.canonical(url) && lstat(url.path, &disk) == 0
            && disk.st_dev == identity.st_dev && disk.st_ino == identity.st_ino
    }

    func close() {
        // A subprocess started by any thread shares this descriptor until it execs, so closing alone
        // can leave the directory locked and refuse the next transaction.
        _ = flock(fd, LOCK_UN)
        _ = Darwin.close(fd)
    }

    var writableLocalVolume: Bool {
        var volume = statfs()
        return fstatfs(fd, &volume) == 0 && (volume.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY)) == UInt32(MNT_LOCAL)
            && faccessat(fd, ".", W_OK | X_OK, AT_EACCESS) == 0
    }

    func hasSameDevice(as other: Self) -> Bool { identity.st_dev == other.identity.st_dev }

    func stage() -> Self? {
        let name = Self.stagePrefix + UUID().uuidString
        guard matchesPath, mkdirat(fd, name, 0o700) == 0 else { return nil }
        return open(name, requirePrivate: true)
    }

    func protect(_ stage: Self, candidate: Self) -> Self? {
        let next = Self.protectedPrefix + stage.name.dropFirst(Self.stagePrefix.count)
        guard matchesPath, stage.matchesPath, candidate.matchesPath,
              let receipt = try? JSONEncoder().encode(EntryIdentity(candidate.identity))
        else { return nil }
        // Move out of the ordinary cleanup namespace before the exchange can put the running app here.
        do { try stage.write(receipt, name: Self.receipt) } catch { return nil }
        guard rename(stage.name, to: next, flags: UInt32(RENAME_EXCL)),
              let protected = open(next, requirePrivate: true)
        else { return nil }
        guard stage.matches(protected.url) else {
            protected.close()
            return nil
        }
        return protected
    }

    func removeAbandonedStages(appName: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return }
        for name in names {
            let prefix = name.hasPrefix(Self.protectedPrefix) ? Self.protectedPrefix : Self.stagePrefix
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let abandoned = open(name, requirePrivate: true)
            else { continue }
            defer { abandoned.close() }
            if abandoned.hasSameDevice(as: self),
               prefix == Self.stagePrefix || abandoned.containsStagedCandidate(appName) {
                abandoned.remove()
            }
        }
    }

    private func containsStagedCandidate(_ appName: String) -> Bool {
        guard let bytes = read(Self.receipt), let receipt = try? JSONDecoder().decode(EntryIdentity.self, from: bytes),
              let candidate = open(appName)
        else { return false }
        defer { candidate.close() }
        return receipt == EntryIdentity(candidate.identity) && candidate.matchesPath
    }

    func remove(as replacement: URL? = nil) {
        let target = replacement ?? url
        guard matches(target) else { return }
        try? FileManager.default.removeItem(at: target)
    }

    func rename(_ name: String, to next: String, flags: UInt32) -> Bool {
        renameatx_np(fd, name, fd, next, flags) == 0
    }

    func read(_ name: String) -> Data? {
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1, (1...4096).contains(info.st_size)
        else { return nil }
        return try? handle.read(upToCount: 4096)
    }

    func write(_ bytes: Data, name: String) throws {
        let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
    }
}

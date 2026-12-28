import BellhopSupport
import Darwin
import Foundation
import Observation

// MARK: - Moments and agents

/// What a sound announces. Raw values are the keys in the settings file.
enum SoundMoment: String, Codable, CaseIterable {
    case attention, finished, error

    /// The moment a phase change announces, or nil when it is not worth a sound.
    init?(phase: Phase, from old: Phase) {
        switch phase {
        case .attention: self = .attention
        case .error: self = .error
        case .yourTurn where old == .working: self = .finished
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .attention: "Needs you"
        case .finished: "Finished"
        case .error: "Error"
        }
    }

    /// Multiplies the master volume: finished is the quiet one.
    var gain: Float {
        switch self {
        case .attention: 1.0
        case .finished: 0.6
        case .error: 1.0
        }
    }

    /// How long the same agent bucket stays quiet after this moment sounded.
    var cooldown: TimeInterval { 10 }

    /// Needs-you is never cut off by finished.
    var priority: Int {
        switch self {
        case .attention: 2
        case .error: 1
        case .finished: 0
        }
    }
}

enum SoundAgent {
    /// The bucket every agent without a section of its own shares.
    static let other = "other"

    /// One bucket per known agent, then the one unknown agents share. Each bucket is a persisted
    /// settings key, so the order is the page's order.
    static func buckets(_ roster: [AgentDescriptor] = AgentDescriptor.all) -> [String] {
        roster.map(\.id.rawValue) + [other]
    }

    /// A known agent's own name, else `other`.
    static func bucket(_ agent: String) -> String {
        AgentDescriptor.all.contains { $0.id.rawValue == agent } ? agent : other
    }

    /// A bucket's section name. `roster` is the agents the page lists, so an agent the registry
    /// has not shipped still reads under its own name.
    static func label(_ bucket: String, in roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        roster.first { $0.id.rawValue == bucket }?.shortName ?? "Other agents"
    }
}

// MARK: - Choices and clips

/// What a slot plays. Built-ins and clips are stored by id, never by path.
enum SoundChoice: Codable, Hashable {
    case none
    case builtin(String)
    case clip(String)

    private enum Key: String, CodingKey { case kind, id }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "none": self = .none
        case "builtin": self = .builtin(try c.decode(String.self, forKey: .id))
        case "clip": self = .clip(try c.decode(String.self, forKey: .id))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown sound kind \(other)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .none:
            try c.encode("none", forKey: .kind)
        case .builtin(let id):
            try c.encode("builtin", forKey: .kind)
            try c.encode(id, forKey: .id)
        case .clip(let id):
            try c.encode("clip", forKey: .kind)
            try c.encode(id, forKey: .id)
        }
    }
}

/// Where a clip came from: shown beside it and linked back for previews.
struct ClipOrigin: Codable, Hashable {
    enum Kind: String, Codable { case file, preview, tone }
    var kind: Kind
    var name: String?
    var track: String?
    var artist: String?
    var store: String?
}

struct ClipMeta: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var file: String            // "<id>.m4a" inside the Sounds directory
    var duration: TimeInterval
    var created: Date
    var origin: ClipOrigin

    static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}

struct SavedClipDeletion: Equatable {
    let clip: ClipMeta
    let assignments: [SoundSlot]
}

enum SavedClipDeletionError: Error, Equatable {
    case changed
    case saveFailed
    case removeFailed
    case restoreFailed
}

// MARK: - Settings

struct SoundSettings: Codable, Equatable {
    static let currentVersion = 1

    var version = currentVersion
    var enabled = true
    var volume = 0.35
    /// bucket -> moment raw value -> choice. Sparse: only slots the user changed are stored.
    var choices: [String: [String: SoundChoice]] = [:]
    var clips: [ClipMeta] = []
    fileprivate var pendingClipDeletionID: String?

    init() {}

    /// First launch: carries the old on/off switch over (`nil` means it was never touched, so on).
    static func initial(legacySound: Bool?) -> SoundSettings {
        var s = SoundSettings()
        s.enabled = legacySound ?? true
        return s
    }

    func volume(for moment: SoundMoment) -> Float { Float(volume) * moment.gain }

    static func percent(_ volume: Double) -> Int {
        volume > 0 ? max(1, Int((volume * 100).rounded())) : 0
    }

    func choice(bucket: String, moment: SoundMoment) -> SoundChoice {
        choices[bucket]?[moment.rawValue] ?? defaultChoice(bucket: bucket, moment: moment)
    }

    /// What the slot plays with no choice of its own. A bucket without default sounds of its own
    /// starts from what "Other agents" is set to, so a newly listed agent sounds as it did while it
    /// shared that bucket. Claude and Codex never read Other's choices.
    func defaultChoice(bucket: String, moment: SoundMoment) -> SoundChoice {
        if !SoundDefaults.own.contains(bucket), bucket != SoundAgent.other,
           let inherited = choices[SoundAgent.other]?[moment.rawValue] { return inherited }
        return SoundDefaults.choice(bucket: bucket, moment: moment)
    }

    /// Nil puts the slot back on its default.
    mutating func set(_ c: SoundChoice?, bucket: String, moment: SoundMoment) {
        if let c {
            choices[bucket, default: [:]][moment.rawValue] = c
            return
        }
        choices[bucket]?[moment.rawValue] = nil
        if choices[bucket]?.isEmpty == true { choices[bucket] = nil }
    }

    func clipDeletion(_ id: String) -> SavedClipDeletion? {
        let matches = clips.filter { $0.id == id }
        guard matches.count == 1, let clip = matches.first else { return nil }
        return SavedClipDeletion(clip: clip, assignments: assignments(forClip: id))
    }

    /// Keep hidden buckets in the same list that drives both the warning and the reset.
    private func assignments(forClip id: String) -> [SoundSlot] {
        let known = SoundAgent.buckets()
        let hidden = choices.keys.filter { !known.contains($0) }.sorted()
        return (known + hidden).flatMap { bucket in
            SoundMoment.allCases.compactMap { moment in
                guard choices[bucket]?[moment.rawValue] == .clip(id) else { return nil }
                return SoundSlot(bucket: bucket, moment: moment)
            }
        }
    }

    /// Drops the clip's metadata and puts every slot that used it back on its default.
    mutating func removeClip(_ id: String) {
        clips.removeAll { $0.id == id }
        for slot in assignments(forClip: id) {
            set(nil, bucket: slot.bucket, moment: slot.moment)
        }
    }

    // MARK: Tolerant decoding

    private enum CodingKeys: String, CodingKey { case version, enabled, volume, choices, clips, pendingClipDeletionID }

    /// Decodes one element and turns a failure into nil, so one bad entry costs only itself.
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws {
            value = try? decoder.singleValueContainer().decode(T.self)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? Self.currentVersion
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        let v = (try? c.decodeIfPresent(Double.self, forKey: .volume)) ?? 0.35
        volume = min(max(v, 0), 1)

        let raw = (try? c.decodeIfPresent([String: [String: Lossy<SoundChoice>]].self, forKey: .choices)) ?? [:]
        for (bucket, slots) in raw {
            for (moment, lossy) in slots {
                guard SoundMoment(rawValue: moment) != nil, let choice = lossy.value else { continue }
                choices[bucket, default: [:]][moment] = choice
            }
        }
        let rawClips = (try? c.decodeIfPresent([Lossy<ClipMeta>].self, forKey: .clips)) ?? []
        clips = rawClips.compactMap(\.value)
        pendingClipDeletionID = try? c.decodeIfPresent(String.self, forKey: .pendingClipDeletionID)
    }
}

enum SoundDefaults {
    /// The buckets with default sounds of their own. Every other bucket starts from Other's.
    static let own: Set<String> = [AgentID.claude.rawValue, AgentID.codex.rawValue]

    /// All defaults are in `/System/Library/Sounds`, the one public path. Claude keeps its old
    /// two sounds; the other buckets get their own so agents are told apart by ear.
    static func choice(bucket: String, moment: SoundMoment) -> SoundChoice {
        let name: String
        switch (bucket, moment) {
        case ("claude", .attention): name = "Glass"
        case ("claude", .finished): name = "Tink"
        case ("claude", .error): name = "Basso"
        case ("codex", .attention): name = "Ping"
        case ("codex", .finished): name = "Pop"
        case ("codex", .error): name = "Sosumi"
        case (_, .attention): name = "Submarine"
        case (_, .finished): name = "Bottle"
        case (_, .error): name = "Funk"
        }
        return .builtin("system/\(name)")
    }
}

// MARK: - Store

@Observable
final class SoundSettingsStore {
    private(set) var settings: SoundSettings {
        didSet {
            if settings != oldValue { lastSilentSound = nil }
        }
    }

    /// A transient result for the current setup, kept outside the saved settings.
    var lastSilentSound: SilentSound?

    /// What a launch would read from the settings file as it was last read or written.
    private var saved = SoundSettings()
    /// Something in effect here would be gone at the next launch.
    var hasUnsavedChanges: Bool { settings != saved }

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let removeSavedCopy: ((URL) throws -> Void)?
    @ObservationIgnored private let writeSettings: (Data, URL) throws -> Void
    @ObservationIgnored private var diskRevision: Data?
    @ObservationIgnored private var clipsDirMade = false

    init(file: URL = Paths.support.appendingPathComponent("sound-settings.json"),
         legacySound: () -> Bool? = { UserDefaults.standard.object(forKey: "sound") as? Bool },
         removeSavedCopy: ((URL) throws -> Void)? = nil,
         writeSettings: ((Data, URL) throws -> Void)? = nil) {
        self.file = file
        self.removeSavedCopy = removeSavedCopy
        self.writeSettings = writeSettings ?? { try $0.write(to: $1, options: .atomic) }
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else {
            settings = .initial(legacySound: legacySound())
            // Here and below a failed write loses nothing: the next launch arrives at the same settings.
            saved = settings
            write()
            return
        }
        if let data = try? Data(contentsOf: file), let loaded = Self.load(data, from: file) {
            settings = loaded.settings
            saved = settings
            diskRevision = data
            if loaded.recovered, (try? Data(contentsOf: file)) == data { write() }
            return
        }
        Self.setAside(file)
        settings = .initial(legacySound: legacySound())
        saved = settings
        write()
    }

    /// Where clip files live, next to the settings file. Created on first use.
    var clipsDir: URL {
        let dir = Self.clipsDirectory(beside: file)
        if !clipsDirMade {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            clipsDirMade = true
        }
        return dir
    }

    /// Mutates, then writes atomically. Nothing is written when nothing changed.
    func update(_ change: (inout SoundSettings) -> Void) {
        var next = settings
        change(&next)
        next.version = SoundSettings.currentVersion
        guard next != settings else { return }
        settings = next
        write()
    }

    func resetSlot(_ slot: SoundSlot) throws {
        try refreshFromDisk()
        update { $0.set(nil, bucket: slot.bucket, moment: slot.moment) }
    }

    func saveClip(_ clip: ClipMeta, for slot: SoundSlot) throws {
        try refreshFromDisk()
        var next = settings
        next.clips.append(clip)
        next.set(.clip(clip.id), bucket: slot.bucket, moment: slot.moment)
        next.version = SoundSettings.currentVersion
        try persist(next)
        settings = next
    }

    func deleteClip(_ deletion: SavedClipDeletion) throws {
        if try refreshFromDisk() { throw SavedClipDeletionError.changed }
        let clip = deletion.clip
        guard settings.clipDeletion(clip.id) == deletion else { throw SavedClipDeletionError.changed }
        let name = clip.file
        // An edited settings file can point outside Sounds or make two clips share one saved copy.
        guard ClipMeta.isPlainFileName(name),
              !settings.clips.contains(where: {
                  $0.id != clip.id && $0.file.compare(name, options: .caseInsensitive) == .orderedSame
              }) else { throw SavedClipDeletionError.removeFailed }
        let previous = settings
        var next = previous
        next.removeClip(clip.id)
        next.version = SoundSettings.currentVersion
        let copy = clipsDir.appendingPathComponent(name, isDirectory: false)
        let needsRemoval = Self.savedCopyIsMissing(copy) != true
        // Keep the previous assignments in the same atomic write as the pending deletion. A
        // fresh store can finish it if the copy is gone or keep the assignments if unlink failed.
        var staged = needsRemoval ? previous : next
        if needsRemoval { staged.pendingClipDeletionID = clip.id }
        do {
            try persist(staged)
        } catch {
            NSLog("Bellhop: could not save sound settings: \(error)")
            throw SavedClipDeletionError.saveFailed
        }
        guard needsRemoval else {
            settings = next
            return
        }
        do {
            try Self.withRecoverableCopy(copy) { dir in
                if let dir {
                    do { try unlinkSavedCopy(copy, in: dir) }
                    catch { throw SavedClipDeletionError.removeFailed }
                }
                if try refreshFromDisk() {
                    guard settings.clipDeletion(clip.id) == deletion else { throw SavedClipDeletionError.changed }
                    next = settings
                    next.removeClip(clip.id)
                    next.version = SoundSettings.currentVersion
                } else {
                    // The pending record on disk finishes this deletion at the next launch.
                    saved = next
                }
                settings = next
                write()
            }
        } catch SavedClipDeletionError.removeFailed {
            try rollBackClipDeletion(deletion)
            throw SavedClipDeletionError.removeFailed
        }
    }

    private func rollBackClipDeletion(_ deletion: SavedClipDeletion) throws {
        let refreshed: Bool
        do {
            refreshed = try refreshFromDisk()
            if !refreshed { try persist(settings) }
        } catch {
            NSLog("Bellhop: could not restore sound settings after a failed deletion: \(error)")
            throw SavedClipDeletionError.restoreFailed
        }
        if refreshed, settings.clipDeletion(deletion.clip.id) != deletion {
            throw SavedClipDeletionError.changed
        }
    }

    @discardableResult
    private func refreshFromDisk() throws -> Bool {
        guard let data = try? Data(contentsOf: file) else { throw SavedClipDeletionError.saveFailed }
        guard data != diskRevision else { return false }
        guard let loaded = Self.load(data, from: file) else { throw SavedClipDeletionError.saveFailed }
        settings = loaded.settings
        saved = settings
        diskRevision = data
        return true
    }

    private static func clipsDirectory(beside file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("Sounds", isDirectory: true)
    }

    private static func openClipsDirectory(for copy: URL) -> Int32 {
        open(copy.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    /// Nil when the copy cannot be checked, so recovery leaves the pending record in place.
    private static func savedCopyIsMissing(_ url: URL) -> Bool? {
        let dir = openClipsDirectory(for: url)
        if dir < 0 { return errno == ENOENT ? true : nil }
        defer { close(dir) }
        var entry = stat()
        if fstatat(dir, url.lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) == 0 { return false }
        return errno == ENOENT ? true : nil
    }

    private static func withRecoverableCopy(_ url: URL, finish: (Int32?) throws -> Void) throws {
        // Keep the inode until the latest assignments are checked, using only entries in the
        // pinned Sounds directory. A replacement at the original name belongs to its writer.
        let dir = openClipsDirectory(for: url)
        if dir < 0 {
            guard errno == ENOENT else { throw SavedClipDeletionError.removeFailed }
            try finish(nil)
            return
        }
        defer { close(dir) }
        let name = url.lastPathComponent
        let backup = ".bellhop-deletion-\(UUID().uuidString)"
        if linkat(dir, name, dir, backup, AT_SYMLINK_NOFOLLOW_ANY) != 0 {
            guard errno == ENOENT else { throw SavedClipDeletionError.removeFailed }
            try finish(nil)
            return
        }
        var keepBackup = false
        defer {
            if !keepBackup, unlinkat(dir, backup, 0) != 0, errno != ENOENT {
                NSLog("Bellhop: could not clear the saved clip’s recovery link")
            }
        }
        do {
            try finish(dir)
        } catch {
            if linkat(dir, backup, dir, name, AT_SYMLINK_NOFOLLOW_ANY) != 0, errno != EEXIST {
                keepBackup = true
                NSLog("Bellhop: could not restore the saved clip from its recovery link")
                throw SavedClipDeletionError.restoreFailed
            }
            throw error
        }
    }

    private func unlinkSavedCopy(_ url: URL, in dir: Int32) throws {
        if let removeSavedCopy {
            try removeSavedCopy(url)
            return
        }
        if unlinkat(dir, url.lastPathComponent, 0) != 0, errno != ENOENT {
            throw SavedClipDeletionError.removeFailed
        }
    }

    // MARK: Disk

    /// Nil when the file cannot be used: empty, garbage, or written by a newer Bellhop.
    private static func load(_ data: Data, from file: URL) -> (settings: SoundSettings, recovered: Bool)? {
        guard var loaded = try? JSONDecoder().decode(SoundSettings.self, from: data),
              loaded.version <= SoundSettings.currentVersion
        else { return nil }
        let pending = loaded.pendingClipDeletionID
        loaded.pendingClipDeletionID = nil
        guard let id = pending else { return (loaded, false) }
        guard let clip = loaded.clipDeletion(id)?.clip, ClipMeta.isPlainFileName(clip.file) else { return (loaded, true) }
        let copy = clipsDirectory(beside: file).appendingPathComponent(clip.file, isDirectory: false)
        guard let missing = savedCopyIsMissing(copy) else { return (loaded, false) }
        if missing {
            loaded.removeClip(id)
            loaded.version = SoundSettings.currentVersion
        }
        return (loaded, true)
    }

    /// Renames an unusable file out of the way so nothing the user wrote is lost.
    private static func setAside(_ file: URL) {
        let fm = FileManager.default
        let dir = file.deletingLastPathComponent()
        let stamp = Int(Date().timeIntervalSince1970)
        var dest = dir.appendingPathComponent("sound-settings.unreadable-\(stamp).json")
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            n += 1
            dest = dir.appendingPathComponent("sound-settings.unreadable-\(stamp)-\(n).json")
        }
        do { try fm.moveItem(at: file, to: dest) } catch {
            NSLog("Bellhop: could not set aside \(file.lastPathComponent): \(error)")
        }
    }

    private func write() {
        do {
            try persist(settings)
        } catch {
            NSLog("Bellhop: could not save sound settings: \(error)")
        }
    }

    private func persist(_ settings: SoundSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(settings)
        try writeSettings(data, file)
        diskRevision = data
        saved = settings
        // A launch never reads a deletion as pending: it finishes it or drops it.
        saved.pendingClipDeletionID = nil
    }
}

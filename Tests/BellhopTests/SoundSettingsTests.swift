@testable import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// A throwaway directory for one test; nothing here touches ~/Library.
func soundTempDir(_ tag: String = "sound") -> URL {
    let dir = TestEnv.temporaryDirectory
        .appendingPathComponent("bellhop-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func sampleClip(_ id: String, kind: ClipOrigin.Kind = .file) -> ClipMeta {
    ClipMeta(id: id, name: "Clip \(id)", file: "\(id).m4a", duration: 1.8,
             created: Date(timeIntervalSinceReferenceDate: 786_000_000),
             origin: ClipOrigin(kind: kind, name: kind == .file ? "ding.wav" : nil,
                                track: kind == .preview ? "Blue in Green" : nil,
                                artist: kind == .preview ? "Miles Davis" : nil,
                                store: kind == .preview ? "https://music.apple.com/x" : nil))
}

private func roundTrip<T: Codable>(_ v: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(v))
}

private func json(_ file: URL) throws -> [String: Any] {
    let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
    return try #require(obj as? [String: Any])
}

private func unreadable(in dir: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasPrefix("sound-settings.unreadable-") }.map { dir.appendingPathComponent($0) }
}

@Suite struct SoundSettingsModelTests {
    @Test(arguments: [("a.m4a", true), ("", false), (".", false), ("..", false),
                      ("../a.m4a", false), ("x/a.m4a", false), ("a\0.m4a", false)])
    func plainFileNames(name: String, ok: Bool) {
        #expect(ClipMeta.isPlainFileName(name) == ok)
    }

    @Test(arguments: [SoundChoice.none, .builtin("system/Glass"), .clip("6F1E")])
    func choiceRoundTrips(choice: SoundChoice) throws {
        #expect(try roundTrip(choice) == choice)
    }

    @Test func settingsRoundTripWithEveryOriginKind() throws {
        var s = SoundSettings()
        s.enabled = false
        s.volume = 0.5
        s.clips = [sampleClip("A", kind: .file), sampleClip("B", kind: .preview), sampleClip("C", kind: .tone)]
        s.set(.clip("B"), bucket: "codex", moment: .finished)
        s.set(SoundChoice.none, bucket: "claude", moment: .error)
        s.set(.builtin("alert/Classic/Bell"), bucket: "other", moment: .attention)
        #expect(try roundTrip(s) == s)
    }

    @Test func encodedShapeMatchesTheDocument() throws {
        var s = SoundSettings()
        s.clips = [sampleClip("6F1E", kind: .preview)]
        s.set(.clip("6F1E"), bucket: "codex", moment: .finished)
        s.set(SoundChoice.none, bucket: "claude", moment: .error)
        let dir = soundTempDir()
        let file = dir.appendingPathComponent("s.json")
        let store = SoundSettingsStore(file: file, legacySound: { nil })
        store.update { $0 = s }

        let root = try json(file)
        #expect(root["version"] as? Int == 1)
        #expect(root["enabled"] as? Bool == true)
        #expect(root["volume"] as? Double == 0.35)
        let choices = try #require(root["choices"] as? [String: [String: [String: String]]])
        #expect(choices["codex"]?["finished"] == ["kind": "clip", "id": "6F1E"])
        #expect(choices["claude"]?["error"] == ["kind": "none"])
        #expect(choices["claude"]?["attention"] == nil)         // sparse
        let clip = try #require((root["clips"] as? [[String: Any]])?.first)
        #expect(clip["file"] as? String == "6F1E.m4a")
        #expect(clip["created"] as? Double == 786_000_000)
        let origin = try #require(clip["origin"] as? [String: Any])
        #expect(origin["kind"] as? String == "preview")
        #expect(origin["track"] as? String == "Blue in Green")
        #expect(origin["name"] == nil)
    }

    @Test func bucketsAndLabelsKeepTheirPersistedNamesAndWords() {
        #expect(SoundAgent.buckets() == ["claude", "codex", "agy", "other"])
        #expect(SoundAgent.buckets().map { SoundAgent.label($0) } == ["Claude", "Codex", "Antigravity", "Other agents"])
        #expect(SoundAgent.other == "other")
    }

    @Test func theBucketsFollowTheRosterAndEndWithOther() {
        #expect(SoundAgent.buckets([.codex]) == ["codex", "other"])
        #expect(SoundAgent.buckets([]) == ["other"])
    }

    @Test func aLabelReadsTheRostersNameForARosterAgent() {
        let future = AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                                     processModel: .ownProcess, approvalTiming: nil, support: [:])
        let roster = AgentDescriptor.all + [future]
        #expect(SoundAgent.label("future", in: roster) == "Future")
        #expect(SoundAgent.label("claude", in: roster) == "Claude")
        #expect(SoundAgent.label("future") == "Other agents", "the default roster is the shipped registry")
        #expect(SoundAgent.label("claude", in: [.codex]) == "Other agents", "an agent off the roster is unknown")
    }

    @Test(arguments: ["other", "gemini", "", "Claude"])
    func aLabelForAnUnknownBucketIsOtherAgentsWhateverTheRoster(_ bucket: String) {
        #expect(SoundAgent.label(bucket, in: AgentDescriptor.all) == "Other agents")
        #expect(SoundAgent.label(bucket, in: []) == "Other agents")
    }

    @Test(arguments: ["claude", "codex", "agy"])
    func aKnownAgentKeepsItsOwnBucket(_ agent: String) {
        #expect(SoundAgent.bucket(agent) == agent)
    }

    @Test(arguments: ["gemini", "other", "", "Claude", "codex ", "AGY"])
    func anyOtherAgentSharesTheOtherBucket(_ agent: String) {
        #expect(SoundAgent.bucket(agent) == "other")
        #expect(SoundAgent.label(agent) == "Other agents")
    }

    @Test func theThreeSavedBucketsDecodeAndEncodeUnderTheSameKeysWithoutAnAgyKey() throws {
        let text = """
        {"version":1,"enabled":true,"volume":0.35,"clips":[],"choices":{
        "claude":{"attention":{"kind":"none"}},
        "codex":{"finished":{"kind":"builtin","id":"system/Hero"}},
        "other":{"error":{"kind":"none"}}}}
        """
        let decoded = try JSONDecoder().decode(SoundSettings.self, from: Data(text.utf8))
        #expect(decoded.choice(bucket: "claude", moment: .attention) == SoundChoice.none)
        #expect(decoded.choice(bucket: "codex", moment: .finished) == .builtin("system/Hero"))
        #expect(decoded.choice(bucket: "other", moment: .error) == SoundChoice.none)
        #expect(decoded.choice(bucket: "agy", moment: .error) == SoundChoice.none, "Antigravity follows Other")
        #expect(decoded.choice(bucket: "claude", moment: .error) == SoundDefaults.choice(bucket: "claude", moment: .error),
                "Claude never reads Other")
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
        let choices = try #require((again as? [String: Any])?["choices"] as? [String: Any])
        #expect(Set(choices.keys) == ["claude", "codex", "other"])
        #expect(try JSONDecoder().decode(SoundSettings.self, from: JSONEncoder().encode(decoded)) == decoded)
    }

    @Test func aKeyForAntigravityAppearsOnlyOnceASoundIsPickedInItsSection() throws {
        var s = SoundSettings()
        s.set(.builtin("system/Hero"), bucket: "other", moment: .finished)
        #expect(try roundTrip(s).choices.keys.sorted() == ["other"])
        s.set(.builtin("system/Hero"), bucket: "agy", moment: .error)
        #expect(try roundTrip(s).choices.keys.sorted() == ["agy", "other"])
        s.set(nil, bucket: "agy", moment: .error)
        #expect(s.choices.keys.sorted() == ["other"])
    }

    @Test func setNilRemovesTheEntryAndEmptyBucket() {
        var s = SoundSettings()
        s.set(.builtin("system/Hero"), bucket: "claude", moment: .finished)
        s.set(.builtin("system/Hero"), bucket: "claude", moment: .error)
        s.set(nil, bucket: "claude", moment: .finished)
        #expect(s.choices["claude"]?["finished"] == nil)
        #expect(s.choice(bucket: "claude", moment: .finished) == SoundDefaults.choice(bucket: "claude", moment: .finished))
        #expect(s.choices["claude"]?["error"] == .builtin("system/Hero"))
        s.set(nil, bucket: "claude", moment: .error)
        #expect(s.choices.isEmpty)
        s.set(nil, bucket: "codex", moment: .attention)         // nothing to remove: no crash, no entry
        #expect(s.choices.isEmpty)
    }

    @Test func removeClipResetsOnlySlotsThatUsedIt() {
        var s = SoundSettings()
        s.clips = [sampleClip("A"), sampleClip("B")]
        s.set(.clip("A"), bucket: "claude", moment: .attention)
        s.set(.clip("A"), bucket: "codex", moment: .error)
        s.set(.clip("B"), bucket: "codex", moment: .finished)
        s.set(.builtin("system/Hero"), bucket: "other", moment: .error)
        s.removeClip("A")
        #expect(s.clips.map(\.id) == ["B"])
        #expect(s.choices["claude"] == nil)
        #expect(s.choices["codex"] == ["finished": .clip("B")])
        #expect(s.choices["other"]?["error"] == .builtin("system/Hero"))
        s.removeClip("nope")
        #expect(s.clips.count == 1)
    }

    @Test func clipDeletionListsEveryPersistedAssignmentInOrder() throws {
        var s = SoundSettings()
        s.clips = [sampleClip("A"), sampleClip("B")]
        for (bucket, moment) in [("zed", SoundMoment.error), ("claude", .error), ("codex", .finished),
                                 ("claude", .attention), ("alpha", .finished)] {
            s.set(.clip("A"), bucket: bucket, moment: moment)
        }
        s.set(.clip("B"), bucket: "other", moment: .attention)
        let deletion = try #require(s.clipDeletion("A"))
        #expect(deletion.assignments == [
            SoundSlot(bucket: "claude", moment: .attention), SoundSlot(bucket: "claude", moment: .error),
            SoundSlot(bucket: "codex", moment: .finished), SoundSlot(bucket: "alpha", moment: .finished),
            SoundSlot(bucket: "zed", moment: .error),
        ])
        #expect(s.clipDeletion("unknown") == nil)
        s.clips.append(sampleClip("A"))
        #expect(s.clipDeletion("A") == nil)
    }

    @Test func theThreeDefaultSetsAreDistinctWithinAMoment() {
        for moment in SoundMoment.allCases {
            let picks = ["claude", "codex", "other"].map { SoundDefaults.choice(bucket: $0, moment: moment) }
            #expect(Set(picks).count == 3)
            for pick in picks {
                guard case .builtin(let id) = pick else { Issue.record("default is not a built-in"); continue }
                #expect(id.hasPrefix("system/"))
            }
        }
        #expect(SoundDefaults.choice(bucket: "claude", moment: .attention) == .builtin("system/Glass"))
        #expect(SoundDefaults.choice(bucket: "codex", moment: .attention) == .builtin("system/Ping"))
    }

    @Test func claudeAndCodexNeedingYouSoundDifferent() {
        let s = SoundSettings()
        #expect(s.choice(bucket: "claude", moment: .attention) != s.choice(bucket: "codex", moment: .attention))
    }

    @Test func bucketsAndLabels() {
        #expect(SoundAgent.bucket("claude") == "claude")
        #expect(SoundAgent.bucket("codex") == "codex")
        #expect(SoundAgent.bucket("gemini") == "other")
        #expect(SoundAgent.bucket("") == "other")
        #expect(SoundAgent.bucket("Claude") == "other")
        #expect(SoundAgent.bucket("agy") == "agy")
        #expect(SoundAgent.buckets().map { SoundAgent.label($0) } == ["Claude", "Codex", "Antigravity", "Other agents"])
        #expect(SoundDefaults.choice(bucket: "gemini", moment: .error) == SoundDefaults.choice(bucket: "other", moment: .error))
        #expect(SoundDefaults.own == ["claude", "codex"])
    }

    // MARK: Antigravity's section starts from Other agents

    @Test func withNothingSavedEveryAgentSoundsAsItDidInTheSharedBucket() {
        let s = SoundSettings()
        let shared: [SoundMoment: String] = [.attention: "Submarine", .finished: "Bottle", .error: "Funk"]
        for moment in SoundMoment.allCases {
            #expect(s.choice(bucket: "agy", moment: moment) == .builtin("system/\(shared[moment]!)"))
            #expect(s.choice(bucket: "agy", moment: moment) == s.choice(bucket: "other", moment: moment))
            #expect(s.defaultChoice(bucket: "agy", moment: moment) == SoundDefaults.choice(bucket: "agy", moment: moment))
        }
    }

    @Test func anOtherChoiceIsWhatAnAntigravitySlotWithoutOneOfItsOwnPlays() {
        var s = SoundSettings()
        s.set(.clip("C"), bucket: "other", moment: .finished)
        #expect(s.choice(bucket: "agy", moment: .finished) == .clip("C"))
        #expect(s.defaultChoice(bucket: "agy", moment: .finished) == .clip("C"), "the picker's Default is the inherited sound")
        #expect(s.choice(bucket: "agy", moment: .attention) == .builtin("system/Submarine"), "other moments are untouched")
        #expect(s.choices["agy"] == nil, "inheriting writes nothing")
    }

    @Test func anAntigravityChoiceOfItsOwnWinsAndDoesNotMoveOther() {
        var s = SoundSettings()
        s.set(.clip("C"), bucket: "other", moment: .finished)
        s.set(SoundChoice.none, bucket: "agy", moment: .finished)
        #expect(s.choice(bucket: "agy", moment: .finished) == SoundChoice.none)
        #expect(s.choice(bucket: "other", moment: .finished) == .clip("C"))
        s.set(nil, bucket: "agy", moment: .finished)
        #expect(s.choice(bucket: "agy", moment: .finished) == .clip("C"), "reset goes back to inheriting")
    }

    @Test(arguments: ["claude", "codex"])
    func claudeAndCodexNeverReadOthersChoices(_ bucket: String) {
        var s = SoundSettings()
        for moment in SoundMoment.allCases { s.set(.clip("C"), bucket: "other", moment: moment) }
        for moment in SoundMoment.allCases {
            #expect(s.choice(bucket: bucket, moment: moment) == SoundDefaults.choice(bucket: bucket, moment: moment))
            #expect(s.defaultChoice(bucket: bucket, moment: moment) == SoundDefaults.choice(bucket: bucket, moment: moment))
        }
    }

    @Test func aClipOtherAgentsUsesAndAntigravityInheritsIsListedAndResetUnderOther() throws {
        var s = SoundSettings()
        s.clips = [sampleClip("A")]
        s.set(.clip("A"), bucket: "other", moment: .error)
        let deletion = try #require(s.clipDeletion("A"))
        #expect(deletion.assignments == [SoundSlot(bucket: "other", moment: .error)])
        #expect(s.choice(bucket: "agy", moment: .error) == .clip("A"))
        s.removeClip("A")
        #expect(s.choice(bucket: "agy", moment: .error) == .builtin("system/Funk"), "Antigravity follows the reset")
    }

    @Test func aClipSavedForAntigravityIsListedBetweenCodexAndOther() throws {
        var s = SoundSettings()
        s.clips = [sampleClip("A")]
        s.set(.clip("A"), bucket: "other", moment: .attention)
        s.set(.clip("A"), bucket: "agy", moment: .finished)
        s.set(.clip("A"), bucket: "codex", moment: .error)
        let deletion = try #require(s.clipDeletion("A"))
        #expect(deletion.assignments == [
            SoundSlot(bucket: "codex", moment: .error), SoundSlot(bucket: "agy", moment: .finished),
            SoundSlot(bucket: "other", moment: .attention),
        ])
    }

    @Test func momentConstants() {
        #expect(SoundMoment.allCases.map(\.label) == ["Needs you", "Finished", "Error"])
        #expect(SoundMoment.allCases.map(\.gain) == [1.0, 0.6, 1.0])
        #expect(SoundMoment.allCases.allSatisfy { $0.cooldown == 10 })
        #expect(SoundMoment.attention.priority > SoundMoment.error.priority)
        #expect(SoundMoment.error.priority > SoundMoment.finished.priority)
    }

    struct Pair: Sendable { let new: Phase; let old: Phase; let moment: SoundMoment? }

    static let pairs: [Pair] = Phase.allCases.flatMap { new in
        Phase.allCases.map { old in
            let want: SoundMoment? = switch new {
            case .attention: .attention
            case .error: .error
            case .yourTurn: old == .working ? .finished : nil
            default: nil
            }
            return Pair(new: new, old: old, moment: want)
        }
    }

    @Test(arguments: pairs)
    func momentFromPhaseChange(p: Pair) {
        #expect(SoundMoment(phase: p.new, from: p.old) == p.moment)
    }
}

@Suite struct SoundSettingsStoreTests {
    @Test(arguments: [(true as Bool?, true), (false as Bool?, false), (nil as Bool?, true)])
    func migrationCarriesTheOldSwitchAndWritesTheFile(legacy: Bool?, expected: Bool) throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let store = SoundSettingsStore(file: file, legacySound: { legacy })
        #expect(store.settings.enabled == expected)
        #expect(store.settings.volume == 0.35)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try json(file)["enabled"] as? Bool == expected)
    }

    @Test func secondLoadIgnoresTheLegacyValue() {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        _ = SoundSettingsStore(file: file, legacySound: { false })
        let again = SoundSettingsStore(file: file, legacySound: { true })
        #expect(again.settings.enabled == false)
    }

    @Test func updatePersistsAndReloads() {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let store = SoundSettingsStore(file: file, legacySound: { nil })
        store.update {
            $0.volume = 0.8
            $0.set(.builtin("system/Hero"), bucket: "codex", moment: .error)
        }
        let again = SoundSettingsStore(file: file, legacySound: { nil })
        #expect(again.settings == store.settings)
        #expect(again.settings.volume == 0.8)
        #expect(again.settings.choice(bucket: "codex", moment: .error) == .builtin("system/Hero"))
    }

    @Test func aChangeThatCannotBeSavedStaysInEffectAndIsUnsavedUntilASaveSucceeds() {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        var full = false
        let store = SoundSettingsStore(file: file, legacySound: { nil }, writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        store.update { $0.volume = 0.5 }
        #expect(!store.hasUnsavedChanges, "a save that works leaves nothing to lose")
        full = true
        store.update { $0.volume = 0.8 }
        #expect(store.settings.volume == 0.8)
        #expect(store.hasUnsavedChanges)
        store.update { $0.volume = 0.8 }
        #expect(store.hasUnsavedChanges, "nothing changed, so nothing was written")
        #expect(SoundSettingsStore(file: file, legacySound: { nil }).settings.volume == 0.5, "what a restart finds")
        full = false
        store.update { $0.enabled = false }
        #expect(!store.hasUnsavedChanges)
        #expect(SoundSettingsStore(file: file, legacySound: { nil }).settings.volume == 0.8)
    }

    @Test(arguments: [true, false])
    func aSavedClipOrANewerFileAlsoLeavesNothingUnsaved(newerFile: Bool) throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        var full = false
        let store = SoundSettingsStore(file: file, legacySound: { nil }, writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        full = true
        store.update { $0.volume = 0.8 }
        #expect(store.hasUnsavedChanges)
        full = false
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        if newerFile {
            SoundSettingsStore(file: file, legacySound: { nil }).update { $0.volume = 0.2 }
            try store.resetSlot(slot)
            #expect(store.settings.volume == 0.2)
        } else {
            try store.saveClip(sampleClip("A"), for: slot)
        }
        #expect(!store.hasUnsavedChanges)
    }

    @Test func puttingAnUnsavedChangeBackLeavesNothingToLose() {
        var full = false
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                       legacySound: { nil }, writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        store.update { $0.volume = 0.5 }
        full = true
        store.update { $0.set(.builtin("system/Glass"), bucket: "codex", moment: .finished) }
        store.update { $0.volume = 0.8 }
        store.update { $0.set(nil, bucket: "codex", moment: .finished) }
        #expect(store.hasUnsavedChanges, "the volume still differs")
        store.update { $0.volume = 0.5 }
        #expect(!store.hasUnsavedChanges)
    }

    @Test(arguments: ["no file", "a damaged file"])
    func aLaunchThatCannotWriteHasNothingUnsaved(_ found: String) throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        if found == "a damaged file" { try Data("not json".utf8).write(to: file) }
        var writes = 0
        let store = SoundSettingsStore(file: file, legacySound: { true }, writeSettings: { _, _ in
            writes += 1
            throw CocoaError(.fileWriteOutOfSpace)
        })
        #expect(writes == 1)
        #expect(!store.hasUnsavedChanges)
        store.update { $0.volume = 0.3 }
        #expect(store.hasUnsavedChanges)
    }

    @Test func aViewHearsWhenOnlyTheFileCatchesUp() {
        final class Flag: @unchecked Sendable { var heard = false }
        let flag = Flag()
        var beforeWriting: () -> Void = {}
        var full = false
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                       legacySound: { nil }, writeSettings: { data, url in
            beforeWriting()
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        full = true
        store.update { $0.volume = 0.8 }
        full = false
        // Watching starts after the settings changed, so only what the file holds can move the answer.
        beforeWriting = { withObservationTracking { _ = store.hasUnsavedChanges } onChange: { flag.heard = true } }
        store.update { $0.volume = 0.4 }
        #expect(flag.heard)
        #expect(!store.hasUnsavedChanges)
    }

    @Test func aDeletionThatMetANewerFileAndCouldNotBeSavedIsUnsaved() throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let clip = sampleClip("A")
        var refuseWrite = false
        var changeTheFile: () -> Void = {}
        let store = SoundSettingsStore(file: file, legacySound: { nil }, removeSavedCopy: { url in
            try FileManager.default.removeItem(at: url)
            changeTheFile()
            refuseWrite = true
        }, writeSettings: { data, file in
            if refuseWrite { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: file, options: .atomic)
        })
        try Data("copy".utf8).write(to: store.clipsDir.appendingPathComponent(clip.file))
        store.update {
            $0.clips = [clip]
            $0.set(.clip(clip.id), bucket: "codex", moment: .finished)
        }
        let other = SoundSettingsStore(file: file, legacySound: { nil })
        changeTheFile = { other.update { $0.volume = 0.2 } }

        try store.deleteClip(#require(store.settings.clipDeletion(clip.id)))

        #expect(store.settings.clips.isEmpty)
        #expect(store.settings.volume == 0.2)
        #expect(store.hasUnsavedChanges)
    }

    @Test func updateThatChangesNothingDoesNotWrite() {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let store = SoundSettingsStore(file: file, legacySound: { nil })
        try? FileManager.default.removeItem(at: file)
        store.update { _ in }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        store.update { $0.enabled = false }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func clipsDirSitsBesideTheFileAndIsCreated() {
        let dir = soundTempDir()
        let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
        var isDir: ObjCBool = false
        #expect(store.clipsDir.lastPathComponent == "Sounds")
        #expect(FileManager.default.fileExists(atPath: store.clipsDir.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(store.clipsDir.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
    }

    @Test func deletingRejectsAStaleRequestBeforeRemovingAnyFiles() throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        var attempts = 0
        let store = SoundSettingsStore(file: file, legacySound: { nil }, removeSavedCopy: { _ in attempts += 1 })
        store.update { $0.clips = [sampleClip("A")] }
        let deletion = try #require(store.settings.clipDeletion("A"))
        store.update { $0.set(.clip("A"), bucket: "codex", moment: .finished) }
        #expect(throws: SavedClipDeletionError.changed) { try store.deleteClip(deletion) }
        #expect(attempts == 0)
        #expect(store.settings.choices["codex"]?["finished"] == .clip("A"))
    }

    @Test func failedRemovalReportsIfItsSettingsRollbackAlsoFails() throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let clip = sampleClip("A")
        let diskError = CocoaError(.fileWriteNoPermission)
        var refuseRemoval = true
        var refuseWrite = false
        let store = SoundSettingsStore(file: file, legacySound: { nil }, removeSavedCopy: { url in
            if refuseRemoval {
                refuseWrite = true
                throw diskError
            }
            try FileManager.default.removeItem(at: url)
        }, writeSettings: { data, file in
            if refuseWrite { throw diskError }
            try data.write(to: file, options: .atomic)
        })
        let copiedAudio = store.clipsDir.appendingPathComponent(clip.file)
        try Data("copy".utf8).write(to: copiedAudio)
        store.update {
            $0.clips = [clip]
            $0.set(.clip(clip.id), bucket: "codex", moment: .finished)
        }
        let previous = store.settings
        let deletion = try #require(previous.clipDeletion(clip.id))

        #expect(throws: SavedClipDeletionError.restoreFailed) { try store.deleteClip(deletion) }
        #expect(store.settings == previous)
        #expect(try Data(contentsOf: copiedAudio) == Data("copy".utf8))

        refuseRemoval = false
        refuseWrite = false
        try store.deleteClip(deletion)
        let reloaded = SoundSettingsStore(file: file, legacySound: { nil }).settings
        #expect(reloaded == store.settings)
        #expect(reloaded.clips.isEmpty)
        #expect(reloaded.choices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: copiedAudio.path))
    }

    @Test(arguments: [true, false])
    func recoveryFinalizesThePendingDeletionOnReload(removed: Bool) throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let clip = sampleClip("A")
        var refuseWrite = false
        let store = SoundSettingsStore(file: file, legacySound: { nil }, removeSavedCopy: { url in
            refuseWrite = true
            guard removed else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }, writeSettings: { data, file in
            if refuseWrite { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: file, options: .atomic)
        })
        let copy = store.clipsDir.appendingPathComponent(clip.file)
        try Data("copy".utf8).write(to: copy)
        store.update {
            $0.clips = [clip]
            $0.set(.clip(clip.id), bucket: "codex", moment: .finished)
            $0.set(.builtin("system/Glass"), bucket: "claude", moment: .attention)
        }

        let deletion = try #require(store.settings.clipDeletion(clip.id))
        if removed {
            try store.deleteClip(deletion)
        } else {
            #expect(throws: SavedClipDeletionError.restoreFailed) { try store.deleteClip(deletion) }
        }

        #expect(!store.hasUnsavedChanges, "the pending record on disk carries the deletion, so no choice is lost")
        let stuck = SoundSettingsStore(file: file, legacySound: { nil },
                                       writeSettings: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        #expect(!stuck.hasUnsavedChanges, "the next launch finishes the same way")
        let reloaded = SoundSettingsStore(file: file, legacySound: { nil }).settings
        #expect(reloaded == store.settings)
        #expect(reloaded.clips == (removed ? [] : [clip]))
        #expect(reloaded.choices["codex"]?["finished"] == (removed ? nil : .clip(clip.id)))
        #expect(reloaded.choices["claude"]?["attention"] == .builtin("system/Glass"))
        #expect(FileManager.default.fileExists(atPath: copy.path) == !removed)

        if removed {
            try Data("restored copy".utf8).write(to: copy)
        } else {
            try FileManager.default.removeItem(at: copy)
        }
        #expect(SoundSettingsStore(file: file, legacySound: { nil }).settings == reloaded)
    }

    @Test(arguments: ["../outside.m4a", "subfolder", "duplicate.m4a"])
    func deletingRefusesUnsafeOrSharedFileNames(name: String) throws {
        let dir = soundTempDir()
        let fm = FileManager.default
        let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
        let outside = dir.appendingPathComponent("outside.m4a")
        let subfolder = store.clipsDir.appendingPathComponent("subfolder", isDirectory: true)
        let shared = store.clipsDir.appendingPathComponent("duplicate.m4a")
        try Data("original".utf8).write(to: outside)
        try fm.createDirectory(at: subfolder, withIntermediateDirectories: false)
        try Data("other clip".utf8).write(to: shared)
        store.update {
            var target = sampleClip("A")
            target.file = name
            var other = sampleClip("B")
            other.file = shared.lastPathComponent
            $0.clips = [target, other]
            $0.set(.clip("A"), bucket: "codex", moment: .finished)
            $0.set(.clip("B"), bucket: "claude", moment: .attention)
        }
        let before = store.settings
        let deletion = try #require(before.clipDeletion("A"))
        #expect(throws: SavedClipDeletionError.removeFailed) { try store.deleteClip(deletion) }
        #expect(store.settings == before)
        #expect(try Data(contentsOf: outside) == Data("original".utf8))
        #expect(fm.fileExists(atPath: subfolder.path))
        #expect(try Data(contentsOf: shared) == Data("other clip".utf8))
    }

    @Test func rejectingDeletionDoesNotOverwriteAReplacementCopy() throws {
        let file = soundTempDir().appendingPathComponent("sound-settings.json")
        let clip = sampleClip("A")
        let replacement = Data("replacement copy".utf8)
        var addAssignment: () -> Void = {}
        let store = SoundSettingsStore(file: file, legacySound: { nil }, removeSavedCopy: { url in
            try FileManager.default.removeItem(at: url)
            try replacement.write(to: url)
            addAssignment()
        })
        let copy = store.clipsDir.appendingPathComponent(clip.file)
        try Data("old copy".utf8).write(to: copy)
        store.update { $0.clips = [clip] }
        let otherStore = SoundSettingsStore(file: file, legacySound: { nil })
        addAssignment = { otherStore.update { $0.set(.clip(clip.id), bucket: "codex", moment: .finished) } }
        let deletion = try #require(store.settings.clipDeletion(clip.id))

        #expect(throws: SavedClipDeletionError.changed) { try store.deleteClip(deletion) }
        #expect(try Data(contentsOf: copy) == replacement)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.clipsDir.path) == [clip.file])
        #expect(SoundSettingsStore(file: file, legacySound: { nil }).settings == otherStore.settings)
    }

    @Test func deletingCannotFollowASymlinkedSoundsFolder() throws {
        let dir = soundTempDir()
        let sourceDir = soundTempDir()
        let fm = FileManager.default
        let clip = sampleClip("A")
        let source = sourceDir.appendingPathComponent(clip.file)
        try Data("original".utf8).write(to: source)
        let link = dir.appendingPathComponent("Sounds")
        try fm.createSymbolicLink(at: link, withDestinationURL: sourceDir)
        let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
        store.update { $0.clips = [clip] }
        let deletion = try #require(store.settings.clipDeletion("A"))
        #expect(throws: SavedClipDeletionError.removeFailed) { try store.deleteClip(deletion) }
        #expect(store.settings.clips == [clip])
        #expect(try Data(contentsOf: source) == Data("original".utf8))
    }

    @Test func defaultFileLivesUnderSupport() {
        _ = TestEnv.support
        let store = SoundSettingsStore(legacySound: { nil })
        #expect(FileManager.default.fileExists(atPath: Paths.support.appendingPathComponent("sound-settings.json").path))
        #expect(store.clipsDir.deletingLastPathComponent().standardizedFileURL == Paths.support.standardizedFileURL)
    }
}

@Suite struct SoundSettingsBadFileTests {
    private func load(_ contents: Data) throws -> (SoundSettingsStore, URL, URL) {
        let dir = soundTempDir()
        let file = dir.appendingPathComponent("sound-settings.json")
        try contents.write(to: file)
        return (SoundSettingsStore(file: file, legacySound: { nil }), file, dir)
    }

    @Test(arguments: [
        "not json at all {{{",
        "",
        #"{"version": 2, "enabled": false, "volume": 0.9}"#,
        "[1,2,3]",
    ])
    func unusableFileIsRenamedNotDeleted(text: String) throws {
        let (store, file, dir) = try load(Data(text.utf8))
        #expect(store.settings == SoundSettings.initial(legacySound: nil))
        let moved = unreadable(in: dir)
        #expect(moved.count == 1)
        #expect(try Data(contentsOf: #require(moved.first)) == Data(text.utf8))
        // A fresh, valid file replaces it.
        #expect(try json(file)["version"] as? Int == 1)
    }

    @Test func unknownChoiceKindReadsAsNotSet() throws {
        let text = #"""
        {"version":1,"choices":{"claude":{"error":{"kind":"hologram","id":"x"},
                                          "finished":{"kind":"builtin","id":"system/Hero"}},
                                "codex":{"attention":{"kind":"clip"}, "bogus":{"kind":"none"}}}}
        """#
        let (store, _, dir) = try load(Data(text.utf8))
        let s = store.settings
        #expect(s.choice(bucket: "claude", moment: .error) == SoundDefaults.choice(bucket: "claude", moment: .error))
        #expect(s.choices["claude"]?["error"] == nil)
        #expect(s.choice(bucket: "claude", moment: .finished) == .builtin("system/Hero"))
        #expect(s.choices["codex"] == nil)                       // missing id and unknown moment dropped
        #expect(unreadable(in: dir).isEmpty)                     // the file itself was fine
    }

    @Test func missingKeysTakeTheirDefaults() throws {
        let (store, _, _) = try load(Data("{}".utf8))
        #expect(store.settings == SoundSettings())
        #expect(store.settings.enabled && store.settings.volume == 0.35 && store.settings.clips.isEmpty)
    }

    @Test func unknownKeysAndBadClipsAreIgnored() throws {
        let text = #"""
        {"version":1,"future":{"x":1},"volume":7,
         "clips":[{"id":"A","name":"n","file":"A.m4a","duration":1,"created":5,"origin":{"kind":"file"}},
                  {"id":"B"}]}
        """#
        let (store, _, dir) = try load(Data(text.utf8))
        #expect(store.settings.clips.map(\.id) == ["A"])
        #expect(store.settings.volume == 1)                      // clamped
        #expect(unreadable(in: dir).isEmpty)
    }

    @Test func clipFilesAreNeverTouched() throws {
        let (store, _, _) = try load(Data("garbage".utf8))
        let clip = store.clipsDir.appendingPathComponent("A.m4a")
        try Data([1, 2, 3]).write(to: clip)
        let file = store.clipsDir.deletingLastPathComponent().appendingPathComponent("sound-settings.json")
        try Data("garbage".utf8).write(to: file)
        _ = SoundSettingsStore(file: file, legacySound: { nil })
        #expect(FileManager.default.fileExists(atPath: clip.path))
    }
}

@Suite struct SettingsTypesTests {
    private static let slot = SoundSlot(bucket: "codex", moment: .finished)

    static let rows: [SettingsAction] = [
        .choose(.none), .choose(.builtin("system/Hero")), .clipTone("system/Hero"), .chooseFile,
        .deleteClip("A"), .libraryPlaylists, .libraryPlaylist("P"), .librarySong("S"), .libraryAction("x"),
        .searchResult(0),
    ]
    static let controls: [SettingsAction] = [
        .open, .back, .toggleEnabled, .resetSlot(slot),
        .tab(.builtin), .tab(.library("music")), .librarySongs,
        .submitSearch, .openStore("u"), .playDraft, .saveDraft,
    ]

    @Test(arguments: rows) func listRowsAreInList(a: SettingsAction) { #expect(a.inList) }
    @Test(arguments: controls) func controlsAreNot(a: SettingsAction) { #expect(!a.inList) }

    @Test func actionsAndRoutesCompareAndHash() {
        let slot = Self.slot
        #expect(Set(Self.rows + Self.controls).count == Self.rows.count + Self.controls.count)
        #expect(SettingsRoute.picker(slot) == .picker(SoundSlot(bucket: "codex", moment: .finished)))
        #expect(SettingsRoute.picker(slot) != .clip(slot))
        #expect(PickerTab.library("a") != .library("b"))
    }

    @Test func soundsAndItsPickerHaveOneFixedHeight() {
        #expect(SettingsLayout.height(for: .main) == 488)
        #expect(SettingsLayout.height(for: .picker(Self.slot)) == 488)
    }
}

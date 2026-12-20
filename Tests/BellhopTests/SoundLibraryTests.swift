import AVFoundation
import Foundation
import Testing
@testable import Bellhop

/// Makes `names` (relative paths, with extensions) as empty files under a fresh temp dir.
func soundToneRoot(_ names: [String]) -> URL {
    let dir = soundTempDir("tones")
    for name in names {
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data())
    }
    return dir
}

private func root(_ key: String, _ title: String, _ url: URL) -> ToneRoot {
    ToneRoot(key: key, title: title, url: url)
}

@Suite struct SoundLibraryEnumerationTests {
    @Test func walksNestedFoldersAndSortsByGroupThenName() {
        let dir = soundToneRoot(["zed.caf", "Alpha.aiff", "Modern/b-two.m4r", "Classic/Bell.caf",
                                "Classic/apple.caf", "Classic/Deep/Gong.wav"])
        let lib = SoundLibrary(roots: [root("alert", "Alert tones", dir)])
        let tones = lib.sections[0].tones
        #expect(tones.map(\.id) == ["alert/Alpha", "alert/zed", "alert/Classic/apple", "alert/Classic/Bell",
                                    "alert/Classic/Deep/Gong", "alert/Modern/b-two"])
        #expect(tones.map(\.group) == ["", "", "Classic", "Classic", "Classic", "Modern"])
        #expect(tones.last?.name == "b two")
        #expect(tones.first?.url.lastPathComponent == "Alpha.aiff")
    }

    @Test(arguments: ["aiff", "aif", "caf", "m4r", "m4a", "wav", "WAV"])
    func acceptsEveryExtension(ext: String) {
        let dir = soundToneRoot(["Sound.\(ext)"])
        let lib = SoundLibrary(roots: [root("system", "Classic", dir)])
        #expect(lib.sections.first?.tones.map(\.id) == ["system/Sound"])
    }

    @Test(arguments: ["notes.txt", "Sound.mp3", "README", ".hidden.aiff", ".git/x.aiff"])
    func ignoresOtherFiles(name: String) {
        let dir = soundToneRoot([name])
        #expect(SoundLibrary(roots: [root("system", "Classic", dir)]).sections.isEmpty)
    }

    @Test func missingAndEmptyRootsAreAbsent() {
        let empty = soundToneRoot([])
        let full = soundToneRoot(["A.aiff"])
        let missing = TestEnv.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)")
        let file = soundToneRoot(["f.aiff"]).appendingPathComponent("f.aiff")   // a file, not a folder
        let lib = SoundLibrary(roots: [root("a", "A", missing), root("b", "B", empty),
                                       root("c", "C", full), root("d", "D", file)])
        #expect(lib.sections.map(\.root.key) == ["c"])
    }

    @Test func idsAreStableAcrossLoadsAndLookUp() {
        let dir = soundToneRoot(["Classic/Bell.caf", "Hero.aiff"])
        let a = SoundLibrary(roots: [root("alert", "Alert tones", dir)])
        let b = SoundLibrary(roots: [root("alert", "Alert tones", dir)])
        #expect(a.sections[0].tones == b.sections[0].tones)
        #expect(a.tone("alert/Classic/Bell")?.name == "Bell")
        #expect(a.tone("alert/Hero")?.url.lastPathComponent == "Hero.aiff")
        #expect(a.tone("alert/Nope") == nil)
        #expect(a.tone("ring/Hero") == nil)
    }

    @Test func idSurvivesAChangedExtensionAndAMovedRoot() {
        let one = soundToneRoot(["Hero.aiff"])
        let two = soundToneRoot(["Hero.caf"])
        let a = SoundLibrary(roots: [root("system", "Classic", one)])
        let b = SoundLibrary(roots: [root("system", "Classic", two)])
        #expect(a.tone("system/Hero")?.url != b.tone("system/Hero")?.url)
        #expect(b.tone("system/Hero")?.url.pathExtension == "caf")
    }

    @Test func sameStemWithTwoExtensionsListsOnce() {
        let dir = soundToneRoot(["Hero.aiff", "Hero.caf"])
        #expect(SoundLibrary(roots: [root("system", "Classic", dir)]).sections[0].tones.count == 1)
    }

    @Test(arguments: [
        ("Glass", "Glass"),
        ("Arpeggio-EncoreInfinitum", "Arpeggio"),
        ("Text-Message-Acknowledgement-HaHa", "Text Message Acknowledgement HaHa"),
        ("Night-Owl-EncoreInfinitum", "Night Owl"),
        ("", ""),
    ])
    func displayName(stem: String, expected: String) {
        #expect(SoundLibrary.displayName(stem: stem) == expected)
    }

    @Test func systemRootsHaveStableKeysAndTitles() {
        #expect(SoundLibrary.systemRoots.map(\.key) == ["system", "alert", "ring"])
        #expect(SoundLibrary.systemRoots.map(\.title) == ["Classic", "Alert tones", "Ringtones"])
        #expect(SoundLibrary.systemRoots[0].url.path == "/System/Library/Sounds")
    }

    @Test(arguments: SoundLibrary.systemRoots.map(\.key))
    func everyRealToneOpens(key: String) throws {
        let root = try #require(SoundLibrary.systemRoots.first { $0.key == key })
        guard FileManager.default.fileExists(atPath: root.url.path) else { return }   // root absent: skip
        let lib = SoundLibrary(roots: [root])
        for tone in lib.sections.flatMap(\.tones) {
            #expect(SoundPlayer.prepare(tone.url), "\(tone.id) does not open")
        }
    }

    @Test func realSystemSoundsHoldEveryDefault() throws {
        guard FileManager.default.fileExists(atPath: "/System/Library/Sounds") else { return }
        let lib = SoundLibrary(roots: [SoundLibrary.systemRoots[0]])
        for bucket in SoundAgent.buckets() {
            for moment in SoundMoment.allCases {
                guard case .builtin(let id) = SoundDefaults.choice(bucket: bucket, moment: moment) else { continue }
                #expect(lib.tone(id) != nil, "\(id) missing")
            }
        }
    }
}

@Suite struct SoundResolverTests {
    private let clipsDir = URL(fileURLWithPath: "/clips", isDirectory: true)

    private func library() -> (SoundLibrary, URL) {
        let dir = soundToneRoot(["Glass.aiff", "Tink.aiff", "Zed.aiff", "Hero.aiff"])
        return (SoundLibrary(roots: [root("system", "Classic", dir)]), dir)
    }

    private func settings(clip: Bool = true) -> SoundSettings {
        var s = SoundSettings()
        if clip {
            s.clips = [ClipMeta(id: "C1", name: "c", file: "C1.m4a", duration: 1, created: Date(),
                                origin: ClipOrigin(kind: .file))]
        }
        return s
    }

    private func resolve(_ lib: SoundLibrary, _ s: SoundSettings, bucket: String = "claude",
                         moment: SoundMoment = .attention, exists: @escaping (URL) -> Bool = { _ in true }) -> URL? {
        SoundResolver.resolve(bucket: bucket, moment: moment, settings: s, library: lib, clipsDir: clipsDir, exists: exists)
    }

    @Test func noneIsSilenceEvenWhenTonesExist() {
        let (lib, _) = library()
        var s = settings()
        s.set(SoundChoice.none, bucket: "claude", moment: .attention)
        #expect(resolve(lib, s) == nil)
        #expect(SoundResolver.url(for: .none, settings: s, library: lib, clipsDir: clipsDir, exists: { _ in true }) == nil)
    }

    @Test func aPresentBuiltInResolves() {
        let (lib, _) = library()
        var s = settings()
        s.set(.builtin("system/Hero"), bucket: "claude", moment: .attention)
        #expect(resolve(lib, s)?.lastPathComponent == "Hero.aiff")
        #expect(SoundResolver.url(for: .builtin("system/Hero"), settings: s, library: lib, clipsDir: clipsDir,
                                  exists: { _ in true })?.lastPathComponent == "Hero.aiff")
    }

    @Test func noExplicitChoiceUsesTheDefault() {
        let (lib, _) = library()
        #expect(resolve(lib, settings())?.lastPathComponent == "Glass.aiff")
        #expect(resolve(lib, settings(), moment: .finished)?.lastPathComponent == "Tink.aiff")
    }

    @Test func aMissingBuiltInFallsToTheDefault() {
        let (lib, _) = library()
        var s = settings()
        s.set(.builtin("alert/Gone"), bucket: "claude", moment: .attention)
        #expect(resolve(lib, s)?.lastPathComponent == "Glass.aiff")
        #expect(SoundResolver.isMissing(.builtin("alert/Gone"), settings: s, library: lib, clipsDir: clipsDir, exists: { _ in true }))
        #expect(!SoundResolver.isMissing(.builtin("system/Hero"), settings: s, library: lib, clipsDir: clipsDir, exists: { _ in true }))
        #expect(!SoundResolver.isMissing(.none, settings: s, library: lib, clipsDir: clipsDir, exists: { _ in true }))
    }

    @Test func aMissingDefaultFallsToTheFirstTone() {
        let (lib, _) = library()     // codex's default, Ping, is not in this library
        var s = settings()
        s.set(.builtin("alert/Gone"), bucket: "codex", moment: .attention)
        #expect(resolve(lib, s, bucket: "codex")?.lastPathComponent == "Glass.aiff")   // first by name
        #expect(resolve(lib, settings(), bucket: "codex")?.lastPathComponent == "Glass.aiff")
    }

    @Test func noTonesGivesNil() {
        let lib = SoundLibrary(roots: [])
        var s = settings()
        s.set(.builtin("system/Hero"), bucket: "claude", moment: .attention)
        #expect(resolve(lib, s) == nil)
    }

    @Test func aTonesFileThatVanishedIsTreatedAsMissing() {
        let (lib, dir) = library()
        var s = settings()
        s.set(.builtin("system/Hero"), bucket: "claude", moment: .attention)
        let url = resolve(lib, s, exists: { !$0.path.hasSuffix("Hero.aiff") })
        #expect(url?.lastPathComponent == "Glass.aiff")
        #expect(url?.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
    }

    @Test func aClipWithFileAndMetadataResolves() {
        let (lib, _) = library()
        var s = settings()
        s.set(.clip("C1"), bucket: "claude", moment: .attention)
        #expect(resolve(lib, s) == clipsDir.appendingPathComponent("C1.m4a"))
    }

    @Test func aClipWhoseFileWasDeletedFallsToTheDefault() {
        let (lib, _) = library()
        var s = settings()
        s.set(.clip("C1"), bucket: "claude", moment: .attention)
        #expect(resolve(lib, s, exists: { $0.pathExtension != "m4a" })?.lastPathComponent == "Glass.aiff")
        #expect(SoundResolver.isMissing(.clip("C1"), settings: s, library: lib, clipsDir: clipsDir,
                                        exists: { $0.pathExtension != "m4a" }))
    }

    @Test func aClipIdWithNoMetadataFallsToTheDefault() {
        let (lib, _) = library()
        var s = settings(clip: false)
        s.set(.clip("C1"), bucket: "claude", moment: .attention)
        #expect(resolve(lib, s)?.lastPathComponent == "Glass.aiff")
    }

    @Test(arguments: ["../escape.m4a", "a/b.m4a", "", ".."])
    func aClipFileNameThatClimbsOutIsMissing(file: String) {
        let (lib, _) = library()
        var s = settings()
        s.clips[0].file = file
        s.set(.clip("C1"), bucket: "claude", moment: .attention)
        #expect(SoundResolver.url(for: .clip("C1"), settings: s, library: lib, clipsDir: clipsDir, exists: { _ in true }) == nil)
        #expect(resolve(lib, s)?.lastPathComponent == "Glass.aiff")
    }

    // MARK: A bucket without sounds of its own starts from Other agents

    private func sharedLibrary() -> SoundLibrary {
        let dir = soundToneRoot(["Glass.aiff", "Submarine.aiff", "Bottle.aiff", "Funk.aiff", "Hero.aiff"])
        return SoundLibrary(roots: [root("system", "Classic", dir)])
    }

    @Test func anAntigravityEventPlaysOthersSavedClipUntilItHasAChoiceOfItsOwn() {
        let lib = sharedLibrary()
        var s = settings()
        #expect(resolve(lib, s, bucket: "agy", moment: .finished)?.lastPathComponent == "Bottle.aiff", "nothing saved")
        s.set(.clip("C1"), bucket: "other", moment: .finished)
        #expect(resolve(lib, s, bucket: "agy", moment: .finished) == clipsDir.appendingPathComponent("C1.m4a"))
        #expect(resolve(lib, s, bucket: "other", moment: .finished) == clipsDir.appendingPathComponent("C1.m4a"))
        s.set(.builtin("system/Hero"), bucket: "agy", moment: .finished)
        #expect(resolve(lib, s, bucket: "agy", moment: .finished)?.lastPathComponent == "Hero.aiff", "its own choice wins")
        #expect(resolve(lib, s, bucket: "other", moment: .finished) == clipsDir.appendingPathComponent("C1.m4a"))
    }

    @Test(arguments: ["claude", "codex"])
    func claudeAndCodexIgnoreOthersSavedChoice(bucket: String) {
        let lib = SoundLibrary(roots: [root("system", "Classic",
            soundToneRoot(["Glass.aiff", "Tink.aiff", "Basso.aiff", "Ping.aiff", "Pop.aiff", "Sosumi.aiff", "Hero.aiff"]))])
        var s = settings()
        let before = resolve(lib, s, bucket: bucket, moment: .finished)
        for moment in SoundMoment.allCases { s.set(.builtin("system/Hero"), bucket: "other", moment: moment) }
        #expect(resolve(lib, s, bucket: bucket, moment: .finished) == before)
        #expect(before?.lastPathComponent != "Hero.aiff")
    }

    @Test func aMissingInheritedClipFallsToTheSharedDefault() {
        let lib = sharedLibrary()
        var s = settings()
        s.set(.clip("C1"), bucket: "other", moment: .finished)
        let url = resolve(lib, s, bucket: "agy", moment: .finished, exists: { $0.pathExtension != "m4a" })
        #expect(url?.lastPathComponent == "Bottle.aiff")
        #expect(SoundResolver.isMissing(s.defaultChoice(bucket: "agy", moment: .finished), settings: s, library: lib,
                                        clipsDir: clipsDir, exists: { $0.pathExtension != "m4a" }))
    }

    @Test func aMissingOwnClipFallsToWhatOtherAgentsPlays() {
        let lib = sharedLibrary()
        var s = settings()
        s.set(.builtin("system/Hero"), bucket: "other", moment: .finished)
        s.set(.clip("C1"), bucket: "agy", moment: .finished)
        let url = resolve(lib, s, bucket: "agy", moment: .finished, exists: { $0.pathExtension != "m4a" })
        #expect(url?.lastPathComponent == "Hero.aiff")
    }

    @Test func resolutionNeverRewritesSettings() {
        let (lib, _) = library()
        var s = settings()
        s.set(.builtin("alert/Gone"), bucket: "claude", moment: .attention)
        let before = s
        _ = resolve(lib, s)
        #expect(s == before)
    }
}

import BellhopSupport
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// MARK: - Fakes: no audio, no network, no panel, no real library

private final class FakePlayer: SoundPreviewing {
    enum Call: Equatable {
        case choice(SoundChoice, SoundMoment)
        case file(URL, ClipSpec, SoundMoment)
        case stop
    }
    var calls: [Call] = []
    var previews: [Call] { calls.filter { $0 != .stop } }
    var checks: [SoundSlot] = []
    var checkResult: SoundCheckResult?

    func checkSound(_ slot: SoundSlot) -> SoundCheckResult? {
        checks.append(slot)
        return checkResult
    }
    func preview(_ c: SoundChoice, as moment: SoundMoment) { calls.append(.choice(c, moment)) }
    var canPreview = true
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool {
        calls.append(.file(file, spec, moment))
        return canPreview
    }
    func stopPreview() { calls.append(.stop) }
}

private struct LibraryBoom: Error {}

private final class FakeLibrary: SongLibrary {
    let id = "fake"
    let title = "Fake Music"
    var access: LibraryAccess = .ready(nil)
    var lists: [LibraryPlaylist] = []
    var pages: [String: LibraryPage] = [:]            // "<playlist or ->/<cursor or ->"
    var songsError: Error?
    var accessCalls = 0
    var songCalls: [String] = []
    var performed: [(LibraryAction, String?)] = []

    func access() async -> LibraryAccess { accessCalls += 1; return access }
    func perform(_ action: LibraryAction, text: String?) async { performed.append((action, text)) }
    func playlists() async throws -> [LibraryPlaylist] { lists }
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage {
        let key = "\(playlist ?? "-")/\(cursor ?? "-")"
        songCalls.append(key)
        if let songsError { throw songsError }
        return pages[key] ?? LibraryPage(songs: [], next: nil)
    }
}

/// Stands in for `ClipMaker` and `Waveform`: answers by file name, writes a stub on export.
private final class FakeWork {
    var inspect: [String: Result<TimeInterval, ClipError>] = [:]
    var inspectFallback: Result<TimeInterval, ClipError>?    // for names not listed (downloads are uuids)
    var duration = 30.0
    var exportError: Error?
    var waveformFails = false
    var beforeWaveform: ((URL) async -> Void)?
    var inspected: [URL] = []
    var exports: [(source: URL, spec: ClipSpec, dest: URL)] = []
    var lengths: [String: TimeInterval] = [:]

    var clipWork: ClipWork {
        ClipWork(
            inspect: { [self] url in
                inspected.append(url)
                return inspect[url.lastPathComponent] ?? inspectFallback ?? .success(duration)
            },
            export: { [self] source, spec, dest in
                if let exportError { throw exportError }
                exports.append((source, spec, dest))
                try Data("clip".utf8).write(to: dest)
                return spec.length
            },
            waveform: { [self] url in
                await beforeWaveform?(url)
                if waveformFails { throw ClipError.unreadable }
                return Waveform(duration: duration, peaks: [Float](repeating: 0.5, count: Int(duration) * Waveform.rate))
            },
            length: { [self] url in lengths[url.lastPathComponent] })
    }
}

private final class Net {
    var body = Data(PreviewFixtures.threeSongs.utf8)
    var status = 200
    var audio = Data([1, 2, 3, 4])
    var offline = false
}

private final class EffectLog {
    var list: [SettingsEffect] = []
    func count(_ e: SettingsEffect) -> Int { list.filter { $0 == e }.count }
}

private let codexFinished = SoundSlot(bucket: "codex", moment: .finished)
private let claudeAttention = SoundSlot(bucket: "claude", moment: .attention)

/// A model wired to fakes, in throwaway folders.
private final class Rig {
    let model: SettingsModel
    let player = FakePlayer()
    let library = FakeLibrary()
    let work = FakeWork()
    let net = Net()
    let fetch: FakeFetch
    let effects = EffectLog()
    let dir: URL
    var store: SoundSettingsStore { model.store }
    var previews: URL { dir.appendingPathComponent("previews") }

    init(removeSavedCopy: ((URL) throws -> Void)? = nil, writeSettings: ((Data, URL) throws -> Void)? = nil,
         beforeFetch: ((URLRequest) async -> Void)? = nil) {
        let dir = soundTempDir("settings-model")
        self.dir = dir
        let net = self.net
        fetch = FakeFetch { r in
            if net.offline { throw URLError(.notConnectedToInternet) }
            return r.url?.host == "itunes.apple.com" ? (net.body, net.status) : (net.audio, 200)
        }
        let system = soundToneRoot(["Basso.aiff", "Bottle.aiff", "Funk.aiff", "Glass.aiff", "Ping.aiff", "Pop.aiff",
                                    "Sosumi.aiff", "Submarine.aiff", "Tink.aiff"])
        let ring = soundToneRoot(["Night-Owl.m4r"])
        let tones = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: system),
                                         ToneRoot(key: "ring", title: "Ringtones", url: ring)])
        let settingsFile = dir.appendingPathComponent("sound-settings.json")
        let store = SoundSettingsStore(file: settingsFile, legacySound: { nil },
                                       removeSavedCopy: removeSavedCopy, writeSettings: writeSettings)
        let log = effects
        let transport = self.fetch.fetch
        let search = MusicPreviewSearch { request in
            await beforeFetch?(request)
            return try await transport(request)
        }
        var n = 0
        model = SettingsModel(
            store: store, tones: tones, player: player, search: search, libraries: [library],
            clips: work.clipWork, previewsDir: dir.appendingPathComponent("previews"),
            makeID: { n += 1; return "clip-\(n)" }, now: { Date(timeIntervalSince1970: 786_000_000) },
            effect: { log.list.append($0) })
    }

    /// Settings open on the picker of `slot`, with the setup effects forgotten.
    func openPicker(_ slot: SoundSlot = codexFinished) {
        model.perform(.open)
        model.perform(.editSlot(slot))
        effects.list.removeAll()
        player.calls.removeAll()
    }

    func openSavedClips() {
        openPicker()
        model.perform(.tab(.files))
    }

    func settle() async { await model.settled() }

    var searchRequests: [URLRequest] { fetch.requests.filter { $0.url?.host == "itunes.apple.com" } }

    /// A clip file in the store's Sounds folder, registered in the settings.
    @discardableResult
    func addClip(_ id: String, origin: ClipOrigin = ClipOrigin(kind: .file, name: "a.wav"), file: String? = nil,
                 onDisk: Bool = true) throws -> URL {
        let name = file ?? "\(id).m4a"
        let url = store.clipsDir.appendingPathComponent(name)
        if onDisk { try Data("x".utf8).write(to: url) }
        store.update {
            $0.clips.append(ClipMeta(id: id, name: "Clip \(id)", file: name, duration: 1.5,
                                     created: Date(timeIntervalSince1970: 0), origin: origin))
        }
        return url
    }

    func song(_ title: String = "Come Together", _ artist: String = "The Beatles", local: URL? = nil) -> LibrarySong {
        LibrarySong(id: "song-\(title)", title: title, artist: artist, album: nil, durationMs: nil, isrc: nil, fileURL: local)
    }

    /// The library tab, opened and loaded, with `songs` as its first page.
    func openLibrary(songs: [LibrarySong]) async {
        library.pages["-/-"] = LibraryPage(songs: songs, next: nil)
        openPicker()
        model.perform(.tab(.library("fake")))
        await settle()
        effects.list.removeAll()
        player.calls.removeAll()
    }
}

// MARK: - Navigation

@Suite struct SettingsNavigationTests {
    @Test func openShowsTheRootAndEmitsSetOpenOnce() {
        let rig = Rig()
        rig.model.perform(.open)
        #expect(rig.model.route == .root)
        #expect(rig.model.isShown)
        #expect(rig.effects.list == [.setOpen(true), .refreshHookStatus])
        rig.model.perform(.open)
        #expect(rig.effects.list == [.setOpen(true), .refreshHookStatus])
    }

    @Test func editSlotThenBackAtEachLevel() {
        let rig = Rig()
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.model.perform(.editSlot(codexFinished))
        #expect(rig.model.route == .picker(codexFinished))
        rig.model.perform(.back)
        #expect(rig.model.route == .main)
        rig.model.perform(.back)
        #expect(rig.model.route == .root)
        #expect(rig.effects.list == [.setOpen(true), .refreshHookStatus])
        rig.model.perform(.back)
        #expect(rig.model.route == nil)
        #expect(!rig.model.isShown)
        #expect(rig.effects.list == [.setOpen(true), .refreshHookStatus, .setOpen(false)])
    }

    @Test func backWithNothingOpenDoesNothing() {
        let rig = Rig()
        rig.model.perform(.back)
        #expect(rig.model.route == nil)
        #expect(rig.effects.list.isEmpty)
    }

    @Test func openingAfterACloseClearsPickerNavigationAndFocus() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setQuery("glass")
        rig.model.islandClosed()
        #expect(!rig.model.isShown)
        rig.model.perform(.open)
        #expect(rig.model.route == .root && rig.model.isShown)
        #expect(rig.model.query.isEmpty && rig.model.keyFocus == nil && rig.model.reveal == nil)
        #expect(rig.model.direction.forward && !rig.model.shrinking)
        #expect(rig.effects.list.suffix(2) == [.setOpen(true), .refreshHookStatus])
    }

    @Test func routeChangeClearsTheField() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setQuery("glass")
        rig.model.perform(.back)
        #expect(rig.model.query.isEmpty)
        rig.model.perform(.editSlot(claudeAttention))
        #expect(rig.model.query.isEmpty)
        #expect(rig.model.tab == .builtin)
    }

    @Test func tabsListsEveryRegisteredLibrary() {
        let rig = Rig()
        #expect(rig.model.tabs.map(\.title) == ["Built-in", "My files", "Fake Music", "Search"])
        #expect(rig.model.tabs.map(\.tab) == [.builtin, .files, .library("fake"), .search])
    }

    @Test func toggleEnabledPersists() {
        let rig = Rig()
        rig.model.perform(.toggleEnabled)
        #expect(!rig.store.settings.enabled)
        rig.model.perform(.toggleEnabled)
        #expect(rig.store.settings.enabled)
    }

    @Test func theStatusLineIsEmptyOnEveryRouteAndTabUntilThereIsANotice() {
        let rig = Rig()
        rig.model.perform(.open)
        #expect(rig.model.status == SettingsStatus(text: "", isError: false))
        rig.model.perform(.editSlot(codexFinished))
        for tab in [PickerTab.builtin, .files, .library("fake"), .search] {
            rig.model.perform(.tab(tab))
            #expect(rig.model.status.text.isEmpty, "\(tab)")
        }
    }

    @Test func aNoticeIsTheStatusLineAndNavigationClearsIt() async {
        let rig = Rig()
        rig.net.offline = true
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.model.status == SettingsStatus(text: SettingsRows.message(for: PreviewError.offline), isError: true))
        rig.model.perform(.tab(.builtin))
        #expect(rig.model.status.text.isEmpty)
    }

    @Test func aSoundChangeThatCannotBeSavedIsSaidOnItsPagesUntilASaveSucceeds() {
        var full = false
        let rig = Rig(writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        let notSaved = SettingsStatus(text: "Sound changes aren’t saved and will be lost when you quit. Change any sound to retry.",
                                      isError: true)
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.model.perform(.toggleEnabled)
        #expect(rig.model.status.text.isEmpty, "a save that works says nothing")

        full = true
        rig.model.perform(.toggleEnabled)
        #expect(rig.store.settings.enabled, "applied all the same")
        #expect(rig.model.status == notSaved)
        rig.model.perform(.toggleEnabled)
        #expect(rig.model.status.text.isEmpty, "put back, there is nothing to lose")
        rig.model.perform(.toggleEnabled)
        #expect(rig.model.status == notSaved)
        rig.model.dragVolume(.began, 0.6)
        rig.model.dragVolume(.ended, 0.6)
        #expect(rig.store.settings.volume == 0.6)
        #expect(rig.model.status == notSaved)
        rig.model.perform(.editSlot(codexFinished))
        #expect(rig.model.status == notSaved)
        rig.model.perform(.back)
        rig.model.perform(.back)
        #expect(rig.model.route == .root)
        #expect(rig.model.status.text.isEmpty, "only the sound pages say it")

        full = false
        rig.model.perform(.openPage(.sounds))
        #expect(rig.model.status == notSaved)
        rig.model.perform(.toggleEnabled)
        #expect(rig.model.status.text.isEmpty)
    }

    @Test func aPickThatCannotBeSavedIsSaidOnThePicker() {
        var full = false
        let rig = Rig(writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        rig.openPicker()
        full = true
        rig.model.perform(.choose(.builtin("system/Glass")))
        #expect(rig.store.settings.choice(bucket: "codex", moment: .finished) == .builtin("system/Glass"))
        #expect(rig.model.status == SettingsStatus(text: SettingsRows.soundsNotSaved, isError: true))
    }

    @Test func theUnsavedChangeComesBeforeWhyASoundWasSilent() {
        var full = false
        let rig = Rig(writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        full = true
        rig.model.perform(.toggleEnabled)
        let silent = SilentSound(moment: .finished, reason: .disabled)
        rig.store.lastSilentSound = silent
        #expect(rig.model.status == SettingsStatus(text: "\(SettingsRows.soundsNotSaved)\n\(silent.message)", isError: true))
    }

    @Test func theSilentAlertGivesWayWhenThereIsAlsoAnUnsavedChangeAndANotice() throws {
        var full = false
        let rig = Rig(writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        let result = SoundCheckResult(volume: 1, outcome: .submitted(usingFallback: false))
        rig.player.checkResult = result
        let silent = SilentSound(moment: .finished, reason: .cooldown)
        rig.store.lastSilentSound = silent
        rig.model.perform(.playSlot(codexFinished))
        let notice = result.message(for: .finished)
        #expect(rig.model.status == SettingsStatus(text: "\(silent.message)\n\(notice)", isError: false),
                "with nothing unsaved both show")

        full = true
        rig.model.dragVolume(.began, 0.6)
        rig.model.dragVolume(.ended, 0.6)
        rig.model.perform(.playSlot(codexFinished))
        rig.store.lastSilentSound = silent
        #expect(rig.model.status == SettingsStatus(text: "\(SettingsRows.soundsNotSaved)\n\(notice)", isError: true))
    }

    @Test func environmentKeyDefaultsToNil() {
        #expect(EnvironmentValues().settingsModel == nil)
    }
}

// MARK: - Assigning

@Suite struct SettingsAssignTests {
    @Test func spaceAndPlayPreviewWithoutWritingAndReturnWritesOnce() {
        var writes = 0
        let rig = Rig(writeSettings: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        rig.openPicker()
        let before = writes
        let choice = SoundChoice.builtin("system/Bottle")
        let action = SettingsAction.choose(choice)
        let play = SettingsAction.previewPicker(.choice(choice))
        rig.model.highlight(action)
        rig.model.perform(rig.model.spaceAction(of: action))
        rig.model.perform(play)
        #expect(rig.player.previews == [.choice(choice, .finished), .choice(choice, .finished)])
        #expect(writes == before)
        #expect(rig.model.usesDefault(codexFinished))
        #expect(!rig.model.isTicked(choice, in: codexFinished))
        #expect(rig.model.keyFocus == action)

        rig.model.perform(rig.model.activation(of: action))
        #expect(writes == before + 1)
        #expect(rig.player.previews.count == 2)
        #expect(rig.model.isTicked(choice, in: codexFinished))
        #expect(!rig.model.usesDefault(codexFinished))
    }

    @Test func playingASavedClipKeepsItsAssignmentAndChoosingWritesOnce() throws {
        var writes = 0
        let rig = Rig(writeSettings: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        try rig.addClip("c1")
        rig.openSavedClips()
        let choice = SoundChoice.clip("c1")
        let action = SettingsAction.choose(choice)
        let before = writes
        rig.model.perform(.previewPicker(.choice(choice)))
        #expect(writes == before)
        #expect(rig.model.usesDefault(codexFinished))
        rig.model.perform(action)
        #expect(writes == before + 1)
        #expect(rig.model.isSelected(choice, in: codexFinished))
        #expect(rig.player.previews == [.choice(choice, .finished)])
    }

    @Test func choosingNoneAssignsSilence() {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.choose(.none))
        #expect(rig.store.settings.choice(bucket: "codex", moment: .finished) == SoundChoice.none)
        #expect(rig.player.previews.isEmpty)
        #expect(rig.model.row(for: codexFinished).sound == "None")
        #expect(rig.model.row(for: codexFinished).detail.isEmpty)
    }

    @Test func previewingTheDefaultKeepsTheSavedChoiceUntilReset() {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.choose(.builtin("system/Glass")))
        rig.model.perform(rig.model.spaceAction(of: .resetSlot(codexFinished)))
        #expect(!rig.model.usesDefault(codexFinished))
        #expect(rig.player.previews == [.choice(SoundDefaults.choice(bucket: "codex", moment: .finished), .finished)])
        rig.model.perform(.resetSlot(codexFinished))
        #expect(rig.store.settings.choices["codex"] == nil)            // sparse again
        #expect(rig.player.previews.count == 1)
    }

    @Test(arguments: [false, true])
    func previewingAMissingDefaultUsesTheFirstAvailableTone(hasFallback: Bool) throws {
        let rig = Rig()
        rig.openPicker()
        let tones = rig.model.tones.sections.flatMap(\.tones)
        for tone in tones where !hasFallback || tone.id == "system/Pop" {
            try FileManager.default.removeItem(at: tone.url)
        }

        rig.model.perform(.previewPicker(.defaultSound))
        let expected: [FakePlayer.Call] = hasFallback ? [.choice(.builtin("system/Basso"), .finished)] : []
        #expect(rig.player.previews == expected)
        #expect(rig.model.defaultName(for: codexFinished) == (hasFallback ? "Basso" : "Unavailable"))
        #expect(rig.model.status.isError == !hasFallback)
        #expect(rig.model.usesDefault(codexFinished))
    }

    @Test func anUnavailableSavedClipPreviewKeepsTheDefault() throws {
        let rig = Rig()
        try rig.addClip("gone", onDisk: false)
        rig.openSavedClips()
        rig.model.perform(.previewPicker(.choice(.clip("gone"))))
        #expect(rig.model.status.isError)
        #expect(rig.player.previews.isEmpty)
        #expect(rig.model.usesDefault(codexFinished))
    }

    @Test func choosingOutsideThePickerIsIgnored() {
        let rig = Rig()
        rig.model.perform(.open)
        rig.model.perform(.choose(.builtin("system/Pop")))
        #expect(rig.store.settings.choices.isEmpty)
        #expect(rig.player.previews.isEmpty)
    }

    @Test func playSlotChecksTheSlotsOwnMomentOnTheSoundsPage() {
        let rig = Rig()
        rig.player.checkResult = SoundCheckResult(volume: 0.35, outcome: .submitted(usingFallback: false))
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.model.perform(.playSlot(claudeAttention))
        #expect(rig.player.checks == [claudeAttention])
        #expect(rig.player.previews.isEmpty)
        #expect(rig.model.status == SettingsStatus(text: "Needs you check · Effective volume 35% · Sent to audio output",
                                                  isError: false))
    }

    @Test func aMissingChoiceReadsMissingAndPlaysTheDefault() {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.choose(.builtin("system/Gone")))
        let row = rig.model.row(for: codexFinished)
        #expect(row.missing)
        #expect(row.detail == "Default · chosen sound missing")
        #expect(row.sound == "Pop")                              // the default's name
        rig.player.calls.removeAll()
        rig.model.perform(.playSlot(codexFinished))
        #expect(rig.player.previews == [.choice(.builtin("system/Pop"), .finished)])
    }

    @Test func aClipWhoseFileIsGoneReadsMissing() throws {
        let rig = Rig()
        try rig.addClip("c1", onDisk: false)
        rig.openPicker()
        rig.model.perform(.choose(.clip("c1")))
        #expect(rig.model.row(for: codexFinished).detail == "Default · chosen sound missing")
        #expect(rig.model.row(for: codexFinished).missing)
    }

    @Test func rowDetailsNameTheSource() throws {
        let rig = Rig()
        try rig.addClip("f", origin: ClipOrigin(kind: .file, name: "a.wav"))
        try rig.addClip("p", origin: ClipOrigin(kind: .preview, track: "T", artist: "A"))
        try rig.addClip("t", origin: ClipOrigin(kind: .tone, name: "Bell"))
        rig.store.update {
            $0.set(.clip("f"), bucket: "claude", moment: .attention)
            $0.set(.clip("p"), bucket: "claude", moment: .finished)
            $0.set(.clip("t"), bucket: "claude", moment: .error)
        }
        let details = SoundMoment.allCases.map { rig.model.row(for: SoundSlot(bucket: "claude", moment: $0)).detail }
        #expect(details == ["Your file", "A · Apple Music preview", "Built-in"])
        #expect(rig.model.row(for: codexFinished).detail.isEmpty)    // a plain built-in tone has no meta
    }

    @Test func theSavedClipFilterMatchesTheNameAndTheMetaShown() throws {
        let rig = Rig()
        try rig.addClip("p", origin: ClipOrigin(kind: .preview, track: "T", artist: "Miles Davis"))
        try rig.addClip("t", origin: ClipOrigin(kind: .tone, name: "Bell"))
        try rig.addClip("f", origin: ClipOrigin(kind: .file, name: "a.wav"))
        rig.openPicker()
        rig.model.perform(.tab(.files))
        rig.model.setQuery("miles")
        #expect(rig.model.savedClips().map(\.id) == ["p"])             // found by its artist
        rig.model.setQuery("your file")
        #expect(rig.model.savedClips().map(\.id) == ["f"])
        rig.model.setQuery("built-in clip")                            // the Built-in detail text is not searched
        #expect(rig.model.savedClips().isEmpty)
        rig.model.setQuery("clip t")                                   // the name still matches
        #expect(rig.model.savedClips().map(\.id) == ["t"])
        rig.model.setQuery("")
        #expect(rig.model.savedClips().count == 3)
    }

    @Test func aWhitespaceOnlyArtistFallsBackLikeNone() throws {
        let rig = Rig()
        try rig.addClip("p", origin: ClipOrigin(kind: .preview, track: "T", artist: "  "))
        rig.store.update { $0.set(.clip("p"), bucket: "claude", moment: .finished) }
        #expect(rig.model.row(for: SoundSlot(bucket: "claude", moment: .finished)).detail == "Apple Music preview")
    }

    @Test func resettingAnAlertKeepsTheClipAndAnotherStoresEdits() throws {
        let rig = Rig()
        let file = try rig.addClip("c1")
        rig.store.update {
            $0.set(.clip("c1"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .attention)
        }
        rig.openSavedClips()
        #expect(rig.model.keyRows.contains(.resetSlot(codexFinished)))
        let settingsFile = rig.dir.appendingPathComponent("sound-settings.json")
        let otherStore = SoundSettingsStore(file: settingsFile, legacySound: { nil })
        otherStore.update {
            $0.volume = 0.7
            $0.set(.builtin("system/Glass"), bucket: "other", moment: .error)
        }
        rig.model.perform(.resetSlot(codexFinished))
        let reloaded = SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings
        #expect(reloaded == rig.store.settings)
        #expect(reloaded.volume == 0.7)
        #expect(reloaded.choices == ["claude": ["attention": .clip("c1")],
                                     "other": ["error": .builtin("system/Glass")]])
        #expect(reloaded.clips.map(\.id) == ["c1"])
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!rig.model.keyRows.contains(.resetSlot(codexFinished)))
    }

    @Test(arguments: [SettingsAction.cancelClipDeletion, .back, .confirmClipDeletion("stale")])
    func openingADeletionDefaultsToCancelAndDoesNotRemoveData(action: SettingsAction) throws {
        let rig = Rig()
        let file = try rig.addClip("c1")
        rig.store.update {
            $0.set(.clip("c1"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .attention)
        }
        let before = rig.store.settings
        rig.openSavedClips()
        rig.model.setQuery("clip")
        rig.model.perform(.deleteClip("c1"))

        #expect(rig.model.clipDeletion?.clip.name == "Clip c1")
        #expect(rig.model.keyRows == [.cancelClipDeletion, .confirmClipDeletion("c1")])
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        #expect(rig.model.activation(of: .cancelClipDeletion) == .cancelClipDeletion)
        #expect(rig.model.spaceAction(of: .cancelClipDeletion) == .cancelClipDeletion)
        #expect(rig.model.keyBack() == .cancelClipDeletion)       // Escape and Left
        rig.model.perform(.choose(.none))                     // a picker target from before the prompt
        rig.model.perform(action)
        #expect((rig.model.clipDeletion != nil) == (action == .confirmClipDeletion("stale")))
        #expect(rig.model.tab == .files)
        #expect(rig.model.query == "clip")
        #expect(rig.store.settings == before)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func deletingAClipResetsOnlyItsSlotsAndRemovesOnlyBellhopsCopy() throws {
        let rig = Rig()
        let file = try rig.addClip("c1")
        let unrelated = try rig.addClip("c2")
        let source = rig.dir.appendingPathComponent("a.wav")
        try Data("original".utf8).write(to: source)
        let hidden = SoundSlot(bucket: "legacy-agent", moment: .finished)
        rig.store.update {
            $0.set(.clip("c1"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .error)
            $0.set(.clip("c1"), bucket: hidden.bucket, moment: hidden.moment)
            $0.set(.clip("c2"), bucket: "other", moment: .error)
        }
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        #expect(rig.model.clipDeletion?.assignments == [SoundSlot(bucket: "claude", moment: .error), codexFinished, hidden])
        #expect(SettingsRows.clipAssignment(hidden) == "legacy-agent · Finished")
        rig.model.perform(.confirmClipDeletion("c1"))

        #expect(rig.model.clipDeletion == nil)
        #expect(rig.store.settings.clips.map(\.id) == ["c2"])
        #expect(rig.store.settings.choices == ["other": ["error": .clip("c2")]])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(try Data(contentsOf: source) == Data("original".utf8))
    }

    @Test(arguments: [true, false])
    func deletingAnUnusedClipWorksEvenWhenItsCopyIsMissing(onDisk: Bool) throws {
        let rig = Rig()
        let file = try rig.addClip("unused", onDisk: onDisk)
        rig.store.update { $0.set(SoundChoice.none, bucket: "codex", moment: .error) }
        let choices = rig.store.settings.choices
        rig.openSavedClips()
        rig.model.perform(.deleteClip("unused"))
        #expect(rig.model.clipDeletion?.assignments == [])
        rig.model.perform(.confirmClipDeletion("unused"))
        #expect(rig.model.clipDeletion == nil)
        #expect(rig.store.settings.clips.isEmpty)
        #expect(rig.store.settings.choices == choices)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func changedAssignmentsRequireAFreshConfirmation() throws {
        let rig = Rig()
        let file = try rig.addClip("c1")
        rig.store.update { $0.set(.clip("c1"), bucket: "codex", moment: .finished) }
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        rig.store.update {
            $0.set(.builtin("system/Glass"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .attention)
        }
        let changed = rig.store.settings
        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(rig.model.clipDeletion?.assignments == [claudeAttention])
        #expect(rig.model.clipDeletionFailure == .settingsChanged)
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        #expect(rig.store.settings == changed)
        #expect(FileManager.default.fileExists(atPath: file.path))

        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(rig.store.settings.choices == ["codex": ["finished": .builtin("system/Glass")]])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: [true, false])
    func anotherStoreChangingTheSavedSettingsRequiresFreshConfirmation(addAssignment: Bool) throws {
        let rig = Rig()
        let copy = try rig.addClip("c1")
        rig.store.update { $0.set(.clip("c1"), bucket: "codex", moment: .finished) }
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        #expect(rig.model.clipDeletion?.assignments == [codexFinished])

        let settingsFile = rig.dir.appendingPathComponent("sound-settings.json")
        let otherStore = SoundSettingsStore(file: settingsFile, legacySound: { nil })
        otherStore.update {
            $0.volume = 0.75
            $0.set(.builtin("system/Glass"), bucket: "other", moment: .error)
            if addAssignment { $0.set(.clip("c1"), bucket: "claude", moment: .attention) }
        }
        rig.model.perform(.confirmClipDeletion("c1"))

        let expectedAssignments = addAssignment ? [claudeAttention, codexFinished] : [codexFinished]
        #expect(rig.model.clipDeletion?.assignments == expectedAssignments)
        #expect(rig.model.clipDeletionFailure == .settingsChanged)
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        #expect(rig.store.settings == otherStore.settings)
        #expect(SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings == otherStore.settings)
        #expect(FileManager.default.fileExists(atPath: copy.path))

        rig.model.perform(.confirmClipDeletion("c1"))
        let after = SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings
        #expect(rig.model.clipDeletion == nil)
        #expect(after.clips.isEmpty)
        #expect(after.volume == 0.75)
        #expect(after.choices == ["other": ["error": .builtin("system/Glass")]])
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test(arguments: [true, false], [true, false])
    func anotherStoresEditDuringRemovalSurvivesFinalization(removed: Bool, addAssignment: Bool) throws {
        var editDuringRemoval: () -> Void = {}
        let rig = Rig(removeSavedCopy: { url in
            editDuringRemoval()
            guard removed else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        })
        let copy = try rig.addClip("c1")
        rig.store.update { $0.set(.clip("c1"), bucket: "codex", moment: .finished) }
        let settingsFile = rig.dir.appendingPathComponent("sound-settings.json")
        let otherStore = SoundSettingsStore(file: settingsFile, legacySound: { nil })
        editDuringRemoval = {
            otherStore.update {
                $0.volume = 0.8
                $0.set(.builtin("system/Glass"), bucket: "other", moment: .error)
                if addAssignment { $0.set(.clip("c1"), bucket: "claude", moment: .attention) }
            }
        }

        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        rig.model.perform(.confirmClipDeletion("c1"))

        let reloaded = SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings
        #expect(reloaded == rig.store.settings)
        #expect(reloaded.volume == 0.8)
        #expect(reloaded.choices["other"]?["error"] == .builtin("system/Glass"))
        let files = try FileManager.default.contentsOfDirectory(atPath: rig.store.clipsDir.path)
        if removed && !addAssignment {
            #expect(rig.model.clipDeletion == nil)
            #expect(reloaded.clips.isEmpty)
            #expect(reloaded.choices["codex"] == nil)
            #expect(files.isEmpty)
        } else {
            let assignments = addAssignment ? [claudeAttention, codexFinished] : [codexFinished]
            #expect(rig.model.clipDeletion?.assignments == assignments)
            #expect(rig.model.clipDeletionFailure == (addAssignment ? .settingsChanged : .removeFailed))
            #expect(rig.model.keyFocus == .cancelClipDeletion)
            rig.model.perform(.cancelClipDeletion)
            #expect(rig.model.clipDeletion == nil)
            #expect(files == [copy.lastPathComponent])
            #expect(try Data(contentsOf: copy) == Data("x".utf8))
            let cancelled = SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings
            #expect(cancelled == otherStore.settings)
            #expect(cancelled.clipDeletion("c1")?.assignments == assignments)
        }
    }

    @Test(arguments: [true, false])
    func changedOrMissingMetadataInvalidatesThePrompt(replaced: Bool) throws {
        let rig = Rig()
        let file = try rig.addClip("c1")
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        rig.store.update {
            if replaced { $0.clips[0].name = "New clip with the same ID" } else { $0.clips = [] }
        }
        let changed = rig.store.settings
        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(rig.model.clipDeletion == nil)
        #expect(rig.model.notice?.isError == true)
        #expect(rig.store.settings == changed)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func failedRemovalKeepsAssignmentsAndAllowsRetry() throws {
        var attempts: [URL] = []
        let rig = Rig(removeSavedCopy: { url in
            attempts.append(url)
            if attempts.count == 1 { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        })
        let file = try rig.addClip("c1")
        rig.store.update {
            $0.set(.clip("c1"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .attention)
        }
        let before = rig.store.settings
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(attempts == [file])
        #expect(rig.model.clipDeletion?.clip.id == "c1")
        #expect(rig.model.clipDeletionFailure == .removeFailed)
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        #expect(rig.store.settings == before)
        #expect(FileManager.default.fileExists(atPath: file.path))
        let reloaded = SoundSettingsStore(file: rig.dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
        #expect(reloaded.settings == before)

        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(attempts == [file, file])
        #expect(rig.model.clipDeletion == nil)
        #expect(rig.store.settings.clips.isEmpty)
        #expect(rig.store.settings.choices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func cancellingAfterFailedRemovalAndRollbackKeepsBothAssignmentsOnReload() throws {
        let diskError = CocoaError(.fileWriteNoPermission)
        var failWrite = false
        let rig = Rig(removeSavedCopy: { _ in
            failWrite = true
            throw diskError
        }, writeSettings: { data, file in
            if failWrite { throw diskError }
            try data.write(to: file, options: .atomic)
        })
        let copy = try rig.addClip("c1")
        rig.store.update {
            $0.set(.clip("c1"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .attention)
        }
        let before = rig.store.settings
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(rig.model.clipDeletionFailure == .restoreFailed)
        rig.model.perform(.cancelClipDeletion)

        #expect(rig.model.clipDeletion == nil)
        #expect(rig.store.settings == before)
        #expect(try Data(contentsOf: copy) == Data("x".utf8))
        let settingsFile = rig.dir.appendingPathComponent("sound-settings.json")
        let reloaded = SoundSettingsStore(file: settingsFile, legacySound: { nil }, writeSettings: { _, _ in
            throw diskError
        })
        #expect(reloaded.settings == before)
    }

    @Test func failedSettingsWriteLeavesAudioAndPersistedAssignmentsAndAllowsRetry() throws {
        let diskError = CocoaError(.fileWriteNoPermission)
        var failWrite = false
        var removals: [URL] = []
        let rig = Rig(removeSavedCopy: { url in
            removals.append(url)
            try FileManager.default.removeItem(at: url)
        }, writeSettings: { data, file in
            if failWrite { throw diskError }
            try data.write(to: file, options: .atomic)
        })
        let file = try rig.addClip("c1")
        rig.store.update {
            $0.set(.clip("c1"), bucket: "codex", moment: .finished)
            $0.set(.clip("c1"), bucket: "claude", moment: .attention)
            $0.set(SoundChoice.none, bucket: "other", moment: .error)
        }
        let before = rig.store.settings
        let settingsFile = rig.dir.appendingPathComponent("sound-settings.json")
        rig.openSavedClips()
        rig.model.perform(.deleteClip("c1"))
        failWrite = true
        rig.model.perform(.confirmClipDeletion("c1"))

        #expect(removals.isEmpty)
        #expect(rig.model.clipDeletion?.clip.id == "c1")
        #expect(rig.model.clipDeletionFailure == .saveFailed)
        #expect(rig.model.clipDeletionFailure?.isRetry == true)
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        #expect(rig.store.settings == before)
        #expect(try Data(contentsOf: file) == Data("x".utf8))
        #expect(SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings == before)

        failWrite = false
        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(removals == [file])
        #expect(rig.model.clipDeletion == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let reloaded = SoundSettingsStore(file: settingsFile, legacySound: { nil }).settings
        #expect(reloaded == rig.store.settings)
        #expect(reloaded.clips.isEmpty)
        #expect(reloaded.choices == ["other": ["error": .none]])
    }

    @Test func deletingAnUnknownClipOrConfirmingWithoutAPromptChangesNothing() throws {
        let rig = Rig()
        let file = try rig.addClip("c1")
        rig.model.perform(.deleteClip("c1"))
        #expect(rig.model.clipDeletion == nil)
        rig.openSavedClips()
        rig.model.perform(.deleteClip("nope"))
        rig.model.perform(.confirmClipDeletion("c1"))
        #expect(rig.model.clipDeletion == nil)
        #expect(rig.store.settings.clips.map(\.id) == ["c1"])
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func longTonesOfferClip() {
        let rig = Rig()
        rig.work.lengths["Night-Owl.m4r"] = 40
        rig.work.lengths["Glass.aiff"] = 1.2
        let owl = rig.model.tones.tone("ring/Night-Owl")!
        let glass = rig.model.tones.tone("system/Glass")!
        let unknown = rig.model.tones.tone("system/Ping")!
        #expect(rig.model.isLong(owl))
        #expect(!rig.model.isLong(glass))
        #expect(!rig.model.isLong(unknown))
    }
}

// MARK: - Filter and the field

@Suite struct SettingsFilterTests {
    @Test func tonesFilterAsTypedWithNoFetch() {
        let rig = Rig()
        rig.openPicker()
        #expect(rig.model.toneSections().map(\.title) == ["Classic", "Ringtones · first 3 s"])
        rig.model.setQuery("gla")
        #expect(rig.model.toneSections().flatMap(\.tones).map(\.name) == ["Glass"])
        #expect(!rig.model.showsFixedRows)
        rig.model.setQuery("zzz")
        #expect(rig.model.toneSections().isEmpty)
        #expect(rig.fetch.requests.isEmpty)
    }

    @Test func clipsFilterByNameAndOrigin() throws {
        let rig = Rig()
        try rig.addClip("doorbell", origin: ClipOrigin(kind: .file, name: "a.wav"))
        try rig.addClip("blue", origin: ClipOrigin(kind: .preview, track: "Blue", artist: "A"))
        rig.openPicker()
        rig.model.setQuery("door")
        #expect(rig.model.savedClips().map(\.id) == ["doorbell"])
        rig.model.setQuery("apple music")
        #expect(rig.model.savedClips().map(\.id) == ["blue"])
        rig.model.setQuery("")
        #expect(rig.model.savedClips().count == 2)
        #expect(rig.fetch.requests.isEmpty)
    }

    @Test func typingInSearchFetchesNothingAndSubmitFetchesOnce() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        for text in ["b", "bl", "blue in green"] { rig.model.setQuery(text) }
        await rig.settle()
        #expect(rig.fetch.requests.isEmpty)
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.searchRequests.count == 1)
        #expect(rig.searchRequests[0].url?.absoluteString.contains("term=blue%20in%20green") == true)
        #expect(rig.model.search.results.count == 3)
        #expect(rig.model.search.phase == .done)
    }

    @Test(arguments: ["", "   ", "\n"])
    func anEmptyTermFetchesNothing(term: String) async {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery(term)
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.fetch.requests.isEmpty)
        #expect(rig.model.search.phase == .idle)
    }

    @Test func submitOutsideTheSearchTabDoesNothing() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.setQuery("blue")
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.fetch.requests.isEmpty)
    }

    @Test func switchingTabsEmptiesTheField() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setQuery("glass")
        rig.model.perform(.tab(.files))
        #expect(rig.model.query.isEmpty)
        #expect(rig.model.tab == .files)
    }

    @Test func backFromClippingAToneRestoresItsFilterAndPosition() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.setQuery("in")
        let row = SettingsAction.choose(.builtin("system/Ping"))
        let top = SettingsAction.choose(.builtin("system/Tink"))
        let before = rig.model.keyRows
        #expect(before.contains(row) && before.contains(top))
        rig.model.highlight(row)
        rig.model.setPickerScrollRow(top, slot: codexFinished, tab: .builtin)
        rig.model.perform(.clipTone("system/Ping"))
        await rig.settle()
        #expect(rig.model.route == .clip(codexFinished))
        rig.model.perform(.back)
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.query == "in")
        #expect(rig.model.keyRows == before)
        #expect(rig.model.pickerScrollRow == top)
        #expect(rig.model.keyFocus == row)
        #expect(rig.store.settings.choices.isEmpty)

        rig.model.perform(.editSlot(claudeAttention))
        rig.model.setPickerScrollRow(top, slot: codexFinished, tab: .builtin)
        #expect(rig.model.query.isEmpty)
        #expect(rig.model.pickerScrollRow == nil)
        #expect(rig.model.keyFocus == nil)
    }

    @Test(arguments: [
        ("Blue in Green", "blue", true), ("Blue in Green", "GREEN", true), ("Beyoncé", "beyonce", true),
        ("Blue", "", true), ("Blue", "  ", true), ("Blue", "red", false),
    ])
    func matchesIsCaseAndAccentInsensitive(text: String, query: String, expected: Bool) {
        #expect(SettingsRows.matches(text, query) == expected)
    }
}

// MARK: - Library

@Suite struct SettingsLibraryTests {
    @Test func playPreviewsALocalSongAndReturnOpensTheFilteredClip() async throws {
        let rig = Rig()
        let file = rig.dir.appendingPathComponent("local.wav")
        let song = rig.song("Local song", "An Artist", local: file)
        await rig.openLibrary(songs: [song, rig.song()])
        rig.model.setQuery("local")
        let row = SettingsAction.librarySong(song.id)
        rig.model.highlight(row)
        rig.model.setPickerScrollRow(row, slot: codexFinished, tab: .library("fake"))
        rig.model.perform(.previewPicker(.song(song.id)))
        await rig.settle()
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.player.previews == [.file(file, ClipSpec(start: 0, length: SoundPlayer.maxDuration,
                                                            fade: ClipSpec.defaultFade), .finished)])
        #expect(rig.fetch.requests.isEmpty)
        #expect(rig.store.settings.choices.isEmpty)

        rig.model.perform(rig.model.activation(of: row))
        await rig.settle()
        #expect(try #require(rig.model.draft).source == file)
        rig.model.perform(.back)
        #expect(rig.model.query == "local")
        #expect(rig.model.keyRows == [row])
        #expect(rig.model.pickerScrollRow == row)
        #expect(rig.model.keyFocus == row)
        #expect(rig.store.settings.choices.isEmpty)
    }
    @Test func theLibraryIsAskedOnlyWhenItsTabOpens() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.files))
        rig.model.perform(.tab(.search))
        rig.model.perform(.tab(.builtin))
        await rig.settle()
        #expect(rig.library.accessCalls == 0)
        rig.model.perform(.tab(.library("fake")))
        await rig.settle()
        #expect(rig.library.accessCalls == 1)
        rig.model.perform(.tab(.library("fake")))          // already showing: no reload
        await rig.settle()
        #expect(rig.library.accessCalls == 1)
        rig.model.perform(.tab(.files))
        rig.model.perform(.tab(.library("fake")))          // opened again: reloads
        await rig.settle()
        #expect(rig.library.accessCalls == 2)
    }

    @Test func blockedShowsTheMessageAndItsAction() async {
        let rig = Rig()
        let action = LibraryAction(id: "openPrivacy", label: "Open Privacy Settings")
        rig.library.access = .blocked("Allow it in Privacy", action)
        rig.openPicker()
        rig.model.perform(.tab(.library("fake")))
        await rig.settle()
        #expect(rig.model.libraryState("fake").phase == .blocked("Allow it in Privacy", action))
        #expect(rig.library.songCalls.isEmpty)

        rig.model.setQuery("typed before the action")
        rig.model.perform(.libraryAction("openPrivacy"))
        await rig.settle()
        #expect(rig.model.query.isEmpty, "the filter field is cleared when the action runs")
        #expect(rig.library.performed.count == 1)
        #expect(rig.library.performed[0].0 == action)
        #expect(rig.library.performed[0].1 == nil)
        #expect(rig.library.accessCalls == 2)               // asked again after the action
    }

    @Test func anUnknownActionIsIgnored() async {
        let rig = Rig()
        rig.library.access = .blocked("no", LibraryAction(id: "a", label: "A"))
        rig.openPicker()
        rig.model.perform(.tab(.library("fake")))
        await rig.settle()
        rig.model.perform(.libraryAction("other"))
        await rig.settle()
        #expect(rig.library.performed.isEmpty)
    }

    @Test func songsLoadOnceTheLibraryIsReady() async {
        let rig = Rig()
        await rig.openLibrary(songs: [rig.song("A"), rig.song("B")])
        let state = rig.model.libraryState("fake")
        #expect(state.phase == .ready)
        #expect(state.songs.map(\.title) == ["A", "B"])
    }

    @Test func songsFilterLocally() async {
        let rig = Rig()
        await rig.openLibrary(songs: [rig.song("Halo", "Beyoncé"), rig.song("Crazy", "Gnarls Barkley")])
        rig.model.setQuery("beyonce")
        #expect(rig.model.visibleSongs("fake").map(\.title) == ["Halo"])
        #expect(rig.library.songCalls == ["-/-"])
        #expect(rig.fetch.requests.isEmpty)
    }

    @Test func playlistsLoadAndOpen() async {
        let rig = Rig()
        let list = LibraryPlaylist(id: "p1", name: "Focus", count: 1)
        rig.library.lists = [list]
        rig.library.pages["p1/-"] = LibraryPage(songs: [rig.song("In Playlist")], next: nil)
        await rig.openLibrary(songs: [rig.song("All")])
        rig.model.perform(.libraryPlaylists)
        await rig.settle()
        #expect(rig.model.libraryState("fake").showsPlaylists)
        #expect(rig.model.visiblePlaylists("fake") == [list])
        rig.model.perform(.libraryPlaylist("p1"))
        await rig.settle()
        let state = rig.model.libraryState("fake")
        #expect(state.openPlaylist == list)
        #expect(!state.showsPlaylists)
        #expect(state.songs.map(\.title) == ["In Playlist"])
        rig.model.perform(.librarySongs)
        await rig.settle()
        #expect(rig.model.libraryState("fake").songs.map(\.title) == ["All"])
        #expect(rig.model.libraryState("fake").openPlaylist == nil)
    }

    @Test func aSongWithAMatchOpensTheEditorWithPreviewAttribution() async throws {
        let rig = Rig()
        let song = rig.song()
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        #expect(rig.model.songNote("fake", song) == "Finding preview…")
        await rig.settle()
        #expect(rig.model.route == .clip(codexFinished))
        let draft = try #require(rig.model.draft)
        #expect(draft.origin.kind == .preview)
        #expect(draft.origin.track == "Come Together")
        #expect(draft.origin.artist == "The Beatles")
        #expect(draft.origin.store == "https://music.apple.com/us/album/come-together/1?i=1001")   // Listen on Apple Music
        #expect(draft.storeLink != nil)
        #expect(draft.title == "Come Together, The Beatles")
        #expect(draft.disposable)
        #expect(draft.source.path.hasPrefix(rig.previews.path))
        #expect(rig.model.songNote("fake", song) == nil)
        #expect(rig.searchRequests.count == 1)
    }

    @Test(arguments: [false, true])
    func aSongWithoutAMatchStaysInThePickerAndSaysSo(preview: Bool) async {
        let rig = Rig()
        rig.net.body = Data(PreviewFixtures.empty.utf8)
        let song = rig.song("Nothing Here", "Nobody")
        await rig.openLibrary(songs: [song])
        rig.model.perform(preview ? .previewPicker(.song(song.id)) : .librarySong(song.id))
        await rig.settle()
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.draft == nil)
        #expect(rig.model.songNote("fake", song) == "No preview")
        #expect(rig.model.libraryState("fake").findingSong == nil)
        #expect(rig.player.previews.isEmpty)
    }

    @Test func aFetchErrorShowsInTheStatusLine() async {
        let rig = Rig()
        rig.net.offline = true
        let song = rig.song()
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        await rig.settle()
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.status == SettingsStatus(text: SettingsRows.message(for: PreviewError.offline), isError: true))
        #expect(rig.model.songNote("fake", song) == nil)
    }

    @Test func aLibraryListErrorShowsInTheStatusLine() async {
        let rig = Rig()
        rig.library.songsError = LibraryBoom()
        rig.openPicker()
        rig.model.perform(.tab(.library("fake")))
        await rig.settle()
        #expect(rig.model.status.isError)
        #expect(rig.model.libraryState("fake").loading == false)
    }

    @Test func theLocalFileIsPreferredAndNothingIsSent() async throws {
        let rig = Rig()
        let local = rig.dir.appendingPathComponent("Come Together.m4a")
        let song = rig.song(local: local)
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        await rig.settle()
        let draft = try #require(rig.model.draft)
        #expect(draft.source == local)
        #expect(draft.origin.kind == .file)
        #expect(draft.origin.name == "Come Together.m4a")
        #expect(!draft.disposable)
        #expect(rig.fetch.requests.isEmpty)
        #expect(rig.work.inspected == [local])
    }

    @Test(arguments: [ClipError.protected, .unreadable, .noAudio])
    func anUnusableLocalFileFallsBackToThePreview(error: ClipError) async throws {
        let rig = Rig()
        let local = rig.dir.appendingPathComponent("Come Together.m4a")
        rig.work.inspect["Come Together.m4a"] = .failure(error)
        let song = rig.song(local: local)
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        await rig.settle()
        let draft = try #require(rig.model.draft)
        #expect(draft.origin.kind == .preview)
        #expect(draft.source != local)
        #expect(rig.searchRequests.count == 1)
    }

    @Test func aDownloadedPreviewThatCannotBeClippedIsAnErrorAndIsDeleted() async {
        let rig = Rig()
        rig.work.inspectFallback = .failure(.unreadable)
        let song = rig.song()
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        await rig.settle()
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.draft == nil)
        #expect(rig.model.status == SettingsStatus(text: ClipError.unreadable.message, isError: true))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: rig.previews.path)) ?? []).isEmpty)
    }

    @Test func aStaleResultIsDiscardedAndItsDownloadDeleted() async throws {
        let rig = Rig()
        let song = rig.song()
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        rig.model.perform(.back)                            // leaves before the lookup finishes
        await rig.settle()
        #expect(rig.model.route == .main)
        #expect(rig.model.draft == nil)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: rig.previews.path)) ?? []
        #expect(left.isEmpty)
    }
}

// MARK: - Search

@Suite struct SettingsSearchTests {
    @Test func spacePreviewsAResultAndReturnOpensClipWithoutAssigning() async throws {
        var writes = 0
        let rig = Rig(writeSettings: { _, _ in writes += 1 })
        rig.openPicker()
        let before = writes
        rig.model.perform(.tab(.search))
        rig.model.setQuery("come together")
        rig.model.perform(.submitSearch)
        await rig.settle()
        let row = SettingsAction.searchResult(1001)
        let top = SettingsAction.searchResult(1002)
        let results = rig.model.search.results
        rig.model.setPickerScrollRow(top, slot: codexFinished, tab: .search)
        rig.model.highlight(row)
        rig.model.perform(rig.model.spaceAction(of: row))
        await rig.settle()
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.draft == nil)
        #expect(writes == before)
        let audio = try #require(rig.work.inspected.last)
        #expect(rig.player.previews == [.file(audio, ClipSpec(start: 0, length: SoundPlayer.maxDuration,
                                                             fade: ClipSpec.defaultFade), .finished)])

        rig.model.perform(rig.model.activation(of: row))
        await rig.settle()
        #expect(rig.model.route == .clip(codexFinished))
        #expect(writes == before)
        #expect(rig.effects.count(.clipOpened) == 1)
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        rig.model.perform(try #require(rig.model.keyBack()))
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.tab == .search)
        #expect(rig.model.query == "come together")
        #expect(rig.model.search.results == results)
        #expect(rig.model.pickerScrollRow == top)
        #expect(rig.model.keyFocus == row)
        #expect(rig.searchRequests.count == 1)
        #expect(writes == before)
    }

    @Test(arguments: [false, true])
    func anInFlightSearchCannotPublishForAnOldQueryOrSlot(changeSlot: Bool) async {
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let (release, mayFinish) = AsyncStream<Void>.makeStream()
        let rig = Rig(beforeFetch: { _ in
            didStart.yield(())
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
        })
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("old")
        rig.model.perform(.submitSearch)
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        if changeSlot {
            rig.model.perform(.editSlot(claudeAttention))
            rig.model.perform(.tab(.search))
        }
        rig.model.setQuery("new")
        mayFinish.yield(())
        await rig.settle()
        #expect(rig.model.query == "new")
        #expect(rig.model.search.phase == .idle)
        #expect(rig.model.search.results.isEmpty)
        rig.model.perform(.previewPicker(.track(1001)))
        #expect(rig.player.previews.isEmpty)
        #expect(rig.fetch.requests.count == 1)
    }

    @Test func aResultOpensTheEditorWithPreviewAttribution() async throws {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("come together")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(.searchResult(1001))
        #expect(rig.model.search.downloading == 1001)
        await rig.settle()
        #expect(rig.model.search.downloading == nil)
        #expect(rig.model.route == .clip(codexFinished))
        let draft = try #require(rig.model.draft)
        #expect(draft.origin == ClipOrigin(kind: .preview, track: "Come Together", artist: "The Beatles",
                                           store: "https://music.apple.com/us/album/come-together/1?i=1001"))
        #expect(draft.isPreview)
        #expect(rig.fetch.requests.last?.url?.host == "audio-ssl.itunes.apple.com")
    }

    @Test func aResultWithoutAStoreLinkHasNone() async throws {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(.searchResult(1002))             // "Something": no trackViewUrl
        await rig.settle()
        #expect(try #require(rig.model.draft).origin.store == nil)
    }

    @Test func aSearchWithNoResultsRaisesNoNotice() async {
        let rig = Rig()
        rig.net.body = Data(PreviewFixtures.empty.utf8)
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("zzzz")
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.model.search.results.isEmpty)
        #expect(rig.model.status.text.isEmpty)        // the list says it once; no second notice
        #expect(!rig.model.status.isError)
        #expect(rig.model.search.term == "zzzz")
    }

    @Test(arguments: [(429, PreviewError.rateLimited), (500, PreviewError.http(500)), (403, PreviewError.rateLimited)])
    func aServerErrorShowsInTheStatusLine(status: Int, error: PreviewError) async {
        let rig = Rig()
        rig.net.status = status
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.model.status == SettingsStatus(text: SettingsRows.message(for: error), isError: true))
        #expect(rig.model.search.phase == .failed)
        #expect(rig.model.search.results.isEmpty)
    }

    @Test func aFailedSearchClearsTheStaleResultsAndKeepsTheErrorInTheStatusLine() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("come together")
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.model.search.results.count == 3)
        #expect(rig.model.search.phase == .done)
        rig.net.status = 500
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.model.search.phase == .failed)
        #expect(rig.model.search.results.isEmpty, "no stale results beside the error")
        #expect(rig.model.status == SettingsStatus(text: SettingsRows.message(for: PreviewError.http(500)), isError: true))
    }

    @Test func offlineShowsInTheStatusLine() async {
        let rig = Rig()
        rig.net.offline = true
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        #expect(rig.model.status.isError)
        #expect(rig.model.status.text == SettingsRows.message(for: PreviewError.offline))
    }

    @Test(arguments: [false, true])
    func anUnreadableDownloadIsAnErrorAndLeavesNoFile(preview: Bool) async {
        let rig = Rig()
        rig.work.inspectFallback = .failure(.noAudio)
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(preview ? .previewPicker(.track(1001)) : .searchResult(1001))
        await rig.settle()
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.draft == nil)
        #expect(rig.model.status == SettingsStatus(text: ClipError.noAudio.message, isError: true))
        #expect(rig.model.search.downloading == nil)
        #expect(rig.player.previews.isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: rig.previews.path)) ?? []).isEmpty)
    }

    @Test func aForeignHostPreviewIsRefusedWithoutARequest() async {
        let rig = Rig()
        rig.net.body = Data(#"{"results":[{"wrapperType":"track","kind":"song","trackId":7,"trackName":"T","artistName":"A","previewUrl":"https://evil.example.org/x.m4a"}]}"#.utf8)
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(.searchResult(7))
        await rig.settle()
        #expect(rig.model.draft == nil)
        #expect(rig.model.status.isError)
        #expect(rig.fetch.requests.allSatisfy { $0.url?.host == "itunes.apple.com" })
    }

    @Test func aResultThatIsNotListedIsIgnored() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.perform(.searchResult(42))
        await rig.settle()
        #expect(rig.model.draft == nil)
        #expect(rig.fetch.requests.isEmpty)
    }

    @Test func openStoreAsksTheWindowToOpenIt() {
        let rig = Rig()
        rig.model.perform(.openStore("https://music.apple.com/us/album/x/1"))
        #expect(rig.effects.list == [.openURL(URL(string: "https://music.apple.com/us/album/x/1")!)])
        rig.model.perform(.openStore("not a url"))
        #expect(rig.effects.list.count == 1)
    }
}

// MARK: - The clip editor

@Suite struct SettingsDraftTests {
    /// The editor on a source of `seconds`, reached through "Choose a file…".
    private func editor(seconds: Double = 30, rig: Rig = Rig(),
                        work: ((FakeWork) -> Void)? = nil) async throws -> Rig {
        rig.work.duration = seconds
        work?(rig.work)
        rig.openPicker()
        rig.model.perform(.chooseFile)
        rig.model.fileChosen(URL(fileURLWithPath: "/tmp/doorbell.wav"))
        await rig.settle()
        #expect(rig.model.route == .clip(codexFinished))
        return rig
    }

    @Test func aFileOpensTheEditorWithDefaults() async throws {
        let rig = try await editor()
        let d = try #require(rig.model.draft)
        #expect(d.spec == ClipSpec(start: 0, length: 1.5, fade: 0.08))
        #expect(d.duration == 30)
        #expect(d.viewportStart == 0)
        #expect(d.origin == ClipOrigin(kind: .file, name: "doorbell.wav"))
        #expect(d.title == "doorbell.wav")
        #expect(d.error == nil)
        #expect(!d.isPreview)
        #expect(!d.showsOverview)
        #expect(d.waveform != nil && !d.loadingWaveform)
        #expect(SettingsRows.range(d.spec) == "0:00.0 \u{2013} 0:01.5")
    }

    @Test func aShortSourceClampsTheDefaults() async throws {
        let rig = try await editor(seconds: 0.8)
        let d = try #require(rig.model.draft)
        #expect(d.spec.length == 0.8)
        #expect(d.spec.fade == 0.08)
    }

    @Test func clipEditorAdjustmentsKeepShortSourcesAndFadesInBounds() async throws {
        let rig = try await editor(seconds: 0.38)
        rig.model.adjustClip(.length, .increase, large: true)
        rig.model.adjustClip(.start, .increase, large: true)
        rig.model.adjustClip(.fade, .increase, large: true)
        #expect(rig.model.draft?.spec == ClipSpec(start: 0, length: 0.38, fade: 0.13))
        for _ in 0..<10 { rig.model.adjustClip(.fade, .increase, large: true) }
        #expect(rig.model.draft?.spec.fade == 0.19)
        rig.model.adjustClip(.length, .decrease)
        rig.model.adjustClip(.start, .increase)
        #expect(abs((try #require(rig.model.draft)).spec.start - 0.08) < 1e-9)
        #expect(rig.model.draft?.spec.length == 0.3)
        #expect(rig.model.draft?.spec.fade == 0.15)
        #expect(rig.player.previews.isEmpty)
        #expect(rig.work.exports.isEmpty)
    }

    @Test func clipEditorStartAdjustmentsScrollTheWaveformAndClampBothEnds() async throws {
        let rig = try await editor(seconds: 40)
        for _ in 0..<10 { rig.model.adjustClip(.start, .increase, large: true) }
        #expect(rig.model.draft?.spec.start == 38.5)
        #expect(rig.model.draft?.viewportStart == 10)
        for _ in 0..<10 { rig.model.adjustClip(.start, .decrease, large: true) }
        #expect(rig.model.draft?.spec.start == 0)
        #expect(rig.model.draft?.viewportStart == 0)
        #expect(rig.store.settings.clips.isEmpty)
    }

    @Test func clipEditorWithAZeroDurationOnlyOffersBack() async throws {
        let rig = try await editor(seconds: 0)
        #expect(rig.model.keyRows == [.back])
        #expect(rig.model.keyFocus == .back)
        #expect(rig.model.draft?.error == .tooShort)
        rig.model.perform(.saveDraft)
        rig.model.perform(.playDraft)
        #expect(rig.work.exports.isEmpty)
        #expect(rig.player.previews.isEmpty)
    }

    @Test func clipEditorKeepsTheDraftWhenPlaybackIsUnavailable() async throws {
        let rig = try await editor()
        let draft = rig.model.draft
        rig.player.canPreview = false
        rig.model.perform(.playDraft)
        #expect(rig.model.status.isError)
        #expect(rig.model.draft == draft)
        #expect(rig.store.settings.choices.isEmpty)
        rig.player.canPreview = true
        rig.model.perform(.playDraft)
        #expect(rig.model.status.text.isEmpty)
        #expect(rig.work.exports.isEmpty)
    }

    @Test func clipEditorUseCanRetryAfterSettingsCouldNotBeWritten() async throws {
        var failWrite = false
        let rig = Rig(writeSettings: { data, file in
            if failWrite { throw ClipError.writeFailed }
            try data.write(to: file, options: .atomic)
        })
        _ = try await editor(rig: rig)
        let draft = rig.model.draft
        failWrite = true
        rig.model.perform(.saveDraft)
        let failedExport = try #require(rig.work.exports.first)
        #expect(!FileManager.default.fileExists(atPath: failedExport.dest.path))
        #expect(rig.model.status.isError)
        #expect(rig.model.draft == draft)
        #expect(rig.model.settings.clips.isEmpty && rig.model.settings.choices.isEmpty)
        failWrite = false
        rig.model.perform(.saveDraft)
        #expect(rig.model.route == .main)
        #expect(rig.model.settings.choice(bucket: "codex", moment: .finished) == .clip("clip-2"))
    }

    @Test func aWaveformFailureLeavesTheEditorUsable() async throws {
        let rig = try await editor { $0.waveformFails = true }
        let d = try #require(rig.model.draft)
        #expect(d.waveform == nil && !d.loadingWaveform && d.error == nil)
    }

    @Test func aProtectedFileShowsTheDRMMessageAndOnlyBack() async throws {
        let rig = try await editor { $0.inspect["doorbell.wav"] = .failure(.protected) }
        let d = try #require(rig.model.draft)
        #expect(d.error == .protected)
        #expect(d.error?.message.contains("DRM-protected") == true)
        #expect(rig.work.exports.isEmpty)
        rig.model.perform(.saveDraft)
        rig.model.perform(.playDraft)
        rig.model.dragWindow(.began, 0.5)
        #expect(rig.work.exports.isEmpty)
        #expect(rig.player.previews.isEmpty)
        #expect(rig.model.draft?.spec.start == 0)
        rig.model.perform(.back)
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.draft == nil)
    }

    @Test(arguments: [ClipError.unreadable, .noAudio, .tooShort])
    func everyInspectErrorOpensTheEditorWithItsMessage(error: ClipError) async throws {
        let rig = try await editor { $0.inspect["doorbell.wav"] = .failure(error) }
        #expect(rig.model.draft?.error == error)
    }

    @Test func windowDragInsideKeepsTheGrabPoint() async throws {
        let rig = try await editor()
        rig.model.dragWindow(.began, 14.25 / 30)            // outside: centres, start 13.5
        #expect(abs(try #require(rig.model.draft).spec.start - 13.5) < 1e-9)
        rig.model.dragWindow(.ended, 14.25 / 30)
        rig.model.dragWindow(.began, 14.0 / 30)             // inside, 0.5 s into the window
        rig.model.dragWindow(.changed, 20.0 / 30)
        #expect(abs(try #require(rig.model.draft).spec.start - 19.5) < 1e-9)
        rig.model.dragWindow(.changed, 1)                   // past the end clamps
        #expect(abs(try #require(rig.model.draft).spec.start - 28.5) < 1e-9)
        rig.model.dragWindow(.changed, 0)
        #expect(try #require(rig.model.draft).spec.start == 0)
    }

    @Test func windowDragOutsideCentresOnThePointer() async throws {
        let rig = try await editor()
        rig.model.dragWindow(.began, 10.0 / 30)
        #expect(abs(try #require(rig.model.draft).spec.start - 9.25) < 1e-9)
        rig.model.dragWindow(.changed, 12.0 / 30)
        #expect(abs(try #require(rig.model.draft).spec.start - 11.25) < 1e-9)
    }

    @Test func releasingTheWindowPlaysTheSelectionOnce() async throws {
        let rig = try await editor()
        rig.player.calls.removeAll()
        rig.model.dragWindow(.began, 0.5)
        rig.model.dragWindow(.changed, 0.6)
        #expect(rig.player.previews.isEmpty)
        rig.model.dragWindow(.ended, 0.6)
        let draft = try #require(rig.model.draft)
        #expect(rig.player.previews == [.file(draft.source, draft.spec, .finished)])
    }

    @Test func overviewDragMovesTheViewportAndClamps() async throws {
        let rig = try await editor(seconds: 120)
        #expect(try #require(rig.model.draft).showsOverview)
        rig.model.dragOverview(.began, 0.5)
        #expect(abs(try #require(rig.model.draft).viewportStart - 45) < 1e-9)
        rig.model.dragOverview(.changed, 1)
        #expect(try #require(rig.model.draft).viewportStart == 90)
        rig.model.dragOverview(.changed, 0)
        #expect(try #require(rig.model.draft).viewportStart == 0)
        rig.model.dragOverview(.ended, 0.5)
        let d = try #require(rig.model.draft)
        #expect(d.spec.start == 0)                           // the selection does not move
        #expect(d.viewSpan == 30)
    }

    @Test func windowDragIsRelativeToTheViewport() async throws {
        let rig = try await editor(seconds: 120)
        rig.model.dragOverview(.ended, 0.5)                  // viewport at 45
        rig.model.dragWindow(.began, 0.5)                    // t = 60, outside: centres
        #expect(abs(try #require(rig.model.draft).spec.start - 59.25) < 1e-9)
    }

    @Test func lengthStripStepsAndClamps() async throws {
        let rig = try await editor()
        for (f, expected) in [(0.0, 0.3), (1.0, 3.0), (0.4, 1.4), (-2.0, 0.3), (7.0, 3.0)] {
            rig.model.dragLength(.changed, f)
            #expect(abs(try #require(rig.model.draft).spec.length - expected) < 1e-9, "f \(f)")
        }
    }

    @Test func lengthNeverExceedsTheSourceAndKeepsTheWindowInside() async throws {
        let rig = try await editor(seconds: 2)
        rig.model.dragWindow(.began, 1)                      // window to the end of a 2 s source
        rig.model.dragLength(.changed, 1)
        let d = try #require(rig.model.draft)
        #expect(d.spec.length == 2)
        #expect(d.spec.start == 0)
    }

    @Test func fadeStripStepsAndNeverGoesBelowTheMinimum() async throws {
        let rig = try await editor()
        for (f, expected) in [(0.0, 0.08), (1.0, 0.5), (0.5, 0.29), (-1.0, 0.08)] {
            rig.model.dragFade(.changed, f)
            #expect(abs(try #require(rig.model.draft).spec.fade - expected) < 1e-9, "f \(f)")
        }
        #expect(SettingsMetrics.minFade >= 0.08)
        for f in stride(from: 0.0, through: 1.0, by: 0.05) {
            rig.model.dragFade(.changed, f)
            #expect(try #require(rig.model.draft).spec.fade >= 0.08)
        }
    }

    @Test func aShortLengthCapsTheFadeAtHalfOfIt() async throws {
        let rig = try await editor()
        rig.model.dragFade(.changed, 1)
        rig.model.dragLength(.changed, 0)
        let spec = try #require(rig.model.draft).spec
        #expect(spec.length == 0.3)
        #expect(abs(spec.fade - 0.15) < 1e-9)
    }

    @Test func stripReleasesPlayButDraggingDoesNot() async throws {
        let rig = try await editor()
        rig.player.calls.removeAll()
        rig.model.dragLength(.began, 0.5)
        rig.model.dragLength(.changed, 0.6)
        rig.model.dragFade(.began, 0.5)
        #expect(rig.player.previews.isEmpty)
        rig.model.dragLength(.ended, 0.6)
        rig.model.dragFade(.ended, 0.5)
        #expect(rig.player.previews.count == 2)
    }

    @Test func playDraftPreviewsTheSpecAtTheSlotsMoment() async throws {
        let rig = try await editor()
        rig.player.calls.removeAll()
        rig.model.perform(.playDraft)
        let d = try #require(rig.model.draft)
        #expect(rig.player.previews == [.file(d.source, d.spec, .finished)])
    }

    @Test func savingAFileExportsAddsTheClipAssignsItAndReturnsToMain() async throws {
        let rig = try await editor()
        rig.model.dragWindow(.began, 12.75 / 30)                       // outside: centres, start 12
        rig.model.perform(.saveDraft)

        let export = try #require(rig.work.exports.first)
        #expect(export.source == URL(fileURLWithPath: "/tmp/doorbell.wav"))
        #expect(abs(export.spec.start - 12) < 1e-9)
        #expect(export.dest == rig.store.clipsDir.appendingPathComponent("clip-1.m4a"))
        let clip = try #require(rig.store.settings.clips.first)
        #expect(clip == ClipMeta(id: "clip-1", name: "doorbell (0:12)", file: "clip-1.m4a", duration: 1.5,
                                 created: Date(timeIntervalSince1970: 786_000_000),
                                 origin: ClipOrigin(kind: .file, name: "doorbell.wav")))
        #expect(rig.store.settings.choice(bucket: "codex", moment: .finished) == .clip("clip-1"))
        #expect(rig.model.route == .main)
        #expect(rig.model.draft == nil)
        #expect(FileManager.default.fileExists(atPath: export.dest.path))
        #expect(rig.model.row(for: codexFinished).detail == "Your file")
    }

    @Test func savingAToneClipCarriesAToneOrigin() async throws {
        let rig = Rig()
        rig.work.duration = 40
        rig.openPicker()
        rig.model.perform(.clipTone("ring/Night-Owl"))
        await rig.settle()
        #expect(rig.model.route == .clip(codexFinished))
        #expect(rig.work.inspected.last?.lastPathComponent == "Night-Owl.m4r")
        rig.model.perform(.saveDraft)
        let clip = try #require(rig.store.settings.clips.first)
        #expect(clip.origin == ClipOrigin(kind: .tone, name: "Night Owl"))
        #expect(clip.name == "Night Owl (0:00)")
        #expect(rig.store.settings.choice(bucket: "codex", moment: .finished) == .clip("clip-1"))
        #expect(rig.model.row(for: codexFinished).detail == "Built-in")
    }

    @Test func savingASearchResultCarriesPreviewAttributionAndDeletesTheDownload() async throws {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("come together")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(.searchResult(1001))
        await rig.settle()
        let download = try #require(rig.model.draft).source
        #expect(FileManager.default.fileExists(atPath: download.path))
        rig.model.perform(.saveDraft)
        let clip = try #require(rig.store.settings.clips.first)
        #expect(clip.origin.kind == .preview)
        #expect(clip.origin.track == "Come Together")
        #expect(clip.origin.artist == "The Beatles")
        #expect(clip.origin.store == "https://music.apple.com/us/album/come-together/1?i=1001")
        #expect(clip.name == "Come Together (0:00)")
        #expect(rig.model.row(for: codexFinished).detail == "The Beatles · Apple Music preview")
        #expect(!FileManager.default.fileExists(atPath: download.path))
    }

    @Test func savingALibrarySongWithALocalFileIsAFileClip() async throws {
        let rig = Rig()
        let local = rig.dir.appendingPathComponent("Come Together.m4a")
        let song = rig.song(local: local)
        await rig.openLibrary(songs: [song])
        rig.model.perform(.librarySong(song.id))
        await rig.settle()
        rig.model.perform(.saveDraft)
        let clip = try #require(rig.store.settings.clips.first)
        #expect(clip.origin.kind == .file)
        #expect(clip.origin.track == "Come Together" && clip.origin.artist == "The Beatles")
        #expect(clip.name == "Come Together (0:00)")
        #expect(rig.work.exports.first?.source == local)
    }

    @Test func anExportFailureStaysInTheEditorWithTheMessage() async throws {
        let rig = try await editor { $0.exportError = ClipError.writeFailed }
        rig.model.perform(.saveDraft)
        #expect(rig.model.route == .clip(codexFinished))
        #expect(rig.model.draft != nil)
        #expect(rig.model.status == SettingsStatus(text: ClipError.writeFailed.message, isError: true))
        #expect(rig.store.settings.clips.isEmpty)
        #expect(rig.store.settings.choices.isEmpty)
    }

    @Test func anUnknownExportErrorReadsAsAWriteFailure() async throws {
        let rig = try await editor { $0.exportError = LibraryBoom() }
        rig.model.perform(.saveDraft)
        #expect(rig.model.status.text == ClipError.writeFailed.message)
    }

    @Test func backFromTheEditorReturnsToThePickerAndDropsTheDraft() async throws {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(.searchResult(1001))
        await rig.settle()
        let download = try #require(rig.model.draft).source
        rig.model.perform(.back)
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.tab == .search)
        #expect(rig.model.draft == nil)
        #expect(!FileManager.default.fileExists(atPath: download.path))
        #expect(rig.store.settings.clips.isEmpty)
    }

    @Test func openingAnotherDraftDeletesTheFirstDownload() async throws {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.tab(.search))
        rig.model.setQuery("x")
        rig.model.perform(.submitSearch)
        await rig.settle()
        rig.model.perform(.searchResult(1001))
        await rig.settle()
        let first = try #require(rig.model.draft).source
        rig.model.perform(.back)
        rig.model.perform(.searchResult(1003))
        await rig.settle()
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: try #require(rig.model.draft).source.path))
    }

    @Test(arguments: [SettingsAction.open, .openHooks])
    func aDraftCanBeResumedFromItsSoundSlot(reopen: SettingsAction) async throws {
        let rig = Rig()
        rig.openPicker()
        let model = rig.model
        model.perform(.tab(.search))
        model.setQuery("x")
        model.perform(.submitSearch)
        await rig.settle()
        model.perform(.searchResult(1001))
        await rig.settle()
        model.adjustClip(.length, .decrease)
        let before = try #require(model.draft)
        #expect(before.disposable && FileManager.default.fileExists(atPath: before.source.path))

        model.islandClosed()
        model.perform(reopen)
        #expect(model.route == (reopen == .open ? .root : .hooks))
        if reopen == .openHooks { model.perform(.back) }
        model.perform(.saveDraft)
        model.perform(.playDraft)
        model.dragWindow(.began, 0.5)
        model.dragWindow(.ended, 0.5)
        #expect(model.draft == nil && !model.holdsOpen)
        #expect(rig.work.exports.isEmpty && rig.player.previews.isEmpty)

        model.perform(.openPage(.sounds))
        model.perform(.editSlot(claudeAttention))
        #expect(model.route == .picker(claudeAttention))
        model.perform(.back)
        model.perform(.editSlot(codexFinished))
        #expect(model.route == .clip(codexFinished) && model.draft == before)
        #expect(model.keyFocus == .clipControl(.start))
        #expect(FileManager.default.fileExists(atPath: before.source.path))

        model.perform(.back)
        #expect(model.route == .picker(codexFinished) && model.draft == nil)
        #expect(!FileManager.default.fileExists(atPath: before.source.path))
    }

    @Test func openingConnectionsFromTheClipEditorKeepsTheDraft() async throws {
        let rig = Rig()
        rig.openPicker()
        let model = rig.model
        model.perform(.tab(.search))
        model.setQuery("x")
        model.perform(.submitSearch)
        await rig.settle()
        model.perform(.searchResult(1001))
        await rig.settle()
        model.adjustClip(.length, .decrease)
        let before = try #require(model.draft)
        #expect(before.disposable && model.route == .clip(codexFinished) && model.isShown)
        model.perform(.playDraft)
        rig.player.calls.removeAll()

        model.perform(.openHooks)
        #expect(model.route == .hooks && model.isShown)
        #expect(rig.player.calls == [.stop])
        #expect(FileManager.default.fileExists(atPath: before.source.path))
        model.perform(.back)
        model.perform(.openPage(.sounds))
        #expect(model.row(for: codexFinished).draftLabel == "Unsaved clip")
        model.perform(.editSlot(codexFinished))
        #expect(model.route == .clip(codexFinished) && model.draft == before)

        model.perform(.back)
        #expect(!FileManager.default.fileExists(atPath: before.source.path))
    }

    @Test func anotherSlotKeepsItsOwnUnsavedClipAndDownload() async throws {
        let rig = Rig()
        let model = rig.model
        let assigned = model.row(for: codexFinished)

        func downloadClip(_ result: Int) async throws -> ClipDraft {
            model.perform(.tab(.search))
            model.setQuery("x")
            model.perform(.submitSearch)
            await rig.settle()
            model.perform(.searchResult(result))
            await rig.settle()
            return try #require(model.draft)
        }

        rig.openPicker()
        let first = try await downloadClip(1001)
        model.islandClosed()
        model.perform(.open)
        model.perform(.openPage(.sounds))
        let row = model.row(for: codexFinished)
        #expect(row.sound == assigned.sound && row.detail == assigned.detail)
        #expect(row.draftLabel == "Unsaved clip")
        #expect(row.accessibilityLabel == "\(assigned.accessibilityLabel), Unsaved clip")
        #expect(model.row(for: claudeAttention).draftLabel == nil)
        model.perform(.editSlot(claudeAttention))
        #expect(model.route == .picker(claudeAttention))
        let second = try await downloadClip(1003)
        #expect(second.slot == claudeAttention && first.disposable && second.disposable && second.source != first.source)
        #expect(FileManager.default.fileExists(atPath: first.source.path))
        #expect(FileManager.default.fileExists(atPath: second.source.path))

        model.perform(.saveDraft)
        #expect(!FileManager.default.fileExists(atPath: second.source.path))
        #expect(model.row(for: claudeAttention).draftLabel == nil)
        model.perform(.editSlot(codexFinished))
        #expect(model.draft == first)
        #expect(model.row(for: codexFinished).sound == assigned.sound)

        model.perform(.back)
        #expect(!FileManager.default.fileExists(atPath: first.source.path))
        #expect(model.row(for: codexFinished).draftLabel == nil)
    }

    @Test func aLateWaveformCompletesForItsSuspendedSlot() async throws {
        let rig = Rig()
        let model = rig.model
        let first = rig.dir.appendingPathComponent("first.wav")
        let second = rig.dir.appendingPathComponent("second.wav")
        let (started, didStart) = AsyncStream<URL>.makeStream()
        let (release, mayFinish) = AsyncStream<Void>.makeStream()
        defer { mayFinish.finish() }
        rig.work.beforeWaveform = { source in
            didStart.yield(source)
            if source == first {
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
        }

        rig.openPicker()
        model.perform(.chooseFile)
        model.fileChosen(first)
        var waveforms = started.makeAsyncIterator()
        let startedFirst = await waveforms.next()
        #expect(startedFirst == first && model.draft?.loadingWaveform == true)
        model.islandClosed()
        model.perform(.open)
        model.perform(.openPage(.sounds))
        model.perform(.editSlot(claudeAttention))
        model.perform(.chooseFile)
        model.fileChosen(second)
        let startedSecond = await waveforms.next()
        #expect(startedSecond == second && model.route == .clip(claudeAttention))

        mayFinish.finish()
        await rig.settle()
        #expect(model.draft?.source == second && model.draft?.waveform != nil)
        model.perform(.back)
        model.perform(.back)
        model.perform(.editSlot(codexFinished))
        #expect(model.draft?.source == first && model.draft?.waveform != nil && model.draft?.loadingWaveform == false)
    }

    @Test func fractionsDescribeTheWindowAndStrips() async throws {
        let rig = try await editor(seconds: 60)
        let d = try #require(rig.model.draft)
        #expect(d.windowFractions.start == 0)
        #expect(abs(d.windowFractions.end - 0.05) < 1e-9)
        #expect(d.viewportFractions.start == 0)
        #expect(abs(d.viewportFractions.end - 0.5) < 1e-9)
        #expect(abs(d.lengthFraction - (1.5 - 0.3) / 2.7) < 1e-9)
        #expect(d.fadeFraction == 0)
        #expect(d.columns(10).count == 10)
        #expect(d.columns(10, overview: true).count == 10)
    }

    @Test func realAudioGoesThroughInspectExportAndWaveform() async throws {
        let rig = Rig()
        let audio = try AudioFixtures.directory()
        let source = try AudioFixtures.tone(in: audio, name: "beep.wav", seconds: 2)
        let live = SettingsModel(
            store: rig.store, tones: rig.model.tones, player: rig.player, search: rig.fetch.search,
            libraries: [], previewsDir: rig.previews, makeID: { "real-1" }, effect: { _ in })
        live.perform(.open)
        live.perform(.editSlot(codexFinished))
        live.perform(.chooseFile)
        live.fileChosen(source)
        await live.settled()
        let d = try #require(live.draft)
        #expect(d.error == nil)
        #expect(abs(d.duration - 2) < 0.01)
        #expect(d.waveform?.peaks.isEmpty == false)

        live.perform(.saveDraft)
        let clip = try #require(rig.store.settings.clips.first)
        let file = rig.store.clipsDir.appendingPathComponent(clip.file)
        #expect(clip.id == "real-1")
        #expect(abs(try AudioFixtures.duration(of: file).seconds - 1.5) < 0.05)
        #expect(abs(clip.duration - 1.5) < 0.05)
    }

    @Test func aTextFileNamedAsAudioIsRefusedByTheRealInspector() async throws {
        let rig = Rig()
        let dir = try AudioFixtures.directory()
        let fake = dir.appendingPathComponent("song.m4a")
        try Data("not audio".utf8).write(to: fake)
        let live = SettingsModel(
            store: rig.store, tones: rig.model.tones, player: rig.player, search: rig.fetch.search,
            libraries: [], previewsDir: rig.previews, effect: { _ in })
        live.perform(.open)
        live.perform(.editSlot(codexFinished))
        live.perform(.chooseFile)
        live.fileChosen(fake)
        await live.settled()
        #expect(live.draft?.error == .unreadable)
    }
}

// MARK: - Holds

@Suite struct SettingsHoldTests {
    @Test func textFocusSetsAndClearsOnceEach() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setTextFocused(true)
        #expect(rig.model.holdsOpen && rig.model.textFocused)
        rig.model.setTextFocused(true)                       // no change, no second effect
        rig.model.setTextFocused(false)
        #expect(!rig.model.holdsOpen)
        #expect(rig.effects.count(.holdChanged) == 2)
    }

    @Test func aDragHoldsFromBeganToEnded() {
        let rig = Rig()
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.effects.list.removeAll()
        rig.model.dragVolume(.began, 0.4)
        #expect(rig.model.holdsOpen && rig.model.dragging)
        rig.model.dragVolume(.changed, 0.6)
        #expect(rig.model.holdsOpen)
        #expect(rig.effects.count(.holdChanged) == 1)
        rig.model.dragVolume(.ended, 0.6)
        #expect(!rig.model.holdsOpen)
        #expect(rig.effects.count(.holdChanged) == 2)
    }

    @Test func choosingAFileHoldsUntilItReturns() {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.chooseFile)
        #expect(rig.model.holdsOpen && rig.model.choosingFile)
        #expect(rig.effects.list == [.holdChanged, .chooseFile])   // the hold is up before the chooser
        rig.model.perform(.chooseFile)                       // already up: no second chooser
        #expect(rig.effects.count(.chooseFile) == 1)
    }

    @Test func cancellingTheChooserClearsTheHoldAndChangesNothingElse() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setQuery("keep")
        rig.model.perform(.chooseFile)
        rig.effects.list.removeAll()
        rig.model.fileChosen(nil)
        #expect(!rig.model.holdsOpen)
        #expect(rig.effects.list == [.holdChanged])
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.query == "keep")
        #expect(rig.model.draft == nil)
        #expect(rig.work.inspected.isEmpty)
    }

    @Test func aChosenFileClearsTheHoldAndOpensTheEditor() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.chooseFile)
        rig.model.fileChosen(URL(fileURLWithPath: "/tmp/a.wav"))
        #expect(!rig.model.holdsOpen)
        await rig.settle()
        #expect(rig.model.route == .clip(codexFinished))
    }

    @Test func aStrayChooserAnswerIsIgnored() async {
        let rig = Rig()
        rig.openPicker()
        rig.model.fileChosen(URL(fileURLWithPath: "/tmp/a.wav"))
        await rig.settle()
        #expect(rig.model.draft == nil)
        #expect(rig.effects.list.isEmpty)
    }

    @Test func islandClosedStopsThePreviewDropsFocusAndKeepsTheRoute() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setTextFocused(true)
        rig.player.calls.removeAll()
        rig.model.islandClosed()
        #expect(rig.player.calls == [.stop])
        #expect(!rig.model.textFocused && !rig.model.dragging && !rig.model.holdsOpen)
        #expect(rig.model.route == .picker(codexFinished))
        #expect(rig.model.displayVolume == rig.store.settings.volume)
    }

    @Test func leavingARouteDropsFocusAndAnyDrag() {
        let rig = Rig()
        rig.openPicker()
        rig.model.setTextFocused(true)
        rig.model.perform(.back)
        #expect(!rig.model.textFocused)
        #expect(rig.effects.count(.holdChanged) == 2)
    }

    @Test func theChooserSurvivesTheIslandClosing() {
        let rig = Rig()
        rig.openPicker()
        rig.model.perform(.chooseFile)
        rig.model.islandClosed()
        #expect(rig.model.choosingFile)
    }
}

// MARK: - Volume

@Suite struct SettingsVolumeTests {
    @Test func dragShowsTheVolumeButSavesOnRelease() throws {
        let rig = Rig()
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.model.dragVolume(.began, 0.2)
        rig.model.dragVolume(.changed, 0.8)
        #expect(rig.model.displayVolume == 0.8)
        #expect(rig.store.settings.volume == 0.35)
        #expect(rig.player.previews.isEmpty)
        rig.model.dragVolume(.ended, 0.8)
        #expect(rig.store.settings.volume == 0.8)
        #expect(rig.model.displayVolume == 0.8)
        #expect(rig.player.previews == [.choice(.builtin("system/Glass"), .attention)])
    }

    @Test(arguments: [(-1.0, 0.0), (0.456, 0.46), (2.0, 1.0)])
    func theVolumeIsClampedAndRounded(f: Double, expected: Double) {
        let rig = Rig()
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.model.dragVolume(.began, f)
        rig.model.dragVolume(.ended, f)
        #expect(abs(rig.store.settings.volume - expected) < 1e-9)
    }

    @Test func releasePlaysTheDefaultWhenClaudesChoiceIsGone() {
        let rig = Rig()
        rig.store.update { $0.set(.builtin("system/Gone"), bucket: "claude", moment: .attention) }
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        rig.model.dragVolume(.began, 0.5)
        rig.model.dragVolume(.ended, 0.5)
        #expect(rig.player.previews == [.choice(.builtin("system/Glass"), .attention)])
    }

    @Test func aVolumeDragCannotWriteAfterLeavingSoundsOrClosingSettings() {
        let rig = Rig()
        let model = rig.model
        model.perform(.open)
        model.perform(.openPage(.sounds))
        model.dragVolume(.began, 0)
        #expect(model.displayVolumePercent == 0 && model.holdsOpen)
        model.perform(.back)
        model.perform(.openPage(.appearance))
        model.dragVolume(.changed, 0)
        model.dragVolume(.ended, 0)
        model.dragVolume(.began, 0)
        #expect(!model.holdsOpen && model.displayVolumePercent == 35)

        model.perform(.back)
        model.perform(.openPage(.sounds))
        model.dragVolume(.ended, 0)
        model.dragVolume(.began, 0)
        model.islandClosed()
        model.dragVolume(.ended, 0)
        model.perform(.open)
        model.perform(.openPage(.sounds))
        model.dragVolume(.ended, 0)
        #expect(!model.holdsOpen && model.displayVolumePercent == 35)
        #expect(rig.store.settings.volume == 0.35)
        #expect(rig.player.previews.isEmpty)
    }

    @Test(arguments: [0.0, 0.67])
    func paletteAndLightKeepTheSavedVolumeForEveryAgent(volume: Double) throws {
        let rig = Rig()
        rig.store.update { $0.volume = volume }
        let file = rig.dir.appendingPathComponent("sound-settings.json")
        let saved = try Data(contentsOf: file)
        let store = SoundSettingsStore(file: file, legacySound: { nil })
        let output = RecordingOutput()
        let clock = Clock()
        let tones = rig.model.tones
        let player = SoundPlayer(store: store, library: tones, output: output, now: { clock.t })
        let model = SettingsModel(store: store, tones: tones, player: player, search: rig.fetch.search,
                                  libraries: [], previewsDir: rig.previews, appearance: IslandAppearance(.classic),
                                  effect: { _ in })
        model.perform(.open)
        model.perform(.openPage(.appearance))
        model.perform(.appearance(.palette(.ember)))
        model.dragAppearanceLight(.began, 0)
        model.dragAppearanceLight(.ended, 0)
        #expect(model.appearance.preferences.palette == .ember)
        #expect(model.appearance.preferences.light.rawValue == 10)
        #expect(store.settings.enabled && store.settings.volume == volume)
        #expect(try Data(contentsOf: file) == saved)
        #expect(output.plays.isEmpty)

        let buckets = SoundAgent.buckets()
        for agent in buckets {
            player.play(agent: agent, moment: .attention)
            clock.t += 20
        }
        #expect(output.plays.map(\.volume) == Array(repeating: Float(volume), count: buckets.count))

        model.perform(.back)
        let summary = SystemRows.rootRows(model.systemState).first { $0.kind == .sounds }
        #expect(summary?.value == (volume == 0 ? "Muted" : "67%"))
        model.perform(.openPage(.sounds))
        #expect(model.displayVolumePercent == (volume == 0 ? 0 : 67))
        output.events.removeAll()
        model.dragVolume(.began, 0.83)
        #expect(model.displayVolumePercent == 83)
        #expect(output.plays.isEmpty)
        model.dragVolume(.ended, 0.83)
        #expect(output.plays.map(\.volume) == [0.83])
        #expect(SoundSettingsStore(file: file, legacySound: { nil }).settings.volume == 0.83)
    }

    @Test func aTinyNonzeroStoredVolumeHasANonzeroReadout() {
        let rig = Rig()
        rig.store.update { $0.volume = 0.001 }
        #expect(rig.model.displayVolumePercent == 1)
        #expect(!rig.model.systemState.soundsAtZero)
    }
}

// MARK: - Row text, layout, demo

@Suite struct SettingsRowsTests {
    @Test(arguments: [
        (0.0, "0:00"), (42.3, "0:42"), (59.99, "0:59"), (60, "1:00"), (125.7, "2:05"), (-3, "0:00"),
    ])
    func clockFloors(t: Double, expected: String) {
        #expect(SettingsRows.clock(t) == expected)
    }

    @Test func rangeShowsTheWindowWithAnEnDash() {
        #expect(SettingsRows.range(ClipSpec(start: 42.3, length: 1.8, fade: 0.08)) == "0:42.3 \u{2013} 0:44.1")
        #expect(SettingsRows.range(ClipSpec(start: 0, length: 3, fade: 0)) == "0:00.0 \u{2013} 0:03.0")
        #expect(SettingsRows.range(ClipSpec(start: 59.5, length: 1, fade: 0)) == "0:59.5 \u{2013} 1:00.5")
    }

    @Test(arguments: [
        (ClipOrigin(kind: .preview, track: "T", artist: "Miles Davis"), "Miles Davis · Apple Music preview"),
        (ClipOrigin(kind: .preview, track: "T", artist: ""), "Apple Music preview"),
        (ClipOrigin(kind: .preview, track: "T", artist: nil), "Apple Music preview"),
        (ClipOrigin(kind: .preview, track: "T", artist: "   "), "Apple Music preview"),
        (ClipOrigin(kind: .file, name: "a.wav"), "Your file"),
        (ClipOrigin(kind: .file, name: "a.m4a", track: "So What", artist: "Miles Davis"), "Miles Davis"),
        (ClipOrigin(kind: .file, name: "a.m4a", track: "So What", artist: " "), "Your file"),
        (ClipOrigin(kind: .tone, name: "Bell"), "Built-in"),
    ])
    func sourceDetailNamesWhereAClipCameFrom(origin: ClipOrigin, expected: String) {
        #expect(SettingsRows.sourceDetail(origin) == expected)
    }

    @Test func headingIsTheTrackOrTheFilesOwnName() {
        func draft(_ origin: ClipOrigin, title: String) -> ClipDraft {
            ClipDraft(slot: codexFinished, source: URL(fileURLWithPath: "/tmp/x.m4a"), duration: 30, origin: origin,
                      title: title, saveName: title, spec: ClipSpec(start: 0, length: 1.5, fade: 0.08), disposable: false)
        }
        let preview = SettingsRows.heading(draft(
            ClipOrigin(kind: .preview, track: "Blue in Green", artist: "Miles Davis"), title: "Blue in Green, Miles Davis"))
        #expect(preview == ("Blue in Green", "Miles Davis · Apple Music preview", false))
        let file = SettingsRows.heading(draft(ClipOrigin(kind: .file, name: "doorbell.wav"), title: "doorbell.wav"))
        #expect(file == ("doorbell.wav", "Your file", true))
        let song = SettingsRows.heading(draft(
            ClipOrigin(kind: .file, name: "x.m4a", track: "So What", artist: "Miles Davis"), title: "So What, Miles Davis"))
        #expect(song == ("So What", "Miles Davis", false))
        let tone = SettingsRows.heading(draft(ClipOrigin(kind: .tone, name: "Night Owl"), title: "Night Owl"))
        #expect(tone == ("Night Owl", "Built-in", false))
    }

    @Test func aSlotsAccessibilityLabelNamesTheSoundAndItsMeta() {
        let row = SlotRow(slot: codexFinished, moment: "Finished", sound: "Blue in Green (0:42)",
                          detail: "Miles Davis · Apple Music preview", missing: false)
        #expect(row.accessibilityLabel == "Codex, Finished, Blue in Green (0:42), Miles Davis · Apple Music preview")
        let tone = SlotRow(slot: codexFinished, moment: "Finished", sound: "Bottle", detail: "", missing: false)
        #expect(tone.accessibilityLabel == "Codex, Finished, Bottle")
    }

    @Test func contextLabels() {
        #expect(SettingsRows.context(codexFinished) == "Codex · Finished")
        #expect(SettingsRows.useLabel(codexFinished) == "Use for Codex · Finished")
        #expect(SettingsRows.context(SoundSlot(bucket: "other", moment: .attention)) == "Other agents · Needs you")
        #expect(SettingsRows.headerContext(.main) == "")
        #expect(SettingsRows.headerContext(.clip(codexFinished)) == "Codex · Finished")
    }

    @Test func messagesForEveryError() {
        for e in [PreviewError.offline, .rateLimited, .http(500), .badResponse, .badHost, .tooLarge] {
            #expect(!SettingsRows.message(for: e).isEmpty)
        }
        #expect(SettingsRows.message(for: PreviewError.http(500)).contains("500"))
        #expect(SettingsRows.message(for: ClipError.protected) == ClipError.protected.message)
        #expect(SettingsRows.message(for: LibraryBoom()) == "Something went wrong. Try again.")
    }
}

@Suite struct SettingsMetricsTests {
    @Test func theMainPageScrollsOnceFourSectionsAreListed() {
        let sections = SoundAgent.buckets().count
        #expect(sections == 4)
        #expect(SettingsMetrics.mainHeight(sections: 3) + SettingsMetrics.pageFoot <= SettingsLayout.full, "three still fit")
        #expect(SettingsMetrics.mainHeight(sections: sections) + SettingsMetrics.pageFoot > SettingsLayout.full)
        #expect(SettingsMetrics.mainHeight(sections: sections) > 0)
    }

    @Test func theEditorFitsWithAndWithoutTheOverview() {
        #expect(SettingsMetrics.clipHeight(showsOverview: true) <= SettingsLayout.full)
        #expect(SettingsMetrics.clipHeight(showsOverview: false) < SettingsMetrics.clipHeight(showsOverview: true))
    }

    @Test func thePickerKeepsARoomyList() {
        #expect(SettingsMetrics.pickerListHeight >= SettingsMetrics.rowHeight * 12)
        #expect(SettingsMetrics.pickerListHeight < SettingsLayout.full)
        // The segmented control and the field sit above it: the list starts at y 80.
        #expect(SettingsMetrics.pickerListTop == 80)
    }

    @Test func threeSectionsAreFourHundredSeventyTwoAndTheFootMakesThemTheFullBody() {
        #expect(SettingsMetrics.mainHeight(sections: 3) == 472)
        #expect(SettingsMetrics.mainHeight(sections: 3) + SettingsMetrics.pageFoot == SettingsLayout.full)
        #expect(SettingsMetrics.mainHeight(sections: 4) == 600, "88 for the master rows and 128 for each section")
        // The editor keeps room for a notice above its buttons.
        #expect(SettingsMetrics.clipHeight(showsOverview: true) + SettingsMetrics.statusHeight <= SettingsLayout.full)
    }

    @Test func theCommonPageHeightsAre216And488AndTheAppearanceEditorFitsThePanel() {
        #expect(SettingsLayout.compact == 216)
        #expect(SettingsLayout.full == 488)
        #expect(SettingsLayout.height == SettingsLayout.appearance + SettingsLayout.customGradientEditor)
        #expect(SettingsLayout.compact < SettingsLayout.full)
    }
}

@Suite struct SettingsAntigravitySoundsTests {
    private let agyFinished = SoundSlot(bucket: "agy", moment: .finished)
    private let otherFinished = SoundSlot(bucket: "other", moment: .finished)

    @Test func theMainPageListsEveryKnownAgentThenOtherAgents() {
        let rig = Rig()
        rig.model.perform(.open)
        rig.model.perform(.openPage(.sounds))
        let rows = rig.model.keyRows
        #expect(rows.first == .toggleEnabled)
        #expect(rows.dropFirst().count == 4 * SoundMoment.allCases.count)
        let buckets = rows.dropFirst().compactMap { action -> String? in
            if case .editSlot(let slot) = action { slot.bucket } else { nil }
        }
        #expect(Array(Set(buckets)).sorted() == ["agy", "claude", "codex", "other"])
        #expect(buckets == ["claude", "codex", "agy", "other"].flatMap { Array(repeating: $0, count: 3) })
        #expect(rig.model.slotKeyRows == Array(rows.dropFirst()), "the list's rows are the slot rows")
        #expect(rig.model.pageHeight == SettingsLayout.full, "the page stays the full body and scrolls")
    }

    @Test func theKeyRowsFollowTheRoster() {
        let rig = Rig()
        rig.model.updateSystem { $0.roster = [.claude, .codex] }
        #expect(rig.model.slotKeyRows.count == 3 * SoundMoment.allCases.count)
        #expect(!rig.model.slotKeyRows.contains(.editSlot(agyFinished)))
    }

    @Test func theDefaultRowNamesTheInheritedSoundAndTheSlotKeepsFollowingIt() {
        let rig = Rig()
        rig.openPicker(agyFinished)
        #expect(rig.model.defaultName(for: agyFinished) == "Bottle")
        rig.store.update { $0.set(.builtin("system/Pop"), bucket: "other", moment: .finished) }
        #expect(rig.model.defaultName(for: agyFinished) == "Pop")
        #expect(rig.model.usesDefault(agyFinished))
        #expect(rig.model.row(for: agyFinished).sound == "Pop")
        rig.model.perform(.previewPicker(.defaultSound))
        #expect(rig.player.previews == [.choice(.builtin("system/Pop"), .finished)])
        #expect(rig.store.settings.choices["agy"] == nil, "looking at it saves nothing")
    }

    @Test func claudeAndCodexDefaultsIgnoreOther() {
        let rig = Rig()
        rig.store.update { $0.set(.builtin("system/Funk"), bucket: "other", moment: .finished) }
        rig.openPicker(codexFinished)
        #expect(rig.model.defaultName(for: codexFinished) == "Pop")
    }

    @Test func choosingForAntigravityLeavesOtherAgentsAlone() {
        let rig = Rig()
        rig.openPicker(agyFinished)
        rig.model.perform(.choose(.builtin("system/Glass")))
        #expect(rig.store.settings.choices["agy"]?["finished"] == .builtin("system/Glass"))
        #expect(rig.store.settings.choices["other"] == nil)
        #expect(rig.model.row(for: otherFinished).sound == "Bottle")
        #expect(!rig.model.usesDefault(agyFinished))
        rig.model.perform(.resetSlot(agyFinished))
        #expect(rig.store.settings.choices["agy"] == nil, "sparse again: the key goes")
    }

    @Test func aGoneClipInheritedFromOtherShowsAndPlaysTheSharedDefault() throws {
        let rig = Rig()
        try rig.addClip("gone", onDisk: false)
        rig.store.update { $0.set(.clip("gone"), bucket: "other", moment: .finished) }
        let row = rig.model.row(for: agyFinished)
        #expect(row.missing)
        #expect(row.sound == "Bottle", "the shared default, not the clip that is gone")
        rig.model.perform(.open)
        rig.model.perform(.playSlot(agyFinished))
        #expect(rig.player.previews == [.choice(.builtin("system/Bottle"), .finished)])
    }

    @Test func aSilentOtherSlotKeepsAnInheritingAntigravitySlotSilent() {
        let rig = Rig()
        rig.store.update { $0.set(SoundChoice.none, bucket: "other", moment: .error) }
        #expect(rig.model.row(for: SoundSlot(bucket: "agy", moment: .error)).sound == "None")
    }

    @Test func theCrumbNamesAntigravity() {
        #expect(SettingsRows.crumb(agyFinished) == "Antigravity · Finished")
        #expect(SettingsRows.crumb(agyFinished, short: true) == "Antigravity · Finished")
        #expect(SettingsRows.crumb(otherFinished, short: true) == "Other · Finished")
        #expect(SettingsRows.clipAssignment(agyFinished) == "Antigravity · Finished")
    }
}

@Suite struct SettingsDemoTests {
    @Test func everyRouteBuilds() throws {
        let slot = codexFinished
        for route in [SettingsRoute.main, .picker(slot), .clip(slot)] {
            let m = SettingsModel.demo(route: route)
            #expect(m.route == route)
            #expect(m.isShown)
        }
        let main = SettingsModel.demo(route: .main)
        let rows = SoundAgent.buckets().flatMap { b in SoundMoment.allCases.map { main.row(for: SoundSlot(bucket: b, moment: $0)) } }
        let details = rows.map(\.detail)
        #expect(details.contains("Miles Davis · Apple Music preview") && details.contains("Your file"))
        #expect(rows.contains { $0.sound == "None" && $0.detail.isEmpty })
        #expect(rows.allSatisfy { !$0.missing })
    }

    @Test func everyDemoStateBuildsItsModel() {
        let states = SettingsDemoState.allCases
        #expect(states.count == 30)
        #expect(Set(states.map(\.fileName)).count == states.count)
        for state in states {
            let m = SettingsModel.demo(state)
            #expect(m.isShown, "\(state)")
            #expect(m.route != nil, "\(state)")
        }
        #expect(SettingsModel.demo(.clipError).draft?.error != nil)
        #expect(SettingsModel.demo(.clipLoading).draft?.loadingWaveform == true)
        #expect(SettingsModel.demo(.searchNone).search.results.isEmpty)
        #expect(SettingsModel.demo(.searchNone).status.text.isEmpty)
        // A failed search: no list, no stale results, and the reason in the status line.
        let failed = SettingsModel.demo(.searchFailed)
        #expect(failed.search.phase == .failed && failed.search.results.isEmpty)
        #expect(failed.status.isError && !failed.status.text.isEmpty)
        #expect(failed.tab == .search)
        #expect(SettingsModel.demo(.mainOff).row(for: SoundSlot(bucket: "other", moment: .attention)).missing)
        let zero = SettingsModel.demo(.mainZero)
        #expect(zero.settings.enabled && zero.displayVolumePercent == 0)
    }

    @Test func theNotSavedDemoShowsTheFailedSaveOnTheSoundsPage() {
        let model = SettingsModel.demo(.mainNotSaved)
        #expect(model.route == .main)
        #expect(model.status == SettingsStatus(text: "\(SettingsRows.soundsNotSaved)\nLast silent alert · Finished · Repeat alert skipped",
                                               isError: true))
        #expect(SettingsModel.demo(.main).status.text.isEmpty)
    }

    @Test func soundCheckDemoShowsBothResultsAndHoversThePlayAction() {
        let state = SettingsDemoState.mainSoundCheck
        let model = SettingsModel.demo(state)
        let text = """
            Last silent alert · Finished · Play sounds is off
            Finished check · Effective volume 21% · Sent to audio output
            """
        #expect(model.route == .main)
        #expect(!model.settings.enabled)
        #expect(model.status == SettingsStatus(text: text, isError: false))
        #expect(state.hover == .playSlot(codexFinished))
    }

    @Test(arguments: [SettingsDemoState.filesDeleteConfirm, .filesDeleteFailure])
    func theSavedClipDeletionDemoShowsTheSharedClipAndStartsOnCancel(state: SettingsDemoState) throws {
        let model = SettingsModel.demo(state)
        let deletion = try #require(model.clipDeletion)
        #expect(model.route == .picker(codexFinished))
        #expect(model.tab == .files)
        #expect(deletion.clip.id == "demo-file")
        #expect(deletion.assignments.count == 4)
        #expect(model.keyFocus == .cancelClipDeletion)
        #expect(model.clipDeletionFailure == (state == .filesDeleteFailure ? .removeFailed : nil))
    }

    @Test func theBuiltInPageHasFixedTones() {
        let m = SettingsModel.demo(route: .picker(codexFinished))
        #expect(m.toneSections().map(\.title) == ["Classic", "Alert tones", "Ringtones · first 3 s"])
        #expect(m.toneSections()[0].tones.map(\.name).contains("Glass"))
    }

    @Test func theLibraryAndSearchPagesHaveData() {
        let lib = SettingsModel.demo(route: .picker(codexFinished), tab: .library("appleMusic"))
        #expect(lib.libraryState("appleMusic").phase == .ready)
        #expect(lib.visibleSongs("appleMusic").count == 11)
        #expect(lib.libraryState("appleMusic").playlists.count == 6)
        #expect(lib.songNote("appleMusic", lib.visibleSongs("appleMusic")[5]) == "No preview")
        let search = SettingsModel.demo(route: .picker(codexFinished), tab: .search)
        #expect(search.search.results.count == 4)
        #expect(search.query == "blue in green")
    }

    @Test func theEditorPageHasAWaveformAndAttribution() throws {
        let m = SettingsModel.demo(route: .clip(codexFinished))
        let d = try #require(m.draft)
        #expect(d.waveform?.peaks.count == 1500)
        #expect(d.isPreview && d.storeLink != nil)
        #expect(SettingsRows.range(d.spec) == "0:12.4 \u{2013} 0:14.2")
        #expect(d.columns(60).contains { $0 > 0 })
    }

    @Test func demoFilesArePrivateAndDisposingOneDemoLeavesItsNeighborIntact() throws {
        let fm = FileManager.default
        var model: SettingsModel? = SettingsModel.demo(route: .main)
        let directory = try #require(model?.store.clipsDir.deletingLastPathComponent())
        let neighbor = SettingsModel.demo(route: .main)
        let neighborDirectory = neighbor.store.clipsDir.deletingLastPathComponent()

        let parent = TestEnv.temporaryDirectory.resolvingSymlinksInPath().path
        #expect(directory.deletingLastPathComponent().resolvingSymlinksInPath().path == parent)
        #expect(neighborDirectory.deletingLastPathComponent().resolvingSymlinksInPath().path == parent)
        #expect(directory != neighborDirectory)
        #expect(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        let sections = try #require(model?.tones.sections)
        #expect(sections.allSatisfy { $0.root.url.path.hasPrefix(directory.path + "/") })
        let tone = try #require(model?.tones.tone("system/Glass"))
        #expect(tone.url.path.hasPrefix(directory.path + "/"))
        #expect(fm.fileExists(atPath: tone.url.path))
        #expect(fm.fileExists(atPath: directory.appendingPathComponent("Sounds/demo-file.m4a").path))
        #expect(model?.row(for: codexFinished).missing == false)

        model = nil
        #expect(!fm.fileExists(atPath: directory.path))
        withExtendedLifetime(neighbor) {
            #expect(fm.fileExists(atPath: neighborDirectory.appendingPathComponent("Sounds/demo-file.m4a").path))
        }
    }

    @Test func aRetainedDemoStoreKeepsItsFilesUntilItIsReleased() throws {
        var model: SettingsModel? = SettingsModel.demo(route: .main)
        let modelWasReleased = { [weak model] in model == nil }
        var store = model?.store
        let directory = try #require(store?.clipsDir.deletingLastPathComponent())
        let settingsFile = directory.appendingPathComponent("sound-settings.json")

        model = nil
        #expect(modelWasReleased())
        store?.update { $0.volume = 0.4 }
        let saved = try withExtendedLifetime(store) {
            try JSONDecoder().decode(SoundSettings.self, from: Data(contentsOf: settingsFile))
        }
        #expect(saved.volume == 0.4)

        store = nil
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}

// MARK: - Agents changes through the settings model

/// The Agents page's choices and switches reach the sub-model only through `SettingsModel.perform`,
/// the keyboard methods and `islandClosed`, so these run that path with a fake hook runner.
@MainActor @Suite struct AgentsSettingsViaSettingsModelTests {
    private let modelRow = HarnessRowID("claude.model")
    private let fast = HarnessRowID("claude.fast")

    private func rig() -> (SettingsModel, FakeHarnessRunner) {
        let fake = FakeHarnessRunner()
        let agents = AgentsSettingsModel(
            store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner), home: "/Users/you")
        let model = SettingsModel.demo(route: .agents(.home), agents: agents)
        agents.pageDidOpen()
        fake.answer(0, 0, harnessJSON(HarnessSnapshot(
            harness: AgentHarness.claude, version: "sha256:t",
            files: [HarnessFile(layer: .user, path: "/Users/you/.claude/settings.json", state: "ok")],
            readings: [HarnessReading(id: "claude.model", value: .string("fable"), origin: .user,
                                      layers: [HarnessLayerValue(layer: .user, value: .string("fable"))])])))
        return (model, fake)
    }

    private func writes(_ fake: FakeHarnessRunner) -> [[String]] {
        fake.calls.map(\.args).filter { $0.count > 1 && $0[1] == "write" }
    }

    private func opus(_ model: SettingsModel) -> Int {
        guard let snapshot = model.agents.snapshot, let setting = HarnessCatalog.setting("claude.model"),
              let index = HarnessCatalog.options(for: setting, instance: nil, in: snapshot)
                .firstIndex(where: { $0.value == .string("opus") }) else { return -1 }
        return index
    }

    @Test func aChoiceRowOpensItsPageThroughTheSettingsModel() {
        let (model, _) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        #expect(model.route == .agents(.list(modelRow)))
    }

    @Test func aPickAsksAndAConfirmWritesOnceThroughTheStore() throws {
        let (model, fake) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        model.perform(.agents(.pick(opus(model))))
        #expect(model.agents.question != nil)
        #expect(writes(fake).isEmpty, "a pick is not a write")
        model.perform(.agents(.confirm))
        let sent = try #require(writes(fake).last)
        #expect(sent.count == 3)
        let request = try #require(HarnessWriteRequest.decode(sent[2]))
        #expect(request.id == "claude.model" && request.value == .string("opus") && request.op == "set")
        model.perform(.agents(.confirm))
        #expect(writes(fake).count == 1, "the question is gone and a write is running")
    }

    @Test func aSwitchClickAsksOnItsTopicAndAConfirmWrites() throws {
        let (model, fake) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.toggle(fast)))
        #expect(model.agents.question?.row == fast)
        model.perform(.agents(.confirm))
        let request = try #require(writes(fake).last.flatMap { HarnessWriteRequest.decode($0[2]) })
        #expect(request.id == "claude.fast" && request.value == .bool(true))
    }

    @Test(arguments: [
        AgentsAction.pick(0), .confirm, .cancel, .toggle(HarnessRowID("claude.hooks")),
        .toggle(HarnessRowID("claude.model")), .toggle(HarnessRowID("codex.notifications")),
        .open(HarnessRowID("claude.hooks")), .pickFolder("/nowhere"),
    ])
    func anActionNoTargetDrawsIsDroppedAndWritesNothing(_ action: AgentsAction) {
        let (model, fake) = rig()
        let route = model.route
        model.perform(.agents(action))
        #expect(model.agents.question == nil && model.agents.saving == nil)
        #expect(writes(fake).isEmpty)
        #expect(model.route == route)
    }

    @Test func aChoiceActionOnAnotherPageOrAChoicePageThatIsNotOpenIsDropped() {
        let (model, fake) = rig()
        model.perform(.agents(.openFolder))
        model.perform(.agents(.pick(opus(model))))
        model.perform(.agents(.toggle(fast)))
        #expect(model.agents.question == nil, "the Folder page draws neither")
        model.perform(.back)
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        model.perform(.agents(.pick(opus(model))))
        model.perform(.back)  // Back closes the question and the page
        model.perform(.agents(.confirm))
        #expect(writes(fake).isEmpty)
    }

    @Test(arguments: ["claude.mode", "claude.allow", "claude.hooks", "claude.permissionRules"])
    func aPermissionOrRuleRowStaysReadOnly(_ id: String) {
        let (model, fake) = rig()
        model.perform(.agents(.toggle(HarnessRowID(id))))
        model.perform(.agents(.open(HarnessRowID(id))))
        model.perform(.agents(.confirm))
        #expect(model.agents.question == nil && model.agents.saving == nil)
        #expect(writes(fake).isEmpty)
    }

    @Test func returnOnTheAskedChoiceConfirmsAndOnAnotherChoiceDoesNot() {
        let (model, fake) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        let index = opus(model)
        #expect(model.activation(of: .agents(.pick(index))) == .agents(.pick(index)), "nothing asked yet")
        model.perform(.agents(.pick(index)))
        #expect(model.activation(of: .agents(.pick(index))) == .agents(.confirm))
        #expect(model.spaceAction(of: .agents(.pick(index))) == .agents(.confirm))
        #expect(model.activation(of: .agents(.pick(index + 1))) == .agents(.pick(index + 1)))
        #expect(writes(fake).isEmpty)
    }

    @Test func escapeAndLeftCloseTheQuestionBeforeTheyGoBack() {
        let (model, fake) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        model.perform(.agents(.pick(opus(model))))
        #expect(model.keyBack() == nil, "the question closed")
        #expect(model.agents.question == nil)
        #expect(model.keyBack() == .back, "then Back goes up")
        #expect(writes(fake).isEmpty)
    }

    @Test func movingTheHighlightClosesAQuestionThatBelongsToAnotherRow() {
        let (model, _) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        let index = opus(model)
        model.perform(.agents(.pick(index)))
        model.highlight(.agents(.pick(index)))
        #expect(model.agents.question != nil, "the asked row itself")
        model.highlight(.agents(.pick(index + 1)))
        #expect(model.agents.question == nil)
    }

    @Test func closingTheIslandClosesAnOpenQuestion() {
        let (model, fake) = rig()
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.toggle(fast)))
        #expect(model.agents.question != nil)
        model.islandClosed()
        #expect(model.agents.question == nil)
        model.perform(.agents(.confirm))
        #expect(writes(fake).isEmpty)
    }
}

// MARK: - Agent settings routing

/// Which action each page takes, where Back and the keys lead, and what the disclosure keeps.
@MainActor @Suite struct AgentsSettingsViaSettingsModelRoutingTests {
    private let modelRow = HarnessRowID("claude.model")
    private let fast = HarnessRowID("claude.fast")
    private let web = HarnessRowID("codex.web")
    private let server = HarnessRowID("codex.mcp", "linear")

    private func snapshot(_ harness: AgentHarness, _ readings: [HarnessReading]) -> HarnessSnapshot {
        HarnessSnapshot(harness: harness, version: "sha256:t",
                        files: [HarnessFile(layer: .user, path: "/Users/you/.\(harness.rawValue)/"
                            + (harness == .claude ? "settings.json" : "config.toml"), state: "ok")],
                        readings: readings)
    }

    private func held(_ id: String, _ value: HarnessValue, instance: String? = nil) -> HarnessReading {
        var reading = HarnessReading(id: id, instance: instance, value: value, origin: .user,
                                     layers: [HarnessLayerValue(layer: .user, value: value)])
        if instance != nil { reading.inUserFile = true }
        return reading
    }

    private var claude: HarnessSnapshot { snapshot(.claude, [held("claude.model", .string("fable"))]) }
    private var codex: HarnessSnapshot {
        snapshot(.codex, [held("codex.web", .string("cached")), held("codex.mcp", .bool(false), instance: "linear")])
    }

    /// The settings menu at its root over a store whose reads are answered here.
    private func rig(claude first: HarnessSnapshot? = nil,
                     codex second: HarnessSnapshot? = nil) -> (SettingsModel, FakeHarnessRunner) {
        let fake = FakeHarnessRunner()
        let agents = AgentsSettingsModel(
            store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner),
            folders: { ["/Users/you/work/site"] }, home: "/Users/you")
        let model = SettingsModel.demo(route: .root, agents: agents)
        agents.settingsDidOpen()
        fake.answer(0, 0, harnessJSON(first ?? claude))
        fake.answer(1, 0, harnessJSON(second ?? codex))
        return (model, fake)
    }

    /// Opens the page from the root row and answers its forced read.
    private func enter(_ model: SettingsModel, _ fake: FakeHarnessRunner) {
        model.perform(.openPage(.agents))
        let shown = model.agents.tab == .claude ? claude : codex
        fake.answer(fake.calls.count - 1, 0, harnessJSON(shown))
    }

    private func show(_ harness: AgentHarness, _ model: SettingsModel, _ fake: FakeHarnessRunner) {
        model.perform(.agents(.tab(harness)))
        fake.answer(fake.calls.count - 1, 0, harnessJSON(harness == .claude ? claude : codex))
    }

    private func writes(_ fake: FakeHarnessRunner) -> [[String]] {
        fake.calls.map(\.args).filter { $0.count > 1 && $0[1] == "write" }
    }

    private func option(_ value: HarnessValue, of id: HarnessRowID, _ model: SettingsModel) -> Int {
        guard let shown = model.agents.snapshot, let setting = HarnessCatalog.setting(id.setting),
              let index = HarnessCatalog.options(for: setting, instance: id.instance, in: shown)
                .firstIndex(where: { $0.value == value }) else { return -1 }
        return index
    }

    private var everyAction: [AgentsAction] {
        [.tab(.codex), .openFolder, .pickFolder(nil), .retry, .reveal(.claude), .pick(0), .confirm, .cancel,
         .open(modelRow), .open(fast), .open(HarnessRowID("claude.hooks")), .open(HarnessRowID("claude.rules")),
         .toggle(fast), .restart("a"), .confirmRestart, .cancelRestart, .resumeAgain("a"), .dismissRestart("a")]
            + AgentsTopic.allCases.flatMap { [.openTopic($0), .fold($0)] }
    }

    @Test func eachPageAcceptsExactlyTheActionsItDraws() {
        let (model, fake) = rig()
        enter(model, fake)
        let agents = model.agents
        let restarts: [AgentsAction] = [.restart("a"), .confirmRestart, .cancelRestart, .resumeAgain("a"),
                                        .dismissRestart("a")]
        func check(_ route: AgentsRoute, _ expected: [AgentsAction], sourceLocation: SourceLocation = #_sourceLocation) {
            for action in everyAction {
                #expect(agents.accepts(action, on: route) == expected.contains(action), "\(action) on \(route)",
                        sourceLocation: sourceLocation)
            }
        }
        check(.home, [.tab(.codex), .openFolder, .retry] + restarts + AgentsTopic.homeList.map { .openTopic($0) })
        check(.folder, [.pickFolder(nil)])
        check(.topic(.model), [.open(modelRow), .open(fast), .toggle(fast), .fold(.model), .retry])
        check(.topic(.tools), [.open(HarnessRowID("claude.hooks")), .retry]
              + (agents.topicPage(.tools)?.folded.isEmpty == false ? [.fold(.tools)] : []))
        check(.topic(.more), [.reveal(.claude), .retry] + AgentsTopic.moreList.map { .openTopic($0) })
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.open(modelRow)))
        check(.list(modelRow), [.pick(0), .confirm, .cancel, .retry])
        check(.list(fast), [.toggle(fast), .retry])
    }

    @Test func aSwitchQuestionIsAnsweredOnlyOnAPageThatDrawsItsRow() {
        let (model, fake) = rig()
        enter(model, fake)
        model.perform(.agents(.openTopic(.model)))
        model.perform(.agents(.toggle(fast)))
        let agents = model.agents
        for action in [AgentsAction.confirm, .cancel] {
            #expect(agents.accepts(action, on: .topic(.model)))
            #expect(agents.accepts(action, on: .list(fast)))
            for route in [AgentsRoute.home, .folder, .topic(.tools), .topic(.more), .list(modelRow)] {
                #expect(!agents.accepts(action, on: route), "\(action) on \(route)")
            }
        }
    }

    @Test func aFoldedRowIsNoTargetUntilTheDisclosureShowsIt() throws {
        let (model, fake) = rig()
        enter(model, fake)
        model.perform(.agents(.openTopic(.model)))
        let hidden = try #require(model.agents.topicPage(.model)?.folded.first?.id)
        model.perform(.agents(.open(hidden)))
        #expect(model.route == .agents(.topic(.model)))
        model.perform(.agents(.fold(.model)))
        #expect(model.agentsReveal == .open(hidden), "the first row it shows is scrolled into view")
        model.perform(.agents(.open(hidden)))
        #expect(model.route == .agents(.list(hidden)))
        model.perform(.back)
        #expect(model.route == .agents(.topic(.model)) && model.agents.isExpanded(.model),
                "the disclosure stays open through a setting's page")
        #expect(model.agentsReveal == .open(hidden) && model.keyRows.contains(.agents(.open(hidden))))
    }

    @Test func theDisclosureClosesAgainAndItsQuestionGoesWithIt() {
        let (model, fake) = rig()
        enter(model, fake)
        model.perform(.agents(.openTopic(.model)))
        let closed = model.keyRows
        model.perform(.agents(.toggle(fast)))
        model.perform(.agents(.fold(.model)))
        #expect(model.agents.question == nil)
        #expect(model.keyRows.count > closed.count)
        model.perform(.agents(.fold(.model)))
        #expect(model.keyRows == closed && !model.agents.isExpanded(.model))
        #expect(model.agentsReveal == nil)
    }

    @Test func backOutOfATopicATabAFolderAndReopeningCloseTheDisclosure() {
        let (model, fake) = rig()
        enter(model, fake)
        func open() {
            model.perform(.agents(.openTopic(.model)))
            #expect(!model.agents.isExpanded(.model))
            model.perform(.agents(.fold(.model)))
            #expect(model.agents.isExpanded(.model))
        }
        open()
        model.perform(.back)
        #expect(!model.agents.isExpanded(.model), "Back out of the topic")
        open()
        model.agents.perform(.tab(.codex))
        #expect(!model.agents.isExpanded(.model), "a tab")
        model.agents.perform(.tab(.claude))
        fake.answer(fake.calls.count - 1, 0, harnessJSON(claude))
        model.agents.perform(.fold(.model))
        model.agents.perform(.pickFolder("/Users/you/work/site"))
        #expect(!model.agents.isExpanded(.model), "a folder")
        model.agents.perform(.fold(.model))
        model.islandClosed()
        model.perform(.open)
        #expect(!model.agents.isExpanded(.model), "settings opened again")
    }

    @Test func backReturnsToTheRowThatOpenedThePageWithKeyFocusOnlyForTheKeyboard() {
        let (model, fake) = rig()
        enter(model, fake)
        model.perform(.agents(.openFolder))
        model.perform(.back)
        #expect(model.agentsReveal == .openFolder && model.returnedAgentsRow == .openFolder)
        #expect(model.keyFocus == nil, "the pointer was in use")
        model.perform(.agents(.openTopic(.more)))
        #expect(model.returnedAgentsRow == nil, "only the return lands there")
        model.perform(.agents(.openTopic(.git)))
        model.perform(.back)
        #expect(model.route == .agents(.topic(.more)) && model.agentsReveal == .openTopic(.git))
        #expect(model.keyFocus == nil)
        model.perform(.back)
        #expect(model.route == .agents(.home) && model.agentsReveal == .openTopic(.more))

        // Opened with the keyboard: the focus comes back, although the new page had none.
        model.highlight(.agents(.openTopic(.model)))
        model.perform(.agents(.openTopic(.model)))
        #expect(model.keyFocus == nil)
        model.highlight(.agents(.toggle(fast)))
        model.perform(model.rightAction(of: .agents(.toggle(fast))) ?? .back)
        model.perform(.back)
        #expect(model.keyFocus == .agents(.toggle(fast)) && model.agentsReveal == .toggle(fast))
        model.perform(.back)
        #expect(model.keyFocus == .agents(.openTopic(.model)))
        model.perform(.back)
        #expect(model.route == .root && model.returnedAgentsRow == nil)
    }

    @Test func returnAndSpaceOnATopicSwitchAsk() {
        let (model, fake) = rig()
        enter(model, fake)
        model.perform(.agents(.openTopic(.model)))
        let row = SettingsAction.agents(.toggle(fast))
        model.highlight(row)
        #expect(model.activation(of: row) == row && model.spaceAction(of: row) == row)
        model.perform(model.activation(of: row))
        #expect(model.agents.question?.row == fast)
        #expect(writes(fake).isEmpty)
    }

    @Test(arguments: [false, true])
    func noKeyConfirmsALooseningSwitchFromATopicOrItsPage(onDetail: Bool) throws {
        let (model, fake) = rig()
        enter(model, fake)
        show(.codex, model, fake)
        model.perform(.agents(.openTopic(.tools)))
        if onDetail { model.perform(.agents(.open(server))) }
        let row = SettingsAction.agents(.toggle(server))
        model.highlight(row)
        model.perform(model.activation(of: row))
        #expect(try #require(model.agents.question).pointerOnly)
        for _ in 0..<2 {
            model.perform(model.activation(of: row))
            model.perform(model.spaceAction(of: row))
        }
        #expect(writes(fake).isEmpty && model.agents.saving == nil)
        #expect(model.agents.question?.row == server, "still asking")
        model.perform(.agents(.confirm))
        #expect(writes(fake).count == 1, "a click or an accessibility press confirms it")
    }

    @Test func noKeyConfirmsALooseningChoice() throws {
        let (model, fake) = rig()
        enter(model, fake)
        show(.codex, model, fake)
        model.perform(.agents(.openTopic(.tools)))
        model.perform(.agents(.open(web)))
        let row = SettingsAction.agents(.pick(option(.string("live"), of: web, model)))
        model.highlight(row)
        model.perform(model.activation(of: row))
        #expect(try #require(model.agents.question).pointerOnly)
        model.perform(model.activation(of: row))
        model.perform(model.spaceAction(of: row))
        #expect(writes(fake).isEmpty && model.agents.saving == nil)
    }

    @Test func rightOpensOnlyWhatARowPromises() {
        let (model, fake) = rig()
        enter(model, fake)
        model.perform(.agents(.openTopic(.model)))
        #expect(model.rightAction(of: .agents(.toggle(fast))) == .agents(.open(fast)))
        #expect(model.rightAction(of: .agents(.open(modelRow))) == .agents(.open(modelRow)))
        #expect(model.rightAction(of: .agents(.fold(.model))) == .agents(.fold(.model)))
        #expect(model.rightAction(of: .agents(.reveal(.claude))) == nil)
        model.perform(.agents(.fold(.model)))
        #expect(model.rightAction(of: .agents(.fold(.model))) == nil, "Right does not close it")
        model.perform(.agents(.open(fast)))
        #expect(model.rightAction(of: .agents(.toggle(fast))) == nil, "a setting's own switch opens nothing")
        #expect(model.keyRows == [.agents(.toggle(fast))])
    }

    @Test func aWriteConfirmedOnATopicOrASettingPageReachesTheStoreOnceAndStaysThere() {
        for onDetail in [false, true] {
            let (model, fake) = rig()
            enter(model, fake)
            model.perform(.agents(.openTopic(.model)))
            if onDetail { model.perform(.agents(.open(fast))) }
            let page = model.route
            model.perform(.agents(.toggle(fast)))
            model.perform(.agents(.confirm))
            model.perform(.agents(.confirm))
            #expect(writes(fake).count == 1)
            fake.answer(fake.calls.count - 1, 0, #"{"status":"ok","file":"settings.json","version":"sha256:two"}"#)
            #expect(model.agents.writeStatus != nil && model.route == page, "\(page)")
            model.perform(.back)
            #expect(model.agents.writeStatus == nil)
        }
    }

    @Test func theRootRowOpensTheWarnedAgentAfterReopeningAtTheMenu() {
        let warned = snapshot(.codex, [held("codex.approval", .string("never"))])
        let (model, fake) = rig(codex: warned)
        model.perform(.openPage(.agents))
        #expect(model.agents.tab == .codex)
        model.agents.perform(.tab(.claude))
        model.islandClosed()
        model.perform(.open)
        #expect(model.route == .root && model.agents.tab == .claude, "opening the menu does not select an agent")
        model.perform(.openPage(.agents))
        #expect(model.route == .agents(.home))
        #expect(model.agents.tab == .codex)
        #expect(fake.calls.last?.args == ["harness-config", "read", "codex", "--models"])
    }

    @Test func withNoWarningTheLastTabIsKeptAndANamedAgentWins() {
        let (model, fake) = rig()
        enter(model, fake)
        show(.codex, model, fake)
        model.perform(.back)
        model.perform(.openPage(.agents))
        #expect(model.agents.tab == .codex)
        model.agents.enter(showing: .claude)
        #expect(model.agents.tab == .claude)
    }
}

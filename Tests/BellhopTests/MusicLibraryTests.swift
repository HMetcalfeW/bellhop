import Foundation
import Testing
@testable import Bellhop

private struct FakeReader: MusicLibraryReading {
    var result: Result<MusicSnapshot, Error>
    func load() throws -> MusicSnapshot { try result.get() }
}

private final class CountingReader: MusicLibraryReading, @unchecked Sendable {
    var loads = 0
    var failing = false
    var snapshot: MusicSnapshot
    init(_ s: MusicSnapshot) { snapshot = s }
    func load() throws -> MusicSnapshot {
        loads += 1
        if failing { throw Boom() }
        return snapshot
    }
}

private struct Boom: Error {}

private func raw(_ id: String, _ title: String, artist: String? = "Artist", album: String? = nil, ms: Int? = nil,
                 song: Bool = true, drm: Bool = false, location: URL? = nil) -> RawMusicItem {
    RawMusicItem(id: id, title: title, artist: artist, album: album, durationMs: ms, isSong: song,
                 isProtected: drm, location: location)
}

private func list(_ id: String, _ name: String, primary: Bool = false, folder: Bool = false,
                  items: [String] = []) -> RawMusicPlaylist {
    RawMusicPlaylist(id: id, name: name, isPrimary: primary, isFolder: folder, itemIDs: items)
}

@Suite struct MusicSnapshotBuilderTests {
    @Test func songsMapAndSortByTitle() {
        let snap = MusicSnapshotBuilder.build(items: [
            raw("2", "Zebra", album: "Z", ms: 1000), raw("1", "apple", artist: nil, ms: 0), raw("3", "Mango", album: ""),
        ], playlists: [])
        #expect(snap.songs.map(\.title) == ["apple", "Mango", "Zebra"])
        let apple = snap.songs[0]
        #expect(apple.artist == "" && apple.durationMs == nil && apple.isrc == nil)
        #expect(snap.songs[1].album == nil)
        #expect(snap.songs[2].album == "Z" && snap.songs[2].durationMs == 1000)
    }

    @Test func nonSongsAndUntitledItemsAreLeftOut() {
        let snap = MusicSnapshotBuilder.build(items: [
            raw("1", "Song"), raw("2", "Podcast", song: false), raw("3", ""),
        ], playlists: [])
        #expect(snap.songs.map(\.id) == ["1"])
    }

    @Test func thePrimaryLibraryAndFoldersAreLeftOut() {
        let snap = MusicSnapshotBuilder.build(items: [raw("1", "A")], playlists: [
            list("p0", "Library", primary: true, items: ["1"]),
            list("p1", "Folder", folder: true),
            list("p2", "Road trip", items: ["1"]),
        ])
        #expect(snap.playlists.map(\.0.name) == ["Road trip"])
    }

    @Test func aPlaylistKeepsItsOrderAndDropsUnknownItems() {
        let snap = MusicSnapshotBuilder.build(
            items: [raw("a", "Alpha"), raw("b", "Beta"), raw("c", "Gamma"), raw("v", "Video", song: false)],
            playlists: [list("p", "Mix", items: ["c", "v", "a", "gone", "b"])])
        let (playlist, ids) = snap.playlists[0]
        #expect(ids == ["c", "a", "b"])
        #expect(playlist == LibraryPlaylist(id: "p", name: "Mix", count: 3))
    }

    @Test func cloudOnlySongsAreKeptWithoutAFile() {
        let snap = MusicSnapshotBuilder.build(items: [raw("1", "Streamed", location: nil)], playlists: [])
        #expect(snap.songs.count == 1 && snap.songs[0].fileURL == nil)
    }

    @Test func onlyADRMFreeLocalFileIsOffered() {
        let file = URL(fileURLWithPath: "/tmp/a.m4a")
        let snap = MusicSnapshotBuilder.build(items: [
            raw("1", "Free", location: file),
            raw("2", "Protected", drm: true, location: file),
            raw("3", "Remote", location: URL(string: "https://example.com/a.mp3")),
        ], playlists: [])
        let byTitle = Dictionary(uniqueKeysWithValues: snap.songs.map { ($0.title, $0.fileURL) })
        #expect(byTitle["Free"] == file)
        #expect(byTitle["Protected"] == .some(nil))
        #expect(byTitle["Remote"] == .some(nil))
    }
}

@Suite struct MusicLibraryTests {
    private func library(_ result: Result<MusicSnapshot, Error>, opened: OpenedURLs = OpenedURLs()) -> MusicLibrary {
        MusicLibrary(reader: FakeReader(result: result), openURL: { opened.urls.append($0) })
    }

    private let snapshot = MusicSnapshotBuilder.build(
        items: [raw("a", "Alpha"), raw("b", "Beta"), raw("c", "Gamma")],
        playlists: [list("p", "Mix", items: ["c", "a"]), list("e", "Empty")])

    @Test func identity() {
        let lib = library(.success(snapshot))
        #expect(lib.id == "appleMusic" && lib.title == "Apple Music")
    }

    @Test func songsAndPlaylistsMap() async throws {
        let lib = library(.success(snapshot))
        #expect(await lib.access() == .ready(nil))
        let page = try await lib.songs(playlist: nil, cursor: nil)
        #expect(page.songs.map(\.title) == ["Alpha", "Beta", "Gamma"] && page.next == nil)
        #expect(try await lib.playlists() == [LibraryPlaylist(id: "p", name: "Mix", count: 2),
                                              LibraryPlaylist(id: "e", name: "Empty", count: 0)])
    }

    @Test func aPlaylistsSongsKeepTheirOrder() async throws {
        let lib = library(.success(snapshot))
        _ = await lib.access()
        let page = try await lib.songs(playlist: "p", cursor: nil)
        #expect(page.songs.map(\.title) == ["Gamma", "Alpha"])
        #expect(try await lib.songs(playlist: "nope", cursor: nil).songs.isEmpty)
    }

    @Test func listingWithoutAccessFirstStillLoads() async throws {
        let lib = library(.success(snapshot))
        #expect(try await lib.songs(playlist: nil, cursor: nil).songs.count == 3)
    }

    @Test func anEmptyLibraryIsReady() async throws {
        let lib = library(.success(MusicSnapshot(songs: [], playlists: [])))
        #expect(await lib.access() == .ready(nil))
        #expect(try await lib.songs(playlist: nil, cursor: nil).songs.isEmpty)
        #expect(try await lib.playlists().isEmpty)
    }

    @Test func aThrowingReaderIsBlockedWithThePrivacyAction() async {
        let lib = library(.failure(Boom()))
        let expected = LibraryAction(id: "openPrivacy", label: "Open Privacy Settings", textPrompt: nil)
        #expect(await lib.access() == .blocked(
            "Bellhop can't read your Music library. Allow it in Privacy & Security > Media & Apple Music.", expected))
        await #expect(throws: Boom.self) { try await lib.songs(playlist: nil, cursor: nil) }
    }

    @Test func theNeedsBundleErrorHasNoAction() async {
        let lib = library(.failure(MusicLibraryError.needsBundle))
        #expect(await lib.access() == .blocked("Run the bundled Bellhop app to browse your library", nil))
    }

    @Test func eachAccessReloadsAndAFailureKeepsTheLastSnapshot() async throws {
        let reader = CountingReader(snapshot)
        let lib = MusicLibrary(reader: reader, openURL: { _ in })
        _ = await lib.access(); _ = await lib.access()
        #expect(reader.loads == 2)
        _ = try await lib.songs(playlist: nil, cursor: nil)
        #expect(reader.loads == 2)
        reader.failing = true
        guard case .blocked = await lib.access() else { Issue.record("not blocked"); return }
        #expect(try await lib.songs(playlist: nil, cursor: nil).songs.count == 3)
    }

    @Test func thePrivacyActionOpensThePrivacyPane() async {
        let opened = OpenedURLs()
        let lib = library(.failure(Boom()), opened: opened)
        guard case .blocked(_, let action?) = await lib.access() else { Issue.record("not blocked"); return }
        await lib.perform(action, text: nil)
        #expect(opened.urls == [URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media")!])
    }

    @Test func anUnknownActionOpensNothing() async {
        let opened = OpenedURLs()
        let lib = library(.success(snapshot), opened: opened)
        await lib.perform(LibraryAction(id: "other", label: "x", textPrompt: nil), text: "t")
        #expect(opened.urls.isEmpty)
    }
}

final class OpenedURLs: @unchecked Sendable { var urls: [URL] = [] }

@Suite struct ITLibraryReaderTests {
    private final class KeyedBundle: Bundle, @unchecked Sendable {
        var value: Any?
        override func object(forInfoDictionaryKey key: String) -> Any? { value }
    }

    @Test func theTestRunnerHasNoUsageKey() {
        #expect(!ITLibraryReader.hasUsageKey(Bundle.main))
    }

    @Test func underTheTestRunnerTheReaderBlocksAndReadsNothing() async throws {
        #expect(throws: MusicLibraryError.needsBundle) { try ITLibraryReader().load() }
        let lib = MusicLibrary(reader: ITLibraryReader(), openURL: { _ in })
        #expect(await lib.access() == .blocked("Run the bundled Bellhop app to browse your library", nil))
    }

    @Test(arguments: [(Optional<Any>("Why"), true), (nil, false), ("", false), (42, false)] as [(Any?, Bool)])
    func usageKeyNeedsANonEmptyString(value: Any?, expected: Bool) {
        let bundle = KeyedBundle()
        bundle.value = value
        #expect(ITLibraryReader.hasUsageKey(bundle) == expected)
    }

    @Test func aBundleWithoutTheKeyRefusesToLoad() {
        let bundle = KeyedBundle()
        #expect(throws: MusicLibraryError.needsBundle) { try ITLibraryReader(bundle: bundle).load() }
    }
}

@Suite struct InfoPlistTests {
    @Test func theUsageStringIsInTheBundleInfoPlist() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let text = try #require(plist["NSAppleMusicUsageDescription"] as? String)
        #expect(text == "Bellhop lists your songs so you can pick one as an alert sound. Nothing leaves your Mac until you pick a song.")
    }
}

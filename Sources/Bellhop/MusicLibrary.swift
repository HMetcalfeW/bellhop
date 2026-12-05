import AppKit
import Foundation
import iTunesLibrary

struct MusicSnapshot {
    var songs: [LibrarySong]
    var playlists: [(LibraryPlaylist, [String])]
}

protocol MusicLibraryReading {
    func load() throws -> MusicSnapshot
}

enum MusicLibraryError: Error, Equatable {
    /// The running bundle has no `NSAppleMusicUsageDescription`: reading would be a privacy kill.
    case needsBundle
}

/// Browses the user's Music library. Reads only when the tab asks (`access()`), never in bulk
/// at launch, and never sends anything anywhere.
final class MusicLibrary: SongLibrary {
    static let needsBundleMessage = "Run the bundled Bellhop app to browse your library"
    static let deniedMessage = "Bellhop can't read your Music library. Allow it in Privacy & Security > Media & Apple Music."
    static let privacyAction = LibraryAction(id: "openPrivacy", label: "Open Privacy Settings", textPrompt: nil)
    static let privacyURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media")!

    let id = "appleMusic"
    let title = "Apple Music"

    private let reader: MusicLibraryReading
    private let openURL: (URL) -> Void
    private let lock = NSLock()
    private var snapshot: MusicSnapshot?

    init(reader: MusicLibraryReading = ITLibraryReader(),
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.reader = reader
        self.openURL = openURL
    }

    /// Reloads the library (off the main thread); the last snapshot stays usable meanwhile.
    func access() async -> LibraryAccess {
        do {
            let fresh = try await read()
            store(fresh)
            return .ready(nil)
        } catch MusicLibraryError.needsBundle {
            return .blocked(Self.needsBundleMessage, nil)
        } catch {
            return .blocked(Self.deniedMessage, Self.privacyAction)
        }
    }

    func perform(_ action: LibraryAction, text: String?) async {
        guard action == Self.privacyAction else { return }
        openURL(Self.privacyURL)
    }

    func playlists() async throws -> [LibraryPlaylist] {
        try await current().playlists.map(\.0)
    }

    /// The whole list in one page: a local library has no cursor.
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage {
        let snap = try await current()
        guard let playlist else { return LibraryPage(songs: snap.songs, next: nil) }
        guard let ids = snap.playlists.first(where: { $0.0.id == playlist })?.1 else {
            return LibraryPage(songs: [], next: nil)
        }
        let byID = Dictionary(snap.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return LibraryPage(songs: ids.compactMap { byID[$0] }, next: nil)
    }

    private func current() async throws -> MusicSnapshot {
        if let cached = cached() { return cached }
        let fresh = try await read()
        store(fresh)
        return fresh
    }

    private func cached() -> MusicSnapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    private func store(_ fresh: MusicSnapshot) {
        lock.lock(); defer { lock.unlock() }
        snapshot = fresh
    }

    private func read() async throws -> MusicSnapshot {
        nonisolated(unsafe) let reader = self.reader   // read-only, called once on a background queue
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(with: Result { try reader.load() })
            }
        }
    }
}

/// What the reader takes from one library item, so the filtering is testable without `iTunesLibrary`.
struct RawMusicItem {
    var id: String; var title: String; var artist: String?; var album: String?
    var durationMs: Int?; var isSong: Bool; var isProtected: Bool; var location: URL?
}

struct RawMusicPlaylist {
    var id: String; var name: String; var isPrimary: Bool; var isFolder: Bool; var itemIDs: [String]
}

enum MusicSnapshotBuilder {
    /// Songs only (cloud-only included: the audio never comes from the file), sorted by title;
    /// playlists other than the primary library and folders, each keeping its own order.
    static func build(items: [RawMusicItem], playlists: [RawMusicPlaylist]) -> MusicSnapshot {
        let songs = items.filter { $0.isSong && !$0.title.isEmpty }.map { item -> LibrarySong in
            LibrarySong(id: item.id, title: item.title, artist: item.artist ?? "",
                        album: item.album.flatMap { $0.isEmpty ? nil : $0 },
                        durationMs: item.durationMs.flatMap { $0 > 0 ? $0 : nil }, isrc: nil,
                        fileURL: localFile(item))
        }.sorted { a, b in
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.artist.localizedStandardCompare(b.artist) == .orderedAscending
                                         : order == .orderedAscending
        }
        let known = Set(songs.map(\.id))
        let lists = playlists.filter { !$0.isPrimary && !$0.isFolder }.map { p -> (LibraryPlaylist, [String]) in
            let ids = p.itemIDs.filter(known.contains)
            return (LibraryPlaylist(id: p.id, name: p.name, count: ids.count), ids)
        }
        return MusicSnapshot(songs: songs, playlists: lists)
    }

    private static func localFile(_ item: RawMusicItem) -> URL? {
        guard !item.isProtected, let url = item.location, url.isFileURL else { return nil }
        return url
    }
}

/// The only code that imports `iTunesLibrary`.
struct ITLibraryReader: MusicLibraryReading {
    static let usageKey = "NSAppleMusicUsageDescription"
    private let bundle: Bundle

    init(bundle: Bundle = .main) { self.bundle = bundle }

    /// Without the usage string macOS kills the process on first access, so never reach `ITLibrary`.
    static func hasUsageKey(_ bundle: Bundle) -> Bool {
        guard let text = bundle.object(forInfoDictionaryKey: usageKey) as? String else { return false }
        return !text.isEmpty
    }

    func load() throws -> MusicSnapshot {
        guard Self.hasUsageKey(bundle) else { throw MusicLibraryError.needsBundle }
        let library = try ITLibrary(apiVersion: "1.1")
        return MusicSnapshotBuilder.build(
            items: library.allMediaItems.map(Self.raw(_:)),
            playlists: library.allPlaylists.map(Self.raw(_:)))
    }

    private static func hex(_ n: NSNumber) -> String { String(format: "%016llX", n.uint64Value) }

    private static func raw(_ item: ITLibMediaItem) -> RawMusicItem {
        RawMusicItem(id: hex(item.persistentID), title: item.title, artist: item.artist?.name,
                     album: item.album.title, durationMs: Int(item.totalTime),
                     isSong: item.mediaKind == .kindSong, isProtected: item.isDRMProtected,
                     location: item.location)
    }

    private static func raw(_ p: ITLibPlaylist) -> RawMusicPlaylist {
        RawMusicPlaylist(id: hex(p.persistentID), name: p.name, isPrimary: p.isPrimary,
                         isFolder: p.kind == .folder, itemIDs: p.items.map { hex($0.persistentID) })
    }
}

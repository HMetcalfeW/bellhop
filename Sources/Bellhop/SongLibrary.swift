import Foundation

struct LibrarySong: Identifiable, Equatable {
    let id: String; let title: String; let artist: String
    let album: String?; let durationMs: Int?; let isrc: String?
    /// A DRM-free local file, if any. A picked song plays it, or Apple's preview when there is no file
    /// or it is unreadable.
    var fileURL: URL? = nil
}

struct LibraryPlaylist: Identifiable, Equatable { let id: String; let name: String; let count: Int }

struct LibraryPage: Equatable { var songs: [LibrarySong]; var next: String? }

struct LibraryAction: Hashable { let id: String; let label: String }

enum LibraryAccess: Equatable {
    case ready(LibraryAction?)            // the payload is not read
    case blocked(String, LibraryAction?)  // why, and what the user can do about it
}

/// A browsable source of songs. A picked one is clipped on this Mac, from its DRM-free
/// file or Apple's preview.
protocol SongLibrary: AnyObject {
    var id: String { get }       // "appleMusic"
    var title: String { get }    // tab label
    func access() async -> LibraryAccess
    func perform(_ action: LibraryAction, text: String?) async
    func playlists() async throws -> [LibraryPlaylist]
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage   // nil: all songs
}

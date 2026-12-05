import Foundation

struct LibrarySong: Identifiable, Equatable {
    let id: String; let title: String; let artist: String
    let album: String?; let durationMs: Int?; let isrc: String?
    /// A DRM-free audio file on this Mac, when the library has one. It is preferred over the
    /// catalog preview (Hunter's decision); a remote library leaves it nil.
    var fileURL: URL? = nil
}

struct LibraryPlaylist: Identifiable, Equatable { let id: String; let name: String; let count: Int }

struct LibraryPage: Equatable { var songs: [LibrarySong]; var next: String? }

struct LibraryAction: Hashable { let id: String; let label: String; let textPrompt: String? }

enum LibraryAccess: Equatable {
    case ready(LibraryAction?)            // optional secondary action, e.g. "Disconnect"
    case blocked(String, LibraryAction?)  // why, and what the user can do about it
}

/// A browsable source of songs. Audio never comes from a library: a picked song is matched to
/// Apple's preview (or its own DRM-free file) and clipped locally.
protocol SongLibrary: AnyObject {
    var id: String { get }       // "appleMusic"
    var title: String { get }    // tab label
    func access() async -> LibraryAccess
    func perform(_ action: LibraryAction, text: String?) async
    func playlists() async throws -> [LibraryPlaylist]
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage   // nil: all songs
}

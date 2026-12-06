import CoreGraphics

/// One cell of the agent-by-moment grid.
struct SoundSlot: Hashable {
    var bucket: String
    var moment: SoundMoment
}

enum PickerTab: Hashable {
    case builtin, files, library(String), search
}

enum SettingsRoute: Equatable {
    case main
    case picker(SoundSlot)
    case clip(SoundSlot)
}

enum SettingsAction: Hashable {
    case open, back, toggleEnabled
    case editSlot(SoundSlot), playSlot(SoundSlot), resetSlot(SoundSlot)
    case tab(PickerTab)
    case choose(SoundChoice), clipTone(String), chooseFile, deleteClip(String)
    case librarySongs, libraryPlaylists, libraryPlaylist(String), libraryMore
    case librarySong(String), libraryAction(String)
    case submitSearch, searchResult(Int), openStore(String)
    case playDraft, saveDraft

    /// True for the cases that are rows of a scrolling list, so a row scrolled out of view
    /// cannot be clicked. The gear, Back, tabs and buttons are not. The library's "Playlists" row
    /// and its second link (Disconnect, say) scroll with the songs, so `.libraryPlaylists` and
    /// `.libraryAction` are rows.
    var inList: Bool {
        switch self {
        case .choose, .clipTone, .chooseFile, .deleteClip,
             .libraryPlaylists, .libraryPlaylist, .libraryMore, .librarySong, .libraryAction, .searchResult:
            true
        case .open, .back, .toggleEnabled, .editSlot, .playSlot, .resetSlot, .tab,
             .librarySongs,
             .submitSearch, .openStore, .playDraft, .saveDraft:
            false
        }
    }
}

enum SettingsLayout {
    /// The settings body under the notch for the short pages (the menu's: WP3).
    static let compact: CGFloat = 216
    /// The settings body under the notch for Sounds, the picker and the editor.
    static let full: CGFloat = 488
    /// Every route is still one height until the menu pages arrive.
    static var height: CGFloat { full }
}

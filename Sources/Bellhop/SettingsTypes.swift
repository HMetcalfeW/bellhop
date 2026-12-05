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
    /// cannot be clicked. The gear, Back, tabs, the Songs/Playlists switch and buttons are not.
    var inList: Bool {
        switch self {
        case .choose, .clipTone, .chooseFile, .deleteClip,
             .libraryPlaylist, .libraryMore, .librarySong, .searchResult:
            true
        case .open, .back, .toggleEnabled, .editSlot, .playSlot, .resetSlot, .tab,
             .librarySongs, .libraryPlaylists, .libraryAction,
             .submitSearch, .openStore, .playDraft, .saveDraft:
            false
        }
    }
}

enum SettingsLayout {
    /// The settings body under the notch, the same for every route.
    static let height: CGFloat = 480
}

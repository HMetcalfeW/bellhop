import CoreGraphics

/// One cell of the agent-by-moment grid.
struct SoundSlot: Hashable {
    var bucket: String
    var moment: SoundMoment
}

enum PickerTab: Hashable {
    case builtin, files, library(String), search
}

/// The settings menu's pages. `root` is the menu; `main` stays the name of the Sounds page.
enum SettingsRoute: Equatable {
    case root
    case main
    case hooks
    case general
    case about
    case picker(SoundSlot)
    case clip(SoundSlot)

    /// How many pages deep: the root is 1. Forward is a deeper page.
    var depth: Int {
        switch self {
        case .root: 1
        case .main, .hooks, .general, .about: 2
        case .picker: 3
        case .clip: 4
        }
    }
}

extension RootRowKind {
    /// The page a root row opens.
    var route: SettingsRoute {
        switch self {
        case .sounds: .main
        case .hooks: .hooks
        case .general: .general
        case .about: .about
        }
    }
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
    // The menu.
    case openPage(RootRowKind)
    case toggleHook(HookAgent), confirmHookOff(HookAgent), cancelHookOff, repairHook(HookAgent)
    case toggleLogin, toggleHoverOpen, toggleKeepHistory
    case openRepository, quit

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
             .submitSearch, .openStore, .playDraft, .saveDraft,
             .openPage, .toggleHook, .confirmHookOff, .cancelHookOff, .repairHook,
             .toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .openRepository, .quit:
            false
        }
    }

    /// Doing it twice in a row changes nothing more (a preview, the gear), so a fast repeat is honoured.
    var survivesRepeatedClicks: Bool {
        switch self {
        case .playSlot, .playDraft, .open: true
        default: false
        }
    }

    /// A row the arrow keys reach: a menu row, a slot row, a switch row, a Hooks row, a list row or
    /// an action row. The Back disc, the segments, "Repair", links and buttons are reached by the
    /// pointer and by accessibility, not by the arrows.
    var isRow: Bool {
        switch self {
        case .openPage, .toggleEnabled, .editSlot, .resetSlot, .choose, .chooseFile,
             .libraryPlaylists, .libraryPlaylist, .libraryMore, .librarySong, .searchResult,
             .toggleHook, .toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .openRepository, .quit:
            true
        case .open, .back, .playSlot, .tab, .clipTone, .deleteClip, .librarySongs, .libraryAction,
             .submitSearch, .openStore, .playDraft, .saveDraft,
             .confirmHookOff, .cancelHookOff, .repairHook:
            false
        }
    }

    /// The row opens a page or a list: Right performs it.
    var hasChevron: Bool {
        switch self {
        case .openPage, .editSlot, .libraryPlaylists, .libraryPlaylist: true
        default: false
        }
    }
}

enum SettingsLayout {
    /// The settings body under the notch for the short pages: the root, Hooks, General and About.
    static let compact: CGFloat = 216
    /// The settings body under the notch for Sounds, the picker and the editor.
    static let full: CGFloat = 488
    /// The tallest page: the panel is made this tall.
    static var height: CGFloat { full }

    /// The body's height under the notch for a page. A page is never shorter than the page that
    /// leads to it, so only Back ever shrinks the island.
    static func height(for route: SettingsRoute?) -> CGFloat {
        switch route {
        case .root, .hooks, .general, .about, nil: compact
        case .main, .picker, .clip: full
        }
    }
}

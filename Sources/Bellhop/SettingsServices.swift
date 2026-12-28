import AppKit
import UniformTypeIdentifiers

// The things settings need from the window: the file chooser, opening a link, and the small
// pure decisions the controller makes about holds, pass-through and keys. Every decision that
// is more than a guard lives here as a static function so it is tested without a window.

/// The three things that keep the island open while the pointer is away.
struct SettingsHolds: Equatable {
    var textFocused = false
    var dragging = false
    var choosingFile = false

    var any: Bool { textFocused || dragging || choosingFile }
}

extension SettingsHolds {
    /// The holds the model reports; none without a model.
    init(_ model: SettingsModel?) {
        self.init(textFocused: model?.textFocused ?? false, dragging: model?.dragging ?? false,
                  choosingFile: model?.choosingFile ?? false)
    }
}

enum SettingsServices {
    static func appearance(defaults: AppearanceDefaults = UserDefaults.standard) -> IslandAppearance {
        let store = AppearancePreferences.Store(defaults: defaults)
        return IslandAppearance(store.load(), save: store.save)
    }

    /// The registration point for song sources. Day one is the local Music library.
    static func libraries() -> [SongLibrary] { [MusicLibrary()] }

    // MARK: Links

    /// Only Apple Music store pages over https, and the Privacy settings pane for Media & Apple
    /// Music. Everything else is refused: `http`, `file:`, other hosts and look-alikes such as
    /// `music.apple.com.example.org`.
    static func isAllowed(_ url: URL) -> Bool {
        if url.absoluteString == MusicLibrary.privacyURL.absoluteString { return true }
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host == "music.apple.com" || host.hasSuffix(".music.apple.com")
    }

    /// Opens an allowed link and says whether it did. A refused link is ignored.
    @discardableResult
    static func open(_ url: URL, using opener: (URL) -> Void = { NSWorkspace.shared.open($0) }) -> Bool {
        guard isAllowed(url) else { return false }
        opener(url)
        return true
    }

    // MARK: Decisions

    /// Whether leaving the island may start the 300 ms close timer. Any hold blocks it while
    /// settings are open; a hold that ends with the pointer outside asks again and gets a yes.
    static func leaveCloseMayStart(settingsOpen: Bool, holds: SettingsHolds, pointerInside: Bool) -> Bool {
        if pointerInside { return false }
        return !(settingsOpen && holds.any)
    }

    /// Whether a click outside the island closes it. The file chooser is outside, so while it is up
    /// a click elsewhere must not close the island under it. Esc and every other click still do.
    static func outsideClickCloses(settingsOpen: Bool, holds: SettingsHolds) -> Bool {
        !(settingsOpen && holds.choosingFile)
    }

    /// Whether the panel ignores the mouse. It always does outside the island, except while a drag
    /// is tracking, so a drag that leaves the body is not cut off.
    static func panelIgnoresMouse(pointerInside: Bool, holds: SettingsHolds) -> Bool {
        !pointerInside && !holds.dragging
    }

    /// The native region a mouse-down at `p` is handed to, or nil when the click is routed by hand.
    /// Never while settings are closed: the session list has no native views.
    static func passThrough(settingsOpen: Bool, at p: CGPoint, regions: [NativeRegion],
                            scrollRegions: [ScrollRegion: CGRect] = [:]) -> NativeRegion.Kind? {
        guard settingsOpen else { return nil }
        return NativeRegion.hit(p, in: regions, scrollRegions: scrollRegions)?.kind
    }

    /// Whether a key-down goes to the focused field. Esc never does: it closes the island.
    static func keyGoesToField(settingsOpen: Bool, textFocused: Bool, keyCode: Int) -> Bool {
        settingsOpen && textFocused && keyCode != KeyPolicy.escape
    }

    // MARK: Previews folder

    /// Where previews are downloaded and cleared. A variable so tests redirect it (`TestEnv`).
    static var previewsDirectory = MusicPreviewSearch.previewsDirectory

    /// Empties the folder of downloaded previews. Called at launch: nothing in it survives a run.
    static func clearPreviews(in dir: URL = previewsDirectory) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
    }

    // MARK: File chooser

    /// Presents an audio-file chooser above `island` and reports the choice (nil on cancel).
    /// This is the one place Bellhop activates itself: the chooser needs a real key window to type
    /// in. It uses `begin`, not `runModal`, so the island and hook events keep running.
    static func chooseFile(above island: NSWindow?, completion: @escaping (URL?) -> Void) {
        let chooser = NSOpenPanel()
        chooser.allowedContentTypes = [.audio]
        chooser.allowsMultipleSelection = false
        chooser.canChooseDirectories = false
        chooser.message = "Choose a sound to clip"
        choose(chooser, above: island, completion: completion)
    }

    /// Presents a chooser for the program that writes smart titles: any one file. The caller checks that it runs.
    static func chooseCommand(above island: NSWindow?, completion: @escaping (URL?) -> Void) {
        let chooser = NSOpenPanel()
        chooser.allowsMultipleSelection = false
        chooser.canChooseDirectories = false
        chooser.message = "Choose the program that writes titles"
        choose(chooser, above: island, completion: completion)
    }

    static func chooseFolder(above island: NSWindow?, completion: @escaping (URL?) -> Void) {
        chooseDirectory(above: island, message: "Choose a folder for the new task", completion: completion)
    }

    static func chooseStorageFolder(above island: NSWindow?, completion: @escaping (URL?) -> Void) {
        chooseDirectory(above: island, message: "Choose one folder to monitor on this Mac",
                        forStorage: true, completion: completion)
    }

    private static func chooseDirectory(above island: NSWindow?, message: String, forStorage: Bool = false,
                                        completion: @escaping (URL?) -> Void) {
        let chooser = NSOpenPanel()
        chooser.allowsMultipleSelection = false
        chooser.canChooseFiles = false
        chooser.canChooseDirectories = true
        chooser.message = message
        if forStorage {
            chooser.resolvesAliases = false
            chooser.canCreateDirectories = false
            chooser.prompt = "Choose"
        }
        choose(chooser, above: island, completion: completion)
    }

    private static func choose(_ chooser: NSOpenPanel, above island: NSWindow?, completion: @escaping (URL?) -> Void) {
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        if let island { chooser.level = NSWindow.Level(rawValue: island.level.rawValue + 1) }
        chooser.begin { response in
            handBack(to: previous)
            completion(response == .OK ? chooser.url : nil)
        }
    }

    /// Gives activation back to the app that was in front, so the user's typing continues there.
    private static func handBack(to previous: NSRunningApplication?) {
        guard let previous, previous != NSRunningApplication.current else { return }
        NSApp.yieldActivation(to: previous)
        previous.activate()
    }
}

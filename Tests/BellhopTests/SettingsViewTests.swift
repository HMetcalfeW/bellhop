import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// The settings views draw what SettingsModel gives them and send taps back as SettingsActions.
// These tests render them (no audio, no network, no window on screen) and check sizes, heights,
// and which controls publish native regions.

private let slot = SoundSlot(bucket: "codex", moment: .finished)

private func notchUI() -> IslandUI {
    let ui = IslandUI()
    ui.notch = CGSize(width: 200, height: 37)
    ui.mode = .expanded
    return ui
}

/// The island frame `SettingsView` is drawn in, as the snapshots draw it.
@MainActor private func frame(_ model: SettingsModel, _ ui: IslandUI) -> some View {
    SettingsIslandFrame(model: model, ui: ui).environment(\.bellhopSnapshot, true)
}

@MainActor private func hostedHeight(of view: some View, width: CGFloat) -> CGFloat {
    let host = NSHostingView(rootView: view.frame(width: width).environment(\.bellhopSnapshot, true))
    return host.fittingSize.height
}

private final class RegionBox { var regions: [NativeRegion] = [] }

/// The native regions a view publishes when it is drawn live (AppKit strips and the text field included).
@MainActor private func nativeRegions(of view: some View, size: CGSize) -> [NativeRegion] {
    let box = RegionBox()
    let probe = view
        .frame(width: size.width, height: size.height, alignment: .top)
        .coordinateSpace(name: IslandSpace.name)
        .onPreferenceChange(NativeRegionsKey.self) { box.regions = $0 }
    let host = NSHostingView(rootView: probe)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    return box.regions
}

// MARK: - Fakes for the states the demo model does not show

private final class SilentPlayer: SoundPreviewing {
    func preview(_ c: SoundChoice, as moment: SoundMoment) {}
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) {}
    func stopPreview() {}
}

private final class BlockedLibrary: SongLibrary {
    let id = "blocked"
    let title = "Apple Music"
    func access() async -> LibraryAccess {
        .blocked("Bellhop can't read your Music library.", LibraryAction(id: "privacy", label: "Open Privacy Settings", textPrompt: nil))
    }
    func perform(_ action: LibraryAction, text: String?) async {}
    func playlists() async throws -> [LibraryPlaylist] { [] }
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage { LibraryPage(songs: [], next: nil) }
}

private func rigModel(inspect: Result<TimeInterval, ClipError>? = nil) -> SettingsModel {
    let dir = soundTempDir("settings-view")
    let tones = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff", "Pop.aiff"]))])
    let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
    let work = ClipWork(
        inspect: { _ in inspect ?? .success(30) },
        export: { _, spec, _ in spec.length },
        waveform: { _ in Waveform(duration: 30, peaks: [Float](repeating: 0.5, count: 30 * Waveform.rate)) },
        length: { _ in 1 })
    return SettingsModel(
        store: store, tones: tones, player: SilentPlayer(), search: MusicPreviewSearch(fetch: { _ in throw PreviewError.offline }),
        libraries: [BlockedLibrary()], clips: work, previewsDir: dir.appendingPathComponent("previews"), effect: { _ in })
}

/// Whether the views draw this action's control as a row inside a scrolling list. The switch is
/// exhaustive on purpose: a new `SettingsAction` will not compile until someone decides.
private func drawnAsListRow(_ a: SettingsAction) -> Bool {
    switch a {
    case .choose, .clipTone, .chooseFile, .deleteClip, .libraryPlaylist, .libraryMore, .librarySong, .searchResult:
        true
    case .open, .back, .toggleEnabled, .editSlot, .playSlot, .resetSlot, .tab, .librarySongs, .libraryPlaylists,
         .libraryAction, .submitSearch, .openStore, .playDraft, .saveDraft:
        false
    }
}

// MARK: - Tests

@MainActor @Suite struct SettingsViewTests {
    init() { _ = TestEnv.support }

    // MARK: Rendering

    @Test func eachRouteRendersAnImageAtTheIslandSize() throws {
        let ui = notchUI()
        let body = SettingsView.bodySize(notch: ui.notch)
        let expected = CGSize(width: body.width + 2 * Metrics.ear(.expanded), height: ui.notch.height + SettingsLayout.height)
        let routes: [(String, SettingsRoute, PickerTab)] = [
            ("main", .main, .builtin),
            ("builtin", .picker(slot), .builtin),
            ("files", .picker(slot), .files),
            ("library", .picker(slot), .library("appleMusic")),
            ("search", .picker(slot), .search),
            ("clip", .clip(slot), .builtin),
        ]
        for (name, route, tab) in routes {
            let renderer = ImageRenderer(content: frame(SettingsModel.demo(route: route, tab: tab), ui))
            renderer.scale = 1
            let image = try #require(renderer.cgImage, "\(name) did not render")
            #expect(CGFloat(image.width) == expected.width, "\(name) width")
            #expect(CGFloat(image.height) == expected.height, "\(name) height")
        }
    }

    @Test func theSettingsBodyIsTheExpandedWidthByTheSettingsHeight() {
        let size = SettingsView.bodySize(notch: CGSize(width: 200, height: 37))
        #expect(size == CGSize(width: Metrics.expandedWidth, height: 37 + SettingsLayout.height))
        #expect(SettingsView.bodySize(notch: CGSize(width: 200, height: 32)).height == 32 + SettingsLayout.height)
    }

    @Test func everyRouteLaysOutAtTheSameHeight() {
        let ui = notchUI()
        let want = ui.notch.height + SettingsLayout.height
        let states: [(SettingsRoute, PickerTab)] = [
            (.main, .builtin), (.picker(slot), .builtin), (.picker(slot), .files),
            (.picker(slot), .library("appleMusic")), (.picker(slot), .search), (.clip(slot), .builtin),
        ]
        for (route, tab) in states {
            let view = SettingsView(ui: ui).environment(\.settingsModel, SettingsModel.demo(route: route, tab: tab))
            #expect(hostedHeight(of: view, width: Metrics.expandedWidth) == want, "\(route) \(tab)")
        }
    }

    @Test func theMainPageIsAsTallAsSettingsMetricsSays() {
        let ui = notchUI()
        let page = SettingsMainPage(model: SettingsModel.demo(route: .main), ui: ui, height: nil)
        #expect(hostedHeight(of: page, width: Metrics.expandedWidth) == SettingsMetrics.mainHeight)
        #expect(SettingsMetrics.mainHeight <= SettingsLayout.height)
    }

    @Test func withoutAModelTheViewIsEmpty() {
        let host = NSHostingView(rootView: SettingsView(ui: notchUI()).frame(width: 400))
        #expect(host.fittingSize.height == 0)
    }

    @Test func statesTheDemoDoesNotShowStillRender() async throws {
        let ui = notchUI()
        // A library that is blocked.
        let blocked = rigModel()
        blocked.perform(.open)
        blocked.perform(.editSlot(slot))
        blocked.perform(.tab(.library("blocked")))
        await blocked.settled()
        guard case .blocked = blocked.libraryState("blocked").phase else { Issue.record("library not blocked"); return }
        // A file that cannot be clipped: the editor has a message and only Back.
        let drm = rigModel(inspect: .failure(.protected))
        drm.perform(.open)
        drm.perform(.editSlot(slot))
        drm.perform(.clipTone("system/Glass"))
        await drm.settled()
        #expect(drm.draft?.error == .protected)
        for model in [blocked, drm] {
            let renderer = ImageRenderer(content: frame(model, ui))
            renderer.scale = 1
            #expect(renderer.cgImage != nil)
            let view = SettingsView(ui: ui).environment(\.settingsModel, model)
            #expect(hostedHeight(of: view, width: Metrics.expandedWidth) == ui.notch.height + SettingsLayout.height)
        }
    }

    // MARK: Click targets

    @Test func listRowsAreInListAndEveryOtherControlIsNot() {
        let samples: [SettingsAction] = [
            .open, .back, .toggleEnabled, .editSlot(slot), .playSlot(slot), .resetSlot(slot),
            .tab(.builtin), .tab(.library("appleMusic")),
            .choose(.none), .choose(.builtin("system/Glass")), .choose(.clip("c")), .clipTone("system/Glass"),
            .chooseFile, .deleteClip("c"),
            .librarySongs, .libraryPlaylists, .libraryPlaylist("p"), .libraryMore, .librarySong("s"),
            .libraryAction("privacy"), .submitSearch, .searchResult(1), .openStore("https://music.apple.com/x"),
            .playDraft, .saveDraft,
        ]
        for action in samples { #expect(action.inList == drawnAsListRow(action), "\(action)") }
        #expect(samples.filter(\.inList).count == 10)
    }

    // MARK: Native regions (live drawing)

    private var panel: CGSize { CGSize(width: Metrics.expandedWidth, height: 37 + SettingsLayout.height) }

    private func live(_ model: SettingsModel) -> some View {
        SettingsView(ui: notchUI()).environment(\.settingsModel, model)
    }

    @Test func theMainPageHasOneDragRegionForTheVolume() {
        let regions = nativeRegions(of: live(SettingsModel.demo(route: .main)), size: panel)
        #expect(regions.map(\.kind) == [.drag])
        #expect(regions.allSatisfy { panel.width >= $0.rect.maxX && $0.rect.width > 0 })
    }

    @Test func thePickerHasOneTextRegionForTheField() {
        for tab in [PickerTab.builtin, .files, .search] {
            let regions = nativeRegions(of: live(SettingsModel.demo(route: .picker(slot), tab: tab)), size: panel)
            #expect(regions.map(\.kind) == [.text], "\(tab)")
        }
    }

    @Test func theClipEditorHasTheWindowLengthAndFadeStrips() {
        let regions = nativeRegions(of: live(SettingsModel.demo(route: .clip(slot))), size: panel)
        // The 30 s demo source has no overview strip: waveform, length and fade.
        #expect(regions.map(\.kind) == [.drag, .drag, .drag])
        let waveform = regions.map(\.rect.height).max() ?? 0
        #expect(waveform == SettingsMetrics.waveformHeight)
    }

    @Test func aClipThatCannotBeClippedHasNoStrips() async {
        let drm = rigModel(inspect: .failure(.protected))
        drm.perform(.open)
        drm.perform(.editSlot(slot))
        drm.perform(.clipTone("system/Glass"))
        await drm.settled()
        #expect(nativeRegions(of: live(drm), size: panel).isEmpty)
    }

    @Test func snapshotsDrawNoNativeRegions() {
        let view = live(SettingsModel.demo(route: .picker(slot), tab: .search)).environment(\.bellhopSnapshot, true)
        #expect(nativeRegions(of: view, size: panel).isEmpty)
    }
}

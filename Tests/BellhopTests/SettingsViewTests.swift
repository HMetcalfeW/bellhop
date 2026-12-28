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

/// The 1 x 1 region the probe adds beside the view. `NativeRegionsKey` reduces the whole tree into
/// one array, so an array that carries the sentinel carries every region of the same update.
private let sentinel = CGRect(x: 0, y: 0, width: 1, height: 1)

/// The native regions a view publishes when it is drawn live (AppKit strips and the text field included).
/// It returns once the sentinel has arrived, so an empty result means the view drew none. A cancelled
/// task throws, so it never returns the empty default.
@MainActor private func nativeRegions(of view: some View, size: CGSize) async throws -> [NativeRegion] {
    let box = RegionBox()
    let probe = view
        .frame(width: size.width, height: size.height, alignment: .top)
        .overlay(alignment: .topLeading) { Color.clear.frame(width: sentinel.width, height: sentinel.height).nativeRegion(.drag) }
        .coordinateSpace(name: IslandSpace.name)
        .onPreferenceChange(NativeRegionsKey.self) { box.regions = $0 }
    let host = NSHostingView(rootView: probe)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    try await mainActorWait { box.regions.contains { $0.rect == sentinel } }
    withExtendedLifetime((window, host)) {}
    return box.regions.filter { $0.rect != sentinel }
}

// MARK: - Fakes for the states the demo model does not show

private final class SilentPlayer: SoundPreviewing {
    func preview(_ c: SoundChoice, as moment: SoundMoment) {}
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool { true }
    func stopPreview() {}
}

private final class BlockedLibrary: SongLibrary {
    let id = "blocked"
    let title = "Apple Music"
    func access() async -> LibraryAccess {
        .blocked("Bellhop can't read your Music library.", LibraryAction(id: "privacy", label: "Open Privacy Settings"))
    }
    func perform(_ action: LibraryAction, text: String?) async {}
    func playlists() async throws -> [LibraryPlaylist] { [] }
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage { LibraryPage(songs: [], next: nil) }
}

private func rigModel(inspect: Result<TimeInterval, ClipError>? = nil,
                      libraries: [SongLibrary] = [BlockedLibrary()]) -> SettingsModel {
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
        libraries: libraries, clips: work, previewsDir: dir.appendingPathComponent("previews"), effect: { _ in })
}

/// Whether the views draw this action's control as a row inside a scrolling list. The switch is
/// exhaustive on purpose: a new `SettingsAction` will not compile until someone decides.
private func drawnAsListRow(_ a: SettingsAction) -> Bool {
    switch a {
    case .previewPicker(.defaultSound): false
    case .openPage, .appearance, .openHooks, .choose, .clipTone, .chooseFile, .deleteClip, .libraryPlaylists, .libraryPlaylist, .librarySong,
         .libraryAction, .searchResult, .previewPicker, .smart(.chooseModel),
         .toggleHook, .confirmHookOff, .cancelHookOff, .repairHook,
         .toggleApproval, .confirmApprovalOn, .cancelApprovalOn, .repairApproval,
         // The Sounds sections scroll under the two master rows.
         .editSlot, .playSlot,
         .toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .togglePullRequests, .toggleExternalSignals,
         .toggleClaudeUsage, .toggleClaudeCost, .toggleCodexUsage, .toggleAgyUsage, .toggleRefreshUsageWhileIdle,
         .toggleProviderDetails, .openWaitingShortcut,
         .openRepository, .openFeedback, .quit, .update, .toggleUpdateChecks, .openReleases,
         .requestRestore, .cancelRestore, .confirmRestore:
        true
    case .agents(let action):
        // Try Again is drawn inside the Agents list, so it answers `inList` though the action alone does not.
        action.inList || action == .retry
    case .phone(let action): action.inList
    case .open, .back, .toggleEnabled, .resetSlot, .tab, .librarySongs, .clipControl,
         .submitSearch, .openStore, .playDraft, .saveDraft, .cancelClipDeletion, .confirmClipDeletion,
         .smart,
         .setWaitingShortcut:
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
            #expect(CGFloat(image.width) == body.width + 2 * Metrics.ear(.expanded), "\(name) width")
            #expect(CGFloat(image.height) == ui.notch.height + SettingsLayout.height(for: route), "\(name) height")
        }
    }

    @Test(arguments: SettingsDemoState.allCases)
    func everyDemoStateRendersAtTheIslandSize(state: SettingsDemoState) throws {
        let body = SettingsView.bodySize(notch: notchUI().notch)
        let px = try shot(state)
        let height = switch state {
        case .clip, .clipLong, .clipLoading, .clipError, .clipNotice: SettingsMetrics.clipHeight(showsOverview: true)
        default: SettingsLayout.full
        }
        #expect(CGFloat(px.width) == body.width + 2 * Metrics.ear(.expanded), "\(state) width")
        #expect(CGFloat(px.height) == pxNotch.height + height, "\(state) height")
    }

    @Test func checkingFromTheSoundRowShowsItsLevelWithoutHidingTheNotificationReason() async throws {
        let model = SettingsModel.demo(route: .main,
                                       soundCheckResult: SoundCheckResult(volume: 0.21, outcome: .submitted(usingFallback: false)))
        model.store.lastSilentSound = SilentSound(moment: .finished, reason: .disabled)
        let lastAlert = "Last silent alert · Finished · Play sounds is off"
        #expect(model.status.text == lastAlert)
        let check = model.spaceAction(of: .editSlot(slot))
        #expect(check == .playSlot(slot))
        model.perform(check)
        #expect(model.status.text == "\(lastAlert)\nFinished check · Effective volume 21% · Sent to audio output")
        model.islandClosed()
        #expect(model.status.text == lastAlert)

        let px = try shot(.mainSoundCheck, scale: 2)
        let bounds = SettingsView.bodySize(notch: pxNotch)
        let lineHeight = SettingsMetrics.statusHeight / 2
        let x = Metrics.ear(.expanded) + 18
        let y = bounds.height - SettingsMetrics.pageFoot - SettingsMetrics.statusHeight
        let first = CGRect(x: x, y: y, width: 320, height: lineHeight)
        let second = first.offsetBy(dx: 0, dy: lineHeight)
        let (firstInk, secondInk) = await px.scan { ($0.brightest(in: first), $0.brightest(in: second)) }
        #expect(firstInk > 80 && secondInk > 80)
    }

    @Test func theUnsavedLineAndTheSilentAlertEachFitOneLineOfTheFoot() async throws {
        let lines = SettingsModel.demo(.mainNotSaved).status.text.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        for line in lines {
            let width = (line as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
            #expect(width <= Metrics.expandedWidth - 2 * SettingsGrid.pad, "\(line)")
        }

        let px = try shot(.mainNotSaved, scale: 2)
        let bounds = SettingsView.bodySize(notch: pxNotch)
        let lineHeight = SettingsMetrics.statusHeight / 2
        let first = CGRect(x: Metrics.ear(.expanded) + 18,
                           y: bounds.height - SettingsMetrics.pageFoot - SettingsMetrics.statusHeight,
                           width: 320, height: lineHeight)
        let second = first.offsetBy(dx: 0, dy: lineHeight)
        let (firstInk, secondInk) = await px.scan { ($0.brightest(in: first), $0.brightest(in: second)) }
        #expect(firstInk > 80 && secondInk > 80)
    }

    @Test(arguments: [true, false])
    func keyboardFocusShowsThePlayGlyphOnlyForAnAssignedSound(assigned: Bool) async throws {
        let model = SettingsModel.demo(route: .main)
        if !assigned {
            model.store.update { $0.set(SoundChoice.none, bucket: slot.bucket, moment: slot.moment) }
        }
        model.highlight(.editSlot(slot))
        let ui = notchUI()
        let renderer = ImageRenderer(content: frame(model, ui).environment(\.colorScheme, .dark))
        renderer.scale = 1
        let px = Shot(try #require(renderer.cgImage))
        // Codex Finished is the second section's second row.
        let column = CGRect(x: Metrics.ear(.expanded) + 10, y: ui.notch.height + 120 + 128 + 32,
                            width: 34, height: 32)
        if assigned {
            let (hue, glyph) = await px.scan { ($0.chroma(in: column, over: 24), $0.brightest(in: column)) }
            #expect(hue.isEmpty)
            #expect(glyph > 200)
        } else {
            #expect(px.isColour(column.minX + 18, column.midY, Phase.yourTurn.tintHex))
        }
    }

    @Test func theSettingsBodyIsTheExpandedWidthByTheSettingsHeight() {
        let size = SettingsView.bodySize(notch: CGSize(width: 200, height: 37))
        #expect(size == CGSize(width: Metrics.expandedWidth, height: 37 + SettingsLayout.full))
        #expect(SettingsView.bodySize(notch: CGSize(width: 200, height: 32)).height == 32 + SettingsLayout.full)
    }

    @Test func everyRouteLaysOutAtItsPageHeight() {
        let ui = notchUI()
        let states: [(SettingsRoute, PickerTab)] = [
            (.main, .builtin), (.picker(slot), .builtin), (.picker(slot), .files),
            (.picker(slot), .library("appleMusic")), (.picker(slot), .search), (.clip(slot), .builtin),
        ]
        for (route, tab) in states {
            let view = SettingsView(ui: ui).environment(\.settingsModel, SettingsModel.demo(route: route, tab: tab))
            #expect(hostedHeight(of: view, width: Metrics.expandedWidth) == ui.notch.height + SettingsLayout.height(for: route),
                    "\(route) \(tab)")
        }
    }

    @Test func theMainPageFillsTheFullBodyWhateverTheSectionsAdd() {
        let ui = notchUI()
        let model = SettingsModel.demo(route: .main)
        #expect(model.pageHeight == SettingsLayout.full)
        #expect(ui.settingsPageHeight(model) == SettingsLayout.full)
        #expect(SettingsMetrics.mainHeight(sections: SoundAgent.buckets().count) + SettingsMetrics.pageFoot > SettingsLayout.full,
                "the four sections are taller than the page: they scroll")
        let view = SettingsView(ui: ui).environment(\.settingsModel, model)
        #expect(hostedHeight(of: view, width: Metrics.expandedWidth) == ui.notch.height + SettingsLayout.full)
    }

    @Test func aSnapshotOfTheMainPageDrawsTheListFromItsTopOrFromItsEnd() throws {
        let ui = notchUI()
        func render(atEnd: Bool) throws -> Shot {
            let model = SettingsModel.demo(route: .main, listAtEnd: atEnd)
            let renderer = ImageRenderer(content: frame(model, ui).environment(\.colorScheme, .dark))
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        let rest = try render(atEnd: false)
        let end = try render(atEnd: true)
        #expect(rest.width == end.width && rest.height == end.height)
        // Each section's name row is 32 pt tall and the sections repeat every 128 pt, under the play and
        // volume rows. Three show at once, so the page is drawn from the top when its first three names
        // are the roster's first three, and from its end when they are the next three: the end shows the
        // last section, which the top hides, and the first, which the end hides.
        let ear = Metrics.ear(.expanded)
        func name(_ section: Int) -> CGRect {
            CGRect(x: ear + 20, y: pxNotch.height + 88 + 128 * CGFloat(section), width: 200, height: 32)
        }
        let shown = 3
        #expect(SoundAgent.buckets().count == shown + 1, "the names below are the first three at rest and the last three from the end")
        for section in 0..<shown - 1 {
            #expect(end.matches(name(section), rest, name(section + 1)),
                    "from the end the section at rest's position \(section + 1) is drawn \(section) up")
        }
        for section in 0..<shown {
            #expect(!end.matches(name(2), rest, name(section)), "the last section is not the section at rest's position \(section)")
        }
        #expect(!end.matches(name(0), rest, name(0)), "the first section is gone from the end")
        #expect(!rest.matches(name(0), rest, name(1)), "the names are drawn")
        #expect(try render(atEnd: false).isEqual(to: rest), "a render is repeatable")
        #expect(try render(atEnd: true).isEqual(to: end), "so is the render from the end")
    }

    @Test func theMainEndDemoStateIsTheOnlySoundsStateDrawnFromItsEnd() throws {
        let ui = notchUI()
        func render(_ state: SettingsDemoState) throws -> Shot {
            let renderer = ImageRenderer(content: frame(SettingsModel.demo(state), ui).environment(\.colorScheme, .dark))
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        #expect(SettingsModel.demo(.mainEnd).listAtEnd)
        for state in [SettingsDemoState.main, .mainHover, .mainOff, .mainLong] {
            #expect(!SettingsModel.demo(state).listAtEnd, "\(state)")
        }
        #expect(!(try render(.mainEnd)).isEqual(to: try render(.main)), "the end shot differs from the top shot")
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
            #expect(hostedHeight(of: view, width: Metrics.expandedWidth) == ui.notch.height + SettingsLayout.height(for: model.route))
        }
    }

    // MARK: Click targets

    @Test func generalAndUsageControlsUseTheScrollingViewport() {
        let rows: [SettingsAction] = [.toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .togglePullRequests,
                                     .toggleExternalSignals, .openPage(.usageAndCosts), .toggleClaudeUsage, .toggleClaudeCost,
                                     .toggleCodexUsage, .toggleAgyUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails,
                                     .openWaitingShortcut]
        for row in rows {
            #expect(drawnAsListRow(row))
            #expect(IslandTarget.settings(row).fallbackScrollRegion == .subMode)
        }
    }

    @Test func listRowsAreInListAndEveryOtherControlIsNot() {
        let samples: [SettingsAction] = [
            .open, .back, .toggleEnabled, .editSlot(slot), .playSlot(slot), .resetSlot(slot),
            .tab(.builtin), .tab(.library("appleMusic")),
            .choose(.none), .choose(.builtin("system/Glass")), .choose(.clip("c")), .clipTone("system/Glass"),
            .chooseFile, .deleteClip("c"), .cancelClipDeletion, .confirmClipDeletion("c"),
            .previewPicker(.choice(.builtin("system/Glass"))), .previewPicker(.defaultSound),
            .previewPicker(.choice(.clip("c"))), .previewPicker(.song("s")), .previewPicker(.track(1)),
            .librarySongs, .libraryPlaylists, .libraryPlaylist("p"), .librarySong("s"),
            .libraryAction("privacy"), .submitSearch, .searchResult(1), .openStore("https://music.apple.com/x"),
            .playDraft, .saveDraft, .openPage(.appearance), .appearance(.palette(.iris)),
        ]
        for action in samples { #expect(action.inList == drawnAsListRow(action), "\(action)") }
        #expect(samples.filter(\.inList).count == 19, "the two slot targets are list rows")
        #expect(!SettingsAction.toggleEnabled.inList, "the master switch stays above the list")
    }

    // MARK: Pages and Back

    @Test func theHeaderNamesThePageYouAreOn() {
        #expect(SettingsModel.demo(route: .main).pageTitle == "Sounds")
        #expect(SettingsModel.demo(route: .picker(slot)).pageTitle == "Sound")
        #expect(SettingsModel.demo(route: .clip(slot)).pageTitle == "Clip")
        #expect(SettingsModel.demo(.libraryPlaylists).pageTitle == "Playlists")
        #expect(SettingsModel.demo(.libraryOpen).pageTitle == "Late Night Jazz")
        // Anywhere else Back is the one Back.
        for m in [SettingsModel.demo(route: .main), .demo(route: .picker(slot)), .demo(route: .clip(slot)),
                  .demo(.library), .demo(.files), .demo(.search)] {
            #expect(m.backAction == .back, "\(String(describing: m.route)) \(m.tab)")
        }
    }

    @Test func backFromAnOpenPlaylistShowsPlaylistsThenTheSongsThenTheMainPage() async throws {
        let m = SettingsModel.demo(.libraryOpen)
        #expect(m.backAction == .libraryPlaylists)
        m.perform(.back)
        var state = m.libraryState("appleMusic")
        #expect(state.showsPlaylists && state.openPlaylist == nil, "Playlists")
        #expect(m.pageTitle == "Playlists")
        #expect(m.backAction == .librarySongs)
        m.perform(.back)
        state = m.libraryState("appleMusic")
        #expect(!state.showsPlaylists && state.openPlaylist == nil, "the songs")
        #expect(m.pageTitle == "Sound")
        #expect(m.backAction == .back)
        m.perform(.back)
        #expect(m.route == .main)
        await m.settled()
    }

    @Test func theSegmentedControlIsAbsentOnPlaylistsAndOnAnOpenPlaylistOnly() {
        #expect(!SettingsModel.demo(.libraryPlaylists).showsSegments)
        #expect(!SettingsModel.demo(.libraryOpen).showsSegments)
        for m in [SettingsModel.demo(.library), .demo(.builtin), .demo(.files), .demo(.search), .demo(.libraryBlocked)] {
            #expect(m.showsSegments, "\(m.tab)")
        }
    }

    @Test func theCrumbShortensOtherAgentsAndNothingElse() {
        let other = SoundSlot(bucket: "other", moment: .attention)
        #expect(SettingsRows.crumb(other) == "Other agents · Needs you")
        #expect(SettingsRows.crumb(other, short: true) == "Other · Needs you")
        for bucket in ["claude", "codex"] {
            let s = SoundSlot(bucket: bucket, moment: .finished)
            #expect(SettingsRows.crumb(s, short: true) == SettingsRows.crumb(s))
        }
        #expect(SettingsRows.crumb(slot) == "Codex · Finished")
    }

    // MARK: Native regions (live drawing)

    private var panel: CGSize { CGSize(width: Metrics.expandedWidth, height: 37 + SettingsLayout.full) }

    private func live(_ model: SettingsModel) -> some View {
        SettingsView(ui: notchUI()).environment(\.settingsModel, model)
    }

    @Test func theMainPageHasOneDragRegionForTheVolume() async throws {
        let regions = try await nativeRegions(of: live(SettingsModel.demo(route: .main)), size: panel)
        #expect(regions.map(\.kind) == [.drag])
        #expect(regions.allSatisfy { panel.width >= $0.rect.maxX && $0.rect.width > 0 })
    }

    @Test func thePickerHasOneTextRegionForTheField() async throws {
        for tab in [PickerTab.builtin, .files, .search] {
            let regions = try await nativeRegions(of: live(SettingsModel.demo(route: .picker(slot), tab: tab)), size: panel)
            #expect(regions.map(\.kind) == [.text], "\(tab)")
        }
    }

    @Test func theClipEditorHasTheWindowLengthAndFadeStrips() async throws {
        let regions = try await nativeRegions(of: live(SettingsModel.demo(route: .clip(slot))), size: panel)
        // The 30 s demo source has no overview strip: waveform, length and fade.
        #expect(regions.map(\.kind) == [.drag, .drag, .drag])
        let waveform = regions.map(\.rect.height).max() ?? 0
        #expect(waveform == SettingsMetrics.waveformHeight)
    }

    @Test func aClipThatCannotBeClippedHasNoStrips() async throws {
        let drm = rigModel(inspect: .failure(.protected))
        drm.perform(.open)
        drm.perform(.editSlot(slot))
        drm.perform(.clipTone("system/Glass"))
        await drm.settled()
        // The same panel with a clippable source draws the strips, so an empty result here is the view's answer.
        let control = try await nativeRegions(of: live(SettingsModel.demo(route: .clip(slot))), size: panel)
        try #require(control.map(\.kind) == [.drag, .drag, .drag])
        #expect(try await nativeRegions(of: live(drm), size: panel).isEmpty)
    }

    @Test func snapshotsDrawNoNativeRegions() async throws {
        let model = SettingsModel.demo(route: .picker(slot), tab: .search)
        // The same page drawn live has its text field, so an empty snapshot is the snapshot's doing.
        let control = try await nativeRegions(of: live(model), size: panel)
        try #require(control.map(\.kind) == [.text])
        let view = live(model).environment(\.bellhopSnapshot, true)
        #expect(try await nativeRegions(of: view, size: panel).isEmpty)
    }
}

// MARK: - The island's bottom edge (the list reaches it)

// Each case hosts one live window and waits, awaited, for what the island publishes: the main
// actor is free while it waits.
@MainActor @Suite struct SettingsListReachTests {
    init() { _ = TestEnv.support }

    private let bottom = SettingsView.bodySize(notch: pxNotch).height

    /// The island hosted live with `model`, returned once it has published targets and `ready` holds.
    /// A test can wait for a region or run additional checks before the window is released.
    private func controller(for model: SettingsModel, availableHeight: CGFloat = .infinity,
                            whileMounted check: ((IslandController, NSView) async throws -> Void)? = nil,
                            ready: (IslandUI) -> Bool = { _ in true }) async throws -> IslandController {
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        c.set(.expanded, opener: .click)
        let ui = c.ui
        ui.notch = pxNotch
        ui.mode = .expanded
        ui.settingsOpen = true
        ui.settingsModel = model
        ui.availableSettingsHeight = availableHeight
        let size = Metrics.panelSize(notch: ui.notch)
        let root = IslandView(store: c.store, history: c.history, ui: ui).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { !ui.targets.isEmpty && ready(ui) }
        try await check?(c, host)
        withExtendedLifetime((window, host)) {}
        return c
    }

    private static func hasList(_ ui: IslandUI) -> Bool { ui.listRegion != nil }
    private static func hasVolume(_ ui: IslandUI) -> Bool { ui.nativeRegions.contains { $0.kind == .drag } }
    /// The Sounds page is up: its volume strip and the list under the master rows are both published.
    private static func hasMainPage(_ ui: IslandUI) -> Bool { hasVolume(ui) && hasList(ui) }
    private static func hasField(_ ui: IslandUI) -> Bool { ui.nativeRegions.contains { $0.kind == .text } }
    private static func hasBack(_ ui: IslandUI) -> Bool { ui.targets.contains { $0.target == .settings(.back) } }

    @Test func appearanceClassicAndResetScrollIntoViewWithTheBackDiscPinned() async throws {
        let model = SettingsModel.demo(route: .root)
        let entry = SettingsAction.openPage(.appearance)
        model.highlight(entry)
        model.perform(entry)
        let classic = SettingsAction.appearance(.palette(.classic))
        let reset = SettingsAction.appearance(.reset)
        _ = try await controller(for: model, availableHeight: 180, whileMounted: { c, host in
            let region = try #require(c.ui.listRegion)
            let back = try #require(frame(of: .back, in: c))
            #expect(back.maxY <= region.minY)
            #expect(c.hit(CGPoint(x: back.midX, y: back.midY)) == .settings(.back))
            #expect(c.ui.targets.allSatisfy { frame in
                if case .jump = frame.target { return false }
                return true
            }, "sample sessions register no click targets")

            for action in [classic, reset] {
                #expect(!Self.visible(.settings(action), in: c.ui))
                model.highlight(action)
                try await mainActorWait {
                    host.layoutSubtreeIfNeeded()
                    return Self.visible(.settings(action), in: c.ui)
                }
            }
            model.perform(model.keyBack()!)
            try await mainActorWait {
                host.layoutSubtreeIfNeeded()
                return Self.visible(.settings(entry), in: c.ui)
            }
            #expect(model.keyFocus == entry)
        }, ready: Self.hasBack)
    }

    @Test func usageOpensFromTheScrollingRootAndBackRevealsItsRow() async throws {
        let model = SettingsModel.demo(.root)
        model.updateSystem {
            $0.claudeUsage = nil
            $0.showClaudeCost = false
        }
        let disclosure = SettingsAction.openPage(.usageAndCosts)
        let about = IslandTarget.settings(.openPage(.about))
        _ = try await controller(for: model, availableHeight: 148, whileMounted: { c, host in
            #expect(!Self.visible(.settings(disclosure), in: c.ui))
            model.highlight(.openPage(.about))
            try await mainActorWait {
                host.layoutSubtreeIfNeeded()
                return Self.visible(about, in: c.ui)
            }
            let viewport = try #require(c.ui.listRegion)
            let header = CGRect(x: viewport.minX, y: viewport.minY - pxNotch.height,
                                width: viewport.width, height: pxNotch.height)
            let clippedRow = try #require(c.ui.targets.first { frame in
                guard case .settings(let action) = frame.target, action.inList else { return false }
                return !frame.rect.intersection(header).isEmpty
            })
            #expect(clippedRow.scrollRegion == .subMode)
            let clipped = clippedRow.rect.intersection(header)
            #expect(c.hit(CGPoint(x: clipped.midX, y: clipped.midY)) != clippedRow.target)

            model.highlight(disclosure)
            try await mainActorWait {
                host.layoutSubtreeIfNeeded()
                return Self.visible(.settings(disclosure), in: c.ui)
            }
            c.settingsAction = { model.perform($0) }
            let row = try #require(c.ui.targets.first { $0.target == .settings(disclosure) })
            #expect(row.scrollRegion == .subMode)
            #expect(row.rect.height == SettingsMetrics.playRowHeight)
            let entry = try #require(c.hit(CGPoint(x: row.rect.midX, y: row.rect.midY)))
            #expect(entry == .settings(disclosure))
            c.perform(entry)
            try #require(model.route == .usageAndCosts)
            try await mainActorWait {
                host.layoutSubtreeIfNeeded()
                return Self.visible(.settings(.toggleCodexUsage), in: c.ui)
            }
            let details = try #require(c.ui.targets.first { $0.target == .settings(.toggleProviderDetails) })
            let outside = CGPoint(x: details.rect.midX, y: details.rect.midY)
            #expect(details.scrollRegion == .subMode)
            #expect(c.ui.listRegion?.contains(outside) == false)
            #expect(c.hit(outside) != details.target)
            #expect(frame(of: .toggleClaudeUsage, in: c) == nil, "a checking switch has no target")
            #expect(frame(of: .toggleClaudeCost, in: c) == nil, "cost is unavailable before Claude usage")
            let back = try #require(frame(of: .back, in: c))
            let backAction = try #require(c.hit(CGPoint(x: back.midX, y: back.midY)))
            try #require(backAction == .settings(.back))
            c.perform(backAction)
            try #require(model.route == .root && model.keyFocus == disclosure)
            try await mainActorWait {
                host.layoutSubtreeIfNeeded()
                return Self.visible(.settings(disclosure), in: c.ui)
            }
            #expect(model.returnedRootRow == .usageAndCosts)
        }, ready: Self.hasList)
    }

    @Test func generalScrollsToTheWaitingShortcutWithoutAUsageTarget() async throws {
        let model = SettingsModel.demo(.general)
        model.updateSystem { $0.providerDetailsError = SystemRows.providerDetailsRevokeError }
        let shortcut = IslandTarget.settings(.openWaitingShortcut)
        _ = try await controller(for: model, availableHeight: 148, whileMounted: { c, host in
            #expect(!Self.visible(shortcut, in: c.ui))
            model.highlight(.openWaitingShortcut)
            try await mainActorWait {
                host.layoutSubtreeIfNeeded()
                return Self.visible(shortcut, in: c.ui)
            }
            let listTargets = c.ui.targets.filter { $0.scrollRegion == .subMode }
            #expect(Set(listTargets.map(\.target)) == Set(model.keyRows.map(IslandTarget.settings)))
            let row = try #require(listTargets.first { $0.target == shortcut })
            #expect(c.hit(CGPoint(x: row.rect.midX, y: row.rect.midY)) == shortcut)
        }, ready: Self.hasList)
    }

    private static func visible(_ target: IslandTarget, in ui: IslandUI) -> Bool {
        guard let region = ui.listRegion, let frame = ui.targets.first(where: { $0.target == target }) else {
            return false
        }
        return region.contains(CGPoint(x: frame.rect.midX, y: frame.rect.midY))
    }

    @Test func aPointInTheLast4PointsResolvesToTheRowUnderIt() async throws {
        let c = try await controller(for: SettingsModel.demo(route: .picker(slot), tab: .builtin), ready: Self.hasList)
        let region = try #require(c.ui.listRegion)
        #expect(abs(region.maxY - bottom) < 0.5, "the list ends at \(region.maxY), the island at \(bottom)")
        let x = region.minX + 120
        for y in [bottom - 1, bottom - 2, bottom - 3.5] {
            let hit = try #require(c.hit(CGPoint(x: x, y: y)), "nothing at y \(y)")
            guard case .settings(let action) = hit else { Issue.record("\(hit) is not a settings control"); return }
            #expect(action.inList, "\(action) is not a list row")
            let frame = try #require(c.ui.targets.first { $0.target == hit })
            #expect(frame.rect.contains(CGPoint(x: x, y: y)))
            #expect(frame.rect.maxY >= y)
        }
    }

    @Test func aShortListLeavesItsEmptyFootToNothingUnderneath() async throws {
        // My files with no saved clips: two short rows, then empty list. The region still reaches the edge.
        let c = try await controller(for: SettingsModel.demo(.filesEmpty), ready: Self.hasList)
        let region = try #require(c.ui.listRegion)
        #expect(abs(region.maxY - bottom) < 0.5)
        #expect(c.hit(CGPoint(x: region.minX + 120, y: bottom - 2)) == nil)
    }

    /// The frame of the target for `action` on the page, in island coordinates.
    private func frame(of action: SettingsAction, in c: IslandController) -> CGRect? {
        c.ui.targets.first { $0.target == .settings(action) }?.rect
    }

    @Test func focusedPickerNameAndPlayHaveSeparateHitTargets() async throws {
        let model = SettingsModel.demo(route: .picker(slot), tab: .builtin)
        let name = SettingsAction.choose(.builtin("system/Bottle"))
        let play = SettingsAction.previewPicker(.choice(.builtin("system/Bottle")))
        model.highlight(name)
        let c = try await controller(for: model, ready: { ui in
            ui.listRegion != nil && ui.targets.contains { $0.target == .settings(play) }
        })
        let nameFrame = try #require(frame(of: name, in: c))
        let playFrame = try #require(frame(of: play, in: c))
        let region = try #require(c.ui.listRegion)
        #expect(region.maxY < bottom - SettingsMetrics.pageFoot, "both keyboard hints fit beneath the live list")
        #expect(!nameFrame.intersects(playFrame))
        #expect(c.hit(CGPoint(x: nameFrame.midX, y: nameFrame.midY)) == .settings(name))
        #expect(c.hit(CGPoint(x: playFrame.midX, y: playFrame.midY)) == .settings(play))
    }

    @Test func theNextArrowAfterPointerBackStartsAtTheRestoredRow() async throws {
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        let root = soundToneRoot(["Tone A.aiff", "Tone B.aiff", "Tone C.aiff"])
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: root)])
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"), legacySound: { nil })
        c.soundStore = store
        c.soundLibrary = library
        c.sounds = SoundPlayer(store: store, library: library, output: RecordingOutput())
        c.set(.expanded, opener: .click)
        c.wireSettings()
        c.perform(.settings(.open))
        c.perform(.settings(.editSlot(slot)))
        let model = try #require(c.settingsModel)
        model.setQuery("Tone")
        c.handle(.move(1))
        c.handle(.move(1))
        #expect(model.keyFocus == .choose(.builtin("system/Tone B")))
        model.perform(.clipTone("system/Tone B"))
        await model.settled()
        try #require(model.route == .clip(slot))

        c.ui.hovered = .settings(.back)
        c.perform(.settings(.back))
        #expect(model.keyFocus == .choose(.builtin("system/Tone B")))
        c.handle(.move(1))
        #expect(model.keyFocus == .choose(.builtin("system/Tone C")))
    }

    @Test func theMarkColumnPlaysAndTheRestOfTheRowEdits() async throws {
        let c = try await controller(for: SettingsModel.demo(route: .main), ready: Self.hasMainPage)
        let playable = SoundSlot(bucket: "codex", moment: .finished)
        let row = try #require(frame(of: .editSlot(playable), in: c))
        #expect(row.width == 540 && row.height == 32)
        #expect(c.hit(CGPoint(x: row.minX + 17, y: row.midY)) == .settings(.playSlot(playable)), "x 10 to 44 plays")
        #expect(c.hit(CGPoint(x: row.minX + 33, y: row.midY)) == .settings(.playSlot(playable)))
        #expect(c.hit(CGPoint(x: row.minX + 36, y: row.midY)) == .settings(.editSlot(playable)), "x 46 on edits")
        #expect(c.hit(CGPoint(x: row.maxX - 10, y: row.midY)) == .settings(.editSlot(playable)))
        let play = try #require(frame(of: .playSlot(playable), in: c))
        #expect(play.width == 34 && play.minX == row.minX && play.height == row.height)
    }

    @Test func aSilentSlotsMarkColumnEditsBecauseThereIsNothingToPlay() async throws {
        // The demo's silent slot is below the fold, so silence one that shows.
        let model = SettingsModel.demo(route: .main)
        let silent = SoundSlot(bucket: "claude", moment: .error)
        model.store.update { $0.set(SoundChoice.none, bucket: silent.bucket, moment: silent.moment) }
        let c = try await controller(for: model, ready: Self.hasMainPage)
        let row = try #require(frame(of: .editSlot(silent), in: c))
        #expect(frame(of: .playSlot(silent), in: c) == nil)
        #expect(c.hit(CGPoint(x: row.minX + 17, y: row.midY)) == .settings(.editSlot(silent)))
    }

    @Test func theLibraryPageHasAPlaylistsRowAtY80AndNoSongsSwitchAndFourSegments() async throws {
        let c = try await controller(for: SettingsModel.demo(.library), ready: Self.hasList)
        let playlists = try #require(frame(of: .libraryPlaylists, in: c))
        #expect(playlists.minY == 37 + 80 && playlists.height == 32, "\(playlists)")
        #expect(frame(of: .librarySongs, in: c) == nil, "the text switch is gone")
        let tabs = c.ui.targets.filter { if case .settings(.tab) = $0.target { true } else { false } }
        #expect(tabs.count == 4 && tabs.allSatisfy { $0.rect.height == 28 && $0.rect.minY == 37 + 8 })
        let back = try #require(frame(of: .back, in: c))
        #expect(back.width == 28 && back.height == 28, "the Back disc's target is 28 pt")
        #expect(back.midX == playlists.minX - SettingsGrid.inset + 32, "the disc is centred on x 32 of the body, \(back)")
    }

    @Test func playlistsAndAnOpenPlaylistHaveNoSegmentsAndTheirFieldIsAtY8To36() async throws {
        for state in [SettingsDemoState.libraryPlaylists, .libraryOpen] {
            let c = try await controller(for: SettingsModel.demo(state), ready: Self.hasField)
            #expect(!c.ui.targets.contains { if case .settings(.tab) = $0.target { true } else { false } }, "\(state)")
            let field = try #require(c.ui.nativeRegions.first { $0.kind == .text }?.rect)
            #expect(field.minY >= 37 + 8 && field.maxY <= 37 + 36, "\(state): \(field)")
            #expect(frame(of: .back, in: c) != nil, "\(state): the disc sends Back")
        }
    }

    /// The header is never inside the list's region, so Back must not be a list row on any page:
    /// a click on the disc's centre reaches the model, which takes the page's own step.
    @Test(arguments: [SettingsDemoState.main, .builtin, .files, .library, .libraryPlaylists, .libraryOpen,
                      .libraryBlocked, .search, .clip])
    func theBackDiscIsHittableOnEveryPage(state: SettingsDemoState) async throws {
        try await expectBackDiscHittable(SettingsModel.demo(state), "\(state)")
    }

    @Test(arguments: SettingsMenuDemoState.allCases)
    func theBackDiscIsHittableOnEverySettingsMenuPage(state: SettingsMenuDemoState) async throws {
        try await expectBackDiscHittable(SettingsModel.demo(state), "\(state)")
    }

    private func expectBackDiscHittable(_ model: SettingsModel, _ label: String) async throws {
        let c = try await controller(for: model, ready: Self.hasBack)
        let disc = try #require(frame(of: .back, in: c), "\(label)")
        #expect(c.ui.listRegion.map { !$0.contains(CGPoint(x: disc.midX, y: disc.midY)) } ?? true, "the disc is outside the list")
        #expect(c.hit(CGPoint(x: disc.midX, y: disc.midY)) == .settings(.back), "\(label)")
    }

    @Test func aClickOnTheDiscInAnOpenPlaylistGoesUpToPlaylists() async throws {
        let model = SettingsModel.demo(.libraryOpen)
        let c = try await controller(for: model, ready: Self.hasBack)
        let disc = try #require(frame(of: .back, in: c))
        c.settingsAction = { model.perform($0) }
        let target = try #require(c.hit(CGPoint(x: disc.midX, y: disc.midY)))
        c.perform(target)
        #expect(model.pageTitle == "Playlists")
    }

    @Test func theClipConfirmationHidesPickerTargetsAndItsControlsAreHittable() async throws {
        let model = SettingsModel.demo(.filesDeleteConfirm)
        let confirm = SettingsAction.confirmClipDeletion("demo-file")
        let c = try await controller(for: model, ready: { ui in
            ui.targets.contains { $0.target == .settings(confirm) }
        })
        #expect(c.ui.listRegion == nil)
        #expect(!Self.hasField(c.ui))
        #expect(frame(of: .chooseFile, in: c) == nil)
        for action in [.back, .cancelClipDeletion, confirm] {
            let rect = try #require(frame(of: action, in: c))
            #expect(c.hit(CGPoint(x: rect.midX, y: rect.midY)) == .settings(action))
        }
    }

    @Test func thePlaylistsRowIsAbsentWhileTheFieldHoldsTextAndWhileTheLibraryIsNotReady() async throws {
        let typed = SettingsModel.demo(.library)
        typed.setQuery("blue")
        let c = try await controller(for: typed, ready: Self.hasList)
        #expect(frame(of: .libraryPlaylists, in: c) == nil, "a filter narrows the songs only")
        #expect(c.ui.targets.contains { $0.target == .settings(.librarySong("demo-0")) })

        for state in [SettingsDemoState.libraryLoading, .libraryBlocked] {
            let c = try await controller(for: SettingsModel.demo(state), ready: Self.hasList)
            #expect(frame(of: .libraryPlaylists, in: c) == nil, "\(state)")
        }
    }

    @Test func aPlaylistsRowScrolledOutOfViewCannotBeClicked() async throws {
        let c = try await controller(for: SettingsModel.demo(.library), ready: Self.hasList)
        let region = try #require(c.ui.listRegion)
        let row = try #require(frame(of: .libraryPlaylists, in: c))
        #expect(c.hit(CGPoint(x: row.midX, y: row.midY)) == .settings(.libraryPlaylists), "in view it is a target")
        // Scrolled up by a screen: its frame is above the list, over the field, which has no target.
        let scrolled = CGRect(x: row.minX, y: region.minY - 36, width: row.width, height: row.height)
        c.ui.targets = c.ui.targets.map { $0.target == .settings(.libraryPlaylists) ? TargetFrame(target: $0.target, rect: scrolled) : $0 }
        #expect(c.hit(CGPoint(x: scrolled.midX, y: scrolled.midY)) == nil)
        // The same frame under a control that is not a list row stays hittable.
        c.ui.targets = c.ui.targets.map { $0.target == .settings(.libraryPlaylists) ? TargetFrame(target: .settings(.librarySongs), rect: scrolled) : $0 }
        #expect(c.hit(CGPoint(x: scrolled.midX, y: scrolled.midY)) == .settings(.librarySongs))
    }

    @Test func aNoticeTakesTheFootBackFromTheList() async throws {
        let c = try await controller(for: SettingsModel.demo(.searchError), ready: Self.hasList)       // a picker holding a notice
        let region = try #require(c.ui.listRegion)
        let foot = SettingsMetrics.statusHeight + SettingsMetrics.pageFoot
        #expect(abs(region.maxY - (bottom - foot)) < 0.5, "the list ends at \(region.maxY)")
        // Under the notice nothing is a list row any more.
        #expect(c.hit(CGPoint(x: region.minX + 120, y: bottom - 2)) == nil)
        #expect(c.hit(CGPoint(x: region.minX + 120, y: bottom - foot + 4)) == nil)
    }

    @Test func theMainPagesSectionsScrollUnderTheTwoMasterRowsToTheIslandsBottomEdge() async throws {
        let c = try await controller(for: SettingsModel.demo(route: .main), ready: Self.hasMainPage)
        let region = try #require(c.ui.listRegion)
        let masters = SettingsMetrics.pageInset + 2 * SettingsMetrics.playRowHeight
        #expect(abs(region.minY - (pxNotch.height + masters)) < 0.5, "the list starts under the volume row")
        #expect(abs(region.maxY - bottom) < 0.5, "and ends at the island's edge")
        let volume = try #require(c.ui.nativeRegions.first { $0.kind == .drag })
        #expect(volume.rect.maxY <= region.minY, "the volume strip is not part of the list")
    }
}

// MARK: - Pixels: the demo states drawn as the snapshots draw them

private let pxNotch = CGSize(width: 200, height: 37)

/// A render at 1 pixel per point. The scans are `nonisolated` and run through `scan`, off the main
/// actor, so the pixel work does not hold up the main-actor tests that follow.
struct Shot: Sendable, CustomStringConvertible {
    var description: String { "Shot(\(width)x\(height))" }
    let width: Int, height: Int
    /// Pixels per point: 1 for the scans, 2 where a 0.5 pt rule has to show.
    let scale: Int
    private let bytes: [UInt8]

    init(_ image: CGImage, scale: Int = 1) {
        self.scale = scale
        let (w, h) = (image.width, image.height)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        width = w
        height = h
        bytes = data
    }

    /// Whether two renders' channel values are the same drawing. The system renderer changes how it rounds
    /// anti-aliased edges once, some renders into the process, so renders of one view can differ by 1.
    private nonisolated static func same(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= 1 }

    /// Whether `rect` of this shot is the same pixels as `other` of another shot, the two the same size.
    nonisolated func matches(_ rect: CGRect, _ shot: Shot, _ other: CGRect) -> Bool {
        for dy in 0..<Int(rect.height) { for dx in 0..<Int(rect.width) {
            let a = at(rect.minX + CGFloat(dx), rect.minY + CGFloat(dy)), b = shot.at(other.minX + CGFloat(dx), other.minY + CGFloat(dy))
            if !(Self.same(a.r, b.r) && Self.same(a.g, b.g) && Self.same(a.b, b.b)) { return false }
        } }
        return true
    }

    /// Whether every pixel matches another render's.
    nonisolated func isEqual(to other: Shot) -> Bool {
        guard width == other.width, height == other.height else { return false }
        return bytes == other.bytes || zip(bytes, other.bytes).allSatisfy { Self.same(Int($0), Int($1)) }
    }

    /// The pixel at a point (top-left origin, in points).
    nonisolated func at(_ x: CGFloat, _ y: CGFloat) -> (r: Int, g: Int, b: Int) {
        let i = (Int(y * CGFloat(scale)) * width + Int(x * CGFloat(scale))) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }

    /// Whether the pixel at a point is `hex`, each channel within `tolerance`.
    nonisolated func isColour(_ x: CGFloat, _ y: CGFloat, _ hex: String, tolerance: Double = 2) -> Bool {
        let c = at(x, y), want = ColorMath.rgb(hex)
        return abs(Double(c.r) - want.r * 255) <= tolerance && abs(Double(c.g) - want.g * 255) <= tolerance
            && abs(Double(c.b) - want.b * 255) <= tolerance
    }

    /// Points in `rect` whose largest channel less smallest is more than `limit`.
    nonisolated func chroma(in rect: CGRect, over limit: Int) -> [CGPoint] {
        var found: [CGPoint] = []
        forEach(in: rect) { x, y, r, g, b in
            if max(r, g, b) - min(r, g, b) > limit { found.append(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) }
        }
        return found
    }

    nonisolated func brightest(in rect: CGRect) -> Int {
        var best = 0
        forEach(in: rect) { _, _, r, g, b in best = max(best, r, g, b) }
        return best
    }

    /// The brightest channel of every pixel in `rect`, row by row.
    nonisolated func brightness(in rect: CGRect) -> [Int] {
        var all: [Int] = []
        forEach(in: rect) { _, _, r, g, b in all.append(max(r, g, b)) }
        return all
    }

    nonisolated func darkest(in rect: CGRect) -> Int {
        var worst = 255
        forEach(in: rect) { _, _, r, g, b in worst = min(worst, r, g, b) }
        return worst
    }

    /// The first and last rows of column `x`, between `rows`, whose brightest channel is over `limit`.
    nonisolated func litSpan(column x: Int, rows: Range<Int>, over limit: Int) -> ClosedRange<Int>? {
        let lit = rows.filter { y in
            let c = at(CGFloat(x), CGFloat(y))
            return max(c.r, c.g, c.b) > limit
        }
        guard let first = lit.first, let last = lit.last else { return nil }
        return first...last
    }

    private nonisolated func forEach(in rect: CGRect, _ body: (Int, Int, Int, Int, Int) -> Void) {
        let k = CGFloat(scale)
        for y in max(0, Int(rect.minY * k))..<min(height, Int(rect.maxY * k)) {
            for x in max(0, Int(rect.minX * k))..<min(width, Int(rect.maxX * k)) {
                let i = (y * width + x) * 4
                body(x, y, Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
            }
        }
    }

    /// Runs a scan off the main actor.
    func scan<T: Sendable>(_ work: @escaping @Sendable (Shot) -> T) async -> T {
        let copy = self
        return await Task.detached { work(copy) }.value
    }
}

/// Each state is rendered once for the whole run.
@MainActor private var shotCache: [String: Shot] = [:]

/// A demo state as the snapshots draw it, the pointer where the state puts it. `scale` 2 only for the
/// rules: a 0.5 pt hairline is dropped from a render at 1 pixel per point.
@MainActor private func shot(_ state: SettingsDemoState, scale: Int = 1) throws -> Shot {
    let key = "\(state)@\(scale)"
    if let cached = shotCache[key] { return cached }
    let ui = notchUI()
    ui.hovered = state.hover.map { .settings($0) }
    let renderer = ImageRenderer(content: frame(SettingsModel.demo(state), ui).environment(\.colorScheme, .dark))
    renderer.scale = CGFloat(scale)
    let made = Shot(try #require(renderer.cgImage, "\(state) did not render"), scale: scale)
    shotCache[key] = made
    return made
}

@MainActor @Suite struct SettingsPixelTests {
    init() { _ = TestEnv.support }

    private let ear = Metrics.ear(.expanded)
    private let group = Theme.fillRaisedHex
    private var body: CGRect {
        let size = SettingsView.bodySize(notch: pxNotch)
        return CGRect(x: ear, y: 0, width: size.width, height: size.height)
    }

    @Test func theFocusedToneLeavesRoomForBothKeyboardHints() async throws {
        let px = try shot(.builtin, scale: 2)
        let y = body.maxY - SettingsMetrics.pageFoot - 16
        let space = CGRect(x: ear + 20, y: y, width: 96, height: 16)
        let activate = CGRect(x: ear + 345, y: y, width: 195, height: 16)
        let (spaceInk, activateInk) = await px.scan { ($0.brightest(in: space), $0.brightest(in: activate)) }
        #expect(spaceInk > 80, "the Space hint fits inside the island")
        #expect(activateInk > 80, "the Return hint fits inside the island")
    }

    /// The sections the main page shows at rest: the list scrolls and "Other agents" is below the fold.
    private let restSections = 3

    /// Where a main-page row's dot sits: the mark column's centre at (28, 120 + 128 x section + 32 x row + 16).
    private func dot(section: Int, row: Int) -> CGPoint {
        CGPoint(x: ear + 28, y: pxNotch.height + 120 + 128 * CGFloat(section) + 32 * CGFloat(row) + 16)
    }

    private func momentHex(_ m: SoundMoment) -> String {
        switch m {
        case .attention: Phase.attention.tintHex
        case .finished: Phase.yourTurn.tintHex
        case .error: Phase.error.tintHex
        }
    }

    @Test func aSlotRowDrawsItsMomentDotInTheMarkColumn() throws {
        let px = try shot(.main)
        for section in 0..<restSections {
            for (row, moment) in SoundMoment.allCases.enumerated() {
                let p = dot(section: section, row: row)
                #expect(px.isColour(p.x, p.y, momentHex(moment)), "section \(section) row \(row) \(px.at(p.x, p.y))")
            }
        }
    }

    /// Colour sits only in 6 pt dots: every coloured pixel in the island body lies within 5 pt of a
    /// dot. With a row highlighted its dot gives way to the play disc, so eight remain.
    @Test(arguments: [(SettingsDemoState.main, 9), (.mainHover, 8), (.mainOff, 9), (.mainLong, 9)])
    func hueAppearsOnlyInsideSettingsDotsOnTheMainPage(state: SettingsDemoState, lit expected: Int) async throws {
        let px = try shot(state)
        let dots = (0..<restSections).flatMap { s in SoundMoment.allCases.indices.map { dot(section: s, row: $0) } }
        #expect(dots.count == 9)
        let body = self.body
        let coloured = await px.scan { $0.chroma(in: body, over: 24) }
        let strays = coloured.filter { p in !dots.contains { hypot($0.x - p.x, $0.y - p.y) <= 5 } }
        #expect(strays.isEmpty, "\(strays.count) coloured pixels outside a dot, first \(strays.prefix(3))")
        let lit = dots.filter { d in coloured.contains { hypot(d.x - $0.x, d.y - $0.y) <= 5 } }
        #expect(lit.count == expected, "\(state): \(expected) dots, one per slot that is not highlighted")
    }

    @Test(arguments: [
        SettingsDemoState.builtin, .pickerAntigravity, .builtinNoMatch, .files, .filesEmpty, .filesDeleteConfirm, .filesDeleteFailure,
        .library, .libraryPlaylists, .libraryOpen,
        .libraryLoading, .libraryBlocked, .search, .searchIdle, .searchNone, .searchError, .searchFailed,
        .clip, .clipLong, .clipLoading, .clipError, .clipNotice,
    ])
    func theOtherPagesCarryExactlyOneDotAndItIsTheCrumbs(state: SettingsDemoState) async throws {
        let px = try shot(state)
        let body = self.body
        let coloured = await px.scan { $0.chroma(in: body, over: 24) }
        try #require(!coloured.isEmpty, "\(state) has no dot")
        let xs = coloured.map(\.x), ys = coloured.map(\.y)
        let spread = max(xs.max()! - xs.min()!, ys.max()! - ys.min()!)
        #expect(spread <= 8, "\(state): the colour spans \(spread) pt, more than one 6 pt dot")
        #expect(ys.max()! < pxNotch.height, "\(state): the dot is not in the notch band")
        #expect(xs.min()! > body.midX, "\(state): the dot is not on the crumb's side")
        let centre = CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
        let moment = state == .pickerAntigravity ? Phase.attention : Phase.yourTurn
        #expect(px.isColour(centre.x, centre.y, moment.tintHex), "\(state): the crumb's dot is its moment's colour")
    }

    // MARK: The header band

    @Test func theHeaderHasTheBackDiscAtTwentyAndATitleAtFiftySix() async throws {
        let px = try shot(.main)
        let y = pxNotch.height / 2
        #expect(px.isColour(ear + 21, y, group), "the disc starts at x 20, \(px.at(ear + 21, y))")
        #expect(px.isColour(ear + 18, y, "000000"), "and nothing is left of it")
        #expect(px.isColour(ear + 46, y, "000000"), "the disc ends at x 44")
        let title = CGRect(x: ear + 56, y: 8, width: 116, height: 22)
        let crumb = CGRect(x: ear + 396, y: 4, width: 144, height: 28)
        let (lit, none) = await px.scan { ($0.brightest(in: title), $0.brightest(in: crumb)) }
        #expect(lit > 200, "the title Sounds is primary, \(lit)")
        #expect(none == 0, "the main page has no crumb")
    }

    @Test func theCrumbIsOnTheFarSideOfTheCameraInThePickerAndTheEditor() async throws {
        for state in [SettingsDemoState.library, .clip] {
            let px = try shot(state)
            let crumb = CGRect(x: ear + 380, y: 4, width: 160, height: 28)
            let near = CGRect(x: ear + 180, y: 0, width: 200, height: 37)
            let (lit, camera) = await px.scan { ($0.brightest(in: crumb), $0.brightest(in: near)) }
            #expect(lit > 120, "\(state): Codex, Finished sits right of the camera")
            #expect(camera == 0, "\(state): and nothing is under the camera")
        }
    }

    @Test func theBackDiscLightensUnderThePointer() throws {
        let rest = try shot(.main), hot = try shot(.mainOff)
        let y = pxNotch.height / 2
        #expect(rest.isColour(ear + 22, y, group))
        #expect(!hot.isColour(ear + 22, y, group), "a stacked highlight over the disc, \(hot.at(ear + 22, y))")
    }

    // MARK: Groups

    /// Each sound shot and a row of it that is a plain group row: not highlighted, not a hairline.
    private static let groupRows: [(SettingsDemoState, CGFloat)] = [
        (.main, 28), (.mainHover, 28), (.mainOff, 28), (.mainLong, 28),
        (.builtin, 96), (.files, 96), (.filesEmpty, 96), (.library, 96), (.libraryPlaylists, 92), (.libraryOpen, 92),
        (.search, 128), (.searchError, 128),
        (.clip, 216), (.clipLong, 240), (.clipLoading, 216), (.clipNotice, 216),
    ]

    @Test(arguments: groupRows)
    func theGroupsFillIsTheRaisedGreyFromTenToFiveFifty(state: SettingsDemoState, y: CGFloat) throws {
        let px = try shot(state)
        let y = pxNotch.height + y
        #expect(px.isColour(ear + 9, y, "000000"), "\(state): black just outside the left edge")
        #expect(px.isColour(ear + 10, y, group), "\(state): the group starts at x 10, \(px.at(ear + 10, y))")
        #expect(px.isColour(ear + 549, y, group), "\(state): the group ends at x 550, \(px.at(ear + 549, y))")
        #expect(px.isColour(ear + 550, y, "000000"), "\(state): black just outside the right edge")
    }

    /// The rule is the last half point of a row: at 2 pixels per point, the pixel row at `bottom - 0.25`.
    @Test func aHairlineSeparatesRowsAndNoneIsDrawnUnderAGroupsLastRow() throws {
        let px = try shot(.main, scale: 2)
        let x = ear + 300
        let rule = { (bottom: CGFloat) in !px.isColour(x, bottom - 0.25, group) && px.isColour(x, bottom - 1, group) }
        let none = { (bottom: CGFloat) in px.isColour(x, bottom - 0.25, group) }
        // The master group: a rule under Play sounds, none under the volume row.
        #expect(rule(pxNotch.height + 8 + 40), "a rule under Play sounds")
        for section in 0..<3 {
            let top = pxNotch.height + 120 + 128 * CGFloat(section)
            #expect(rule(top + 32), "section \(section): a rule under row 0")
            #expect(rule(top + 64), "section \(section): a rule under row 1")
            #expect(none(top + 96), "section \(section): no rule under the last row")
        }
        let playlists = try shot(.libraryPlaylists, scale: 2)
        let top = pxNotch.height + 44
        #expect(!playlists.isColour(x, top + 64 - 0.25, group), "a rule under the second playlist")
        #expect(playlists.isColour(x, top + 6 * 32 - 0.25, group), "no rule under the last playlist")
    }

    @Test func aHairlineStartsAtTheTextEdge() throws {
        let px = try shot(.main, scale: 2)
        // A slot row's rule starts at x 44, the master rows' at x 20: left of it the row is plain fill.
        let rule = pxNotch.height + 120 + 32 - 0.25
        #expect(px.isColour(ear + 30, rule, group), "no rule under the mark column")
        #expect(!px.isColour(ear + 60, rule, group), "the rule runs under the text")
        let master = pxNotch.height + 8 + 40 - 0.25
        #expect(!px.isColour(ear + 24, master, group), "the master rule starts at x 20")
        #expect(px.isColour(ear + 15, master, group))
    }

    // MARK: Slot rows

    @Test func aHighlightedSlotRowHasNoHueInItsMarkColumnAndALitPlayGlyph() async throws {
        let hover = try shot(.mainHover), rest = try shot(.main)
        // Codex, Finished: the second section's second row.
        let column = CGRect(x: ear + 10, y: pxNotch.height + 120 + 128 + 32, width: 34, height: 32)
        let (hue, glyph) = await hover.scan { ($0.chroma(in: column, over: 24), $0.brightest(in: column)) }
        #expect(hue.isEmpty, "the play disc is not a hue")
        #expect(glyph > 200, "the play glyph is lit at the primary level, \(glyph)")
        // The control: at rest the same column holds the moment's dot.
        let dotted = await rest.scan { $0.chroma(in: column, over: 24) }
        #expect(!dotted.isEmpty)
    }

    @Test func noRowDrawsAPlayGlyphAtItsRightEndOnlyAChevron() async throws {
        let hover = try shot(.mainHover), rest = try shot(.main)
        let end = CGRect(x: ear + 500, y: pxNotch.height + 120 + 128 + 32, width: 50, height: 32)
        let (hot, quiet) = await (hover.scan { $0.brightest(in: end) }, rest.scan { $0.brightest(in: end) })
        #expect(hot < 160, "the highlighted row's end is a chevron at the tertiary level, no play glyph, \(hot)")
        #expect(quiet > 100, "the control: every row ends in a chevron, \(quiet)")
    }

    @Test func tertiaryTextInAHighlightedRowIsDrawnAtTheSecondaryLevel() async throws {
        let hover = try shot(.mainHover), rest = try shot(.main)
        // "Miles Davis . Apple Music preview" after Blue in Green (0:42), in Codex, Finished.
        let meta = CGRect(x: ear + 262, y: pxNotch.height + 120 + 128 + 32 + 8, width: 160, height: 16)
        let (hot, quiet) = await (hover.scan { $0.brightest(in: meta) }, rest.scan { $0.brightest(in: meta) })
        #expect(hot >= quiet + 15, "the highlighted meta is \(hot), at rest \(quiet)")
    }

    // MARK: The switch

    private var track: CGRect { CGRect(x: ear + 508, y: pxNotch.height + 18, width: 32, height: 20) }
    private let switchMid = CGFloat(28)

    @Test func theSwitchWhenOnIsAWhiteKnobAtTheRightOnAGraphiteTrack() async throws {
        let px = try shot(.main)
        let y = pxNotch.height + switchMid
        #expect(px.isColour(ear + 530, y, "FFFFFF"), "the knob is white, at the right, \(px.at(ear + 530, y))")
        #expect(px.isColour(ear + 512, y, Theme.fillSwitchOnHex), "the track is graphite, \(px.at(ear + 512, y))")
        let track = self.track, knob = CGRect(x: ear + 526, y: y - 4, width: 8, height: 8)
        let (hue, darkest) = await px.scan { ($0.chroma(in: track, over: 24), $0.darkest(in: knob)) }
        #expect(hue.isEmpty, "the switch has no hue")
        #expect(darkest >= 250, "no black pixel in the knob, \(darkest)")
    }

    @Test func theSwitchWhenOffIsAWhiteKnobAtTheLeftOnTheControlTrack() async throws {
        let px = try shot(.mainOff)
        let y = pxNotch.height + switchMid
        #expect(px.isColour(ear + 518, y, "FFFFFF"), "the knob is white, at the left, \(px.at(ear + 518, y))")
        #expect(px.isColour(ear + 534, y, Theme.fillControlHex), "the track is fillControl, \(px.at(ear + 534, y))")
        let track = self.track, knob = CGRect(x: ear + 514, y: y - 4, width: 8, height: 8)
        let (hue, darkest) = await px.scan { ($0.chroma(in: track, over: 24), $0.darkest(in: knob)) }
        #expect(hue.isEmpty)
        #expect(darkest >= 250, "no black pixel in the knob, \(darkest)")
    }

    @Test func switchingOffDimsTheVolumeRowAndSlashesItsSpeaker() async throws {
        let on = try shot(.main), off = try shot(.mainOff)
        // The strip's knob sits at 35 %: x 44 + 0.35 x (468 - 12) + 6, y 68 into the body.
        let strip = CGRect(x: ear + 44, y: pxNotch.height + 60, width: 468, height: 16)
        let (a, b) = await (on.scan { $0.brightest(in: strip) }, off.scan { $0.brightest(in: strip) })
        #expect(a > 240 && b < 170, "the strip is lit when on (\(a)) and at 40 % when off (\(b))")
    }

    // MARK: Segments, the library and the editor

    @Test func theSelectedSegmentIsFilledWithTheControlGrey() throws {
        let px = try shot(.builtin)
        let y = pxNotch.height + 22
        #expect(px.isColour(ear + 16, y, Theme.fillControlHex), "Built-in is selected, \(px.at(ear + 16, y))")
        #expect(px.isColour(ear + 156, y, group), "My files is not, \(px.at(ear + 156, y))")
        let track = try shot(.library)
        #expect(track.isColour(ear + 156, y, group) && track.isColour(ear + 16, y, group), "Apple Music is the selected one")
        #expect(track.isColour(ear + 290, y, Theme.fillControlHex))
    }

    @Test func theLibraryPageOpensWithAPlaylistsGroupThenAGroupHeadedSongs() async throws {
        let px = try shot(.library)
        let x = ear + 300
        #expect(px.isColour(x, pxNotch.height + 96, group), "the Playlists row is at y 80 to 112")
        #expect(px.isColour(x, pxNotch.height + 79, "000000") && px.isColour(x, pxNotch.height + 116, "000000"),
                "black above the row and in the gap under it")
        let header = CGRect(x: ear + 20, y: pxNotch.height + 120, width: 40, height: 24)
        #expect(await px.scan { $0.brightest(in: header) } > 100, "the header Songs sits over the second group")
        #expect(px.isColour(x, pxNotch.height + 150, group), "the songs group starts at y 144")
        #expect(px.isColour(x, pxNotch.height + 143, "000000"))
    }

    @Test func playlistsAndAnOpenPlaylistHaveNoSegmentedControlAndTheirFieldIsAtTheTop() throws {
        for state in [SettingsDemoState.libraryPlaylists, .libraryOpen] {
            let px = try shot(state)
            let x = ear + 300
            // The field is y 8 to 36; the segmented control's selected segment would be the control grey.
            #expect(px.isColour(ear + 16, pxNotch.height + 22, group), "\(state): a field, not a selected segment")
            #expect(px.isColour(x, pxNotch.height + 22, group))
            #expect(px.isColour(x, pxNotch.height + 40, "000000"), "\(state): the list starts at y 44")
            #expect(px.isColour(x, pxNotch.height + 92, group))
        }
    }

    @Test(arguments: [SettingsDemoState.clip, .clipLong, .clipLoading, .clipNotice])
    func theEditorsButtonsSitBelowTheStrips(state: SettingsDemoState) async throws {
        let px = try shot(state)
        let top = Int(pxNotch.height) + (state == .clipLong ? 296 : 272)
        let rows = top..<(top + 28)
        try #require(rows.upperBound <= px.height)
        let column = Int(ear) + 540
        let span = await px.scan { $0.litSpan(column: column, rows: rows, over: 150) }
        #expect(span == top...(top + 27), "\(state): Use fills the action row")
        #expect(px.isColour(ear + 16, CGFloat(top + 14), group), "\(state): Play shares the action row")
    }

    @Test func aFailedExportShowsItsLineBelowTheButtonsAndMovesNothing() async throws {
        let noted = try shot(.clipNotice), bare = try shot(.clip)
        let line = CGRect(x: ear + 20, y: pxNotch.height + 300, width: 300, height: 28)
        let (a, b) = await (noted.scan { $0.brightest(in: line) }, bare.scan { $0.brightest(in: line) })
        #expect(a > 150 && b == 0, "only an export failure draws text in the status line")
    }

    @Test func aLoadingWaveformHasNoBarsAndNoFrame() async throws {
        let loading = try shot(.clipLoading)
        let normal = try shot(.clip)
        // The waveform: below the heading (8 + 48) and its 8 pt gap, 104 pt tall. The "Reading..." note is dimmer than any bar.
        let well = CGRect(x: ear + 10, y: pxNotch.height + 64, width: 540, height: SettingsMetrics.waveformHeight)
        let idle = await loading.scan { $0.brightest(in: well) }
        let loaded = await normal.scan { $0.brightest(in: well) }
        #expect(idle < 200, "no primary-level pixel while the peaks are coming")
        #expect(loaded > 200, "the control: the loaded waveform has lit bars")
    }

    /// SwiftUI gives a test no way to turn Increase Contrast on (`colorSchemeContrast` is read-only),
    /// so this pins what the canvas does take from the environment: its lit bars are the primary
    /// text level, whose Increase Contrast value is brighter (`MarkTests` pins the levels).
    @Test func theWaveformsLitBarsAreThePrimaryTextLevel() async throws {
        let px = try shot(.clip)
        let window = CGRect(x: ear + 10 + 540 * 12.6 / 30, y: pxNotch.height + 64 + 40, width: 8, height: 30)
        let lit = Double(await px.scan { $0.brightest(in: window) })
        // Primary white over the clip window's tint on the group: a hair over the level on pure black.
        let alpha = Theme.text1.alpha(increased: false)
        #expect(abs(lit - (alpha * 255 + (1 - alpha) * 51)) <= 4, "a lit bar is \(lit)")
        #expect(Theme.text1.alpha(increased: true) * 255 > lit)
    }

    @Test func theDemoPagesAreFlatBlackOutsideTheirContent() async throws {
        let ear = self.ear
        for state in [SettingsDemoState.main, .clip] {
            let px = try shot(state)
            // Both side strips, clear of the content and of the rounded foot.
            let height = min(400, CGFloat(px.height) - pxNotch.height - 24)
            for x in [ear + 2, ear + 556] {
                let strip = CGRect(x: x, y: pxNotch.height, width: 2, height: height)
                let brightest = await px.scan { $0.brightest(in: strip) }
                #expect(brightest == 0, "\(state) x \(x)")
            }
        }
    }
}

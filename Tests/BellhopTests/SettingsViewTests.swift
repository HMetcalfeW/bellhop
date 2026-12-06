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

    @Test(arguments: SettingsDemoState.allCases)
    func everyDemoStateRendersAtTheIslandSize(state: SettingsDemoState) throws {
        let body = SettingsView.bodySize(notch: notchUI().notch)
        let px = try shot(state)
        #expect(CGFloat(px.width) == body.width + 2 * Metrics.ear(.expanded), "\(state) width")
        #expect(CGFloat(px.height) == pxNotch.height + SettingsLayout.height, "\(state) height")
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

    @Test func aNoticeAddsItsLineToTheMainPageAndNothingElseDoes() {
        let ui = notchUI()
        let bare = hostedHeight(of: SettingsMainPage(model: SettingsModel.demo(route: .main), ui: ui, height: nil),
                                width: Metrics.expandedWidth)
        // A model that holds a notice (the editor's export error); the main page draws whatever `status` says.
        let model = SettingsModel.demo(.clipNotice)
        #expect(!model.status.text.isEmpty)
        let noted = hostedHeight(of: SettingsMainPage(model: model, ui: ui, height: nil), width: Metrics.expandedWidth)
        #expect(bare == SettingsMetrics.mainHeight)
        #expect(noted == bare + SettingsMetrics.statusHeight)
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

// MARK: - The island's bottom edge (the list reaches it)

// Each case hosts one live window. Layout is settled by polling for what the island publishes, not
// by a fixed spin, so the main actor is held for as short a time as it needs.
@MainActor @Suite struct SettingsListReachTests {
    init() { _ = TestEnv.support }

    private let bottom = SettingsView.bodySize(notch: pxNotch).height

    private func controller(for model: SettingsModel) -> IslandController {
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []))
        c.set(.expanded, opener: .click)
        let ui = c.ui
        ui.notch = pxNotch
        ui.mode = .expanded
        ui.settingsOpen = true
        ui.settingsModel = model
        let size = Metrics.panelSize(notch: ui.notch)
        let root = IslandView(store: c.store, history: c.history, ui: ui).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(2)
        while ui.targets.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        // One more turn so the list region, published in the same pass, has arrived.
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return c
    }

    @Test func aPointInTheLast4PointsResolvesToTheRowUnderIt() throws {
        let c = controller(for: SettingsModel.demo(route: .picker(slot), tab: .builtin))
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

    @Test func aShortListLeavesItsEmptyFootToNothingUnderneath() throws {
        // My files with no saved clips: two short rows, then empty list. The region still reaches the edge.
        let c = controller(for: SettingsModel.demo(.filesEmpty))
        let region = try #require(c.ui.listRegion)
        #expect(abs(region.maxY - bottom) < 0.5)
        #expect(c.hit(CGPoint(x: region.minX + 120, y: bottom - 2)) == nil)
    }

    @Test func aNoticeTakesTheFootBackFromTheListAndTheMainPageHasNoList() throws {
        let c = controller(for: SettingsModel.demo(.searchError))       // a picker holding a notice
        let region = try #require(c.ui.listRegion)
        let foot = SettingsMetrics.statusHeight + SettingsMetrics.pageInset
        #expect(abs(region.maxY - (bottom - foot)) < 0.5, "the list ends at \(region.maxY)")
        // Under the notice nothing is a list row any more.
        #expect(c.hit(CGPoint(x: region.minX + 120, y: bottom - 2)) == nil)
        #expect(c.hit(CGPoint(x: region.minX + 120, y: bottom - foot + 4)) == nil)

        let main = controller(for: SettingsModel.demo(route: .main))
        #expect(main.ui.listRegion == nil)
        #expect(main.hit(CGPoint(x: 300, y: bottom - 2)) == nil)
    }
}

// MARK: - Pixels: the demo states drawn as the snapshots draw them

private let pxNotch = CGSize(width: 200, height: 37)

/// A render at 1 pixel per point. The scans are `nonisolated` and run through `scan`, off the main
/// actor, so the pixel work does not hold up the main-actor tests that follow.
private struct Shot: Sendable {
    let width: Int, height: Int
    private let bytes: [UInt8]

    init(_ image: CGImage) {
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

    /// The pixel at a point (top-left origin, in points).
    nonisolated func at(_ x: CGFloat, _ y: CGFloat) -> (r: Int, g: Int, b: Int) {
        let i = (Int(y) * width + Int(x)) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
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

    private nonisolated func forEach(in rect: CGRect, _ body: (Int, Int, Int, Int, Int) -> Void) {
        for y in max(0, Int(rect.minY))..<min(height, Int(rect.maxY)) {
            for x in max(0, Int(rect.minX))..<min(width, Int(rect.maxX)) {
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
@MainActor private var shotCache: [SettingsDemoState: Shot] = [:]

@MainActor private func shot(_ state: SettingsDemoState) throws -> Shot {
    if let cached = shotCache[state] { return cached }
    let view = frame(SettingsModel.demo(state), notchUI()).environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    let made = Shot(try #require(renderer.cgImage, "\(state) did not render"))
    shotCache[state] = made
    return made
}

@MainActor @Suite struct SettingsPixelTests {
    init() { _ = TestEnv.support }

    private let ear = Metrics.ear(.expanded)
    private var body: CGRect {
        let size = SettingsView.bodySize(notch: pxNotch)
        return CGRect(x: ear, y: 0, width: size.width, height: size.height)
    }

    /// Where a main-page row's dot sits: the mark column's centre, 16 pt into the row.
    private func dot(section: Int, row: Int) -> CGPoint {
        CGPoint(x: ear + 28, y: pxNotch.height + 56 + 128 * CGFloat(section) + 24 + 32 * CGFloat(row) + 16)
    }

    private func close(_ c: (r: Int, g: Int, b: Int), to hex: String) -> Bool {
        let want = ColorMath.rgb(hex)
        return abs(Double(c.r) - want.r * 255) <= 2 && abs(Double(c.g) - want.g * 255) <= 2
            && abs(Double(c.b) - want.b * 255) <= 2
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
        for (section, _) in SoundAgent.buckets.enumerated() {
            for (row, moment) in SoundMoment.allCases.enumerated() {
                let p = dot(section: section, row: row)
                #expect(close(px.at(p.x, p.y), to: momentHex(moment)), "section \(section) row \(row) \(px.at(p.x, p.y))")
            }
        }
    }

    /// Colour sits only in 6 pt dots: every coloured pixel in the island body lies within 5 pt of a dot.
    @Test func hueAppearsOnlyInsideSettingsDotsOnTheMainPage() async throws {
        let px = try shot(.main)
        let dots = SoundAgent.buckets.indices.flatMap { s in SoundMoment.allCases.indices.map { dot(section: s, row: $0) } }
        #expect(dots.count == 9)
        let body = self.body
        let coloured = await px.scan { $0.chroma(in: body, over: 24) }
        let strays = coloured.filter { p in !dots.contains { hypot($0.x - p.x, $0.y - p.y) <= 5 } }
        #expect(strays.isEmpty, "\(strays.count) coloured pixels outside a dot, first \(strays.prefix(3))")
        let lit = dots.filter { d in coloured.contains { hypot(d.x - $0.x, d.y - $0.y) <= 5 } }
        #expect(lit.count == 9, "nine dots, one per slot")
    }

    @Test(arguments: [
        SettingsDemoState.builtin, .builtinNoMatch, .files, .filesEmpty, .library, .libraryPlaylists, .libraryOpen,
        .libraryLoading, .libraryBlocked, .search, .searchIdle, .searchNone, .searchError,
        .clip, .clipLong, .clipLoading, .clipError, .clipNotice,
    ])
    func theOtherPagesCarryExactlyOneDotAndItIsTheCrumbs(state: SettingsDemoState) async throws {
        let px = try shot(state)
        let body = self.body
        let coloured = await px.scan { $0.chroma(in: body, over: 24) }
        #expect(!coloured.isEmpty, "\(state) has no dot")
        let xs = coloured.map(\.x), ys = coloured.map(\.y)
        let spread = max(xs.max()! - xs.min()!, ys.max()! - ys.min()!)
        #expect(spread <= 8, "\(state): the colour spans \(spread) pt, more than one 6 pt dot")
        #expect(ys.max()! < pxNotch.height, "\(state): the dot is not in the notch band")
        #expect(xs.min()! > body.midX, "\(state): the dot is not on the crumb's side")
        let centre = CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
        #expect(close(px.at(centre.x, centre.y), to: Phase.yourTurn.tintHex), "\(state): the moment is Finished")
    }

    @Test func aSilentRowHasNothingLitAtItsRightEdge() async throws {
        let px = try shot(.main)
        // Other agents, Error: silent in the demo. A slot with a sound has a play glyph ending at x 540.
        let silent = dot(section: 2, row: 2), live = dot(section: 0, row: 0), ear = self.ear
        let (quiet, lit) = await px.scan { px in
            (px.brightest(in: CGRect(x: ear + 500, y: silent.y - 12, width: 50, height: 24)),
             px.brightest(in: CGRect(x: ear + 500, y: live.y - 12, width: 50, height: 24)))
        }
        #expect(quiet < 16, "a silent slot has no play glyph")
        #expect(lit > 80, "the control: a slot with a sound does")
    }

    @Test func aLoadingWaveformHasNoBarsAndNoFrame() async throws {
        let loading = try shot(.clipLoading)
        let normal = try shot(.clip)
        // The well: below the heading (8 + 48) and its 8 pt gap, 112 pt tall.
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
        #expect(abs(lit - Theme.text1.alpha(increased: false) * 255) <= 4, "a lit bar is \(lit)")
        #expect(Theme.text1.alpha(increased: true) * 255 > lit)
    }

    @Test func theDemoPagesAreFlatBlackOutsideTheirContent() async throws {
        let ear = self.ear
        for state in [SettingsDemoState.main, .clip] {
            let px = try shot(state)
            // Both side strips, clear of the content and of the rounded foot.
            for x in [ear + 2, ear + 556] {
                let strip = CGRect(x: x, y: pxNotch.height, width: 2, height: 400)
                let brightest = await px.scan { $0.brightest(in: strip) }
                #expect(brightest == 0, "\(state) x \(x)")
            }
        }
    }
}

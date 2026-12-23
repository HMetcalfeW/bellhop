import AppKit
import BellhopSupport
import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite struct IslandSurfaceTests {
    private let bounds = CGSize(width: 560, height: 419)
    private let housing = CGSize(width: 200, height: 37)

    private final class Defaults: AppearanceDefaults {
        var value: Any?
        var writes = 0
        func object(forKey key: String) -> Any? { value }
        func set(_ value: Any?, forKey key: String) { self.value = value; writes += 1 }
        func removeObject(forKey key: String) { value = nil; writes += 1 }
    }

    @Test func loadsBeforeTheFirstGearPressAndSharesAnInstanceWithSettings() throws {
        _ = TestEnv.support
        let defaults = Defaults()
        try AppearancePreferences.Store(defaults: defaults).save(.preview)
        let directory = soundTempDir("appearance-controller")
        let controller = IslandController(store: SessionStore(), history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(),
                                          taskUsage: TaskUsage(codexRoot: directory, support: directory,
                                                               hook: directory.appendingPathComponent("unused")),
                                          appearance: SettingsServices.appearance(defaults: defaults))
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        let sound = SoundSettingsStore(file: directory.appendingPathComponent("sound.json"), legacySound: { nil })
        let library = SoundLibrary(roots: [])
        controller.soundStore = sound
        controller.soundLibrary = library
        controller.sounds = SoundPlayer(store: sound, library: library, output: RecordingOutput())

        #expect(controller.settingsModel == nil)
        #expect(controller.ui.appearance.preferences == .preview)
        controller.wireSettings()
        let settings = try #require(controller.settingsModel)
        #expect(settings.appearance === controller.ui.appearance)
        settings.appearance.preferences = AppearancePreferences(palette: .ember)
        #expect(controller.ui.appearance.preferences.palette == .ember)
        #expect(defaults.writes == 1)
    }

    @Test(arguments: [AppearancePreferences.Palette.glacier, .dune])
    func requestUsesPointBoundsAndDisplayScaleAndFallsBackForBlackModes(palette: AppearancePreferences.Palette) throws {
        let silk = AppearancePreferences(palette: palette)
        func request(_ appearance: AppearancePreferences, scale: CGFloat = 2, contrast: Bool = false) -> IslandGradient.Request? {
            IslandSurface.request(size: bounds, mode: .expanded, housing: housing, preferences: appearance,
                                  scale: scale, increasedContrast: contrast)
        }
        let one = try #require(request(silk, scale: 1))
        let two = try #require(request(silk))
        #expect(one.width == two.width && one.height == two.height)
        #expect(one.pixelWidth == 560 && two.pixelWidth == 1120)
        #expect(one != two)
        #expect(request(.classic) == nil)
        #expect(request(AppearancePreferences(palette: .focus)) == nil)
        #expect(request(silk, contrast: true) == nil)
        #expect(request(silk, scale: 0) == nil)
    }

    @Test func layoutRetainsTheSurfaceIdentityWhenOnlyAgeChanges() async throws {
        let date = Date()
        let store = Snapshot.demoStore()
        let sessions = store.ordered
        let ui = IslandUI(appearance: IslandAppearance(.preview))
        let before = Metrics.bodySize(.expanded, ui, sessions, [], now: date)
        let after = Metrics.bodySize(.expanded, ui, sessions, [], now: date.addingTimeInterval(1))
        let first = try #require(IslandSurface.request(size: before, mode: .expanded, housing: ui.cameraHousing,
                                                       preferences: ui.appearance.preferences, scale: 2, increasedContrast: false))
        let second = try #require(IslandSurface.request(size: after, mode: .expanded, housing: ui.cameraHousing,
                                                        preferences: ui.appearance.preferences, scale: 2, increasedContrast: false))
        let cache = IslandGradientCache()
        let frame = try #require(await cache.image(for: first))
        #expect(first == second)
        #expect(await cache.image(for: second) === frame)
    }

    @Test func liveFieldBridgesModeAndDisplayChangesWhileDiscardingSupersededResults() async throws {
        let appearance = AppearancePreferences.preview
        let peek = try #require(IslandSurface.request(size: CGSize(width: 180, height: 60), mode: .peek,
                                                       housing: housing, preferences: appearance, scale: 2, increasedContrast: false))
        let expanded = try #require(IslandSurface.request(size: bounds, mode: .expanded, housing: housing,
                                                           preferences: appearance, scale: 2, increasedContrast: false))
        let external = try #require(IslandSurface.request(size: bounds, mode: .expanded, housing: .zero,
                                                           preferences: appearance, scale: 1, increasedContrast: false))
        let ember = AppearancePreferences(palette: .ember)
        let changedPalette = try #require(IslandSurface.request(size: bounds, mode: .expanded, housing: .zero,
                                                                 preferences: ember, scale: 1, increasedContrast: false))
        let oldImage = try #require(IslandGradient.render(peek))
        let externalImage = try #require(IslandGradient.render(external))
        let requests = AsyncStream.makeStream(of: IslandGradient.Request.self)
        var requestsIterator = requests.stream.makeAsyncIterator()
        var pending: [IslandGradient.Request: CheckedContinuation<CGImage?, Never>] = [:]
        let display = IslandGradientDisplay { request in
            if request == peek { return oldImage }
            return await withCheckedContinuation {
                pending[request] = $0
                requests.continuation.yield(request)
            }
        }
        await display.update(peek, preferences: appearance)

        let expanding = Task { await display.update(expanded, preferences: appearance) }
        #expect(await requestsIterator.next() == expanded)
        #expect(display.visibleFrame(for: expanded, preferences: appearance)?.image === oldImage)

        let moving = Task { await display.update(external, preferences: appearance) }
        #expect(await requestsIterator.next() == external)
        pending.removeValue(forKey: expanded)?.resume(returning: nil)
        await expanding.value
        #expect(display.visibleFrame(for: external, preferences: appearance)?.image === oldImage)
        pending.removeValue(forKey: external)?.resume(returning: externalImage)
        await moving.value
        #expect(display.visibleFrame(for: external, preferences: appearance)?.image === externalImage)
        #expect(display.visibleFrame(for: changedPalette, preferences: ember) == nil)

        let failing = Task { await display.update(expanded, preferences: appearance) }
        #expect(await requestsIterator.next() == expanded)
        #expect(display.visibleFrame(for: expanded, preferences: appearance)?.image === externalImage)
        pending.removeValue(forKey: expanded)?.resume(returning: nil)
        await failing.value
        #expect(display.visibleFrame(for: expanded, preferences: appearance) == nil)
    }

    @Test func renderedFieldRespectsContrastAndHasNoPhantomCameraMask() throws {
        let flat = try surface(.preview, camera: .zero)
        let notched = try surface(.preview, camera: CGSize(width: 430, height: 50))
        let increased = try surface(.preview, camera: housing, contrast: true)
        let classic = try surface(.classic, camera: housing)
        let focus = try surface(AppearancePreferences(palette: .focus), camera: housing)
        let ear = Int(Metrics.ear(.expanded))

        #expect(flat.rgb(ear + 100, 27) != [0, 0, 0])
        #expect(notched.rgb(ear + 100, 27) == [0, 0, 0])
        #expect(notched.rgb(ear + 510, 200) != [0, 0, 0])
        #expect(increased.rgb(ear + 510, 200) == [0, 0, 0])
        #expect(increased.bytes == classic.bytes)
        #expect(focus.bytes == classic.bytes)
    }

    @Test func cameraStaysBlackAcrossPaletteChangesEvenWhenContentReachesTheHousing() throws {
        let appearance = IslandAppearance(.classic)
        let x = Int(Metrics.ear(.expanded) + bounds.width / 2)
        for palette in [AppearancePreferences.Palette.dune, .classic, .focus, .custom] {
            let updated = AppearancePreferences(palette: palette)
            try appearance.apply(updated)
            let view = Theme.fillRaised.frame(height: housing.height)
                .modifier(IslandSurface(size: bounds, mode: .expanded, housing: housing,
                                        preferences: appearance.preferences))
                .environment(\.bellhopSnapshot, true)
            let pixels = Pixels(try #require(Snapshot.render(view, scale: 1)))
            #expect(pixels.rgb(x, 15) == [0, 0, 0])
            #expect(pixels.rgb(x - Int(housing.width / 2) - 10, 15) != [0, 0, 0])
            #expect(appearance.preferences == updated)
        }
    }

    @Test func narrowSurfaceClipsTheOpenForegroundWithoutReflowingIt() throws {
        let open = CGSize(width: 320, height: 160)
        let retreating = CGSize(width: 96, height: 32)
        let view = Color.clear.overlay(alignment: .top) {
            GeometryReader { region in
                Rectangle()
                    .fill(region.size == open ? Color.white : Color.red)
                    .frame(width: 8, height: open.height)
                    .position(x: region.size.width / 2, y: open.height / 2)
            }
            .modifier(IslandContentFrame(size: open))
        }
        .modifier(IslandSurface(size: retreating, mode: .collapsed, housing: .zero, preferences: .classic))
        .frame(height: 44, alignment: .top)
        .environment(\.bellhopSnapshot, true)

        let pixels = Pixels(try #require(Snapshot.render(view, scale: 1)))
        #expect(pixels.width == Int(retreating.width + 2 * Metrics.ear(.collapsed)))
        #expect(pixels.rgb(pixels.width / 2, 12) == [255, 255, 255])
        #expect(pixels.rgb(pixels.width / 2 + 12, 12) == [0, 0, 0])
        #expect(pixels.rgb(pixels.width / 2, 36) == [0, 0, 0])
    }

    @Test func collapsedSurfaceDiscardsLateOpenPreferencesAndReopenAcceptsFreshOnes() async throws {
        let ui = IslandUI()
        ui.mode = .expanded

        func rect(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 12, width: 12, height: 12) }
        func targets(_ x: CGFloat) -> [TargetFrame] {
            [TargetFrame(target: .open, rect: rect(x)), TargetFrame(target: .jump("live"), rect: rect(x + 20))]
        }
        func regions(_ x: CGFloat) -> [NativeRegion] { [NativeRegion(kind: .text, rect: rect(x))] }
        func fixture(_ x: CGFloat) -> some View {
            Color.clear
                .preference(key: TargetFramesKey.self, value: targets(x))
                .preference(key: ScrollRegionsKey.self, value: [.sessions: rect(x)])
                .preference(key: NativeRegionsKey.self, value: regions(x))
                .modifier(IslandInteractionFrames(ui: ui))
        }

        let mounted = MountedView(fixture(10), size: CGSize(width: 120, height: 80))
        let host = mounted.host
        func settle(_ ready: () -> Bool, source: SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<60 {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                _ = host.fittingSize
                if ready() { return }
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            try #require(ready(), sourceLocation: source)
        }

        try await settle { ui.targets == targets(10) && ui.scrollRegions == [.sessions: rect(10)] && ui.nativeRegions == regions(10) }

        ui.mode = .collapsed
        host.rootView = fixture(20)
        try await settle { ui.targets == Array(targets(20).prefix(1)) && ui.scrollRegions.isEmpty && ui.nativeRegions.isEmpty }

        ui.mode = .expanded
        host.rootView = fixture(30)
        try await settle { ui.targets == targets(30) && ui.scrollRegions == [.sessions: rect(30)] && ui.nativeRegions == regions(30) }
    }

    @Test func sessionRowsAndSettingsTilesRenderWithNavigationFocusInSnapshots() throws {
        let store = Snapshot.demoStore(only: ["d1"])
        let reference = try #require(store.ordered.first).updatedAt
        let ui = IslandUI()
        ui.mode = .expanded
        ui.notch = housing
        let history = HistoryStore(preview: [])
        let ear = Int(Metrics.ear(.expanded))
        let top = Int(housing.height)

        func render() throws -> Pixels {
            let size = Metrics.frameSize(.expanded, ui, store.ordered, [], now: reference)
            let island = IslandView(store: store, history: history, ui: ui, referenceDate: reference)
                .frame(width: size.width, height: size.height)
                .environment(\.bellhopSnapshot, true)
            return Pixels(try #require(Snapshot.render(island, scale: 1)))
        }

        ui.navigationFocus = IslandFocusRequest(focus: .target(.jump("d1")))
        let sessions = try render()
        let titleStart = top + Int(Metrics.listPadTop + Metrics.sectionHeader) + 6
        let bright: ([UInt8]) -> Bool = { $0.allSatisfy { $0 > 150 } }
        #expect(sessions.hasPixel(x: (ear + 54)..<(ear + 310), y: titleStart..<(titleStart + 38), matching: bright))
        #expect(sessions.hasPixel(x: (ear + 500)..<(ear + 540), y: 4..<30) { $0.allSatisfy { $0 > 60 } })
        #expect(!sessions.hasPixel(x: (ear + 250)..<(ear + 310), y: 4..<30, matching: bright))

        ui.settingsOpen = true
        ui.settingsModel = .demo(SettingsMenuDemoState.root)
        ui.navigationFocus = IslandFocusRequest(focus: .target(.settings(.openPage(.sounds))))
        let settings = try render()
        let pink: ([UInt8]) -> Bool = { $0[0] > 170 && $0[1] < 100 && $0[2] < 145 }
        #expect(settings.hasPixel(x: (ear + 10)..<(ear + 70), y: (top + 5)..<(top + 66), matching: pink))
        #expect(!settings.hasPixel(x: (ear + 250)..<(ear + 310), y: 4..<30, matching: pink))
    }

    @Test func anOffscreenTargetDrawsWithoutTheSnapshotFlagOrAFocusRequest() throws {
        let target = HeaderDisc(symbol: "magnifyingglass", hot: false, target: .find, label: "Find")
        let offscreen = Pixels(try #require(Snapshot.render(target, scale: 1)))
        let snapshot = target
            .environment(\.bellhopSnapshot, true)
            .environment(\.islandFocusRequest, IslandFocusRequest(focus: .target(.find)))
        let renderedSnapshot = Pixels(try #require(Snapshot.render(snapshot, scale: 1)))
        #expect(offscreen.bytes == renderedSnapshot.bytes)
        #expect(offscreen.hasPixel(x: 6..<22, y: 6..<22) { $0.allSatisfy { $0 > 60 } })
        #expect(offscreen.rgb(0, 0) == [0, 0, 0])
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live surface disables gradients while Increase Contrast is on"))
    func mountedSurfaceDrawsAndUpdatesTheLiveGradient() async throws {
        let size = CGSize(width: 160, height: 100)
        let appearance = IslandAppearance(AppearancePreferences(palette: .glacier, finish: .mist))
        let host = NSHostingView(rootView: LiveSurface(size: size, appearance: appearance))
        host.frame = CGRect(origin: .zero, size: CGSize(width: size.width + 2 * Metrics.ear(.expanded),
                                                       height: size.height))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { withExtendedLifetime(window) {} }

        func sample() throws -> NSColor {
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try #require(bitmap.colorAt(x: bitmap.pixelsWide / 4, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }

        func sample(until matches: (NSColor) -> Bool) async throws -> NSColor {
            var color = try sample()
            // The live frame is published asynchronously. Allow a bounded number of display passes.
            for _ in 0..<400 {
                if matches(color) { return color }
                try await Task.sleep(for: .milliseconds(5))
                color = try sample()
            }
            return color
        }

        let glacier = try await sample { $0.blueComponent > $0.redComponent }
        try #require(glacier.blueComponent > glacier.redComponent)

        try appearance.apply(AppearancePreferences(palette: .ember, finish: .mist))
        let ember = try await sample { $0.redComponent > $0.blueComponent }
        try #require(ember.redComponent > ember.blueComponent)

        try appearance.apply(.classic)
        let classic = try await sample { $0.redComponent == 0 && $0.greenComponent == 0 && $0.blueComponent == 0 }
        #expect(classic.redComponent == 0 && classic.greenComponent == 0 && classic.blueComponent == 0)
        #expect(classic.alphaComponent == 1)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live surface disables gradients while Increase Contrast is on"))
    func mountedRimMovesWithTimeAndRespectsSurfaceGates() async throws {
        let size = CGSize(width: 240, height: 132)
        let appearance = IslandAppearance(AppearancePreferences(palette: .glacier, finish: .rim))
        try await preloadSurface(size: size, preferences: appearance.preferences)
        let width = size.width + 2 * Metrics.ear(.expanded)
        let mounted = MountedView(LiveSurface(size: size, appearance: appearance),
                                  size: CGSize(width: width, height: size.height))

        let still = try await mounted.waitForFrame("The static Glacier field is painted") { pixels in
            pixels.hasPixel(x: (pixels.width / 12)..<(pixels.width / 6),
                            y: (pixels.height / 3)..<(2 * pixels.height / 3)) {
                Int($0[2]) > Int($0[0]) + 12
            }
        }
        mounted.host.rootView.phase = 0
        mounted.host.rootView.animate = true
        let first = try await mounted.waitForFrame("The moving rim is visible over the loaded field") {
            $0.peakDifference(from: still) > 75
        }
        mounted.host.rootView.phase = 2
        let second = try await mounted.waitForFrame("A later phase paints a different edge") {
            $0.peakDifference(from: first) > 75
        }
        #expect(second.rgb(second.width / 2, 10) == [0, 0, 0])
        #expect(second.rgb(second.width / 2, second.height / 2) == first.rgb(first.width / 2, first.height / 2))

        mounted.host.rootView.animate = false
        _ = try await mounted.waitForFrame("Disabling motion restores the static field") {
            $0.bytes == still.bytes
        }
        mounted.host.rootView.animate = true
        mounted.host.rootView.phase = 0
        _ = try await mounted.waitForFrame("Remounting at the same time restores the same frame") {
            $0.bytes == first.bytes
        }

        mounted.host.rootView.snapshot = true
        _ = try await mounted.waitForFrame("Taking a snapshot restores the static field") {
            $0.bytes == still.bytes
        }
        mounted.host.rootView.snapshot = false
        mounted.host.rootView.increasedContrast = true
        _ = try await mounted.waitForFrame("Increased contrast removes the gradient and its rim") { pixels in
            let x = pixels.width / 12
            let y = pixels.height / 2
            return pixels.rgb(x, y) == [0, 0, 0]
        }

        let ember = AppearancePreferences(palette: .ember, finish: .rim)
        try await preloadSurface(size: size, mode: .peek, preferences: ember)
        try appearance.apply(ember)
        mounted.host.rootView.increasedContrast = false
        mounted.host.rootView.mode = .peek
        let peek = try await mounted.waitForFrame("The Ember Peek field is painted") { pixels in
            let ear = Int(Metrics.ear(.peek) * CGFloat(pixels.width) / width)
            return pixels.hasPixel(x: (ear + 1)..<(ear + 6),
                            y: (pixels.height / 3)..<(2 * pixels.height / 3)) {
                Int($0[0]) > Int($0[2]) + 15
            }
        }
        mounted.host.rootView.phase = 2
        _ = try await mounted.waitForFrame("Peek uses the same moving reflection") {
            $0.peakDifference(from: peek) > 35
        }
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live surface disables gradients while Increase Contrast is on"))
    func mountedRimAdvancesOnTheLiveClockOnlyWhenMotionIsEnabled() async throws {
        let size = CGSize(width: 240, height: 132)
        let appearance = IslandAppearance(AppearancePreferences(palette: .glacier, finish: .rim))
        try await preloadSurface(size: size, preferences: appearance.preferences)
        let ear = Metrics.ear(.expanded)
        let bounds = CGSize(width: size.width + 2 * ear, height: size.height)
        let stationary = MountedView(LiveSurface(size: size, appearance: appearance), size: bounds)
        let moving = MountedView(LiveSurface(size: size, appearance: appearance, animate: true), size: bounds)
        let still = try await stationary.waitForFrame("The motion-off field is painted", until: hasGlacierField)
        let first = try await moving.waitForFrame("The live clock paints a glint on the loaded field") { frame in
            hasGlacierField(frame) && (0..<frame.height).contains { y in
                (0..<frame.width).contains { x in frame.lumaGain(from: still, atX: x, y: y) > 6 }
            }
        }
        let second = try await moving.waitForFrame("The glint moves away from a previously bright pixel") { frame in
            (0..<frame.height).contains { y in
                (0..<frame.width).contains { x in
                    first.lumaGain(from: still, atX: x, y: y) > 6 &&
                        first.lumaGain(from: frame, atX: x, y: y) > 2
                }
            }
        }

        let shape = NotchShape(ear: ear, bottomRadius: Metrics.bottomRadius(.expanded))
        let edge = shape.path(in: CGRect(origin: .zero, size: bounds))
            .strokedPath(StrokeStyle(lineWidth: 22, lineJoin: .round))
        let xScale = bounds.width / CGFloat(second.width)
        let yScale = bounds.height / CGFloat(second.height)
        let changesOutsideRim = (0..<second.height).contains { y in
            (0..<second.width).contains { x in
                guard second.difference(from: first, atX: x, y: y) > 6 else { return false }
                return !edge.contains(CGPoint(x: (CGFloat(x) + 0.5) * xScale, y: (CGFloat(y) + 0.5) * yScale))
            }
        }
        #expect(!changesOutsideRim)
        let motionOffStayedStill = try stationary.pixels().bytes == still.bytes
        #expect(motionOffStayedStill)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live surface disables gradients while Increase Contrast is on"))
    func aPaintedRimLeavesTheControlUnderItsEdgeHittable() async throws {
        let size = CGSize(width: 240, height: 132)
        let appearance = IslandAppearance(AppearancePreferences(palette: .glacier, finish: .rim))
        try await preloadSurface(size: size, preferences: appearance.preferences)
        let ear = Metrics.ear(.expanded)
        let mounted = MountedView(LiveSurface(size: size, appearance: appearance, control: true),
                                  size: CGSize(width: size.width + 2 * ear, height: size.height))
        let still = try await mounted.waitForFrame("The field behind the native control is painted", until: hasGlacierField)
        let point = CGPoint(x: ear + 0.5, y: size.height / 2)
        let control = try #require(mounted.host.hitTest(point) as? RimTestButton.NativeButton)

        mounted.host.rootView.phase = 5.6
        mounted.host.rootView.animate = true
        _ = try await mounted.waitForFrame("The rim is painted across the control's edge") { frame in
            let x = Int(point.x * CGFloat(frame.width) / mounted.host.bounds.width)
            let y = Int(point.y * CGFloat(frame.height) / mounted.host.bounds.height)
            return frame.lumaGain(from: still, atX: x, y: y) > 20
        }
        #expect(mounted.host.hitTest(point) === control)
    }

    private func hasGlacierField(_ pixels: Pixels) -> Bool {
        pixels.hasPixel(x: (pixels.width / 12)..<(pixels.width / 6),
                        y: (pixels.height / 3)..<(2 * pixels.height / 3)) {
            Int($0[2]) > Int($0[0]) + 12
        }
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live preview disables gradients while Increase Contrast is on"))
    func expandedAppearancePreviewPaintsMovingRimWhenItInheritsMotion() async throws {
        let housing = LiveAppearancePreview.housing
        let appearance = LiveAppearancePreview.preferences
        let body = LiveAppearancePreview.expandedBody
        try await preloadSurface(size: body, housing: housing, preferences: appearance)
        let mounted = MountedView(LiveAppearancePreview(mode: .expanded), size: CGSize(width: 480, height: 160))
        let still = try await mounted.waitForFrame("The static Ember preview field is painted") { pixels in
            pixels.hasPixel(x: (pixels.width / 15)..<(pixels.width / 8),
                            y: (pixels.height / 3)..<(2 * pixels.height / 3)) {
                Int($0[0]) > Int($0[2]) + 15
            }
        }
        mounted.host.rootView.animate = true
        let first = try await mounted.waitForFrame("Expanded sample inherits motion and paints its rim") {
            $0.peakDifference(from: still) > 75
        }
        mounted.host.rootView.phase = 2
        let second = try await mounted.waitForFrame("The next phase travels through the sample's edge") {
            $0.peakDifference(from: first) > 75
        }
        let text = (second.width / 4)..<(3 * second.width / 4)
        let rows = (second.height / 4)..<(3 * second.height / 4)
        #expect(rows.allSatisfy { y in text.allSatisfy { x in second.rgb(x, y) == still.rgb(x, y) } })

        mounted.host.rootView.animate = false
        _ = try await mounted.waitForFrame("The sample is still when its parent disables motion") {
            $0.bytes == still.bytes
        }
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live preview disables gradients while Increase Contrast is on"))
    func mountedPeekAppearancePreviewPaintsItsRimAndRespectsParentMotion() async throws {
        let body = CGSize(width: 480, height: 125)
        let housing = LiveAppearancePreview.housing
        let appearance = LiveAppearancePreview.preferences
        try await preloadSurface(size: body, mode: .peek, housing: housing, preferences: appearance)
        let ear = Metrics.ear(.peek)
        let radius = Metrics.bottomRadius(.peek)
        let bounds = CGSize(width: body.width + 2 * ear, height: max(body.height, LiveAppearancePreview.expandedBody.height))
        let staticHost = MountedView(LiveAppearancePreview(mode: .peek), size: bounds)
        let liveHost = MountedView(LiveAppearancePreview(mode: .peek, animate: true), size: bounds)
        let quietHost = MountedView(LiveAppearancePreview(mode: .peek, animate: true, quietRail: true), size: bounds)
        func hasEmberRail(_ frame: Pixels) -> Bool {
            let scale = CGFloat(frame.width) / bounds.width
            let bottom = Int(body.height * scale)
            guard bottom <= frame.height else { return false }
            return frame.hasPixel(x: Int(0.70 * CGFloat(frame.width))..<Int(0.86 * CGFloat(frame.width)),
                                  y: (bottom - Int(4 * scale))..<(bottom - Int(scale))) {
                Int($0[0]) > 80 && Int($0[0]) > Int($0[2]) + 15
            }
        }
        let still = try await staticHost.waitForFrame("Peek's 480×125 Ember field paints the inward rail", until: hasEmberRail)
        try #require(staticHost.host.bounds.size == bounds)

        let shape = NotchShape(ear: ear, bottomRadius: radius)
        let outline = shape.path(in: CGRect(x: 0, y: 0, width: bounds.width, height: body.height))
        let band = outline.strokedPath(StrokeStyle(lineWidth: 8, lineJoin: .round))
        let scale = CGFloat(still.width) / bounds.width
        let rows = Int((body.height - radius - 8) * scale)..<Int(body.height * scale)
        let rail = rows.flatMap { y in
            (0..<still.width).compactMap { x -> CGPoint? in
                let center = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                return outline.contains(center) && band.contains(center) ? CGPoint(x: x, y: y) : nil
            }
        }
        let lowerRightTurn = rail.filter {
            $0.x >= (bounds.width - ear - radius) * scale && $0.y >= (body.height - radius) * scale
        }
        try #require(!lowerRightTurn.isEmpty)
        func sameDimensions(_ frame: Pixels) -> Bool { frame.width == still.width && frame.height == still.height }
        func peakGain(_ frame: Pixels, over baseline: Pixels, along points: [CGPoint]) -> Int {
            points.map { frame.lumaGain(from: baseline, atX: Int($0.x), y: Int($0.y)) }.max() ?? 0
        }

        let quiet = try await quietHost.waitForFrame("Peek's dimmed Ember rail is painted") { frame in
            sameDimensions(frame) && hasEmberRail(frame) && peakGain(still, over: frame, along: rail) > 18
        }
        let freshDimensions = try liveHost.pixels()
        try #require(liveHost.host.bounds.size == bounds)
        try #require(sameDimensions(freshDimensions), "Peek's fresh live mount has the static mount's bitmap dimensions")
        var freshGain = 0
        var freshDifference = 0
        let fresh: Pixels
        do {
            fresh = try await liveHost.waitForFrame("Fresh animated Peek lights its lower-right turn at phase 0") { frame in
                guard sameDimensions(frame) else { return false }
                freshGain = max(freshGain, peakGain(frame, over: quiet, along: lowerRightTurn))
                freshDifference = max(freshDifference, frame.peakDifference(from: still))
                return freshGain > 18
            }
        } catch {
            Issue.record("Peek phase 0 lower-right gain \(freshGain), peak RGB difference \(freshDifference), bitmap \(still.width)×\(still.height)")
            throw error
        }
        staticHost.host.rootView.animate = true
        let first = try await staticHost.waitForFrame("Enabling motion on the same Peek mount paints phase 0") {
            sameDimensions($0) && $0.bytes == fresh.bytes
        }
        staticHost.host.rootView.phase = 2
        let second = try await staticHost.waitForFrame("Peek's lower rail moves to a different bright position at phase 2") {
            sameDimensions($0) && peakGain($0, over: first, along: rail) > 35 && peakGain($0, over: quiet, along: rail) > 18
        }
        let textX = (second.width / 4)..<(3 * second.width / 4)
        let textY = Int(housing.height * scale)..<Int((body.height - radius) * scale)
        #expect(textY.allSatisfy { y in textX.allSatisfy { x in second.rgb(x, y) == still.rgb(x, y) } })
        staticHost.host.rootView.animate = false
        _ = try await staticHost.waitForFrame("Disabling motion at phase 2 restores Peek exactly") {
            sameDimensions($0) && $0.bytes == still.bytes
        }
        staticHost.host.rootView.animate = true
        _ = try await staticHost.waitForFrame("Peek restores phase 2 on the same mount") {
            sameDimensions($0) && $0.bytes == second.bytes
        }
        staticHost.host.rootView.snapshot = true
        _ = try await staticHost.waitForFrame("The outer snapshot environment keeps Peek still") {
            sameDimensions($0) && $0.bytes == still.bytes
        }
        staticHost.host.rootView.snapshot = false
        _ = try await staticHost.waitForFrame("Leaving snapshot mode restores Peek's current phase") {
            sameDimensions($0) && $0.bytes == second.bytes
        }
        staticHost.host.rootView.increasedContrast = true
        let bottom = Int(body.height * scale) - 1
        _ = try await staticHost.waitForFrame("Increase Contrast removes Peek's field and moving reflection") { frame in
            sameDimensions(frame) && (Int(0.69 * CGFloat(frame.width))..<Int(0.87 * CGFloat(frame.width)))
                .allSatisfy { frame.rgb($0, bottom) == [0, 0, 0] }
        }
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The live surface disables gradients while Increase Contrast is on"))
    func collapsedSurfacePaintsMovingWingsAroundAStaticHousing() async throws {
        let size = CGSize(width: 290, height: 37)
        let appearance = IslandAppearance(AppearancePreferences(palette: .glacier, finish: .rim))
        let housing = CGSize(width: 200, height: 37)
        try await preloadSurface(size: size, mode: .collapsed, housing: housing, preferences: appearance.preferences)
        let bounds = CGSize(width: size.width + 2 * Metrics.ear(.collapsed), height: size.height)
        let mounted = MountedView(LiveSurface(size: size, appearance: appearance, mode: .collapsed, housing: housing),
                                  size: bounds)
        let still = try await mounted.waitForFrame("The static wings are painted", until: hasGlacierField)
        mounted.host.rootView.phase = 0
        mounted.host.rootView.animate = true
        let first = try await mounted.waitForFrame("The first compact reflection is painted") {
            $0.peakDifference(from: still) > 35
        }
        mounted.host.rootView.phase = Motion.rimPeriod / 2
        let second = try await mounted.waitForFrame("The compact reflection trades wings") {
            $0.peakDifference(from: first) > 35
        }
        let center = second.width / 2
        let halfHousing = Int(housing.width * CGFloat(second.width) / (2 * bounds.width)) - 1
        for frame in [first, second] {
            let camera = (center - halfHousing)..<(center + halfHousing)
            let cameraLit = frame.hasPixel(x: camera, y: 0..<frame.height) { $0 != [0, 0, 0] }
            #expect(!cameraLit)
        }
        mounted.host.rootView.animate = false
        _ = try await mounted.waitForFrame("A disabled animation leaves both wings still") { $0.bytes == still.bytes }
    }

    private func preloadSurface(size: CGSize, mode: IslandMode = .expanded, housing: CGSize = LiveSurface.defaultHousing,
                                preferences: AppearancePreferences) async throws {
        let request = try #require(IslandSurface.request(size: size, mode: mode, housing: housing,
                                                         preferences: preferences, scale: 1, increasedContrast: false))
        _ = try #require(await IslandGradientCache.shared.image(for: request))
    }

    private struct LiveSurface: View {
        nonisolated static let defaultHousing = CGSize(width: 60, height: 24)
        let size: CGSize
        let appearance: IslandAppearance
        var mode: IslandMode = .expanded
        var housing: CGSize = LiveSurface.defaultHousing
        var animate = false
        var phase: Double?
        var snapshot = false
        var increasedContrast = false
        var control = false

        var body: some View {
            Group {
                if control { RimTestButton() } else { Color.clear }
            }
            .modifier(IslandSurface(size: size, mode: mode, housing: housing, preferences: appearance.preferences))
            .environment(\.displayScale, 1)
            .environment(\.bellhopSnapshot, snapshot)
            .environment(\.bellhopSnapshotContrast, increasedContrast)
            .environment(\.bellhopAnimate, animate)
            .environment(\.islandRimDate, phase.map { Date(timeIntervalSinceReferenceDate: $0) })
        }
    }

    private struct RimTestButton: NSViewRepresentable {
        final class NativeButton: NSButton {}

        func makeNSView(context: Context) -> NativeButton {
            let button = NativeButton()
            button.isTransparent = true
            return button
        }

        func updateNSView(_ view: NativeButton, context: Context) {}

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeButton, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }
    }

    private struct LiveAppearancePreview: View {
        static let housing = CGSize(width: 200, height: 37)
        static let preferences = AppearancePreferences(palette: .ember, finish: .rim, light: .reference, detail: .brief)
        static var expandedBody: CGSize {
            let sample = AgentSession(id: "preview-row", at: .distantPast)
            let rowHeight = SessionRowLayout(sample, detail: preferences.detail).height
            return CGSize(width: 424, height: housing.height + 8 + 2 * rowHeight)
        }
        let mode: AppearancePreviewMode
        var animate = false
        var phase: TimeInterval = 0
        var snapshot = false
        var increasedContrast = false
        var quietRail = false

        var body: some View {
            AppearancePreview(mode: mode, preferences: Self.preferences, notch: Self.housing,
                              housing: Self.housing, contrastFallback: false)
                .environment(\.displayScale, 1)
                .environment(\.bellhopAnimate, animate)
                .environment(\.bellhopSnapshot, snapshot)
                .environment(\.bellhopSnapshotContrast, increasedContrast)
                .environment(\.islandRimFrame, quietRail ? .quietRail : .fixed(Date(timeIntervalSinceReferenceDate: phase)))
        }
    }

    @MainActor final class MountedView<Content: View> {
        let host: NSHostingView<Content>
        private let window: NSWindow

        init(_ content: Content, size: CGSize) {
            let frame = CGRect(origin: .zero, size: size)
            host = NSHostingView(rootView: content)
            host.frame = frame
            window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
        }

        func pixels() throws -> Pixels {
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return Pixels(try #require(bitmap.cgImage))
        }

        func waitForFrame(_ description: Comment, until matches: (Pixels) -> Bool) async throws -> Pixels {
            for _ in 0..<300 {
                let frame = try pixels()
                if matches(frame) { return frame }
                // Let SwiftUI publish its next update and the cached field complete its load.
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            let frame = try pixels()
            let matched = matches(frame)
            try #require(matched, description)
            return frame
        }
    }

    @Test func standaloneSettingsSharesTheFieldThroughItsGroupsAtBothScales() throws {
        let ui = IslandUI(appearance: IslandAppearance(.preview))
        ui.notch = housing
        let view = SettingsIslandFrame(ui: ui, pageHeight: 250) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 130)
                SettingsRow(height: 60) { Color.clear }
                    .padding(.horizontal, SettingsGrid.inset)
            }
        }
        .environment(\.bellhopSnapshot, true)
        let one = Pixels(try #require(Snapshot.render(view, scale: 1)))
        let two = Pixels(try #require(Snapshot.render(view, scale: 2)))
        let black = Pixels(try #require(Snapshot.render(view.environment(\.bellhopSnapshotContrast, true))))
        let x = Int(Metrics.ear(.expanded)) + 430
        let y = 165
        let group = two.rgb(x * 2, y * 2)

        #expect(two.width == one.width * 2)
        #expect(group[2] > group[0])
        #expect(group != black.rgb(x * 2, y * 2))
        #expect(zip(group, one.rgb(x, y)).allSatisfy { abs(Int($0) - Int($1)) <= 3 })
    }

    @Test(arguments: Phase.allCases)
    func focusQuietsRoutineMarksAndPreservesDecisionsAndFailures(phase: Phase) {
        #expect(phase.islandTintHex(fullStateColors: true) == phase.tintHex)
        let expected = phase == .attention || phase == .error ? phase.tintHex : Theme.readyHex
        #expect(phase.islandTintHex(fullStateColors: false) == expected)
    }

    @Test(arguments: [AppearancePreferences.Palette.glacier, .iris, .ember, .dune, .custom],
          AppearancePreferences.Finish.allCases)
    func gradientTextMeetsContrastTargetOverNeutralFills(palette: AppearancePreferences.Palette,
                                                         finish: AppearancePreferences.Finish) throws {
        let white = try #require(AppearancePreferences.GradientStops(base: "FFFFFF", light: "FFFFFF", shadow: "FFFFFF"))
        let light = try #require(AppearancePreferences.Light(rawValue: 100))
        let appearance = AppearancePreferences(palette: palette, finish: finish, light: light, detail: .brief,
                                               customStops: white)
        let pixels = try surface(appearance, camera: housing, scale: 2)
        let ear = Int(Metrics.ear(.expanded)) * 2
        // The neutral row backing and header content sit inside the rim, with a 20 pt inset.
        let horizontal = (ear + 40)..<(ear + Int(bounds.width * 2) - 40)
        let vertical = 38 * 2..<(Int(bounds.height) - 10) * 2
        var environment = EnvironmentValues()
        environment.islandGradientActive = true
        func minimumContrast(_ level: TextLevel, over fill: Color, dimming: Color = .clear) -> Double {
            let alpha = Double(level.resolve(in: environment).resolve(in: environment).opacity)
            let fillAlpha = Double(fill.resolve(in: environment).opacity)
            let dimAlpha = Double(dimming.resolve(in: environment).opacity)
            let backed = (0...255).map { Double($0) / 255 * (1 - dimAlpha) * (1 - fillAlpha) + fillAlpha }
            let background = backed.map(ColorMath.linear)
            let foreground = backed.map { ColorMath.linear(alpha + (1 - alpha) * $0) }
            var minimum = Double.infinity
            for y in vertical {
                for x in horizontal {
                    let i = (y * pixels.width + x) * 4
                    let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
                    let bg = 0.2126 * background[r] + 0.7152 * background[g] + 0.0722 * background[b]
                    let fg = 0.2126 * foreground[r] + 0.7152 * foreground[g] + 0.0722 * foreground[b]
                    minimum = min(minimum, (fg + 0.05) / (bg + 0.05))
                }
            }
            return minimum
        }

        let variant = "\(palette.rawValue) \(finish.rawValue)"
        let metadata = minimumContrast(Theme.text3, over: Theme.fillHover)
        #expect(metadata >= 4.5, "Minimum metadata contrast over hover on \(variant) was \(metadata)")
        let secondary = minimumContrast(Theme.text2, over: Theme.fillWindow)
        #expect(secondary >= 4.5, "Minimum secondary text contrast over the window fill on \(variant) was \(secondary)")
        // The lightest row backdrop is the hover fill over its standard gradient backing.
        let glanceMetadata = minimumContrast(Theme.glanceMetadata, over: Theme.fillHover, dimming: Theme.glanceSectionBacking)
        #expect(glanceMetadata >= 4.5, "Minimum Glance text contrast on \(variant) was \(glanceMetadata)")
    }

    @Test(arguments: [0, 1, 2, 3])
    func fullListWithApprovalReservesOnlyTheMeasuredUsageHeight(count: Int) throws {
        let approval = ApprovalDemo.realNotch
        let store = approval.store
        let now = Date()
        for index in 0..<12 {
            store.ingest(envelope("SessionStart", session: "surface-fixture-\(index)",
                                  ts: now.timeIntervalSince1970 - Double(index)), replay: true)
        }
        let sessions = store.ordered
        let ui = IslandUI(appearance: IslandAppearance(.preview))
        ui.approval = approval.display(sessions: sessions, at: now)
        #expect(ui.approval.open != nil)
        #expect(Metrics.contentHeight(sessions, [], historyOpen: false, historyExpanded: false,
                                      frozen: nil, setup: nil) >= Metrics.maxList)
        let before = Metrics.bodySize(.expanded, ui, sessions, [], now: now)
        let directory = TestEnv.temporaryDirectory
        let usage = TaskUsage(codexRoot: directory, support: directory, hook: directory.appendingPathComponent("unused"),
                              claudeStatus: count > 0 ? .installed : .absent,
                              agyStatus: count > 2 ? .installed : .absent, showCodex: count > 1)
        let short = try #require(LimitWindow(minutes: 300, used: 92, reset: now.timeIntervalSince1970 + 3630))
        let week = try #require(LimitWindow(minutes: 10_080, used: 54, reset: now.timeIntervalSince1970 + 172_830))
        for source in UsageSource.allCases where usage.shows(source) {
            let readAt = source == .agy ? now.addingTimeInterval(-3600) : now
            usage.record(UsageReading(windows: [short, week], seenAt: readAt), for: source)
        }
        ui.taskUsage = usage
        #expect(usage.stripLines(now: now).count == count)
        #expect(Metrics.bodySize(.expanded, ui, sessions, [], now: now).height == before.height + UsageStrip.height(lines: count))
        for source in usage.stripLines(now: now) {
            let summary = usage.summary(for: source, now: now)
            let labels = UsageStrip.windows(summary, now: now)
            #expect(labels.map(\.remaining) == ["5h 8% left", "Week 46% left"])
            #expect(labels.map(\.reset) == ["resets in 1h", "resets in 2d"])
            #expect(labels.map(\.isLow) == [true, false])
            #expect(UsageLabel.detail(summary, now: now).hasPrefix(source == .agy ? "Stale" : "Read"))
        }
    }

    @Test func usageBackingPreservesTheRimOnBothSides() throws {
        let now = Date()
        let directory = TestEnv.temporaryDirectory
        let usage = TaskUsage(codexRoot: directory, support: directory, hook: directory.appendingPathComponent("unused"),
                              claudeStatus: .installed, agyStatus: .absent, showCodex: false)
        let window = try #require(LimitWindow(minutes: 300, used: 92, reset: now.timeIntervalSince1970 + 3630))
        usage.record(UsageReading(windows: [window], seenAt: now), for: UsageSource.claude)
        let appearance = AppearancePreferences(palette: .ember, finish: .rim)
        let plain = try surface(appearance, camera: .zero)
        let view = VStack(spacing: 0) {
            Spacer(minLength: 0)
            UsageStrip(usage: usage, now: now)
            Color.clear.frame(height: Metrics.footer)
        }
        .modifier(IslandSurface(size: bounds, mode: .expanded, housing: .zero, preferences: appearance))
        .environment(\.bellhopSnapshot, true)
        let withUsage = Pixels(try #require(Snapshot.render(view, scale: 1)))
        let ear = Int(Metrics.ear(.expanded))
        let bottom = Int(bounds.height - Metrics.footer)
        let band = (bottom - Int(UsageStrip.height(lines: 1)))..<bottom

        for x in [ear + 2, ear + Int(bounds.width) - 3] {
            #expect(band.allSatisfy { withUsage.rgb(x, $0) == plain.rgb(x, $0) })
        }
        let middle = bottom - Int(UsageStrip.height / 2)
        let interior = ear + 500
        #expect(withUsage.rgb(interior, middle).max()! < plain.rgb(interior, middle).max()!)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The system contrast setting disables gradient backings"))
    func glanceSectionBackingContinuesAtTheRowBoundary() throws {
        let now = at(10)
        let ui = IslandUI()
        ui.mode = .expanded
        let sessions = ["first", "second"].map { id in
            var session = AgentSession(id: id, at: now)
            session.apply("UserPromptSubmit", ["prompt": id], at: now)
            return session
        }
        let view = ExpandedView(sessions: sessions, history: [], ui: ui, now: now, referenceDate: now)
            .frame(width: Metrics.expandedWidth)
            .background(Color(white: 0.45))
            .environment(\.bellhopSnapshot, true)
            .environment(\.islandGradientActive, true)
        let raster = Pixels(try #require(Snapshot.render(view, scale: 1)))
        let firstRow = try #require(sessions.first)
        let boundary = Int(ui.notch.height + Metrics.listPadTop + Metrics.sectionHeader
                           + SessionRowLayout(firstRow, detail: .standard).height)

        // The outer edge is darkened across both rows. The inset divider starts to its right.
        let edge = raster.rgb(12, boundary - 12)
        #expect(edge != raster.rgb(4, boundary - 12))
        #expect(raster.rgb(12, boundary - 1) == edge && raster.rgb(12, boundary + 1) == edge)
    }

    private func surface(_ appearance: AppearancePreferences, camera: CGSize,
                         contrast: Bool = false, scale: CGFloat = 1) throws -> Pixels {
        let view = Color.clear.modifier(IslandSurface(size: bounds, mode: .expanded, housing: camera, preferences: appearance))
            .environment(\.bellhopSnapshot, true)
            .environment(\.bellhopSnapshotContrast, contrast)
        return Pixels(try #require(Snapshot.render(view, scale: scale)))
    }

    struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: CGImage) {
            width = image.width
            height = image.height
            var raw = [UInt8](repeating: 0, count: image.width * image.height * 4)
            raw.withUnsafeMutableBytes { bytes in
                let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                        bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            bytes = raw
        }

        func rgb(_ x: Int, _ y: Int) -> [UInt8] {
            let offset = (y * width + x) * 4
            return Array(bytes[offset..<offset + 3])
        }

        func difference(from other: Pixels, atX x: Int, y: Int) -> Int {
            let offset = (y * width + x) * 4
            return (0..<3).reduce(0) { $0 + abs(Int(bytes[offset + $1]) - Int(other.bytes[offset + $1])) }
        }

        func lumaGain(from other: Pixels, atX x: Int, y: Int) -> Int {
            let index = (y * width + x) * 4
            let red = Int(bytes[index]) - Int(other.bytes[index])
            let green = Int(bytes[index + 1]) - Int(other.bytes[index + 1])
            let blue = Int(bytes[index + 2]) - Int(other.bytes[index + 2])
            return (2126 * red + 7152 * green + 722 * blue) / 10_000
        }

        func peakDifference(from other: Pixels) -> Int {
            guard width == other.width, height == other.height, bytes != other.bytes else { return 0 }
            return (0..<height).reduce(0) { peak, y in
                (0..<width).reduce(peak) { max($0, difference(from: other, atX: $1, y: y)) }
            }
        }

        func hasPixel(x: Range<Int>, y: Range<Int>, matching: ([UInt8]) -> Bool) -> Bool {
            y.contains { row in x.contains { column in matching(rgb(column, row)) } }
        }
    }
}

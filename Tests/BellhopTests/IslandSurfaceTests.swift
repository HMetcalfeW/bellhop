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
    func mountedRimCoversTheEarsAndIsRemovedWhenMotionStopsOrTheIslandPeeks() async throws {
        let size = CGSize(width: 160, height: 100)
        let appearance = IslandAppearance(AppearancePreferences(palette: .glacier, finish: .rim))
        let host = NSHostingView(rootView: LiveSurface(size: size, appearance: appearance, animate: true))
        let width = size.width + 2 * Metrics.ear(.expanded)
        host.frame = CGRect(x: 0, y: 0, width: width, height: size.height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { withExtendedLifetime(window) {} }

        func rim(in view: NSView) -> IslandRim.RimView? {
            if let rim = view as? IslandRim.RimView { return rim }
            return view.subviews.lazy.compactMap { rim(in: $0) }.first
        }

        func conicGradient(in layer: CALayer) -> CAGradientLayer? {
            if let gradient = layer as? CAGradientLayer, gradient.type == .conic { return gradient }
            return layer.sublayers?.lazy.compactMap { conicGradient(in: $0) }.first
        }

        func waitForUpdate(_ description: Comment, until matches: () throws -> Bool) async throws {
            // The field and representable are published on later display passes.
            for _ in 0..<400 {
                host.layoutSubtreeIfNeeded()
                if try matches() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(try matches(), description)
        }

        try await waitForUpdate("The expanded Rim mounts at the full island width") {
            guard let rim = rim(in: host), let layer = rim.layer, let gradient = conicGradient(in: layer) else { return false }
            return rim.bounds.width == width && !gradient.bounds.isEmpty
        }
        let expanded = try #require(rim(in: host))
        let backingLayer = try #require(expanded.layer)
        let gradient = try #require(conicGradient(in: backingLayer))
        let outline = try #require(gradient.superlayer?.mask as? CAShapeLayer)
        let path = try #require(outline.path)
        #expect(!path.isEmpty)
        #expect(outline.bounds.size == CGSize(width: width, height: size.height))
        let shoulder = try #require(backingLayer.mask as? CAGradientLayer)
        #expect(shoulder.bounds.size == outline.bounds.size)
        #expect(shoulder.startPoint.y > shoulder.endPoint.y)

        host.rootView = LiveSurface(size: size, appearance: appearance)
        try await waitForUpdate("Disabling motion unmounts the Rim") { rim(in: host) == nil }

        // A distinct palette proves the peek field has loaded before checking for its rim.
        let ember = IslandAppearance(AppearancePreferences(palette: .ember, finish: .rim))
        host.rootView = LiveSurface(size: size, appearance: ember, mode: .peek, animate: true)
        try await waitForUpdate("The new Ember peek field is visible") {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let x = Int(Metrics.ear(.peek) * CGFloat(bitmap.pixelsWide) / width) + 2
            let color = try #require(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return color.redComponent > color.blueComponent
        }
        #expect(rim(in: host) == nil)
    }

    private struct LiveSurface: View {
        let size: CGSize
        let appearance: IslandAppearance
        var mode: IslandMode = .expanded
        var animate = false

        var body: some View {
            Color.clear.modifier(IslandSurface(size: size, mode: mode, housing: CGSize(width: 60, height: 24),
                                               preferences: appearance.preferences))
                .environment(\.bellhopAnimate, animate)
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

    private struct Pixels {
        let width: Int
        let bytes: [UInt8]

        init(_ image: CGImage) {
            width = image.width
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

        func hasPixel(x: Range<Int>, y: Range<Int>, matching: ([UInt8]) -> Bool) -> Bool {
            y.contains { row in x.contains { column in matching(rgb(column, row)) } }
        }
    }
}

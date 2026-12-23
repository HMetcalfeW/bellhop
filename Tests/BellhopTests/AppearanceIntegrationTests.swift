import AppKit
import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite struct AppearanceIntegrationTests {
    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The system contrast setting disables gradient colors"))
    func paletteRoundTripUpdatesSurfaceAndDotsWhileRoutineLabelsStayQuiet() throws {
        _ = TestEnv.support
        let demo = ApprovalDemo.armed
        let store = demo.store
        let sessions = store.ordered
        let finished = try #require(sessions.first { $0.phase == .yourTurn })
        let now = Date()
        let appearance = IslandAppearance(.preview)
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        let ui = IslandUI(appearance: appearance)
        ui.mode = .expanded
        ui.notch = try #require(ApprovalDemo.realNotch.notch)
        ui.approval = demo.display(sessions: sessions, at: now)
        let originalApproval = ui.approval
        let request = try #require(originalApproval.open)
        let row = IslandTarget.jump(finished.id)
        ui.hovered = row
        ui.keyHighlighted = true
        let control = SettingsAction.appearance(.palette(.glacier))
        model.highlight(control)

        let frame = Metrics.frameSize(.expanded, ui, sessions, [], now: now)
        let view = IslandView(store: store, history: HistoryStore(preview: []), ui: ui, referenceDate: now)
            .frame(width: frame.width, height: frame.height)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
        let glacierTint = try #require(Theme.sessionStateTint(.yourTurn, preferences: .preview))
        let emberTint = try #require(Theme.sessionStateTint(.yourTurn, preferences: AppearancePreferences(palette: .ember)))
        #expect(glacierTint != emberTint)

        func capture() throws -> Raster { try Raster(#require(Snapshot.render(view))) }
        let side = CGPoint(x: 115, y: 25)
        let dotColumns = 40..<75
        let statusEnd = frame.width - Metrics.ear(.expanded) - SessionRowLayout.listInset
            - SessionRowLayout.disclosureWidth - SessionRowLayout.disclosureGap - SessionRowLayout.trailing
        let rows = GlanceRows(sessions, detail: appearance.preferences.detail, frozen: ui.frozen, now: now)
        let layout = try #require(rows.layouts[finished.id])
        let labelEnd = statusEnd - layout.ageWidth - SessionRowLayout.statusGap
        let labelStart = labelEnd - RowMeasure.meta("Your turn") - 8
        let labelColumns = Int(labelStart)..<Int(labelEnd)
        let glacier = try capture()
        model.perform(.appearance(.palette(.ember)))
        let ember = try capture()
        #expect(ember.color(at: side, scale: 2) != glacier.color(at: side, scale: 2))
        let emberDot = ember.includes(emberTint.dot, inColumns: dotColumns, scale: 2)
        let emberLabel = ember.includes(emberTint.label, inColumns: labelColumns, scale: 2)
        let oldDot = ember.includes(glacierTint.dot, inColumns: dotColumns, scale: 2)
        let oldLabel = ember.includes(glacierTint.label, inColumns: labelColumns, scale: 2)
        #expect(emberDot && !oldDot, "The dot adopts the Ember tint")
        #expect(!emberLabel && !oldLabel, "The Your turn heading replaces the routine state label")
        #expect(ui.approval == originalApproval && ui.approval.open?.id == request.id)
        #expect(ui.hovered == row && ui.keyHighlighted && model.keyFocus == control)

        model.perform(.appearance(.palette(.glacier)))
        let restored = try capture()
        #expect(restored.color(at: side, scale: 2) == glacier.color(at: side, scale: 2))
        let restoredDot = restored.includes(glacierTint.dot, inColumns: dotColumns, scale: 2)
        let restoredLabel = restored.includes(glacierTint.label, inColumns: labelColumns, scale: 2)
        #expect(restoredDot && !restoredLabel, "The dot returns to the Glacier tint and the routine label stays quiet")
        #expect(store.ordered == sessions && ui.approval == originalApproval)
        #expect(ui.hovered == row && ui.keyHighlighted && model.keyFocus == control)
    }

    @Test func savingDetailDuringACustomPreviewDoesNotSaveTheDraft() throws {
        let saved = AppearancePreferences(palette: .glacier, finish: .mist, detail: .detailed)
        var writes: [AppearancePreferences] = []
        let appearance = IslandAppearance(saved) { writes.append($0) }
        let ui = IslandUI(appearance: appearance)
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        ui.settingsOpen = true
        ui.settingsModel = model

        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.shadow, "ABCDEF")
        model.perform(.appearance(.finish(.rim)))
        model.perform(.appearance(.dim))
        let draft = model.appearancePreview
        #expect(draft.palette == .custom && draft.customStops.shadow == "ABCDEF" && draft.finish == .rim)
        #expect(model.pageHeight == SettingsLayout.appearance + SettingsLayout.customGradientEditor)

        let detail = SettingsAction.appearance(.detail(.brief))
        model.highlight(detail)
        model.perform(model.activation(of: detail))
        var expectedSaved = saved
        expectedSaved.detail = .brief
        var expectedDraft = draft
        expectedDraft.detail = .brief
        #expect(writes == [expectedSaved] && model.keyFocus == detail && model.reveal == detail)
        #expect(appearance.preferences == expectedSaved && ui.surfaceAppearance == expectedDraft)
        #expect(model.appearancePreview == expectedDraft)

        model.perform(.appearance(.cancelCustom))
        #expect(ui.surfaceAppearance == expectedSaved && writes == [expectedSaved])
        model.perform(.appearance(.reset))
        #expect(ui.surfaceAppearance == .classic && writes == [expectedSaved, .classic])
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                   "The system contrast setting disables gradient colors"),
          arguments: AppearancePreviewMode.allCases)
    func bothPreviewsRenderCurrentDraftAndFallback(mode: AppearancePreviewMode) throws {
        let notch = try #require(ApprovalDemo.realNotch.notch)
        let saved = AppearancePreferences(palette: .dune)
        var writes: [AppearancePreferences] = []
        let appearance = IslandAppearance(saved) { writes.append($0) }
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        model.perform(.appearance(.preview(mode)))

        func capture(contrast: Bool = false) throws -> Raster {
            let view = AppearancePreview(mode: model.appearancePreviewMode, preferences: model.appearancePreview,
                                         notch: notch, housing: notch, contrastFallback: contrast)
                .frame(width: 540)
                .environment(\.colorScheme, .dark)
                .environment(\.bellhopSnapshot, true)
                .environment(\.bellhopSnapshotContrast, contrast)
            return try Raster(#require(Snapshot.render(view, scale: 1)))
        }

        let dune = try capture()
        let camera = CGPoint(x: dune.width / 2, y: 12)
        #expect(dune.color(at: camera, scale: 1) == [0, 0, 0, 255])
        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.base, "#124ABC")
        for finish in AppearancePreferences.Finish.allCases {
            model.perform(.appearance(.finish(finish)))
            model.dragAppearanceLight(.began, 0.5)
            let custom = try capture()
            let fallback = try capture(contrast: true)
            #expect(custom.bytes != dune.bytes && custom.bytes != fallback.bytes)
            #expect(custom.color(at: camera, scale: 1) == [0, 0, 0, 255])
            #expect(fallback.color(at: camera, scale: 1) == [0, 0, 0, 255])
            model.dragAppearanceLight(.ended, 0.5)
        }
        #expect(writes.isEmpty && model.appearance.preferences == saved)
        model.perform(.appearance(.palette(.dune)))
        #expect(try capture().bytes == dune.bytes)
        model.perform(.appearance(.reset))
        model.perform(.back)
        model.perform(.openPage(.appearance))
        #expect(model.appearance.preferences == .classic && model.appearancePreviewMode == mode)
        #expect(try capture().bytes != dune.bytes)
    }

    @Test(arguments: AppearancePreviewMode.allCases)
    func focusedResetFitsBelowTheDetailedPreview(mode: AppearancePreviewMode) async throws {
        let appearance = IslandAppearance(AppearancePreferences(palette: .dune, finish: .mist, detail: .detailed))
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        let ui = IslandUI(appearance: appearance)
        ui.notch = try #require(ApprovalDemo.realNotch.notch)
        model.perform(.appearance(.preview(mode)))
        let reset = SettingsAction.appearance(.reset)
        model.highlight(reset)

        let size = SettingsView.bodySize(notch: ui.notch, pageHeight: model.pageHeight)
        var resetFrame: CGRect?
        let view = SettingsIslandFrame(model: model, ui: ui)
            .environment(\.bellhopSnapshot, true)
            .environment(\.bellhopSnapshotContrast, true)
            .onPreferenceChange(TargetFramesKey.self) { frames in
                resetFrame = frames.first { $0.target == .settings(reset) }?.rect
            }
        let host = NSHostingView(rootView: view)
        let frame = CGRect(origin: .zero, size: CGSize(width: size.width + 2 * Metrics.ear(.expanded), height: size.height))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        host.frame = frame
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { resetFrame != nil }
        let target = try #require(resetFrame)
        #expect(model.keyFocus == reset && target.height == 34)
        #expect(target.maxY + SettingsMetrics.pageFoot <= size.height)
        ui.availableSettingsHeight = 320
        #expect(ui.settingsPageHeight(model) == 320)
        withExtendedLifetime(window) {}
    }

    @Test(arguments: ["000000", "FFFFFF", "FF00FF"])
    func extremeCustomSurfaceKeepsItsScaleHousingAndFallback(hex: String) throws {
        let stops = try #require(AppearancePreferences.GradientStops(base: hex, light: hex, shadow: hex))
        let light = try #require(AppearancePreferences.Light(rawValue: 100))
        let preferences = AppearancePreferences(palette: .custom, finish: .rim, light: light, customStops: stops)
        let housing = try #require(ApprovalDemo.realNotch.notch)
        let size = CGSize(width: 384, height: 112)
        let width = Int(size.width + 2 * Metrics.ear(.expanded))
        let camera = CGPoint(x: width / 2, y: 20)
        let side = CGPoint(x: 90, y: 65)

        func render(_ scale: CGFloat, contrast: Bool) throws -> Raster {
            let view = Color.clear
                .modifier(IslandSurface(size: size, mode: .expanded, housing: housing, preferences: preferences))
                .environment(\.bellhopSnapshot, true)
                .environment(\.bellhopSnapshotContrast, contrast)
            return try Raster(#require(Snapshot.render(view, scale: scale)))
        }

        for scale in [CGFloat(1), 2] {
            let normal = try render(scale, contrast: false)
            let fallback = try render(scale, contrast: true)
            #expect(normal.width == width * Int(scale) && normal.height == Int(size.height * scale))
            #expect(fallback.width == normal.width && fallback.height == normal.height)
            #expect(normal.color(at: camera, scale: Int(scale)) == [0, 0, 0, 255])
            #expect(fallback.color(at: side, scale: Int(scale)) == [0, 0, 0, 255])
        }

        let backing = ColorMath.luminance(ColorMath.rgb(Theme.sessionStateBackingHex))
        for phase in Phase.allCases {
            let tint = try #require(Theme.sessionStateTint(phase, preferences: preferences))
            let label = ColorMath.luminance(ColorMath.rgb(tint.label))
            let dot = ColorMath.luminance(ColorMath.rgb(tint.dot))
            #expect((label + 0.05) / (backing + 0.05) >= 4.5)
            #expect((dot + 0.05) / 0.05 >= 3)
        }
    }

    private struct Raster {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: CGImage) throws {
            width = image.width
            height = image.height
            var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try rgba.withUnsafeMutableBytes { buffer in
                let context = try #require(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                                     bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            bytes = rgba
        }

        func color(at point: CGPoint, scale: Int) -> [UInt8] {
            let offset = (Int(point.y) * scale * width + Int(point.x) * scale) * 4
            return Array(bytes[offset..<(offset + 4)])
        }

        func includes(_ hex: String, inColumns columns: Range<Int>, scale: Int) -> Bool {
            let rgb = ColorMath.rgb(hex)
            let (r, g, b) = (Int((rgb.r * 255).rounded()), Int((rgb.g * 255).rounded()), Int((rgb.b * 255).rounded()))
            return (0..<height).contains { y in
                (columns.lowerBound * scale..<columns.upperBound * scale).contains { x in
                    let i = (y * width + x) * 4
                    return abs(Int(bytes[i]) - r) <= 9 && abs(Int(bytes[i + 1]) - g) <= 9
                        && abs(Int(bytes[i + 2]) - b) <= 9 && bytes[i + 3] == 255
                }
            }
        }
    }
}

import AppKit
import QuartzCore
import Testing
@testable import Bellhop

@MainActor @Suite struct IslandRimTests {
    private let shape = NotchShape(ear: 12, bottomRadius: 22)
    private let appearance = AppearancePreferences(palette: .glacier, finish: .rim)

    @Test func animatesOnlyAnExpandedRimWithALoadedExpandedFieldAndMotionEnabled() {
        func style(_ appearance: AppearancePreferences, kind: IslandGradient.Kind = .list,
                   loaded: IslandGradient.Kind? = .list, animate: Bool = true) -> IslandRim.Style? {
            IslandRim.Style(appearance: appearance, kind: kind, loadedKind: loaded, animate: animate)
        }
        #expect(style(appearance) != nil)
        #expect(style(appearance, animate: false) == nil)
        #expect(style(appearance, loaded: nil) == nil)
        #expect(style(appearance, loaded: .peek) == nil)
        #expect(style(appearance, kind: .peek) == nil)
        #expect(style(appearance, kind: .notch) == nil)
        #expect(style(AppearancePreferences(palette: .glacier, finish: .mist)) == nil)
        #expect(style(AppearancePreferences(palette: .focus, finish: .rim)) == nil)
    }

    @Test func usesAllCustomStopsAndLightControlsTheSeamlessRibbon() throws {
        let stops = try #require(AppearancePreferences.GradientStops(base: "FF0000", light: "00FF00", shadow: "0000FF"))
        let high = try #require(AppearancePreferences.Light(rawValue: 100))
        let low = try #require(AppearancePreferences.Light(rawValue: 20))
        let strong = AppearancePreferences(palette: .custom, finish: .rim, light: high, customStops: stops)
        let dim = AppearancePreferences(palette: .custom, finish: .rim, light: low, customStops: stops)
        let brightColors = try style(strong).colors
        let dimColors = try style(dim).colors

        #expect(brightColors.first == brightColors.last)
        #expect(brightColors.allSatisfy { $0.alpha == 1 })
        let saturations = brightColors.compactMap(\.components)
        #expect(saturations.contains { Array($0.prefix(3)) == [1, 0, 0] })
        #expect(saturations.contains { Array($0.prefix(3)) == [0, 1, 0] })
        #expect(saturations.contains { Array($0.prefix(3)) == [0, 0, 1] })
        #expect(saturations.filter { $0[0] > 0 && $0[1] == 1 && $0[2] > 0 }.count == 1)
        for (bright, dimmed) in zip(brightColors, dimColors) {
            #expect(abs(bright.alpha * 0.2 - dimmed.alpha) < 0.001)
        }
    }

    @Test func sweepSurvivesRedrawResizeAndPaletteUpdatesAndStopsOnUnmount() throws {
        let view = IslandRim.RimView(frame: CGRect(x: 0, y: 0, width: 500, height: 240))
        let rim = IslandRim(style: try style(appearance), shape: shape, housingHeight: 37, scale: 2)
        view.configure(rim)
        view.layoutSubtreeIfNeeded()
        let container = try #require(view.layer?.sublayers?.first)
        let ribbon = try #require(container.sublayers?.first as? CAGradientLayer)
        let running = try #require(ribbon.animation(forKey: "sweep") as? CABasicAnimation)
        #expect(ribbon.type == .conic)
        #expect(running.duration == 14)
        #expect(running.repeatCount.isInfinite)
        #expect((running.fromValue as? Double) == 0)
        #expect((running.toValue as? Double) == -2 * .pi)
        #expect(view.hitTest(CGPoint(x: 200, y: 110)) == nil)

        let colors = try #require(ribbon.colors as? [CGColor])
        #expect(ribbon.locations?.count == colors.count)
        view.configure(rim)
        view.setFrameSize(CGSize(width: 580, height: 310))
        view.layoutSubtreeIfNeeded()
        let outline = try #require(container.mask as? CAShapeLayer)
        let resizedPath = try #require(outline.path)
        #expect(abs(resizedPath.boundingBox.maxX - (580 - outline.lineWidth / 2)) < 0.001)
        #expect(ribbon.position == CGPoint(x: 290, y: 155))
        #expect(ribbon.bounds.width == hypot(580, 310))

        let ember = AppearancePreferences(palette: .ember, finish: .rim)
        view.configure(IslandRim(style: try style(ember), shape: shape, housingHeight: 35, scale: 1))
        view.layoutSubtreeIfNeeded()
        #expect(ribbon.animation(forKey: "sweep") === running)
        #expect((ribbon.colors as? [CGColor]) != colors)

        IslandRim.dismantleNSView(view, coordinator: ())
        #expect(ribbon.animationKeys() == nil)
    }

    @Test func rimOutlineFollowsTheFieldsInterpolatedShapeWithoutRestartingTheSweep() throws {
        let size = CGSize(width: 500, height: 240)
        let request = try #require(IslandSurface.request(size: size, mode: .expanded, housing: .zero,
                                                         preferences: appearance, scale: 1, increasedContrast: false))
        var field = CachedIslandField(request: request, preferences: appearance, shape: shape,
                                      housingHeight: 0, animate: true)
        let view = IslandRim.RimView(frame: CGRect(origin: .zero, size: size))
        let style = try style(appearance)
        let container = try #require(view.layer?.sublayers?.first)
        let outline = try #require(container.mask as? CAShapeLayer)
        let ribbon = try #require(container.sublayers?.first)
        let collapsed = NotchShape(ear: 6, bottomRadius: 9)
        view.configure(IslandRim(style: style, shape: collapsed, housingHeight: 0, scale: 1))
        let sweep = try #require(ribbon.animation(forKey: "sweep"))

        for sample in [collapsed, NotchShape(ear: 9, bottomRadius: 15.5), shape] {
            field.animatableData = sample.animatableData
            view.configure(IslandRim(style: style, shape: field.shape, housingHeight: 0, scale: 1))
            view.layoutSubtreeIfNeeded()
            let path = try #require(outline.path)
            var cornerStart: CGPoint?
            path.applyWithBlock { element in
                if element.pointee.type == .addLineToPoint, cornerStart == nil {
                    cornerStart = element.pointee.points[0]
                }
            }
            let point = try #require(cornerStart)
            #expect(abs(point.x - (sample.ear + outline.lineWidth / 2)) < 0.001)
            #expect(abs(point.y - sample.bottomRadius) < 0.001)
            #expect(ribbon.animation(forKey: "sweep") === sweep)
        }
    }

    @Test func aFreshRimResumesTheSameCycleAfterRemount() throws {
        let frame = CGRect(x: 0, y: 0, width: 500, height: 240)
        let rim = IslandRim(style: try style(appearance), shape: shape, housingHeight: 37, scale: 2)
        func beginTime(_ view: IslandRim.RimView) -> CFTimeInterval? {
            view.layer?.sublayers?.first?.sublayers?.first?.animation(forKey: "sweep")?.beginTime
        }

        let first = IslandRim.RimView(frame: frame)
        first.configure(rim, clock: { 60.5 })
        #expect(beginTime(first) == 56)
        IslandRim.dismantleNSView(first, coordinator: ())

        let remounted = IslandRim.RimView(frame: frame)
        remounted.configure(rim, clock: { 65.25 })
        #expect(beginTime(remounted) == 56)
    }

    @Test(arguments: [CGFloat(0), 42]) func strokeHugsTheSidesAndBottomAndFadesBelowTheTop(housing: CGFloat) throws {
        let view = IslandRim.RimView(frame: CGRect(x: 0, y: 0, width: 500, height: 250))
        view.configure(IslandRim(style: try style(appearance), shape: shape, housingHeight: housing, scale: 2))
        view.layoutSubtreeIfNeeded()
        let mask = try #require(view.layer?.sublayers?.first?.mask as? CAShapeLayer)
        let path = try #require(mask.path)
        let stroke = path.copy(strokingWithWidth: mask.lineWidth, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
        #expect(mask.contentsScale == 2)
        #expect(mask.lineWidth < 1.5)
        #expect(stroke.contains(CGPoint(x: 13, y: 110)))
        #expect(stroke.contains(CGPoint(x: 487, y: 110)))
        #expect(stroke.contains(CGPoint(x: 250, y: 1)))
        #expect(!stroke.contains(CGPoint(x: 13, y: 1)))
        #expect(!stroke.contains(CGPoint(x: 250, y: 110)))

        let fade = try #require(view.layer?.mask as? CAGradientLayer)
        let start = 250 * (1 - fade.startPoint.y)
        let end = 250 * (1 - fade.endPoint.y)
        #expect(abs(start - max(shape.ear, housing - 4)) < 0.001)
        #expect(abs(end - start - 32) < 0.001)
        let colors = try #require(fade.colors as? [CGColor])
        #expect(colors.map(\.alpha) == [0, 0.15625, 0.5, 0.84375, 1])
    }

    private func style(_ appearance: AppearancePreferences) throws -> IslandRim.Style {
        try #require(IslandRim.Style(appearance: appearance, kind: .list, loadedKind: .list, animate: true))
    }
}

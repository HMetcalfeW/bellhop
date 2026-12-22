import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite struct IslandRimTests {
    private let shape = NotchShape(ear: 12, bottomRadius: 22)
    private let size = CGSize(width: 448, height: 156)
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

    @Test(arguments: [AppearancePreferences.Palette.ember, .glacier], [CGFloat(1), 2])
    func highlightTravelsOverStaticRimWithoutMovingTextOrLightingTheCamera(
        palette: AppearancePreferences.Palette, scale: CGFloat
    ) throws {
        let preferences = AppearancePreferences(palette: palette, finish: .rim, light: .reference, detail: .brief)
        let style = try rimStyle(preferences)
        for housing in [CGSize.zero, CGSize(width: 200, height: 37)] {
            let background = Text("Refine the navigation")
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(IslandSurface(size: CGSize(width: size.width - 2 * shape.ear, height: size.height),
                                        mode: .expanded, housing: housing, preferences: preferences))
                .environment(\.displayScale, scale)
                .environment(\.bellhopSnapshot, true)
            let still = try pixels(background, scale: scale)
            let edge = perimeter(scale: scale)
            let center = Int(size.width * scale) / 2
            var peaks = [CGPoint]()
            var lightsRightSide = false

            for phase in 0..<8 {
                let frame = try pixels(background.overlay {
                    IslandRim(style: style, shape: shape, housingHeight: housing.height)
                        .environment(\.islandRimDate, date(Double(phase)))
                }, scale: scale)
                let deltas = edge.map { point in
                    frame.difference(from: still, atX: Int(point.x), y: Int(point.y))
                }
                let peak = try #require(deltas.indices.max { deltas[$0] < deltas[$1] })
                #expect(deltas[peak] > 65, "A visible accent remains even while a crest crosses the top")
                peaks.append(edge[peak])
                lightsRightSide = lightsRightSide || zip(edge, deltas).contains { point, delta in
                    point.x > (size.width - 20) * scale && delta > 55
                }
                let top = Int(5 * scale)
                #expect(frame.rgb(center, top) == still.rgb(center, top))
                if housing != .zero { #expect(frame.rgb(center, top) == [0, 0, 0]) }
                let textX = (center - Int(75 * scale))..<(center + Int(75 * scale))
                let textY = Int(65 * scale)..<Int(91 * scale)
                #expect(textY.allSatisfy { y in textX.allSatisfy { frame.rgb($0, y) == still.rgb($0, y) } })
            }

            #expect(peaks.contains { $0.x < 20 * scale })
            #expect(peaks.contains { $0.y > (size.height - 3) * scale })
            #expect(lightsRightSide)
        }
    }

    @Test func cycleWrapIsContinuousAndAResizedOpeningUsesTheSamePhase() throws {
        let nextCycle = Motion.rimPeriod
        let initial = try rimFrame(time: 0.01, scale: 2)
        let beforeWrap = try rimFrame(time: nextCycle - 0.01, scale: 2)
        let remount = try rimFrame(time: nextCycle + 0.01, scale: 2)
        let edge = perimeter(scale: 2)
        #expect(edge.allSatisfy { initial.difference(from: beforeWrap, atX: Int($0.x), y: Int($0.y)) < 30 })
        let repeatsFrame = initial.bytes == remount.bytes
        #expect(repeatsFrame)

        let request = try #require(IslandSurface.request(size: size, mode: .expanded, housing: .zero,
                                                         preferences: appearance, scale: 1, increasedContrast: false))
        var field = CachedIslandField(request: request, preferences: appearance, shape: shape,
                                      housingHeight: 0, animate: true)
        for sample in [NotchShape(ear: 6, bottomRadius: 9), NotchShape(ear: 9, bottomRadius: 15.5), shape] {
            field.animatableData = sample.animatableData
            let resized = CGSize(width: size.width + sample.ear * 2, height: size.height + sample.bottomRadius)
            let frame = try rimFrame(time: 2, shape: field.shape, size: resized)
            let samePhase = try rimFrame(time: nextCycle + 2, shape: field.shape, size: resized)
            let ear = Int(sample.ear)
            let repeatsResizedFrame = frame.bytes == samePhase.bytes
            #expect(repeatsResizedFrame)
            #expect(frame.rgb(ear + 1, 78).contains { $0 > 10 })
            #expect(frame.rgb(ear - 1, 78) == [0, 0, 0])
            #expect(frame.rgb(Int(resized.width) - ear - 2, 78).contains { $0 > 10 })
            #expect(frame.rgb(ear + 7, 78) == [0, 0, 0])
        }
    }

    @Test func customColorsAndLightControlThePaintedRibbon() throws {
        let stops = try #require(AppearancePreferences.GradientStops(base: "FF0000", light: "00FF00", shadow: "0000FF"))
        let high = try #require(AppearancePreferences.Light(rawValue: 100))
        let low = try #require(AppearancePreferences.Light(rawValue: 20))
        let strong = AppearancePreferences(palette: .custom, finish: .rim, light: high, customStops: stops)
        let dim = AppearancePreferences(palette: .custom, finish: .rim, light: low, customStops: stops)
        let brightFrame = try rimFrame(time: 0, style: rimStyle(strong))
        let dimFrame = try rimFrame(time: 0, style: rimStyle(dim))
        let edge = perimeter(scale: 1)
        let bright = edge.map { brightFrame.rgb(Int($0.x), Int($0.y)) }
        let darker = edge.map { dimFrame.rgb(Int($0.x), Int($0.y)) }
        for channel in 0..<3 {
            let otherChannels = (0..<3).filter { $0 != channel }
            #expect(bright.contains { color in
                otherChannels.allSatisfy { Int(color[channel]) > Int(color[$0]) + 12 }
            })
        }
        let brightGreen = try #require(bright.map { $0[1] }.max())
        let dimGreen = try #require(darker.map { $0[1] }.max())
        #expect(brightGreen > 180 && dimGreen < brightGreen / 2)
    }

    private func perimeter(scale: CGFloat) -> [CGPoint] {
        let left = Int((shape.ear + 1) * scale)
        let right = Int((size.width - shape.ear - 1) * scale) - 1
        let bottom = Int((size.height - 1) * scale) - 1
        let sides = (Int(20 * scale)..<Int((size.height - shape.bottomRadius) * scale)).flatMap { y in
            [CGPoint(x: left, y: y), CGPoint(x: right, y: y)]
        }
        let corner = Int((shape.ear + shape.bottomRadius) * scale)
        return sides + (corner..<(Int(size.width * scale) - corner)).map { CGPoint(x: $0, y: bottom) }
    }

    private func date(_ time: Double) -> Date { Date(timeIntervalSinceReferenceDate: time) }

    private func rimStyle(_ preferences: AppearancePreferences) throws -> IslandRim.Style {
        try #require(IslandRim.Style(appearance: preferences, kind: .list, loadedKind: .list, animate: true))
    }

    private func rimFrame(time: Double, shape: NotchShape? = nil, size: CGSize? = nil, scale: CGFloat = 1,
                          style: IslandRim.Style? = nil) throws -> IslandSurfaceTests.Pixels {
        let dimensions = size ?? self.size
        let rim = IslandRim(style: try style ?? rimStyle(appearance), shape: shape ?? self.shape, housingHeight: 0)
        return try pixels(Color.black.overlay { rim }.frame(width: dimensions.width, height: dimensions.height)
            .environment(\.islandRimDate, date(time)), scale: scale)
    }

    private func pixels(_ view: some View, scale: CGFloat) throws -> IslandSurfaceTests.Pixels {
        IslandSurfaceTests.Pixels(try #require(Snapshot.render(view, scale: scale)))
    }
}

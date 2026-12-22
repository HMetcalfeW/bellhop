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
            let frozenField = try #require(Snapshot.render(background, scale: scale))
            let backdrop = Image(decorative: frozenField, scale: scale).interpolation(.none)
            let still = try pixels(backdrop, scale: scale)
            let edge = perimeter(scale: scale)
            let sides = [edge.filter { $0.x < 20 * scale },
                         edge.filter { $0.y > (size.height - 3) * scale },
                         edge.filter { $0.x > (size.width - 20) * scale }]
            let center = Int(size.width * scale) / 2
            var tracks = [[(point: CGPoint, gain: Int)]](repeating: [], count: sides.count)

            for step in 0..<16 {
                let frame = try pixels(backdrop.overlay {
                    IslandRim(style: style, shape: shape, housingHeight: housing.height)
                        .environment(\.islandRimDate, date(Motion.rimPeriod * Double(step) / 16))
                }, scale: scale)
                var visibleGain = 0
                for (index, points) in sides.enumerated() {
                    let gains = points.map { ($0, frame.lumaGain(from: still, atX: Int($0.x), y: Int($0.y))) }
                    let peak = try #require(gains.max { $0.1 < $1.1 })
                    tracks[index].append(peak)
                    visibleGain = max(visibleGain, peak.1)
                }
                #expect(visibleGain > 18, "A crest brightens the visible rim even while the other crosses the top")
                let top = Int(5 * scale)
                #expect(frame.rgb(center, top) == still.rgb(center, top))
                if housing != .zero { #expect(frame.rgb(center, top) == [0, 0, 0]) }
                let textX = (center - Int(75 * scale))..<(center + Int(75 * scale))
                let textY = Int(65 * scale)..<Int(91 * scale)
                #expect(textY.allSatisfy { y in textX.allSatisfy { frame.rgb($0, y) == still.rgb($0, y) } })
            }

            // Each side tracks its own crest even if the opposing one is brighter.
            for (label, track) in zip(["left", "bottom", "right"], tracks) {
                let visible = track.filter { $0.gain > 18 }
                let peakGain = track.map { $0.gain }.max() ?? 0
                let travels = visible.contains { peak in
                    visible.contains {
                        hypot($0.point.x - peak.point.x, $0.point.y - peak.point.y) > 10 * scale
                    }
                }
                #expect(peakGain > 25, "A crest brightens the \(label) edge")
                #expect(travels, "A visible luma peak moves along the \(label) edge")
            }
        }
    }

    @Test func cycleWrapIsContinuousAcrossRemount() throws {
        let nextCycle = Motion.rimPeriod
        let initial = try rimFrame(time: 0.01, scale: 2)
        let beforeWrap = try rimFrame(time: nextCycle - 0.01, scale: 2)
        let remount = try rimFrame(time: nextCycle + 0.01, scale: 2)
        let edge = perimeter(scale: 2)
        #expect(edge.allSatisfy { initial.difference(from: beforeWrap, atX: Int($0.x), y: Int($0.y)) < 30 })
        let repeatsFrame = initial.bytes == remount.bytes
        #expect(repeatsFrame)
    }

    @Test func mountedCachedFieldFollowsTheOpeningSilhouetteAtAFixedPhase() async throws {
        for sample in [NotchShape(ear: 6, bottomRadius: 9), NotchShape(ear: 9, bottomRadius: 15.5), shape] {
            let content = CGSize(width: size.width, height: size.height + sample.bottomRadius)
            let bounds = CGSize(width: content.width + 2 * sample.ear, height: content.height)
            let request = try #require(IslandSurface.request(size: content, mode: .expanded, housing: .zero,
                                                             preferences: appearance, scale: 1, increasedContrast: false))
            _ = try #require(await IslandGradientCache.shared.image(for: request))
            func mount(animate: Bool) -> some View {
                var field = CachedIslandField(request: request, preferences: appearance, shape: shape,
                                              housingHeight: 0, animate: animate)
                field.animatableData = sample.animatableData
                return field.background(.black).environment(\.islandRimDate, date(2.5))
            }
            let staticHost = IslandSurfaceTests.MountedView(mount(animate: false), size: bounds)
            let rimHost = IslandSurfaceTests.MountedView(mount(animate: true), size: bounds)
            func pixel(_ x: CGFloat, _ y: CGFloat, in frame: IslandSurfaceTests.Pixels,
                       hostSize: CGSize) -> (x: Int, y: Int) {
                (Int(x * CGFloat(frame.width) / hostSize.width), Int(y * CGFloat(frame.height) / hostSize.height))
            }
            let fieldProbe = shape.ear + 8
            let still = try await staticHost.waitForFrame("The static field is painted at the sampled opening shape") {
                let hostSize = staticHost.host.bounds.size
                let probe = pixel(fieldProbe, hostSize.height / 2, in: $0, hostSize: hostSize)
                return $0.rgb(probe.x, probe.y).contains { $0 > 0 }
            }
            let hostSize = staticHost.host.bounds.size
            let middle = hostSize.height / 2
            let probe = pixel(fieldProbe, middle, in: still, hostSize: hostSize)
            let frame = try await rimHost.waitForFrame("The loaded field paints the rim at the fixed phase") {
                guard $0.width == still.width, $0.height == still.height,
                      rimHost.host.bounds.size == hostSize else { return false }
                return $0.rgb(probe.x, probe.y) == still.rgb(probe.x, probe.y) && $0.peakDifference(from: still) > 60
            }
            let side = pixel(sample.ear + 1, middle, in: frame, hostSize: hostSize)
            let corner = pixel(sample.ear + sample.bottomRadius / 4 + 1,
                               hostSize.height - sample.bottomRadius / 4 - 1, in: frame, hostSize: hostSize)
            let outside = pixel(sample.ear - 1, middle, in: frame, hostSize: hostSize)
            let sideGain = frame.lumaGain(from: still, atX: side.x, y: side.y)
            let cornerGain = frame.lumaGain(from: still, atX: corner.x, y: corner.y)
            let outsideChange = frame.difference(from: still, atX: outside.x, y: outside.y)
            #expect(sideGain > 18, "The rim follows the \(sample.ear)-point ear")
            #expect(cornerGain > 18, "The rim follows the \(sample.bottomRadius)-point corner")
            #expect(outsideChange == 0)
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

    private func rimFrame(time: Double, scale: CGFloat = 1,
                          style: IslandRim.Style? = nil) throws -> IslandSurfaceTests.Pixels {
        let rim = IslandRim(style: try style ?? rimStyle(appearance), shape: shape, housingHeight: 0)
        return try pixels(Color.black.overlay { rim }.frame(width: size.width, height: size.height)
            .environment(\.islandRimDate, date(time)), scale: scale)
    }

    private func pixels(_ view: some View, scale: CGFloat) throws -> IslandSurfaceTests.Pixels {
        IslandSurfaceTests.Pixels(try #require(Snapshot.render(view, scale: scale)))
    }
}

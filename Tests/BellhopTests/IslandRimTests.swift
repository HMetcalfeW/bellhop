import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite struct IslandRimTests {
    private let shape = NotchShape(ear: 12, bottomRadius: 22)
    private let size = CGSize(width: 448, height: 156)
    private let appearance = AppearancePreferences(palette: .glacier, finish: .rim)

    @Test func animatesOnlyRimWithAMatchingLoadedFieldAndMotionEnabled() {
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
        #expect(style(appearance, kind: .peek, loaded: .peek) != nil)
        #expect(style(appearance, kind: .notch, loaded: .notch) != nil)
        #expect(style(AppearancePreferences(palette: .glacier, finish: .mist)) == nil)
        #expect(style(AppearancePreferences(palette: .focus, finish: .rim)) == nil)
    }

    @Test(arguments: [AppearancePreferences.Palette.ember, .glacier, .dune], [CGFloat(1), 2])
    func highlightTravelsOverStaticRimWithoutMovingTextOrLightingTheCamera(
        palette: AppearancePreferences.Palette, scale: CGFloat
    ) throws {
        for housing in [CGSize.zero, CGSize(width: 200, height: 37)] {
            let rim = try rim(palette: palette, housing: housing)
            let backdrop = try field(palette: palette, housing: housing, scale: scale)
            let still = try pixels(backdrop, scale: scale)
            let quiet = try pixels(backdrop.overlay { rim.environment(\.islandRimFrame, .quietRail) }, scale: scale)
            let edge = railPixels(scale: scale)
            let straight = edge.filter { $0.y >= 20 * scale && $0.y < (size.height - shape.bottomRadius) * scale }
            let bottom = edge.filter {
                $0.x >= (shape.ear + shape.bottomRadius) * scale &&
                    $0.x < (size.width - shape.ear - shape.bottomRadius) * scale &&
                    $0.y >= (size.height - 4) * scale
            }
            let sides = [straight.filter { $0.x < size.width * scale / 2 }, bottom,
                         straight.filter { $0.x > size.width * scale / 2 }]
            let center = Int(size.width * scale) / 2
            let fixture = "\(palette.rawValue), \(scale)×, camera \(housing.width)×\(housing.height)"
            var tracks = [[(point: CGPoint, gain: Int)]](repeating: [], count: sides.count)

            for step in 0..<20 {
                let time = Motion.rimPeriod * Double(step) / 20
                let frame = try pixels(backdrop.overlay { rim.environment(\.islandRimDate, date(time)) }, scale: scale)
                func gain(_ point: CGPoint) -> Int { frame.lumaGain(from: quiet, atX: Int(point.x), y: Int(point.y)) }
                let visibleGain = edge.map(gain).max() ?? 0
                let sample = Comment(rawValue: "\(fixture), t=\(time)s")
                #expect(visibleGain > 18, sample)
                for (index, points) in sides.enumerated() {
                    let peak = try #require(points.map { ($0, gain($0)) }.max { $0.1 < $1.1 })
                    tracks[index].append(peak)
                }
                let top = Int(5 * scale)
                #expect(frame.rgb(center, top) == still.rgb(center, top), sample)
                if housing != .zero { #expect(frame.rgb(center, top) == [0, 0, 0], sample) }
                let textX = (center - Int(75 * scale))..<(center + Int(75 * scale))
                let textY = Int(65 * scale)..<Int(91 * scale)
                #expect(textY.allSatisfy { y in textX.allSatisfy { frame.rgb($0, y) == still.rgb($0, y) } }, sample)
            }

            for (label, track) in zip(["left", "bottom", "right"], tracks) {
                let visible = track.filter { $0.gain > 18 }
                let peakGain = track.map { $0.gain }.max() ?? 0
                let travels = visible.contains { peak in
                    visible.contains {
                        hypot($0.point.x - peak.point.x, $0.point.y - peak.point.y) > 10 * scale
                    }
                }
                #expect(peakGain > 25, "\(fixture), \(label) edge peak")
                #expect(travels, "\(fixture), \(label) edge travel")
            }
        }
    }

    @Test(arguments: [AppearancePreferences.Palette.ember, .glacier, .dune])
    func shoulderCrossingReflectsAlongTheLowerRail(palette: AppearancePreferences.Palette) throws {
        let housing = CGSize(width: 200, height: 37)
        let scale: CGFloat = 2
        let rim = try rim(palette: palette, housing: housing)
        let backdrop = try field(palette: palette, housing: housing, scale: scale)
        let quiet = try pixels(backdrop.overlay { rim.environment(\.islandRimFrame, .quietRail) }, scale: scale)
        let lower = railPixels(scale: scale).filter { $0.y >= (size.height - shape.bottomRadius) * scale }
        for time in [7.5, 8, 8.5] {
            let frame = try pixels(backdrop.overlay { rim.environment(\.islandRimDate, date(time)) }, scale: scale)
            let gain = lower.map { frame.lumaGain(from: quiet, atX: Int($0.x), y: Int($0.y)) }.max() ?? 0
            #expect(gain > 18, "\(palette.rawValue), lower reflection at t=\(time)s")
        }
    }

    private func rim(palette: AppearancePreferences.Palette, housing: CGSize) throws -> IslandRim {
        let appearance = AppearancePreferences(palette: palette, finish: .rim, light: .reference, detail: .brief)
        return IslandRim(style: try rimStyle(appearance), shape: shape, housing: housing)
    }

    private func field(palette: AppearancePreferences.Palette, housing: CGSize, scale: CGFloat) throws -> Image {
        let appearance = AppearancePreferences(palette: palette, finish: .rim, light: .reference, detail: .brief)
        let content = CGSize(width: size.width - 2 * shape.ear, height: size.height)
        let background = Text("Refine the navigation")
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(IslandSurface(size: content, mode: .expanded, housing: housing, preferences: appearance))
            .environment(\.displayScale, scale)
            .environment(\.bellhopSnapshot, true)
        let image = try #require(Snapshot.render(background, scale: scale))
        return Image(decorative: image, scale: scale).interpolation(.none)
    }

    private func railPixels(scale: CGFloat) -> [CGPoint] {
        let path = shape.path(in: CGRect(origin: .zero, size: size))
        let rail = path.strokedPath(StrokeStyle(lineWidth: 8, lineJoin: .round))
        let sideWidth = Int((shape.ear + shape.bottomRadius + 4) * scale)
        let width = Int(size.width * scale)
        let height = Int(size.height * scale)
        let lowerTurn = Int((size.height - shape.bottomRadius) * scale)
        var pixels: [CGPoint] = []
        for y in Int(3 * scale)..<height {
            let columns = y < lowerTurn ? [0..<sideWidth, (width - sideWidth)..<width] : [0..<width]
            for span in columns {
                for x in span {
                    let center = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                    if path.contains(center), rail.contains(center) { pixels.append(CGPoint(x: x, y: y)) }
                }
            }
        }
        return pixels
    }

    @Test func cycleWrapIsContinuousAcrossRemount() throws {
        let nextCycle = Motion.rimPeriod
        #expect(nextCycle == 10)
        let initial = try rimFrame(time: 0.001, scale: 2)
        let beforeWrap = try rimFrame(time: nextCycle - 0.001, scale: 2)
        let remount = try rimFrame(time: nextCycle + 0.001, scale: 2)
        let edge = perimeter(scale: 2)
        let delta = edge.map { initial.difference(from: beforeWrap, atX: Int($0.x), y: Int($0.y)) }.max()
        #expect((delta ?? 255) < 30)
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
            func mount(animate: Bool, phase: Double = 0) -> some View {
                var field = CachedIslandField(request: request, preferences: appearance, shape: shape,
                                              housing: .zero, animate: animate)
                field.animatableData = sample.animatableData
                return field.background(.black).environment(\.islandRimDate, date(phase))
            }
            let staticHost = IslandSurfaceTests.MountedView(mount(animate: false), size: bounds)
            let rimHost = IslandSurfaceTests.MountedView(mount(animate: true, phase: 2), size: bounds)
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
            let center = pixel(hostSize.width / 2, middle, in: still, hostSize: hostSize)
            let away = try await rimHost.waitForFrame("The loaded field paints the first phase") {
                $0.rgb(center.x, center.y) == still.rgb(center.x, center.y) && $0.peakDifference(from: still) > 20
            }
            rimHost.host.rootView = mount(animate: true)
            let right = hostSize.width - sample.ear
            let start = pixel(right - sample.bottomRadius, hostSize.height - sample.bottomRadius,
                              in: still, hostSize: hostSize)
            let end = pixel(right, hostSize.height, in: still, hostSize: hostSize)
            let frame = try await rimHost.waitForFrame("The rim follows the \(sample.bottomRadius)-point corner") {
                guard $0.width == still.width, $0.height == still.height,
                      rimHost.host.bounds.size == hostSize, $0.rgb(center.x, center.y) == still.rgb(center.x, center.y)
                else { return false }
                let frame = $0
                return (start.y..<end.y).contains { y in
                    (start.x..<end.x).contains { x in frame.lumaGain(from: away, atX: x, y: y) > 35 }
                }
            }
            let outside = pixel(sample.ear - 1, middle, in: frame, hostSize: hostSize)
            #expect(frame.difference(from: still, atX: outside.x, y: outside.y) == 0)
        }
    }

    @Test func customColorsAndLightControlThePaintedReflection() throws {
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
        #expect(bright.contains { Int($0[1]) > Int($0[0]) + 12 && Int($0[1]) > Int($0[2]) + 12 })
        let brightGreen = try #require(bright.map { $0[1] }.max())
        let dimGreen = try #require(darker.map { $0[1] }.max())
        #expect(brightGreen > 180 && dimGreen < brightGreen / 2)
    }

    @Test(arguments: [IslandGradient.Kind.list, .peek])
    func glintRoundsTheRightCornerAndAdvancesWithinASecond(kind: IslandGradient.Kind) throws {
        let scale: CGFloat = 2
        let bounds = CGSize(width: 448, height: kind == .peek ? 125 : 156)
        let style = try rimStyle(appearance, kind: kind)
        let corner = try rimFrame(time: 0, scale: scale, style: style, size: bounds)
        let after = try rimFrame(time: 0.8, scale: scale, style: style, size: bounds)
        let rightTurn = Int((bounds.width - shape.ear - shape.bottomRadius) * scale)
        let bottom = Int(bounds.height * scale)
        let cornerX = rightTurn..<(rightTurn + Int(shape.bottomRadius * scale))
        let cornerRows = (bottom - Int(shape.bottomRadius * scale))..<bottom
        let firstEdge = (rightTurn - 110)..<(rightTurn - 15)
        let bottomRows = (bottom - 3)..<bottom
        #expect(corner.hasPixel(x: cornerX, y: cornerRows) { $0[1] > 170 })
        #expect(!after.hasPixel(x: cornerX, y: cornerRows) { $0[1] > 170 })
        #expect(after.hasPixel(x: firstEdge, y: bottomRows) { $0[1] > 170 })
        #expect(!corner.hasPixel(x: firstEdge, y: bottomRows) { $0[1] > 170 })
    }

    @Test func collapsedGlintTradesWingsAndLeavesTheWholeHousingBlack() throws {
        let size = CGSize(width: 302, height: 37)
        let shape = NotchShape(ear: 6, bottomRadius: 9)
        let housing = CGSize(width: 200, height: 37)
        let style = try rimStyle(appearance, kind: .notch)
        let scale: CGFloat = 2
        func frame(_ phase: Double) throws -> IslandSurfaceTests.Pixels {
            try rimFrame(time: phase, scale: scale, style: style, size: size, shape: shape, housing: housing)
        }
        let left = 0..<Int((size.width - housing.width) * scale / 2)
        let right = Int((size.width + housing.width) * scale / 2)..<Int(size.width * scale)
        let rows = 0..<Int(size.height * scale)
        func peak(_ pixels: IslandSurfaceTests.Pixels, _ columns: Range<Int>) -> UInt8 {
            rows.flatMap { y in columns.map { x in pixels.rgb(x, y)[1] } }.max() ?? 0
        }
        let first = try frame(0)
        let second = try frame(5)
        #expect(peak(first, right) > peak(first, left) + 40)
        #expect(peak(second, left) > peak(second, right) + 40)
        #expect(try frame(10).bytes == first.bytes)
        for step in 0..<20 {
            let image = try frame(Double(step) / 2)
            #expect(!image.hasPixel(x: left.upperBound..<right.lowerBound, y: rows) { $0 != [0, 0, 0] })
            #expect(!image.hasPixel(x: 0..<image.width, y: 0..<1) { $0 != [0, 0, 0] })
        }
        let empty = try rimFrame(time: 0, scale: scale, style: style,
                                 size: CGSize(width: housing.width + 2 * shape.ear, height: housing.height),
                                 shape: shape, housing: housing)
        #expect(!empty.hasPixel(x: 0..<empty.width, y: 0..<empty.height) { $0 != [0, 0, 0] })
    }

    @Test func aFlatDisplayGlidesWhenPopulatedAndLaysOutNoEmptyRim() throws {
        let time = date(0)
        let ui = IslandUI()
        ui.notch = CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight)
        ui.hasNotch = false
        let shape = NotchShape(ear: Metrics.ear(.collapsed), bottomRadius: Metrics.bottomRadius(.collapsed))
        let layout = Metrics.bodySize(.collapsed, ui, [], [], now: time)
        #expect(layout.width == 0)
        #expect(IslandSurface.request(size: layout, mode: .collapsed, housing: ui.cameraHousing,
                                      preferences: appearance, scale: 2, increasedContrast: false) == nil)

        var session = AgentSession(id: "rim-flat-display", at: time)
        session.phase = .working
        let populated = Metrics.bodySize(.collapsed, ui, [session], [], now: time)
        let size = CGSize(width: populated.width + 2 * shape.ear, height: populated.height)
        let style = try rimStyle(appearance, kind: .notch)
        let first = try rimFrame(time: 0, scale: 2, style: style, size: size, shape: shape, housing: ui.cameraHousing)
        let second = try rimFrame(time: 5, scale: 2, style: style, size: size, shape: shape, housing: ui.cameraHousing)
        let middle = first.width / 2
        let rows = 0..<first.height
        let lit: ([UInt8]) -> Bool = { $0[1] > 100 }
        #expect(first.hasPixel(x: middle..<first.width, y: rows, matching: lit))
        #expect(second.hasPixel(x: 0..<middle, y: rows, matching: lit))
        #expect(first.peakDifference(from: second) > 55)
        for frame in [first, second] {
            #expect(!frame.hasPixel(x: (middle - 1)..<(middle + 1), y: rows) { $0[1] > 6 })
            #expect(!frame.hasPixel(x: 0..<frame.width, y: 0..<1) { $0 != [0, 0, 0] })
        }
    }

    private func perimeter(scale: CGFloat) -> [CGPoint] {
        let left = Int(shape.ear * scale)
        let right = Int((size.width - shape.ear) * scale) - 1
        let bottom = Int(size.height * scale) - 1
        let sides = (Int(20 * scale)..<Int((size.height - shape.bottomRadius) * scale)).flatMap { y in
            [CGPoint(x: left, y: y), CGPoint(x: right, y: y)]
        }
        let corner = Int((shape.ear + shape.bottomRadius) * scale)
        return sides + (corner..<(Int(size.width * scale) - corner)).map { CGPoint(x: $0, y: bottom) }
    }

    private func date(_ time: Double) -> Date { Date(timeIntervalSinceReferenceDate: time) }

    private func rimStyle(_ preferences: AppearancePreferences, kind: IslandGradient.Kind = .list) throws -> IslandRim.Style {
        try #require(IslandRim.Style(appearance: preferences, kind: kind, loadedKind: kind, animate: true))
    }

    private func rimFrame(time: Double, scale: CGFloat = 1,
                          style: IslandRim.Style? = nil, size: CGSize? = nil, shape: NotchShape? = nil,
                          housing: CGSize = .zero) throws -> IslandSurfaceTests.Pixels {
        let bounds = size ?? self.size
        let rim = IslandRim(style: try style ?? rimStyle(appearance), shape: shape ?? self.shape, housing: housing)
        return try pixels(Color.black.overlay { rim }.frame(width: bounds.width, height: bounds.height)
            .environment(\.islandRimDate, date(time)), scale: scale)
    }

    private func pixels(_ view: some View, scale: CGFloat) throws -> IslandSurfaceTests.Pixels {
        IslandSurfaceTests.Pixels(try #require(Snapshot.render(view, scale: scale)))
    }
}

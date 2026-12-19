import CoreGraphics
import Foundation
import Testing
@testable import Bellhop

@Suite struct IslandGradientTests {
    private typealias Request = IslandGradient.Request

    @Test(arguments: [(1.0, 560, 419), (1.25, 700, 524), (2.0, 1120, 838), (3.0, 1680, 1257)])
    func samplesAtTheDestinationScale(scale: CGFloat, width: Int, height: Int) throws {
        let request = try #require(Request(appearance: .preview, size: CGSize(width: 560, height: 419),
                                           scale: scale, kind: .list))
        let image = try #require(IslandGradient.render(request))

        #expect(request.width == 560 && request.height == 419)
        #expect(image.width == width && image.height == height)
        #expect(image.colorSpace?.name as String? == CGColorSpace.sRGB as String)
        #expect(image.bitsPerComponent == 8)
        #expect(image.bytesPerRow == width * 4)
    }

    @Test func skipsBlackModesAndRejectsInvalidOrOversizedGeometry() {
        let size = CGSize(width: 560, height: 419)
        for palette in [AppearancePreferences.Palette.classic, .focus] {
            #expect(Request(appearance: AppearancePreferences(palette: palette), size: size, scale: 2, kind: .list) == nil)
        }
        for scale: CGFloat in [0, -1, .nan, .infinity, .greatestFiniteMagnitude] {
            #expect(Request(appearance: .preview, size: size, scale: scale, kind: .list) == nil)
        }
        for size in [CGSize.zero, CGSize(width: -1, height: 100), CGSize(width: 80, height: CGFloat.nan),
                     CGSize(width: 80, height: CGFloat.infinity), CGSize(width: 2049, height: 2048),
                     CGSize(width: 4097, height: 1)] {
            #expect(Request(appearance: .preview, size: size, scale: 1, kind: .list) == nil)
        }
        #expect(Request(appearance: .preview, size: size, scale: 2, kind: .list, bottomRadius: -.infinity) == nil)
        #expect(Request(appearance: .preview, size: size, scale: 2, kind: .peek, cameraHalfWidth: -1) == nil)
    }

    @Test(arguments: [
        (AppearancePreferences.Palette.glacier, [79, 159, 248], [66, 114, 228], [42, 48, 112]),
        (.ember, [234, 125, 154], [182, 83, 153], [77, 39, 90]),
    ])
    func silkPreservesTheStudyFold(palette: AppearancePreferences.Palette, fold: [Int],
                                   glow: [Int], shadow: [Int]) throws {
        let request = try #require(Request(appearance: AppearancePreferences(palette: palette),
                                           size: CGSize(width: 560, height: 419), scale: 2, kind: .list))
        let pixels = try Pixels(request)

        expectPixel(pixels, x: 560, y: 40, [0, 0, 0])
        expectPixel(pixels, x: 827, y: 500, fold)
        expectPixel(pixels, x: 800, y: 450, glow)
        expectPixel(pixels, x: 700, y: 700, shadow)
        // The bright crest lies within a few destination pixels and tapers at both ends.
        #expect(pixels.rgb(827, 500)[1] > pixels.rgb(824, 500)[1] + 10)
        #expect(pixels.rgb(827, 500)[1] > pixels.rgb(831, 500)[1] + 10)
        #expect(pixels.rgb(827, 500)[1] > pixels.rgb(666, 620)[1] + 20)
    }

    @Test func mistFollowsShortBoundsAndRimFollowsTheCurvedEdge() throws {
        let mist = try #require(Request(appearance: AppearancePreferences(palette: .glacier, finish: .mist),
                                        size: CGSize(width: 320, height: 64), scale: 2, kind: .peek))
        let mistPixels = try Pixels(mist)
        expectPixel(mistPixels, x: 320, y: 25, [0, 0, 0])
        expectPixel(mistPixels, x: 460, y: 90, [3, 7, 11])
        expectPixel(mistPixels, x: 535, y: 100, [6, 17, 24])
        expectPixel(mistPixels, x: 630, y: 120, [24, 68, 96])
        for x in 530..<540 {
            #expect(abs(mistPixels.rgb(x, 100)[1] - mistPixels.rgb(x + 1, 100)[1]) <= 2)
        }

        let rim = try #require(Request(appearance: AppearancePreferences(palette: .glacier, finish: .rim),
                                       size: CGSize(width: 560, height: 419), scale: 2, kind: .list))
        let rimPixels = try Pixels(rim)
        expectPixel(rimPixels, x: 800, y: 450, [7, 9, 15])
        expectPixel(rimPixels, x: 800, y: 837, [132, 255, 255])
        expectPixel(rimPixels, x: 6, y: 825, [67, 82, 180])
        expectPixel(rimPixels, x: 18, y: 827, [66, 79, 176])
    }

    @Test func notchUsesMeasuredClearanceAndRadius() throws {
        let appearance = AppearancePreferences(palette: .glacier, finish: .rim)
        let size = CGSize(width: 200, height: 31)
        let study = try #require(Request(appearance: appearance, size: size, scale: 2, kind: .notch))
        let largerCamera = try #require(Request(appearance: appearance, size: size, scale: 2, kind: .notch,
                                                cameraHalfWidth: 80))
        let square = try #require(Request(appearance: appearance, size: size, scale: 2, kind: .notch, bottomRadius: 0))
        let studyPixels = try Pixels(study)

        expectPixel(studyPixels, x: 200, y: 31, [0, 0, 0])
        expectPixel(studyPixels, x: 0, y: 31, [115, 195, 255])
        expectPixel(studyPixels, x: 12, y: 51, [40, 49, 120])
        #expect(try Pixels(largerCamera).rgb(0, 31)[2] < studyPixels.rgb(0, 31)[2])
        #expect(try Pixels(square).rgb(0, 61) != studyPixels.rgb(0, 61))
    }

    @Test func effectiveInputsKeyTheRequest() throws {
        let size = CGSize(width: 560, height: 419)
        let original = try #require(Request(appearance: .preview, size: size, scale: 2, kind: .list))
        var changed = AppearancePreferences.preview
        changed.detail = .brief
        changed.customStops = try #require(AppearancePreferences.GradientStops(base: "FFFFFF", light: "000000", shadow: "11EE33"))
        #expect(Request(appearance: changed, size: size, scale: 2, kind: .list) == original)

        changed.detail = .detailed
        #expect(Request(appearance: changed, size: size, scale: 2, kind: .list) != original)
        for appearance in [AppearancePreferences(palette: .ember), AppearancePreferences(palette: .glacier, finish: .mist),
                           AppearancePreferences(palette: .glacier, light: try #require(.init(rawValue: 20)))] {
            #expect(Request(appearance: appearance, size: size, scale: 2, kind: .list) != original)
        }
        let slightlySmaller = CGSize(width: 559.9, height: 419)
        let changedBounds = try #require(Request(appearance: .preview, size: slightlySmaller, scale: 2, kind: .list))
        #expect(changedBounds.pixelWidth == original.pixelWidth)
        #expect(changedBounds != original)
        #expect(Request(appearance: .preview, size: size, scale: 2, kind: .peek) != original)
    }

    @Test func cacheKeepsStationaryPixelsAndRendersFreshPixelsOnDisplayChange() async throws {
        let one = try makeRequest(width: 80.25, scale: 1)
        let two = try makeRequest(width: 80.25, scale: 2)
        let cache = IslandGradientCache()
        let first = try #require(await cache.image(for: one))
        let retina = try #require(await cache.image(for: two))
        let repeated = try #require(await cache.image(for: two))
        let back = try #require(await cache.image(for: one))

        #expect(first.width == 81 && retina.width == 161)
        #expect(one.width == two.width && one.height == two.height)
        #expect(retina === repeated)
        #expect(first === back)
        #expect(try Pixels(two).data == Pixels(two).data)
    }

    @Test func cacheEvictsLeastRecentlyUsedAndSkipsOversizedEntries() async throws {
        let first = try makeRequest(width: 31)
        let second = try makeRequest(width: 32)
        let third = try makeRequest(width: 33)
        let oversized = try makeRequest(width: 66)
        let budget = first.byteCount + third.byteCount
        let cache = IslandGradientCache(byteLimit: budget)
        let firstImage = try #require(await cache.image(for: first))
        let secondImage = try #require(await cache.image(for: second))
        _ = await cache.image(for: first)
        _ = await cache.image(for: third)
        #expect(await cache.retainedBytes == budget)
        #expect(await cache.image(for: first) === firstImage)
        #expect(await cache.image(for: second) !== secondImage)

        let larger = try #require(await cache.image(for: oversized))
        let repeated = try #require(await cache.image(for: oversized))
        #expect(larger !== repeated)
        #expect(await cache.retainedBytes <= budget)
    }

    @Test func dropsSupersededWorkAndDoesNotCacheFailures() async throws {
        let old = try makeRequest(width: 80)
        let current = try makeRequest(width: 81)
        let failed = try makeRequest(width: 82)
        let cache = IslandGradientCache { request in
            if request == failed { return nil }
            let image = IslandGradient.render(request)
            if request == old { withUnsafeCurrentTask { $0?.cancel() } }
            return image
        }
        let superseded = Task { await cache.image(for: old) }
        #expect(await superseded.value == nil)
        #expect(await cache.retainedBytes == 0)
        #expect(await cache.image(for: failed) == nil)
        #expect(await cache.retainedBytes == 0)
        let image = try #require(await cache.image(for: current))
        #expect(image.width == current.pixelWidth)
        #expect(await cache.image(for: current) === image)
    }

    private func makeRequest(width: CGFloat, scale: CGFloat = 1) throws -> Request {
        try #require(Request(appearance: .preview, size: CGSize(width: width, height: 64.25), scale: scale, kind: .peek))
    }

    private struct Pixels {
        let data: Data
        let stride: Int

        init(_ request: Request) throws {
            let image = try #require(IslandGradient.render(request))
            let data = try #require(image.dataProvider?.data)
            self.data = data as Data
            stride = image.bytesPerRow
        }

        func rgb(_ x: Int, _ y: Int) -> [Int] {
            let offset = y * stride + x * 4
            return data[offset..<offset + 3].map(Int.init)
        }
    }

    private func expectPixel(_ pixels: Pixels, x: Int, y: Int, _ rgb: [Int], source: SourceLocation = #_sourceLocation) {
        // Samples from renderField with one code value of tolerance for floating-point variation.
        #expect(zip(pixels.rgb(x, y), rgb).allSatisfy { abs($0 - $1) <= 1 }, sourceLocation: source)
        #expect(pixels.data[y * pixels.stride + x * 4 + 3] == 255, sourceLocation: source)
    }
}

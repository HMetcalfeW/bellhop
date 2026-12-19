import CoreGraphics
import Foundation

enum IslandGradient {
    enum Kind: Hashable, Sendable {
        case list, peek, notch
    }

    /// Geometry stays in points. A request also records the destination scale so moving to a
    /// different display can replace the image without changing layout.
    struct Request: Hashable, Sendable {
        let width: Double
        let height: Double
        let scale: CGFloat
        let pixelWidth: Int
        let pixelHeight: Int
        let kind: Kind
        fileprivate let radius: Double
        fileprivate let cameraHalfWidth: Double
        fileprivate let corridor: Double
        fileprivate let protectsText: Bool
        fileprivate let finish: AppearancePreferences.Finish
        fileprivate let strength: Double
        fileprivate let stops: [String]

        init?(appearance: AppearancePreferences, size: CGSize, scale: CGFloat, kind: Kind,
              bottomRadius: CGFloat? = nil, cameraHalfWidth: CGFloat? = nil, protectsText: Bool = false) {
            guard let stops = appearance.gradientStops else { return nil }
            let width = Double(size.width)
            let height = Double(size.height)
            let radius = Double(bottomRadius ?? (kind == .notch ? 9 : 20))
            let camera = Double(cameraHalfWidth ?? min(size.width * 0.29, 94))
            guard width.isNormal, width > 0, height.isNormal, height > 0,
                  scale.isFinite, scale > 0,
                  radius.isFinite, radius >= 0, camera.isFinite, camera >= 0 else { return nil }
            let columns = (size.width * scale).rounded(.up)
            let rows = (size.height * scale).rounded(.up)
            // Bound the bitmap and the column lookups before converting or allocating.
            guard columns >= 1, rows >= 1, columns <= 4096, rows <= 4096,
                  columns * rows <= 4_194_304 else { return nil }
            self.width = width
            self.height = height
            self.scale = scale
            self.pixelWidth = Int(columns)
            self.pixelHeight = Int(rows)
            self.kind = kind
            self.radius = min(radius, width / 2, height / 2)
            self.cameraHalfWidth = min(camera, width / 2)
            self.corridor = kind == .list && appearance.detail != .detailed ? smooth((width - 460) / 85) : 0
            self.protectsText = protectsText
            self.finish = appearance.finish
            self.strength = Double(appearance.light.rawValue) / 100
            self.stops = [stops.base, stops.light, stops.shadow]
        }

        var bytesPerRow: Int { pixelWidth * 4 }
        var byteCount: Int { bytesPerRow * pixelHeight }
    }

    static func render(_ request: Request) -> CGImage? {
        guard !Task.isCancelled, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let storage = malloc(request.byteCount) else { return nil }
        let pixels = storage.bindMemory(to: UInt8.self, capacity: request.byteCount)
        guard Field(request).draw(into: pixels),
              let provider = CGDataProvider(dataInfo: nil, data: storage, size: request.byteCount, releaseData: {
                  _, bytes, _ in free(UnsafeMutableRawPointer(mutating: bytes))
              }) else {
            free(storage)
            return nil
        }
        // The provider owns the original allocation. Core Graphics can use the sampled pixels directly.
        let format = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
        return CGImage(width: request.pixelWidth, height: request.pixelHeight,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: request.bytesPerRow,
                       space: space, bitmapInfo: format, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func smooth(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func bell(_ x: Double) -> Double {
        let t = 1 + x * x
        return 1 / (t * t)
    }

    // Interpolating before quantizing preserves the subtle transitions in dark sRGB colors.
    private static let linear = (0...256).map { ColorMath.linear(Double($0) / 255) }
    private static let labelKnee = 0.080
    private static let labelKneeSRGB = ColorMath.gamma(labelKnee) * 255

    private static func linearChannel(_ channel: Double) -> Double {
        let lo = Int(channel)
        return linear[lo] + (channel - Double(lo)) * (linear[lo + 1] - linear[lo])
    }

    private static func byte(_ channel: Double) -> UInt8 {
        UInt8(min(max(channel, 0), 255).rounded(.toNearestOrEven))
    }

    // Separable parts of the approved renderField study. Keeping the curved profiles in points
    // preserves the thin fold and rim at every destination scale.
    private struct Column {
        let u, side, cornerRun, spread, wing, crest, glare: Double
        let base, light, shadow, far, top, fan, mistBase, mistLight, mistShadow, corridor: Double

        init(x: Int, request: Request) {
            let u = (Double(x) + 0.5) / Double(request.pixelWidth)
            let side = min(u, 1 - u) * request.width
            let wing = abs(u - 0.5) * request.width - request.cameraHalfWidth
            self.u = u
            self.side = side
            cornerRun = max(0, request.radius - side)
            spread = max(0, wing) / (request.width * 0.41)
            self.wing = smooth(wing / 49)
            crest = 0.89 - 0.43 * u + 0.095 * sin(6.4 * u + 0.4)
            glare = bell((u - 0.742) / 0.152)
            base = bell((u - 0.05) / 0.56)
            light = bell((u - 0.91) / 0.49)
            shadow = bell((u - 0.39) / 0.61)
            far = bell((u - 1.02) / 0.42)
            top = bell((u - 0.02) / 0.25)
            fan = bell((u - 0.79) / 0.4)
            mistBase = bell((u - 0.51) / 0.56)
            mistLight = bell((u - 0.69) / 0.38)
            mistShadow = bell((u - 0.68) / 0.33)
            corridor = request.corridor * smooth((u - 0.54) / 0.14) * smooth((0.882 - u) / 0.1)
        }
    }

    private struct Row {
        let v, wave, arc, strand, foldScale, strandScale, warm: Double
        let base, light, shadow, far, mistBase, mistLight, mistShadow: Double
        let canopy, bloom, open, top, trend, bottom, cornerRise, taper: Double

        init(y: Int, request: Request) {
            let v = (Double(y) + 0.5) / Double(request.pixelHeight)
            let y = v * request.height
            let peek = request.kind == .peek
            self.v = v
            wave = 1.035 - 0.61 * v + 0.164 * sin(5.79 * v - 1.11)
            arc = -0.16 + 0.255 * sin(4.38 * v + 0.02)
            strand = 0.989 - 0.42 * v + 0.10 * sin(6.9 * v - 1)
            // Normal distance across the folds gives the highlight a constant width on steep slopes.
            foldScale = 1 / hypot(1 / request.width, (0.61 - 0.164 * 5.79 * cos(5.79 * v - 1.11)) / request.height)
            strandScale = 1 / hypot(1 / request.width, (0.42 - 0.69 * cos(6.9 * v - 1)) / request.height)
            warm = 0.32 + 0.68 * bell((v - 0.64) / 0.47)
            base = bell((v - 0.28) / 0.63)
            light = bell((v - 0.77) / 0.65)
            shadow = bell((v - 1.05) / 0.54)
            far = bell((v + 0.02) / 0.66)
            mistBase = 0.26 * bell((v - 0.56) / 0.42)
            mistLight = 0.35 * bell((v - 0.94) / 0.45)
            mistShadow = 0.31 * bell((v - 0.12) / 0.63)
            canopy = 0.095 * bell((v - 0.12) / 0.31)
            bloom = 0.12 * bell((v - 0.15) / 0.31)
            open = 0.265 * bell((v - 0.65) / 0.34)
            top = max(0, y - 35) / min(184, request.height * 0.82)
            trend = (peek ? 0.47 : 0.28) + (peek ? 0.53 : 0.72) * smooth(y / min(126, request.height * 0.59))
            bottom = request.height - y
            cornerRise = max(0, request.radius - bottom)
            taper = bell((v - 0.60) / 0.18)
        }
    }

    private struct Field {
        let request: Request
        let base, light, shadow: SIMD3<Double>

        init(_ request: Request) {
            self.request = request
            func rgb(_ hex: String) -> SIMD3<Double> {
                let color = ColorMath.rgb(hex)
                return SIMD3(color.r, color.g, color.b) * 255
            }
            base = rgb(request.stops[0])
            light = rgb(request.stops[1])
            shadow = rgb(request.stops[2])
        }

        func draw(into pixels: UnsafeMutablePointer<UInt8>) -> Bool {
            let columns = (0..<request.pixelWidth).map { Column(x: $0, request: request) }
            var offset = 0
            var seed: UInt32 = 58392
            for y in 0..<request.pixelHeight {
                guard !Task.isCancelled else { return false }
                let row = Row(y: y, request: request)
                for column in columns {
                    // Fixed one-level dither matches the study and keeps stationary frames identical.
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let dither = Double(seed >> 8) / 16_777_216 - 0.5
                    let color = sample(column, row, dither: dither)
                    pixels[offset] = byte(color.x)
                    pixels[offset + 1] = byte(color.y)
                    pixels[offset + 2] = byte(color.z)
                    pixels[offset + 3] = 255
                    offset += 4
                }
            }
            return !Task.isCancelled
        }

        private func sample(_ x: Column, _ y: Row, dither: Double) -> SIMD3<Double> {
            let notch = request.kind == .notch
            let rim = request.finish == .rim
            let u = x.u
            let edge = x.cornerRun > 0 && y.cornerRise > 0
                ? request.radius - hypot(x.cornerRun, y.cornerRise) : min(x.side, y.bottom)
            let fade = notch ? x.wing : smooth((x.spread * x.spread + y.top * y.top).squareRoot()) * y.trend
            var p = 0.017 + 0.28 * x.base * y.base + 0.25 * x.far * y.far + 0.058 * x.light * y.light
            var q = 0.004 + 0.27 * x.light * y.light + y.canopy * x.top
            var r = 0.025 + 0.38 * x.shadow * y.shadow + 0.18 * x.far * y.far
            var white = 0.0
            var sheen = 0.0
            switch request.finish {
            case .silk:
                (p, q, r, white, sheen) = silk(x, y, p: p, q: q, r: r)
            case .mist:
                p += y.mistBase * x.mistBase
                q += y.mistLight * x.mistLight
                r += y.mistShadow * x.mistShadow
            case .rim:
                let reach: Double = switch request.kind {
                case .list: 23
                case .peek: 16
                case .notch: 12
                }
                let halo = 0.052 + 1.68 * bell(edge / reach)
                p *= halo
                q *= halo
                r *= halo
            }
            if notch {
                p += 0.18 * (1 - u)
                q += 0.15 * u
                r += 0.12
            }
            let strength = request.strength * (0.89 + 0.21 * x.glare)
            let color = SIMD3(6.0, 6.0, 10.0) + (base * p + light * q + shadow * r + 255 * white) * strength
            let limit = (notch ? 0.022 : 0.063) + y.open * x.glare * x.corridor + 0.31 * bell(edge / 5)
            let line = (rim ? 0.94 : 0.56) * bell(edge / (rim ? 1.9 : 1.12)) * request.strength
            let reflection = (base * (1 - u) + light * u + 65) * line
            let field = (dim(color, limit: limit) + (dither + sheen) + reflection) * fade
            return request.protectsText ? protectLabels(field, edge: edge) : field
        }

        private func silk(_ x: Column, _ y: Row, p: Double, q: Double, r: Double)
            -> (Double, Double, Double, Double, Double) {
            let fold = x.u - y.wave
            let arc = x.u - y.arc
            let crest = y.v - x.crest
            let strand = x.u - y.strand
            let across = fold * y.foldScale
            let acrossStrand = strand * y.strandScale
            let pull = bell((fold + 0.01) / 0.115) * y.warm
            let lip = bell(fold > 0 ? across / 1.28 : fold / 0.061) * y.warm
            let deep = 1 - 0.79 * bell((fold - 0.11) / 0.19) - 0.45 * bell((arc + 0.071) / 0.19)
            let small = bell(arc / (arc > 0 ? 0.166 : 0.052))
            let flare = bell((crest + 0.026) / 0.078) * x.glare
            let thread = bell(strand > 0 ? acrossStrand / 1.6 : strand / 0.116)
            let fan = bell((crest - 0.255) / 0.051) * x.fan
            let base = p * deep * 0.63 + 0.32 * pull + 0.135 * small + 0.325 * flare + 0.48 * thread + 0.33 * fan
            let light = q * deep * 0.56 + 0.48 * lip + y.bloom * small + 0.13 * flare + 0.37 * thread + 0.29 * fan
            let shadow = r * deep * 0.73 + 0.26 * bell((fold + 0.135) / 0.172)
                + 0.13 * bell(crest / (crest > 0 ? 0.23 : 0.053)) * x.glare + 0.28 * bell((strand - 0.12) / 0.11)
            let white = 0.084 * bell(across / 1.48) * y.warm + 0.052 * bell(acrossStrand / 1.4)
            let highlight = y.taper * x.glare * x.corridor * request.strength
            let sheen = highlight * (32 * bell((acrossStrand + 0.37) / 0.82) + 17 * bell((across + 0.34) / 0.76))
            return (base, light, shadow, white, sheen)
        }

        private func dim(_ color: SIMD3<Double>, limit: Double) -> SIMD3<Double> {
            let peak = max(color.x, color.y, color.z)
            let rgb = color * (peak > 254 ? 254 / peak : 1)
            let luma = luminance(rgb)
            guard luma >= 0.5 * limit else { return rgb }
            return rgb * pow((1 - 0.25 * limit / luma) * limit / luma, 0.495)
        }

        private func protectLabels(_ field: SIMD3<Double>, edge: Double) -> SIMD3<Double> {
            guard max(field.x, field.y, field.z) > labelKneeSRGB, edge > 0 else { return field }
            let rgb = SIMD3(min(max(field.x, 0), 255), min(max(field.y, 0), 255), min(max(field.z, 0), 255))
            let light = luminance(rgb)
            let excess = light - labelKnee
            guard excess > 0 else { return rgb }
            // Preserve dark gradients and ease bright spill below the contrast ceiling for text
            // and hover fills. The thin reflection along the perimeter remains outside the text.
            let range = 0.044
            let target = labelKnee + range * excess / (range + excess)
            let factor = pow(target / light, 1 / 2.2)
            return rgb * (1 - (1 - factor) * smooth(edge / 8))
        }

        private func luminance(_ rgb: SIMD3<Double>) -> Double {
            0.2126 * linearChannel(rgb.x) + 0.7152 * linearChannel(rgb.y) + 0.0722 * linearChannel(rgb.z)
        }
    }
}

import SwiftUI

enum IslandRimFrame: Sendable {
    case fixed(Date)
    case quietRail
}

private struct IslandRimFrameKey: EnvironmentKey { static let defaultValue: IslandRimFrame? = nil }

extension EnvironmentValues {
    /// Visual tests can choose an exact phase or measure the resting rail by itself.
    var islandRimFrame: IslandRimFrame? {
        get { self[IslandRimFrameKey.self] }
        set { self[IslandRimFrameKey.self] = newValue }
    }

    var islandRimDate: Date? {
        get {
            if case let .fixed(date) = islandRimFrame { return date }
            return nil
        }
        set { islandRimFrame = newValue.map(IslandRimFrame.fixed) }
    }
}

struct IslandRim: View {
    struct Style {
        let kind: IslandGradient.Kind
        let light: Color
        let core: Color
        let reflection: Color
        let strength: Double

        init?(appearance: AppearancePreferences, kind: IslandGradient.Kind,
              loadedKind: IslandGradient.Kind?, animate: Bool) {
            guard animate, loadedKind == kind, appearance.finish == .rim,
                  let stops = appearance.gradientStops else { return nil }
            self.kind = kind
            strength = Double(appearance.light.rawValue) / 100
            let lit = ColorMath.rgb(stops.light)
            let base = ColorMath.rgb(stops.base)
            let shade = ColorMath.rgb(stops.shadow)
            light = Color(red: lit.r, green: lit.g, blue: lit.b)
            core = Color(red: lit.r * 0.42 + 0.58, green: lit.g * 0.42 + 0.58, blue: lit.b * 0.42 + 0.58)
            reflection = Color(red: 0.30 * lit.r + 0.34 * shade.r + 0.12 * base.r + 0.24,
                               green: 0.30 * lit.g + 0.34 * shade.g + 0.12 * base.g + 0.24,
                               blue: 0.30 * lit.b + 0.34 * shade.b + 0.12 * base.b + 0.24)
        }
    }

    let style: Style
    let shape: NotchShape
    let housing: CGSize
    @Environment(\.islandRimFrame) private var frame
    @State private var revealed = false

    var body: some View {
        artwork(visibility: frame != nil || revealed ? 1 : 0) { contour in
            switch frame {
            case let .fixed(date): outline(contour, at: date)
            case .quietRail: EmptyView()
            case nil:
                let interval = style.kind == .notch ? Motion.rimWingFrameInterval : Motion.rimFrameInterval
                TimelineView(.animation(minimumInterval: interval)) { timeline in
                    outline(contour, at: timeline.date)
                }
            }
        }
        .onAppear {
            // A cold field can arrive after the shape is visible. Ease in its moving decoration only.
            if frame == nil {
                withAnimation(.easeOut(duration: Motion.rimRevealDuration)) { revealed = true }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func artwork<Reflection: View>(visibility: Double,
                                           @ViewBuilder reflection: @escaping (Contour) -> Reflection) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let wingWidth = (size.width - 2 * shape.ear - housing.width) / 2
            if size.width > 2 * shape.ear, size.height > max(3, shape.ear),
               style.kind != .notch || wingWidth > 1 {
                let contour = Contour(shape: shape, size: size)
                let fade = shoulderFade(height: size.height).mask { wingFade(width: size.width) }
                ZStack {
                    quietRail(contour).mask { fade }.opacity(visibility)
                    // Screen the optical layer against the field and rail so it can only add light.
                    reflection(contour).mask { fade }.opacity(visibility).blendMode(.screen)
                }
            }
        }
    }

    private func quietRail(_ contour: Contour) -> some View {
        Canvas { context, _ in
            // Leave headroom for the glint on the cached field's bright edge with no bitmap rebuild.
            context.clip(to: contour.silhouette)
            let strength = style.kind == .list ? 0.2 : 0.33
            context.stroke(contour.silhouette, with: .color(.black.opacity(strength * 0.5)),
                           style: StrokeStyle(lineWidth: 8, lineJoin: .round))
            context.stroke(contour.silhouette, with: .color(.black.opacity(strength)),
                           style: StrokeStyle(lineWidth: 3.4, lineJoin: .round))
        }
    }

    private func outline(_ contour: Contour, at date: Date) -> some View {
        // An absolute phase survives cache misses, presentation remounts and size changes.
        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Motion.rimPeriod)
        let phase = elapsed / Motion.rimPeriod
        return Canvas { context, size in
            context.clip(to: contour.silhouette)
            if housing.width > 0, housing.height > 0 {
                let bounds = CGRect(origin: .zero, size: size)
                let camera = CGRect(x: (size.width - housing.width) / 2, y: 0,
                                    width: housing.width, height: housing.height)
                var visible = Path(bounds)
                visible.addRect(bounds.intersection(camera))
                context.clip(to: visible, style: FillStyle(eoFill: true))
            }
            if style.kind == .notch {
                paintWings(in: context, contour: contour, size: size, phase: phase)
            } else {
                paintGlide(in: context, contour: contour, phase: phase)
            }
        }
    }

    private func paintGlide(in context: GraphicsContext, contour: Contour, phase: Double) {
        let scale = style.kind == .peek ? 0.7 : 1.0
        let gap = 44 * scale
        let circuit = contour.length + gap
        let distance = wrap(contour.rightTurn + 5 + circuit * phase, circuit)
        let shoulder = abs(distance - contour.length - gap / 2)
        let crossing = min(shoulder, circuit - shoulder)
        let carry = 1 - smooth((crossing - 54 * scale) / (92 * scale))
        let reflection = wrap(distance - circuit * 0.46, circuit)
        // Repeat across the gap so the tail can leave one shoulder as the head enters the other.
        for offset in [-circuit, 0, circuit] {
            if let center = contour.lobe(at: reflection + offset, reach: 120 * scale) {
                stroke(in: context, contour: contour, color: style.reflection,
                       strength: (0.23 + 0.42 * carry) * center.opacity,
                       center: center.point, radius: 110 * scale, width: 2.4)
                stroke(in: context, contour: contour, color: style.reflection,
                       strength: (0.08 + 0.08 * carry) * center.opacity,
                       center: center.point, radius: 120 * scale, width: 17 * scale)
            }
        }
        for offset in [-circuit, 0, circuit] {
            paintGlint(in: context, contour: contour, distance: distance + offset, scale: scale, strength: 1)
        }
    }

    private func paintWings(in context: GraphicsContext, contour: Contour, size: CGSize, phase: Double) {
        let turn = phase * 2 * Double.pi - 0.65
        let travel = sin(turn)
        let exchange = cos(turn + 0.6)
        let cameraHalfWidth = housing.width / 2
        for wing in [1.0, -1.0] {
            let available = size.width / 2 - cameraHalfWidth
            let range = min(18, available * 0.34)
            let position = contour.rightTurn + range * (1 + travel * wing)
            let distance = wing > 0 ? position : contour.length - position
            var side = context
            let center = size.width / 2
            let start = wing > 0 ? center + cameraHalfWidth : 0
            let end = wing > 0 ? size.width : center - cameraHalfWidth
            side.clip(to: Path(CGRect(x: start, y: 0, width: end - start, height: size.height)))
            paintGlint(in: side, contour: contour, distance: distance, scale: 0.28,
                       strength: 0.54 + 0.34 * exchange * wing, direction: wing)
        }
    }

    private func paintGlint(in context: GraphicsContext, contour: Contour, distance: CGFloat,
                            scale: CGFloat, strength: Double, direction: CGFloat = 1) {
        let tail = distance - 30 * scale * direction
        if let center = contour.lobe(at: tail, reach: 109 * scale) {
            stroke(in: context, contour: contour, color: style.light, strength: 0.10 * strength * center.opacity,
                   center: center.point, radius: 109 * scale, width: 20 * scale)
            stroke(in: context, contour: contour, color: style.light, strength: 0.37 * strength * center.opacity,
                   center: center.point, radius: 85 * scale, width: 4.2)
        }
        if let center = contour.lobe(at: distance, reach: 33 * scale) {
            stroke(in: context, contour: contour, color: style.light, strength: 0.36 * strength * center.opacity,
                   center: center.point, radius: 45 * scale, width: 5 * max(scale, 0.65))
            stroke(in: context, contour: contour, color: style.core, strength: 0.96 * strength * center.opacity,
                   center: center.point, radius: 33 * scale, width: 2.6)
        }
    }

    private func stroke(in context: GraphicsContext, contour: Contour, color: Color, strength: Double,
                        center: CGPoint, radius: CGFloat, width: CGFloat) {
        let opacity = style.strength * strength
        let shading = GraphicsContext.Shading.radialGradient(
            Gradient(stops: [.init(color: color.opacity(opacity), location: 0),
                             .init(color: color.opacity(opacity * 0.65), location: 0.42),
                             .init(color: color.opacity(opacity * 0.12), location: 0.77),
                             .init(color: color.opacity(0), location: 1)]),
            center: center, startRadius: 0, endRadius: radius)
        context.stroke(contour.silhouette, with: shading, style: StrokeStyle(lineWidth: width, lineJoin: .round))
    }

    private func shoulderFade(height: CGFloat) -> some View {
        let start = min(height, max(3, shape.ear / 2))
        let level: CGFloat = switch style.kind {
        case .list: 73
        case .peek: 48
        case .notch: 17
        }
        let end = min(height, level)
        return LinearGradient(colors: [0, 0.15625, 0.5, 0.84375, 1].map { Color.white.opacity($0) },
                              startPoint: UnitPoint(x: 0.5, y: start / height),
                              endPoint: UnitPoint(x: 0.5, y: end / height))
    }

    @ViewBuilder
    private func wingFade(width: CGFloat) -> some View {
        if style.kind == .notch {
            let left = (1 - housing.width / width) / 2
            let feather = min(left, 11 / width)
            LinearGradient(stops: [.init(color: .white, location: 0),
                                   .init(color: .white, location: left - feather),
                                   .init(color: .clear, location: left),
                                   .init(color: .clear, location: 1 - left),
                                   .init(color: .white, location: 1 - left + feather),
                                   .init(color: .white, location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        } else {
            Color.white
        }
    }

    private func wrap(_ value: CGFloat, _ period: CGFloat) -> CGFloat {
        value - floor(value / period) * period
    }

    private func smooth(_ x: CGFloat) -> CGFloat {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private struct Contour {
        struct Sample {
            let point: CGPoint
            let distance: CGFloat
        }

        let silhouette: Path
        let samples: [Sample]
        let length: CGFloat
        let rightTurn: CGFloat

        init(shape: NotchShape, size: CGSize) {
            silhouette = shape.path(in: CGRect(origin: .zero, size: size))
            var samples = [Sample]()
            var distance: CGFloat = 0
            var turn: CGFloat = 0
            func append(_ point: CGPoint) {
                if let previous = samples.last?.point { distance += hypot(point.x - previous.x, point.y - previous.y) }
                samples.append(Sample(point: point, distance: distance))
            }
            // Use the exact shape for drawing. Sample only the quadratics for distance along the open U.
            silhouette.forEach { element in
                switch element {
                case let .move(to: point), let .line(to: point): append(point)
                case let .quadCurve(to: end, control: control):
                    guard let start = samples.last?.point else { return }
                    for step in 1...16 {
                        let t = CGFloat(step) / 16
                        let u = 1 - t
                        append(CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                                       y: u * u * start.y + 2 * u * t * control.y + t * t * end.y))
                    }
                    if control.y == size.height, end.x > size.width / 2 { turn = distance }
                case .curve, .closeSubpath: break
                }
            }
            self.samples = samples
            length = distance
            rightTurn = distance - turn
        }

        func point(at distanceFromRight: CGFloat) -> CGPoint {
            let distance = length - min(max(0, distanceFromRight), length)
            guard let index = samples.firstIndex(where: { $0.distance >= distance }), index > 0 else {
                return samples[0].point
            }
            let start = samples[index - 1]
            let end = samples[index]
            let fraction = (distance - start.distance) / (end.distance - start.distance)
            return CGPoint(x: start.point.x + (end.point.x - start.point.x) * fraction,
                           y: start.point.y + (end.point.y - start.point.y) * fraction)
        }

        func lobe(at distance: CGFloat, reach: CGFloat) -> (point: CGPoint, opacity: Double)? {
            let overshoot = max(-distance, distance - length, 0)
            guard overshoot < reach else { return nil }
            let fraction = 1 - overshoot / reach
            return (point(at: distance), fraction * fraction)
        }
    }
}

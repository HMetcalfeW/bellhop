import SwiftUI

private struct IslandRimDateKey: EnvironmentKey { static let defaultValue: Date? = nil }

extension EnvironmentValues {
    /// Supplies a fixed frame to visual tests of the live surface.
    var islandRimDate: Date? {
        get { self[IslandRimDateKey.self] }
        set { self[IslandRimDateKey.self] = newValue }
    }
}

struct IslandRim: View {
    struct Style {
        let gradient: Gradient

        init?(appearance: AppearancePreferences, kind: IslandGradient.Kind,
              loadedKind: IslandGradient.Kind?, animate: Bool) {
            guard animate, kind == .list, loadedKind == .list, appearance.finish == .rim,
                  let stops = appearance.gradientStops else { return nil }
            let light = Double(appearance.light.rawValue) / 100
            func tint(_ hex: String, white: Double = 0, opacity: Double) -> Color {
                let rgb = ColorMath.rgb(hex)
                return Color(red: rgb.r * (1 - white) + white, green: rgb.g * (1 - white) + white,
                             blue: rgb.b * (1 - white) + white, opacity: light * opacity)
            }
            let base = tint(stops.base, opacity: 0.12)
            let shadow = tint(stops.shadow, opacity: 0.14)
            let tail = tint(stops.light, opacity: 0.55)
            let crest = tint(stops.light, white: 0.58, opacity: 1)
            let echo = tint(stops.light, white: 0.42, opacity: 0.93)
            // The second crest stays visible while the first crosses the faded top edge.
            gradient = Gradient(stops: [
                .init(color: base, location: 0),
                .init(color: tail, location: 0.08), .init(color: crest, location: 0.12),
                .init(color: tail, location: 0.17), .init(color: shadow, location: 0.26),
                .init(color: base, location: 0.5),
                .init(color: tail, location: 0.58), .init(color: echo, location: 0.62),
                .init(color: tail, location: 0.67), .init(color: shadow, location: 0.76),
                .init(color: base, location: 1),
            ])
        }
    }

    let style: Style
    let shape: NotchShape
    let housingHeight: CGFloat
    @Environment(\.islandRimDate) private var fixedDate

    var body: some View {
        Group {
            if let fixedDate {
                outline(at: fixedDate)
            } else {
                TimelineView(.animation(minimumInterval: Motion.rimFrameInterval)) { timeline in
                    outline(at: timeline.date)
                }
            }
        }
        .mask { GeometryReader { proxy in shoulderFade(height: proxy.size.height) } }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func outline(at date: Date) -> some View {
        // An absolute phase survives cache misses, presentation remounts and size changes.
        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Motion.rimPeriod)
        let angle = Angle.degrees(360 * elapsed / Motion.rimPeriod)
        return Canvas { context, size in
            guard size.width > 2 * shape.ear, size.height > 0 else { return }
            let path = shape.path(in: CGRect(origin: .zero, size: size))
            let ribbon = GraphicsContext.Shading.conicGradient(
                style.gradient, center: CGPoint(x: size.width / 2, y: size.height / 2), angle: angle)
            context.clip(to: path)
            context.opacity = 0.14
            context.stroke(path, with: ribbon, style: StrokeStyle(lineWidth: 9, lineJoin: .round))
            context.opacity = 0.18
            context.stroke(path, with: ribbon, style: StrokeStyle(lineWidth: 6, lineJoin: .round))
            context.opacity = 1
            // Only the inner half of the stroke shows along the silhouette.
            context.stroke(path, with: ribbon, style: StrokeStyle(lineWidth: 4, lineJoin: .round))
        }
    }

    private func shoulderFade(height: CGFloat) -> some View {
        let height = max(1, height)
        let start = min(height, max(shape.ear, housingHeight - 4))
        let end = min(height, start + 32)
        return LinearGradient(colors: [0, 0.15625, 0.5, 0.84375, 1].map { Color.white.opacity($0) },
                              startPoint: UnitPoint(x: 0.5, y: start / height),
                              endPoint: UnitPoint(x: 0.5, y: end / height))
    }
}

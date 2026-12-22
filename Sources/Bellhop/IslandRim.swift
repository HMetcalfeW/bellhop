import AppKit
import QuartzCore
import SwiftUI

struct IslandRim: NSViewRepresentable {
    struct Style: Equatable {
        let stops: AppearancePreferences.GradientStops
        let light: CGFloat

        init?(appearance: AppearancePreferences, kind: IslandGradient.Kind,
              loadedKind: IslandGradient.Kind?, animate: Bool) {
            guard animate, kind == .list, loadedKind == .list, appearance.finish == .rim,
                  let stops = appearance.gradientStops else { return nil }
            self.stops = stops
            light = CGFloat(appearance.light.rawValue) / 100
        }

        var colors: [CGColor] {
            func tint(_ hex: String, white: CGFloat = 0) -> CGColor {
                let rgb = ColorMath.rgb(hex)
                return CGColor(srgbRed: rgb.r * (1 - white) + white,
                               green: rgb.g * (1 - white) + white,
                               blue: rgb.b * (1 - white) + white, alpha: light)
            }
            let base = tint(stops.base)
            let shadow = tint(stops.shadow)
            let highlight = tint(stops.light)
            let crest = tint(stops.light, white: 0.32)
            return [base, base, shadow, shadow, highlight, crest, highlight, base, base]
        }
    }

    let style: Style
    let shape: NotchShape
    let housingHeight: CGFloat
    let scale: CGFloat

    func makeNSView(context: Context) -> RimView { RimView() }
    func updateNSView(_ view: RimView, context: Context) { view.configure(self) }
    static func dismantleNSView(_ view: RimView, coordinator: ()) { view.stop() }

    final class RimView: NSView {
        private let masked = CALayer()
        private let ribbon = CAGradientLayer()
        private let outline = CAShapeLayer()
        private let shoulder = CAGradientLayer()
        private var config: IslandRim?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(masked)
            layer?.mask = shoulder
            masked.addSublayer(ribbon)
            masked.mask = outline

            ribbon.type = .conic
            ribbon.startPoint = CGPoint(x: 0.5, y: 0.5)
            ribbon.endPoint = CGPoint(x: 1, y: 0.5)
            ribbon.locations = [0, 0.08, 0.22, 0.32, 0.49, 0.55, 0.61, 0.83, 1]
            outline.fillColor = nil
            outline.strokeColor = CGColor(gray: 1, alpha: 1)
            outline.lineWidth = 1.35
            shoulder.colors = [0.0, 0.15625, 0.5, 0.84375, 1].map { CGColor(gray: 1, alpha: $0) }
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard let config else { return }
            let rect = CGRect(origin: .zero, size: bounds.size)
            let inset = outline.lineWidth / 2
            let inner = rect.insetBy(dx: inset, dy: inset)
            guard inner.width > config.shape.ear * 2, inner.height > 0 else {
                withoutActions { outline.path = nil }
                return
            }

            // The rotating square covers every corner at every angle. Its masks stay fixed.
            let diameter = hypot(rect.width, rect.height)
            let shape = NotchShape(ear: config.shape.ear, bottomRadius: max(0, config.shape.bottomRadius - inset))
            var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: rect.height)
            let fadeStart = min(rect.height, max(shape.ear, config.housingHeight - 4))
            let fadeEnd = min(rect.height, fadeStart + 32)
            withoutActions {
                masked.frame = rect
                outline.frame = rect
                outline.path = shape.path(in: inner).cgPath.copy(using: &flip)
                outline.contentsScale = config.scale
                ribbon.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
                ribbon.position = CGPoint(x: rect.midX, y: rect.midY)
                shoulder.frame = rect
                shoulder.startPoint = CGPoint(x: 0.5, y: 1 - fadeStart / rect.height)
                shoulder.endPoint = CGPoint(x: 0.5, y: 1 - fadeEnd / rect.height)
            }
        }

        func configure(_ updated: IslandRim, clock: () -> CFTimeInterval = CACurrentMediaTime) {
            let previous = config
            config = updated
            if previous?.style != updated.style {
                withoutActions { ribbon.colors = updated.style.colors }
            }
            if previous?.shape.ear != updated.shape.ear || previous?.shape.bottomRadius != updated.shape.bottomRadius
                || previous?.housingHeight != updated.housingHeight || previous?.scale != updated.scale {
                needsLayout = true
            }
            guard ribbon.animation(forKey: "sweep") == nil else { return }
            let animation = CABasicAnimation(keyPath: "transform.rotation.z")
            animation.fromValue = 0
            animation.toValue = -2 * Double.pi
            animation.duration = Motion.rimPeriod
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.repeatCount = .infinity
            // A cache miss can unmount the rim. A common phase keeps the sweep in step when it returns.
            let now = clock()
            let cycleStart = now - now.truncatingRemainder(dividingBy: Motion.rimPeriod)
            animation.beginTime = ribbon.convertTime(cycleStart, from: nil)
            ribbon.add(animation, forKey: "sweep")
        }

        func stop() {
            ribbon.removeAnimation(forKey: "sweep")
        }
    }
}

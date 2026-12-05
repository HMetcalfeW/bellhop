import AppKit
import QuartzCore
import SwiftUI

/// Every duration, spring, delay and slop in the island, in one place (plan 3.1).
/// No other file contains a literal timing value. Seconds unless the name says points.
enum Motion {
    // Click
    /// First commit after a click, measured and logged in the `motion` category.
    static let clickOpenBudget: TimeInterval = 0.016

    // Hover
    static let hoverAckOpacityFrom: Double = 0.8
    static let hoverAckOpacityTo: Double = 1.0
    /// Points the shape is drawn wider on each side while hovered. The hit rect does not change.
    static let hoverGrow: CGFloat = 4
    /// Points of exit hysteresis once the pointer is inside.
    static let hitHysteresis: CGFloat = 4
    static let dwell: TimeInterval = 0.12
    static let dwellSlop: CGFloat = 6
    /// A pointer this close to the screen top counts as settled.
    static let topPin: CGFloat = 2
    static let rearmOutside: TimeInterval = 0.15
    static let quickReentry: TimeInterval = 1.0

    // Open and close
    static let openResponse: Double = 0.30
    static let openDamping: Double = 0.80
    static let closeResponse: Double = 0.24
    static let closeDamping: Double = 1.0
    static let earCollapsed: CGFloat = 6
    static let earOpen: CGFloat = 12
    static let radiusCollapsed: CGFloat = 9
    static let radiusOpen: CGFloat = 22

    // Content
    static let contentInDuration: Double = 0.14
    static let contentInScale: CGFloat = 0.97
    static let contentInOffset: CGFloat = -4
    static let contentOutDuration: Double = 0.08
    static let rowStagger: Double = 0.018
    static let rowStaggerLast = 5
    static let rowFade: Double = 0.16
    static let rowHoverFade: Double = 0.12
    static let reorderDuration: Double = 0.25
    static let subagentFade: Double = 0.3
    static let breatheLow: Double = 0.5
    static let breatheHigh: Double = 1.0
    static let breathePeriod: Double = 1.6
    static let breathePhase: Double = 0.2

    // Collapse
    static let collapseExpanded: TimeInterval = 0.3
    static let collapsePeek: TimeInterval = 1.5
    static let menuExitCollapse: TimeInterval = 0.3
    static let rowClickGuard: TimeInterval = 0.25
    /// Wait after a scroll wheel event before re-reading the pointer.
    static let scrollSettle: TimeInterval = 0.1

    // Peek
    static let peekNeedsYou: TimeInterval = 6
    static let peekError: TimeInterval = 6
    static let peekDone: TimeInterval = 3
    static let peekResumeMin: TimeInterval = 1.5
    static let peekCoalesce: TimeInterval = 1

    // Quiet rule
    static let quietAge: TimeInterval = 15 * 60
    /// How often the island re-reads the clock for the quiet rule.
    static let quietCheck: TimeInterval = 30

    // Surfaces and the CPU budget (design C): Canvas only for working tiles and needs-you digits.
    static let horizonCrossfade: Double = 0.6
    static let canvasInterval: TimeInterval = 1.0 / 24
    static let digitsInterval: TimeInterval = 0.5
    static let shimmerPeriod: Double = 3.2
    static let shimmerBand: CGFloat = 120
    /// Share of a working row's width the shimmer sweeps across.
    static let shimmerSweep: CGFloat = 0.6
    static let rimBreatheLow: Double = 0.6
    static let rimBreatheHigh: Double = 1.0
    static let pulseRingScale: CGFloat = 2.3
    static let pulseRingOpacity: Double = 0.6
    static let shimmerAlpha: Double = 0.07

    // Animations built from the constants above.
    static var open: Animation { .spring(response: openResponse, dampingFraction: openDamping) }
    static var close: Animation { .spring(response: closeResponse, dampingFraction: closeDamping) }
    static var contentIn: Animation { .easeOut(duration: contentInDuration) }
    static var contentOut: Animation { .easeIn(duration: contentOutDuration) }
    static var rowHover: Animation { .easeOut(duration: rowHoverFade) }
    static var reorder: Animation { .spring(duration: reorderDuration) }

    /// A row's fade-in delay: 18 ms per row for rows 0-5; later rows arrive with row 5.
    static func staggerDelay(row: Int) -> Double {
        rowStagger * Double(max(0, min(row, rowStaggerLast)))
    }
}

// MARK: - Animation switch

private struct AnimateKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Whether decorative motion may run: false under Reduce Motion, while the window is occluded,
    /// and in snapshots. The peek fuse is information, so it ignores this.
    var bellhopAnimate: Bool {
        get { self[AnimateKey.self] }
        set { self[AnimateKey.self] = newValue }
    }
}

/// Tells the island when its window is hidden, so every animation can stop.
struct OcclusionReader: NSViewRepresentable {
    let ui: IslandUI

    func makeNSView(context: Context) -> NSView { OcclusionView(ui: ui) }
    func updateNSView(_ view: NSView, context: Context) {}

    final class OcclusionView: NSView {
        let ui: IslandUI
        init(ui: IslandUI) {
            self.ui = ui
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(changed), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            DispatchQueue.main.async { [weak self] in self?.changed() }
        }

        @objc private func changed() {
            guard let window else { return }
            let hidden = !window.occlusionState.contains(.visible)
            if ui.occluded != hidden { ui.occluded = hidden }
        }
    }
}

// MARK: - Core Animation layers
//
// Breathing dots, the pulse ring, the wing rim, the working shimmer and the peek fuse run as
// CABasicAnimations: the render server animates them, SwiftUI's `body` never re-runs. Snapshots
// (ImageRenderer cannot draw AppKit views) use the static SwiftUI twins in Marks.swift.

private func cgColor(_ hex: String, alpha: CGFloat = 1) -> CGColor {
    let c = ColorMath.rgb(hex)
    return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: alpha)
}

private func withoutActions(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}

private func repeating(_ key: String, from: Any, to: Any, duration: Double, reverses: Bool, delay: Double = 0,
                       on layer: CALayer, keyPath: String) {
    let a = CABasicAnimation(keyPath: keyPath)
    a.fromValue = from
    a.toValue = to
    a.duration = duration
    a.autoreverses = reverses
    a.repeatCount = .infinity
    a.timingFunction = CAMediaTimingFunction(name: reverses ? .easeInEaseOut : .linear)
    if delay > 0 {
        a.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        a.fillMode = .backwards
    }
    layer.add(a, forKey: key)
}

/// A flat dot that can breathe (0.5 to 1.0) and carry a ring that swells and fades.
struct SignalDot: NSViewRepresentable {
    var hex: String
    var diameter: CGFloat
    /// nil: steady. Otherwise the phase offset in seconds.
    var breatheDelay: Double?
    var ring = false
    var animating: Bool

    func makeNSView(context: Context) -> SignalDotView { SignalDotView() }
    func updateNSView(_ view: SignalDotView, context: Context) { view.configure(self) }

    final class SignalDotView: NSView {
        private let dot = CALayer()
        private let ringLayer = CALayer()
        private var config: SignalDot?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(ringLayer)
            layer?.addSublayer(dot)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            guard let c = config else { return }
            withoutActions {
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                for l in [dot, ringLayer] {
                    l.bounds = CGRect(x: 0, y: 0, width: c.diameter, height: c.diameter)
                    l.position = center
                    l.cornerRadius = c.diameter / 2
                }
            }
        }

        func configure(_ c: SignalDot) {
            let changed = config.map { $0.hex != c.hex || $0.diameter != c.diameter || $0.breatheDelay != c.breatheDelay
                || $0.ring != c.ring || $0.animating != c.animating } ?? true
            guard changed else { return }
            config = c
            withoutActions {
                dot.backgroundColor = cgColor(c.hex)
                ringLayer.borderColor = cgColor(c.hex, alpha: Motion.pulseRingOpacity)
                ringLayer.borderWidth = 1
                ringLayer.isHidden = !c.ring
            }
            needsLayout = true
            dot.removeAllAnimations()
            ringLayer.removeAllAnimations()
            guard c.animating else { return }
            if let delay = c.breatheDelay {
                repeating("breathe", from: Motion.breatheLow, to: Motion.breatheHigh, duration: Motion.breathePeriod / 2,
                          reverses: true, delay: delay, on: dot, keyPath: "opacity")
            }
            if c.ring {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 1
                scale.toValue = Motion.pulseRingScale
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1
                fade.toValue = 0
                let group = CAAnimationGroup()
                group.animations = [scale, fade]
                group.duration = Motion.breathePeriod
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ringLayer.add(group, forKey: "pulse")
            }
        }
    }
}

/// The 1.5 pt rim along the bottom of the collapsed wings. `breathing` fades it 0.6 to 1.0.
struct WingRimLayer: NSViewRepresentable {
    var tintHex: String
    var midHex: String
    var wing: CGFloat
    var breathing: Bool

    func makeNSView(context: Context) -> RimView { RimView() }
    func updateNSView(_ view: RimView, context: Context) { view.configure(self) }

    final class RimView: NSView {
        private let container = CALayer()
        private let gradient = CAGradientLayer()
        private let stroke = CAShapeLayer()
        private let fade = CAGradientLayer()
        private var config: WingRimLayer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            stroke.fillColor = nil
            stroke.strokeColor = CGColor(gray: 0, alpha: 1)
            stroke.lineWidth = WingRimLayer.lineWidth
            gradient.mask = stroke
            // y is up: opaque along the bottom, gone by 55 % of the height.
            fade.colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)]
            fade.locations = [0, 0.2, 0.55]
            fade.startPoint = CGPoint(x: 0.5, y: 0)
            fade.endPoint = CGPoint(x: 0.5, y: 1)
            container.mask = fade
            container.addSublayer(gradient)
            layer?.addSublayer(container)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            withoutActions {
                container.frame = bounds
                fade.frame = bounds
                gradient.frame = bounds
                stroke.frame = bounds
                let r = bounds.insetBy(dx: WingRimLayer.lineWidth / 2, dy: WingRimLayer.lineWidth / 2)
                let rad = Motion.radiusCollapsed
                let p = CGMutablePath()
                p.move(to: CGPoint(x: r.minX, y: r.maxY))
                p.addLine(to: CGPoint(x: r.minX, y: r.minY + rad))
                p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.minX + rad, y: r.minY), radius: rad)
                p.addLine(to: CGPoint(x: r.maxX - rad, y: r.minY))
                p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY + rad), radius: rad)
                p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
                stroke.path = p
            }
        }

        func configure(_ c: WingRimLayer) {
            config = c
            withoutActions {
                let stops = WingRimLayer.stops(wing: c.wing, width: max(bounds.width, c.wing * 2 + 8))
                gradient.colors = stops.map { cgColor($0.hex(c), alpha: CGFloat($0.alpha)) }
                gradient.locations = stops.map { NSNumber(value: $0.location) }
            }
            gradient.removeAllAnimations()
            guard c.breathing else { return }
            repeating("rim", from: Motion.rimBreatheLow, to: Motion.rimBreatheHigh, duration: Motion.breathePeriod / 2,
                      reverses: true, on: gradient, keyPath: "opacity")
        }
    }

    static let lineWidth: CGFloat = 1.5

    /// Brightest at the outer ends, gone by `wing + 4` pt in, mirrored on the right.
    struct Stop {
        var tint: Bool  // false: the mid colour
        var alpha: Double
        var location: Double
        func hex(_ c: WingRimLayer) -> String { tint ? c.tintHex : c.midHex }
    }

    static func stops(wing: CGFloat, width: CGFloat) -> [Stop] {
        let f = Double(min(0.5, (wing + 4) / max(width, 1)))
        return [
            Stop(tint: true, alpha: 0.9, location: 0),
            Stop(tint: true, alpha: 1, location: f * 0.3),
            Stop(tint: false, alpha: 0.7, location: f * 0.7),
            Stop(tint: false, alpha: 0, location: f),
            Stop(tint: false, alpha: 0, location: 1 - f),
            Stop(tint: false, alpha: 0.7, location: 1 - f * 0.7),
            Stop(tint: true, alpha: 1, location: 1 - f * 0.3),
            Stop(tint: true, alpha: 0.9, location: 1),
        ]
    }
}

/// A band of light sweeping the left 60 % of a working row.
struct ShimmerLayer: NSViewRepresentable {
    var hex: String
    var animating: Bool

    func makeNSView(context: Context) -> ShimmerView { ShimmerView() }
    func updateNSView(_ view: ShimmerView, context: Context) { view.configure(self) }

    final class ShimmerView: NSView {
        private let band = CAGradientLayer()
        private var config: ShimmerLayer?
        private var laidOutWidth: CGFloat = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            band.startPoint = CGPoint(x: 0, y: 0.5)
            band.endPoint = CGPoint(x: 1, y: 0.5)
            layer?.addSublayer(band)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            withoutActions { band.frame = CGRect(x: -Motion.shimmerBand, y: 0, width: Motion.shimmerBand, height: bounds.height) }
            if laidOutWidth != bounds.width {
                laidOutWidth = bounds.width
                restart()
            }
        }

        func configure(_ c: ShimmerLayer) {
            let colorChanged = config?.hex != c.hex
            let animChanged = config?.animating != c.animating
            config = c
            if colorChanged {
                withoutActions {
                    band.colors = [cgColor(c.hex, alpha: 0), cgColor(c.hex, alpha: Motion.shimmerAlpha), cgColor(c.hex, alpha: 0)]
                }
            }
            if animChanged { restart() }
        }

        private func restart() {
            band.removeAllAnimations()
            guard config?.animating == true, bounds.width > 0 else { return }
            repeating("shimmer", from: 0, to: bounds.width * Motion.shimmerSweep + Motion.shimmerBand,
                      duration: Motion.shimmerPeriod, reverses: false, on: band, keyPath: "transform.translation.x")
        }
    }
}

/// The peek's countdown: a 2 pt capsule of the state's gradient that shortens to nothing over
/// `duration`. Hover pauses it; leaving resumes with at least `Motion.peekResumeMin` left.
struct FuseLayer: NSViewRepresentable {
    var hexes: [String]
    var duration: TimeInterval
    var paused: Bool

    func makeNSView(context: Context) -> FuseView { FuseView() }
    func updateNSView(_ view: FuseView, context: Context) { view.configure(self) }

    final class FuseView: NSView {
        private let bar = CAGradientLayer()
        private var config: FuseLayer?
        private var scale: CGFloat = 1

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            bar.startPoint = CGPoint(x: 0, y: 0.5)
            bar.endPoint = CGPoint(x: 1, y: 0.5)
            layer?.addSublayer(bar)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            withoutActions {
                bar.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
                bar.position = CGPoint(x: bounds.midX, y: bounds.midY)
                bar.cornerRadius = bounds.height / 2
            }
        }

        func configure(_ c: FuseLayer) {
            let first = config == nil
            let wasPaused = config?.paused ?? false
            config = c
            if first {
                withoutActions { bar.colors = c.hexes.map { cgColor($0) } }
                if c.paused {
                    scale = 1
                    withoutActions { bar.transform = CATransform3DMakeScale(1, 1, 1) }
                } else {
                    run(from: 1, duration: c.duration)
                }
            } else if c.paused, !wasPaused {
                scale = bar.presentation()?.value(forKeyPath: "transform.scale.x") as? CGFloat ?? scale
                bar.removeAllAnimations()
                withoutActions { bar.transform = CATransform3DMakeScale(scale, 1, 1) }
            } else if !c.paused, wasPaused {
                run(from: scale, duration: max(Double(scale) * c.duration, Motion.peekResumeMin))
            }
        }

        private func run(from start: CGFloat, duration: Double) {
            scale = 0
            withoutActions { bar.transform = CATransform3DMakeScale(0, 1, 1) }
            let a = CABasicAnimation(keyPath: "transform.scale.x")
            a.fromValue = start
            a.toValue = 0
            a.duration = duration
            a.timingFunction = CAMediaTimingFunction(name: .linear)
            bar.add(a, forKey: "fuse")
        }
    }
}

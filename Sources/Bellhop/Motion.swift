import AppKit
import QuartzCore
import SwiftUI

/// Every duration, spring, delay and slop in the island, in one place. Seconds unless the name says points.
enum Motion {
    // Hover
    static let hoverAckOpacityFrom: Double = 0.8
    static let hoverAckOpacityTo: Double = 1.0
    /// Points the shape is drawn wider on each side while hovered. The hit rect does not change.
    static let hoverGrow: CGFloat = 4
    /// How far the collapsed island's black is drawn past each side of its layout width.
    static let notchBleed: CGFloat = 1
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
    static let closeDuration: Double = 0.30
    static let closeCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.42, y: 0),
                                             endControlPoint: UnitPoint(x: 0.24, y: 1))
    static let closeContentEnd: Double = 0.32
    static let closeCompactStart: Double = 0.67
    static let earCollapsed: CGFloat = 6
    static let earOpen: CGFloat = 12
    static let radiusCollapsed: CGFloat = 9
    static let radiusOpen: CGFloat = 22
    static let rimPeriod: TimeInterval = 10
    static let rimFrameInterval: TimeInterval = 1.0 / 30
    static let rimWingFrameInterval: TimeInterval = 1.0 / 15
    static let rimRevealDuration: TimeInterval = 0.12

    // Content
    static let contentInDuration: Double = 0.14
    static let contentInScale: CGFloat = 0.97
    static let contentInOffset: CGFloat = -4
    static let contentOutDuration: Double = 0.08
    /// How far a settings page moves as it leaves or arrives.
    static let pageShift: CGFloat = 12
    static let rowStagger: Double = 0.018
    static let rowStaggerLast = 5
    static let rowFade: Double = 0.16
    static let rowHoverFade: Double = 0.12
    static let reorderDuration: Double = 0.25
    static let subagentFade: Double = 0.3
    /// The one pulse: the collapsed needs-you or error dot, between these opacities, once per period.
    static let breatheLow: Double = 0.5
    static let breatheHigh: Double = 1.0
    static let breathePeriod: Double = 1.6

    // Collapse
    static let collapseExpanded: TimeInterval = 0.3
    static let jumpRecoveryDwell: TimeInterval = 6
    static let menuExitCollapse: TimeInterval = 0.3
    static let rowClickGuard: TimeInterval = 0.25
    /// Wait after a scroll wheel event before re-reading the pointer.
    static let scrollSettle: TimeInterval = 0.1

    // Approval card
    /// How long a request is on screen, unmoved, before its buttons are targets.
    static let approvalArm: TimeInterval = ApprovalArming.delay
    /// The buttons' opacity while the card is not armed.
    static let approvalUnarmedOpacity: Double = 0.4

    /// How long the panel stays up after closing under a menu bar item, so the close animation can finish.
    static let statusItemHideDelay: TimeInterval = closeDuration + 0.1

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

    // Animations built from the constants above.
    static var open: Animation { .spring(response: openResponse, dampingFraction: openDamping) }
    static var close: Animation { .timingCurve(closeCurve, duration: closeDuration) }
    static var closeContent: Animation { .easeOut(duration: closeDuration * closeContentEnd) }
    static var closeCompact: Animation {
        .easeOut(duration: closeDuration * (1 - closeCompactStart)).delay(closeDuration * closeCompactStart)
    }
    static var sizeSettle: Animation { .spring(response: 0.24, dampingFraction: 1) }
    static var contentIn: Animation { .easeOut(duration: contentInDuration) }
    static var contentOut: Animation { .easeIn(duration: contentOutDuration) }
    static var rowHover: Animation { .easeOut(duration: rowHoverFade) }
    static var reorder: Animation { .spring(duration: reorderDuration) }

    static func suppressIslandAnimation(_ transaction: inout Transaction, mode: IslandMode,
                                        snapshot: Bool, reduceMotion: Bool, occluded: Bool) {
        guard snapshot || reduceMotion || (occluded && mode == .collapsed) else { return }
        transaction.animation = nil
        transaction.disablesAnimations = true
    }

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
// The collapsed dot's pulse and the peek fuse run as CABasicAnimations: the render server
// animates them, SwiftUI's `body` never re-runs. Snapshots (ImageRenderer cannot draw AppKit
// views) use the static SwiftUI twins in Marks.swift.

private func cgColor(_ hex: String, alpha: CGFloat = 1) -> CGColor {
    let c = ColorMath.rgb(hex)
    return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: alpha)
}

func withoutActions(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}

/// A flat dot that can pulse (1.0 to 0.5 and back).
struct SignalDot: NSViewRepresentable {
    var hex: String
    var diameter: CGFloat
    var pulses = false
    var animating: Bool

    func makeNSView(context: Context) -> SignalDotView { SignalDotView() }
    func updateNSView(_ view: SignalDotView, context: Context) { view.configure(self) }

    final class SignalDotView: NSView {
        private let dot = CALayer()
        private var config: SignalDot?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(dot)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            guard let c = config else { return }
            withoutActions {
                dot.bounds = CGRect(x: 0, y: 0, width: c.diameter, height: c.diameter)
                dot.position = CGPoint(x: bounds.midX, y: bounds.midY)
                dot.cornerRadius = c.diameter / 2
            }
        }

        func configure(_ c: SignalDot) {
            let changed = config.map { $0.hex != c.hex || $0.diameter != c.diameter || $0.pulses != c.pulses
                || $0.animating != c.animating } ?? true
            guard changed else { return }
            config = c
            withoutActions { dot.backgroundColor = cgColor(c.hex) }
            needsLayout = true
            dot.removeAllAnimations()
            guard c.animating, c.pulses else { return }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = Motion.breatheHigh
            a.toValue = Motion.breatheLow
            a.duration = Motion.breathePeriod / 2
            a.autoreverses = true
            a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(a, forKey: "pulse")
        }
    }
}

/// The peek's countdown: a flat 2 pt capsule that shortens to nothing over
/// `duration`. Hover pauses it; leaving resumes with at least `Motion.peekResumeMin` left.
struct FuseLayer: NSViewRepresentable {
    var hex: String
    var duration: TimeInterval
    var paused: Bool

    func makeNSView(context: Context) -> FuseView { FuseView() }
    func updateNSView(_ view: FuseView, context: Context) { view.configure(self) }

    final class FuseView: NSView {
        private let bar = CALayer()
        private var config: FuseLayer?
        private var scale: CGFloat = 1

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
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
            let oldHex = config?.hex
            config = c
            if first || c.hex != oldHex { withoutActions { bar.backgroundColor = cgColor(c.hex) } }
            if first {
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

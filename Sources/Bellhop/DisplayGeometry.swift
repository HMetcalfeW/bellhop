import AppKit

/// What the island needs to know about one display, as plain values, so choosing a display and
/// placing the island on it can be tested without a real `NSScreen`.
struct DisplayInfo: Equatable {
    /// The whole display, in global coordinates.
    var frame: CGRect
    /// The display less the menu bar and the Dock.
    var visibleFrame: CGRect
    /// The camera housing's height (`safeAreaInsets.top`); 0 on a display without one.
    var safeAreaTop: CGFloat = 0
    /// The width of the menu bar to the left and right of the housing, when there is one.
    var auxiliaryLeftWidth: CGFloat?
    var auxiliaryRightWidth: CGFloat?

    var hasNotch: Bool { safeAreaTop > 0 && auxiliaryLeftWidth != nil && auxiliaryRightWidth != nil }
}

/// Where the island sits on a display, and the "notch" box its layout is built around.
struct IslandPlacement: Equatable {
    /// The box the header, peek and settings are laid out around. With no camera housing it is a
    /// zero-width box that is only a header height.
    var notch: CGSize
    var hasNotch: Bool
    /// The island's horizontal centre, in global coordinates.
    var centerX: CGFloat
    /// The island's top edge, in global coordinates.
    var top: CGFloat
}

enum DisplayGeometry {
    /// The header height on a display with no camera housing: the 28 pt controls and a margin.
    static let noNotchHeaderHeight: CGFloat = 30

    /// The display the island lives on: the one with a camera housing (the built-in display), else
    /// the first, which macOS keeps as the display that carries the menu bar. Never the display
    /// that has keyboard focus. Nil when macOS reports no display at all; the caller then keeps the
    /// geometry it has.
    static func chooseScreen(screens: [DisplayInfo]) -> Int? {
        if let notched = screens.firstIndex(where: \.hasNotch) { return notched }
        return screens.isEmpty ? nil : 0
    }

    /// The island's box and anchor on `display`. A notched display keeps the island flush with the
    /// screen's top, centred on the housing. Any other display gets a compact pill centred on the
    /// display and hung from the bottom edge of the menu bar, so no menu or status item is covered.
    static func placement(on display: DisplayInfo) -> IslandPlacement {
        if display.hasNotch, let left = display.auxiliaryLeftWidth, let right = display.auxiliaryRightWidth {
            let width = display.frame.width - left - right
            return IslandPlacement(
                notch: CGSize(width: width, height: display.safeAreaTop),
                hasNotch: true,
                centerX: display.frame.minX + left + width / 2,
                top: display.frame.maxY
            )
        }
        return IslandPlacement(
            notch: CGSize(width: 0, height: noNotchHeaderHeight),
            hasNotch: false,
            centerX: display.frame.midX,
            top: min(display.frame.maxY, display.visibleFrame.maxY)
        )
    }
}

extension Metrics {
    /// The idle pill on a display with no camera housing: wide enough to hover, quiet enough to ignore.
    static let idlePillWidth: CGFloat = 44
    /// How far the idle pill is dimmed. Hover and any live session draw it at full strength.
    static let idlePillOpacity = 0.5

    /// The collapsed pill on a display with no camera housing, sized to what it shows: the state
    /// dots, a gap, then the count. Idle, it is `idlePillWidth`.
    static func pillWidth(_ sessions: [AgentSession], quiet: Bool) -> CGFloat {
        guard !sessions.isEmpty, !quiet else { return idlePillWidth }
        let dots = CGFloat(RowText.wingDots(sessions).count)
        let dotsWidth = dots * 5 + max(dots - 1, 0) * 4
        let digits = CGFloat(RowText.wingCount(sessions).map { String($0.count).count } ?? 0)
        // 6 pt dot, 5 pt gap, then about 7.5 pt a digit at 12 pt.
        let countWidth = digits > 0 ? 6 + 5 + ceil(digits * 7.5) : 0
        let gap: CGFloat = digits > 0 && dots > 0 ? 10 : 0
        return 14 + dotsWidth + gap + countWidth + 14
    }
}

extension DisplayInfo {
    init(_ screen: NSScreen) {
        self.init(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryLeftWidth: screen.auxiliaryTopLeftArea?.width,
            auxiliaryRightWidth: screen.auxiliaryTopRightArea?.width
        )
    }
}

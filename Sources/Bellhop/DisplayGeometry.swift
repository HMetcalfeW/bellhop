import AppKit

/// What the island needs to know about one display, as plain values, so choosing a display and
/// placing the island on it can be tested without a real `NSScreen`.
struct DisplayInfo: Equatable {
    /// The whole display, in global coordinates.
    var frame: CGRect
    /// The display less the menu bar and the Dock.
    var visibleFrame: CGRect
    /// The camera housing's height (`safeAreaInsets.top`); 0 on a display without one. A notched
    /// panel that is mirrored reports none, so it counts as a display without a notch.
    var safeAreaTop: CGFloat = 0
    /// The width of the menu bar to the left and right of the housing, when there is one.
    var auxiliaryLeftWidth: CGFloat?
    var auxiliaryRightWidth: CGFloat?
    /// The system's number for the display, which tells two displays apart when one takes over the
    /// other's frame.
    var id: UInt32? = nil

    var hasNotch: Bool { safeAreaTop > 0 && auxiliaryLeftWidth != nil && auxiliaryRightWidth != nil }
}

/// How Bellhop presents itself on a display. The notch island lives in the camera housing; any
/// other display gets a menu bar item, and the panel only appears under it on a click or a peek.
enum Presentation: Equatable {
    case notch
    case statusItem
}

/// Where the island sits on a display, and the "notch" box its layout is built around.
struct IslandPlacement: Equatable {
    var presentation: Presentation
    /// The box the header, peek and settings are laid out around. With no camera housing it is a
    /// zero-width box that is only a header height.
    var notch: CGSize
    /// The island's horizontal centre, in global coordinates.
    var centerX: CGFloat
    /// The island's top edge, in global coordinates.
    var top: CGFloat

    var hasNotch: Bool { presentation == .notch }
}

enum DisplayGeometry {
    /// The header height on a display with no camera housing: the 28 pt controls and a margin.
    static let noNotchHeaderHeight: CGFloat = 30
    /// The least gap between the open island and the screen's side edges.
    static let edgeMargin: CGFloat = 8

    /// The display the island lives on: the one with a camera housing (the built-in display), else
    /// the first, which macOS keeps as the display that carries the menu bar. Never the display
    /// that has keyboard focus. Mirrored displays are one entry in `screens`. Nil when macOS
    /// reports no display at all; the caller then keeps the geometry it has.
    static func chooseScreen(screens: [DisplayInfo]) -> Int? {
        if let notched = screens.firstIndex(where: \.hasNotch) { return notched }
        return screens.isEmpty ? nil : 0
    }

    /// The island's box and anchor on `display`. A notched display keeps the island flush with the
    /// screen's top, centred on the housing. Any other display gets the status-item presentation;
    /// its placement is the fallback (centred, under the menu bar) for when the item has no frame.
    static func placement(on display: DisplayInfo) -> IslandPlacement {
        if display.hasNotch, let left = display.auxiliaryLeftWidth, let right = display.auxiliaryRightWidth {
            let width = display.frame.width - left - right
            return IslandPlacement(
                presentation: .notch,
                notch: CGSize(width: width, height: display.safeAreaTop),
                centerX: display.frame.minX + left + width / 2,
                top: display.frame.maxY
            )
        }
        return IslandPlacement(
            presentation: .statusItem,
            notch: CGSize(width: 0, height: noNotchHeaderHeight),
            centerX: display.frame.midX,
            top: min(display.frame.maxY, display.visibleFrame.maxY)
        )
    }

    /// The panel's frame under a status item whose button window is at `anchor`: the island's
    /// centre under the item, kept `edgeMargin` inside the display's sides, its top at the bottom
    /// of the menu bar (or the screen's top while the bar is hidden). Nil when no display's menu bar holds
    /// the item, for example while its window has not been placed yet.
    static func anchoredFrame(anchor: CGRect, panel: CGSize, bodyWidth: CGFloat, displays: [DisplayInfo]) -> CGRect? {
        guard !anchor.isEmpty,
              let display = displays.first(where: { $0.frame.minX <= anchor.midX && anchor.midX < $0.frame.maxX
                                                     && anchor.maxY >= $0.visibleFrame.maxY }) else { return nil }
        let half = bodyWidth / 2 + edgeMargin
        let low = display.frame.minX + half, high = display.frame.maxX - half
        let centerX = low <= high ? min(max(anchor.midX, low), high) : display.frame.midX
        let top = min(anchor.minY, display.frame.maxY)
        return CGRect(x: centerX - panel.width / 2, y: top - panel.height, width: panel.width, height: panel.height)
    }
}

extension DisplayInfo {
    init(_ screen: NSScreen) {
        self.init(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryLeftWidth: screen.auxiliaryTopLeftArea?.width,
            auxiliaryRightWidth: screen.auxiliaryTopRightArea?.width,
            id: (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        )
    }
}

import AppKit

/// One display as plain values, so island placement is testable without an `NSScreen`.
struct DisplayInfo: Equatable {
    /// The whole display, in global coordinates.
    var frame: CGRect
    /// The display less the menu bar and the Dock.
    var visibleFrame: CGRect
    /// Camera housing height, 0 without one. A mirrored notched panel reports none, so it
    /// counts as notchless.
    var safeAreaTop: CGFloat = 0
    /// The width of the menu bar to the left and right of the housing, when there is one.
    var auxiliaryLeftWidth: CGFloat?
    var auxiliaryRightWidth: CGFloat?
    /// The system's number for the display, which tells two displays apart when one takes over the
    /// other's frame.
    var id: UInt32? = nil

    var hasNotch: Bool { safeAreaTop > 0 && auxiliaryLeftWidth != nil && auxiliaryRightWidth != nil }
}

/// The notch island lives in the camera housing. Other displays get a menu bar item, and a
/// panel on click or peek.
enum Presentation: Equatable {
    case notch
    case statusItem
}

/// Where the island sits on a display, and the "notch" box its layout is built around.
struct IslandPlacement: Equatable {
    var presentation: Presentation
    /// The notch the header, peek and settings lay out around. With no camera housing it has zero width and is one
    /// header high.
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

    /// The display with a camera housing, else the first (it carries the menu bar), never the
    /// keyboard focus one. Mirrored displays are one entry. Nil: macOS reports no display, so the
    /// caller keeps its geometry.
    static func chooseScreen(screens: [DisplayInfo]) -> Int? {
        if let notched = screens.firstIndex(where: \.hasNotch) { return notched }
        return screens.isEmpty ? nil : 0
    }

    /// On a notched display, flush with the top and centred on the housing. Other displays use the
    /// status item, and this placement is the fallback for when the item has no frame.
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

    /// The panel under a status item: centred on it, `edgeMargin` inside the sides, top at
    /// the menu bar's bottom (the screen's top while it is hidden). Nil when no display's
    /// menu bar holds the item yet.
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

import AppKit

/// What the menu bar item shows: the same facts as the collapsed island, as plain values.
struct StatusItemContent: Equatable {
    /// The most urgent sessions' state dots, most urgent first. Empty when idle.
    var dots: [Phase] = []
    /// The most urgent class and how many sessions are in it. Nil when idle.
    var count: RowText.WingCount?
    var tooltip = "Bellhop"

    var isIdle: Bool { dots.isEmpty && count == nil }

    /// Idle with no sessions, or when every session is quiet (the island's own rule); otherwise the
    /// island's wing dots and count.
    static func make(_ sessions: [AgentSession], now: Date) -> StatusItemContent {
        guard !sessions.isEmpty, !RowText.isQuiet(sessions, now: now) else { return StatusItemContent() }
        let tooltip = RowText.headerRight(sessions).map { "Bellhop: \($0.text)" } ?? "Bellhop"
        return StatusItemContent(dots: RowText.wingDots(sessions), count: RowText.wingCount(sessions), tooltip: tooltip)
    }
}

/// The menu bar image for a `StatusItemContent`. Idle is a monochrome template glyph, as every menu
/// bar extra is; otherwise the dots and the count are drawn in the `Theme` state colours.
enum StatusItemImage {
    static let height: CGFloat = 18
    static let dotDiameter: CGFloat = 5
    static let dotSpacing: CGFloat = 4
    static let countDot: CGFloat = 6
    static let sidePadding: CGFloat = 4
    private static let countFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    static func make(_ content: StatusItemContent) -> NSImage {
        content.isIdle ? idle() : live(content)
    }

    private static func idle() -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let image = NSImage(systemSymbolName: "bell.fill", accessibilityDescription: "Bellhop")?
            .withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: 18, height: height))
        image.isTemplate = true
        return image
    }

    /// The width of the live image: padding, the dots, a gap, then the count dot and number.
    static func liveWidth(_ content: StatusItemContent) -> CGFloat {
        var width = 2 * sidePadding
        let dots = CGFloat(content.dots.count)
        width += dots * dotDiameter + max(dots - 1, 0) * dotSpacing
        if let count = content.count {
            if dots > 0 { width += 8 }
            width += countDot + 4 + ceil(NSAttributedString(string: "\(count.count)", attributes: [.font: countFont]).size().width)
        }
        return width
    }

    private static func live(_ content: StatusItemContent) -> NSImage {
        let size = NSSize(width: liveWidth(content), height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            var x = sidePadding
            for phase in content.dots {
                NSColor(phase.tint).setFill()
                NSBezierPath(ovalIn: NSRect(x: x, y: (height - dotDiameter) / 2, width: dotDiameter, height: dotDiameter)).fill()
                x += dotDiameter + dotSpacing
            }
            guard let count = content.count else { return true }
            if !content.dots.isEmpty { x += 8 - dotSpacing }
            NSColor(count.phase.tint).setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: (height - countDot) / 2, width: countDot, height: countDot)).fill()
            x += countDot + 4
            let text = NSAttributedString(string: "\(count.count)", attributes: [
                .font: countFont, .foregroundColor: NSColor(count.phase.tint),
            ])
            text.draw(at: NSPoint(x: x, y: (height - text.size().height) / 2))
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The menu bar item, as the controller sees it. Tests replace it with a fake so no run adds an
/// item to the real menu bar.
protocol StatusItemPresenting: AnyObject {
    /// The item's window in screen coordinates; nil while it has none.
    var anchorFrame: CGRect? { get }
    func update(_ content: StatusItemContent)
    /// Draws the item pressed while its panel is open, as the system does for a menu.
    func setHighlighted(_ on: Bool)
    /// Pops `menu` up under the item.
    func popUp(_ menu: NSMenu)
    func remove()
}

/// The real `NSStatusItem`: variable length, so it is as wide as its content and no wider.
final class StatusBarItem: NSObject, StatusItemPresenting {
    private let item: NSStatusItem
    /// Called on a click; true for a right or control click.
    private let onClick: (Bool) -> Void

    init(onClick: @escaping (Bool) -> Void) {
        self.onClick = onClick
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        item.autosaveName = "BellhopStatusItem"
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(clicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageOnly
        update(StatusItemContent())
    }

    var anchorFrame: CGRect? { item.button?.window?.frame }

    func update(_ content: StatusItemContent) {
        guard let button = item.button else { return }
        button.image = StatusItemImage.make(content)
        button.toolTip = content.tooltip
        button.setAccessibilityLabel(content.tooltip)
    }

    func setHighlighted(_ on: Bool) { item.button?.highlight(on) }

    func popUp(_ menu: NSMenu) {
        guard let button = item.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    func remove() { NSStatusBar.system.removeStatusItem(item) }

    @objc private func clicked() {
        let event = NSApp.currentEvent
        let secondary = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        onClick(secondary)
    }
}

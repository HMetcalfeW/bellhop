import AppKit

/// What the menu bar item shows: the same facts as the collapsed island, as plain values.
struct StatusItemContent: Equatable {
    /// The most urgent sessions' state dots, most urgent first. Empty when idle.
    var dots: [Phase] = []
    /// The most urgent class and how many sessions are in it. Nil when idle.
    var count: RowText.WingCount?
    var tooltip = "Bellhop"
    var signalCount = 0
    var pendingVersion: String?
    var privatePendingCount: Int?

    var isIdle: Bool { dots.isEmpty && count == nil && signalCount == 0 && privatePendingCount == nil }

    static func countsOnly(_ summary: IslandPrivacySummary) -> StatusItemContent {
        StatusItemContent(tooltip: "Bellhop, \(summary.label)", privatePendingCount: summary.pendingCount)
    }

    /// Idle with no sessions, or when every session is quiet (the island's own rule); otherwise the
    /// island's wing dots and count.
    static func make(_ sessions: [AgentSession], now: Date, localWaiting: Set<String> = [], signalCount: Int = 0,
                     pendingUpdate: UpdateOffer? = nil) -> StatusItemContent {
        var content = StatusItemContent(signalCount: signalCount, pendingVersion: pendingUpdate?.version)
        var parts: [String] = []
        if !sessions.isEmpty, !RowText.isQuiet(sessions, now: now) {
            let pending = RowText.pendingWorkerReviewIDs(in: sessions, localWaiting: localWaiting)
            let stale = Set(sessions.lazy.filter {
                $0.hasOnlyCodexWorkerPermissions && $0.possiblyStaleApproval && !localWaiting.contains($0.id)
            }.map(\.id))
            let workerReviews = pending.union(stale)
            let otherSessions = sessions.filter { !workerReviews.contains($0.id) }
            content.dots = RowText.wingDots(otherSessions)
            let availableDots = RowText.wingDotLimit - content.dots.count
            content.dots += Array(repeating: .idle, count: min(workerReviews.count, availableDots))
            content.count = RowText.wingCount(otherSessions)
            let header = RowText.headerRight(otherSessions)
            if !pending.isEmpty && header?.phase != .attention && header?.phase != .error {
                parts.append("\(pending.count) pending")
            } else if let header {
                parts.append(header.text)
            }
        }
        if signalCount > 0 { parts.append("\(signalCount) signal\(signalCount == 1 ? "" : "s")") }
        if let pendingUpdate { parts.append("Update \(pendingUpdate.version) available") }
        if !parts.isEmpty { content.tooltip = "Bellhop: " + parts.joined(separator: " · ") }
        return content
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
    private static let groupSpacing: CGFloat = 8
    private static let updateWidth: CGFloat = 14
    private static let countFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    static func make(_ content: StatusItemContent) -> NSImage {
        if let count = content.privatePendingCount { return countsOnly(count) }
        return content.isIdle ? idle(hasUpdate: content.pendingVersion != nil) : live(content)
    }

    private static func countsOnly(_ count: Int) -> NSImage {
        let eye = symbol("eye.slash")
        let width = eye?.size.width ?? 0
        let text = countText(count, color: .black)
        let size = NSSize(width: width + 4 + ceil(text.size().width), height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            if let eye {
                eye.draw(in: NSRect(x: 0, y: (height - eye.size.height) / 2, width: width, height: eye.size.height))
            }
            text.draw(at: NSPoint(x: width + 4, y: (height - text.size().height) / 2))
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func idle(hasUpdate: Bool) -> NSImage {
        let bell = symbol("bell.fill") ?? NSImage(size: NSSize(width: 18, height: height))
        guard hasUpdate, let update = symbol(UpdateOffer.symbol) else {
            bell.isTemplate = true
            return bell
        }
        let updateX = bell.size.width + 4
        let size = NSSize(width: updateX + updateWidth, height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            bell.draw(in: NSRect(x: 0, y: (height - bell.size.height) / 2,
                                 width: bell.size.width, height: bell.size.height))
            update.draw(in: updateRect(at: updateX))
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func updateRect(at x: CGFloat) -> NSRect {
        NSRect(x: x, y: (height - updateWidth) / 2, width: updateWidth, height: updateWidth)
    }

    private static func symbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    /// Width of the visible groups with spacing and side padding.
    static func liveWidth(_ content: StatusItemContent) -> CGFloat {
        let dots = CGFloat(content.dots.count)
        var width = dots * dotDiameter + max(dots - 1, 0) * dotSpacing
        if let count = content.count { width += groupWidth(count.count, following: width > 0) }
        if content.signalCount > 0 { width += groupWidth(content.signalCount, following: width > 0) }
        if content.pendingVersion != nil { width += groupSpacing + updateWidth }
        width += 2 * sidePadding
        return width
    }

    private static func groupWidth(_ count: Int, following: Bool) -> CGFloat {
        (following ? groupSpacing : 0) + countDot + 4 + ceil(countText(count).size().width)
    }

    private static func countText(_ count: Int, color: NSColor = .labelColor) -> NSAttributedString {
        NSAttributedString(string: "\(count)", attributes: [.font: countFont, .foregroundColor: color])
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
            if !content.dots.isEmpty { x -= dotSpacing }
            if let count = content.count {
                drawGroup(count.count, color: NSColor(count.phase.tint), hollow: false, at: &x)
            }
            if content.signalCount > 0 {
                drawGroup(content.signalCount, color: .secondaryLabelColor, hollow: true, at: &x)
            }
            if content.pendingVersion != nil {
                let color = NSColor.labelColor.usingColorSpace(.sRGB) ?? .labelColor
                let tint = NSImage.SymbolConfiguration(paletteColors: [color])
                let update = symbol(UpdateOffer.symbol)?.withSymbolConfiguration(tint)
                update?.isTemplate = false
                update?.draw(in: updateRect(at: x + groupSpacing))
            }
            return true
        }
        image.isTemplate = false
        // AppKit can draw the same status image under a new menu bar appearance.
        image.cacheMode = .never
        return image
    }

    private static func drawGroup(_ count: Int, color: NSColor, hollow: Bool, at x: inout CGFloat) {
        if x > sidePadding { x += groupSpacing }
        let mark = NSRect(x: x, y: (height - countDot) / 2, width: countDot, height: countDot)
        if hollow {
            color.setStroke()
            let ring = NSBezierPath(ovalIn: mark.insetBy(dx: 0.625, dy: 0.625))
            ring.lineWidth = 1.25
            ring.stroke()
        } else {
            color.setFill()
            NSBezierPath(ovalIn: mark).fill()
        }
        x += countDot + 4
        let text = countText(count, color: color)
        text.draw(at: NSPoint(x: x, y: (height - text.size().height) / 2))
        x += ceil(text.size().width)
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

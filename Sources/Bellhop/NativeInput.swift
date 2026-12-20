import AppKit
import SwiftUI

// MARK: - Clip editor keys

enum ClipAdjustment: CaseIterable, Hashable {
    case start, length, fade

    var step: TimeInterval {
        switch self {
        case .start, .length: 0.1
        case .fade: 0.01
        }
    }

    var largeStep: TimeInterval {
        self == .start ? 5 : step * 5
    }
}

enum ClipAdjustmentDirection: Int {
    case decrease = -1, increase = 1

    /// Shift-arrow moves faster through a long recording. VoiceOver owns Control-Option.
    static func largeStep(keyCode: Int, modifiers: NSEvent.ModifierFlags) -> Self? {
        guard modifiers.intersection([.command, .shift, .option, .control]) == .shift else { return nil }
        switch keyCode {
        case KeyPolicy.left: return .decrease
        case KeyPolicy.right: return .increase
        default: return nil
        }
    }
}

// Drags and text need real AppKit events. IslandPanel.sendEvent swallows left-mouse-down and
// routes it by hand, so the settings view publishes "native regions": a mouse-down inside one
// is passed to `super.sendEvent`, and AppKit then delivers the rest of the drag, or the typing,
// to the NSView underneath by itself. An NSView that returns true from `acceptsFirstMouse` does
// not have the first-mouse problem that SwiftUI gestures have on this panel.

// MARK: - Regions

/// A rectangle of the island that wants real AppKit mouse events instead of routed clicks.
struct NativeRegion: Equatable {
    enum Kind { case text, drag }

    let kind: Kind
    let rect: CGRect  // in the "island" coordinate space, like TargetFrame
    var scrollRegion: ScrollRegion? = nil

    /// The region under `p`, clipping any region tagged with a `ScrollRegion` to that viewport's rect.
    /// When regions overlap the smallest wins, so a strip inside a larger field's frame still gets its own events.
    static func hit(_ p: CGPoint, in regions: [NativeRegion],
                    scrollRegions: [ScrollRegion: CGRect] = [:]) -> NativeRegion? {
        var best: NativeRegion?
        for r in regions where r.rect.contains(p) {
            if let sr = r.scrollRegion, let viewport = scrollRegions[sr], !viewport.contains(p) {
                continue
            }
            if let b = best, b.rect.width * b.rect.height <= r.rect.width * r.rect.height { continue }
            best = r
        }
        return best
    }
}

struct NativeRegionsKey: PreferenceKey {
    static let defaultValue: [NativeRegion] = []
    static func reduce(value: inout [NativeRegion], nextValue: () -> [NativeRegion]) {
        value.append(contentsOf: nextValue())
    }
}

private struct NativeRegionModifier: ViewModifier {
    let kind: NativeRegion.Kind
    @Environment(\.bellhopScrollRegion) private var scrollRegion

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { g in
                Color.clear.preference(
                    key: NativeRegionsKey.self,
                    value: [NativeRegion(kind: kind,
                                         rect: g.frame(in: .named(IslandSpace.name)),
                                         scrollRegion: scrollRegion)]
                )
            }
        )
    }
}

extension View {
    /// Publishes this view's frame so the panel hands mouse-downs inside it to AppKit.
    func nativeRegion(_ kind: NativeRegion.Kind) -> some View {
        modifier(NativeRegionModifier(kind: kind))
    }
}

// MARK: - Drag strip

enum DragPhase: Equatable { case began, changed, ended }

/// A transparent NSView laid over SwiftUI drawing. It reports the pointer's horizontal position
/// as a fraction of its width, clamped to 0...1, so a drag that leaves the strip tracks to its end.
struct DragStrip: NSViewRepresentable {
    let onDrag: (DragPhase, CGFloat) -> Void

    /// `x` as a fraction of `width`, clamped to 0...1. A zero or negative width reads as 0.
    static func fraction(x: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0, x.isFinite else { return 0 }
        return min(max(x / width, 0), 1)
    }

    func makeNSView(context: Context) -> DragStripView {
        let v = DragStripView()
        v.onDrag = onDrag
        return v
    }

    func updateNSView(_ view: DragStripView, context: Context) {
        view.onDrag = onDrag
    }
}

final class DragStripView: NSView {
    var onDrag: (DragPhase, CGFloat) -> Void = { _, _ in }

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { report(.began, event) }
    override func mouseDragged(with event: NSEvent) { report(.changed, event) }
    override func mouseUp(with event: NSEvent) { report(.ended, event) }

    private func report(_ phase: DragPhase, _ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        onDrag(phase, DragStrip.fraction(x: x, width: bounds.width))
    }
}

// MARK: - Search field

/// The edit shortcuts an accessory app must handle itself: it has no Edit menu to route them.
enum EditShortcut: CaseIterable {
    case selectAll, copy, paste, cut, undo

    var selector: Selector {
        switch self {
        case .selectAll: #selector(NSText.selectAll(_:))
        case .copy: #selector(NSText.copy(_:))
        case .paste: #selector(NSText.paste(_:))
        case .cut: #selector(NSText.cut(_:))
        case .undo: Selector(("undo:"))
        }
    }

    private var letter: String {
        switch self {
        case .selectAll: "a"
        case .copy: "c"
        case .paste: "v"
        case .cut: "x"
        case .undo: "z"
        }
    }

    /// Command plus the letter, and nothing else (Caps Lock and the like are ignored).
    static func match(characters: String?, modifiers: NSEvent.ModifierFlags) -> EditShortcut? {
        let held = modifiers.intersection([.command, .shift, .option, .control])
        guard held == .command, let c = characters?.lowercased() else { return nil }
        return allCases.first { $0.letter == c }
    }
}

/// A borderless single-line field with no focus ring, for the picker's filter and search term.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onSubmit: () -> Void
    let onFocus: (Bool) -> Void
    var focusOnMount: (() -> Bool)?
    var accessibleName: String?
    var requestedFocus: Bool?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SearchTextField {
        let f = SearchTextField()
        f.delegate = context.coordinator
        f.onFocus = { [weak coordinator = context.coordinator] in coordinator?.parent.onFocus($0) }
        f.applyIslandStyle()
        f.stringValue = text
        if requestedFocus == true { syncFocus(f, coordinator: context.coordinator, requested: true) }
        if let focusOnMount {
            DispatchQueue.main.async { [weak f] in
                guard let f, let window = f.window, window.isKeyWindow, focusOnMount() else { return }
                window.makeFirstResponder(f)
            }
        }
        return f
    }

    func updateNSView(_ f: SearchTextField, context: Context) {
        let previousFocus = context.coordinator.parent.requestedFocus
        context.coordinator.parent = self
        if f.stringValue != text { f.stringValue = text }
        if let accessibleName { f.setAccessibilityLabel(accessibleName) }
        if let requestedFocus, previousFocus != requestedFocus {
            syncFocus(f, coordinator: context.coordinator, requested: requestedFocus)
        }
        f.textColor = SearchTextField.textColor(Theme.text1)
        f.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: SearchTextField.textColor(Theme.text3),
                .font: NSFont.systemFont(ofSize: 12),
            ]
        )
    }

    private func syncFocus(_ field: SearchTextField, coordinator: Coordinator, requested: Bool) {
        DispatchQueue.main.async { [weak field, weak coordinator] in
            guard let field, let window = field.window, window.isKeyWindow,
                  coordinator?.parent.requestedFocus == requested else { return }
            if requested, field.currentEditor() == nil {
                window.makeFirstResponder(field)
            } else if !requested, field.currentEditor() != nil {
                window.makeFirstResponder(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField
        init(_ parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ n: Notification) {
            guard let f = n.object as? NSTextField, f.stringValue != parent.text else { return }
            parent.text = f.stringValue
        }

        func controlTextDidEndEditing(_ n: Notification) {
            parent.onFocus(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.onSubmit()
            return true
        }
    }
}

final class SearchTextField: NSTextField {
    var onFocus: (Bool) -> Void = { _ in }

    /// White at a text level, lifted a step under Increase Contrast (the field is AppKit, so it
    /// reads the system setting itself).
    static func textColor(_ level: TextLevel,
                          increased: Bool = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast) -> NSColor {
        NSColor.white.withAlphaComponent(level.alpha(increased: increased))
    }

    func applyIslandStyle() {
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        isEditable = true
        isSelectable = true
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        font = .systemFont(ofSize: 12)
        textColor = Self.textColor(Theme.text1)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        guard ok else { return false }
        // The caret would otherwise be the system accent colour on the dark island.
        (currentEditor() as? NSTextView)?.insertionPointColor = .white
        onFocus(true)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard currentEditor() != nil,
              let shortcut = EditShortcut.match(
                  characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags)
        else { return super.performKeyEquivalent(with: event) }
        return NSApp.sendAction(shortcut.selector, to: nil, from: self)
    }
}

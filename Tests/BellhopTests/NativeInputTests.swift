import AppKit
import SwiftUI
import Testing
@testable import Bellhop

@Suite struct NativeRegionHitTests {
    private let field = NativeRegion(kind: .text, rect: CGRect(x: 10, y: 10, width: 100, height: 30))
    private let strip = NativeRegion(kind: .drag, rect: CGRect(x: 200, y: 10, width: 100, height: 12))

    @Test func insideHitsTheRegion() {
        #expect(NativeRegion.hit(CGPoint(x: 50, y: 20), in: [field, strip]) == field)
        #expect(NativeRegion.hit(CGPoint(x: 250, y: 15), in: [field, strip]) == strip)
    }

    @Test func edgesFollowRectContains() {
        // Top-left edges are inside; bottom-right edges are outside, as in click routing.
        #expect(NativeRegion.hit(CGPoint(x: 10, y: 10), in: [field]) == field)
        #expect(NativeRegion.hit(CGPoint(x: 110, y: 20), in: [field]) == nil)
        #expect(NativeRegion.hit(CGPoint(x: 50, y: 40), in: [field]) == nil)
        #expect(NativeRegion.hit(CGPoint(x: 109.999, y: 39.999), in: [field]) == field)
    }

    @Test func outsideAndNoRegionsAreNil() {
        #expect(NativeRegion.hit(CGPoint(x: 150, y: 20), in: [field, strip]) == nil)
        #expect(NativeRegion.hit(CGPoint(x: -5, y: -5), in: [field, strip]) == nil)
        #expect(NativeRegion.hit(CGPoint(x: 50, y: 20), in: []) == nil)
    }

    @Test func overlappingRegionsPickTheSmallest() {
        let big = NativeRegion(kind: .text, rect: CGRect(x: 0, y: 0, width: 300, height: 100))
        let small = NativeRegion(kind: .drag, rect: CGRect(x: 20, y: 20, width: 40, height: 10))
        let mid = NativeRegion(kind: .text, rect: CGRect(x: 10, y: 10, width: 100, height: 50))
        let p = CGPoint(x: 30, y: 25)
        #expect(NativeRegion.hit(p, in: [big, small, mid]) == small)
        #expect(NativeRegion.hit(p, in: [small, mid, big]) == small)
        #expect(NativeRegion.hit(p, in: [mid, big, small]) == small)
        // Outside the small one, the middle one beats the big one.
        #expect(NativeRegion.hit(CGPoint(x: 90, y: 50), in: [big, small, mid]) == mid)
    }

    @Test func publishedRegionsAccumulate() {
        var v: [NativeRegion] = [field]
        NativeRegionsKey.reduce(value: &v, nextValue: { [strip] })
        #expect(v == [field, strip])
        #expect(NativeRegionsKey.defaultValue.isEmpty)
    }
}

@Suite struct DragFractionTests {
    @Test func insideIsProportional() {
        #expect(DragStrip.fraction(x: 0, width: 200) == 0)
        #expect(DragStrip.fraction(x: 50, width: 200) == 0.25)
        #expect(DragStrip.fraction(x: 200, width: 200) == 1)
    }

    @Test func belowZeroAndBeyondTheWidthClamp() {
        #expect(DragStrip.fraction(x: -40, width: 200) == 0)
        #expect(DragStrip.fraction(x: 260, width: 200) == 1)
        #expect(DragStrip.fraction(x: .infinity, width: 200) == 0)
    }

    @Test func zeroOrNegativeWidthReadsAsZero() {
        #expect(DragStrip.fraction(x: 10, width: 0) == 0)
        #expect(DragStrip.fraction(x: 10, width: -5) == 0)
        #expect(DragStrip.fraction(x: .nan, width: 100) == 0)
    }
}

@Suite struct EditShortcutTests {
    @Test(arguments: [
        ("a", EditShortcut.selectAll), ("c", .copy), ("v", .paste), ("x", .cut), ("z", .undo),
    ])
    func commandPlusTheLetterMaps(letter: String, expected: EditShortcut) {
        #expect(EditShortcut.match(characters: letter, modifiers: .command) == expected)
        #expect(EditShortcut.match(characters: letter.uppercased(), modifiers: .command) == expected)
    }

    @Test(arguments: ["a", "c", "v", "x", "z"])
    func theSameLettersWithoutCommandDoNothing(letter: String) {
        #expect(EditShortcut.match(characters: letter, modifiers: []) == nil)
        #expect(EditShortcut.match(characters: letter, modifiers: .shift) == nil)
        #expect(EditShortcut.match(characters: letter, modifiers: .control) == nil)
        #expect(EditShortcut.match(characters: letter, modifiers: .option) == nil)
    }

    @Test func otherModifiersAlongsideCommandDoNothing() {
        #expect(EditShortcut.match(characters: "c", modifiers: [.command, .option]) == nil)
        #expect(EditShortcut.match(characters: "c", modifiers: [.command, .control]) == nil)
        #expect(EditShortcut.match(characters: "z", modifiers: [.command, .shift]) == nil)
    }

    @Test func capsLockDoesNotBlockTheShortcut() {
        #expect(EditShortcut.match(characters: "v", modifiers: [.command, .capsLock]) == .paste)
    }

    @Test func otherLettersAndMissingCharactersDoNothing() {
        #expect(EditShortcut.match(characters: "b", modifiers: .command) == nil)
        #expect(EditShortcut.match(characters: "q", modifiers: .command) == nil)
        #expect(EditShortcut.match(characters: "ac", modifiers: .command) == nil)
        #expect(EditShortcut.match(characters: "", modifiers: .command) == nil)
        #expect(EditShortcut.match(characters: nil, modifiers: .command) == nil)
    }

    @Test func eachShortcutHasItsOwnSelector() {
        let selectors = Set(EditShortcut.allCases.map { NSStringFromSelector($0.selector) })
        #expect(selectors.count == EditShortcut.allCases.count)
        #expect(NSStringFromSelector(EditShortcut.selectAll.selector) == "selectAll:")
        #expect(NSStringFromSelector(EditShortcut.undo.selector) == "undo:")
    }
}

@MainActor
@Suite struct DragStripViewTests {
    private func mouse(_ type: NSEvent.EventType, x: CGFloat, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: CGPoint(x: x, y: 5), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private func strip(width: CGFloat = 200) -> (DragStripView, NSWindow) {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 40), styleMask: .borderless,
            backing: .buffered, defer: true)
        let view = DragStripView(frame: CGRect(x: 0, y: 0, width: width, height: 12))
        window.contentView?.addSubview(view)
        return (view, window)
    }

    @Test func acceptsTheFirstMouseAndNeverMovesTheWindow() {
        let (view, _) = strip()
        #expect(view.acceptsFirstMouse(for: nil))
        #expect(!view.mouseDownCanMoveWindow)
    }

    @Test func reportsBeganChangedEndedWithClampedFractions() {
        let (view, window) = strip()
        var seen: [(DragPhase, CGFloat)] = []
        view.onDrag = { seen.append(($0, $1)) }
        view.mouseDown(with: mouse(.leftMouseDown, x: 50, in: window))
        view.mouseDragged(with: mouse(.leftMouseDragged, x: 150, in: window))
        view.mouseDragged(with: mouse(.leftMouseDragged, x: 350, in: window))  // past the strip
        view.mouseUp(with: mouse(.leftMouseUp, x: -30, in: window))            // before the strip
        #expect(seen.map(\.0) == [.began, .changed, .changed, .ended])
        #expect(seen.map(\.1) == [0.25, 0.75, 1, 0])
    }

    @Test func aZeroWidthStripReportsZero() {
        let (view, window) = strip(width: 0)
        var seen: [CGFloat] = []
        view.onDrag = { seen.append($1) }
        view.mouseDown(with: mouse(.leftMouseDown, x: 10, in: window))
        #expect(seen == [0])
    }
}

@MainActor
@Suite struct SearchFieldTests {
    private final class Box {
        var text = ""
        var submits = 0
        var focus: [Bool] = []
    }

    private func make(_ box: Box) -> (SearchField, SearchField.Coordinator, SearchTextField) {
        let field = SearchField(
            text: Binding(get: { box.text }, set: { box.text = $0 }), placeholder: "Filter",
            onSubmit: { box.submits += 1 }, onFocus: { box.focus.append($0) })
        let coordinator = field.makeCoordinator()
        // A SwiftUI context can't be built outside a hosting view, so drive the coordinator directly.
        let f = SearchTextField()
        f.delegate = coordinator
        return (field, coordinator, f)
    }

    @Test func isBorderlessBackgroundlessAndRingless() {
        let f = SearchTextField()
        f.applyIslandStyle()
        #expect(!f.isBordered)
        #expect(!f.isBezeled)
        #expect(!f.drawsBackground)
        #expect(f.focusRingType == NSFocusRingType.none)
        #expect(f.isEditable)
    }

    @Test func theRepresentableBuildsAStyledFieldWithItsPlaceholder() {
        let host = NSHostingView(rootView: SearchField(
            text: .constant("hi"), placeholder: "Filter", onSubmit: {}, onFocus: { _ in }))
        host.frame = CGRect(x: 0, y: 0, width: 200, height: 30)
        host.layoutSubtreeIfNeeded()
        func find(_ v: NSView) -> SearchTextField? {
            if let f = v as? SearchTextField { return f }
            for s in v.subviews { if let f = find(s) { return f } }
            return nil
        }
        guard let f = find(host) else { Issue.record("no SearchTextField in the hosted view"); return }
        #expect(!f.drawsBackground)
        #expect(f.focusRingType == NSFocusRingType.none)
        #expect(f.stringValue == "hi")
        #expect(f.placeholderAttributedString?.string == "Filter")
    }

    @Test func typingUpdatesTheBinding() {
        let box = Box()
        let (_, coordinator, f) = make(box)
        f.stringValue = "tin"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: f))
        #expect(box.text == "tin")
    }

    @Test func returnSubmitsAndOtherCommandsFallThrough() {
        let box = Box()
        let (_, coordinator, f) = make(box)
        let tv = NSTextView()
        #expect(coordinator.control(f, textView: tv, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(box.submits == 1)
        #expect(!coordinator.control(f, textView: tv, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(!coordinator.control(f, textView: tv, doCommandBy: #selector(NSResponder.insertTab(_:))))
        #expect(box.submits == 1)
    }

    @Test func endingEditingReportsLostFocus() {
        let box = Box()
        let (_, coordinator, f) = make(box)
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: f))
        #expect(box.focus == [false])
    }

    @Test func becomingFirstResponderReportsFocus() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 30), styleMask: .borderless,
            backing: .buffered, defer: true)
        let f = SearchTextField(frame: CGRect(x: 0, y: 0, width: 200, height: 30))
        window.contentView?.addSubview(f)
        var focus: [Bool] = []
        f.onFocus = { focus.append($0) }
        #expect(window.makeFirstResponder(f))
        #expect(focus == [true])
    }

    @Test func shortcutsAreIgnoredWhenTheFieldIsNotEditing() {
        let f = SearchTextField(frame: CGRect(x: 0, y: 0, width: 200, height: 30))
        let e = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
        #expect(f.currentEditor() == nil)
        #expect(!f.performKeyEquivalent(with: e))
    }
}

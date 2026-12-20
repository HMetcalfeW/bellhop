import AppKit
import SwiftUI
import Testing
@testable import Bellhop

/// The finder, the New Task form and the header under the settings pull's keyboard rules: a key
/// needs a panel that took key, a held key does not repeat an activation, and the three header
/// controls are separate 28 pt targets.
@MainActor @Suite(.serialized) struct MergedKeysAndHeaderTests {
    private final class Jumps { var ids: [String] = [] }

    private struct Rig {
        let c: IslandController
        let jumps = Jumps()
        var panel: IslandPanel { c.islandPanel! }

        init() {
            _ = TestEnv.support
            let dir = soundTempDir("merged-keys")
            let usage = TaskUsage(codexRoot: dir, support: dir, hook: dir.appendingPathComponent("unused-hook"))
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: usage)
            self.c = c
            let jumps = jumps
            c.runJump = { session, _ in jumps.ids.append(session.id) }
            c.scheduleClose = { _, _ in }
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            let sound = SoundSettingsStore(file: dir.appendingPathComponent("sounds.json"), legacySound: { nil })
            let library = SoundLibrary(roots: [])
            c.soundStore = sound
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: sound, library: library, output: RecordingOutput())
            c.ui.taskUsage = usage
            c.ui.newTaskModel = c.newTaskModel
            c.buildWindow()
            c.islandPanel?.ordersFront = false
            c.set(.expanded, opener: .click)
            c.wireSettings()
            c.store.ingest(envelope("SessionStart", session: "only", ts: 1))
        }

        func hoverOpened() {
            c.set(.collapsed)
            c.set(.expanded, opener: .hover)
        }
    }

    private let cmd = NSEvent.ModifierFlags.command

    @Test func commandFOpensTheFinderWhenThePanelTookKey() {
        let rig = Rig()
        #expect(rig.panel.keyAllowed)
        rig.c.key(keyCode: 3, characters: "f", modifiers: cmd)
        #expect(rig.c.ui.finderOpen)
    }

    @Test func commandFAndEveryOtherKeyAreIgnoredOnAHoverOpenedIsland() {
        let rig = Rig()
        rig.hoverOpened()
        #expect(!rig.panel.keyAllowed)
        rig.c.key(keyCode: 3, characters: "f", modifiers: cmd)
        #expect(!rig.c.ui.finderOpen, "a hover-opened island never takes the keyboard")
        rig.c.key(keyCode: KeyPolicy.down, characters: nil)
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(rig.c.ui.hovered == nil && rig.jumps.ids.isEmpty)
        #expect(rig.c.ui.mode == .expanded)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(rig.c.ui.mode == .expanded, "not even Esc")
    }

    @Test func commandFDoesNothingInSettings() {
        let rig = Rig()
        rig.c.perform(.settings(.open))
        rig.c.key(keyCode: 3, characters: "f", modifiers: cmd)
        #expect(!rig.c.ui.finderOpen && rig.c.ui.settingsOpen)
    }

    @Test func heldReturnInTheFinderJumpsOnceNotOncePerRepeat() async {
        let rig = Rig()
        rig.c.perform(.find)
        rig.c.key(keyCode: KeyPolicy.down, characters: nil)
        #expect(rig.c.ui.hovered == .jump("only"))
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", isRepeat: true)
        rig.c.key(keyCode: KeyPolicy.enterKey, characters: "\r", isRepeat: true)
        await Task.yield()
        #expect(rig.jumps.ids.isEmpty, "a repeat never activates")
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        await Task.yield()
        #expect(rig.jumps.ids == ["only"])
    }

    @Test func aHeldArrowStillMovesTheListHighlight() {
        let rig = Rig()
        rig.c.store.ingest(envelope("SessionStart", session: "two", ts: 2))
        rig.c.key(keyCode: KeyPolicy.down, characters: nil, isRepeat: true)
        let first = rig.c.ui.hovered
        rig.c.key(keyCode: KeyPolicy.down, characters: nil, isRepeat: true)
        #expect(first != nil && rig.c.ui.hovered != first)
    }

    @Test func modifiedKeysAreIgnored() {
        let rig = Rig()
        rig.c.refreshPointer()
        for flags: NSEvent.ModifierFlags in [.command, .shift, .option] {
            rig.c.key(keyCode: KeyPolicy.down, characters: nil, modifiers: flags)
            rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", modifiers: flags)
            rig.c.key(keyCode: 18, characters: "1", modifiers: flags)
        }
        #expect(rig.c.ui.hovered == nil && rig.jumps.ids.isEmpty)
    }

    @Test func aControllerBuiltInATestNeverReadsTheMachinesCursor() {
        _ = TestEnv.support
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        #expect(c.pointerLocation() == NSPoint(x: -5000, y: -5000))
    }

    @Test func aPointerOverARowHoversItAndModifiedKeysDoNotMoveOrActivateIt() throws {
        let rig = Rig()
        rig.c.set(.expanded)
        let panelSize = Metrics.panelSize(notch: rig.c.ui.notch)
        rig.panel.setFrame(NSRect(origin: rig.panel.frame.origin, size: panelSize), display: true)
        let host = try #require(rig.panel.contentView as? IslandHostingView)
        // Mount at the final panel size so the first target frames match the visible list.
        host.rootView = AnyView(host.rootView.id("pointer-test"))
        host.layoutSubtreeIfNeeded()
        let row = try #require(rig.c.ui.targets.first { $0.target == .jump("only") }?.rect)
        let visibleRow = row.intersection(try #require(rig.c.ui.listRegion))
        try #require(!visibleRow.isEmpty)
        let local = NSPoint(x: visibleRow.midX, y: host.isFlipped ? visibleRow.midY : host.bounds.height - visibleRow.midY)
        let pointer = rig.panel.convertPoint(toScreen: host.convert(local, to: nil))
        rig.c.pointerLocation = { pointer }
        rig.c.refreshPointer()
        #expect(rig.c.ui.hovered == .jump("only"), "the pointer, not the keyboard, lit the row")
        for flags: NSEvent.ModifierFlags in [.command, .shift, .option] {
            rig.c.key(keyCode: KeyPolicy.down, characters: nil, modifiers: flags)
            rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r", modifiers: flags)
            rig.c.key(keyCode: 18, characters: "1", modifiers: flags)
        }
        #expect(rig.c.ui.hovered == .jump("only") && rig.jumps.ids.isEmpty)
    }

    @Test func escInTheFinderClosesTheFinderThenTheIsland() {
        let rig = Rig()
        rig.c.perform(.find)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(!rig.c.ui.finderOpen && rig.c.ui.mode == .expanded)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(rig.c.ui.mode == .collapsed)
    }

    @Test func escInNewTaskClosesTheFormThenTheIsland() {
        let rig = Rig()
        rig.c.perform(.newTask(.open))
        #expect(rig.c.ui.newTaskOpen)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(!rig.c.ui.newTaskOpen && rig.c.ui.mode == .expanded)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(rig.c.ui.mode == .collapsed)
    }

    @Test func newTaskIgnoresRowKeysAndTheFinderShortcut() {
        let rig = Rig()
        rig.c.perform(.newTask(.open))
        rig.c.key(keyCode: 3, characters: "f", modifiers: cmd)
        rig.c.key(keyCode: KeyPolicy.down, characters: nil)
        rig.c.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        rig.c.key(keyCode: 18, characters: "1")
        #expect(!rig.c.ui.finderOpen && rig.c.ui.newTaskOpen && rig.c.ui.hovered == nil)
        #expect(rig.jumps.ids.isEmpty)
    }

    @Test func typingStaysInTheFinderAndNewTaskFields() {
        let rig = Rig()
        rig.c.perform(.find)
        for code in [KeyPolicy.left, KeyPolicy.right, KeyPolicy.space, 0, KeyPolicy.delete] {
            #expect(rig.c.keyGoesToField(keyCode: code), "key \(code) edits the finder's text")
        }
        rig.c.perform(.newTask(.open))
        rig.c.newTaskModel.focus(true)
        for code in [KeyPolicy.left, KeyPolicy.right, KeyPolicy.space, 0, KeyPolicy.returnKey] {
            #expect(rig.c.keyGoesToField(keyCode: code), "key \(code) edits the prompt")
        }
        #expect(!rig.c.keyGoesToField(keyCode: KeyPolicy.escape))
    }

    @Test func repeatedReturnEditsThePromptWithoutRepeatingAControl() {
        let rig = Rig()
        #expect(!rig.c.swallowsRepeat(keyCode: KeyPolicy.returnKey, isRepeat: true), "no form open")
        rig.c.perform(.newTask(.open))
        for code in [KeyPolicy.returnKey, KeyPolicy.enterKey] {
            rig.c.newTaskModel.focus(false)
            #expect(rig.c.swallowsRepeat(keyCode: code, isRepeat: true), "a highlighted control activates once")
            rig.c.newTaskModel.focus(true, in: .custom)
            #expect(rig.c.swallowsRepeat(keyCode: code, isRepeat: true), "custom model submission happens once")
            #expect(!rig.c.swallowsRepeat(keyCode: code, isRepeat: false))
            rig.c.newTaskModel.focus(true, in: .prompt)
            #expect(rig.c.keyGoesToField(keyCode: code, action: .activate))
            #expect(!rig.c.swallowsRepeat(keyCode: code, isRepeat: false), "the first newline goes to the editor")
            #expect(!rig.c.swallowsRepeat(keyCode: code, isRepeat: true), "a press begun in the prompt may repeat")
            rig.c.endPromptKeyPress(keyCode: code)
            #expect(rig.c.swallowsRepeat(keyCode: code, isRepeat: true))
        }
        #expect(!rig.c.swallowsRepeat(keyCode: 0, isRepeat: true))
        rig.c.perform(.newTask(.back))
        #expect(!rig.c.swallowsRepeat(keyCode: KeyPolicy.returnKey, isRepeat: true))
    }

    @Test(arguments: [KeyPolicy.returnKey, KeyPolicy.enterKey])
    func thePressThatFocusesThePromptCannotRepeatInIt(code: Int) throws {
        let rig = Rig()
        rig.c.perform(.newTask(.open))
        rig.c.handle(.tab(1))
        rig.c.handle(.tab(1))
        try #require(rig.c.ui.hovered == .newTask(.editPrompt))
        #expect(!rig.c.swallowsRepeat(keyCode: code, isRepeat: false))
        rig.c.key(keyCode: code, characters: nil)
        #expect(rig.c.newTaskModel.promptFocusRequest == 1)
        rig.c.newTaskModel.focus(true, in: .prompt)
        #expect(rig.c.swallowsRepeat(keyCode: code, isRepeat: true))
    }

    // MARK: Header

    @Test func theMagnifierPlusAndGearAreSeparateDiscTargetsWithTheGearEndingAtX540() async throws {
        let rig = Rig()
        rig.c.ui.notch = CGSize(width: 200, height: 37)
        let size = Metrics.panelSize(notch: rig.c.ui.notch)
        let root = IslandView(store: rig.c.store, history: rig.c.history, ui: rig.c.ui).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func rect(_ t: IslandTarget) -> CGRect? { rig.c.ui.targets.first { $0.target == t }?.rect }
        try await mainActorWait { ![rect(.find), rect(.newTask(.open)), rect(.settings(.open))].contains { $0 == nil } }
        let find = try #require(rect(.find))
        let plus = try #require(rect(.newTask(.open)))
        let gear = try #require(rect(.settings(.open)))
        for r in [find, plus, gear] { #expect(r.width == 28 && r.height == 28, "\(r)") }
        #expect(find.maxX <= plus.minX && plus.maxX <= gear.minX, "side by side, no overlap")
        #expect(!find.intersects(plus) && !plus.intersects(gear) && !find.intersects(gear))
        let ear = (size.width - Metrics.expandedWidth) / 2
        #expect(gear.maxX - 2 - ear == 540, "the gear's 24 pt disc ends at x 540 of the island")
        _ = window
    }
}

import AppKit
import BellhopSupport
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

/// A right-click as AppKit would deliver it, for `IslandController.showMenu`.
func rightClickEvent() -> NSEvent {
    NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                       windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
}

private func url(_ s: String) -> URL { URL(string: s)! }

// MARK: - Link allow-list

@Suite struct SettingsLinkTests {
    @Test(arguments: [
        "https://music.apple.com/us/album/blue-in-green/1",
        "https://music.apple.com",
        "https://music.apple.com:443/us/album/x",
        "https://MUSIC.apple.com/us/album/x",
        "HTTPS://music.apple.com/us/album/x",
        "https://geo.music.apple.com/us/album/x",
        "https://classical.music.apple.com/",
        MusicLibrary.privacyURL.absoluteString,
    ])
    func allowsAppleMusicPagesAndThePrivacyPane(link: String) {
        #expect(SettingsServices.isAllowed(url(link)))
    }

    @Test(arguments: [
        "http://music.apple.com/us/album/x",                       // not https
        "file:///Applications/Calculator.app",                     // not a web page
        "file:///etc/hosts",
        "https://example.com/music.apple.com",                     // foreign host, apple in the path
        "https://music.apple.com.example.org/us/album/x",          // look-alike suffix
        "https://example.org/?u=https://music.apple.com/",
        "https://notmusic.apple.com/",                             // look-alike prefix
        "https://xmusic.apple.com/",
        "https://apple.com/",                                      // Apple, but not Apple Music
        "https://itunes.apple.com/us/album/x",
        "https://www.apple.com/",
        "https://music.apple.com@example.org/",                    // the host is example.org
        "https://user:secret@music.apple.com/",                    // credentials in the URL
        "https://music.apple.com:8443/",                           // another port
        "https://music.apple.com./",                               // trailing-dot host is not the listed one
        "ftp://music.apple.com/",
        "javascript:alert(1)",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera",
        "x-apple.systempreferences:com.apple.preference.security",
        "tel:5555555",
        "music:///",
    ])
    func refusesEverythingElse(link: String) throws {
        let parsed = try #require(URL(string: link))
        #expect(!SettingsServices.isAllowed(parsed))
    }

    @Test func openRunsTheOpenerOnlyForAllowedLinks() {
        var opened: [URL] = []
        let good = url("https://music.apple.com/us/album/x")
        #expect(SettingsServices.open(good) { opened.append($0) })
        for bad in ["http://music.apple.com/", "file:///etc/hosts", "https://music.apple.com.example.org/"] {
            #expect(!SettingsServices.open(url(bad)) { opened.append($0) })
        }
        #expect(opened == [good])
    }
}

// MARK: - Window decisions

@Suite struct SettingsDecisionTests {
    private let each: [(String, SettingsHolds)] = [
        ("text focus", SettingsHolds(textFocused: true)),
        ("a drag", SettingsHolds(dragging: true)),
        ("the file chooser", SettingsHolds(choosingFile: true)),
    ]

    // Leave-close: a pure function of (settings open, holds, pointer inside).

    @Test func eachHoldBlocksTheLeaveClose() {
        for (name, holds) in each {
            #expect(!SettingsServices.leaveCloseMayStart(settingsOpen: true, holds: holds, pointerInside: false), "\(name)")
        }
        let all = SettingsHolds(textFocused: true, dragging: true, choosingFile: true)
        #expect(!SettingsServices.leaveCloseMayStart(settingsOpen: true, holds: all, pointerInside: false))
    }

    @Test func noHoldAllowsTheLeaveClose() {
        #expect(SettingsServices.leaveCloseMayStart(settingsOpen: true, holds: SettingsHolds(), pointerInside: false))
    }

    @Test func aHoldThatEndsWithThePointerOutsideStartsIt() {
        var holds = SettingsHolds(dragging: true)
        #expect(!SettingsServices.leaveCloseMayStart(settingsOpen: true, holds: holds, pointerInside: false))
        holds.dragging = false
        #expect(SettingsServices.leaveCloseMayStart(settingsOpen: true, holds: holds, pointerInside: false))
    }

    @Test func aPointerInsideNeverStartsIt() {
        for holds in [SettingsHolds()] + each.map(\.1) {
            #expect(!SettingsServices.leaveCloseMayStart(settingsOpen: true, holds: holds, pointerInside: true))
            #expect(!SettingsServices.leaveCloseMayStart(settingsOpen: false, holds: holds, pointerInside: true))
        }
    }

    @Test func holdsMeanNothingWhileSettingsAreClosed() {
        for (_, holds) in each {
            #expect(SettingsServices.leaveCloseMayStart(settingsOpen: false, holds: holds, pointerInside: false))
        }
    }

    // A click outside, and the mouse while dragging.

    @Test func onlyTheFileChooserStopsAnOutsideClickFromClosing() {
        for (name, holds) in each {
            let closes = SettingsServices.outsideClickCloses(settingsOpen: true, holds: holds)
            #expect(closes == !holds.choosingFile, "\(name)")
        }
        #expect(SettingsServices.outsideClickCloses(settingsOpen: true, holds: SettingsHolds()))
        #expect(SettingsServices.outsideClickCloses(settingsOpen: false, holds: SettingsHolds(choosingFile: true)))
    }

    @Test func thePanelListensOutsideTheIslandOnlyWhileDragging() {
        #expect(SettingsServices.panelIgnoresMouse(pointerInside: false, holds: SettingsHolds()))
        #expect(!SettingsServices.panelIgnoresMouse(pointerInside: false, holds: SettingsHolds(dragging: true)))
        #expect(!SettingsServices.panelIgnoresMouse(pointerInside: true, holds: SettingsHolds()))
        #expect(!SettingsServices.panelIgnoresMouse(pointerInside: true, holds: SettingsHolds(dragging: true)))
        #expect(SettingsServices.panelIgnoresMouse(pointerInside: false, holds: SettingsHolds(textFocused: true)))
    }

    // Pass-through.

    private let regions = [
        NativeRegion(kind: .text, rect: CGRect(x: 20, y: 100, width: 200, height: 24)),
        NativeRegion(kind: .drag, rect: CGRect(x: 20, y: 200, width: 200, height: 12)),
    ]

    @Test func settingsClosedNeverPassesThrough() {
        for p in [CGPoint(x: 30, y: 110), CGPoint(x: 30, y: 205), CGPoint(x: 0, y: 0)] {
            #expect(SettingsServices.passThrough(settingsOpen: false, at: p, regions: regions) == nil)
        }
    }

    @Test func aTextRegionAndADragRegionPassThrough() {
        #expect(SettingsServices.passThrough(settingsOpen: true, at: CGPoint(x: 30, y: 110), regions: regions) == .text)
        #expect(SettingsServices.passThrough(settingsOpen: true, at: CGPoint(x: 30, y: 205), regions: regions) == .drag)
    }

    @Test func aPointOutsideEveryRegionDoesNotPassThrough() {
        for p in [CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 150), CGPoint(x: 300, y: 110), CGPoint(x: 30, y: 99)] {
            #expect(SettingsServices.passThrough(settingsOpen: true, at: p, regions: regions) == nil)
        }
        #expect(SettingsServices.passThrough(settingsOpen: true, at: CGPoint(x: 30, y: 110), regions: []) == nil)
    }

    // Keys.

    @Test func aFocusedFieldGetsEveryKeyButEscape() {
        #expect(SettingsServices.keyGoesToField(settingsOpen: true, textFocused: true, keyCode: 0))
        #expect(SettingsServices.keyGoesToField(settingsOpen: true, textFocused: true, keyCode: KeyPolicy.returnKey))
        #expect(!SettingsServices.keyGoesToField(settingsOpen: true, textFocused: true, keyCode: KeyPolicy.escape))
    }

    @Test func withoutFocusOrSettingsKeysStayWithTheIsland() {
        #expect(!SettingsServices.keyGoesToField(settingsOpen: true, textFocused: false, keyCode: 0))
        #expect(!SettingsServices.keyGoesToField(settingsOpen: false, textFocused: true, keyCode: 0))
    }
}

// MARK: - Previews folder and libraries

@Suite struct SettingsPreviewsTests {
    @Test func clearPreviewsEmptiesTheFolderAndKeepsIt() throws {
        let dir = soundTempDir("previews")
        for name in ["a.m4a", "b.m4a"] { try Data([1]).write(to: dir.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("nested"), withIntermediateDirectories: true)
        SettingsServices.clearPreviews(in: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func clearPreviewsIgnoresAFolderThatIsNotThere() {
        let gone = soundTempDir("previews").appendingPathComponent("never-made")
        SettingsServices.clearPreviews(in: gone)
        #expect(!FileManager.default.fileExists(atPath: gone.path))
    }

    @Test func testsNeverClearTheLiveAppsPreviewFolder() throws {
        _ = TestEnv.support
        #expect(SettingsServices.previewsDirectory != MusicPreviewSearch.previewsDirectory)
        #expect(SettingsServices.previewsDirectory.path.hasPrefix(TestEnv.support.path))
        let dir = SettingsServices.previewsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("x.m4a")
        try Data([1]).write(to: file)
        SettingsServices.clearPreviews()
        #expect(!FileManager.default.fileExists(atPath: file.path), "the default is the redirected folder")
    }

    @Test func theRegistrationPointHasTheAppleMusicLibrary() {
        #expect(SettingsServices.libraries().map(\.id) == ["appleMusic"])
    }
}

// MARK: - The controller

@MainActor
@Suite struct SettingsWiringTests {
    private final class Box<T> { var value: T; init(_ v: T) { value = v } }

    private struct Rig {
        let controller: IslandController
        let menus = Box<[NSMenu]>([])
        let hookRuns = Box<[String]>([])
        let jumps = Box<[String]>([])
        let output = RecordingOutput()
        let revealed = Box<[URL]>([])
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })

        var model: SettingsModel { controller.settingsModel! }
        var ui: IslandUI { controller.ui }

        init(wired: Bool = true, harness: HarnessSettingsStore? = nil, clips: ClipWork = .live) {
            _ = TestEnv.support
            let c = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                     taskUsage: tempTaskUsage())
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            controller = c
            let jumps = jumps
            c.runJump = { session, _ in jumps.value.append(session.id) }
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
            let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                           legacySound: { true })
            c.soundStore = store
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: store, library: library, output: output)
            let (menus, hookRuns) = (menus, hookRuns)
            c.presentSettingsMenu = { menus.value.append($0) }
            c.runHooks = { command, _ in hookRuns.value.append(command) }
            let revealed = revealed
            c.revealInFinder = { revealed.value.append($0) }
            if let harness { c.harnessStore = harness }
            c.set(.expanded, opener: .click)
            if wired { c.wireSettings(clips: clips) }
        }
    }

    // The gear opens settings; right-click keeps the menu.

    @Test func theGearOpensSettingsAndPopsNoMenu() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.model.route == .root)
        #expect(rig.menus.value.isEmpty)
        #expect(rig.ui.mode == .expanded, "nothing in settings closes the island")
    }

    @Test func staleSoundsAccessibilityActionsLeaveTheResumedDownloadIntact() async throws {
        let rig = Rig(wired: false)
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        let downloadedBytes = Data([1, 2, 3, 4])
        let fetch = FakeFetch { request in
            request.url?.host == "itunes.apple.com" ? (Data(PreviewFixtures.threeSongs.utf8), 200) : (downloadedBytes, 200)
        }
        let clips = ClipWork(inspect: { _ in .success(8) },
                             export: { _, _, _ in throw ClipError.writeFailed },
                             waveform: { _ in Waveform(duration: 8, peaks: [0.5]) }, length: { _ in 8 })
        let directory = soundTempDir("sounds-accessibility")
        defer { try? FileManager.default.removeItem(at: directory) }
        rig.controller.wireSettings(clips: clips, search: MusicPreviewSearch(fetch: fetch.fetch), previewsDir: directory)
        rig.model.store.update { $0.set(.builtin("system/Glass"), bucket: slot.bucket, moment: slot.moment) }

        let action = rig.controller.actionForCurrentPresentation()
        let edit = IslandTarget.settings(.editSlot(slot))
        let play = IslandTarget.settings(.playSlot(slot))
        action(.settings(.open))
        action(.settings(.openPage(.sounds)))
        action(play)
        try #require(rig.output.plays.count == 1)
        action(edit)
        try #require(rig.model.route == .picker(slot))
        action(.settings(.tab(.search)))
        rig.model.setQuery("come together")
        action(.settings(.submitSearch))
        await rig.model.settled()
        action(.settings(.searchResult(1001)))
        await rig.model.settled()
        rig.model.adjustClip(.length, .decrease)
        let draft = try #require(rig.model.draft)
        try #require(draft.disposable && rig.model.route == .clip(slot))

        func reopenMenu() {
            rig.controller.set(.collapsed)
            action(.open)
            action(.settings(.open))
        }

        reopenMenu()
        try #require(rig.model.route == .root)
        action(play)
        action(edit)
        #expect(rig.output.plays.count == 1)
        #expect(rig.model.route == .root)

        reopenMenu()
        action(.settings(.openPage(.sounds)))
        action(edit)
        try #require(rig.model.route == .clip(slot) && rig.model.draft == draft)
        action(edit)
        action(play)
        #expect(rig.output.plays.count == 1)
        #expect(rig.model.route == .clip(slot) && rig.model.draft == draft)
        #expect(try Data(contentsOf: draft.source) == downloadedBytes)
    }

    @Test func aGearClickRoutedByTheTableOpensSettings() throws {
        let rig = Rig()
        let gear = CGRect(x: 300, y: 4, width: 28, height: 28)
        rig.ui.targets = [TargetFrame(target: .settings(.open), rect: gear)]
        let target = try #require(rig.controller.hit(CGPoint(x: gear.midX, y: gear.midY)))
        let input = ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 1)
        guard case .perform(let action) = InteractionPolicy.click(input) else {
            Issue.record("the gear click was not performed")
            return
        }
        rig.controller.perform(action)
        #expect(rig.ui.settingsOpen)
        #expect(rig.menus.value.isEmpty)
    }

    @Test func rightClickStillPopsTheMenu() {
        let rig = Rig()
        rig.controller.showMenu(with: rightClickEvent(), in: NSView())
        #expect(rig.menus.value.count == 1)
        #expect(rig.menus.value[0].item(withTitle: "Quit Bellhop") != nil)
        #expect(!rig.ui.settingsOpen)
    }

    @Test func rightClickWorksWhileSettingsAreOpen() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.controller.showMenu(with: rightClickEvent(), in: NSView())
        #expect(rig.menus.value.count == 1)
        #expect(rig.ui.settingsOpen, "the menu does not close settings")
    }

    @Test func settingsControlsDoNothingBeforeTheModelIsWired() {
        let rig = Rig(wired: false)
        rig.controller.perform(.settings(.open))
        #expect(!rig.ui.settingsOpen)
        #expect(rig.menus.value.isEmpty)
    }

    // The settings effects.

    @Test func backFromTheMainPageReturnsToTheListAndKeepsTheIslandOpen() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.back))
        #expect(!rig.ui.settingsOpen)
        #expect(rig.ui.mode == .expanded)
        #expect(rig.model.route == nil)
    }

    @Test func aPageChangeKeepsSettingsOpen() {
        let rig = Rig()
        let slot = SoundSlot(bucket: "claude", moment: .attention)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.editSlot(slot)))
        #expect(rig.ui.settingsOpen)
        #expect(rig.model.route == .picker(slot))
    }

    @Test func closingTheIslandClearsSettingsFocusAndTheGearOpensTheMenu() {
        let rig = Rig()
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.editSlot(slot)))
        rig.model.setTextFocused(true)
        rig.controller.set(.collapsed)
        #expect(!rig.ui.settingsOpen)
        #expect(!rig.model.textFocused, "islandClosed dropped the focus")

        rig.controller.set(.expanded, opener: .click)
        #expect(!rig.ui.settingsOpen, "reopening shows the list until the gear is pressed")
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.model.route == .root)
        #expect(rig.model.keyFocus == nil)
    }

    @Test func aHoverOpenedIslandOpensSettingsToo() {
        let rig = Rig()
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .hover)
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.ui.mode == .expanded)
    }

    @Test func theSettingsBodyFollowsThePage() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(Metrics.bodySize(.expanded, rig.ui, [], []).height == rig.ui.notch.height + SettingsLayout.root)
        rig.controller.perform(.settings(.openPage(.sounds)))
        #expect(Metrics.bodySize(.expanded, rig.ui, [], []).height == rig.ui.notch.height + SettingsLayout.full)
    }

    // Keys while settings are open.

    @Test func escapeGoesBackOneLevelAndFromTheRootReturnsToTheSessions() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.sounds)))
        rig.controller.handle(.close)
        #expect(rig.model.route == .root && rig.ui.settingsOpen)
        rig.controller.handle(.close)
        #expect(!rig.ui.settingsOpen && rig.ui.mode == .expanded, "the sessions, not a closed island")
        rig.controller.handle(.close)
        #expect(rig.ui.mode == .collapsed, "in the session list Esc closes, as before")
    }

    @Test(arguments: [KeyAction.close, .activate, .space])
    func escapeReturnAndSpaceAllCancelFromTheInitialClipDeletionFocus(key: KeyAction) throws {
        let rig = Rig()
        let (slot, file) = try openSharedClipDeletion(rig)
        let before = rig.model.settings
        rig.ui.hovered = .settings(.confirmClipDeletion("shared"))
        rig.controller.handle(key)
        #expect(rig.model.route == .picker(slot))
        #expect(rig.model.clipDeletion == nil)
        #expect(rig.model.query == "shared")
        #expect(rig.model.settings == before)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    private func clipEditor() async throws -> Rig {
        let rig = Rig(clips: ClipWork(
            inspect: { _ in .success(45) },
            export: { _, spec, dest in
                try Data([1]).write(to: dest)
                return spec.length
            },
            waveform: { _ in Waveform(duration: 45, peaks: []) },
            length: { _ in 45 }))
        rig.output.durations["Glass.aiff"] = 45
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.editSlot(slot)))
        rig.model.setQuery("Glass")
        rig.model.highlight(.choose(.builtin("system/Glass")))
        rig.model.setPickerScrollRow(.choose(.builtin("system/Glass")), slot: slot, tab: .builtin)
        rig.model.perform(.clipTone("system/Glass"))
        await rig.model.settled()
        try #require(rig.model.route == .clip(slot))
        return rig
    }

    @Test func keyboardTraversesTheClipEditorAndOnlyReturnOnUseSaves() async throws {
        let rig = try await clipEditor()
        #expect(rig.model.keyFocus == .clipControl(.start))

        let controller = rig.controller
        controller.key(keyCode: KeyPolicy.tab, characters: nil, modifiers: .shift)
        #expect(rig.model.keyFocus == .back)
        controller.key(keyCode: KeyPolicy.tab, characters: nil)
        controller.key(keyCode: KeyPolicy.right, characters: nil, modifiers: .shift)
        controller.key(keyCode: KeyPolicy.right, characters: nil, isRepeat: true)
        #expect(rig.model.draft?.spec.start == 5.1)
        controller.key(keyCode: KeyPolicy.down, characters: nil)
        #expect(rig.model.keyFocus == .clipControl(.length))
        controller.key(keyCode: KeyPolicy.left, characters: nil)
        #expect(rig.model.draft?.spec.length == 1.4)
        controller.key(keyCode: KeyPolicy.tab, characters: nil)
        #expect(rig.model.keyFocus == .clipControl(.fade))
        controller.key(keyCode: KeyPolicy.right, characters: nil)
        #expect(rig.model.draft?.spec.fade == 0.09)

        controller.key(keyCode: KeyPolicy.tab, characters: nil)
        #expect(rig.model.keyFocus == .playDraft)
        controller.key(keyCode: KeyPolicy.returnKey, characters: nil)
        #expect(rig.output.plays.last?.start == 5.1)
        controller.key(keyCode: KeyPolicy.tab, characters: nil)
        #expect(rig.model.keyFocus == .saveDraft)
        controller.key(keyCode: KeyPolicy.space, characters: nil)
        #expect(rig.model.store.settings.clips.isEmpty)
        controller.key(keyCode: KeyPolicy.returnKey, characters: nil, isRepeat: true)
        #expect(rig.model.store.settings.clips.isEmpty)
        controller.key(keyCode: KeyPolicy.returnKey, characters: nil)
        #expect(rig.model.route == .main)
        #expect(rig.model.settings.clips.count == 1)
    }

    @Test(arguments: [true, false])
    func clipEditorKeyboardCancellationRestoresThePicker(escape: Bool) async throws {
        let rig = try await clipEditor()
        let before = rig.model.settings
        rig.controller.key(keyCode: KeyPolicy.right, characters: nil)
        rig.controller.key(keyCode: KeyPolicy.space, characters: nil)
        if escape {
            rig.controller.key(keyCode: KeyPolicy.escape, characters: nil)
        } else {
            rig.controller.key(keyCode: KeyPolicy.tab, characters: nil, modifiers: .shift)
            rig.controller.key(keyCode: KeyPolicy.returnKey, characters: nil)
        }
        #expect(rig.model.draft == nil)
        #expect(rig.model.settings == before)
        #expect(rig.model.query == "Glass")
        let restored = SettingsAction.choose(.builtin("system/Glass"))
        #expect(rig.model.pickerScrollRow == restored)
        #expect(rig.model.keyFocus == restored)
        #expect(rig.output.events.last == .stop)
    }

    @Test func deletionRequiresAnIntentionalKeyboardMoveAndDropsAnEarlyPointerClick() throws {
        let rig = Rig()
        let (_, file) = try openSharedClipDeletion(rig)
        let target = IslandTarget.settings(.confirmClipDeletion("shared"))
        let changed = rig.controller.settingsChangeSince(10, for: target)
        #expect(changed == 0)
        let click = ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 2, sinceSettingsChange: changed)
        #expect(InteractionPolicy.click(click) == .none)
        #expect(rig.model.keyFocus == .cancelClipDeletion)

        rig.controller.handle(.move(1))
        #expect(rig.model.keyFocus == .confirmClipDeletion("shared"))
        rig.controller.handle(.activate)
        #expect(rig.model.clipDeletion == nil)
        #expect(rig.model.settings.clips.isEmpty)
        #expect(rig.model.settings.choices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aRemovalErrorArmsTheGuardAgainWhenRetryAppears() throws {
        let rig = Rig()
        let (_, file) = try openSharedClipDeletion(rig, copyIsFolder: true)
        let target = IslandTarget.settings(.confirmClipDeletion("shared"))
        let before = rig.model.settings
        rig.controller.uptime = { 15 }
        rig.controller.perform(target)
        #expect(rig.model.clipDeletionFailure == .removeFailed)
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        #expect(rig.model.settings == before)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(rig.controller.settingsChangeSince(15, for: target) == 0)
    }

    private func openSharedClipDeletion(_ rig: Rig, copyIsFolder: Bool = false) throws -> (SoundSlot, URL) {
        let clip = ClipMeta(id: "shared", name: "Shared clip", file: "shared.m4a", duration: 1,
                            created: Date(timeIntervalSince1970: 0), origin: ClipOrigin(kind: .file, name: "source.wav"))
        let file = rig.model.store.clipsDir.appendingPathComponent(clip.file)
        if copyIsFolder {
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        } else {
            try Data("saved copy".utf8).write(to: file)
        }
        let slot = SoundSlot(bucket: "claude", moment: .attention)
        rig.model.store.update {
            $0.clips = [clip]
            $0.set(.clip(clip.id), bucket: slot.bucket, moment: slot.moment)
            $0.set(.clip(clip.id), bucket: "codex", moment: .finished)
        }
        rig.controller.uptime = { 5 }
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.editSlot(slot)))
        rig.controller.perform(.settings(.tab(.files)))
        rig.model.setQuery("shared")
        rig.model.setTextFocused(true)
        rig.controller.uptime = { 10 }
        rig.controller.perform(.settings(.deleteClip(clip.id)))
        try #require(rig.model.clipDeletion != nil)
        #expect(!rig.model.textFocused)
        #expect(rig.model.keyFocus == .cancelClipDeletion)
        return (slot, file)
    }

    @Test func theRowKeysBelongToSettingsNotTheList() {
        let rig = Rig()
        rig.ui.hovered = .settings(.openHooks)

        rig.controller.handle(.activate)
        #expect(rig.model.route == .hooks)
        #expect(rig.hookRuns.value == ["status", "agy-status"], "opening Hooks only reads each agent's status")

        rig.ui.hovered = .settings(.openHooks)
        let runs = rig.hookRuns.value.count
        for action in [KeyAction.activate, .jumpIndex(0), .move(1)] { rig.controller.handle(action) }
        #expect(rig.hookRuns.value.count == runs, "no row key reaches the list under settings")
        #expect(rig.ui.mode == .expanded)
    }

    // Jump recovery in the settings footer.

    @Test func recoveryIgnoresOldPageClicksAndAnUnfocusedReturn() {
        let rig = Rig()
        let clock = Box<TimeInterval>(100)
        rig.controller.uptime = { clock.value }
        var settingsOpens = 0
        rig.controller.openAutomationSettings = { _ in settingsOpens += 1; return true }
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        rig.ui.jumpRecovery = JumpRecovery(sessionID: "s1", issue: .automationDenied)
        let oldFrame = CGRect(x: 10, y: 40, width: 100, height: 20)
        rig.ui.targets = [TargetFrame(target: .automationSettings, rect: oldFrame)]

        rig.controller.perform(.settings(.open))
        rig.ui.hovered = .retryJump
        rig.controller.handle(.activate)
        #expect(rig.jumps.value.isEmpty)
        #expect(rig.ui.jumpRecovery?.issue == .automationDenied)

        func click(_ target: IslandTarget?, at time: TimeInterval) -> ClickAction {
            InteractionPolicy.click(ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 5,
                                               sinceSettingsChange: rig.controller.settingsChangeSince(time, for: target)))
        }
        let oldTarget = rig.controller.hit(CGPoint(x: oldFrame.midX, y: oldFrame.midY))
        #expect(oldTarget == .automationSettings)
        #expect(click(oldTarget, at: clock.value - 0.01) == .none)
        #expect(click(oldTarget, at: clock.value + Motion.rowClickGuard / 2) == .none)
        #expect(settingsOpens == 0)

        clock.value += Motion.rowClickGuard + 0.01
        guard case .perform(let target) = click(.automationSettings, at: clock.value) else {
            Issue.record("A fresh click on the recovery footer should run")
            return
        }
        rig.controller.perform(target)
        rig.controller.perform(target)   // the notice was dismissed by the first action
        #expect(settingsOpens == 1)
        #expect(rig.ui.jumpRecovery == nil)
        #expect(rig.ui.settingsOpen && rig.model.route == .root && rig.ui.mode == .expanded)
    }

    @Test func theSettingsFooterCanResumeAClosedTerminalWithoutLeavingThePage() async {
        let rig = Rig()
        var resumed: [String] = []
        rig.controller.runResumeClosed = { session, completion in resumed.append(session.id); completion(nil) }
        rig.controller.codexAvailable = { true }
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        rig.ui.jumpRecovery = JumpRecovery(sessionID: "s1", issue: .codexTerminalClosed)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.general)))
        for _ in 0...rig.model.keyRows.count { rig.controller.handle(.move(1)) }
        #expect(rig.ui.hovered == .resumeClosedSession)
        rig.controller.handle(.activate)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(resumed == ["s1"])
        #expect(rig.ui.jumpRecovery == nil)
        #expect(rig.ui.settingsOpen && rig.model.route == .general && rig.ui.mode == .expanded)
    }

    @Test func recoveryStillWorksWhenSettingsAreClosed() {
        let rig = Rig()
        rig.store.ingest(envelope("SessionStart", session: "s1"))
        rig.controller.set(.peek)
        rig.ui.jumpRecovery = JumpRecovery(sessionID: "s1", issue: .tabUnavailable)
        rig.controller.perform(.dismissJumpRecovery)
        #expect(rig.ui.jumpRecovery?.issue == .tabUnavailable, "the recovery footer is hidden during a peek")
        rig.ui.mode = .expanded
        rig.controller.perform(.dismissJumpRecovery)
        #expect(rig.ui.jumpRecovery == nil)
    }

    @Test func aFocusedFieldTakesTheKeysEscapeExcepted() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(!rig.controller.keyGoesToField(keyCode: 0), "no focus, no field")
        rig.model.setTextFocused(true)
        #expect(rig.controller.keyGoesToField(keyCode: 0))
        #expect(!rig.controller.keyGoesToField(keyCode: KeyPolicy.escape))
        rig.model.setTextFocused(false)
        #expect(!rig.controller.keyGoesToField(keyCode: 0))
    }

    // MARK: Agents

    /// A store that already holds a loaded Claude Code snapshot whose user file is `path`.
    private func claudeStore(userFile path: String) -> HarnessSettingsStore {
        let snapshot = HarnessSnapshot(harness: .claude, version: "sha256:t",
                                       files: [HarnessFile(layer: .user, path: path, state: "ok")], readings: [])
        return HarnessSettingsStore(demo: [.claude: .loaded(snapshot)])
    }

    @Test func theFolderChoicesAreTheDistinctFoldersOfLiveSessionsNewestFirst() {
        let rig = Rig()
        for (id, ts, cwd) in [("a", 1.0, "/p/a"), ("b", 3.0, "/p/b"), ("c", 2.0, "/p/a")] {
            rig.store.ingest(agentEnvelope("SessionStart", session: id, ts: ts, cwd: cwd))
        }
        #expect(rig.model.agents.folderChoices == ["/p/b", "/p/a"])
    }

    @Test func settingsReadsThroughTheInstalledStoreAndEnteringAgentsForcesTheShownOne() {
        let runner = FakeHarnessRunner()
        let rig = Rig(harness: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: runner.runner))
        #expect(runner.calls.isEmpty, "building the model reads nothing")
        rig.controller.perform(.settings(.open))
        #expect(runner.calls.map(\.args) == [["harness-config", "read", "claude"], ["harness-config", "read", "codex"]])
        #expect(runner.calls.allSatisfy { $0.executable == "/fake/bellhop-hook" })
        rig.controller.perform(.settings(.openPage(.agents)))
        #expect(rig.model.route == .agents(.home))
        #expect(runner.calls.count == 3 && runner.calls[2].args == ["harness-config", "read", "claude"])
    }

    @Test func aControllerWithNoStoreInstalledStartsNothingAndTheAgentsPageShowsItsReadingState() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        #expect(rig.model.agents.pageState == .loading)
        #expect(rig.model.agents.store.load(.claude) == .idle)
    }

    @Test func theKeysWalkTheAgentsPageHighlightRevealAndOpenOrGoBack() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        for _ in 0..<3 { rig.controller.handle(.move(1)) }
        #expect(rig.ui.hovered == .settings(.agents(.openFolder)), "the highlight is the hover")
        #expect(rig.model.reveal == .agents(.openFolder), "a key sets the reveal")
        rig.controller.handle(.right)
        #expect(rig.model.route == .agents(.folder), "Right opens a chevron row")
        rig.controller.handle(.close)
        #expect(rig.model.route == .agents(.home), "Esc goes back one level")
        rig.ui.hovered = nil
        rig.controller.handle(.activate)
        #expect(rig.model.route == .agents(.folder), "Return performs the row Back returned to")
        rig.controller.handle(.left)
        rig.controller.handle(.left)
        #expect(rig.model.route == .root, "Left goes back, home to the root")
    }

    @Test func downAfterAKeyboardBackGoesToTheRowAfterTheOneThatOpenedThePage() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        for _ in 0..<5 { rig.controller.handle(.move(1)) }
        #expect(rig.ui.hovered == .settings(.agents(.openTopic(.model))))
        rig.controller.handle(.right)
        #expect(rig.model.route == .agents(.topic(.model)))
        rig.controller.handle(.close)
        #expect(rig.model.route == .agents(.home))
        #expect(rig.model.keyFocus == .agents(.openTopic(.model)), "Return would act on the opener")
        rig.ui.hovered = nil  // the rows moved: nothing is under the pointer
        rig.controller.handle(.move(1))
        #expect(rig.ui.hovered == .settings(.agents(.openTopic(.context))))
    }

    @Test func agentsSearchTakesTextAndEscLeavesTheFieldBeforeLeavingThePage() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.controller.handle(.find)
        #expect(rig.model.textFocused)
        #expect(rig.controller.keyGoesToField(keyCode: 0))
        #expect(rig.controller.keyGoesToField(keyCode: KeyPolicy.returnKey))
        #expect(!rig.controller.keyGoesToField(keyCode: KeyPolicy.escape))
        rig.model.setAgentsSearchQuery("effort")
        rig.controller.handle(.close)
        #expect(!rig.model.textFocused)
        #expect(rig.model.route == .agents(.home) && rig.model.agents.filter.query == "effort")
        rig.controller.handle(.close)
        #expect(rig.model.route == .root)
        #expect(!rig.model.agents.filter.isActive)
    }

    @Test(arguments: [false, true])
    func focusingAgentsSearchClearsTheKeyboardHighlight(clearQuery: Bool) throws {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.model.setAgentsSearchQuery("effort")
        let row = AgentsAction.configuredOnly
        let targets = AgentsTargets(map: { .settings(.agents($0)) })
        for _ in 0..<2 { rig.controller.key(keyCode: KeyPolicy.down, characters: nil) }
        try #require(rig.model.keyFocus == .agents(row))
        try #require(rig.ui.keyHighlighted && targets.isHot(row, in: rig.ui))

        if clearQuery {
            rig.controller.perform(.settings(.agents(.clearSearch)))
        } else {
            rig.controller.handle(.find)
        }
        #expect(rig.model.textFocused && rig.model.keyFocus == nil)
        #expect(!rig.ui.keyHighlighted && !targets.isHot(row, in: rig.ui))
        #expect(rig.model.agents.filter.query == (clearQuery ? "" : "effort"))

        rig.controller.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(!rig.model.textFocused && !targets.isHot(row, in: rig.ui))
        rig.controller.key(keyCode: KeyPolicy.returnKey, characters: nil)
        #expect(!rig.model.agents.filter.configuredOnly)
        #expect(rig.model.route == .agents(.home))
    }

    @Test func focusingAgentsSearchKeepsOrdinaryPointerHover() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.ui.hovered = .settings(.agents(.configuredOnly))
        rig.controller.handle(.find)
        #expect(rig.model.textFocused)
        #expect(!rig.ui.keyHighlighted && rig.ui.hovered == .settings(.agents(.configuredOnly)))
    }

    @Test func focusingAgentsSearchReleasesTheRecoverySelection() throws {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.ui.jumpRecovery = JumpRecovery(sessionID: "fixture", issue: .tabUnavailable)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        for _ in 0...rig.model.keyRows.count { rig.controller.key(keyCode: KeyPolicy.down, characters: nil) }
        try #require(rig.ui.keyHighlighted && rig.ui.hovered == .dismissJumpRecovery)

        let review = LocalRequest(id: "review", agent: "claude", sessionID: "fixture", agentID: nil,
                                  tool: "Read", cwd: "/fixture",
                                  detail: ApprovalDetail.render(tool: "Read", input: [:], cwd: "/fixture", oversize: false),
                                  offeredAt: 1)
        rig.ui.permissionReview = review
        rig.controller.handle(.find)
        #expect(rig.ui.permissionReview == review && !rig.model.textFocused)
        rig.ui.permissionReview = nil

        rig.controller.handle(.find)
        #expect(rig.model.textFocused && !rig.ui.keyHighlighted && rig.ui.hovered == nil)
        rig.controller.key(keyCode: KeyPolicy.escape, characters: nil)
        rig.controller.key(keyCode: KeyPolicy.returnKey, characters: nil)
        #expect(rig.ui.jumpRecovery?.issue == .tabUnavailable)
        #expect(rig.model.route == .agents(.home) && !rig.model.textFocused)
    }

    @Test func agentsSearchDownSelectsAResultAndReturnUsesTheKeyboardSelection() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.controller.handle(.find)
        rig.model.setAgentsSearchQuery("first one is unavailable")
        let id = HarnessRowID("claude.fallback")
        let action = SettingsAction.agents(.open(id))
        rig.ui.hovered = .settings(action)
        #expect(rig.controller.keyGoesToField(keyCode: KeyPolicy.returnKey))
        #expect(!rig.controller.keyGoesToField(keyCode: 125, action: .move(1)))
        #expect(rig.controller.keyGoesToField(keyCode: 125, action: .move(1), composing: true))
        rig.controller.handle(.move(1))
        #expect(!rig.model.textFocused && rig.model.keyFocus == action)
        rig.controller.handle(.activate)
        #expect(rig.model.route == .agents(.list(id)))
        rig.controller.handle(.close)
        #expect(rig.model.route == .agents(.home) && rig.model.keyFocus == action)
        #expect(rig.model.reveal == action && rig.model.returnedAgentsRow == .open(id))

        rig.model.setAgentsSearchQuery("first one is")
        #expect(rig.model.keyFocus == action && rig.model.reveal == nil && rig.model.returnedAgentsRow == nil)
        rig.controller.handle(.activate)
        #expect(rig.model.route == .agents(.list(id)))
        rig.controller.handle(.close)
        #expect(rig.model.returnedAgentsRow == .open(id))
        rig.controller.handle(.find)
        #expect(rig.model.textFocused && rig.model.reveal == nil && rig.model.returnedAgentsRow == nil)
        #expect(rig.model.keyFocus == nil && !rig.ui.keyHighlighted && rig.ui.hovered == nil)
        rig.controller.handle(.close)
        rig.controller.handle(.activate)
        #expect(rig.model.route == .agents(.home), "Return cannot open the row Back had restored")
        rig.controller.perform(.settings(.agents(.clearSearch)))
        #expect(rig.model.textFocused && rig.model.agents.filter.query.isEmpty)

        rig.controller.handle(.close)
        rig.model.setAgentsSearchQuery("first one is unavailable")
        rig.model.highlight(action)
        rig.model.setAgentsSearchQuery("no matching setting")
        #expect(rig.model.keyFocus == nil)
        rig.controller.handle(.activate)
        #expect(rig.model.route == .agents(.home), "Return cannot open a filtered out row")
    }

    @Test func searchProtectsNewRowsFromDisplacedClicks() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.uptime = { 5 }
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.controller.uptime = { 20 }
        rig.model.setAgentsSearchQuery("first one is unavailable")
        let target = IslandTarget.settings(.agents(.open(HarnessRowID("claude.fallback"))))
        let changed = rig.controller.settingsChangeSince(20, for: target)
        let click = ClickInput(shown: .expanded, target: target, clickCount: 1, sinceOpen: 2, sinceSettingsChange: changed)
        #expect(changed == 0)
        #expect(InteractionPolicy.click(click) == .none)
    }

    @Test func aReadThatChangesSearchResultsArmsTheClickGuardAgain() throws {
        let runner = FakeHarnessRunner()
        let rig = Rig(harness: HarnessSettingsStore(binary: "test-hook", runner: runner.runner))
        rig.controller.uptime = { 5 }
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        var snapshot = try #require(AgentsSettingsModel.demo(.claude).snapshot)
        runner.answer(2, 0, harnessJSON(snapshot))
        rig.model.setAgentsSearchQuery("effort")
        rig.controller.perform(.settings(.agents(.configuredOnly)))
        let id = HarnessRowID("claude.effortCap")
        let target = IslandTarget.settings(.agents(.open(id)))
        #expect(!rig.model.agents.accepts(.open(id), on: .home))

        rig.controller.uptime = { 10 }
        rig.controller.perform(.settings(.agents(.retry)))
        rig.controller.uptime = { 20 }
        snapshot.readings.append(HarnessReading(id: id.setting, value: .string("high"), origin: .user))
        runner.answer(3, 0, harnessJSON(snapshot))
        #expect(rig.model.agents.accepts(.open(id), on: .home))
        #expect(rig.controller.settingsChangeSince(20, for: target) == 0)
    }

    @Test func thePointerNeverSetsTheRevealAndRightDoesNothingOnARowWithoutAChevron() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.controller.perform(.settings(.agents(.openFolder)))
        #expect(rig.model.route == .agents(.folder) && rig.model.reveal == nil, "a click is not a key")
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.settings(.agents(.openTopic(.more))))
        rig.ui.hovered = .settings(.agents(.reveal(.claude)))
        rig.model.highlight(.agents(.reveal(.claude)))
        rig.controller.handle(.right)
        #expect(rig.model.route == .agents(.topic(.more)), "the reveal row has no chevron")
    }

    @Test func revealOpensFinderOnTheSnapshotsUserFileAndOnlyWhenItExists() throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: file)
        let rig = Rig(harness: claudeStore(userFile: file.path))
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.controller.perform(.settings(.agents(.openTopic(.more))))
        rig.controller.perform(.settings(.agents(.reveal(.claude))))
        #expect(rig.revealed.value == [file])

        let missing = Rig(harness: claudeStore(userFile: dir.appendingPathComponent("gone/settings.json").path))
        missing.controller.perform(.settings(.open))
        missing.controller.perform(.settings(.openPage(.agents)))
        missing.controller.perform(.settings(.agents(.openTopic(.more))))
        missing.controller.perform(.settings(.agents(.reveal(.claude))))
        #expect(missing.revealed.value.isEmpty, "a path that does not exist is never shown")

        let other = Rig(harness: claudeStore(userFile: dir.appendingPathComponent("notes.txt").path))
        other.controller.perform(.settings(.open))
        other.controller.perform(.settings(.openPage(.agents)))
        other.controller.perform(.settings(.agents(.openTopic(.more))))
        other.controller.perform(.settings(.agents(.reveal(.claude))))
        #expect(other.revealed.value.isEmpty, "only settings.json and config.toml")
    }

    /// The Codex topic that lists one switch per MCP server, on a store whose reads the test answers.
    @MainActor private struct ServersPage {
        let rig: Rig
        let runner: FakeHarnessRunner
        let topic: AgentsTopic

        var agents: AgentsSettingsModel { rig.model.agents }
        var rows: [AgentsAction] { agents.keyRows(for: .topic(topic)) }
        var focus: SettingsAction? { rig.model.keyFocus }

        init(_ servers: [String]) throws {
            let runner = FakeHarnessRunner()
            rig = Rig(harness: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: runner.runner))
            self.runner = runner
            topic = try #require(AgentTopics.topic(of: Self.server("linear")))
            rig.controller.perform(.settings(.open))
            rig.controller.perform(.settings(.openPage(.agents)))
            rig.controller.perform(.settings(.agents(.tab(.codex))))
            answer(servers)
            rig.controller.perform(.settings(.agents(.openTopic(topic))))
            try #require(rig.model.route == .agents(.topic(topic)))
        }

        static func server(_ name: String) -> HarnessRowID { HarnessRowID("codex.mcp", name) }

        /// A read the person did not ask for, as one finishing behind another page's write starts it.
        func refresh() { agents.store.refresh(.codex, cwd: nil, force: true, models: true) }

        /// Answers the newest Codex read.
        func answer(_ servers: [String]) {
            let readings = servers.map {
                HarnessReading(id: "codex.mcp", instance: $0, value: .bool(true), origin: .user,
                               layers: [HarnessLayerValue(layer: .user, value: .bool(true))], inUserFile: true)
            }
            let snapshot = HarnessSnapshot(harness: .codex, version: "sha256:t", readings: readings)
            let read = runner.calls.lastIndex { $0.args.prefix(3) == ["harness-config", "read", "codex"] }
            runner.answer(read ?? -1, 0, harnessJSON(snapshot))
        }

        func arrow(to action: AgentsAction) throws {
            for _ in 0..<rows.count where focus != .agents(action) { rig.controller.handle(.move(1)) }
            try #require(focus == .agents(action), "the arrows did not reach \(action)")
        }

        var writes: Int { runner.calls.filter { $0.args.count > 1 && $0.args[1] == "write" }.count }
    }

    @Test func aHighlightSetWhileThePageReadsStaysOnItsSwitchRowWhenTheReadEnds() throws {
        let page = try ServersPage(["alpha", "linear", "zed"])
        let linear = ServersPage.server("linear")
        page.refresh()
        #expect(page.agents.pageState == .refreshing)
        try page.arrow(to: .open(linear))

        page.answer(["alpha", "linear", "zed"])
        #expect(page.focus == .agents(.toggle(linear)))
        page.rig.controller.handle(.activate)
        #expect(page.agents.question?.row == linear, "Return asks, as on any switch row")
        #expect(page.rig.model.route == .agents(.topic(page.topic)))
        #expect(page.writes == 0)
    }

    @Test func aHighlightOnASwitchStaysOnItsRowWhenTheReadStarts() throws {
        let page = try ServersPage(["alpha", "linear", "zed"])
        let linear = ServersPage.server("linear")
        try page.arrow(to: .toggle(linear))

        page.refresh()
        #expect(page.focus == .agents(.open(linear)))
        page.rig.controller.handle(.activate)
        #expect(page.rig.model.route == .agents(.list(linear)), "the row's key action while the page reads")
        #expect(page.agents.question == nil && page.writes == 0)
    }

    @Test(arguments: [(false, 1), (false, -1), (true, 1), (true, -1)])
    func theArrowsGoOnFromTheRowWhoseKeyActionChanged(readEnds: Bool, delta: Int) throws {
        let page = try ServersPage(["alpha", "linear", "zed"])
        let linear = ServersPage.server("linear")
        if readEnds {
            page.refresh()
            try page.arrow(to: .open(linear))
            page.answer(["alpha", "linear", "zed"])
        } else {
            try page.arrow(to: .toggle(linear))
            page.refresh()
        }
        let rows = page.rows
        let from = try #require(rows.firstIndex(of: readEnds ? .toggle(linear) : .open(linear)))
        try #require(rows.indices.contains(from + delta))

        page.rig.controller.handle(.move(delta))
        #expect(page.focus == .agents(rows[from + delta]))
    }

    @Test func aHighlightedRowThatLeftThePageIsNotReplacedByAnother() throws {
        let page = try ServersPage(["alpha", "linear", "zed"])
        let linear = ServersPage.server("linear")
        try page.arrow(to: .toggle(linear))
        page.refresh()

        page.answer(["alpha", "zed"])
        #expect(page.focus == .agents(.toggle(linear)))
        #expect(!page.rows.contains(.toggle(linear)) && !page.rows.contains(.open(linear)))
        page.rig.controller.handle(.activate)
        #expect(page.agents.question == nil && page.writes == 0)
        #expect(page.rig.model.route == .agents(.topic(page.topic)))
    }

    @Test func theGearReopensAtTheMenuFromTheAgentsFolderPicker() {
        let rig = Rig(harness: AgentsSettingsModel.demo(.claude).store)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.agents)))
        rig.controller.perform(.settings(.agents(.openFolder)))
        rig.controller.set(.collapsed)
        #expect(!rig.model.isShown)
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        #expect(rig.model.route == .root && rig.ui.settingsOpen)
        rig.controller.perform(.settings(.openPage(.agents)))
        #expect(rig.model.route == .agents(.home))
    }
}

// MARK: - The live store

@MainActor
@Suite struct SettingsWiringAgentsStoreTests {
    /// The app's 25 s deadline is armed and never fires, so a stalled fake on a starved machine cannot
    /// turn a passing run into a failure.
    private let neverFires = Run.Schedule { _, _ in }

    /// Waits for the store's loading and finishing changes, with no clock.
    private func finish(_ store: HarnessSettingsStore, _ harness: AgentHarness) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var changes = 0
            store.onChange = {
                changes += 1
                if changes == 2 { done.resume() }
            }
            store.refresh(harness, cwd: nil)
        }
    }

    private func script(_ body: String) throws -> (url: URL, dir: URL) {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("bellhop-hook")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url, dir)
    }

    @Test func aMissingHookFailsSoftlyAndThePageShowsItsReadFailure() async {
        let store = HarnessSettingsStore.live(binary: "/nonexistent/bellhop-hook")
        await finish(store, .claude)
        #expect(store.load(.claude) == .failed(.other))
        let agents = AgentsSettingsModel(store: store)
        #expect(agents.pageState == .failed(AgentRows.failureStatus(.other, .claude)))
        #expect(agents.home == nil)
    }

    @Test func aHookThatDoesNotKnowTheSubcommandIsAFailedReadToo() async throws {
        let (hook, dir) = try script("exit 0")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HarnessSettingsStore.live(binary: hook.path, schedule: neverFires)
        await finish(store, .codex)
        #expect(store.load(.codex) == .failed(.other), "exit 0 with nothing to decode")
    }

    @Test func theLiveRunnerPassesTheArgumentsKeepsStderrOutAndDecodesTheSnapshot() async throws {
        let snapshot = HarnessSnapshot(harness: .claude, version: "sha256:live",
                                       readings: [HarnessReading(id: "claude.model", value: .string("fable"), origin: .user)])
        let json = harnessJSON(snapshot)
        let (hook, dir) = try script("echo \"$@\" > \"$0.args\"\necho noise >&2\ncat <<'EOF'\n\(json)\nEOF")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HarnessSettingsStore.live(binary: hook.path, schedule: neverFires)
        await finish(store, .claude)
        #expect(store.load(.claude) == .loaded(snapshot), "stderr did not reach the text the store decodes")
        let args = try String(contentsOf: URL(fileURLWithPath: hook.path + ".args"), encoding: .utf8)
        #expect(args == "harness-config read claude\n")
    }

    @Test func aHookExitCodeBecomesItsNamedFailure() async throws {
        for (code, failure) in [(3, HarnessSettingsStore.Failure.unparsable), (4, .noProgram), (5, .noAnswer), (6, .unreadable)] {
            let (hook, dir) = try script("exit \(code)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = HarnessSettingsStore.live(binary: hook.path, schedule: neverFires)
            await finish(store, .claude)
            #expect(store.load(.claude) == .failed(failure), "exit \(code)")
        }
    }
}

// MARK: - The mount in the island

@MainActor
@Suite struct SettingsMountTests {
    /// An island mounted in a window; the window and the hosting view live as long as this does.
    private struct Mount {
        let ui: IslandUI
        let window: NSWindow
        let host: NSView
    }

    /// `IslandView` drawn live in an off-screen window, as the controller hosts it. It returns once
    /// `ready` holds for what the island has published, so a test passes the state it asserts first.
    private func mounted(settingsOpen: Bool, model: SettingsModel?, recovery: JumpIssue? = nil,
                         ready: (IslandUI) -> Bool) async throws -> Mount {
        _ = TestEnv.support
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        ui.settingsOpen = settingsOpen
        ui.settingsModel = model
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        if let recovery {
            store.ingest(envelope("SessionStart", session: "s1"))
            ui.jumpRecovery = JumpRecovery(sessionID: "s1", issue: recovery)
        }
        let size = Metrics.panelSize(notch: ui.notch)
        let root = IslandView(store: store, history: HistoryStore(preview: []), ui: ui)
            .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { ready(ui) }
        return Mount(ui: ui, window: window, host: host)
    }

    private func has(_ ui: IslandUI, _ action: SettingsAction) -> Bool {
        ui.targets.contains { $0.target == .settings(action) }
    }

    @Test func settingsReplaceTheListWhenOpen() async throws {
        let ui = try await mounted(settingsOpen: true, model: SettingsModel.demo(route: .main),
                               ready: { ui in self.has(ui, .back) && !ui.nativeRegions.isEmpty }).ui
        let targets = ui.targets.map(\.target)
        #expect(targets.contains(.settings(.back)))
        #expect(targets.contains(.settings(.toggleEnabled)))
        #expect(targets.contains(.settings(.editSlot(SoundSlot(bucket: "claude", moment: .attention)))))
        #expect(!targets.contains(.settings(.open)), "the gear belongs to the list's header")
        #expect(ui.nativeRegions.map(\.kind) == [.drag], "the volume strip")
    }

    @Test func activeRecoveryDrawsItsActionsBelowTheSettingsPage() async throws {
        let model = SettingsModel.demo(route: .general)
        let ui = try await mounted(settingsOpen: true, model: model, recovery: .codexTerminalClosed,
                               ready: { ui in ui.targets.contains { $0.target.isJumpRecoveryAction } }).ui
        let actions = ui.targets.filter { $0.target.isJumpRecoveryAction }
        let pageBottom = ui.notch.height + model.pageHeight
        #expect(Set(actions.map(\.target)) == [.resumeClosedSession, .retryJump, .dismissJumpRecovery])
        #expect(actions.allSatisfy {
            $0.rect.minY >= pageBottom && $0.rect.maxY <= pageBottom + Metrics.jumpRecoveryHeight
        })
    }

    @Test func aSilentSlotOffersNoPlayButton() async throws {
        let playable = SoundSlot(bucket: "claude", moment: .attention)
        let ui = try await mounted(settingsOpen: true, model: SettingsModel.demo(route: .main),
                               ready: { ui in self.has(ui, .playSlot(playable)) }).ui
        let targets = ui.targets.map(\.target)
        let silent = SoundSlot(bucket: "other", moment: .error)
        #expect(targets.contains(.settings(.editSlot(silent))), "the row still opens its picker")
        #expect(!targets.contains(.settings(.playSlot(silent))))
        #expect(targets.contains(.settings(.playSlot(playable))))
    }

    @Test func thePickerPublishesItsFieldAndListRegion() async throws {
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        let ui = try await mounted(settingsOpen: true, model: SettingsModel.demo(route: .picker(slot), tab: .builtin),
                               ready: { ui in !ui.nativeRegions.isEmpty && ui.listRegion != nil }).ui
        #expect(ui.nativeRegions.map(\.kind) == [.text])
        #expect(ui.targets.map(\.target).contains(.settings(.tab(.search))))
        #expect(ui.listRegion != nil, "settings publish the list's visible region so scrolled-out rows are not hittable")
    }

    // The gear is the control for the absence of regions: the island delivers targets and native
    // regions from one update, so regions that were going to arrive have arrived with it.
    @Test func theListShowsTheGearAndNoNativeRegionsWhenSettingsAreClosed() async throws {
        let ui = try await mounted(settingsOpen: false, model: SettingsModel.demo(route: .main),
                               ready: { ui in self.has(ui, .open) }).ui
        let targets = ui.targets.map(\.target)
        #expect(targets.contains(.settings(.open)))
        #expect(!targets.contains(.settings(.back)))
        #expect(ui.nativeRegions.isEmpty)
    }

    // A fresh mount of this state publishes nothing, so there is nothing to wait for. The mount starts
    // with settings closed and the gear showing; once the gear is gone, the update that removed it
    // is the one read, because `targets` is set in one assignment.
    @Test func withoutAModelOpenSettingsDrawNothingAndNoControls() async throws {
        let mount = try await mounted(settingsOpen: false, model: nil, ready: { ui in self.has(ui, .open) })
        mount.ui.settingsOpen = true
        try await mainActorWait { !self.has(mount.ui, .open) }
        #expect(mount.ui.targets.isEmpty)
        withExtendedLifetime(mount) {}
    }

    @Test func theHoveredTargetLightsItsControl() {
        let ui = IslandUI()
        ui.hovered = .settings(.back)
        #expect(ui.isHot(.back))
        #expect(!ui.isHot(.toggleEnabled))
        ui.hovered = nil
        #expect(!ui.isHot(.back))
    }
}

// MARK: - A real panel

/// The panel and its hosted view as `show()` builds them, never ordered on screen. A headless
/// panel cannot become key, so key promotion is read from `keyAllowed` and `keyRequests`.
@MainActor
@Suite struct SettingsWindowTests {
    @MainActor private struct Rig {
        let controller: IslandController
        let pointer = PointerBox()
        let output = RecordingOutput()
        /// The island's delayed closes, held until a test fires them: no wall-clock timer decides these tests.
        let closes = CloseQueue()

        var panel: IslandPanel { controller.islandPanel! }
        var ui: IslandUI { controller.ui }
        var model: SettingsModel { controller.settingsModel! }

        init() {
            _ = TestEnv.support
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            controller = c
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
            let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                           legacySound: { true })
            c.soundStore = store
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: store, library: library, output: output)
            let pointer = pointer
            c.pointerLocation = { pointer.location }
            let closes = closes
            c.scheduleClose = { _, work in closes.add(work) }
            c.buildWindow()
            c.islandPanel?.ordersFront = false
            pointer.location = away
        }

        /// Far from every screen: the pointer is outside the island.
        nonisolated static let farAway = NSPoint(x: -5000, y: -5000)
        var away: NSPoint { Self.farAway }
        /// A point in the island's header band, inside the body.
        var inside: NSPoint { NSPoint(x: panel.frame.midX, y: panel.frame.maxY - 8) }

        /// A window point for island coordinates `(x, y)` (top-left origin).
        func windowPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let v = panel.contentView!
            return v.convert(CGPoint(x: x, y: v.isFlipped ? y : v.bounds.height - y), to: nil)
        }
    }

    private final class PointerBox { var location = Rig.farAway }

    /// Delayed closes that were scheduled and not cancelled since. `fire()` runs them now.
    private final class CloseQueue {
        private var works: [DispatchWorkItem] = []
        func add(_ work: DispatchWorkItem) { works.append(work) }
        var pending: Int { works.filter { !$0.isCancelled }.count }
        func fire() {
            let due = works.filter { !$0.isCancelled }
            works = []
            for work in due { work.perform() }
        }
    }

    // The model is built on the first gear press.

    @Test func theModelIsBuiltOnTheFirstGearPressNotAtLaunch() {
        let rig = Rig()
        #expect(rig.controller.settingsModel == nil)
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        #expect(rig.controller.settingsModel != nil)
        #expect(rig.ui.settingsOpen)
        let first = rig.model
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.settings(.open))
        #expect(rig.model === first, "built once")
    }

    @Test func theSettingsPageDrawsWithItsModelAfterTheFirstGearPress() async throws {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.ui.settingsModel == nil, "nothing is built before the press")
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsModel === rig.controller.settingsModel)
        let host = rig.panel.contentView!
        try await mainActorWait {
            host.layoutSubtreeIfNeeded()
            return rig.ui.targets.map(\.target).contains(.settings(.back))
        }
        #expect(rig.ui.targets.map(\.target).contains(.settings(.back)), "the mounted page received its model and published its controls")
        #expect(!rig.ui.targets.map(\.target).contains(.settings(.open)), "the list's gear is gone")
    }

    // Key promotion.

    @Test func aGearClickOnAHoverOpenedIslandPromotesItToKey() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .hover)
        #expect(!rig.panel.keyAllowed)
        #expect(rig.panel.keyRequests == 0)
        rig.controller.perform(.settings(.open))
        #expect(rig.panel.keyAllowed, "a click-opened island may be key")
        #expect(rig.panel.keyRequests == 1, "and the panel was asked to become key")
        #expect(rig.panel.canBecomeKey)
    }

    @Test func aClickOpenedIslandIsAskedForKeyOnceByTheOpenItself() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.panel.keyAllowed && rig.panel.keyRequests == 1)
        rig.controller.perform(.settings(.open))
        #expect(rig.panel.keyRequests == 1, "already key-capable: no second request")
    }

    @Test func aPassiveJumpRecoveryOpenTakesNoKeyButTheGearPressDoes() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .jumpRecovery)
        #expect(!rig.panel.keyAllowed, "the passive open itself never takes key")
        #expect(rig.panel.keyRequests == 0)
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.panel.keyAllowed, "the gear is an explicit click")
        #expect(rig.panel.keyRequests == 1)
    }

    @Test func aClickInTheSearchFieldMakesThePanelKeyFirst() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.ui.nativeRegions = [NativeRegion(kind: .text, rect: CGRect(x: 300, y: 100, width: 200, height: 24)),
                                NativeRegion(kind: .drag, rect: CGRect(x: 300, y: 200, width: 200, height: 12))]
        let field = rig.windowPoint(350, 110)

        // Key allowed but lost (the file chooser took it): the click asks for it back.
        var before = rig.panel.keyRequests
        #expect(rig.controller.passesToNativeView(inWindow: field))
        #expect(rig.panel.keyRequests == before + 1)

        // Key not allowed at all: the click promotes first.
        rig.panel.keyAllowed = false
        before = rig.panel.keyRequests
        #expect(rig.controller.passesToNativeView(inWindow: field))
        #expect(rig.panel.keyAllowed)
        #expect(rig.panel.keyRequests == before + 1)

        // A drag strip has no caret to protect.
        before = rig.panel.keyRequests
        #expect(rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 205)))
        #expect(rig.panel.keyRequests == before)
    }

    // A body click after the chooser took key.

    @Test func aBodyClickAsksForKeyBackWhenSettingsAreOpenAndKeyWasLost() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        let before = rig.panel.keyRequests
        #expect(!rig.panel.isKeyWindow, "headless: the panel is never actually key")
        rig.controller.click(inWindow: rig.windowPoint(300, 200), timestamp: ProcessInfo.processInfo.systemUptime + 5, clickCount: 1)
        #expect(rig.panel.keyRequests == before + 1)
    }

    @Test func aBodyClickDoesNotAskForKeyWhenSettingsAreClosedOrKeyIsNotAllowed() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        let before = rig.panel.keyRequests
        rig.controller.click(inWindow: rig.windowPoint(300, 200), timestamp: 100, clickCount: 1)
        #expect(rig.panel.keyRequests == before, "settings closed")

        let denied = Rig()
        denied.controller.set(.expanded, opener: .click)
        denied.controller.perform(.settings(.open))
        denied.panel.keyAllowed = false
        let requested = denied.panel.keyRequests
        denied.controller.click(inWindow: denied.windowPoint(300, 200), timestamp: 100, clickCount: 1)
        #expect(denied.panel.keyRequests == requested, "not key-capable")
    }

    // Native pass-through on the real host.

    @Test func aMouseDownInATextRegionPassesThroughAndOutsideItDoesNot() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.ui.nativeRegions = [NativeRegion(kind: .text, rect: CGRect(x: 300, y: 100, width: 200, height: 24))]
        #expect(rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 110)))
        #expect(!rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 160)))
        #expect(!rig.controller.passesToNativeView(inWindow: rig.windowPoint(100, 110)))
    }

    @Test func nothingPassesThroughWhileSettingsAreClosed() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.ui.nativeRegions = [NativeRegion(kind: .text, rect: CGRect(x: 300, y: 100, width: 200, height: 24))]
        #expect(!rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 110)))
    }

    @Test func appearanceClipsTheLightStripWhileFinderKeepsItsTextRegion() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.appearance)))
        let list = CGRect(x: 300, y: 180, width: 200, height: 80)
        rig.ui.listRegion = list
        rig.ui.nativeRegions = [NativeRegion(kind: .drag, rect: CGRect(x: 300, y: 168, width: 200, height: 30))]
        #expect(rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 190)))
        #expect(!rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 175)))

        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.model.route == .appearance && !rig.ui.settingsOpen)
        rig.ui.finderOpen = true
        rig.ui.listRegion = list
        rig.ui.nativeRegions = [NativeRegion(kind: .text, rect: CGRect(x: 300, y: 100, width: 200, height: 24))]
        #expect(rig.controller.passesToNativeView(inWindow: rig.windowPoint(350, 110)))
    }

    // Holds and the leave timer.

    @Test func aHoldThatEndsWithThePointerOutsideCollapsesTheIsland() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.model.setTextFocused(true)
        rig.pointer.location = rig.inside
        rig.controller.refreshPointer()
        #expect(rig.ui.hovering)

        rig.pointer.location = rig.away
        rig.controller.refreshPointer()
        #expect(!rig.ui.hovering)
        rig.closes.fire()
        #expect(rig.ui.mode != .collapsed, "text focus holds the island open")

        rig.model.setTextFocused(false)
        rig.closes.fire()
        #expect(rig.ui.mode == .collapsed, "the hold ended with the pointer outside: the leave timer ran")
        #expect(!rig.ui.settingsOpen)
    }

    @Test func leavingWithoutAHoldClosesTheIsland() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.pointer.location = rig.inside
        rig.controller.refreshPointer()
        rig.pointer.location = rig.away
        rig.controller.refreshPointer()
        #expect(rig.closes.pending > 0, "leaving schedules the close")
        rig.closes.fire()
        #expect(rig.ui.mode == .collapsed)
    }

    // Losing key (Cmd-Tab) drops the field's hold.

    @Test func resigningKeyEndsTheTextHoldAndTheLeaveCloseRuns() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.model.setTextFocused(true)
        #expect(rig.model.holdsOpen)
        rig.panel.resignKey()
        #expect(!rig.model.textFocused)
        #expect(!rig.model.holdsOpen)
        rig.closes.fire()
        #expect(rig.ui.mode == .collapsed, "the pointer is away, so the island closes after Cmd-Tab")
    }

    @Test func resigningKeyKeepsADragHoldAndChangesNothingWithSettingsClosed() {
        let rig = Rig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.sounds)))
        rig.model.dragVolume(.began, 0.5)
        rig.panel.resignKey()
        #expect(rig.model.dragging, "only the text focus goes with key")

        let plain = Rig()
        plain.controller.set(.expanded, opener: .click)
        plain.panel.resignKey()
        #expect(plain.ui.mode == .expanded)
    }
}

// MARK: - The picker's check mark

@Suite struct SettingsTickTests {
    private let slot = SoundSlot(bucket: "other", moment: .finished)

    @Test func aSlotOnItsDefaultTicksNoToneRow() {
        let model = SettingsModel.demo(route: .picker(slot))
        #expect(model.usesDefault(slot))
        #expect(!model.isTicked(.builtin("system/Bottle"), in: slot), "Bottle is the default, but only Default is ticked")
        #expect(!model.isTicked(.none, in: slot))
    }

    @Test func anExplicitChoiceTicksItsOwnRowOnly() {
        let model = SettingsModel.demo(route: .picker(slot))
        model.perform(.choose(.builtin("system/Bottle")))
        #expect(!model.usesDefault(slot), "an explicit pick of the same tone is no longer the default")
        #expect(model.isTicked(.builtin("system/Bottle"), in: slot))
        #expect(!model.isTicked(.builtin("system/Pop"), in: slot))
    }

    @Test func noneIsTickedOnlyWhenChosen() {
        let silent = SoundSlot(bucket: "other", moment: .error)
        let model = SettingsModel.demo(route: .picker(silent))
        #expect(model.isTicked(.none, in: silent))
        #expect(!model.isTicked(.builtin("system/Funk"), in: silent))
    }
}

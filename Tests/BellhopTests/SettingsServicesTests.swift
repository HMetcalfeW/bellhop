import AppKit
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
        let output = RecordingOutput()

        var model: SettingsModel { controller.settingsModel! }
        var ui: IslandUI { controller.ui }

        init(wired: Bool = true) {
            _ = TestEnv.support
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []))
            controller = c
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
            let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                           legacySound: { true })
            c.soundStore = store
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: store, library: library, output: output)
            let (menus, hookRuns) = (menus, hookRuns)
            c.presentSettingsMenu = { menus.value.append($0) }
            c.runHooks = { command, _ in hookRuns.value.append(command) }
            c.set(.expanded, opener: .click)
            if wired { c.wireSettings() }
        }
    }

    // The gear opens settings; right-click keeps the menu.

    @Test func theGearOpensSettingsAndPopsNoMenu() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.model.route == .main)
        #expect(rig.menus.value.isEmpty)
        #expect(rig.ui.mode == .expanded, "nothing in settings closes the island")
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

    @Test func closingTheIslandClosesSettingsKeepsTheRouteAndTheGearComesBack() {
        let rig = Rig()
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.editSlot(slot)))
        rig.model.setTextFocused(true)
        rig.controller.set(.collapsed)
        #expect(!rig.ui.settingsOpen)
        #expect(!rig.model.textFocused, "islandClosed dropped the focus")
        #expect(rig.model.route == .picker(slot), "the place is kept")

        rig.controller.set(.expanded, opener: .click)
        #expect(!rig.ui.settingsOpen, "reopening shows the list until the gear is pressed")
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.model.route == .picker(slot))
    }

    @Test func aHoverOpenedIslandOpensSettingsToo() {
        let rig = Rig()
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .hover)
        rig.controller.perform(.settings(.open))
        #expect(rig.ui.settingsOpen)
        #expect(rig.ui.mode == .expanded)
    }

    @Test func theSettingsBodyIsTheOneFixedSize() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        let size = Metrics.bodySize(.expanded, rig.ui, [], [])
        #expect(size.height == rig.ui.notch.height + SettingsLayout.height)
    }

    // Keys while settings are open.

    @Test func escapeClosesTheIslandFromSettings() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.controller.handle(.close)
        #expect(rig.ui.mode == .collapsed)
        #expect(!rig.ui.settingsOpen)
    }

    @Test func theRowKeysAreOffInSettings() {
        let rig = Rig()
        rig.ui.targets = [TargetFrame(target: .installHooks, rect: CGRect(x: 10, y: 40, width: 300, height: 40))]
        rig.ui.hovered = .installHooks

        rig.controller.handle(.activate)
        #expect(rig.hookRuns.value == ["install"], "the highlighted row runs while the list shows")

        rig.controller.perform(.settings(.open))
        rig.ui.hovered = .installHooks
        for action in [KeyAction.activate, .jumpIndex(0), .move(1)] { rig.controller.handle(action) }
        #expect(rig.hookRuns.value == ["install"], "no row key reaches the list under settings")
        #expect(rig.ui.mode == .expanded)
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
}

// MARK: - The mount in the island

@MainActor
@Suite struct SettingsMountTests {
    /// `IslandView` drawn live in an off-screen window, as the controller hosts it.
    private func mounted(settingsOpen: Bool, model: SettingsModel?) -> IslandUI {
        _ = TestEnv.support
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        ui.settingsOpen = settingsOpen
        let size = Metrics.panelSize(notch: ui.notch)
        let root = IslandView(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                              history: HistoryStore(preview: []), ui: ui)
            .environment(\.settingsModel, model)
            .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return ui
    }

    @Test func settingsReplaceTheListWhenOpen() {
        let ui = mounted(settingsOpen: true, model: SettingsModel.demo(route: .main))
        let targets = ui.targets.map(\.target)
        #expect(targets.contains(.settings(.back)))
        #expect(targets.contains(.settings(.toggleEnabled)))
        #expect(targets.contains(.settings(.editSlot(SoundSlot(bucket: "claude", moment: .attention)))))
        #expect(!targets.contains(.settings(.open)), "the gear belongs to the list's header")
        #expect(ui.nativeRegions.map(\.kind) == [.drag], "the volume strip")
    }

    @Test func thePickerPublishesItsFieldAndListRegion() {
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        let ui = mounted(settingsOpen: true, model: SettingsModel.demo(route: .picker(slot), tab: .builtin))
        #expect(ui.nativeRegions.map(\.kind) == [.text])
        #expect(ui.targets.map(\.target).contains(.settings(.tab(.search))))
        #expect(ui.listRegion != nil, "settings publish the list's visible region so scrolled-out rows are not hittable")
    }

    @Test func theListShowsTheGearAndNoNativeRegionsWhenSettingsAreClosed() {
        let ui = mounted(settingsOpen: false, model: SettingsModel.demo(route: .main))
        let targets = ui.targets.map(\.target)
        #expect(targets.contains(.settings(.open)))
        #expect(!targets.contains(.settings(.back)))
        #expect(ui.nativeRegions.isEmpty)
    }

    @Test func withoutAModelOpenSettingsDrawNothingAndNoControls() {
        let ui = mounted(settingsOpen: true, model: nil)
        #expect(ui.targets.isEmpty)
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

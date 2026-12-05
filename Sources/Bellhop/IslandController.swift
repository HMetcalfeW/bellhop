import AppKit
import ServiceManagement
import SwiftUI

final class IslandPanel: NSPanel {
    weak var controller: IslandController?

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isFloatingPanel = true
        acceptsMouseMovedEvents = true
    }

    // Never take keyboard focus: the user keeps typing in their terminal.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // Allow sitting over the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Clicks are routed here, not through SwiftUI: on a non-key panel every click is a
    /// "first mouse" click, which SwiftUI gestures don't reliably receive.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            controller?.click(inWindow: event.locationInWindow)
        case .rightMouseDown:
            if let v = contentView { controller?.showMenu(with: event, in: v) }
        case .scrollWheel:
            super.sendEvent(event)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.controller?.refreshPointer() }
        default:
            super.sendEvent(event)
        }
    }
}

final class IslandHostingView: NSHostingView<IslandView> {
    weak var controller: IslandController?
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { controller?.showMenu(with: event, in: self) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { controller?.pointer(inWindow: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { controller?.pointer(inWindow: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { controller?.pointer(inWindow: nil) }

    /// A window point in the top-left-origin "island" space.
    func islandPoint(fromWindow p: NSPoint) -> CGPoint {
        let v = convert(p, from: nil)
        return CGPoint(x: v.x, y: isFlipped ? v.y : bounds.height - v.y)
    }
}

final class IslandController: NSObject {
    let store: SessionStore
    let history: HistoryStore
    let ui = IslandUI()

    private var panel: IslandPanel!
    private var host: IslandHostingView!
    private var centerX: CGFloat = 0
    private var screenTop: CGFloat = 0
    private var monitors: [Any] = []
    private var collapseWork: DispatchWorkItem?
    private var peekWork: DispatchWorkItem?
    private var openWork: DispatchWorkItem?
    private var shrinkWork: DispatchWorkItem?

    /// What the view last reported: the island's frame and the mode actually shown.
    private var frameSize = CGSize.zero
    private var shown: IslandMode = .collapsed
    private var targetWindow = CGSize.zero
    /// Hover-to-open only fires after the pointer has been outside since the last collapse.
    private var hoverArmed = true

    init(store: SessionStore, history: HistoryStore) {
        self.store = store
        self.history = history
        super.init()
    }

    func show() {
        panel = IslandPanel(frame: NSRect(x: 0, y: 0, width: 200, height: 32))
        panel.controller = self
        host = IslandHostingView(rootView: IslandView(store: store, history: history, ui: ui))
        host.controller = self
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        ui.onFrame = { [weak self] size, mode in self?.frameReported(size, mode) }
        ui.hooksInstalled = Hooks.isInstalled()
        layout()
        panel.orderFrontRegardless()
        installMonitors()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        store.onTransition = { [weak self] s, old in self?.transition(s, from: old) }
    }

    // MARK: Geometry

    @objc private func screensChanged() { layout() }

    private func layout() {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
        let f = screen.frame
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let width = f.width - left.width - right.width
            ui.notch = CGSize(width: width, height: screen.safeAreaInsets.top)
            ui.hasNotch = true
            centerX = f.minX + left.width + width / 2
        } else {
            // No notch (external display): draw a slim pill of menu-bar height.
            ui.notch = CGSize(width: 180, height: max(24, f.maxY - screen.visibleFrame.maxY))
            ui.hasNotch = false
            centerX = f.midX
        }
        screenTop = f.maxY
        setWindow(panel.frame.size)
    }

    private func setWindow(_ size: CGSize) {
        panel.setFrame(
            NSRect(x: centerX - size.width / 2, y: screenTop - size.height, width: size.width, height: size.height),
            display: true
        )
    }

    /// The view tells us how big the island wants to be. Grow the window at once;
    /// shrink it only after the spring has mostly settled, and only if nothing newer arrived.
    private func frameReported(_ size: CGSize, _ mode: IslandMode) {
        frameSize = size
        shown = mode
        let target = Metrics.windowSize(for: size, mode)
        targetWindow = target
        let cur = panel.frame.size
        let grown = CGSize(width: max(cur.width, target.width), height: max(cur.height, target.height))
        if grown != cur { setWindow(grown) }
        shrinkWork?.cancel()
        if grown != target {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.targetWindow == target else { return }
                self.setWindow(target)
                self.refreshPointer()
            }
            shrinkWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
        refreshPointer()
    }

    /// The island body in "island" space (top-left origin, window-wide).
    private var bodyRect: CGRect {
        CGRect(x: (host.bounds.width - frameSize.width) / 2, y: 0, width: frameSize.width, height: frameSize.height)
    }

    // MARK: Mouse

    private func installMonitors() {
        // Global monitors only see clicks that go to other apps, i.e. outside the island.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            guard let self, self.ui.mode != .collapsed else { return }
            self.set(.collapsed)
        }) {
            monitors.append(m)
        }
    }

    /// The smallest target under the point, ignoring rows scrolled out of the list.
    private func hit(_ p: CGPoint) -> IslandTarget? {
        var best: TargetFrame?
        for t in ui.targets where t.rect.contains(p) {
            if shown == .expanded, t.target != .toggle, let r = ui.listRegion, !r.contains(p) { continue }
            if let b = best, b.rect.width * b.rect.height <= t.rect.width * t.rect.height { continue }
            best = t
        }
        return best?.target
    }

    func click(inWindow loc: NSPoint) {
        let p = host.islandPoint(fromWindow: loc)
        if let t = hit(p) {
            perform(t)
            return
        }
        let inBody = bodyRect.contains(p)
        if shown == .collapsed {
            if inBody { toggle() }
        } else if !inBody {
            set(.collapsed)  // the shadow margin
        }
    }

    private func perform(_ t: IslandTarget) {
        switch t {
        case .toggle:
            toggle()
        case .jump(let id):
            guard let s = store.sessions[id] else { return }
            jump(s)
        case .resume(let id):
            guard let h = history.entries.first(where: { $0.id == id }) else { return }
            set(.collapsed)
            Jumper.resume(h)
        case .installHooks:
            installHooks()
        }
    }

    func pointer(inWindow loc: NSPoint?) {
        pointer(loc.map { host.islandPoint(fromWindow: $0) })
    }

    func refreshPointer() {
        guard host != nil else { return }
        let p = host.islandPoint(fromWindow: panel.mouseLocationOutsideOfEventStream)
        pointer(host.bounds.contains(p) ? p : nil)
    }

    private func pointer(_ p: CGPoint?) {
        let inside = p.map { bodyRect.contains($0) } ?? false
        let target = (p != nil && shown != .collapsed) ? hit(p!) : nil
        if ui.hovered != target { ui.hovered = target }
        if !inside { hoverArmed = true }
        if inside != ui.hovering {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { ui.hovering = inside }
            if inside {
                collapseWork?.cancel()
                peekWork?.cancel()
            } else if ui.mode != .collapsed {
                scheduleCollapse(after: ui.mode == .expanded ? 0.5 : 1.5)
            }
        }
        updateHoverOpen()
    }

    /// While collapsed, a pointer that stays inside for 0.3s opens the island.
    private func updateHoverOpen() {
        guard ui.hovering, ui.mode == .collapsed, Prefs.hoverOpen, hoverArmed else {
            openWork?.cancel()
            openWork = nil
            return
        }
        guard openWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.openWork = nil
            guard self.ui.hovering, self.ui.mode == .collapsed, self.hoverArmed else { return }
            self.set(.expanded)
        }
        openWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func set(_ mode: IslandMode) {
        collapseWork?.cancel()
        if mode != .peek { peekWork?.cancel() }
        if mode == .collapsed {
            if ui.mode != .collapsed { hoverArmed = false }
        } else {
            openWork?.cancel()
            openWork = nil
        }
        if mode == .expanded && ui.mode != .expanded {
            history.refresh()
            ui.hooksInstalled = Hooks.isInstalled()
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) { ui.mode = mode }
    }

    private func scheduleCollapse(after delay: TimeInterval) {
        collapseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.ui.hovering else { return }
            self.set(.collapsed)
        }
        collapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Session transitions

    private func transition(_ s: AgentSession, from old: Phase) {
        let new = s.phase
        let notable = new == .attention || new == .error || (new == .yourTurn && old == .working)
        guard notable else {
            // Whatever we were announcing has been dealt with.
            if ui.mode == .peek, ui.peekID == s.id, !ui.hovering { set(.collapsed) }
            return
        }
        if Prefs.sound { Chime.play(new == .attention ? .attention : .done) }
        guard ui.mode != .expanded else { return }

        ui.peekID = s.id
        set(.peek)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ui.mode == .peek, !self.ui.hovering else { return }
            self.set(.collapsed)
        }
        peekWork?.cancel()
        peekWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (new == .attention ? 8 : 4), execute: work)
    }

    // MARK: Actions

    func toggle() { set(ui.mode == .expanded ? .collapsed : .expanded) }

    func jump(_ s: AgentSession) {
        set(.collapsed)
        Jumper.jump(to: s)
    }

    func installHooks() {
        Hooks.run("install")
        ui.hooksInstalled = Hooks.isInstalled()
    }

    // MARK: Menu

    func showMenu(with event: NSEvent, in view: NSView) {
        ui.hooksInstalled = Hooks.isInstalled()
        let menu = NSMenu()
        menu.autoenablesItems = false

        let title = NSMenuItem(title: "Bellhop", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())

        func item(_ title: String, _ action: Selector, on: Bool? = nil, enabled: Bool = true) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.isEnabled = enabled
            if let on { i.state = on ? .on : .off }
            menu.addItem(i)
        }

        item(ui.hooksInstalled ? "Reinstall Claude Code Hooks" : "Install Claude Code Hooks", #selector(menuInstall))
        item("Remove Claude Code Hooks", #selector(menuUninstall), enabled: ui.hooksInstalled)
        menu.addItem(.separator())
        item("Chime When Agents Need You", #selector(menuSound), on: Prefs.sound)
        item("Open on Hover", #selector(menuHover), on: Prefs.hoverOpen)
        item("Open at Login", #selector(menuLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        item("Quit Bellhop", #selector(menuQuit))

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func menuInstall() { installHooks() }

    @objc private func menuUninstall() {
        Hooks.run("uninstall")
        ui.hooksInstalled = Hooks.isInstalled()
    }

    @objc private func menuSound() { Prefs.sound.toggle() }

    @objc private func menuHover() { Prefs.hoverOpen.toggle() }

    @objc private func menuLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Bellhop: login item: \(error)")
        }
    }

    @objc private func menuQuit() { NSApp.terminate(nil) }
}

// MARK: - Small helpers

enum Prefs {
    static var hoverOpen: Bool {
        get { UserDefaults.standard.bool(forKey: "hoverOpen") }
        set { UserDefaults.standard.set(newValue, forKey: "hoverOpen") }
    }

    static var sound: Bool {
        get { UserDefaults.standard.bool(forKey: "sound") }
        set { UserDefaults.standard.set(newValue, forKey: "sound") }
    }
}

enum Chime {
    enum Kind { case attention, done }

    static func play(_ kind: Kind) {
        guard let sound = NSSound(named: kind == .attention ? "Glass" : "Tink") else { return }
        sound.volume = kind == .attention ? 0.4 : 0.25
        sound.play()
    }
}

enum Hooks {
    static func isInstalled() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains("bellhop-hook")
    }

    @discardableResult
    static func run(_ command: String) -> Int32 {
        let p = Process()
        p.executableURL = Paths.hookBinary
        p.arguments = [command]
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            NSLog("Bellhop: \(command) hooks failed: \(error)")
            return -1
        }
    }
}

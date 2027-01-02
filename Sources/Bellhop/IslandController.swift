import AppKit
import BellhopSupport
import os
import ServiceManagement
import SwiftUI

/// What caused the island to open. Logged with the time to first frame.
enum Opener: String {
    case click, hover, hotKey, peek, jumpRecovery, notice
    /// A context menu opened Finder. The Finder can take focus without claiming an approval card.
    case menu
    /// The island opened itself at launch because nothing is connected yet. Never takes the keyboard.
    case launch
    /// Bellhop was opened again while it was running (Finder, Spotlight, `open -a Bellhop`). Never takes the keyboard.
    case reopen
}

class IslandPanel: NSPanel {
    private var priorPhoneSharing: NSWindow.SharingType?
    private var restorePhoneSharing: DispatchWorkItem?

    func protectPhoneDetails(_ on: Bool) {
        restorePhoneSharing?.cancel()
        if on {
            if priorPhoneSharing == nil { priorPhoneSharing = sharingType }
            sharingType = .none
        } else if priorPhoneSharing != nil {
            // Keep capture disabled while the departing settings page finishes fading out.
            let work = DispatchWorkItem { [weak self] in
                guard let self, let prior = self.priorPhoneSharing else { return }
                self.sharingType = prior
                self.priorPhoneSharing = nil
                self.restorePhoneSharing = nil
            }
            restorePhoneSharing = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.contentOutDuration + Motion.contentInDuration,
                                          execute: work)
        }
    }

    weak var controller: IslandController?

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isFloatingPanel = true
        // Must come after isFloatingPanel: setting that resets level to .floating (3), under the menu bar.
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        acceptsMouseMovedEvents = true
    }

    /// True only while the island is open and a click or the hot key opened it. Otherwise the
    /// panel never takes keyboard focus and the user keeps typing in their terminal.
    var keyAllowed = false
    override var canBecomeKey: Bool { keyAllowed }
    /// How many times the controller asked for key. A headless panel never becomes key, so tests read this.
    private(set) var keyRequests = 0
    /// Tests turn this off so a headless run never puts the panel on screen.
    var ordersFront = true
    /// The last ordering asked of the panel, so tests can tell "stays up" from "taken down".
    private(set) var lastOrdering: Ordering?
    enum Ordering { case front, out }
    override func orderFrontRegardless() {
        lastOrdering = .front
        if ordersFront { super.orderFrontRegardless() }
    }
    override func orderOut(_ sender: Any?) {
        lastOrdering = .out
        super.orderOut(sender)
    }
    override func makeKey() {
        keyRequests += 1
        super.makeKey()
    }
    override func becomeKey() {
        super.becomeKey()
        controller?.panelBecameKey()
    }
    /// Cmd-Tab, a click in another app or the file chooser took key: typing focus is gone with it.
    override func resignKey() {
        super.resignKey()
        controller?.panelResignedKey()
    }
    override var canBecomeMain: Bool { false }
    // Allow sitting over the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Clicks are routed here, not through SwiftUI: on a non-key panel every click is a
    /// "first mouse" click, which SwiftUI gestures don't reliably receive.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if InteractionPolicy.isMenuClick(type: event.type, modifiers: event.modifierFlags) {
                if let v = contentView { controller?.showMenu(with: event, in: v) }
            } else if controller?.passesToNativeView(inWindow: event.locationInWindow) == true {
                super.sendEvent(event)
            } else {
                controller?.click(inWindow: event.locationInWindow, timestamp: event.timestamp, clickCount: event.clickCount)
            }
        case .keyDown:
            if controller?.handleShareCountsShortcut(event) == true { return }
            let code = Int(event.keyCode)
            let action = KeyPolicy.action(keyCode: code, characters: event.charactersIgnoringModifiers,
                                          modifiers: event.modifierFlags)
            if controller?.swallowsRepeat(keyCode: code, isRepeat: event.isARepeat) == true { return }
            let composing = (firstResponder as? NSTextView)?.hasMarkedText() == true
            if controller?.keyGoesToField(keyCode: code, action: action, composing: composing) == true {
                super.sendEvent(event)
            } else {
                controller?.key(keyCode: code, characters: event.charactersIgnoringModifiers,
                                modifiers: event.modifierFlags, isRepeat: event.isARepeat)
            }
        case .keyUp:
            controller?.endPromptKeyPress(keyCode: Int(event.keyCode))
            super.sendEvent(event)
        case .scrollWheel:
            controller?.noteScroll()
            super.sendEvent(event)
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.scrollSettle) { [weak self] in self?.controller?.refreshPointer() }
        default:
            super.sendEvent(event)
        }
    }
}

final class IslandHostingView: NSHostingView<AnyView> {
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

    // Enter and exit may belong to SwiftUI's own tracking areas; only ours counts. Never read
    // `trackingArea` in mouseMoved: AppKit raises for events that are not tracking events.
    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === tracking else { return }
        controller?.refreshPointer()
    }

    override func mouseMoved(with event: NSEvent) { controller?.pointerMovedByUser() }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === tracking else { return }
        controller?.refreshPointer()
    }

    /// A window point in the top-left-origin "island" space.
    func islandPoint(fromWindow p: NSPoint) -> CGPoint {
        let v = convert(p, from: nil)
        return CGPoint(x: v.x, y: isFlipped ? v.y : bounds.height - v.y)
    }
}

/// A weak reference that may cross into a @Sendable closure; it is only read on the main queue.
private struct WeakController: @unchecked Sendable {
    weak var value: IslandController?
}

final class IslandController: NSObject {
    let store: SessionStore
    let history: HistoryStore
    let externalStore: ExternalNoticeStore
    let ui: IslandUI
    let codexHooks: CodexHooks
    let taskUsage: TaskUsage
    let phoneNotifications: PhoneNotifications?
    private let privacyDefaults: UserDefaults?
    private var privacyGeneration = 0
    private var privacyChangedAt: TimeInterval?
    private weak var presentedMenu: NSMenu?
    let newTaskModel = NewTaskModel()
    var startTask: NewTaskModel.Start?
    private var repeatingPromptKeys: Set<Int> = []

    /// Read-only predicate reporting whether an active approval blocks external navigation and suppresses peeks.
    var isApprovalBlockingExternalNavigation: (_ sessionID: String?) -> Bool = { _ in false }
    private func externalActionsBlocked(_ sessionID: String? = nil) -> Bool {
        ui.approval.open != nil || !approvals.requests().isEmpty || isApprovalBlockingExternalNavigation(sessionID)
    }
    /// Whether the island has a rendered external-signal peek view; while false, external alerts chime without opening an empty peek.
    var externalPeekViewReady = false

    /// External actions, replaceable in tests. The defaults (set in `init`) are the real, non-blocking
    /// ones, and each passes what the store knows about the thread (`SessionStore.jumpHints`).
    var runJump: (AgentSession, @escaping (JumpIssue?) -> Void) -> Void = { _, completion in completion(nil) }
    var runResume: (HistoryEntry, @escaping (JumpIssue?) -> Void) -> Void = { _, completion in completion(nil) }
    /// Resumes a live Codex row whose terminal closed, after looking for its TUI once more.
    var runResumeClosed: (AgentSession, @escaping (JumpIssue?) -> Void) -> Void = { _, completion in completion(nil) }
    /// Strict external jump runner; defaults to `Jumper.jumpStrict` over `currentJumpIO()`.
    var runExternalStrictJump: (
        _ session: AgentSession,
        _ isStillValid: @escaping () -> Bool,
        _ isDestinationValid: @escaping (Int32?, ProcessTree.KernelStartTime?, CodexTerminals.Terminal?) -> Bool,
        _ completion: @escaping (StrictJumpResult) -> Void
    ) -> Void = { _, _, _, completion in completion(.unavailable(.tabUnavailable)) }
    /// What those defaults act through; tests replace it to record instead of acting.
    var jumpIO: JumpIO = .live
    /// Stops one session's process for the Agents page's Restart, and says how it ended. The default is
    /// the live engine, which signals a process; tests replace it so nothing is signalled.
    var runStop: (StopRequest, @escaping (StopTarget) -> Bool, @escaping (StopOutcome) -> Void) -> Void = { request, recheck, done in
        SessionStop.stop(request, io: .live, recheck: recheck, completion: done)
    }
    /// What Restart checks before it stops anything; tests replace it so no Automation probe runs.
    var preflightIO: StopPreflightIO = .live
    /// Whether there is a codex command to resume with.
    var codexAvailable: () -> Bool = { JumpIO.live.codexBinary() != nil }
    /// Opens the Automation pane of System Settings and says whether it was handed over.
    var openAutomationSettings: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Runs a delayed close (the island's collapse and a peek's fuse). Tests replace it to fire the close without waiting.
    var scheduleClose: (_ delay: TimeInterval, _ work: DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    /// Runs a `bellhop-hook` subcommand; the completion gets its exit code and output.
    var runHooks: (_ command: String, _ completion: @escaping (Int32, String) -> Void) -> Void = Hooks.run
    /// The Allow and Deny switches' saved values. Tests hand it a private defaults suite.
    var localApproval = LocalApprovalControls.live
    /// What brings an agent's approval hook entry in line with the switches. Tests replace it so
    /// nothing edits a real config.
    lazy var approvalHooks: ApprovalHooking = makeApprovalHooks(run: ApprovalHooks.runner())
    /// Agents with a hook entry change running, and those that must run once more when it ends
    /// because a switch moved meanwhile.
    private var approvalSyncing: Set<AgentID> = []
    private var approvalResync: Set<AgentID> = []
    /// Agents whose switch was saved before their hook status arrived: the entry is synced once it has.
    private var approvalAwaitingHooks: Set<AgentID> = []
    /// Whether each agent's file mentions `bellhop-hook`: the free check, no process. Tests replace it so none reads a real home.
    var hookPresence: () -> HookPresence = HookPresence.live
    /// Which agents look installed on this Mac. A hint for the guide only.
    var detectAgents: () -> Set<AgentID> = { AgentDetection.found() }
    /// The stored `setupDone` flag.
    var setupStore = SetupStore.live
    /// The Codex hooks path the guide shows, with the home directory written as `~`.
    var codexHooksPath: () -> String = {
        SetupInputs.displayPath(CodexHooks.defaultHooksURL(), home: FileManager.default.homeDirectoryForCurrentUser)
    }
    /// The preferences the General page switches. Tests replace them so no login item or default is touched.
    var general = GeneralControls.live
    /// Opens a URL in the user's browser: only ever `AboutInfo.repositoryURL`, never a URL from data.
    var openExternal: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Opens a pull request's page: a URL `PullRequest.parse` or `OpenedPullRequestLink` validated, which
    /// never goes through `openExternal`.
    var openPullRequest: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Puts text on the general pasteboard.
    var copyText: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }
    /// Looks up open pull requests with gh. Nil in tests and snapshots; `App` builds the live one.
    var pullRequests: PullRequestWatcher?
    /// Starts the updated copy and quits this one. Nil until `App` wires the live one, so no test relaunches anything.
    var restartApp: (() -> Void)?
    /// Tries to bind the event socket again. Nil until `App` wires it.
    var retryEventSocket: (() -> Void)?
    /// Tries to bind the external signals socket again. Nil until `App` wires it.
    var retryExternalSocket: (() -> Void)?
    /// Compares this process with the bundle on disk. Nil when the app is not running from a bundle.
    var updateWatch: UpdateWatch?
    /// Bellhop's own updater. Nil in a source build and in tests until one is set: About then has no
    /// Updates group and no update action does anything. Setting it starts following its phase.
    var updates: UpdateModel? {
        didSet { followUpdates(replacingUpdater: oldValue !== updates) }
    }
    private var updatesEpoch = 0
    /// Ends the app. Tests replace it.
    var quitApp: () -> Void = { NSApp.terminate(nil) }
    /// Pops the Bellhop menu up for a right-click. Nil means the system's context menu; tests replace it.
    var presentSettingsMenu: ((NSMenu) -> Void)?
    /// The smart text service the Smart Titles pages talk to. Set by the app before the first gear press.
    var smartText: SmartTextService?
    /// Receives every `.settings` target. Nil until the window is built or `wireSettings()` runs; settings controls do nothing before.
    var settingsAction: ((SettingsAction) -> Void)?
    private var settingsNavigationOpener: IslandTarget?
    /// The settings state the island's settings view reads. Nil until the first gear press (or `wireSettings()`).
    private(set) var settingsModel: SettingsModel?
    /// What the Agents page reads Claude Code's and Codex's settings through. Inert until `App` installs the
    /// live one; set it before `wireSettings()`, which builds the page's model around it.
    var harnessStore: HarnessSettingsStore = .inert
    var chooseStorageFolder: (NSWindow?, @escaping (URL?) -> Void) -> Void = SettingsServices.chooseStorageFolder
    /// Shows a validated folder or file in Finder. Tests replace this.
    var revealInFinder: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    @MainActor var announceStorageCheck: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    /// The local approval requests and the only ways to answer them. The default has no requests and
    /// refuses every decision.
    var approvals = LocalApprovals.none
    /// Runs the redraw that arms the open card. Tests replace it to fire the redraw without waiting.
    var scheduleArm: (_ delay: TimeInterval, _ work: DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    /// The wall clock for the time a card shows. Tests replace it.
    var wallClock: () -> Date = { Date() }

    /// Sound settings, the tone list and the player. Built on first use; `show()` touches them
    /// off the first frame's path. Tests replace them to keep audio out.
    lazy var soundStore = SoundSettingsStore()
    lazy var soundLibrary = SoundLibrary()
    lazy var sounds = SoundPlayer(store: soundStore, library: soundLibrary)

    /// The live system pointer. The test target swaps this (see `TestEnv`) so no run reads the
    /// machine's real cursor; a controller copies it when it is made.
    static var systemPointer: () -> NSPoint = { NSEvent.mouseLocation }
    /// Where the pointer is, in screen coordinates. Tests replace it.
    var pointerLocation: () -> NSPoint = IslandController.systemPointer
    /// Watches events that go to other apps. Tests replace it to run the handlers themselves.
    var addGlobalMonitor: (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any? = { mask, handler in
        NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
    }
    /// The displays macOS reports. The test target swaps this so a run never depends on the machine's screens.
    static var systemDisplays: () -> [DisplayInfo] = { NSScreen.screens.map(DisplayInfo.init) }
    /// The displays the island lays itself out against. Tests replace it.
    var layoutScreens: () -> [DisplayInfo] = IslandController.systemDisplays
    /// An offscreen test panel can exercise arming without appearing in the user's session.
    var approvalWindowOccluded: (IslandPanel, IslandUI) -> Bool = { panel, ui in
        panel.ordersFront && (ui.occluded || !panel.occlusionState.contains(.visible))
    }
    /// Makes the menu bar item for a display without a notch; the argument is its click handler.
    /// Tests replace it so no run adds an item to the real menu bar.
    var makeStatusItem: (@escaping (Bool) -> Void) -> StatusItemPresenting = { StatusBarItem(onClick: $0) }
    /// How the island is presented on the display it lives on.
    private(set) var presentation = Presentation.notch
    /// The menu bar item; present only while the presentation is `.statusItem`.
    private(set) var statusItem: StatusItemPresenting?
    /// Set by `show()`: only the live app adds a menu bar item. Tests turn it on with a fake item.
    var showsStatusItem = false
    private var statusEpoch = 0
    private var presenceTimer: Timer?
    var returnBriefPresence: PresenceSource = SystemPresence()
    private var hideWork: DispatchWorkItem?
    /// Runs the delayed hide of the panel under the menu bar item. Tests replace it to fire the hide without waiting.
    var scheduleHide: (_ delay: TimeInterval, _ work: DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    /// The panel, once `buildWindow()` has run.
    var islandPanel: IslandPanel? { panel }

    private var panel: IslandPanel!
    /// What a card's second on screen is counted against: the panel's own frame and each display's
    /// number and frame. The visible frame is left out, since the Dock changes it.
    private struct Place: Equatable {
        var panel: CGRect
        var displayIDs: [UInt32?]
        var displayFrames: [CGRect]
    }
    /// The place at the last look; nil before the first, which is no move.
    private var seenPlace: Place?
    private var host: IslandHostingView!
    private var centerX: CGFloat = 0
    private var screenTop: CGFloat = 0
    private var monitors: [Any] = []
    private var collapseWork: DispatchWorkItem?
    private var peekWork: DispatchWorkItem?
    /// True while a peek has a close scheduled; a peek held open by the pointer has none.
    var peekFuseArmed: Bool { peekWork != nil }
    private var openWork: DispatchWorkItem?
    var hoverFuseArmed: Bool { openWork != nil }
    /// The screen position where an update widened the collapsed island under a resting pointer.
    private var updateHoverAnchor: CGPoint?
    private var jumpAttempt: UUID?
    private var questionJumpAttempt: UUID?
    private var questionReturnGeneration: UInt64?
    private var signalJumpAttempt: UUID?
    private var runningJump: UUID?
    private var runningJumpCancellation: JumpCancellation?
    var hasRunningJump: Bool { runningJump != nil }
    /// Bound only while `queueJump` is synchronously launching a jump closure, so direct
    /// `runResume` calls outside the island jump queue keep an unscoped `JumpIO`.
    private var dispatchingJumpCancellation: JumpCancellation?
    private var pendingJump: (() -> Void)?
    private var waitingCycle = WaitingSessionCycle()
    private var preserveFinderOnResign = false
    private enum RecoveryPresentation { case afterPeek, passive }
    private var recoveryPresentation: RecoveryPresentation?
    private static let automationSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

    /// The island's frame and the mode actually shown. Set synchronously when the mode changes,
    /// so the hit region is right at once; the view's report keeps it current afterwards.
    private var frameSize = CGSize.zero {
        // A change of size is the island moving under the pointer, which is not the pointer moving.
        didSet { if frameSize != oldValue { arming.islandResized() } }
    }
    private var shown: IslandMode = .collapsed

    private var hover = HoverPolicy()
    /// Whether the island is the user's for approvals: a click or the hot key opened it, or a click on
    /// the card claimed it. It is the only condition in which the card draws buttons or can be answered.
    /// A hover-opened island that took the keyboard for settings, New Task or the finder is not this.
    private(set) var userOpened = false
    private var panelHasKey = false
    private var arming = ApprovalArming()

    /// Test seam: take the island back from the user while the card still shows, the one state that
    /// reaches the `userOpened` guard in `decide` past the view's own check. It only ever revokes.
    func revokeUserOpenedForTests() { userOpened = false }
    /// The request id the user opened by clicking a stub, until it ends.
    private var chosenCard: String?
    private var approvalSessionContexts: [String: UUID] = [:]
    /// A pending notification's request keeps its review checks in the full list.
    private var reviewedPermissions: [String: LocalRequest] = [:]
    private var armWork: DispatchWorkItem?
    /// When the card or its stubs last appeared, disappeared or changed height.
    private var approvalLayoutChangedAt: TimeInterval?
    /// The VoiceOver cursor is on the card now.
    private var voiceOverOnCard = false
    /// When each waiting request first showed.
    private var approvalSeen: [String: Date] = [:]
    /// When each alert-eligible external notice arrived for peek series freshness.
    private(set) var externalPeekArrivalTimes: [ExternalNoticeKey: Date] = [:]
    private var externalStoreEpoch = 0
    private(set) var peekClock = PeekClock()
    /// `systemUptime` of the last open, or of a peek appearing. The row click guard counts from it.
    private var openedAt: TimeInterval?
    /// When the settings page last changed, and when the Turn Off question last opened or moved:
    /// clicks aimed at what was there before are dropped for a moment.
    private var settingsRouteChangedAt: TimeInterval?
    /// Recovery buttons move between the list and editor footers.
    private var recoveryLayoutChangedAt: TimeInterval?
    private var hookQuestionChangedAt: TimeInterval?
    private var phoneQuestionChangedAt: TimeInterval?
    private var agentsQuestionChangedAt: TimeInterval?
    /// The same for the question under a session's Restart.
    private var agentsRestartQuestionChangedAt: TimeInterval?
    private var phoneComparisonShownAt: TimeInterval?
    /// The Phone list scrolled to a test alert's result with no click or key, so its rows moved under the pointer.
    private var phoneListMovedAt: TimeInterval?
    /// A filter or a tab changed which Agent settings rows are under the pointer.
    private var agentsListMovedAt: TimeInterval?
    /// When the event that is about to open the island happened (uptime clock), for the motion log.
    private var triggerTime: TimeInterval?
    private var hasOpened = false
    private let motionLog = Logger(subsystem: "dev.bellhop.app", category: "motion")

    private var lastPointer: CGPoint?
    private var lastPointerOnScreen: CGPoint?
    private var restoredKeyboardSelection: IslandBack?
    private(set) var storageAddition: Task<Void, Never>?
    private(set) var storageReveal: Task<Void, Never>?
    private var manualStorageCheck: (id: UUID, generation: UUID, previousDate: Date?)?
    /// The target under the pointer at the last sample, and when rows last moved under a pointer
    /// that stood still. A click on a session's row soon after is aimed at the row that was there.
    private var targetUnderPointer: IslandTarget?
    private var targetChangedAt: TimeInterval?
    /// Where the pointer stood when the rows last moved under it; moving away from it is a new aim.
    private var changeAnchor: (local: CGPoint?, screen: CGPoint)?
    /// The last scroll event, so rows that moved with a scroll are not mistaken for a reflow.
    private var lastScrollAt: TimeInterval?
    /// Whether the latest read of the pointer found it moved by more than `Motion.reaimDistance`.
    private var pointerReaimed = false

    /// A page change made the island shorter and the pointer is now outside it: leaving does not
    /// close the island until the pointer has been inside again. A click outside, Esc and the hot
    /// key still close it.
    private(set) var leaveHeld = false
    /// What runs and reads each agent's hooks. An agent with none can be listed but never driven.
    /// `setHookDriver` adds one and wires it.
    private(set) var hookDrivers: [AgentID: HookDriving] = [:]
    /// The one copy of the hook state. Agent connections and the first-run guide
    /// read it; `changeHooks` is the only writer, and it copies what changed to the settings model.
    private(set) var sharedHooks = SharedHooks()
    /// Whether the user has seen a session, or had hooks when Bellhop first launched. Decided by `startSetup()`.
    private(set) var setupDone = false
    /// The Open at Login switch as the guide shows it. `setLogin` is its one writer, so the guide, the
    /// General page and the login item itself agree.
    private(set) var login = SetupLogin()
    /// False until `startSetup()`: a controller that never showed does no first-run work.
    private var setupStarted = false
    private var setupLaunch: (stored: Bool?, mayOpen: Bool)?
    private var setupInstalls: Set<AgentID> = []
    private var foundAgents: Set<AgentID> = []

    private var setupAgents: [AgentDescriptor] { SetupGuide.roster { hookDrivers[$0] != nil } }

    init(store: SessionStore, history: HistoryStore, externalStore: ExternalNoticeStore = ExternalNoticeStore(),
         codexHooks: CodexHooks = CodexHooks(), taskUsage: TaskUsage = TaskUsage(),
         phoneNotifications: PhoneNotifications? = nil,
         appearance: IslandAppearance = IslandAppearance(), privacyDefaults: UserDefaults? = nil,
         makeResourceSample: MacResourceMonitor.Factory? = nil, usageMonitoring: MacUsageMonitoring? = nil) {
        self.store = store
        self.history = history
        self.externalStore = externalStore
        self.ui = IslandUI(appearance: appearance)
        self.codexHooks = codexHooks
        self.taskUsage = taskUsage
        self.phoneNotifications = phoneNotifications
        self.privacyDefaults = privacyDefaults
        super.init()
        ui.privacy = IslandPrivacy(defaults: privacyDefaults)
        ui.usageMonitoring = usageMonitoring
        ui.usagePage = { [weak self, weak ui] usage, now, destination in
            if let ui, destination == .macResources {
                return AnyView(UsagePanel(usage: usage, now: now, makeResourceSample: makeResourceSample,
                                          storage: ui.usageMonitoring?.content, storageExpanded: ui.usageStorageExpanded,
                                          storageSort: ui.usageStorageSort, storageSubfolderLimit: ui.usageSubfolderLimit,
                                          storageChoosing: ui.usageStorageChooser != nil, storageConcern: ui.usageStorageConcern,
                                          storageEvidence: ui.usageStorageEvidence, resourceDetailsExpanded: ui.usageResourceDetailsExpanded,
                                          concern: ui.usageConcern(now: now), highlighted: ui.hovered,
                                          storageCheckFinished: { [weak self] in self?.finishManualStorageCheck() },
                                          showsMacResources: true))
            }
            return AnyView(UsagePanel(usage: usage, now: now, sessions: ui?.ordered(store) ?? [],
                                      costDetailsExpanded: ui?.usageCostDetailsExpanded == true,
                                      costDetailsHighlighted: ui?.hovered == .usageCostDetails))
        }
        ui.resolveFinderSelection = { [weak self] query in
            let liveFilter = SessionMatch.liveFilterActive(query)
            self?.restoredKeyboardSelection = nil
            self?.ui.keyHighlighted = liveFilter
            guard liveFilter else { return nil }
            return SessionMatch.find(query, live: self?.ui.ordered(store) ?? [], history: []).first?.target
        }
        // The closures read `runHooks` when they run: tests replace it after `init`.
        setHookDriver(CommandHookDriver(.claude, run: { [weak self] command, done in self?.runHooks(command, done) }),
                      for: .claude)
        setHookDriver(codexHooks, for: .codex)
        setHookDriver(CommandHookDriver(.agy, run: { [weak self] command, done in self?.runHooks(command, done) }),
                      for: .agy)
        followClaudeStatus()
        runJump = { [weak self] session, completion in
            guard let self else { return completion(nil) }
            Jumper.jump(to: session, hints: self.store.jumpHints(for: session), io: self.currentJumpIO(), completion: completion)
        }
        runResume = { [weak self] entry, completion in
            guard let self else { return completion(nil) }
            let hints = self.store.jumpHints(forThread: entry.id, activeAt: entry.lastActive)
            Jumper.resume(entry, hints: hints, io: self.currentJumpIO(), completion: completion)
        }
        runResumeClosed = { [weak self] session, completion in
            guard let self else { return completion(nil) }
            Jumper.resumeClosed(session, hints: self.store.jumpHints(for: session), io: self.currentJumpIO(), completion: completion)
        }
        runExternalStrictJump = { [weak self] session, isStillValid, isDestinationValid, completion in
            guard let self else { return completion(.invalidated) }
            Jumper.jumpStrict(
                to: session,
                hints: self.store.jumpHints(for: session),
                isStillValid: isStillValid,
                isDestinationValid: isDestinationValid,
                io: self.currentJumpIO(),
                completion: completion
            )
        }
        newTaskModel.holdsChanged = { [weak self] in
            guard let self, self.ui.newTaskOpen else { return }
            self.holdsChanged()
        }
        externalStore.onSnapshotSync = { [weak self] in
            self?.reconcileExternalNotices()
        }
    }

    /// The uptime clock; tests replace it to move time without waiting.
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var now: TimeInterval { uptime() }

    func show() {
        refreshHooks(force: false)
        ui.taskUsage = taskUsage
        ui.newTaskModel = newTaskModel
        warmUsage()
        buildWindow()
        showsStatusItem = true
        layout()
        if presentation == .notch { panel.orderFrontRegardless() }
        installMonitors()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        connectStore()
        startReturnPresence(notifications: NSWorkspace.shared.notificationCenter)
        warmUp()
        startSetup()
    }

    func startReturnPresence(notifications: NotificationCenter) {
        sampleReturnPresence()
        presenceTimer = Timer.scheduledTimer(withTimeInterval: Motion.quietCheck, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            self.sampleReturnPresence()
        }
        notifications.addObserver(
            self, selector: #selector(returnBriefWillSleep), name: NSWorkspace.willSleepNotification, object: nil
        )
        notifications.addObserver(
            self, selector: #selector(returnBriefDidWake), name: NSWorkspace.didWakeNotification, object: nil
        )
    }

    func sampleReturnPresence() {
        ui.returnBrief.sample(isAway: returnBriefPresence.isAway(threshold: ReturnBrief.idleThreshold),
                             store: store, external: externalStore)
        refreshStatusItem()
    }

    @objc private func returnBriefWillSleep() {
        ui.returnBrief.willSleep(store: store, external: externalStore)
    }

    @objc private func returnBriefDidWake() {
        sampleReturnPresence()
    }

    /// The panel and its hosted view, laid out but not ordered on screen. `show()` does the rest;
    /// tests call this alone to get a real panel.
    func buildWindow(using suppliedPanel: IslandPanel? = nil) {
        // Before the host exists, so the first report cannot be lost.
        ui.onFrame = { [weak self] size, mode in
            // Not inside the SwiftUI update that produced it.
            guard let self else { return }
            let generation = self.privacyGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.privacyGeneration == generation else { return }
                self.frameReported(size, mode)
            }
        }
        // Rows moving under a resting pointer must move the highlight with them. Hopped out of the
        // SwiftUI update that reported the frames, like the frame report above.
        ui.onTargetsChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshPointer()
                self?.reconcileUsageSelection()
                self?.syncJumpHints()
                self?.syncArming()
            }
        }
        ui.onInvalidBriefInspection = { [weak self] in
            DispatchQueue.main.async { self?.reconcileBriefInspection() }
        }
        ui.onOcclusionChanged = { [weak self] in
            guard let self, self.protectedApproval != nil else { return }
            self.syncArming()
        }
        ui.onApprovalVoiceOver = { [weak self] onCard, byUser in
            guard let self else { return }
            let generation = self.privacyGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.privacyGeneration == generation else { return }
                self.voiceOverMoved(onCard: onCard, byUser: byUser)
            }
        }
        panel = suppliedPanel ?? IslandPanel(frame: NSRect(x: 0, y: 0, width: 200, height: 32))
        panel.controller = self
        panel.ignoresMouseEvents = true
        // The settings model is built on the first gear press, not at launch.
        settingsAction = { [weak self] action in self?.performSettings(action) }
        DispatchQueue.global(qos: .utility).async { SettingsServices.clearPreviews() }
        installHost()
        layout()
    }

    private func installHost() {
        guard panel != nil else { return }
        if let host {
            // End AppKit tracking, native editors and outgoing SwiftUI transitions at the boundary.
            host.isHidden = true
            host.removeAllToolTips()
            host.controller = nil
            host.rootView = AnyView(EmptyView())
        }
        host = IslandHostingView(rootView: rootView())
        host.controller = self
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    private func rootView() -> AnyView {
        let generation = privacyGeneration
        let isCurrent = { [weak self] in self?.privacyGeneration == generation }
        return AnyView(
            IslandView(store: store, history: history, externalStore: externalStore, ui: ui)
                .environment(\.islandPerform, actionForCurrentPresentation())
                .environment(\.islandPresentationIsCurrent, isCurrent)
        )
    }

    func actionForCurrentPresentation() -> (IslandTarget) -> Void {
        let generation = privacyGeneration
        return { [weak self] target in
            // A departing branch can still draw after its interactive state is gone.
            guard let self, self.privacyGeneration == generation,
                  self.ui.mode != .collapsed || target == .open,
                  !target.isSignalTarget || self.isVisibleSignalTarget(target) else { return }
            if case .settings(let action) = target, action != .open, action != .openHooks {
                guard self.ui.mode == .expanded, self.ui.settingsOpen,
                      let settings = self.settingsModel, settings.isShown else { return }
                switch action {
                case .toggleEnabled, .editSlot, .playSlot:
                    guard settings.route == .main else { return }
                default: break
                }
            }
            self.perform(target)
        }
    }

    /// Creates the settings model and routes every `.settings` target to it. The first gear press
    /// calls this; tests call it after replacing the sound store, library and player.
    func wireSettings(phonePairing: PhonePairing? = nil, clips: ClipWork = .live,
                      search: MusicPreviewSearch = MusicPreviewSearch(), previewsDir: URL = SettingsServices.previewsDirectory) {
        let model = SettingsModel(
            store: soundStore, tones: soundLibrary, player: sounds, search: search,
            libraries: SettingsServices.libraries(), clips: clips, previewsDir: previewsDir,
            phone: PhoneSettingsModel(pairing: phonePairing, onComparison: { [weak self] in
                guard let self else { return }
                self.phoneComparisonShownAt = self.now
            }),
            agents: AgentsSettingsModel(
                store: harnessStore,
                folders: { [store] in store.sessions.values.sorted { $0.updatedAt > $1.updatedAt }.map(\.cwd) },
                reveal: { [weak self] in self?.revealInFinder($0) },
                restart: restartModel()),
            appearance: ui.appearance,
            liveHookAgents: { [store] in store.liveHookAgents },
            effect: { [weak self] in self?.runSettingsEffect($0) })
        model.phoneNotifications = phoneNotifications
        model.onPhoneListMoved = { [weak self] in
            guard let self else { return }
            self.phoneListMovedAt = self.now
        }
        model.onAgentsListMoved = { [weak self] in
            guard let self else { return }
            self.agentsListMovedAt = self.now
        }
        harnessStore.onChange = { [weak model] in model?.agentsReadDidChange() }
        wireSmart(model)
        settingsModel = model
        ui.settingsModel = model  // the observed holder the mounted view reads
        settingsAction = { [weak self] action in self?.performSettings(action) }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        model.updateSystem {
            $0.hooks = sharedHooks.states
            $0.running = sharedHooks.running
            // A change of the hook entry may already be running (a guide Connect ended
            // before the model existed): its hook row must wait, or a click would strand "Installing…".
            $0.localApproval.syncing = approvalSyncing
            if let version { $0.version = version }
            if let build { $0.build = build }
        }
        readUpdates()
        readGeneral()
    }

    private func readUpdates() {
        let (phase, automatic, recovery) = MainActor.assumeIsolated {
            (updates?.phase, updates?.automaticChecks, updates?.recoveryPhase ?? .unavailable)
        }
        applyUpdateSettings(phase, automatic: automatic, recovery: recovery)
    }

    private func applyUpdateSettings(_ phase: UpdatePhase?, automatic: Bool?, recovery: RecoveryPhase,
                                     replacingUpdater: Bool = false) {
        guard let model = settingsModel else { return }
        let showingAbout = ui.settingsOpen && model.route == .about
        let previousRows = showingAbout ? model.keyRows : []
        let height = frameSize.height
        let oldPageHeight = model.pageHeight
        if replacingUpdater { model.dismissRestoreConfirmation() }
        model.updateSystem {
            $0.update = phase
            if let automatic { $0.updateChecksAutomatically = automatic }
            if case .available = recovery, ui.notices.contains(.restartAfterUpdate) {
                $0.recovery = .unavailable
            } else {
                $0.recovery = recovery
            }
        }
        guard showingAbout else { return }
        if previousRows != model.keyRows { settingsRouteChangedAt = now }
        if oldPageHeight != model.pageHeight { frameChanged(from: height) }
        clearStaleAboutHover(model)
    }

    private func clearStaleAboutHover(_ model: SettingsModel) {
        guard case .settings(let action) = ui.hovered,
              action.requiresOpenAbout, !model.keyRows.contains(action) else { return }
        ui.keyHighlighted = false
        ui.hovered = nil
    }

    /// The model behind the Agents page's "Restart to apply", over the live store and the live stop and
    /// resume. Nothing in it runs until the owner clicks Restart.
    private func restartModel() -> SessionRestartModel {
        SessionRestartModel(
            stop: { [weak self] request, recheck, done in self?.runStop(request, recheck, done) },
            // The resume goes straight to `Jumper`, not through `beginJump`: that collapses the island and
            // raises a recovery strip, and this page shows the outcome in its own row.
            resume: { [weak self] entry, done in self?.runResume(entry, done) },
            // The Automation probe asks without prompting (`askUserIfNeeded: false`), which is the only
            // thing the SDK warns about for the main thread, and it is a single local query; the resolution
            // of the codex command reads the file system. So it runs where the click is handled.
            preflight: { [weak self] session in
                guard let self else { return .resumeUnsupported }
                return SessionStop.preflight(session: session, io: self.preflightIO)
            },
            sessions: { [store] in Array(store.sessions.values) },
            contextFor: { [store] in store.restartContext(for: $0) },
            after: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) },
            log: { SessionStopLog.notice($0) })
    }

    /// Hands the Smart Titles pages the service's state and the closures that reach it. Without a
    /// service the pages show Off and do nothing.
    private func wireSmart(_ model: SettingsModel) {
        guard let service = smartText else { return }
        let smart = model.smart
        // The pages and the app run on the main thread; the closures are plain, so each one says so.
        let onMain: (@MainActor () -> Void) -> Void = { MainActor.assumeIsolated($0) }
        onMain {
            smart.state = service.settingsState
            service.onChange = { [weak smart, weak service] in
                guard let smart, let service else { return }
                smart.state = service.settingsState
            }
        }
        smart.onPageOpened = { onMain { service.settingsOpened() } }
        smart.controls = SmartControls(
            select: { provider in onMain { service.select(provider) } },
            pasteKey: { onMain { _ = service.pasteKey() } },
            removeKey: { onMain { service.removeKey() } },
            chooseCommand: { [weak self] finish in
                SettingsServices.chooseCommand(above: self?.panel, completion: finish)
            },
            setCommand: { url in onMain { _ = service.setCommand(url) } },
            setModel: { id in onMain { service.setModel(id) } },
            setCommandModel: { text in onMain { service.setCommandModel(text) } },
            sendTest: { onMain { service.startTest() } },
            loadModels: { onMain { service.startLoadingModels() } })
    }

    /// Live phase changes reach sounds, phone notifications and the island peek.
    func connectStore() {
        store.onTransition = { [weak self] session, old in
            guard let self else { return }
            if let phoneNotifications = self.phoneNotifications {
                let restoredFailure = session.phase == .error && session.hasReplayedFailure
                MainActor.assumeIsolated {
                    if restoredFailure {
                        phoneNotifications.sessionRemoved(session.id)
                    } else {
                        _ = phoneNotifications.transition(session, from: old)
                    }
                }
            }
            self.transition(session, from: old)
        }
        store.onLocalTransition = { [weak self] session, old in
            self?.transition(session, from: old)
        }
        store.onIndirectWorkerAttentionEnded = { [weak self] id in
            guard let phoneNotifications = self?.phoneNotifications else { return }
            MainActor.assumeIsolated { phoneNotifications.sessionRemoved(id) }
        }
        store.onWorkerReviewEscalation = { [weak self] session in
            guard let self else { return }
            // The raw phase stays `.attention`, so `transition` never hears this.
            var session = session
            let failed = session.phaseForDisplay == .error
            if failed {
                if session.hasKnownFailure { return self.handOverKnownFailure(session) }
                self.store.noteFailureAnnounced(&session)
            }
            if failed {
                self.queueSessionSound(.error, for: session)
            } else if let sound = self.store.liveHumanAttentionSound(for: session) {
                self.queueSessionSound(.attention, for: session, attention: sound)
            }
            self.presentSessionAlert(session, urgent: true)
        }
        store.onLiveAttentionSound = { [weak self] session, sound in
            self?.queueSessionSound(.attention, for: session, attention: sound)
        }
        store.onAdd = { [weak self] session in self?.sessionAdded(session) }
        store.onReceipt = { [weak self] in
            guard let self else { return }
            if !self.store.liveHookAgents.isEmpty { self.setupLaunch?.mayOpen = false }
            self.rebuildSetup()
        }
        externalStore.onAlert = { [weak self] event in
            self?.externalAlert(event)
        }
        externalStore.onSnapshotSync = { [weak self] in
            self?.reconcileExternalNotices()
        }
        trackExternalStore()
    }

    private func trackExternalStore() {
        externalStoreEpoch &+= 1
        let epoch = externalStoreEpoch
        let weakSelf = WeakController(value: self)
        MainActor.assumeIsolated {
            withObservationTracking {
                _ = externalStore.notices
            } onChange: {
                DispatchQueue.main.async {
                    guard let self = weakSelf.value, self.externalStoreEpoch == epoch else { return }
                    self.trackExternalStore()
                }
            }
        }
        reconcileExternalNotices()
    }

    /// Prunes UI state for vanished external notices and reconciles any active external peek.
    func reconcileExternalNotices() {
        let activeSnapshot = externalStore.activeNoticesSnapshot()
        let activeKeys = Set(activeSnapshot.map { ExternalNoticeKey(source: $0.source, id: $0.id) })
        if !ui.expandedExternalDetails.isEmpty {
            ui.expandedExternalDetails.formIntersection(activeSnapshot.map(SignalReceipt.init))
        }
        if let unavailable = ui.unavailableSignalDestination, !activeSnapshot.contains(where: {
            SignalReceipt($0).open(to: SignalDestination($0)) == unavailable
        }) {
            ui.unavailableSignalDestination = nil
        }
        if let hovered = ui.hovered, (hovered.isSignalTarget || hovered.isReturnBriefTarget),
           !isVisibleSignalTarget(hovered), !isVisibleBriefTarget(hovered) {
            if ui.navigationFocus?.focus == .target(hovered) {
                ui.navigationFocus = IslandFocusRequest(focus: .heading)
            }
            ui.keyHighlighted = false
            ui.hovered = nil
            ui.scrollRequest = nil
        }
        if !externalPeekArrivalTimes.isEmpty {
            externalPeekArrivalTimes = externalPeekArrivalTimes.filter { activeKeys.contains($0.key) }
        }
        if case .external(let peekKey) = ui.peekSubject, !activeKeys.contains(peekKey) {
            reconcileExternalPeek(after: peekKey)
        }
        syncFrame(for: ui.mode)
        refreshStatusItem()
    }

    /// Pays the one-time costs of the expanded layout (generic metadata, fonts, textures) off
    /// screen, so the first real open is not the slow one. Nothing stays resident.
    /// Reads the usage once at launch and again as the island collapses, so the readings are cached
    /// before the first expand and the strip does not grow after the island opens. Throttled by `TaskUsage`.
    func warmUsage() { taskUsage.refresh() }

    private func warmUp() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sounds.warmUp()
            guard !self.ui.privacy.masksDetails else { return }
            MainActor.assumeIsolated {
                let warm = IslandUI()
                warm.notch = self.ui.notch
                warm.hasNotch = self.ui.hasNotch
                warm.mode = .expanded
                warm.setup = self.ui.setup
                let view = IslandView(store: self.store, history: self.history, ui: warm)
                    .frame(width: Metrics.panelSize(notch: warm.notch).width, height: Metrics.panelSize(notch: warm.notch).height)
                    .environment(\.colorScheme, .dark)
                    .environment(\.bellhopSnapshot, true)
                _ = ImageRenderer(content: view).cgImage
            }
        }
    }

    // MARK: Geometry

    @objc func screensChanged() {
        // macOS may have moved the pointer, even when nothing the island measures has changed.
        arming.pointerDisplaced(pointerOnScreen: pointerLocation())
        // It may have moved the panel too, which is looked at before the layout puts it back.
        checkPlace()
        layout()
    }

    /// The panel is created at one size and never resized; only a screen change moves it.
    private func layout() {
        let displays = layoutScreens()
        // No display at all (every one asleep or unplugged): keep where the island is.
        guard let index = DisplayGeometry.chooseScreen(screens: displays) else {
            syncArming()
            return
        }
        let placement = DisplayGeometry.placement(on: displays[index])
        ui.notch = placement.notch
        ui.hasNotch = placement.hasNotch
        ui.availableQuestionWidth = max(0, displays[index].frame.width - 2 * Metrics.ear(.expanded))
        centerX = placement.centerX
        screenTop = placement.top
        applyPresentation(placement.presentation)
        positionPanel(visibleBottom: displays[index].visibleFrame.minY)
        syncFrame(for: ui.mode)
        updatePanelVisibility(for: ui.mode)
        checkPlace()
        refreshPointer()
        syncArming()
    }

    /// Tells the arming rules when the panel or a display is not where it was at the last look. macOS can
    /// move a window before it says the displays changed, so the window and the screens are asked
    /// themselves. True when something moved.
    @discardableResult
    private func checkPlace() -> Bool {
        guard panel != nil else { return false }
        let displays = layoutScreens()
        let place = Place(panel: panel.frame, displayIDs: displays.map(\.id), displayFrames: displays.map(\.frame))
        let previous = seenPlace
        seenPlace = place
        guard let previous, previous != place else { return false }
        arming.islandMoved(at: now)
        return true
    }

    /// Opening is not an interaction: the second starts again and the pointer's position is kept. A panel
    /// that the opening itself moved is where it belongs, so that move is taken in first.
    private func armingOpened() {
        checkPlace()
        arming.opened(at: now, pointerOnScreen: pointerLocation())
    }

    /// Where the panel goes: under the menu bar item when there is one, else on the placement.
    private func positionPanel(visibleBottom: CGFloat? = nil) {
        let size = Metrics.panelSize(notch: ui.notch)
        var frame = NSRect(x: centerX - size.width / 2, y: screenTop - size.height, width: size.width, height: size.height)
        if presentation == .statusItem, let anchor = statusItem?.anchorFrame,
           let under = DisplayGeometry.anchoredFrame(anchor: anchor, panel: size,
                                                     bodyWidth: frameSize.width > 0 ? frameSize.width : Metrics.expandedWidth + 2 * Metrics.ear(.expanded),
                                                     displays: layoutScreens()) {
            frame = under
        }
        if let bottom = visibleBottom ?? layoutScreens().first(where: { display in
            display.frame.contains(CGPoint(x: frame.midX, y: frame.maxY - 1))
        })?.visibleFrame.minY {
            ui.availableSettingsHeight = max(0, frame.maxY - bottom - ui.notch.height)
        }
        // A protected review also takes a new pointer baseline, as when the island changes size. The frame
        // asked for is compared, so with a centre between whole points it takes one on every layout.
        if protectedApproval != nil, frame != panel.frame { arming.islandResized() }
        panel.setFrame(frame, display: true)
    }

    /// Switches between the notch island and the menu bar item as displays come and go.
    private func applyPresentation(_ new: Presentation) {
        let old = presentation
        presentation = new
        guard showsStatusItem else { return }
        switch new {
        case .statusItem:
            guard statusItem == nil else { return }
            statusItem = makeStatusItem { [weak self] secondary in self?.statusItemClicked(secondary: secondary) }
            statusItem?.setHighlighted(ui.mode != .collapsed)
            trackStatusItem()
        case .notch:
            statusEpoch += 1
            statusItem?.remove()
            statusItem = nil
            if old == .statusItem {
                hideWork?.cancel()
                hideWork = nil
                panel.orderFrontRegardless()
            }
        }
    }

    /// Redraws the menu bar item whenever the sessions change.
    private func trackStatusItem() {
        statusEpoch += 1
        let epoch = statusEpoch
        // The change handler is @Sendable; it only hops to the main queue, where the controller lives.
        let weakSelf = WeakController(value: self)
        let sessions = withObservationTracking { store.ordered } onChange: {
            DispatchQueue.main.async {
                guard let self = weakSelf.value, self.statusEpoch == epoch else { return }
                self.trackStatusItem()
            }
        }
        refreshStatusItem(sessions)
    }

    private func refreshStatusItem(_ sessions: [AgentSession]? = nil) {
        guard let statusItem else { return }
        if ui.privacy.masksDetails {
            let summary = IslandPrivacySummary(sessions ?? Array(store.sessions.values), localWaiting: ui.countsOnlyWaiting)
            statusItem.update(.countsOnly(summary))
        } else {
            statusItem.update(StatusItemContent.make(sessions ?? store.ordered, now: wallClock(),
                                                     localWaiting: ui.approval.waiting,
                                                     signalCount: pinnedSignals.indicatorCount,
                                                     pendingUpdate: ui.notices.pendingUpdate))
        }
    }

    /// With the menu bar item the panel exists on screen only while the island is open or peeking.
    /// Closing lets the close animation finish before the panel goes.
    private func updatePanelVisibility(for mode: IslandMode) {
        guard presentation == .statusItem, let panel else { return }
        hideWork?.cancel()
        hideWork = nil
        if mode != .collapsed {
            positionPanel()
            panel.orderFrontRegardless()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presentation == .statusItem, self.ui.mode == .collapsed else { return }
            self.panel.orderOut(nil)
        }
        hideWork = work
        scheduleHide(Motion.statusItemHideDelay, work)
    }

    /// A click on the menu bar item opens or closes the island under it; a right click shows the menu.
    func statusItemClicked(secondary: Bool) {
        if secondary {
            present(makeMenu(), using: presentSettingsMenu ?? { [weak self] in self?.statusItem?.popUp($0) })
            return
        }
        triggerTime = now
        let target: IslandMode = ui.mode == .expanded && recoveryPresentation != .passive ? .collapsed : .expanded
        set(target, opener: .click)
    }

    /// Records the frame and effective mode for `mode` from `Metrics`, without waiting for the view.
    private func syncFrame(for mode: IslandMode) {
        if ui.privacy.masksDetails {
            shown = mode == .expanded ? .expanded : .collapsed
            frameSize = Metrics.frameSize(shown, ui, Array(store.sessions.values), [])
            return
        }
        let sessions = ui.ordered(store)
        let signalSnapshot = externalStore.activeSnapshot()
        let hist = Metrics.historyShown(history, sessions, expanded: ui.historyExpanded)
        let effective = Metrics.effectiveMode(mode, peekSubject: ui.peekSubject, sessions, externalNotices: signalSnapshot.notices)
        frameSize = Metrics.frameSize(effective, ui, sessions, hist, now: wallClock(),
                                      signals: pinnedSignals(from: signalSnapshot), brief: returnBrief(from: signalSnapshot))
        shown = effective
    }

    /// The view's report, applied once the SwiftUI update that sent it has finished. A report for
    /// a mode we have already left is stale and is dropped.
    private func frameReported(_ size: CGSize, _ mode: IslandMode) {
        guard host != nil else { return }
        let expected = ui.privacy.masksDetails
            ? Metrics.mode(ui, [])
            : Metrics.mode(ui, ui.ordered(store), externalNotices: externalStore.activeNoticesSnapshot())
        guard mode == expected else { return }
        frameSize = size
        shown = mode
        refreshPointer()
        if protectedApproval != nil { syncArming() }
    }

    /// The island body in "island" space (top-left origin, panel-wide).
    private var bodyRect: CGRect {
        CGRect(x: (host.bounds.width - frameSize.width) / 2, y: 0, width: frameSize.width, height: frameSize.height)
    }

    // MARK: Mouse

    func installMonitors() {
        // Global monitors only see events that go to other apps. The panel ignores the mouse
        // outside the island, so a click there reaches us here and closes it.
        if let m = addGlobalMonitor([.leftMouseDown, .rightMouseDown], { [weak self] _ in
            guard let self, self.ui.mode != .collapsed, self.outsideClickCloses else { return }
            self.set(.collapsed)
        }) {
            monitors.append(m)
        }
        // While the panel ignores the mouse, its tracking area is silent; this keeps the hover live.
        if let m = addGlobalMonitor([.mouseMoved], { [weak self] _ in self?.pointerMovedByUser() }) {
            monitors.append(m)
        }
    }

    /// A mouse-moved event of the user's, from the island's tracking area or from the global monitor.
    func pointerMovedByUser() { refreshPointer(byUser: true) }

    /// The smallest target under the point. Targets inside a scrolling region clip to that
    /// region's visible viewport; the header, the gear, tabs and buttons outside scroll regions stay hittable.
    func hit(_ p: CGPoint) -> IslandTarget? {
        if ui.privacy.masksDetails {
            let target: IslandTarget = shown == .expanded ? .restoreIslandDetails : .open
            return ui.targets.contains { $0.target == target && $0.rect.contains(p) } ? target : nil
        }
        var best: TargetFrame?
        for t in ui.targets where t.rect.contains(p) {
            if let review = ui.permissionReview, !ApprovalNotificationReview.contains(t.target, request: review) { continue }
            if t.target.isSignalTarget, externalActionsBlocked() { continue }
            if t.target.isReturnBriefTarget, !isVisibleBriefTarget(t.target) { continue }
            if t.target.isQuestionReaderTarget, ui.destination != .questions || externalActionsBlocked() { continue }
            if (t.target == .openUsage || t.target == .openMacResources), !usageOpeners.contains(t.target) { continue }
            if t.target.isUsageControl, ui.destination != .macResources { continue }
            if t.target == .usageCostDetails, ui.destination != .usage { continue }
            if shown == .expanded,
               let sr = t.scrollRegion,
               let r = ui.scrollRegions[sr],
               !r.contains(p) { continue }
            if let id = t.target.agentTreeSessionID, !isCurrentAgentTarget(t.target, sessionID: id) { continue }
            if let b = best, b.rect.width * b.rect.height <= t.rect.width * t.rect.height { continue }
            best = t
        }
        return best?.target
    }

    /// A scroll event reached the panel: rows that change under the pointer now are following it.
    func noteScroll() { lastScrollAt = now }

    /// A mouse-down on the panel. Only the island body ever reaches it; everything else is click-through.
    func click(inWindow loc: NSPoint, timestamp: TimeInterval, clickCount: Int) {
        let p = host.islandPoint(fromWindow: loc)
        if shown != .collapsed, !bodyRect.contains(p) {
            if outsideClickCloses { set(.collapsed) }  // the hysteresis margin around the body
            return
        }
        if ui.privacy.masksDetails, clickCount != 1 || (privacyChangedAt.map { timestamp <= $0 } ?? false) { return }
        if ui.settingsOpen || ui.newTaskOpen {
            let editingAgentsSearch = settingsModel?.showsAgentsSearch == true && settingsModel?.textFocused == true
            let searchTarget = editingAgentsSearch ? hit(p) : nil
            if searchTarget != .settings(.agents(.focusSearch)), searchTarget != .settings(.agents(.clearSearch)) {
                takeFocusFromField()
            }
        }
        triggerTime = timestamp
        defer { triggerTime = nil }
        // What the owner saw highlighted, before the pointer is re-read: a layout pass may have
        // moved rows under it without the highlight following yet. Re-reading refreshes the
        // highlight and times any such move, so a click that fails the aim rule still fixes it.
        let highlighted = ui.hovered
        let followsKeyboard = ui.keyHighlighted
        refreshPointer(byUser: true)
        let target = shown == .collapsed ? nil : hit(p)
        // Only a click on the card is a move to it. Review takes movement from pointer samples, including
        // when a click arrives without a prior move event.
        if protectedApproval == nil, let open = ui.approval.open,
           ApprovalCardView.isHighlighted(target, request: open) {
            arming.touched(at: now)
        }
        let input = ClickInput(
            shown: shown,
            target: target,
            clickCount: clickCount,
            sinceOpen: openedAt.map { timestamp - $0 },
            sinceSettingsChange: settingsChangeSince(timestamp, for: target),
            sinceTargetChange: targetChangedAt.map { timestamp - $0 },
            highlighted: highlighted,
            highlightFollowsKeyboard: followsKeyboard,
            pointerMoved: pointerReaimed,
            sinceApprovalChange: approvalLayoutChangedAt.map { timestamp - $0 }
        )
        let action = InteractionPolicy.click(input)
        JumpLog.notice("click mode=\(shown) target=\(JumpLog.describe(input.target)) clicks=\(clickCount) action=\(JumpLog.describe(action))")
        switch action {
        case .none: break
        case .expand:
            if ui.permissionReview == nil, !permissionNotificationShowing { set(.expanded, opener: .click) }
        case .perform(let t):
            if t.isSignalTarget, !isVisibleSignalTarget(t) { return }
            // A click on a card button is its own input kind for the arming check; everything else is a plain perform.
            if case .approval(let action) = t { performApproval(action, input: .buttonClick) } else { perform(t) }
        }
    }

    /// How long before `timestamp` the page or the target's confirmation last changed.
    func settingsChangeSince(_ timestamp: TimeInterval, for target: IslandTarget?) -> TimeInterval? {
        var changed = settingsRouteChangedAt
        if target?.isJumpRecoveryAction == true {
            changed = [changed, recoveryLayoutChangedAt].compactMap { $0 }.max()
        }
        if case .settings(.confirmHookOff) = target {
            changed = [changed, hookQuestionChangedAt].compactMap { $0 }.max()
        }
        // Turning Allow and Deny on edits the agent's config, so its button has the same guard.
        if case .settings(.confirmApprovalOn) = target {
            changed = [changed, hookQuestionChangedAt].compactMap { $0 }.max()
        }
        if target == .settings(.phone(.confirmDisconnect)) {
            changed = [changed, phoneQuestionChangedAt].compactMap { $0 }.max()
        }
        // The Agents question's button writes a setting, so a click aimed at what was there before it
        // opened or moved is dropped.
        if target == .settings(.agents(.confirm)) {
            changed = [changed, agentsQuestionChangedAt].compactMap { $0 }.max()
        }
        // Restart's question stops a process, so it has the same rule.
        if target == .settings(.agents(.confirmRestart)) {
            changed = [changed, agentsRestartQuestionChangedAt].compactMap { $0 }.max()
        }
        if case .settings(.phone(let action)) = target, action.inList {
            changed = [changed, phoneListMovedAt].compactMap { $0 }.max()
        }
        if case .settings(.agents(let action)) = target, action.inList {
            changed = [changed, agentsListMovedAt].compactMap { $0 }.max()
        }
        if target == .settings(.phone(.confirmPairing)), let phone = settingsModel?.phone,
           case .compare = phone.setupState {
            changed = [changed, phoneComparisonShownAt].compactMap { $0 }.max()
        }
        return changed.map { timestamp - $0 }
    }

    func perform(_ t: IslandTarget) {
        if t == .shareIslandCounts {
            if ui.mode == .expanded, ui.privacy == .details { setCountsOnly(true) }
            return
        }
        if ui.privacy.masksDetails {
            switch t {
            case .open where ui.mode == .collapsed: set(.expanded, opener: .click)
            case .restoreIslandDetails where ui.mode == .expanded: setCountsOnly(false)
            default: break
            }
            return
        }
        if let review = ui.permissionReview, !ApprovalNotificationReview.contains(t, request: review) { return }
        if ui.usageStorageChooser != nil, ui.destination == .macResources, ui.permissionReview == nil { return }
        if t.isSignalTarget, externalActionsBlocked() { return }
        if t.isReturnBriefTarget, !isVisibleBriefTarget(t) { return }
        if t.inList, ui.destination == .signals || listViewShowing && !returnBriefPresentation.isEmpty { return }
        if ui.destination == .questions, !t.isQuestionReaderTarget, t != .navigationBack(.questions) { return }
        if ui.finderOpen, t.inList, !keyRows().contains(t) { return }
        if t.isJumpRecoveryAction, ui.mode != .expanded || !recoveryKeys.contains(t) { return }
        ui.navigationFocus?.cancel()
        rememberFinderResult(t)
        switch t {
        case .shareIslandCounts, .restoreIslandDetails:
            break
        case .open:
            guard !permissionNotificationShowing else { return }
            if ui.mode != .expanded || recoveryPresentation == .passive { set(.expanded, opener: .click) }
        case .reviewPeek(let id, let requestID):
            reviewPermissionNotification(sessionID: id, requestID: requestID)
        case .jump(let id):
            guard let s = store.sessions[id] else {
                JumpLog.notice("jump session=\(id): no such live session")
                return
            }
            JumpLog.notice("jump session=\(id): found agent=\(s.agent)")
            // A local request can arrive before the peek reflects its new destination.
            if permissionNotificationShowing, ui.permissionNotification?.sessionID == id { return }
            if ui.mode == .peek, chooseCard(of: id) {
                set(.expanded, opener: .click)
                return
            }
            jump(s)
        case .sessionDetails(let id):
            toggleSessionDetails(id)
        case .approvalSessionDetails(let id):
            guard cardShowsButtons, representsSessionInApproval(id) else { return }
            toggleSessionDetails(id)
        case .approvalSessionDismiss(let id):
            guard cardShowsButtons, representsSessionInApproval(id) else { return }
            dismissSession(id)
        case .agentTree(let id):
            guard isCurrentAgentTarget(t, sessionID: id) else { return }
            ui.agentTree.toggleSession(id)
            ui.reconcileAgentTree(in: store.ordered)
            refreezeAgentTree(id)
        case .agentNode(let id, let agent):
            guard isCurrentAgentTarget(t, sessionID: id) else { return }
            ui.agentTree.toggleDetail(agent, in: id)
            refreezeAgentTree(id)
        case .resume(let id):
            resumeRecent(id: id)
        case .setup(let action):
            performSetup(action)
        case .showMore:
            let selected = ui.keyHighlighted && ui.hovered == .showMore
            let next = selected ? Metrics.historyShown(history, store.ordered).dropFirst(Metrics.historyLimit).first : nil
            withAnimation(Motion.open) { ui.historyExpanded.toggle() }
            if ui.historyExpanded, let next { selectWithKeyboard(.resume(next.id)) }
        case .historyToggle:
            withAnimation(Motion.open) {
                ui.historyOpen.toggle()
                if !ui.historyOpen { ui.historyExpanded = false }
            }
        case .find:
            if ui.finderOpen { navigateBack(from: .finder) }
            else { setFinderOpen(true) }
        case .findQuestions:
            openQuestions()
        case .question(let action):
            performQuestionAction(action)
        case .openUsage, .openMacResources:
            openUsageDestination(from: t)
        case .usageCostDetails:
            guard usageCostDetailsAvailable else { return }
            let height = frameSize.height
            ui.usageCostDetailsExpanded.toggle()
            frameChanged(from: height)
        case .usage(let action):
            MainActor.assumeIsolated { performUsage(action) }
        case .navigationBack(let destination):
            navigateBack(from: destination)
        case .dismiss(let id):
            dismissSession(id)
        case .settings(let action):
            let previous = settingsNavigationOpener
            settingsNavigationOpener = t
            defer { settingsNavigationOpener = previous }
            settingsAction?(action)
        case .newTask(let action):
            performNewTask(action)
        case .retryJump:
            guard let recovery = ui.jumpRecovery else { return }
            if let session = store.sessions[recovery.sessionID] {
                startLiveJump(session, preserveEditor: ui.editorOpen, action: runJump)
            } else if recovery.isRecent {
                resumeRecent(id: recovery.sessionID, preserveEditor: ui.editorOpen)
            }
        case .resumeClosedSession:
            guard let recovery = ui.jumpRecovery, let s = store.sessions[recovery.sessionID] else { return }
            guard codexAvailable() else {
                JumpLog.notice("jump session=\(s.id): no codex command to resume with")
                ui.jumpRecovery = JumpRecovery(sessionID: s.id, issue: .codexCommandMissing)
                return
            }
            JumpLog.notice("jump session=\(s.id): resuming a closed Codex terminal")
            startLiveJump(s, preserveEditor: ui.editorOpen, action: runResumeClosed)
        case .automationSettings:
            let alreadyPreservingFinder = preserveFinderOnResign
            if ui.finderOpen { preserveFinderOnResign = true }
            guard openAutomationSettings(Self.automationSettings) else {
                preserveFinderOnResign = alreadyPreservingFinder
                return
            }
            if ui.editorOpen { leaveHeld = true }
            if ui.editorOpen { clearJumpRecovery() } else { set(.collapsed) }
        case .notice(let action):
            performNotice(action)
        case .externalNotice(let action, let receivedOrder):
            performExternalNotice(action, receivedOrder: receivedOrder)
        case .openSignals:
            guard isVisibleSignalTarget(t) else { return }
            openPinnedSignals(from: t)
        case .signalsDisclosure:
            toggleSignalsDisclosure()
        case .returnBriefSession(let id, let context):
            showBriefSessionDetails(id, context: context)
        case .returnBriefSignal(let receipt):
            openPinnedSignals(from: t, details: receipt)
        case .returnBriefQuestion(let id):
            openQuestions(from: t, selecting: id)
        case .returnBriefAllQuestions:
            openQuestions(from: t, selecting: questionQueue.ids.first)
        case .returnBriefCost:
            openUsageDestination(from: t)
        case .backToReturnBrief:
            returnToBriefing()
        case .dismissReturnBrief:
            dismissReturnBrief()
        case .approval(let action):
            // Clicks come through separately. The keyboard order exposes navigation, never a decision.
            performApproval(action, input: .accessibilityPress)
        case .approvalCard:
            break  // the card is a stop for the highlight; Return, Space and Delete on it do nothing
        case .dismissJumpRecovery:
            clearJumpRecovery()
            if recoveryPresentation == .passive { set(.collapsed) }
        }
    }

    /// Reads the pointer from the system, not from an event: it works from any source. `byUser` only
    /// when a mouse event of the user's asked for the read.
    func refreshPointer(byUser: Bool = false) {
        guard panel != nil, host != nil else { return }
        // A move of the panel or a display changes what the pointer reads, so it is looked for before
        // the sample is judged.
        if ui.approval.open != nil, checkPlace() { syncArming() }
        let screen = pointerLocation()
        let p = host.islandPoint(fromWindow: panel.convertPoint(fromScreen: screen))
        pointer(host.bounds.contains(p) ? p : nil, onScreen: screen, byUser: byUser)
    }

    private static func sameRow(_ a: IslandTarget?, _ b: IslandTarget?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.isSameRow(as: b)
    }

    private func pointer(_ p: CGPoint?, onScreen screen: CGPoint, byUser: Bool) {
        let t = now
        // The collapsed island is only the menu bar item: its hidden panel has no body to hover.
        let hidden = presentation == .statusItem && shown == .collapsed
        let inside = !hidden && (p.map { InteractionPolicy.inHitRegion($0, body: bodyRect, wasInside: ui.hovering) } ?? false)
        if shown != .collapsed || screen != updateHoverAnchor { updateHoverAnchor = nil }
        let target = (inside && shown != .collapsed) ? p.flatMap(hit) : nil
        // A highlight moved by the keyboard stays until the pointer moves.
        let moved = p != lastPointer
        // Moving the panel under a still pointer must not count as aiming at an install.
        let aimingAtInstall = target?.isUpdateNoticeInstall == true
        let aimPoint = aimingAtInstall ? screen : p
        let previousAim = aimingAtInstall ? lastPointerOnScreen : lastPointer
        let aimMoved = aimPoint != previousAim
        if let aimPoint, let previousAim {
            pointerReaimed = hypot(aimPoint.x - previousAim.x, aimPoint.y - previousAim.y) >= Motion.reaimDistance
        } else {
            pointerReaimed = aimMoved  // arriving or leaving
        }
        lastPointer = p
        let staleSelection = clearStaleRestoredHighlight()
        if let lastPointerOnScreen, lastPointerOnScreen != screen {
            ui.navigationFocus?.cancel()
            restoredKeyboardSelection = nil
            rememberFinderResult(target)
        }
        lastPointerOnScreen = screen
        if moved {
            ui.keyHighlighted = false
            settingsModel?.clearKeyFocus()
        }
        if inside { leaveHeld = false }
        let waitingForSelection = staleSelection && restoredKeyboardSelection != nil
        let highlight = waitingForSelection || finderRequiresSelection(for: target) ? nil : target
        if !ui.keyHighlighted, ui.hovered != highlight { ui.hovered = highlight }
        // A different row under a pointer that did not move: the rows moved, not the pointer. The
        // × appearing on the hovered row is the same row.
        // The highlight follows the scrolling list. The install notice sits outside that list.
        let scrolling = !aimingAtInstall && (lastScrollAt.map { t - $0 < Motion.scrollWindow } ?? false)
        // A small nudge that crosses a row's edge changed the target by moving the pointer, not the rows:
        // the rows are what moved only if the old spot now holds another target.
        let rowsMoved: Bool
        if aimMoved, let previousAim, shown != .collapsed {
            let previous = aimingAtInstall ? host.islandPoint(fromWindow: panel.convertPoint(fromScreen: previousAim)) : previousAim
            rowsMoved = !Self.sameRow(hit(previous), targetUnderPointer)
        } else {
            rowsMoved = !Self.sameRow(target, targetUnderPointer)
        }
        if !pointerReaimed, !scrolling, rowsMoved {
            targetChangedAt = t
            changeAnchor = (local: p, screen: screen)
        }
        // The owner moved the pointer after the rows did: that is a new aim, so nothing is held back.
        let anchor = aimingAtInstall ? changeAnchor?.screen : changeAnchor?.local
        if let anchor, let aimPoint, hypot(aimPoint.x - anchor.x, aimPoint.y - anchor.y) >= Motion.reaimDistance {
            targetChangedAt = nil
            changeAnchor = nil
        }
        targetUnderPointer = target
        let onCard = ui.approval.open.map { ApprovalCardView.isHighlighted(target, request: $0) } ?? false
        // Whether the pointer moved is judged on screen: the island opening, growing or moving under a
        // resting pointer changes its island coordinates and is not the user acting.
        if ui.mode == .expanded { arming.pointer(onScreen: screen, onCard: onCard, byUser: byUser) }
        syncApprovalFocus()
        // Outside the body the panel is click-through: clicks go to the app underneath.
        let ignores = SettingsServices.panelIgnoresMouse(pointerInside: inside, holds: SettingsHolds(settingsModel))
        if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
        if inside != ui.hovering {
            ui.hovering = inside
            hoverChanged(inside, at: t)
        }
        syncFreeze()
        updateHoverOpen(at: t, point: p)
    }

    /// The row order holds while the pointer is in an open island, and through the short wait
    /// before a leave closes it: a pointer that brushes out and back must find the rows where it
    /// left them. It ends when the island collapses (`clearInteractionState`), or at once when a
    /// leave closes nothing.
    private func syncFreeze() {
        guard ui.mode == .expanded, !ui.privacy.masksDetails else {
            if ui.frozen != nil { ui.frozen = nil }
            return
        }
        if ui.hovering, ui.frozen == nil {
            ui.frozen = FrozenOrder(Metrics.groups(ui.ordered(store)), agentTree: ui.agentTree,
                                    detail: ui.appearance.preferences.detail, now: wallClock(),
                                    localWaiting: ui.approval.waiting)
        }
    }

    /// Drops a waiting leave-close. With the pointer outside, nothing is about to close, so the
    /// frozen order has nothing left to hold it.
    private func cancelCollapse() {
        collapseWork?.cancel()
        collapseWork = nil
        if !ui.hovering { releaseFreeze() }
    }

    private func releaseFreeze() {
        guard ui.frozen != nil else { return }
        withAnimation(Motion.reorder) { ui.frozen = nil }
    }

    private func hoverChanged(_ inside: Bool, at t: TimeInterval) {
        if inside {
            collapseWork?.cancel()
            if ui.mode == .peek {
                peekWork?.cancel()
                peekClock.pause(at: t)
            }
        } else if ui.mode == .expanded {
            if leaveCloseMayStart {
                scheduleCollapse(after: Motion.collapseExpanded, byLeave: true)
            } else {
                releaseFreeze()  // nothing is about to close, so nothing holds the order
            }
        } else if ui.mode == .peek {
            scheduleCollapse(after: peekClock.resume(at: t), byLeave: true)
        }
    }

    /// While collapsed, a pointer that rests on the notch opens the island (`HoverPolicy` decides when).
    private func updateHoverOpen(at t: TimeInterval, point: CGPoint?) {
        let collapsed = ui.mode == .collapsed
        let timer = hover.sample(
            at: t, point: point,
            inside: collapsed && ui.hovering && updateHoverAnchor == nil,
            eligible: collapsed && !ui.privacy.masksDetails && Prefs.hoverOpen && presentation == .notch,
            pinnedTop: (point?.y ?? .infinity) <= Motion.topPin
        )
        switch timer {
        case .cancel:
            openWork?.cancel()
            openWork = nil
        case .schedule(let delay):
            scheduleHoverOpen(after: delay, from: t)
        case .keep:
            break
        }
    }

    private func scheduleHoverOpen(after delay: TimeInterval, from t: TimeInterval) {
        openWork?.cancel()
        let deadline = t + delay  // the same sum the policy made, so the comparison cannot lose to rounding
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.openWork = nil
            let fired = self.now
            guard self.ui.mode == .collapsed, self.presentation == .notch, Prefs.hoverOpen, self.hover.shouldOpen(at: max(fired, deadline)) else { return }
            self.triggerTime = fired
            self.set(.expanded, opener: .hover)
        }
        openWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Mode

    private func setCountsOnly(_ enabled: Bool) {
        guard enabled != (ui.privacy == .countsOnly) else { return }
        let showSummary = enabled && ui.mode == .expanded
        ui.privacy = enabled ? .countsOnly : .awaitingOpen
        privacyGeneration &+= 1
        privacyChangedAt = now
        host?.isHidden = true
        ui.countsOnlyWaiting = Set(approvals.requests().map(\.sessionID))
        refreshStatusItem()
        dismissPresentedMenu()
        armWork?.cancel()
        armWork = nil
        arming = ApprovalArming()
        userOpened = false
        ui.approval = ApprovalDisplay()
        ui.permissionReview = nil
        ui.returningFromPermissionReview = false
        ui.permissionNotification = nil
        ui.peekSubject = nil
        recoveryPresentation = nil
        questionReturnGeneration = nil
        cancelInFlightJump()
        waitingCycle = WaitingSessionCycle()
        openWork?.cancel()
        openWork = nil
        clearInteractionState()
        applyMaskedMode(.collapsed, opener: .click, byLeave: false)
        if showSummary { applyMaskedMode(.expanded, opener: .click, byLeave: false) }
        installHost()
        // File choices made by Bellhop can expose names even after the island editor is gone.
        for case let chooser as NSOpenPanel in NSApp?.windows ?? [] where chooser.isVisible {
            chooser.orderOut(nil)
            chooser.cancel(nil)
        }
        privacyDefaults?.set(enabled, forKey: IslandPrivacy.preferenceKey)
        approvalsChanged()
    }

    private func applyMaskedMode(_ mode: IslandMode, opener: Opener, byLeave: Bool) {
        let previous = ui.mode
        collapseWork?.cancel()
        collapseWork = nil
        peekWork?.cancel()
        peekWork = nil
        peekClock.stop()
        pullRequests?.expanded = false
        if mode == .collapsed {
            openedAt = nil
            ui.hovered = nil
            ui.keyHighlighted = false
            if previous != .collapsed { hover.collapsed(byLeave: byLeave, at: now) }
        } else if previous != mode {
            openedAt = now
        }
        ui.targets = []
        ui.mode = mode
        syncFrame(for: mode)
        updateKeyFocus(mode: mode, previous: previous, opener: opener, wasPassive: false)
        updatePanelVisibility(for: mode)
        statusItem?.setHighlighted(mode != .collapsed)
        refreshPointer()
    }

    func set(_ mode: IslandMode, opener: Opener = .click) {
        apply(mode, opener: opener, byLeave: false)
    }

    private func apply(_ mode: IslandMode, opener: Opener, byLeave: Bool) {
        if opener != .launch { setupLaunch?.mayOpen = false }
        var openingAfterRestore = false
        if ui.privacy.masksDetails {
            let explicitOpen = mode == .expanded && (opener == .click || opener == .hotKey)
            if ui.privacy == .awaitingOpen, explicitOpen {
                ui.privacy = .details
                privacyGeneration &+= 1
                dismissPresentedMenu()
                ui.targets = []
                openingAfterRestore = true
                refreshStatusItem()
            } else {
                if mode == .collapsed || explicitOpen { applyMaskedMode(mode, opener: opener, byLeave: byLeave) }
                return
            }
        }
        let previous = ui.mode
        let openingReview = mode == .expanded && previous != .expanded && ui.permissionReview != nil
        let wasPassive = recoveryPresentation == .passive
        if mode != .peek || wasPassive {
            recoveryPresentation = opener == .jumpRecovery || opener == .notice ? .passive : nil
        }
        // A peek that replaces the passive notice ends it: it must not come back when the peek opens.
        if mode == .peek, wasPassive { ui.jumpRecovery = nil }
        if mode == .expanded {
            cancelCollapse()
        } else {
            collapseWork?.cancel()
            collapseWork = nil
        }
        if mode != .peek {
            peekWork?.cancel()
            peekWork = nil
            peekClock.stop()
            ui.peekSince = nil
            ui.permissionNotification = nil
        }
        if mode != .expanded {
            ui.permissionReview = nil
            ui.returningFromPermissionReview = false
        }
        if mode != .collapsed {
            openWork?.cancel()
            openWork = nil
        }
        if mode == .expanded && previous != .expanded {
            if presenceTimer != nil { sampleReturnPresence() }
            if (opener == .click || opener == .hotKey), !openingReview, !externalActionsBlocked() {
                ui.returnBrief.presentOnOpen()
                if returnBriefPresentation.isEmpty {
                    ui.returnBrief.endPresentation()
                } else {
                    ui.navigationFocus = IslandFocusRequest(focus: .heading)
                }
            }
            history.refresh()
            checkForUpdate(announce: false)  // before the frame is measured: a notice adds a row
            // The launch open follows `show()`'s own status reads; any other open asks again.
            refreshSetupOnOpen(readStatus: opener != .launch)
            if ui.taskUsage != nil { taskUsage.refresh() }
            ui.historyOpen = general.keepHistoryOpen()
        }
        if mode == .collapsed && previous != .collapsed { warmUsage() }
        // A peek is not expanded: it shows what is cached and starts no gh call.
        pullRequests?.expanded = mode == .expanded && ui.permissionReview == nil
        syncFrame(for: mode)
        if mode == .collapsed {
            if previous != .collapsed {
                clearInteractionState()
                hover.collapsed(byLeave: byLeave, at: now)
            }
            openedAt = nil
        } else if mode != previous || opener == .peek {
            openedAt = now
        }
        updatePanelVisibility(for: mode)
        statusItem?.setHighlighted(mode != .collapsed)
        updateUserOpened(mode: mode, previous: previous, opener: opener, wasPassive: wasPassive)
        updateKeyFocus(mode: mode, previous: previous, opener: opener, wasPassive: wasPassive)
        // Opening is not the user acting: the clock restarts and the touch and the focus clear, and the
        // pointer's screen position is kept to tell a later move from the island moving under it.
        if mode == .expanded, previous != .expanded {
            armingOpened()
            voiceOverOnCard = false
        }
        withAnimation(mode == .collapsed ? Motion.close : Motion.open) {
            // SwiftUI can lay out the review as soon as the mode changes. Publish its owned card first.
            if openingReview {
                approvalsChanged()
                guard ui.permissionReview != nil else { return }
            }
            ui.mode = mode
            syncJumpHints()
            // The card and queue must enter the list with the same interaction state as the new mode.
            if !openingReview { approvalsChanged() }
        }
        if openingReview, ui.mode != .expanded { return }
        if openingAfterRestore { installHost() }
        // Starts the re-arm clock at once for a pointer that is already outside.
        refreshPointer()
        if recoveryPresentation == .passive, !ui.hovering {
            scheduleCollapse(after: Motion.jumpRecoveryDwell, byLeave: false)
        }
        if mode == .expanded, previous != .expanded, opener == .click || opener == .hotKey,
           let generation = questionReturnGeneration {
            questionReturnGeneration = nil
            if generation == ui.returnBrief.absenceGeneration, returnBriefPresentation.isEmpty {
                openQuestions(restoring: true)
            }
        }
        if mode != .collapsed, mode != previous || opener == .peek { logOpen(opener) }
    }

    /// Mirrors the condition under which the panel may take the keyboard, so the card draws buttons
    /// only where keys are accepted, and with no panel at all.
    private func updateUserOpened(mode: IslandMode, previous: IslandMode, opener: Opener, wasPassive: Bool) {
        if mode == .collapsed {
            userOpened = false
        } else if mode != previous || wasPassive {
            userOpened = KeyPolicy.canBeKey(opener: opener, mode: mode)
        }
    }

    /// Takes key focus when a click or the hot key opens the island, and hands it back on close.
    /// The panel is non-activating, so the terminal stays the active app throughout.
    private func updateKeyFocus(mode: IslandMode, previous: IslandMode, opener: Opener, wasPassive: Bool) {
        guard let panel else { return }
        if mode == .collapsed {
            panel.keyAllowed = false
            // A panel that already lost key can keep rendering the retreat in place.
            guard panel.isKeyWindow else { return }
            // Ordering out and back in gives key to the active app's window again. With the menu bar
            // item the panel stays up for the close animation; `hideWork` takes it down after.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        } else if mode != previous || wasPassive {
            panel.keyAllowed = KeyPolicy.canBeKey(opener: opener, mode: mode)
            if panel.keyAllowed { panel.makeKey() }
        }
    }

    private func clearInteractionState() {
        ui.returnBrief.endPresentation()
        cancelQuestionJump()
        ui.questionRecovery = nil
        ui.questionPageScroll = nil
        ui.usagePageScroll = nil
        ui.usageStorageChooser = nil
        cancelStorageValidation()
        manualStorageCheck = nil
        ui.keyHighlighted = false
        leaveHeld = false
        ui.frozen = nil
        targetUnderPointer = nil
        targetChangedAt = nil
        changeAnchor = nil
        lastScrollAt = nil
        ui.targets = []
        ui.scrollRegions = [:]
        ui.nativeRegions = []
        ui.expandedExternalDetails.removeAll()
        ui.unavailableSignalDestination = nil
        ui.signalsExpanded = false
        ui.navigation = IslandNavigation()
        ui.navigationFocus = nil
        restoredKeyboardSelection = nil
        ui.finderLastResult = nil
        ui.finderNeedsSelection = false
        ui.sessionDetails = [:]
        ui.agentTree = AgentTreeDisclosure()
        ui.agentTreeParents = [:]
        ui.finderQuery = ""
        ui.scrollRequest = nil
        panel?.makeFirstResponder(nil)  // before the close path hands key back
        newTaskModel.closeTransients()
        newTaskModel.focus(false)
        settingsModel?.islandClosed()
        ui.hovered = nil
        ui.historyExpanded = false
        ui.historyOpen = false
        ui.peekGeneration = 0
        ui.jumpRecovery = nil
        chosenCard = nil
        voiceOverOnCard = false
        arming.hidden()
    }

    /// Milliseconds from the triggering event to the first main-queue turn after the mode flip.
    private func logOpen(_ opener: Opener) {
        let trigger = triggerTime ?? now
        triggerTime = nil
        let first = !hasOpened
        hasOpened = true
        let log = motionLog
        DispatchQueue.main.async {
            let ms = (ProcessInfo.processInfo.systemUptime - trigger) * 1000
            log.debug("open opener=\(opener.rawValue, privacy: .public) ms=\(ms, format: .fixed(precision: 1)) first=\(first, privacy: .public)")
        }
    }

    private func scheduleCollapse(after delay: TimeInterval, byLeave: Bool) {
        collapseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.ui.hovering, self.ui.mode != .collapsed else { return }
            guard self.leaveCloseMayStart else {
                self.releaseFreeze()
                return
            }
            if self.ui.mode == .peek {
                self.finishPeek(byLeave: byLeave)
            } else {
                self.apply(.collapsed, opener: .click, byLeave: byLeave)
            }
        }
        collapseWork = work
        scheduleClose(delay, work)
    }

    // MARK: Status notices

    /// Shows a notice. The first time it appears while the island is closed, the island opens
    /// itself for the passive dwell, once; the dot stays until the notice is cleared.
    func raiseNotice(_ notice: StatusNotice, announce: Bool = true) {
        let outside = notice.kind == .appUpdate ? pointerOutsideCollapsedNotch() : nil
        if notice.kind == .restartAfterUpdate, isRestoringUpdate { return }
        let isNew = ui.notices.raise(notice)
        if notice.kind == .restartAfterUpdate { readUpdates() }
        syncFrame(for: ui.mode)
        // The newly covered point is a layout change. Keep it outside the hover dwell until the
        // pointer moves on screen, while still letting the user click the wider island.
        if let outside, bodyRect.contains(outside.point) { updateHoverAnchor = outside.screen }
        guard isNew, announce, ui.mode == .collapsed else { return }
        set(.expanded, opener: .notice)
    }

    private func pointerOutsideCollapsedNotch() -> (screen: CGPoint, point: CGPoint)? {
        guard ui.mode == .collapsed, presentation == .notch, let panel, let host else { return nil }
        let screen = pointerLocation()
        let point = host.islandPoint(fromWindow: panel.convertPoint(fromScreen: screen))
        guard !InteractionPolicy.inHitRegion(point, body: bodyRect, wasInside: ui.hovering) else { return nil }
        return (screen, point)
    }

    func clearNotice(_ kind: StatusNotice.Kind) {
        guard ui.notices.contains(kind) else { return }
        ui.notices.clear(kind)
        if kind == .restartAfterUpdate { readUpdates() }
        syncFrame(for: ui.mode)
    }

    private var isRestoringUpdate: Bool {
        MainActor.assumeIsolated {
            if case .restoring = updates?.recoveryPhase { return true }
            return false
        }
    }

    /// Re-reads the bundle on disk. Called as the island opens and by the app's timer.
    func checkForUpdate(announce: Bool = true) {
        guard let updateWatch, !isRestoringUpdate else { return }
        if let notice = updateWatch.notice() {
            raiseNotice(notice, announce: announce)
        } else {
            clearNotice(.restartAfterUpdate)
        }
    }

    /// Runs one attempt to bind the event socket (replaying the spool when it works) and keeps its notice in step.
    func attemptEventSocket(_ start: () throws -> Void) {
        eventSocketResult(EventSocket.bind(start, replaying: store))
    }

    /// The outcome of a bind: nil clears the notice, a failure raises it.
    func eventSocketResult(_ failure: Error?) {
        guard let failure else { return clearNotice(.eventSocketFailed) }
        NSLog("Bellhop: could not listen on \(Paths.socket): \(failure)")
        raiseNotice(.eventSocketFailed(reason: StatusNotice.socketReason(failure)))
    }

    /// The outcome of binding the external signals socket: nil clears the notice, a failure raises it.
    func externalSocketResult(_ failure: Error?) {
        guard let failure else { return clearNotice(.externalSocketFailed) }
        NSLog("Bellhop: could not listen on external socket: \(failure)")
        raiseNotice(.externalSocketFailed(reason: StatusNotice.socketReason(failure)))
    }

    /// Keeps the notice and About in step with the updater. Observation fires before the mutation.
    private func followUpdates(replacingUpdater: Bool = false) {
        updatesEpoch += 1
        let epoch = updatesEpoch
        let weakSelf = WeakController(value: self)
        let (phase, automatic, recovery) = MainActor.assumeIsolated {
            withObservationTracking {
                (updates?.phase, updates?.automaticChecks, updates?.recoveryPhase ?? .unavailable)
            } onChange: {
                DispatchQueue.main.async {
                    guard let self = weakSelf.value, self.updatesEpoch == epoch else { return }
                    self.followUpdates()
                }
            }
        }
        let oldOffer = ui.notices.pendingUpdate
        let next: StatusNotice?
        switch recovery {
        case .restoring: next = nil
        case .saving where phase?.intent != nil: next = nil
        default: next = phase.flatMap(StatusNotice.appUpdate(for:))
        }
        if case .notice(.update(let intent)) = ui.hovered, next?.button?.action != .update(intent) {
            ui.keyHighlighted = false
            ui.hovered = nil
        }
        if let notice = next {
            raiseNotice(notice, announce: false)
        } else {
            clearNotice(.appUpdate)
        }
        applyUpdateSettings(phase, automatic: automatic, recovery: recovery, replacingUpdater: replacingUpdater)
        if oldOffer != ui.notices.pendingUpdate { refreshStatusItem() }
    }

    private func performNotice(_ action: NoticeAction) {
        guard !ui.settingsOpen else { return }
        switch action {
        case .restart:
            guard ui.notices.contains(.restartAfterUpdate), !isRestoringUpdate else { return }
            restartApp?()
        case .retrySocket:
            guard ui.notices.contains(.eventSocketFailed) else { return }
            retryEventSocket?()
        case .retryExternalSocket:
            guard ui.notices.contains(.externalSocketFailed) else { return }
            retryExternalSocket?()
        case .update(let intent):
            guard listViewShowing, ui.notices.targets.contains(.notice(action)) else { return }
            MainActor.assumeIsolated { updates?.perform(intent) }
        }
    }

    // MARK: Session transitions and peeks

    /// Highest-priority peek subject across current sessions and eligible external notices.
    func preferredPeekSubject() -> PeekSubject? {
        guard !ui.privacy.masksDetails else { return nil }
        return PeekPolicy.selectSubject(
            sessions: store.ordered(localWaiting: ui.approval.waiting),
            externalNotices: externalPeekViewReady && !externalActionsBlocked() ? externalStore.activeNoticesSnapshot() : [],
            approvalBlocking: isApprovalBlockingExternalNavigation(nil), localWaiting: ui.approval.waiting
        )
    }

    /// A waiting request may open through its own session peek.
    func reconcileApprovalPeekSuppression() {
        guard ui.mode == .peek,
              isApprovalBlockingExternalNavigation(nil) || (ui.peekSubject?.externalKey != nil && externalActionsBlocked()) else { return }
        ui.peekSubject = nil
        finishPeek()
    }

    private func currentPeekPriority() -> PeekPriority? {
        switch ui.peekSubject {
        case .session(let id):
            return store.sessions[id].map { PeekPriority.of(session: $0, localWaiting: ui.approval.waiting) }
        case .external(let key):
            return activeExternalNotice(source: key.source, id: key.id).map {
                PeekPriority.of(externalUrgency: $0.urgency)
            }
        case nil:
            return nil
        }
    }

    private func queueSessionSound(_ moment: SoundMoment, for session: AgentSession,
                                   attention target: AgentSession.AttentionSound? = nil,
                                   repeatingFailureSince: Date? = nil) {
        let (id, agent) = (session.id, session.agent)
        let checksRequest = moment == .attention || repeatingFailureSince != nil
        let attention = checksRequest
            ? store.prepareAttentionSound(target, in: session, allowReplacement: repeatingFailureSince == nil) : nil
        // Give hook callbacks already on main a chance to resolve a request before it rings.
        // Put every session sound on the same queue to preserve their order.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let repeatingFailureSince {
                guard let attention,
                      let current = store.soundMomentForQueuedFailureRepeat(attention, in: id,
                                                                           since: repeatingFailureSince)
                else { return }
                sounds.play(agent: agent, moment: current)
            } else if checksRequest {
                guard let attention, let current = store.soundMomentForQueuedAttention(attention, in: id) else { return }
                sounds.play(agent: agent, moment: current)
            } else {
                sounds.play(agent: agent, moment: moment)
            }
        }
    }

    func transition(_ s: AgentSession, from old: Phase) {
        let new = s.phase
        // A request that stayed open over a failure brings the same failure back when it clears.
        if new == .error, s.hasKnownFailure { return handOverKnownFailure(s) }
        let notable = new == .attention || new == .error || (new == .yourTurn && old == .working)
        guard notable else {
            // Whatever we were announcing has been dealt with.
            reconcilePeek(after: s.id)
            return
        }
        // A worker's permission over a failure keeps the Failed heading, so it sounds as that failure.
        let shown = s.phaseForDisplay
        let repeatsFailure = shown == .error && s.hasKnownFailure
        var s = s
        if shown == .error { store.noteFailureAnnounced(&s) }
        if let moment = SoundMoment(phase: shown, from: old) {
            queueSessionSound(moment, for: s, repeatingFailureSince: repeatsFailure ? s.peekAlertSince : nil)
        }
        presentSessionAlert(s, urgent: new == .attention || new == .error)
    }

    /// A known failure still stands, so a peek of this session runs its own time, unless a more
    /// urgent alert joined it while the request was open.
    private func handOverKnownFailure(_ s: AgentSession) {
        if !ui.privacy.masksDetails, !isApprovalBlockingExternalNavigation(nil),
           ui.mode == .peek, ui.peekSubject == .session(s.id) {
            handOverPeek(from: s, at: now)
        }
    }

    private func presentSessionAlert(_ s: AgentSession, urgent: Bool) {
        guard !ui.privacy.masksDetails else { return }
        if isApprovalBlockingExternalNavigation(nil) {
            reconcileApprovalPeekSuppression()
            return
        }
        if ui.peekSubject?.externalKey != nil { reconcileApprovalPeekSuppression() }
        if ui.mode == .expanded, recoveryPresentation != .passive || !urgent { return }

        let t = now
        if ui.mode == .peek, ui.peekSubject == .session(s.id) {
            // The old alert has changed; announce its new phase afresh, preferring any
            // higher-priority fresh alert over an error or completion.
            if !handOverPeek(from: s, at: t) { presentPeek(s, at: t) }
            return
        }
        let incomingPriority = PeekPriority.of(session: s, localWaiting: ui.approval.waiting)
        if ui.mode == .peek, let currentPriority = currentPeekPriority(),
           !PeekPolicy.replaces(current: currentPriority, incoming: incomingPriority, coalescing: peekClock.coalesces(at: t)) {
            return
        }
        presentPeek(s, at: t)
    }

    /// Moves a peek of `s` to a more urgent alert that is fresh for the series. False if there is none.
    @discardableResult
    private func handOverPeek(from s: AgentSession, at t: TimeInterval) -> Bool {
        let localWaiting = ui.approval.waiting
        let nextSession = PeekPolicy.replacement(for: s, sessions: store.ordered(localWaiting: localWaiting),
                                                since: ui.peekSince, localWaiting: localWaiting)
        let nextSessionPriority = PeekPriority.of(session: nextSession, localWaiting: localWaiting)
        if let ext = freshExternalPeekCandidate(since: ui.peekSince ?? s.peekAlertSince, excluding: nil),
           PeekPriority.of(externalUrgency: ext.urgency) < nextSessionPriority {
            presentExternalPeek(ext, at: t)
        } else if nextSession.id != s.id {
            presentPeek(nextSession, at: t)
        } else {
            return false
        }
        return true
    }

    /// Handles an admitted, newly alerted external signal on `@MainActor`.
    func externalAlert(_ event: ExternalAlertEvent) {
        let snapshot = externalStore.activeSnapshot()
        guard event.generation == snapshot.generation, event.behavior.alertEligible else { return }
        let activeSnapshot = snapshot.notices
        let activeKeys = Set(activeSnapshot.map { ExternalNoticeKey(source: $0.source, id: $0.id) })
        externalPeekArrivalTimes = externalPeekArrivalTimes.filter { activeKeys.contains($0.key) }

        guard let stored = activeSnapshot.first(where: {
            $0.source == event.source && $0.notice.id == event.notice.id && $0.notice.eventID == event.notice.eventID
        }) else { return }
        if let phoneNotifications {
            let source = stored.source, id = stored.id, order = stored.receivedOrder, generation = snapshot.generation
            MainActor.assumeIsolated {
                _ = phoneNotifications.externalAlert(event) { [weak externalStore] in
                    guard let current = externalStore?.activeSnapshot(), current.generation == generation else { return false }
                    return current.notices.contains { $0.source == source && $0.id == id && $0.receivedOrder == order }
                }
            }
        }

        let key = ExternalNoticeKey(source: event.source, id: event.notice.id)
        let arrivedAt = wallClock()
        externalPeekArrivalTimes[key] = arrivedAt

        let moment: SoundMoment = if event.behavior.gentleChime {
            .finished
        } else {
            switch event.notice.urgency {
            case .attention: .attention
            case .error: .error
            case .done: .finished
            }
        }
        sounds.play(agent: event.source, moment: moment)
        guard !ui.privacy.masksDetails else { return }

        if externalActionsBlocked() {
            reconcileApprovalPeekSuppression()
            return
        }

        guard externalPeekViewReady else { return }

        let incomingPriority = PeekPriority.of(externalUrgency: stored.urgency)
        if ui.mode == .expanded, recoveryPresentation != .passive || !incomingPriority.isUrgent { return }

        let t = now
        if ui.mode == .peek, let currentPriority = currentPeekPriority(),
           ui.peekSubject != .external(key),
           !PeekPolicy.replaces(current: currentPriority, incoming: incomingPriority, coalescing: peekClock.coalesces(at: t)) {
            return
        }
        presentExternalPeek(stored, arrivedAt: arrivedAt, at: t)
    }

    /// A session left the store (dismissed or expired). A recovery notice for it has nothing left
    /// to act on, so it goes; then the peek is reconciled.
    func sessionRemoved(_ id: String) {
        if ui.permissionReview?.sessionID == id { set(.collapsed) }
        holdFilteredSelection(of: id)
        ui.sessionDetails.removeValue(forKey: id)
        if ui.returnBrief.inspection?.id == id { returnToBriefing() }
        if ui.hovered?.sessionDetailsID == id {
            ui.hovered = nil
            ui.keyHighlighted = false
        }
        if ui.scrollRequest?.target == .sessionDetails(id) { ui.scrollRequest = nil }
        if let phoneNotifications {
            MainActor.assumeIsolated { phoneNotifications.sessionRemoved(id) }
        }
        if ui.agentTree.openSessions[id] != nil || ui.hovered?.agentTreeSessionID == id {
            ui.reconcileAgentTree(in: store.ordered)
        }
        if let recovery = ui.jumpRecovery, !recovery.isRecent, recovery.sessionID == id {
            clearJumpRecovery()
            if recoveryPresentation == .afterPeek { recoveryPresentation = nil }
        }
        reconcilePeek(after: id)
    }

    /// Keep another unresolved alert visible if the announced session resolves or disappears.
    /// Only a fresh alert (see `PeekPolicy`) comes back; alerts that were waiting before the
    /// peek series began are not re-announced.
    func reconcilePeek(after id: String) {
        if isApprovalBlockingExternalNavigation(nil) {
            reconcileApprovalPeekSuppression()
            return
        }
        guard ui.mode == .peek, ui.peekSubject == .session(id) else { return }
        if presentNextFreshAlert(excludingSessionID: id, excludingExternal: nil) {
            return
        }
        if store.sessions[id] == nil || !ui.hovering {
            finishPeek()
        }
    }

    /// Reconciles an active external-signal peek after dismissal, omission, or expiry.
    func reconcileExternalPeek(after key: ExternalNoticeKey) {
        if externalActionsBlocked() {
            reconcileApprovalPeekSuppression()
            return
        }
        guard ui.mode == .peek, ui.peekSubject == .external(key) else { return }
        if presentNextFreshAlert(excludingSessionID: nil, excludingExternal: key) {
            return
        }
        if activeExternalNotice(source: key.source, id: key.id) == nil || !ui.hovering {
            ui.peekSubject = nil
            finishPeek()
        }
    }

    private func presentNextFreshAlert(excludingSessionID: String?, excludingExternal: ExternalNoticeKey?) -> Bool {
        guard let since = ui.peekSince else { return false }
        let freshSessions = PeekPolicy.freshAlerts(
            in: store.ordered(localWaiting: ui.approval.waiting),
            since: since,
            excluding: excludingSessionID ?? ""
        )
        let freshExternals = freshExternalPeekCandidates(since: since, excluding: excludingExternal)
        guard let winner = PeekPolicy.selectSubject(
            sessions: freshSessions,
            externalNotices: freshExternals,
            approvalBlocking: isApprovalBlockingExternalNavigation(nil), localWaiting: ui.approval.waiting
        ) else {
            return false
        }
        switch winner {
        case .session(let sessionID):
            guard let next = freshSessions.first(where: { $0.id == sessionID }) else { return false }
            presentPeek(next, at: now)
            return true
        case .external(let extKey):
            guard let next = freshExternals.first(where: { $0.source == extKey.source && $0.id == extKey.id }) else { return false }
            presentExternalPeek(next, at: now)
            return true
        }
    }

    private func freshExternalPeekCandidates(since: Date, excluding: ExternalNoticeKey?) -> [StoredExternalNotice] {
        guard externalPeekViewReady, !externalActionsBlocked() else { return [] }
        return externalStore.activeNoticesSnapshot().filter { item in
            let key = ExternalNoticeKey(source: item.source, id: item.id)
            guard key != excluding,
                  item.behavior?.alertEligible == true,
                  let arrived = externalPeekArrivalTimes[key],
                  arrived >= since else { return false }
            return true
        }
    }

    private func freshExternalPeekCandidate(since: Date, excluding: ExternalNoticeKey?) -> StoredExternalNotice? {
        let candidates = freshExternalPeekCandidates(since: since, excluding: excluding)
        return candidates.first { $0.urgency == .attention || $0.urgency == .error } ?? candidates.first
    }

    private func finishPeek(byLeave: Bool = false) {
        if recoveryPresentation == .afterPeek {
            set(.expanded, opener: .jumpRecovery)
        } else {
            apply(.collapsed, opener: .click, byLeave: byLeave)
        }
    }

    private func presentPeek(_ s: AgentSession, at t: TimeInterval) {
        guard !isApprovalBlockingExternalNavigation(nil) else {
            reconcileApprovalPeekSuppression()
            return
        }
        presentPeekSubject(.session(s.id), duration: PeekClock.duration(for: s.phase), since: s.peekAlertSince, at: t)
    }

    private func presentExternalPeek(_ item: StoredExternalNotice, arrivedAt: Date? = nil, at t: TimeInterval) {
        guard externalPeekViewReady else { return }
        guard !externalActionsBlocked() else {
            reconcileApprovalPeekSuppression()
            return
        }
        let key = ExternalNoticeKey(source: item.source, id: item.id)
        let since = arrivedAt ?? externalPeekArrivalTimes[key] ?? wallClock()
        presentPeekSubject(.external(key), duration: PeekClock.duration(forExternal: item.urgency), since: since, at: t)
    }

    private func presentPeekSubject(_ subject: PeekSubject, duration: TimeInterval, since: Date, at t: TimeInterval) {
        guard !ui.privacy.masksDetails else { return }
        // Another row sits under a pointer that may be resting on the peek.
        if ui.mode == .peek, let shownSubject = ui.peekSubject, shownSubject != subject {
            targetChangedAt = t
            changeAnchor = lastPointerOnScreen.map { (local: lastPointer, screen: $0) }
            ui.permissionNotification = nil
        }
        ui.peekSubject = subject
        // The series start only ever stays or is set; a stale alert must not pull it earlier.
        ui.peekSince = ui.peekSince ?? since
        ui.peekGeneration += 1
        peekClock.start(duration: duration, at: t)
        peekWork?.cancel()
        peekWork = nil
        set(.peek, opener: .peek)
        if ui.hovering {  // a pointer resting under the peek holds it open
            peekClock.pause(at: t)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ui.mode == .peek, !self.ui.hovering else { return }
            self.finishPeek()
        }
        peekWork = work
        scheduleClose(duration, work)
    }

    // MARK: Actions

    func jump(_ s: AgentSession) {
        startLiveJump(s, action: runJump)
    }

    private func startLiveJump(_ s: AgentSession, waitingOnly: Bool = false, preserveEditor: Bool = false,
                               action: @escaping (AgentSession, @escaping (JumpIssue?) -> Void) -> Void) {
        guard !ui.privacy.masksDetails else { return }
        // The terminal is where this session's request goes now, so the agent's own prompt takes it
        // back. Every way into a session's terminal passes here, the waiting hot key included.
        if hasWaitingRequest(s.id) {
            approvals.handBack(s.id)
            approvalsChanged()
        }
        let attempt = beginJump(preserveEditor: preserveEditor)
        let run: (AgentSession) -> Void = { [weak self] session in
            self?.queueJump(attempt, sessionID: session.id) { [weak self] done in
                if waitingOnly {
                    guard let current = self?.store.sessionForJump(session.id), current.startedAt == session.startedAt,
                          current.phase == .attention else {
                        return done(nil)
                    }
                    action(current, done)
                } else {
                    action(session, done)
                }
            }
        }
        if store.deferJumpIfNeeded(s.id, completion: run) { return }
        // One runloop turn later, so the close spring commits first.
        DispatchQueue.main.async { run(s) }
    }

    private func resumeRecent(id: String, preserveEditor: Bool = false) {
        guard let entry = history.entries.first(where: { $0.id == id }) else { return }
        let attempt = beginJump(preserveEditor: preserveEditor)
        DispatchQueue.main.async { [weak self, runResume] in
            self?.queueJump(attempt, sessionID: id, isRecent: true) { runResume(entry, $0) }
        }
    }

    private func currentJumpIO() -> JumpIO {
        guard let cancellation = dispatchingJumpCancellation else { return jumpIO }
        return jumpIO.scoped(to: cancellation)
    }

    private func cancelInFlightJump() {
        jumpAttempt = nil
        pendingJump = nil
        runningJumpCancellation?.cancel()
    }

    private func beginJump(preserveEditor: Bool = false) -> UUID {
        let attempt = UUID()
        jumpAttempt = attempt
        pendingJump = nil
        runningJumpCancellation?.cancel()
        clearJumpRecovery()
        preserveFinderOnResign = preserveEditor && ui.finderOpen
        if preserveEditor {
            cancelCollapse()
            leaveHeld = true
        } else {
            set(.collapsed)
        }
        return attempt
    }

    /// Finish or cancel an already-started activation before issuing a newer one so the older
    /// terminal command cannot take focus back. Keep only the latest waiting action.
    private func queueJump(_ attempt: UUID, sessionID: String, isRecent: Bool = false,
                           run: @escaping (@escaping (JumpIssue?) -> Void) -> Void) {
        enqueueSerializedJump(attempt) { [weak self] _, releaseSlot in
            run { [weak self] issue in
                let wasLatestAttempt = self?.jumpAttempt == attempt
                releaseSlot()
                if wasLatestAttempt {
                    self?.presentJumpIssue(issue, sessionID: sessionID, isRecent: isRecent)
                }
            }
        }
    }

    /// Runs `work` exclusively on the single serialized jump slot, guaranteeing `runningJump` is
    /// released at most once even if a completion callback fires repeatedly or late.
    private func enqueueSerializedJump(
        _ attempt: UUID,
        work: @escaping (_ cancellation: JumpCancellation, _ releaseSlot: @escaping () -> Void) -> Void
    ) {
        guard jumpAttempt == attempt else { return }
        let start = { [weak self] in
            guard let self, self.jumpAttempt == attempt else { return }
            let cancellation = JumpCancellation()
            self.runningJump = attempt
            self.runningJumpCancellation = cancellation
            var slotReleased = false
            let releaseSlotOnce: () -> Void = { [weak self] in
                guard !slotReleased else { return }
                slotReleased = true
                guard let self, self.runningJump == attempt else { return }
                self.runningJump = nil
                self.runningJumpCancellation = nil
                if self.jumpAttempt == attempt {
                    self.jumpAttempt = nil
                }
                let pending = self.pendingJump
                self.pendingJump = nil
                pending?()
            }
            let previous = self.dispatchingJumpCancellation
            self.dispatchingJumpCancellation = cancellation
            defer { self.dispatchingJumpCancellation = previous }
            work(cancellation, releaseSlotOnce)
        }
        if runningJump == nil {
            start()
        } else {
            pendingJump = start
            runningJumpCancellation?.cancel()
        }
    }

    // MARK: Approval-isolated external signal navigation

    private var pinnedSignals: PinnedSignals {
        pinnedSignals(from: externalStore.activeSnapshot())
    }

    private func pinnedSignals(from snapshot: ExternalNoticeStore.ActiveSnapshot) -> PinnedSignals {
        guard !externalActionsBlocked() else { return .empty }
        return PinnedSignals.make(ui, snapshot: snapshot)
    }

    private var returnBriefPresentation: ReturnBriefPresentation {
        returnBrief(from: externalStore.activeSnapshot())
    }

    private func returnBrief(from snapshot: ExternalNoticeStore.ActiveSnapshot) -> ReturnBriefPresentation {
        guard !externalActionsBlocked() else { return .empty }
        return ReturnBriefPresentation.make(ui, store: store, snapshot: snapshot)
    }

    private func isVisibleBriefTarget(_ target: IslandTarget) -> Bool {
        guard listViewShowing, target.isReturnBriefTarget else { return false }
        if target == .backToReturnBrief { return ui.briefInspectionShowing && !externalActionsBlocked() }
        let brief = returnBriefPresentation
        if target == .returnBriefCost { return briefCostAvailable(brief) }
        return brief.targets.contains(target)
    }

    private func briefCostAvailable(_ brief: ReturnBriefPresentation) -> Bool {
        guard brief.costSummary(ui, sessions: store.ordered) != nil else { return false }
        return Metrics.glanceLayout(ui, now: wallClock(), minimumBriefHeightForCost: brief.minimumHeight).briefCostHeight > 0
    }

    private func isVisibleSignalTarget(_ target: IslandTarget) -> Bool {
        if target == .openSignals { return listViewShowing && !ui.briefInspectionShowing && pinnedSignals.count > 0 }
        guard ui.mode == .expanded, ui.destination == .signals, ui.permissionReview == nil else { return false }
        return pinnedSignals.targets.contains(target)
    }

    private func openPinnedSignals(from opener: IslandTarget, details receipt: SignalReceipt? = nil) {
        guard listViewShowing, !externalActionsBlocked() else { return }
        let pins = pinnedSignals
        guard pins.count > 0, receipt.map({ receipt in pins.pinned.contains { $0.signal.receipt == receipt } }) ?? true else { return }
        let height = frameSize.height
        ensureKeyForTyping()
        cancelCollapse()
        guard beginDestination(.signals, opener: opener) else { return }
        if let receipt {
            if !pins.shownPinned.contains(where: { $0.signal.receipt == receipt }) { ui.signalsExpanded = true }
            ui.expandedExternalDetails.insert(receipt)
            selectWithKeyboard(receipt.toggle)
            ui.navigationFocus = IslandFocusRequest(focus: .target(receipt.toggle))
        } else {
            ui.navigationFocus = IslandFocusRequest(focus: .heading)
        }
        syncJumpHints()
        syncArming()
        frameChanged(from: height)
    }

    private func toggleSignalsDisclosure() {
        guard ui.mode == .expanded, ui.destination == .signals, pinnedSignals.hasDisclosure else { return }
        let height = frameSize.height
        ui.signalsExpanded.toggle()
        if let hovered = ui.hovered, hovered.isSignalTarget, !pinnedSignals.targets.contains(hovered) {
            selectWithKeyboard(.signalsDisclosure)
        }
        frameChanged(from: height)
    }

    private func dismissReturnBrief() {
        guard listViewShowing, !returnBriefPresentation.isEmpty else { return }
        let height = frameSize.height
        ui.returnBrief.endPresentation()
        clearDestinationFocus()
        ui.navigationFocus = IslandFocusRequest(focus: .heading)
        syncJumpHints()
        frameChanged(from: height)
    }

    private func showBriefSessionDetails(_ id: String, context: UUID) {
        guard !externalActionsBlocked(), store.sessionContext(for: id) == context else { return }
        let height = frameSize.height
        let opensDetails = ui.sessionDetails[id] == nil
        if opensDetails { toggleSessionDetails(id) }
        guard let details = ui.sessionDetails[id] else { return }
        ui.returnBrief.inspection = ReturnBrief.Inspection(id: id, context: context, openedDetails: opensDetails)
        clearDestinationFocus()
        let target = IslandTarget.sessionDetails(id)
        selectWithKeyboard(target)
        ui.scrollRequest = IslandScrollRequest(target: target, detailsHeight: details.height)
        ui.navigationFocus = IslandFocusRequest(focus: .target(.jump(id)), sessionContext: context) { [weak store] in
            store?.sessionContext(for: $0)
        }
        syncJumpHints()
        frameChanged(from: height)
    }

    @discardableResult
    private func endBriefInspection() -> ReturnBrief.Inspection? {
        guard let inspection = ui.returnBrief.inspection else { return nil }
        ui.returnBrief.inspection = nil
        if inspection.openedDetails || store.sessionContext(for: inspection.id) != inspection.context {
            ui.sessionDetails.removeValue(forKey: inspection.id)
        }
        return inspection
    }

    func reconcileBriefInspection() {
        guard let inspection = ui.returnBrief.inspection, store.sessionContext(for: inspection.id) != inspection.context else { return }
        returnToBriefing()
    }

    private func returnToBriefing() {
        guard let inspection = endBriefInspection(), listViewShowing else { return }
        let height = frameSize.height
        clearDestinationFocus()
        let opener = inspection.opener
        if isVisibleBriefTarget(opener) {
            selectWithKeyboard(opener)
            ui.navigationFocus = IslandFocusRequest(focus: .target(opener))
        } else if !externalActionsBlocked() {
            ui.navigationFocus = IslandFocusRequest(focus: .heading)
        }
        syncJumpHints()
        frameChanged(from: height)
    }

    private func performExternalNotice(_ action: ExternalNoticeAction, receivedOrder: UInt64?) {
        guard !externalActionsBlocked() else { return }
        switch action {
        case .open(let source, let id, let destination):
            startExternalNoticeJump(source: source, id: id, receivedOrder: receivedOrder, expectedDestination: destination)
        case .toggleDetail(let source, let id):
            guard let notice = activeExternalNotice(source: source, id: id, receivedOrder: receivedOrder) else { return }
            toggleExternalNoticeDetail(SignalReceipt(notice))
        case .dismiss(let source, let id):
            dismissExternalNotice(source: source, id: id, receivedOrder: receivedOrder)
        }
    }

    /// Dismisses one external signal silently, recording `(id, event_id)` in `externalStore` so
    /// subsequent snapshots do not resurrect it while unexpired.
    @discardableResult
    func dismissExternalNotice(source: String, id: String, receivedOrder: UInt64? = nil) -> Bool {
        guard !externalActionsBlocked() else { return false }
        guard externalStore.dismiss(source: source, id: id, receivedOrder: receivedOrder) else { return false }
        let key = ExternalNoticeKey(source: source, id: id)
        if ui.hovered?.externalNoticeKey == key {
            ui.keyHighlighted = false
            ui.hovered = nil
        }
        ui.expandedExternalDetails = ui.expandedExternalDetails.filter { $0.key != key }
        if ui.unavailableSignalDestination?.externalNoticeKey == key { ui.unavailableSignalDestination = nil }
        externalPeekArrivalTimes.removeValue(forKey: key)
        reconcileExternalPeek(after: key)
        return true
    }

    /// Approval-isolated navigation for an external signal row.
    ///
    /// Never calls `startLiveJump` and never calls `approvals.handBack`.
    /// Checks the approval boundary before starting any lookup and inside
    /// `isStillValid()` right before every deferred side effect.
    /// - If invalidated (approval arrives, notice disappears, its receipt or destination changes,
    ///   or session `lifecycleGeneration`/`routingRevision` changes during async lookup), aborts with
    ///   zero terminal activation, zero `handBack`, and zero browser URL open.
    /// - If unavailable and not invalidated (0 or `>= 2` matching live sessions, empty `worktree`, or
    ///   strict `Jumper` reports an unavailable destination), falls back to validated `notice.url` via
    ///   `openPullRequest`, else highlights the first matching `.jump` row when `>= 2` sessions share
    ///   `worktree`, else shows unavailability in the inline details.
    func startExternalNoticeJump(source: String, id: String, receivedOrder: UInt64? = nil,
                                 expectedDestination: SignalDestination? = nil) {
        let snapshot = externalStore.activeSnapshot()
        guard let stored = snapshot.notices.first(where: {
            $0.source == source && $0.id == id && (receivedOrder == nil || $0.receivedOrder == receivedOrder)
        }) else { return }
        let destination = SignalDestination(stored)
        guard expectedDestination == nil || expectedDestination == destination else { return }

        guard !externalActionsBlocked() else {
            JumpLog.notice("externalJump source=\(source): blocked by active approval")
            return
        }

        let targetWorktree = destination.worktree
        let isNoticeStillCurrent: () -> StoredExternalNotice? = { [weak self] in
            guard let current = self?.activeExternalNotice(source: source, id: id, receivedOrder: stored.receivedOrder,
                                                           generation: snapshot.generation),
                  SignalDestination(current) == destination else { return nil }
            return current
        }

        guard let targetWorktree else {
            handleUnavailableExternalNotice(
                targetWorktree: nil,
                isNoticeStillCurrent: isNoticeStillCurrent
            )
            return
        }

        let candidates = matchingSessions(forNormalizedWorktree: targetWorktree)
        guard !candidates.contains(where: { externalActionsBlocked($0.id) }) else {
            JumpLog.notice("externalJump source=\(source): blocked by candidate session approval")
            return
        }
        guard candidates.count == 1, let candidate = candidates.first else {
            handleUnavailableExternalNotice(
                targetWorktree: targetWorktree,
                isNoticeStillCurrent: isNoticeStillCurrent
            )
            return
        }

        let candidateID = candidate.id
        guard store.sessionForJump(candidateID) != nil else {
            handleUnavailableExternalNotice(
                targetWorktree: targetWorktree,
                isNoticeStillCurrent: isNoticeStillCurrent
            )
            return
        }

        startStrictSignalJump(candidateID, isCurrent: { _ in isNoticeStillCurrent() != nil }) { controller, _ in
            controller.handleUnavailableExternalNotice(targetWorktree: targetWorktree,
                                                       isNoticeStillCurrent: isNoticeStillCurrent)
        }
    }

    private func startStrictSignalJump(
        _ id: String,
        isCurrent: @escaping (IslandController) -> Bool,
        unavailable: @escaping (IslandController, JumpIssue) -> Void
    ) {
        guard !externalActionsBlocked(), !externalActionsBlocked(id),
              let context = store.sessionContext(for: id), isCurrent(self) else { return }
        let lifecycle = store.lifecycleGeneration
        let revision = store.routingRevision(for: id)
        let attempt = UUID()
        jumpAttempt = attempt
        signalJumpAttempt = attempt
        pendingJump = nil
        runningJumpCancellation?.cancel()

        enqueueSerializedJump(attempt) { [weak self] cancellation, releaseSlot in
            let isStillValid: () -> Bool = { [weak self] in
                guard let self, !cancellation.isCancelled, self.jumpAttempt == attempt,
                      !self.externalActionsBlocked(), !self.externalActionsBlocked(id),
                      self.store.lifecycleGeneration == lifecycle, self.store.routingRevision(for: id) == revision,
                      self.store.sessionContext(for: id) == context else { return false }
                return isCurrent(self)
            }
            guard let self, isStillValid(), let session = self.store.sessionForJump(id) else {
                releaseSlot()
                return
            }
            let isDestinationValid: (Int32?, ProcessTree.KernelStartTime?, CodexTerminals.Terminal?) -> Bool = {
                [weak self] pid, start, terminal in
                guard let self, isStillValid() else { return false }
                return self.store.isResolvedDestinationValid(
                    for: id, resolvedPID: pid, resolvedStart: start, codexTerminal: terminal,
                    expectedLifecycleGeneration: lifecycle, expectedRoutingRevision: revision
                )
            }
            self.runExternalStrictJump(session, isStillValid, isDestinationValid) { [weak self] result in
                let valid = isStillValid()
                releaseSlot()
                guard let self, valid else { return }
                switch result {
                case .activated, .postActivationTimeout:
                    if self.ui.mode != .collapsed, !self.ui.editorOpen { self.set(.collapsed) }
                case .invalidated: break
                case .unavailable(let issue): unavailable(self, issue)
                }
            }
        }
    }

    private func handleUnavailableExternalNotice(
        targetWorktree: String?,
        isNoticeStillCurrent: () -> StoredExternalNotice?
    ) {
        guard !externalActionsBlocked(),
              let current = isNoticeStillCurrent() else {
            return
        }

        let liveMatches = targetWorktree.map { matchingSessions(forNormalizedWorktree: $0) } ?? []
        guard !liveMatches.contains(where: { externalActionsBlocked($0.id) }) else {
            JumpLog.notice("externalJump source=\(current.source): blocked by candidate session approval")
            return
        }

        if let validURL = current.notice.parsedURL {
            guard !externalActionsBlocked(),
                  isNoticeStillCurrent() != nil else {
                return
            }
            cancelInFlightJump()
            openPullRequest(validURL)
            if ui.mode != .collapsed, !ui.editorOpen {
                set(.collapsed)
            }
            return
        }
        if !current.notice.url.isEmpty {
            JumpLog.notice("externalJump source=\(current.source): refused non-public-GitHub URL fallback")
        }

        if liveMatches.count >= 2, let first = liveMatches.first {
            guard !externalActionsBlocked(), isNoticeStillCurrent() != nil else { return }
            cancelInFlightJump()
            if ui.mode == .peek {
                set(.expanded, opener: .click)
            }
            if ui.destination == .signals { navigateBack(from: .signals) }
            dismissReturnBrief()
            selectWithKeyboard(.jump(first.id))
            return
        }

        guard !externalActionsBlocked(), let liveNotice = isNoticeStillCurrent() else { return }
        let receipt = SignalReceipt(liveNotice)
        if targetWorktree != nil {
            cancelInFlightJump()
            ui.expandedExternalDetails.insert(receipt)
            ui.unavailableSignalDestination = receipt.open(to: SignalDestination(liveNotice))
            if ui.mode == .expanded { frameChanged(from: frameSize.height) }
        } else {
            toggleExternalNoticeDetail(receipt)
        }
    }

    private func toggleExternalNoticeDetail(_ receipt: SignalReceipt) {
        ui.toggleExternalNoticeDetail(receipt)
        if ui.mode == .expanded { frameChanged(from: frameSize.height) }
    }

    private func activeExternalNotice(source: String, id: String, receivedOrder: UInt64? = nil,
                                      generation: UInt64? = nil) -> StoredExternalNotice? {
        let snapshot = externalStore.activeSnapshot()
        guard generation == nil || snapshot.generation == generation else { return nil }
        return snapshot.notices.first {
            $0.source == source && $0.id == id && (receivedOrder == nil || $0.receivedOrder == receivedOrder)
        }
    }

    static func normalizedExternalWorktree(of stored: StoredExternalNotice) -> String? {
        guard !stored.notice.worktree.isEmpty else { return nil }
        let raw = stored.resolvedWorktree ?? stored.notice.worktree
        return lexicalNormalizeDirectoryPath(raw)
    }

    static func lexicalNormalizeDirectoryPath(_ path: String) -> String? {
        guard path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        var segments: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !segments.isEmpty { segments.removeLast() }
                continue
            }
            segments.append(part)
        }
        if segments.first == "private", segments.count >= 2 {
            let second = segments[1]
            if second == "tmp" || second == "var" || second == "etc" {
                segments.removeFirst()
            }
        }
        return "/" + segments.joined(separator: "/")
    }

    private func matchingSessions(forNormalizedWorktree targetWorktree: String) -> [AgentSession] {
        let ordered = ui.ordered(store)
        let orderedInIsland = Metrics.groups(ordered, frozen: ui.frozen).flatMap(\.sessions)
        let sessionsToScan = orderedInIsland.isEmpty ? ordered : orderedInIsland
        return sessionsToScan.filter { session in
            Self.sessionMatchesNormalizedWorktree(session, targetWorktree: targetWorktree)
        }
    }

    private static func sessionMatchesNormalizedWorktree(_ session: AgentSession, targetWorktree: String) -> Bool {
        if let checkoutPath = session.checkout?.path,
           let normalizedCheckout = lexicalNormalizeDirectoryPath(checkoutPath) {
            return normalizedCheckout == targetWorktree
        }
        for candidate in [session.tuiCwd, session.cwd] where !candidate.isEmpty {
            guard let normalizedDir = lexicalNormalizeDirectoryPath(candidate) else { continue }
            if normalizedDir == targetWorktree {
                return true
            }
        }
        return false
    }

    private func presentJumpIssue(_ issue: JumpIssue?, sessionID: String, isRecent: Bool) {
        guard let issue else { return }
        let height = frameSize.height
        recoveryLayoutChangedAt = now
        ui.jumpRecovery = JumpRecovery(sessionID: sessionID, issue: issue, isRecent: isRecent)
        switch ui.mode {
        case .collapsed: set(.expanded, opener: .jumpRecovery)
        case .peek: recoveryPresentation = .afterPeek
        case .expanded: frameChanged(from: height)
        }
    }

    private func clearJumpRecovery() {
        guard ui.jumpRecovery != nil else { return }
        let height = frameSize.height
        ui.jumpRecovery = nil
        if ui.hovered?.isJumpRecoveryAction == true {
            ui.keyHighlighted = false
            ui.hovered = nil
        }
        if ui.mode == .expanded { frameChanged(from: height) }
    }

    // MARK: Settings

    /// A settings control was clicked or pressed. A route change drops the field's keyboard focus,
    /// and one that makes the island shorter holds the leave rule until the pointer is inside again.
    private func performSettings(_ action: SettingsAction) {
        guard ui.permissionReview == nil else { return }
        if action.requiresOpenAbout, ui.mode != .expanded || !ui.settingsOpen || ui.newTaskOpen { return }
        if settingsModel == nil { wireSettings() }
        guard let model = settingsModel else { return }
        switch action {
        case .requestRestore(let target):
            guard canRestore(target, model: model) else { return }
        case .confirmRestore(let question):
            guard canRestore(question.target, model: model) else { return }
        default: break
        }
        let before = model.route
        let clipDeletion = model.clipDeletion
        let clipDeletionFailure = model.clipDeletionFailure
        let asking = model.confirmingHookOff
        let askingApproval = model.confirmingApprovalOn
        let disconnecting = model.phone.confirmingDisconnect
        let agentsAsking = model.agents.question
        let restartAsking = model.agents.restart.confirmingID
        let restoreAsking = model.confirmingRestore
        let oldPageHeight = model.pageHeight
        let height = frameSize.height
        model.perform(action)
        if model.showsAgentsSearch, model.textFocused,
           action == .agents(.focusSearch) || action == .agents(.clearSearch) {
            ensureKeyForTyping()
        }
        if model.confirmingRestore != restoreAsking { settingsRouteChangedAt = now }
        if model.confirmingHookOff != asking || model.confirmingApprovalOn != askingApproval { hookQuestionChangedAt = now }
        if model.phone.confirmingDisconnect != disconnecting { phoneQuestionChangedAt = now }
        if model.agents.question != agentsAsking { agentsQuestionChangedAt = now }
        if model.agents.restart.confirmingID != restartAsking { agentsRestartQuestionChangedAt = now }
        if model.clipDeletion != clipDeletion || model.clipDeletionFailure != clipDeletionFailure {
            settingsRouteChangedAt = now
            panel?.makeFirstResponder(nil)
        }
        // Another app may have let go of the shortcut since launch.
        if model.route == .general, before != .general, let retry = general.retryShortcuts {
            let shortcuts = retry()
            model.updateSystem { $0.shortcuts = shortcuts }
        }
        if model.route != before || model.pageHeight != oldPageHeight {
            // A Hooks question opening or closing moves only the island's foot. Its own button carries
            // the question's clock (`hookQuestionChangedAt`), so the other buttons are not held for it.
            let hooksQuestionMoved = model.route == .hooks && before == .hooks
                && (model.confirmingHookOff != asking || model.confirmingApprovalOn != askingApproval)
            if !hooksQuestionMoved { settingsRouteChangedAt = now }
            panel?.makeFirstResponder(nil)
            frameChanged(from: height)
        }
        if before == .about || model.route == .about { clearStaleAboutHover(model) }
    }

    private func canRestore(_ target: RestoreTarget, model: SettingsModel) -> Bool {
        guard model.route == .about, model.system.restoreTarget == target, !ui.notices.contains(.restartAfterUpdate)
        else { return false }
        if let notice = updateWatch?.notice() {
            raiseNotice(notice, announce: false)
            return false
        }
        return MainActor.assumeIsolated {
            updates?.phase == model.system.update && updates?.recoveryPhase == .available(target)
        }
    }

    /// The frame is read from the layout constants at once, so a shrink is known before the view
    /// reports it. A shorter island holds the leave rule; the pointer is read against the new body.
    private func frameChanged(from height: CGFloat) {
        syncFrame(for: ui.mode)
        if frameSize.height < height { leaveHeld = true }
        refreshPointer()
    }

    /// What the settings model asks of the window.
    func runSettingsEffect(_ effect: SettingsEffect) {
        if ui.privacy.masksDetails {
            if case .protectPhonePairing(false) = effect { panel?.protectPhoneDetails(false) }
            return
        }
        switch effect {
        case .setOpen(let on): setSettingsOpen(on)
        case .chooseFile: SettingsServices.chooseFile(above: panel) { [weak self] in self?.settingsModel?.fileChosen($0) }
        case .clipOpened:
            settingsRouteChangedAt = now
            panel?.makeFirstResponder(nil)
            frameChanged(from: frameSize.height)
        case .openURL(let url): SettingsServices.open(url)
        case .holdChanged:
            if ui.permissionReview == nil, let model = settingsModel, model.showsAgentsSearch, model.textFocused,
               ui.keyHighlighted {
                ui.keyHighlighted = false
                ui.hovered = nil
            }
            holdsChanged()
        case .refreshHookStatus: refreshHookStatus()
        case .runHook(let agent, let command): runHook(agent, command)
        case .setLocalApproval(let agent, let on): setLocalApproval(agent, on)
        case .setLogin(let on): setLogin(on)
        case .setHoverOpen(let on): general.setHoverOpen(on)
        case .setKeepHistory(let on): general.setKeepHistoryOpen(on)
        case .setShowPullRequests(let on):
            general.setShowPullRequests(on)
            pullRequests?.enabled = on
        case .setShowExternalSignals(let on):
            general.setShowExternalSignals(on)
            retryExternalSocket?()
        case .setClaudeUsage(let on): setClaudeUsage(on)
        case .setShowClaudeCost(let on):
            let success = taskUsage.setShowClaudeCost(on)
            let message = "Could not update estimated-cost sharing. Check Bellhop’s usage folder permissions."
            settingsModel?.updateSystem {
                $0.showClaudeCost = taskUsage.showClaudeCost
                $0.claudeCostError = success ? nil : message
            }
        case .setAgyUsage(let on): setAgyUsage(on)
        case .setShowCodexUsage(let on):
            general.setShowCodexUsage(on)
            taskUsage.showCodex = on
        case .setRefreshUsageWhileIdle(let on):
            general.setRefreshUsageWhileIdle(on)
            taskUsage.refreshUsageWhileIdle = on
        case .setShowProviderDetails(let on):
            let success = taskUsage.setShowProviderDetails(on)
            settingsModel?.updateSystem {
                $0.showProviderDetails = taskUsage.showProviderDetails
                $0.providerDetailsError = success ? nil : on ? SystemRows.providerDetailsSaveError : SystemRows.providerDetailsRevokeError
            }
        case .setWaitingShortcut(let shortcut):
            let shortcuts = general.setWaitingShortcut(shortcut)
            settingsModel?.updateSystem { $0.shortcuts = shortcuts }
        case .openRepository: openExternal(AboutInfo.repositoryURL)
        case .openFeedback: openExternal(AboutInfo.feedbackURL)
        case .restore(let target): MainActor.assumeIsolated { updates?.restore(target) }
        case .update(let intent): MainActor.assumeIsolated { updates?.perform(intent) }
        case .setUpdateChecks(let on): MainActor.assumeIsolated { updates?.setAutomaticChecks(on) }
        case .openReleases: openExternal(AboutInfo.releasesURL)
        case .protectPhonePairing(let on): panel?.protectPhoneDetails(on)
        case .setExternalPhoneAlerts(let on): general.setExternalPhoneAlerts(on)
        case .quit: requestQuit()
        }
    }

    private func requestQuit() {
        guard !isRestoringUpdate else { return }
        quitApp()
    }

    private func setSettingsOpen(_ on: Bool) {
        if on, ui.destination == .questions { navigateBack(from: .questions) }
        let height = frameSize.height
        settingsRouteChangedAt = now  // a click may be aimed at the old page
        if on {
            if ui.newTaskOpen { setNewTaskOpen(false) }
            promoteToClickOpened()
            readGeneral()
        }
        withAnimation(Motion.open) {
            if on { _ = beginDestination(.settings, opener: settingsNavigationOpener) }
            else { endDestination(.settings) }
            syncJumpHints()
        }
        panel?.makeFirstResponder(nil)
        frameChanged(from: height)
        syncArming()
        reconcileApprovalPeekSuppression()
    }

    // MARK: Hooks and General

    /// Reads the login item and the preferences the General page shows.
    private func readGeneral() {
        let login = general.loginEnabled(), hover = general.hoverOpen(), history = general.keepHistoryOpen()
        let pullRequests = general.showPullRequests(), gh = general.githubCLIFound()
        let shortcuts = general.shortcuts()
        let codexUsage = general.showCodexUsage()
        let refreshUsageWhileIdle = general.refreshUsageWhileIdle()
        let externalPhoneAlerts = general.externalPhoneAlerts()
        let externalSignals = general.showExternalSignals()
        let approvalOn = Set(LocalApprovalSetting.agents.filter(localApproval.isOn))
        taskUsage.showCodex = codexUsage
        taskUsage.refreshUsageWhileIdle = refreshUsageWhileIdle
        settingsModel?.phone.externalAlertsEnabled = externalPhoneAlerts
        readClaudeUsage()
        readAgyUsage()
        settingsModel?.updateSystem {
            $0.localApproval.on = approvalOn
            $0.showCodexUsage = codexUsage
            $0.refreshUsageWhileIdle = refreshUsageWhileIdle
            $0.showClaudeCost = taskUsage.showClaudeCost
            $0.showProviderDetails = taskUsage.showProviderDetails
            $0.openAtLogin = login
            $0.loginError = self.login.error
            $0.openOnHover = hover
            $0.keepHistoryOpen = history
            $0.showPullRequests = pullRequests
            $0.showExternalSignals = externalSignals
            $0.githubCLIFound = gh
            $0.shortcuts = shortcuts
        }
    }

    /// Reads what Claude Code's settings hold, so the Usage switch shows the real state.
    private func readClaudeUsage() {
        // What the island already knows shows at once; the forced read below confirms it.
        if let cached = taskUsage.claudeStatus { settingsModel?.updateSystem { $0.claudeStatusRead(cached) } }
        taskUsage.refreshClaudeStatus(force: true)
    }

    /// The same for Antigravity CLI's settings.
    private func readAgyUsage() {
        if let cached = taskUsage.agyStatus { settingsModel?.updateSystem { $0.agyStatusRead(cached) } }
        taskUsage.refreshAgyStatus(force: true)
    }

    /// Every read of a status line, from the island's own refreshes too, keeps the Usage switches in step.
    private func followClaudeStatus() {
        taskUsage.onClaudeCostConsent = { [weak self] on in
            self?.settingsModel?.updateSystem { $0.showClaudeCost = on }
        }
        taskUsage.onProviderDetailsConsent = { [weak self] on in
            self?.settingsModel?.updateSystem {
                $0.showProviderDetails = on
                if !on, $0.providerDetailsError == SystemRows.providerDetailsRevokeError {
                    $0.providerDetailsError = nil
                }
            }
        }
        taskUsage.onClaudeStatus = { [weak self] status in
            guard let self else { return }
            self.settingsModel?.updateSystem {
                $0.claudeStatusRead(status)
                $0.showClaudeCost = self.taskUsage.showClaudeCost
            }
        }
        taskUsage.onAgyStatus = { [weak self] status in
            self?.settingsModel?.updateSystem { $0.agyStatusRead(status) }
        }
    }

    /// The Usage switch was flipped in the running app: the one place Bellhop edits `~/.claude/settings.json`
    /// for usage. The switch moves to what the file holds afterwards, and a refusal says why.
    private func setClaudeUsage(_ on: Bool) {
        taskUsage.setClaudeStatusLine(install: on, onCostRevoked: {
            settingsModel?.updateSystem {
                $0.showClaudeCost = false
                $0.claudeCostError = nil
            }
        }) { [weak self] status, succeeded in
            guard let self else { return }
            self.settingsModel?.updateSystem {
                $0.claudeUsage = status
                $0.showClaudeCost = self.taskUsage.showClaudeCost
                $0.claudeUsageBusy = false
                $0.claudeUsageError = succeeded ? nil : SystemRows.claudeUsageError(status: status, installing: on)
            }
        }
    }

    /// The Antigravity switch was flipped: the one place Bellhop edits `~/.gemini/antigravity-cli/settings.json`.
    private func setAgyUsage(_ on: Bool) {
        taskUsage.setAgyStatusLine(install: on) { [weak self] status, succeeded in
            self?.settingsModel?.updateSystem {
                $0.agyUsage = status
                $0.agyUsageBusy = false
                $0.agyUsageError = succeeded ? nil : SystemRows.agyUsageError(status: status, installing: on)
            }
        }
    }

    /// Changes the login item and says what happened: a failure is in `login.error` for the guide's row,
    /// not only in the log. The General page's switch moves to what the system holds afterwards.
    private func setLogin(_ on: Bool) {
        if !on, !setupStore.loginOffered() { setupStore.markLoginOffered() }
        var failure: String?
        do {
            try general.setLogin(on)
        } catch {
            NSLog("Bellhop: login item: \(error)")
            failure = on ? "Couldn’t add Bellhop to Login Items" : "Couldn’t remove Bellhop from Login Items"
        }
        let actual = general.loginEnabled()
        // Registered, but the system wants approval first: the switch stays off, with the way forward.
        if failure == nil, on, !actual { failure = "Allow Bellhop in System Settings → Login Items" }
        login = SetupLogin(on: actual, error: failure)
        settingsModel?.updateSystem {
            $0.openAtLogin = actual
            $0.loginError = failure
        }
        rebuildSetup()
    }

    /// Settings became visible: every agent's hook status is read again, so the root's Hooks value
    /// is right before anyone opens the page. The last answer stays on screen until the new one arrives.
    private func refreshHookStatus() {
        refreshHooks(force: true)
    }

    /// Every driver reads its agent's hooks again: the registry's agents in its order, then any other.
    private func refreshHooks(force: Bool) {
        let known = AgentDescriptor.all.map(\.id)
        let others = hookDrivers.keys.filter { !known.contains($0) }.sorted { $0.rawValue < $1.rawValue }
        for agent in known + others { hookDrivers[agent]?.refresh(force: force) }
    }

    /// Installs and wires one agent's driver: its state and the end of its commands join the shared state.
    func setHookDriver(_ driver: HookDriving, for agent: AgentID) {
        hookDrivers[agent] = driver
        sharedHooks.states[agent] = driver.state
        driver.onChange = { [weak self, weak driver] in
            guard let self, let driver else { return }
            self.changeHooks { $0.states[agent] = driver.state }
        }
        driver.onFinish = { [weak self] in
            self?.changeHooks { $0.running[agent] = nil }
        }
    }

    /// An install or an uninstall: the Agent connections switches and the guide's
    /// Connect all come here. A second command for an agent that is still running starts nothing.
    func runHook(_ agent: AgentID, _ command: HookCommand) {
        guard let driver = hookDrivers[agent] else { return }
        // The installers rewrite the same file and take no lock, so not while an approval change does.
        guard sharedHooks.running[agent] == nil, !approvalSyncing.contains(agent) else { return }
        if command == .installing, setupStarted {
            // An explicit install cannot count as evidence of a preexisting setup.
            setupLaunch = nil
            if !setupDone, setupStore.load() == nil { setupStore.save(false) }
        }
        if command == .removing { turnApprovalOffWithHooks(agent) }
        changeHooks { $0.running[agent] = command }
        let revision = store.hookReceiptRevision(for: agent)
        driver.run(command) { [store] in store.resetHookReceipt(for: agent, ifUnchangedSince: revision) }
    }

    /// Allow and Deny rides on the agent's hooks. When the user removes them the saved switch goes off
    /// too, so putting the hooks back never turns it on without a new confirmation. Only this agent's
    /// local switch: phone approval is a different setting.
    private func turnApprovalOffWithHooks(_ agent: AgentID) {
        guard LocalApprovalSetting.agents.contains(agent), localApproval.isOn(agent) else { return }
        localApproval.set(false, agent)
        changeApproval {
            $0.on.remove(agent)
            $0.failed.remove(agent)
            $0.untrusted.remove(agent)
        }
    }

    // MARK: Allow and Deny

    /// The installer wired to this controller's hook state, switches and phone pairing, over a runner. A
    /// test hands it a runner that records instead of launching.
    func makeApprovalHooks(run: @escaping ApprovalHooks.Runner) -> ApprovalHooks {
        ApprovalHooks(
            hooksOn: { [weak self] in self?.hookEntries($0) },
            localOn: { [weak self] in self?.localApproval.isOn($0) ?? false },
            phoneOn: { [weak self] in self?.phoneApprovalIsOn($0) },
            run: run)
    }

    /// Whether Bellhop's hooks are in the agent's file, for the approval entry that rides on them: nil
    /// when the status does not say. Codex also reports "not installed" when only one event's hook is
    /// missing, so there it takes a file that names no Bellhop hook.
    private func hookEntries(_ agent: AgentID) -> Bool? {
        let hook = sharedHooks.states[agent] ?? HookState()
        if agent == .codex, hook.condition == .notInstalled, !hook.absentFromFile { return nil }
        return hook.knownEntriesPresent
    }

    private func hooksStatus(_ agent: AgentID) -> Bool? {
        var state = SystemSettingsState()
        state.hooks = sharedHooks.states
        return SystemRows.hooksAreOn(agent: agent, state)
    }

    /// Phone approval is on for the agent, in a pairing that can approve. The entry stays while it is.
    /// Nil when the pairing cannot be read (the Keychain is locked or the record is unusable): the
    /// entry may still be the phone's, so nothing is removed on a guess.
    func phoneApprovalIsOn(_ agent: AgentID) -> Bool? {
        guard let phone = phoneNotifications else { return false }
        return MainActor.assumeIsolated {
            switch phone.state {
            case .unavailable: nil
            case .unpaired: false
            case .paired(let preferences): preferences.canApprove && preferences.approvalEnabled(bucket: agent.rawValue)
            }
        }
    }

    /// The switch is saved before the entry changes, so the island stops offering (or starts) with the click.
    /// While a hooks command rewrites the same file only the save happens: the entry is synced when
    /// that command ends, and by then it reads the saved switch. Before the hook status arrives only
    /// the save happens too: the installer skips a change it cannot decide without the status, and a
    /// skipped change is not tried again, so it waits and runs once with the status known.
    private func setLocalApproval(_ agent: AgentID, _ on: Bool) {
        localApproval.set(on, agent)
        guard hooksStatus(agent) != nil else {
            approvalAwaitingHooks.insert(agent)
            return
        }
        guard sharedHooks.running[agent] == nil else { return }
        syncApproval(agent, shows: true)
    }

    /// Brings the agent's entry in line, one change at a time: one asked for while another runs is
    /// run again when that ends, so the entry follows the latest switches. `shows` puts the row in
    /// its running state until the last change ends.
    private func syncApproval(_ agent: AgentID, shows: Bool) {
        guard LocalApprovalSetting.agents.contains(agent) else { return }
        changeApproval {
            $0.syncing.insert(agent)
            if shows { $0.running.insert(agent) }
        }
        guard approvalSyncing.insert(agent).inserted else {
            approvalResync.insert(agent)
            return
        }
        approvalHooks.sync(agent) { [weak self] result in self?.approvalSynced(agent, result) }
    }

    private func approvalSynced(_ agent: AgentID, _ result: ApprovalSyncResult) {
        approvalSyncing.remove(agent)
        if approvalResync.remove(agent) != nil {
            syncApproval(agent, shows: false)
            return
        }
        if result == .skipped {
            changeApproval {
                $0.running.remove(agent)
                $0.syncing.remove(agent)
            }
            return
        }
        let wasOn = localApproval.isOn(agent)
        var untrusted = false
        var failed = false
        switch result {
        case .installed, .removed, .skipped: break
        case .untrusted: untrusted = wasOn
        case .failed(_, let installing):
            // A failed install nobody asked for here (the phone's) is not this switch's to report.
            failed = wasOn || !installing
            if failed { localApproval.set(false, agent) }
        }
        changeApproval {
            $0.running.remove(agent)
            $0.syncing.remove(agent)
            if untrusted { $0.untrusted.insert(agent) } else { $0.untrusted.remove(agent) }
            if failed {
                $0.failed.insert(agent)
                $0.on.remove(agent)
            } else {
                $0.failed.remove(agent)
            }
        }
    }

    /// An agent's hooks were installed, removed or repaired: its approval entry follows, but only
    /// with the hooks' state known. A change skipped for an unread state is not tried again, so none
    /// is started then, and an awaited one stays awaited until the state arrives.
    private func syncApprovalAfterHooks(_ agent: AgentID) {
        guard let hooksOn = hooksStatus(agent) else { return }
        approvalAwaitingHooks.remove(agent)
        syncApproval(agent, shows: hooksOn && localApproval.isOn(agent))
    }

    /// Changes what the Hooks page shows of the switches, and the island's height with it: the
    /// footers and the failed state come and go.
    private func changeApproval(_ change: (inout LocalApprovalState) -> Void) {
        let height = frameSize.height
        settingsModel?.updateSystem { change(&$0.localApproval) }
        if ui.settingsOpen { frameChanged(from: height) }
    }

    /// The one writer of the shared hook state. What changed is copied to the settings model when there
    /// is one, and the guide is rebuilt. Fields that did not change are left alone in the model.
    private func changeHooks(_ change: (inout SharedHooks) -> Void) {
        let before = sharedHooks
        change(&sharedHooks)
        guard sharedHooks != before else { return }
        let now = sharedHooks
        settingsModel?.updateSystem {
            for (agent, hook) in now.states where before.states[agent] != hook { $0.hooks[agent] = hook }
            if now.running != before.running { $0.running = now.running }
        }
        updateSetupLaunch()
        rebuildSetup()
        for agent in before.running.keys where before.running[agent] == .installing && now.running[agent] == nil {
            offerLoginAfterSetupInstall(agent)
        }
        for agent in LocalApprovalSetting.agents where now.running[agent] == nil
            && (before.running[agent] != nil || approvalAwaitingHooks.contains(agent)) {
            syncApprovalAfterHooks(agent)
        }
    }

    // MARK: First run

    /// Uses the status reads already started by `show()`, including answers delivered immediately.
    func startSetup() {
        guard !setupStarted else { return }
        let stored = setupStore.load()
        setupDone = stored ?? false
        setupLaunch = (stored, ui.mode == .collapsed)
        foundAgents = detectAgents()
        login = SetupLogin(on: general.loginEnabled())
        setupStarted = true
        updateSetupLaunch()
        rebuildSetup()
    }

    private func updateSetupLaunch() {
        guard let launch = setupLaunch else { return }
        let agents = setupAgents
        let hints = hookPresence()
        let hasSessions = !store.sessions.isEmpty
        // The text hints also identify upgrades whose Claude or Codex hook needs replacing.
        let present = agents.contains { hints.contains($0.id) } || exactHookPresent(in: agents, hints: hints)
        if !setupDone, !hasSessions, !present, agents.contains(where: { $0.id == .agy }) {
            // Claude's and Codex's text hints found no hook or could not read the file (a failed Claude
            // read then shows on its row with Try Again, so opening helps), and their status reads must
            // not decide by which arrives first. Antigravity has no hint, so wait for its status.
            switch sharedHooks.states[.agy]?.condition ?? .unknown {
            case .unknown:
                return
            case .failed:
                // Absence is in doubt: store nothing, and leave the guide available for troubleshooting.
                setupLaunch = nil
                return
            default:
                break
            }
        }
        setupLaunch = nil
        if launch.stored == nil {
            setupDone = SetupPolicy.doneAtFirstLaunch(stored: nil, hookPresent: present, hasSessions: hasSessions)
            setupStore.save(setupDone)
        }
        guard launch.mayOpen, ui.mode == .collapsed,
              SetupPolicy.opensAtLaunch(done: setupDone, hookPresent: present, hasSessions: hasSessions) else { return }
        rebuildSetup()
        set(.expanded, opener: .launch)
    }

    /// Rebuilds the guide from the shared state, including hook removals and new receipts.
    private func rebuildSetup() {
        guard setupStarted else { return }
        if !setupDone, !store.liveSessionHookAgents.isEmpty { finishSetup() }
        let hints = hookPresence()
        let agents = setupAgents
        if ui.setupAgents != agents { ui.setupAgents = agents }
        guard SetupPolicy.showsGuide(done: setupDone, hookPresent: exactHookPresent(in: agents, hints: hints)) else {
            if ui.setup != nil { ui.setup = nil }
            return
        }
        let guide = SetupGuide(setupInputs(hints, agents: agents))
        if ui.setup != guide { ui.setup = guide }
    }

    /// The exact answer wins over a text hint, which can describe an old command.
    private func exactHookPresent(in agents: [AgentDescriptor], hints: HookPresence) -> Bool {
        agents.contains { agent in
            let hook = sharedHooks.states[agent.id] ?? HookState()
            switch hook.condition {
            case .unknown, .failed: return hook.entriesPresent == true || hints.contains(agent.id)
            default: return hook.entriesPresent == true
            }
        }
    }

    private func offerLoginAfterSetupInstall(_ agent: AgentID) {
        guard setupInstalls.remove(agent) != nil, let hook = sharedHooks.states[agent],
              SetupInputs.connected(hook, for: agent), visibleSetup?.login != nil,
              !setupStore.loginOffered() else { return }
        setupStore.markLoginOffered()
        if !login.on { setLogin(true) }
    }

    private func setupInputs(_ presence: HookPresence, agents: [AgentDescriptor]) -> SetupInputs {
        var hooks = sharedHooks.states
        // Before the first answer, a file with no mention of the hook is plainly "nothing installed".
        if (hooks[.claude] ?? HookState()).condition == .unknown, !presence.claude {
            hooks[.claude] = .counted(0, of: SetupInputs.eventTotal)
        }
        if (hooks[.codex] ?? HookState()).condition == .unknown, !presence.codex {
            hooks[.codex] = HookState(condition: .notInstalled)
        }
        return SetupInputs(agents: agents, hooks: hooks, running: sharedHooks.running, found: foundAgents,
                           setupDone: setupDone, codexPath: codexHooksPath(),
                           received: store.liveHookAgents, login: login)
    }

    /// While the guide is live, each open reads the agents again (an install done in a terminal shows up).
    /// When it is not live nothing runs.
    private func refreshSetupOnOpen(readStatus: Bool = true) {
        guard setupStarted else { return }
        rebuildSetup()
        guard ui.setup != nil, store.ordered.isEmpty, returnBriefPresentation.isEmpty else { return }
        foundAgents = detectAgents()
        login = SetupLogin(on: general.loginEnabled())
        if readStatus {
            for agent in setupAgents.map(\.id) where sharedHooks.running[agent] == nil {
                hookDrivers[agent]?.refresh(force: false)
            }
        }
        rebuildSetup()
    }

    private func finishSetup() {
        setupLaunch = nil
        guard !setupDone else { return }
        setupDone = true
        setupStore.save(true)
    }

    /// The first session ever seen ends the guide, and a collapsed island peeks it once: a session that has
    /// started but not been prompted is quiet, so without the peek the notch would stay bare.
    private func sessionAdded(_ session: AgentSession) {
        guard setupStarted, !setupDone else { return }
        let peeks = SetupPolicy.peeksFirstSession(done: setupDone, collapsed: ui.mode == .collapsed)
        finishSetup()
        rebuildSetup()
        if peeks { presentPeek(session, at: now) }
    }

    private var visibleSetup: SetupGuide? {
        guard listViewShowing, store.ordered.isEmpty, returnBriefPresentation.isEmpty,
              !ui.briefInspectionShowing else { return nil }
        return ui.setup
    }

    private func performSetup(_ action: SetupAction) {
        guard let guide = visibleSetup else { return }
        switch action {
        case .connect(let agent):
            guard guide.rows.contains(where: { $0.action == action }), hookDrivers[agent] != nil,
                  sharedHooks.running[agent] == nil, !approvalSyncing.contains(agent) else { return }
            setupInstalls.insert(agent)
            runHook(agent, .installing)
        case .toggleLogin:
            guard guide.login != nil else { return }
            setLogin(!login.on)
        case .openDetails:
            if guide.link.action == action { openExternal(SetupLinks.details) }
        case .openTroubleshooting:
            if guide.link.action == action { openExternal(SetupLinks.troubleshooting) }
        }
    }

    private func setNewTaskOpen(_ open: Bool, opener: IslandTarget? = .newTask(.open)) {
        recoveryLayoutChangedAt = now
        if open {
            if ui.settingsOpen {
                settingsModel?.islandClosed()
                setSettingsOpen(false)
            }
            if ui.destination == .questions { navigateBack(from: .questions) }
            promoteToClickOpened()
            newTaskModel.opened(sessions: store.ordered, history: history.entries)
        }
        panel?.makeFirstResponder(nil)
        withAnimation(Motion.open) {
            if open { _ = beginDestination(.newTask, opener: opener) }
            else { endDestination(.newTask) }
            syncJumpHints()
        }
        if !open {
            newTaskModel.closeTransients()
            newTaskModel.focus(false)
        }
        syncFrame(for: ui.mode)
        refreshPointer()
        syncArming()
        reconcileApprovalPeekSuppression()
    }

    private func performNewTask(_ action: NewTaskAction) {
        guard ui.mode == .expanded else { return }
        switch action {
        case .open:
            guard ui.taskUsage != nil, !ui.newTaskOpen else { return }
            setNewTaskOpen(true)
            return
        default: break
        }
        guard ui.newTaskOpen else { return }
        let previousList = newTaskModel.openList
        defer { syncNewTaskList(from: previousList) }
        switch action {
        case .back: navigateBack(from: .newTask)
        case .editPrompt:
            ensureKeyForTyping()
            newTaskModel.requestPromptFocus()
        case .selectHarness(let harness): newTaskModel.select(harness)
        case .recentFolder(let index): newTaskModel.selectRecent(index)
        case .folderList: newTaskModel.toggleList(.folder)
        case .modelList: newTaskModel.toggleList(.model)
        case .effortList: newTaskModel.toggleList(.effort)
        case .destinationList(let list): newTaskModel.toggleList(list)
        case .retryProfiles: newTaskModel.refreshProfiles()
        case .profilePage(let delta):
            newTaskModel.turnProfilePage(delta)
            ui.hovered = nil
            ui.keyHighlighted = false
        case .pickChoice(let kind):
            newTaskModel.pick(kind)
            if kind == .custom, newTaskModel.customEditing { ensureKeyForTyping() }
        case .commitCustom:
            newTaskModel.commitCustom()
            if !newTaskModel.customEditing { panel?.makeFirstResponder(nil) }
        case .retryModels: newTaskModel.retryModels()
        case .chooseFolder:
            guard previousList == .folder, newTaskModel.beginChoosing() else { return }
            SettingsServices.chooseFolder(above: panel) { [weak self] url in
                guard let self else { return }
                let previous = self.newTaskModel.openList
                self.newTaskModel.finishChoosing(url)
                self.syncNewTaskList(from: previous)
            }
        case .launch:
            newTaskModel.launch(using: startTask) { [weak self] in
                guard let self, self.ui.newTaskOpen else { return }
                self.set(.collapsed)
            }
        case .open: break
        }
    }

    private func syncNewTaskList(from previous: NewTaskList?) {
        guard ui.newTaskOpen, previous != newTaskModel.openList else { return }
        if ui.keyHighlighted {
            ui.keyHighlighted = false
            ui.hovered = nil
        }
        recoveryLayoutChangedAt = now
        syncFrame(for: ui.mode)
    }

    /// A hover-opened island becomes click-opened when settings open: it takes key, so the
    /// search field can type. It is a click-opened island in every respect from then on.
    /// A passive jump-recovery open takes no keys by itself, but the gear press is an explicit
    /// click: from then on the island is click-opened and no longer passive.
    /// It gives the island the keyboard and nothing more: the card stays unanswerable until a click on
    /// the card claims the island (`claimIsland`).
    private func promoteToClickOpened() {
        guard let panel, !panel.keyAllowed, KeyPolicy.canBeKey(opener: .click, mode: ui.mode) else { return }
        if recoveryPresentation == .passive { recoveryPresentation = nil }
        panel.keyAllowed = true
        panel.makeKey()
        syncJumpHints()
    }

    /// A click on the search field must make the panel key before the field gets it, so a caret
    /// never shows in a panel that cannot take the keys.
    private func ensureKeyForTyping() {
        guard let panel else { return }
        if !panel.keyAllowed {
            promoteToClickOpened()
        } else if !panel.isKeyWindow {
            panel.makeKey()
        }
    }

    /// A body click while a form is open: typing focus leaves the field, and an island that is
    /// allowed to be key but lost it (the file chooser took it) asks for it back, so Esc works.
    private func takeFocusFromField() {
        guard let panel else { return }
        panel.makeFirstResponder(nil)
        if panel.keyAllowed, !panel.isKeyWindow { panel.makeKey() }
    }

    func panelBecameKey() {
        panelHasKey = true
        syncJumpHints()
    }

    /// The panel lost key (Cmd-Tab, another app, the file chooser). The field cannot keep typing
    /// focus, so the hold ends and a pointer that is outside starts the leave timer.
    func panelResignedKey() {
        panelHasKey = false
        repeatingPromptKeys.removeAll()
        syncJumpHints()
        if ui.finderOpen, !preserveFinderOnResign { setFinderOpen(false, restoreFocus: false) }
        preserveFinderOnResign = false
        if ui.newTaskOpen && newTaskModel.textFocused {
            panel?.makeFirstResponder(nil)
            newTaskModel.focus(false)
        }
        guard ui.settingsOpen, let model = settingsModel, model.textFocused else { return }
        panel?.makeFirstResponder(nil)
        model.setTextFocused(false)
    }

    /// Text focus, a drag or the file chooser started or ended. A hold that ends with the pointer
    /// outside starts the leave timer now.
    private func holdsChanged() {
        refreshPointer()
        guard ui.mode == .expanded, !ui.hovering, leaveCloseMayStart else { return }
        scheduleCollapse(after: Motion.collapseExpanded, byLeave: true)
    }

    private var leaveCloseMayStart: Bool {
        if ui.usageStorageChooser != nil || ui.finderOpen || (ui.newTaskOpen && newTaskModel.holdsOpen) { return false }
        return !leaveHeld && SettingsServices.leaveCloseMayStart(
            settingsOpen: ui.settingsOpen, holds: SettingsHolds(settingsModel), pointerInside: false)
    }

    private var outsideClickCloses: Bool {
        if ui.usageStorageChooser != nil || (ui.newTaskOpen && newTaskModel.choosing) { return false }
        return SettingsServices.outsideClickCloses(settingsOpen: ui.settingsOpen, holds: SettingsHolds(settingsModel))
    }

    /// Whether a mouse-down goes to the AppKit view under it (the field, a drag strip) instead of
    /// being routed by hand. A strip also takes typing focus away from the field.
    func passesToNativeView(inWindow loc: NSPoint) -> Bool {
        guard !ui.privacy.masksDetails, shown == .expanded, let host else { return false }
        let p = host.islandPoint(fromWindow: loc)
        guard let kind = SettingsServices.passThrough(settingsOpen: ui.settingsOpen || ui.newTaskOpen || ui.finderOpen,
                                                       at: p, regions: ui.nativeRegions,
                                                       scrollRegions: ui.scrollRegions),
              kind == .text || ui.settingsOpen else { return false }
        if ui.settingsOpen, settingsModel?.route == .appearance,
           let region = ui.listRegion, !region.contains(p) { return false }
        if kind == .text { ensureKeyForTyping() } else { panel?.makeFirstResponder(nil) }
        return true
    }

    /// Repeat only a Return press that began in the prompt. A Return that focused the editor
    /// cannot start typing when AppKit hands it the rest of that press.
    func swallowsRepeat(keyCode: Int, isRepeat: Bool) -> Bool {
        guard keyCode == KeyPolicy.returnKey || keyCode == KeyPolicy.enterKey else { return false }
        let editingPrompt = ui.newTaskOpen && newTaskModel.focusedField == .prompt
        if !isRepeat {
            if editingPrompt { repeatingPromptKeys.insert(keyCode) }
            else { repeatingPromptKeys.remove(keyCode) }
            return false
        }
        return ui.newTaskOpen && (!editingPrompt || !repeatingPromptKeys.contains(keyCode))
    }

    func endPromptKeyPress(keyCode: Int) {
        repeatingPromptKeys.remove(keyCode)
    }

    /// Whether this key-down belongs to the native text editor.
    func keyGoesToField(keyCode: Int, action: KeyAction? = nil, composing: Bool = false) -> Bool {
        guard !ui.privacy.masksDetails else { return false }
        if ui.finderOpen {
            switch action ?? KeyPolicy.action(keyCode: keyCode, characters: nil) {
            case .find: return false
            case .close, .move, .activate: return composing
            case .none, .jumpIndex, .remove, .left, .right, .space, .allow, .deny, .tab: return true
            }
        }
        if ui.newTaskOpen {
            guard let field = newTaskModel.focusedField else { return false }
            if composing { return true }
            switch action ?? KeyPolicy.action(keyCode: keyCode, characters: nil) {
            case .close: return false
            case .tab where field == .prompt: return false
            case .move where field == .custom && !recoveryKeys.isEmpty: return false
            default: return true
            }
        }
        if ui.settingsOpen, settingsModel?.route == .appearance, keyCode == KeyPolicy.tab, !composing {
            return false
        }
        if ui.settingsOpen, let model = settingsModel, model.showsAgentsSearch, model.textFocused {
            guard ui.permissionReview == nil else { return false }
            switch action ?? KeyPolicy.action(keyCode: keyCode, characters: nil) {
            case .find: return false
            case .close, .move, .tab: return composing
            default: return true
            }
        }
        return SettingsServices.keyGoesToField(
            settingsOpen: ui.settingsOpen, textFocused: settingsModel?.textFocused ?? false, keyCode: keyCode)
    }

    // MARK: Keyboard and hot key

    /// An island key equivalent, intercepted before a native editor consumes it.
    func handleShareCountsShortcut(_ event: NSEvent) -> Bool {
        guard panel?.keyAllowed == true, ui.mode == .expanded, IslandPrivacy.isShareShortcut(event) else { return false }
        if !event.isARepeat, privacyChangedAt.map({ event.timestamp > $0 }) ?? true {
            perform(.shareIslandCounts)
        }
        return true
    }

    /// Promote passive recovery to keyboard interaction before normal hot-key toggling.
    /// Bellhop was opened while it was running: a healthy idle Bellhop draws nothing, so the open says it is there.
    func reopened() {
        guard ui.mode != .expanded else { return }
        set(.expanded, opener: .reopen)
    }

    func hotKeyPressed() {
        triggerTime = now
        let target: IslandMode = recoveryPresentation == .passive ? .expanded : KeyPolicy.hotKeyTarget(from: ui.mode)
        set(target, opener: .hotKey)
    }

    func jumpToNextWaitingSession() {
        guard !ui.privacy.masksDetails else { return }
        guard let target = waitingCycle.next(in: ui.ordered(store), localWaiting: ui.approval.waiting) else { return }
        if ui.destination == .questions {
            // An ordinary waiting jump has its own recovery controls in Glance.
            navigateBack(from: .questions)
            questionReturnGeneration = ui.returnBrief.absenceGeneration
        }
        startLiveJump(target, waitingOnly: true, preserveEditor: ui.editorOpen, action: runJump)
    }

    // MARK: Questions

    private var questionQueue: QuestionFocusQueue {
        let index = store.questionIndex
        return QuestionFocusQueue(index: index, newIDs: ui.returnBrief.newQuestionIDs(in: index))
    }

    private func openQuestions(restoring: Bool = false, from opener: IslandTarget = .findQuestions,
                               selecting selection: QuestionIndex.Entry.ID? = nil) {
        guard listViewShowing, !externalActionsBlocked() else { return }
        let queue = questionQueue
        guard restoring || queue.count > 0 else { return }
        let height = frameSize.height
        ensureKeyForTyping()
        cancelCollapse()
        guard beginDestination(.questions, opener: opener) else { return }
        questionReturnGeneration = nil
        ui.questionSelection.begin(in: queue.ids, restoring: restoring)
        if let selection { ui.questionSelection.select(selection, in: queue.ids) }
        var focus = IslandFocus.heading
        if let id = ui.questionSelection.selected {
            if ui.questionSelection.isReading {
                focus = queue.ids.contains(id) ? .questionWording(id) : .questionEnded(id)
            } else if queue.ids.contains(id) {
                focus = .questionIndexRow(id)
                ui.scrollRequest = IslandScrollRequest(target: .question(.select(id)))
            }
        }
        ui.navigationFocus = IslandFocusRequest(focus: focus)
        syncJumpHints()
        syncArming()
        frameChanged(from: height)
    }

    private func questionKeyTargets() -> [IslandTarget] {
        guard !externalActionsBlocked() else { return [] }
        let queue = questionQueue
        let reading = ui.questionSelection.isReading
        let selected = ui.questionSelection.current(in: queue.ids)
        var targets: [IslandTarget] = [reading ? .question(.showIndex) : .navigationBack(.questions)]
        if let id = selected {
            for delta in [-1, 1] {
                if let adjacent = queue.neighbour(of: id, by: delta) {
                    targets.append(.question(.step(from: id, to: adjacent)))
                }
            }
            if ui.questionJumpInProgress != id { targets.append(.question(.open(id))) }
            if ui.questionRecovery?.id == id, ui.questionRecovery?.offersAutomation == true {
                targets.append(.question(.automationSettings(id)))
            }
        }
        targets += queue.ids.filter { $0 != selected }.map { .question(.select($0)) }
        return targets
    }

    private func handleQuestionKey(_ action: KeyAction) {
        let rows = questionKeyTargets()
        switch action {
        case .close:
            navigateBack(from: .questions)
        case .move(let delta):
            moveQuestionSelection(by: delta)
        case .left, .right:
            moveQuestionSelection(by: action == .left ? -1 : 1)
        case .tab(let delta):
            if let target = KeyPolicy.next(current: ui.hovered, order: rows, delta: delta) { selectWithKeyboard(target) }
        case .activate, .space:
            if let target = ui.hovered, ui.keyHighlighted, rows.contains(target) { perform(target) }
        default:
            break
        }
    }

    private func handleQuestionPageKey(_ keyCode: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard ui.mode == .expanded, ui.destination == .questions,
              modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
              let direction = QuestionFocusPageDirection(keyCode: keyCode) else { return false }
        if !externalActionsBlocked(), questionQueue.count > 0 {
            ui.navigationFocus?.cancel()
            ui.questionPageScroll = QuestionFocusPageScroll(direction: direction)
        }
        return true
    }

    private func moveQuestionSelection(by delta: Int) {
        guard !externalActionsBlocked() else { return }
        let queue = questionQueue
        guard let id = ui.questionSelection.current(in: queue.ids) else {
            let rows: [IslandTarget] = queue.ids.map { .question(.select($0)) }
            if let target = KeyPolicy.next(current: ui.hovered, order: rows, delta: delta) {
                selectWithKeyboard(target)
            }
            return
        }
        guard let adjacent = queue.neighbour(of: id, by: delta) else { return }
        perform(.question(.step(from: id, to: adjacent)))
    }

    private func performQuestionAction(_ action: QuestionFocusAction) {
        guard ui.mode == .expanded, ui.destination == .questions, !externalActionsBlocked() else { return }
        let queue = questionQueue
        let selected = ui.questionSelection.current(in: queue.ids)
        switch action {
        case .showIndex:
            guard ui.questionSelection.isReading else { return }
            showQuestionIndex(selected: selected)
        case .select(let id):
            selectQuestion(id, in: queue)
        case .step(let from, let to):
            let direction = queue.neighbour(of: from, by: -1) == to ? -1 : 1
            guard selected == from, queue.neighbour(of: from, by: direction) == to else { return }
            let preserveStep = ui.keyHighlighted && ui.hovered == .question(action)
            selectQuestion(to, in: queue, continuingStep: preserveStep ? direction : nil)
        case .open(let id):
            guard selected == id, ui.questionJumpInProgress != id else { return }
            startQuestionJump(id)
        case .automationSettings(let id):
            guard selected == id, ui.questionRecovery?.id == id, ui.questionRecovery?.offersAutomation == true,
                  !externalActionsBlocked(id.sessionID), store.session(forQuestion: id) != nil else { return }
            if openAutomationSettings(Self.automationSettings) { leaveHeld = true }
        }
    }

    private func showQuestionIndex(selected: QuestionIndex.Entry.ID?) {
        let height = frameSize.height
        let hadKeyboardFocus = ui.keyHighlighted
        cancelQuestionJump()
        ui.questionRecovery = nil
        clearDestinationFocus()
        ui.questionSelection.showIndex()
        if let selected {
            let target = IslandTarget.question(.select(selected))
            ui.scrollRequest = IslandScrollRequest(target: target)
            ui.navigationFocus = IslandFocusRequest(focus: .questionIndexRow(selected))
            if hadKeyboardFocus { selectWithKeyboard(target) }
        } else {
            ui.navigationFocus = IslandFocusRequest(focus: .heading)
        }
        frameChanged(from: height)
    }

    private func selectQuestion(_ id: QuestionIndex.Entry.ID, in queue: QuestionFocusQueue, continuingStep: Int? = nil) {
        guard queue.ids.contains(id), ui.questionSelection.current(in: queue.ids) != id else { return }
        let height = frameSize.height
        cancelQuestionJump()
        ui.questionRecovery = nil
        clearDestinationFocus()
        ui.questionSelection.select(id, in: queue.ids)
        ui.navigationFocus = IslandFocusRequest(focus: .questionWording(id))
        frameChanged(from: height)
        if let continuingStep, let next = queue.neighbour(of: id, by: continuingStep) {
            selectWithKeyboard(.question(.step(from: id, to: next)))
        }
    }

    private func startQuestionJump(_ id: QuestionIndex.Entry.ID) {
        let sessionID = id.sessionID
        guard !externalActionsBlocked(sessionID), store.session(forQuestion: id) != nil else { return }
        let lifecycle = store.lifecycleGeneration
        let revision = store.routingRevision(for: sessionID)
        let attempt = UUID()
        cancelInFlightJump()
        cancelCollapse()
        leaveHeld = true
        ui.questionRecovery = nil
        ui.questionJumpInProgress = id
        questionJumpAttempt = attempt
        jumpAttempt = attempt

        enqueueSerializedJump(attempt) { [weak self] cancellation, releaseSlot in
            guard let self else { return releaseSlot() }
            let isStillValid: () -> Bool = { [weak self] in
                guard let self, !cancellation.isCancelled, self.jumpAttempt == attempt,
                      self.questionRouteIsCurrent(id) else { return false }
                return self.store.lifecycleGeneration == lifecycle && self.store.routingRevision(for: sessionID) == revision
            }
            guard isStillValid(), let session = self.store.session(forQuestion: id) else {
                return self.completeQuestionJump(.invalidated, id: id, attempt: attempt, activationValid: false, release: releaseSlot)
            }
            self.runExternalStrictJump(session, isStillValid, { [weak self] pid, start, terminal in
                guard let self, isStillValid() else { return false }
                return self.store.isResolvedDestinationValid(
                    for: sessionID, resolvedPID: pid, resolvedStart: start, codexTerminal: terminal,
                    expectedLifecycleGeneration: lifecycle, expectedRoutingRevision: revision
                )
            }) { [weak self] result in
                guard let self else { return releaseSlot() }
                self.completeQuestionJump(result, id: id, attempt: attempt, activationValid: isStillValid(), release: releaseSlot)
            }
        }
    }

    private func questionRouteIsCurrent(_ id: QuestionIndex.Entry.ID) -> Bool {
        ui.mode == .expanded && ui.destination == .questions && ui.questionSelection.isReading && ui.questionSelection.selected == id
            && !externalActionsBlocked() && !externalActionsBlocked(id.sessionID) && store.session(forQuestion: id) != nil
    }

    private func completeQuestionJump(_ result: StrictJumpResult, id: QuestionIndex.Entry.ID, attempt: UUID,
                                      activationValid: Bool, release: () -> Void) {
        let ownsResult = questionJumpAttempt == attempt && jumpAttempt == attempt
        release()
        guard ownsResult else { return }
        questionJumpAttempt = nil
        ui.questionJumpInProgress = nil
        guard questionRouteIsCurrent(id) else { return }
        switch (result, activationValid) {
        case (.activated, true):
            questionReturnGeneration = ui.returnBrief.absenceGeneration
            set(.collapsed)
        case (.unavailable(let issue), true), (.postActivationTimeout(let issue), true):
            ui.questionRecovery = QuestionFocusRecovery(id: id, issue: issue)
        default:
            ui.questionRecovery = QuestionFocusRecovery(id: id)
        }
    }

    private func cancelQuestionJump() {
        if let attempt = questionJumpAttempt, jumpAttempt == attempt { cancelInFlightJump() }
        questionJumpAttempt = nil
        ui.questionJumpInProgress = nil
    }

    private func interruptQuestionsForApproval() {
        guard ui.destination == .questions else { return }
        cancelQuestionJump()
        ui.questionRecovery = nil
        ui.navigationFocus?.cancel()
        endDestination(.questions, restoreFocus: false)
        // The interrupted page cannot report the arriving request's card frame.
        ui.targets.removeAll { $0.target.isApprovalSurface }
        arming.hidden()
        armingOpened()
        approvalLayoutChangedAt = now
        syncJumpHints()
    }

    private func setFinderOpen(_ open: Bool, query: String = "", replaceQuery: Bool = false,
                               opener: IslandTarget? = .find, restoreFocus: Bool = true) {
        guard ui.mode == .expanded, ui.permissionReview == nil, ui.destination == .glance || ui.finderOpen,
              ui.finderOpen != open || (open && replaceQuery) else { return }
        recoveryLayoutChangedAt = now
        preserveFinderOnResign = false
        if open {
            ensureKeyForTyping()
            cancelCollapse()
        } else {
            panel?.makeFirstResponder(nil)
        }
        ui.keyHighlighted = false
        ui.hovered = nil
        ui.finderNeedsSelection = false
        ui.finderLastResult = nil
        if ui.finderQuery == query {
            ui.finderInitialSelection = ui.resolveFinderSelection?(query)
        } else {
            ui.finderQuery = query
        }
        ui.scrollRequest = nil
        withAnimation(Motion.open) {
            if open { _ = beginDestination(.finder, opener: opener) }
            else { endDestination(.finder, restoreFocus: restoreFocus) }
            syncJumpHints()
        }
        syncFrame(for: ui.mode)
        syncArming()
        if !open { holdsChanged() }
    }

    private func currentFinderSelection() -> IslandBack? {
        guard !ui.finderNeedsSelection else { return nil }
        if let selected = ui.finderLastResult { return selected }
        let results = keyRows().filter(\.inList)
        let highlighted = ui.hovered.flatMap { results.contains($0) ? $0 : nil }
        guard let selected = highlighted ?? defaultFinderTarget(in: results) else { return nil }
        return IslandBack(opener: selected, sessionContext: selected.sessionID.flatMap(store.sessionContext(for:)))
    }

    private func rememberFinderResult(_ target: IslandTarget?) {
        guard ui.finderOpen, let target else { return }
        switch target {
        case .jump, .resume:
            ui.finderNeedsSelection = false
            ui.finderLastResult = IslandBack(opener: target, sessionContext: target.sessionID.flatMap(store.sessionContext(for:)))
        default:
            break
        }
    }

    private func finderRequiresSelection(for target: IslandTarget?) -> Bool {
        ui.finderOpen && ui.finderNeedsSelection && target?.inList == true
    }

    @discardableResult
    func beginDestination(_ destination: IslandDestination, opener: IslandTarget?) -> Bool {
        let finderOpen = ui.finderOpen
        let finderSelection = finderOpen ? currentFinderSelection() : nil
        let context = opener?.sessionID.flatMap(store.sessionContext(for:))
        guard ui.navigation.push(destination, from: opener, mode: ui.mode, sessionContext: context) else { return false }
        ui.returningFromPermissionReview = false
        if finderOpen { ui.finderLastResult = finderSelection }
        clearDestinationFocus()
        return true
    }

    func endDestination(_ destination: IslandDestination, restoreFocus: Bool = true) {
        guard ui.mode == .expanded, let back = ui.navigation.back(from: destination) else { return }
        let skippedSignals = ui.destination == .signals && externalActionsBlocked()
        if skippedSignals { ui.navigation.back(from: .signals) }
        clearDestinationFocus()
        guard restoreFocus else { return }
        let focus: IslandFocus = skippedSignals ? .heading :
            back.focus(available: keyRows() + navigationHeaderTargets, currentSessionContext: store.sessionContext(for:))
        if ui.finderOpen {
            restoreFinderSelection(opener: focus, back: back)
        } else if case .target(let target) = focus {
            restoreKeyboardSelection(target, from: back)
        }
        ui.navigationFocus = IslandFocusRequest(focus: focus, sessionContext: back.sessionContext) { [weak store] id in
            store?.sessionContext(for: id)
        }
    }

    private func restoreFinderSelection(opener: IslandFocus, back: IslandBack) {
        let selected = ui.finderLastResult
        ui.finderLastResult = nil
        if case .target(let target) = opener, target.inList {
            restoreKeyboardSelection(target, from: back)
        } else if let selected {
            let results = keyRows().filter(\.inList)
            if case .target(let target) = selected.focus(available: results, currentSessionContext: store.sessionContext(for:)) {
                restoreKeyboardSelection(target, from: selected)
            } else {
                // Begin at the current screen position so a remount under this pointer cannot select a row.
                lastPointerOnScreen = pointerLocation()
                ui.finderNeedsSelection = true
            }
        }
    }

    private func restoreKeyboardSelection(_ target: IslandTarget, from selection: IslandBack) {
        selectWithKeyboard(target)
        if selection.sessionContext != nil {
            restoredKeyboardSelection = selection
            lastPointerOnScreen = pointerLocation()
        }
    }

    /// Keep a reused ID from inheriting the restored highlight until the user selects again.
    @discardableResult
    private func clearStaleRestoredHighlight() -> Bool {
        guard let selection = restoredKeyboardSelection, let id = selection.opener?.sessionID,
              store.sessionContext(for: id) != selection.sessionContext else { return false }
        ui.keyHighlighted = false
        if ui.hovered != nil { ui.hovered = nil }
        if ui.scrollRequest != nil { ui.scrollRequest = nil }
        if ui.finderOpen, !ui.finderNeedsSelection { ui.finderNeedsSelection = true }
        return true
    }

    private func clearDestinationFocus() {
        cancelStorageValidation()
        manualStorageCheck = nil
        ui.navigationFocus = nil
        restoredKeyboardSelection = nil
        ui.keyHighlighted = false
        ui.hovered = nil
        ui.scrollRequest = nil
        ui.questionPageScroll = nil
        ui.usagePageScroll = nil
        voiceOverOnCard = false
        syncApprovalFocus()
    }

    private var navigationHeaderTargets: [IslandTarget] {
        guard !ui.briefInspectionShowing, listViewShowing || ui.finderOpen else { return [] }
        var targets: [IslandTarget] = [.find, .settings(.open)]
        if ui.newTaskModel != nil { targets.append(.newTask(.open)) }
        if listViewShowing, pinnedSignals.count > 0 { targets.insert(.openSignals, at: 0) }
        return targets
    }

    private var usageOpeners: [IslandTarget] {
        guard ui.mode == .expanded, !ui.privacy.masksDetails, ui.permissionReview == nil,
              ui.destination == .glance || ui.destination == .signals,
              ui.usagePage != nil, let usage = ui.taskUsage else { return [] }
        let now = wallClock()
        guard Metrics.glanceLayout(ui, now: now).usageHeight > 0 else { return [] }
        return UsageStrip.showsPlan(usage, now: now) ? [.openUsage, .openMacResources] : [.openMacResources]
    }

    private var usageControlsAvailable: Bool {
        ui.mode == .expanded && ui.destination == .macResources && !ui.privacy.masksDetails
            && ui.permissionReview == nil && ui.usageStorageChooser == nil && ui.usageMonitoring != nil
    }

    @MainActor private var usageActions: [UsageAction] {
        guard usageControlsAvailable, let monitoring = ui.usageMonitoring else { return [] }
        return monitoring.content.targets(expanded: ui.usageStorageExpanded, sort: ui.usageStorageSort,
                                          evidence: ui.usageStorageEvidence, subfolderLimit: ui.usageSubfolderLimit)
            + [.resourceDetails]
    }

    @MainActor func reconcileUsageSelection() {
        guard usageControlsAvailable, ui.keyHighlighted,
              let target = ui.hovered, case .usage(let action) = target else { return }
        let actions = usageActions
        guard !actions.contains(action) else { return }
        let replacement = actions.first { candidate in
            switch (action, candidate) {
            case (.revealFolder(let previous), .revealFolder(let current)):
                return previous.generation == current.generation && previous.url == current.url
            case (.setMonitoring, .setMonitoring):
                return true
            default:
                return false
            }
        }
        guard let replacement else {
            ui.hovered = nil
            ui.keyHighlighted = false
            return
        }
        // Wait for the replacement row to be mounted before it can take the old selection.
        let current = IslandTarget.usage(replacement)
        guard ui.targets.contains(where: { $0.target == current }) else { return }
        selectWithKeyboard(current)
    }

    @MainActor private func performUsage(_ action: UsageAction) {
        let target = IslandTarget.usage(action)
        guard usageActions.contains(action), let monitoring = ui.usageMonitoring,
              ui.targets.contains(where: { $0.target == target }) else { return }
        switch action {
        case .resourceDetails:
            let height = frameSize.height
            ui.usageResourceDetailsExpanded.toggle()
            frameChanged(from: height)
        case .storage:
            let height = frameSize.height
            ui.usageStorageExpanded.toggle()
            if !ui.usageStorageExpanded {
                ui.usageSubfolderLimit = StorageWatchContent.subfolderBatchSize
                cancelStorageValidation()
                manualStorageCheck = nil
            }
            frameChanged(from: height)
        case let .setMonitoring(enabled):
            monitoring.setEnabled(enabled)
            if !enabled { ui.usageSubfolderLimit = StorageWatchContent.subfolderBatchSize }
            // The switch is absent during a clear, while the disclosure stays mounted.
            moveUsageSelection(from: target, to: enabled ? monitoring.content.monitoringAction : .storage)
        case .retryStorageClear:
            monitoring.setEnabled(false)
            moveUsageSelection(from: target, to: .storage)
        case .chooseFolder:
            cancelStorageValidation()
            let choice = UUID()
            let generation = monitoring.content.generation
            ui.usageStorageChooser = choice
            holdsChanged()
            chooseStorageFolder(panel) { [weak self] url in
                guard let self, self.ui.usageStorageChooser == choice else { return }
                self.ui.usageStorageChooser = nil
                if self.usageControlsAvailable, self.ui.usageStorageExpanded, let url,
                   monitoring.content.enabled, monitoring.content.generation == generation {
                    self.validateStorageAddition(monitoring, generation: generation, url: url)
                }
                self.holdsChanged()
            }
        case .addCaches:
            validateStorageAddition(monitoring, generation: monitoring.content.generation)
            moveUsageSelection(from: target, to: .chooseFolder)
        case .checkNow:
            let before = monitoring.content
            guard before.canCheckNow, let id = monitoring.refresh() else { return }
            manualStorageCheck = (id, before.generation, before.report?.checkedAt)
        case let .sortStorage(sort):
            if ui.usageStorageSort != sort {
                ui.usageSubfolderLimit = StorageWatchContent.subfolderBatchSize
            }
            ui.usageStorageSort = sort
        case let .showMoreSubfolders(folder):
            ui.usageSubfolderLimit += StorageWatchContent.subfolderBatchSize
            moveUsageSelection(from: target, to: .revealFolder(folder))
        case let .removeFolder(folder):
            monitoring.remove(folder)
            if !monitoring.content.roots.contains(folder.url) { moveUsageSelection(from: target, to: .chooseFolder) }
        case let .revealFolder(folder):
            storageReveal?.cancel()
            storageReveal = Task { @MainActor [weak self] in
                guard let url = await monitoring.reveal(folder, accepting: {
                    guard let self else { return false }
                    return self.ui.usageMonitoring === monitoring && !self.ui.occluded
                        && self.usageActions.contains(action) && self.ui.targets.contains(where: { $0.target == target })
                }) else { return }
                self?.revealInFinder(url)
            }
        }
    }

    private func cancelStorageValidation() {
        storageAddition?.cancel()
        storageReveal?.cancel()
    }

    @MainActor private func validateStorageAddition(_ monitoring: MacUsageMonitoring, generation: UUID, url: URL? = nil) {
        storageAddition?.cancel()
        storageAddition = Task { @MainActor [weak self] in
            guard monitoring.content.generation == generation else { return }
            let rejection = if let url { await monitoring.add(url) } else { await monitoring.addCaches() }
            guard let rejection, !Task.isCancelled, let self,
                  self.ui.usageMonitoring === monitoring, self.usageControlsAvailable,
                  self.ui.usageStorageExpanded, !self.ui.occluded,
                  monitoring.content.generation == generation else { return }
            self.announceStorageCheck(rejection)
        }
    }

    @MainActor func finishManualStorageCheck() {
        guard ui.destination == .macResources, let request = manualStorageCheck, let content = ui.usageMonitoring?.content,
              !content.scanning, content.finishedScanID != nil else { return }
        manualStorageCheck = nil
        guard usageControlsAvailable, ui.usageStorageExpanded, !ui.occluded,
              content.generation == request.generation,
              let message = content.checkOutcome(scanID: request.id, previousDate: request.previousDate)
        else { return }
        announceStorageCheck(message)
    }

    private func moveUsageSelection(from old: IslandTarget, to next: UsageAction) {
        if ui.keyHighlighted, ui.hovered == old { selectWithKeyboard(.usage(next)) }
    }

    private var usageCostDetailsAvailable: Bool {
        ui.mode == .expanded && ui.destination == .usage
            && ui.targets.contains(where: { $0.target == .usageCostDetails })
            && taskUsage.sessionCostSummary(for: store.ordered)?.contributions.isEmpty == false
    }

    private func openUsageDestination(from target: IslandTarget) {
        guard ui.usagePage != nil, ui.targets.contains(where: { $0.target == target }) else { return }
        guard target == .returnBriefCost ? isVisibleBriefTarget(target) : usageOpeners.contains(target) else { return }
        let destination: IslandDestination = target == .openMacResources ? .macResources : .usage
        let height = frameSize.height
        promoteToClickOpened()
        withAnimation(Motion.open) {
            guard beginDestination(destination, opener: target) else { return }
            if destination == .macResources {
                let date = wallClock()
                MainActor.assumeIsolated { prepareMacResources(at: date) }
            } else {
                ui.usageCostDetailsExpanded = false
            }
            syncJumpHints()
        }
        syncArming()
        frameChanged(from: height)
    }

    @MainActor private func prepareMacResources(at date: Date) {
        let concern = ui.usageConcern(now: date)
        ui.usageResourceDetailsExpanded = false
        ui.usageStorageExpanded = concern?.opensStorage == true
        ui.usageStorageSort = concern == .folderGrowth ? .growth : .size
        ui.usageSubfolderLimit = StorageWatchContent.subfolderBatchSize
        ui.usageStorageConcern = ui.usageStorageExpanded ? concern : nil
        ui.usageStorageEvidence = concern == .folderGrowth ? ui.usageMonitoring?.content.growthEvidence(now: date) : nil
        if ui.usageStorageExpanded {
            ui.scrollRequest = IslandScrollRequest(target: .usage(.storage), alignAtTop: true)
        }
    }

    private func navigateBack(from destination: IslandDestination) {
        guard ui.mode == .expanded, ui.destination == destination else { return }
        switch destination {
        case .glance: break
        case .finder: setFinderOpen(false)
        case .questions:
            let height = frameSize.height
            cancelQuestionJump()
            ui.questionRecovery = nil
            endDestination(.questions)
            syncJumpHints()
            syncArming()
            frameChanged(from: height)
        case .signals:
            let height = frameSize.height
            endDestination(.signals)
            syncJumpHints()
            syncArming()
            frameChanged(from: height)
        case .newTask: setNewTaskOpen(false)
        case .settings:
            if let model = settingsModel { settingsBack(model) }
        case .usage, .macResources:
            if destination == .macResources { ui.usageStorageChooser = nil }
            let height = frameSize.height
            withAnimation(Motion.open) {
                endDestination(destination)
                syncJumpHints()
            }
            syncArming()
            frameChanged(from: height)
        }
    }

    /// The same groups and disclosure as the list, including rows outside its viewport.
    func keyRows(includeSessionDetails: Bool = false) -> [IslandTarget] {
        if ui.privacy.masksDetails { return ui.mode == .expanded ? [.restoreIslandDetails] : [] }
        if let review = ui.permissionReview { return ApprovalNotificationReview.keyRows(review) }
        let sessions = ui.ordered(store)
        if ui.destination == .questions { return questionKeyTargets() }
        if ui.finderOpen {
            return SessionMatch.find(ui.finderQuery, live: sessions, history: history.entries).map(\.target) + recoveryKeys
        }
        if ui.destination == .usage {
            return [.navigationBack(.usage)] + (usageCostDetailsAvailable ? [.usageCostDetails] : []) + recoveryKeys
        }
        if ui.destination == .macResources {
            guard ui.usageStorageChooser == nil else { return [] }
            let controls = MainActor.assumeIsolated { usageActions.map(IslandTarget.usage) }
            return [.navigationBack(.macResources)] + controls + recoveryKeys
        }
        let hist = Metrics.historyShown(history, sessions, expanded: ui.historyExpanded)
        var rows = ui.visibleNotices.targets  // above the list, so first
        let approval = ApprovalListPresentation(ui, sessions: sessions)
        // Return can navigate between requests or jump to a session. Allow and Deny are
        // deliberately absent from this order.
        if cardShowsButtons, let open = ui.approval.open {
            rows += approval.keyRows(open: open, includeSessionDetails: includeSessionDetails)
        }
        let pins = pinnedSignals
        if ui.destination == .signals {
            return [.navigationBack(.signals)] + rows + pins.targets + recoveryKeys + usageOpeners
        }
        if listViewShowing, !ui.briefInspectionShowing, pins.count > 0 { rows.insert(.openSignals, at: 0) }
        if isVisibleBriefTarget(.backToReturnBrief) { rows.insert(.backToReturnBrief, at: 0) }
        let brief = returnBriefPresentation
        if listViewShowing, !brief.isEmpty {
            return rows + brief.targets + recoveryKeys + (briefCostAvailable(brief) ? [.returnBriefCost] : [])
                + usageOpeners
        }
        let groups = Metrics.listGroups(Metrics.groups(sessions, frozen: ui.frozen), represented: approval.represented,
                                        frozen: ui.frozen, agentTree: ui.agentTree, sessionDetails: ui.sessionDetails)
        let questionControl = Metrics.questionControl(in: groups, live: sessions)
        for group in groups {
            if listViewShowing, ui.approval.open == nil, group.id == questionControl?.sectionID { rows.append(.findQuestions) }
            for session in group.sessions {
                if !approval.represented.contains(session.id) {
                    rows.append(.jump(session.id))
                    if includeSessionDetails { rows.append(.sessionDetails(session.id)) }
                }
                rows += AgentTreeLayout(session: session, disclosure: ui.agentTree, frozen: ui.frozen).targets
            }
        }
        // The guide's live buttons come before the history toggle; without a guide the Set Up Hooks row does.
        if sessions.isEmpty { rows += ui.setup?.liveTargets ?? [] }
        if !hist.isEmpty { rows.append(.historyToggle) }
        if sessions.isEmpty, ui.setup == nil { rows.append(EmptyLine.hooksTarget) }
        if ui.historyOpen {
            let recent = Metrics.historyRows(hist, expanded: ui.historyExpanded)
            rows += recent.rows.map { .resume($0.id) }
            if recent.more { rows.append(.showMore) }
        }
        return rows + recoveryKeys + usageOpeners
    }

    private var recoveryKeys: [IslandTarget] {
        guard let recovery = ui.jumpRecovery else { return [] }
        return recovery.buttons(canRetry: recovery.canRetry(store: store, history: history)).map(\.target)
            + [.dismissJumpRecovery]
    }

    /// A key press while the panel is key. Keyboard performs skip the row click guard.
    func key(keyCode: Int, characters: String?, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) {
        // An island that never took key (a hover open) takes no keys, in settings or out of them.
        if let panel, !panel.keyAllowed { return }
        if ui.mode == .expanded, ui.destination.isUsageDetail, !ui.privacy.masksDetails,
           ui.usageStorageChooser == nil, ui.permissionReview == nil,
           modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
           let direction = KeyPolicy.pageDirection(keyCode: keyCode) {
            ui.navigationFocus?.cancel()
            ui.usagePageScroll = UsagePageScroll(direction: direction)
            return
        }
        let clip = ui.mode == .expanded && ui.settingsOpen && settingsModel?.isEditingClip == true
        if clip, let model = settingsModel, !model.textFocused,
           let direction = ClipAdjustmentDirection.largeStep(keyCode: keyCode, modifiers: modifiers) {
            adjustFocusedClipControl(model, direction, large: true)
            return
        }
        let action = KeyPolicy.action(keyCode: keyCode, characters: characters, modifiers: modifiers)
        // Holding Return must not open a row and then press what appears under it, and a held chord
        // answers once at most.
        if isRepeat, action == .activate || action == .space || (action == .right && !clip) || action == .allow || action == .deny {
            return
        }
        if handleQuestionPageKey(keyCode, modifiers: modifiers) { return }
        if modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
           let direction = KeyPolicy.pageDirection(keyCode: keyCode), scrollAgentRules(direction, byPage: true) {
            return
        }
        handle(action)
    }

    private func scrollAgentRules(_ direction: Int, byPage: Bool) -> Bool {
        guard ui.mode == .expanded, ui.settingsOpen, !ui.privacy.masksDetails,
              ui.permissionReview == nil, byPage || ui.jumpRecovery == nil,
              let model = settingsModel, model.route == .agents(.list(AgentTopics.rulesRow)),
              !model.textFocused, !model.choosingFile else { return false }
        MainActor.assumeIsolated { model.agents.rulesScroll.move(direction, byPage: byPage) }
        return true
    }

    func handle(_ action: KeyAction) {
        guard ui.mode == .expanded else { return }
        if ui.privacy.masksDetails {
            switch action {
            case .close: set(.collapsed)
            case .move, .tab: selectWithKeyboard(.restoreIslandDetails)
            case .activate, .space:
                if ui.keyHighlighted, ui.hovered == .restoreIslandDetails { perform(.restoreIslandDetails) }
            default: break
            }
            return
        }
        if action != .none { ui.navigationFocus?.cancel() }
        if ui.destination == .questions {
            handleQuestionKey(action)
            return
        }
        if ui.settingsOpen {
            handleSettingsKey(action)
            return
        }
        if ui.newTaskOpen {
            handleNewTaskKey(action)
            return
        }
        if ui.destination.isUsageDetail, ui.permissionReview == nil {
            handleUsageKey(action)
            return
        }
        clearStaleRestoredHighlight()
        if !ui.agentTree.openSessions.isEmpty { ui.reconcileAgentTree(in: store.ordered) }
        let rows = keyRows(includeSessionDetails: true)
        let hovered: IslandTarget? = ui.hovered.flatMap {
            guard !finderRequiresSelection(for: $0) else { return nil }
            return rows.contains($0) || (ui.permissionReview == nil && ui.keyHighlighted && navigationHeaderTargets.contains($0)) ? $0 : nil
        }
        let current = hovered ?? defaultFinderTarget(in: rows)
        switch action {
        case .none:
            break
        case .left, .right, .space:
            if !ui.finderOpen {
                if action == .space, let current,
                   current.isSignalTarget || current.isReturnBriefTarget && ui.keyHighlighted {
                    perform(current)
                } else if let id = current?.sessionDetailsID {
                    handleSessionDetailsKey(action, id: id)
                } else {
                    handleAgentTreeKey(action, current: current)
                }
            }
        case .close:
            if ui.finderOpen {
                navigateBack(from: .finder)
            } else if isVisibleBriefTarget(.backToReturnBrief) {
                returnToBriefing()
            } else if let id = current?.sessionDetailsID, ui.sessionDetails[id] != nil {
                toggleSessionDetails(id)
            } else if let id = current?.agentTreeSessionID, ui.agentTree.openSessions[id] != nil {
                handleAgentTreeKey(.left, current: current)
            } else if ui.destination == .signals, ui.signalsExpanded, pinnedSignals.hasDisclosure {
                toggleSignalsDisclosure()
            } else if ui.destination == .signals {
                navigateBack(from: .signals)
            } else if !returnBriefPresentation.isEmpty {
                dismissReturnBrief()
            } else {
                set(.collapsed)
            }
        case .find:
            setFinderOpen(true)
        case .move(let delta), .tab(let delta):
            // Tab visits the disclosures beside live rows and within pinned requests.
            if case .tab = action, ui.finderOpen { break }
            let order: [IslandTarget]
            if case .move = action {
                order = rows.filter { $0.sessionDetailsID == nil || $0 == current }
            } else {
                order = rows
            }
            if let next = KeyPolicy.next(current: current, order: order, delta: delta) { moveWithKeyboard(to: next) }
        case .allow:
            if !ui.finderOpen { decideOpenCard(.allow) }
        case .deny:
            if !ui.finderOpen { decideOpenCard(.deny) }
        case .activate:
            if let current, !(current.isUpdateNoticeInstall || current.isReturnBriefTarget) || ui.keyHighlighted {
                perform(current)
            }
        case .jumpIndex(let i):
            if listViewShowing, returnBriefPresentation.isEmpty {
                let sessions = Metrics.groups(ui.ordered(store), frozen: ui.frozen).flatMap(\.sessions)
                if sessions.indices.contains(i) { perform(.jump(sessions[i].id)) }
            }
        case .remove:
            if !ui.finderOpen { removeHighlighted(among: rows) }
        }
    }

    private func handleUsageKey(_ action: KeyAction) {
        guard ui.usageStorageChooser == nil, ui.permissionReview == nil else { return }
        let rows = keyRows()
        switch action {
        case .close: navigateBack(from: ui.destination)
        case .move(let delta), .tab(let delta):
            if let next = KeyPolicy.next(current: ui.hovered, order: rows, delta: delta) { selectWithKeyboard(next) }
        case .activate, .space:
            guard ui.keyHighlighted, let target = ui.hovered, rows.contains(target) else { return }
            if target.fallbackScrollRegion == .subMode, let region = ui.scrollRegions[.subMode],
               !ui.targets.contains(where: { $0.target == target && $0.scrollRegion == .subMode && region.intersects($0.rect) }) {
                return
            }
            perform(target)
        default: break
        }
    }

    private func displayedAgentSession(_ id: String) -> AgentSession? {
        guard listViewShowing else { return nil }
        return store.sessions[id]
    }

    private func toggleSessionDetails(_ id: String) {
        guard let session = displayedAgentSession(id) else { return }
        if ui.returnBrief.inspection?.id == id {
            returnToBriefing()
            return
        }
        if ui.sessionDetails.removeValue(forKey: id) != nil {
            if ui.scrollRequest?.target == .sessionDetails(id) { ui.scrollRequest = nil }
            if ui.keyHighlighted, ui.hovered == .sessionDetails(id) { selectWithKeyboard(.jump(id)) }
            return
        }
        let question = Metrics.leadingQuestion(ui.ordered(store), frozen: ui.frozen)
        let layout = SessionDetailLayout(session: session, now: wallClock(), leadingQuestion: question)
        ui.sessionDetails[id] = layout
        ui.scrollRequest = IslandScrollRequest(target: .sessionDetails(id), detailsHeight: layout.height)
    }

    private func handleSessionDetailsKey(_ action: KeyAction, id: String) {
        switch action {
        case .space: toggleSessionDetails(id)
        case .right where ui.sessionDetails[id] == nil: toggleSessionDetails(id)
        case .left:
            if ui.sessionDetails[id] != nil { toggleSessionDetails(id) }
            else if ui.hovered == .sessionDetails(id) { selectWithKeyboard(.jump(id)) }
        default: break
        }
    }

    private func representsSessionInApproval(_ id: String) -> Bool {
        ApprovalListPresentation(ui, sessions: ui.ordered(store)).represented.contains(id)
    }

    /// Only a line the list draws can be acted on: a frozen tree leaves out what it has no room for.
    private func isCurrentAgentTarget(_ target: IslandTarget, sessionID: String) -> Bool {
        agentTreeLayout(sessionID)?.targets.contains(target) ?? false
    }

    private func agentTreeLayout(_ id: String) -> AgentTreeLayout? {
        displayedAgentSession(id).map { AgentTreeLayout(session: $0, disclosure: ui.agentTree, frozen: ui.frozen) }
    }

    /// A toggle is aimed at the tree itself, so the frozen order takes the height it opens or
    /// closes to; the rows below move because the owner asked them to.
    private func refreezeAgentTree(_ id: String) {
        guard ui.frozen != nil, let session = store.sessions[id] else { return }
        let tree = AgentTreeLayout(session: session, disclosure: ui.agentTree)
        ui.frozen?.treeHeights[id] = tree.height
        ui.frozen?.treeRows[id] = Set(tree.rows.map(\.id))
    }

    private func setAgentTreeOpen(_ open: Bool, id: String) {
        guard let tree = agentTreeLayout(id), tree.targets.contains(tree.summary) else { return }
        if tree.isOpen != open { perform(tree.summary) }
        selectWithKeyboard(tree.summary)
    }

    private func handleAgentTreeKey(_ action: KeyAction, current: IslandTarget?) {
        switch current {
        case .jump(let id):
            guard action == .right else { return }
            if let tree = agentTreeLayout(id), tree.targets.contains(tree.summary) {
                setAgentTreeOpen(true, id: id)
            } else {
                selectWithKeyboard(.sessionDetails(id))
            }
        case .agentTree(let id):
            guard let tree = agentTreeLayout(id) else { return }
            if action == .space {
                perform(tree.summary)
            } else if action == .right {
                if let first = tree.rows.first { selectWithKeyboard(first.target) }
                else { setAgentTreeOpen(true, id: id) }
            } else if tree.isOpen {
                setAgentTreeOpen(false, id: id)
            } else {
                let parent = IslandTarget.jump(id)
                let rows = keyRows()
                if rows.contains(parent) {
                    selectWithKeyboard(parent)
                } else if ui.approval.open?.sessionID == id, rows.contains(.approvalCard) {
                    moveWithKeyboard(to: .approvalCard)
                } else if rows.contains(.approval(.show(id))) {
                    selectWithKeyboard(.approval(.show(id)))
                }
            }
        case .agentNode(let id, let agent):
            guard let tree = agentTreeLayout(id), let row = tree.rows.first(where: { $0.id == agent }) else { return }
            if action == .space || (action == .right && !row.isOpen) || (action == .left && row.isOpen) {
                perform(row.target)
            } else if action == .left {
                let parent = row.parentID.map { IslandTarget.agentNode(session: id, agent: $0) }
                selectWithKeyboard(parent ?? tree.summary)
            } else if let child = row.node.children.first, tree.rows.contains(where: { $0.id == child.id }) {
                selectWithKeyboard(.agentNode(session: id, agent: child.id))
            }
        default: break
        }
    }

    private func defaultFinderTarget(in rows: [IslandTarget]) -> IslandTarget? {
        guard ui.finderOpen, !ui.finderNeedsSelection else { return nil }
        if SessionMatch.liveFilterActive(ui.finderQuery) {
            if case .jump? = ui.hovered { return nil }
            if let initial = ui.finderInitialSelection { return rows.contains(initial) ? initial : nil }
        }
        return rows.first(where: \.inList)
    }

    /// A key the user pressed to move the highlight. Onto the card, that is their move to it; anywhere
    /// else, they have left it, although VoiceOver may still hold focus there.
    private func moveWithKeyboard(to target: IslandTarget) {
        selectWithKeyboard(target)
        if let open = ui.approval.open, ApprovalCardView.isHighlighted(target, request: open) {
            arming.touched(at: now)
        } else {
            arming.focus(onCard: false)  // drops the touch; the sync sets the focus again
        }
        syncApprovalFocus()
    }

    private func selectWithKeyboard(_ target: IslandTarget) {
        restoredKeyboardSelection = nil
        rememberFinderResult(target)
        ui.keyHighlighted = true
        ui.hovered = target
        if target.inList || target.fallbackScrollRegion == .externalSignals {
            ui.scrollRequest = IslandScrollRequest(target: target)
        }
    }

    private var highlightedRecovery: IslandTarget? {
        guard ui.keyHighlighted, let target = ui.hovered, recoveryKeys.contains(target) else { return nil }
        return target
    }

    private func handleNewTaskKey(_ action: KeyAction) {
        // An open list takes the arrows, Return and Space; Esc closes it (or the custom field) before the panel.
        let listTargets = newTaskModel.listTargets
        let closedTargets = recoveryKeys + newTaskModel.keyTargets
        let highlighted = ui.keyHighlighted ? ui.hovered.flatMap { closedTargets.contains($0) ? $0 : nil } : nil
        switch action {
        case .close:
            let previousList = newTaskModel.openList
            guard newTaskModel.dismissTransient() else { return navigateBack(from: .newTask) }
            syncNewTaskList(from: previousList)
            ui.keyHighlighted = false
            if !newTaskModel.textFocused { panel?.makeFirstResponder(nil) }
        case .activate, .space:
            guard !newTaskModel.textFocused else { return }
            guard listTargets.isEmpty else {
                if let target = ui.hovered, listTargets.contains(target) { perform(target) }
                return
            }
            if let highlighted { perform(highlighted) }
        case .move(let delta), .tab(let delta):
            if case .move = action, newTaskModel.focusedField == .prompt { return }
            let order = listTargets.isEmpty ? closedTargets : listTargets
            let current: IslandTarget? = if !listTargets.isEmpty {
                ui.hovered.flatMap { listTargets.contains($0) ? $0 : nil }
            } else {
                newTaskModel.focusedField == .prompt ? .newTask(.editPrompt) : highlighted
            }
            guard let next = KeyPolicy.next(current: current, order: order, delta: delta) else { return }
            if newTaskModel.textFocused {
                panel?.makeFirstResponder(nil)
                newTaskModel.focus(false)
            }
            selectWithKeyboard(next)
        default: break
        }
    }

    /// Keys in settings. The rows are the model's, in layout order, so the
    /// arrows reach rows that are scrolled out of view. Digits and Delete do nothing.
    private func handleSettingsKey(_ action: KeyAction) {
        guard let model = settingsModel else {
            if action == .close { set(.collapsed) }
            return
        }
        let isDeletingClip = model.clipDeletion != nil
        let clip = model.isEditingClip
        let appearancePage = model.route == .appearance
        let generalPages = model.route == .general || model.route == .usageAndCosts
        let agentsPage = if case .agents? = model.route { true } else { false }
        let agentsSearch = model.showsAgentsSearch
        let recovery = isDeletingClip || (clip && model.keyFocus != nil) ? nil : highlightedRecovery
        switch action {
        case .find:
            if agentsSearch { performSettings(.agents(.focusSearch)) }
        case .none, .jumpIndex, .remove, .allow, .deny:
            break
        case .tab where !clip && !appearancePage && !generalPages && !agentsSearch:
            break
        case .close:
            // In a focused field Esc first drops the focus and keeps the text.
            if model.textFocused && !isDeletingClip {
                panel?.makeFirstResponder(nil)
                model.setTextFocused(false)
            } else {
                navigateBack(from: .settings)
            }
        case .left:
            if clip { adjustFocusedClipControl(model, .decrease) } else { settingsBack(model) }
        case .move(let delta), .tab(let delta):
            if case .move = action, scrollAgentRules(delta, byPage: false) { return }
            let order = model.keyRows.map(IslandTarget.settings) + (isDeletingClip ? [] : recoveryKeys)
            let current: IslandTarget?
            if clip {
                current = model.keyFocus.map(IslandTarget.settings) ?? recovery
            } else if isDeletingClip {
                current = model.keyFocus.map(IslandTarget.settings)
            } else if appearancePage, model.textFocused, let stop = model.customFieldFocus {
                current = .settings(.appearance(.customColor(stop)))
            } else if agentsSearch, model.textFocused {
                current = .settings(.agents(.focusSearch))
            } else if let focus = highlightedSettingsRow(model),
                      model.route == .root || appearancePage || generalPages || agentsPage || model.currentSlot != nil {
                current = .settings(focus)
            } else {
                current = ui.hovered
            }
            let leavingAgentsSearch = agentsSearch && model.textFocused
            let firstResult = leavingAgentsSearch && action == .move(1) && model.agents.filter.isActive
                ? order.first { if case .settings(.agents(.open)) = $0 { true } else { false } } : nil
            guard let next = firstResult ?? KeyPolicy.next(current: current, order: order, delta: delta) else { return }
            let leavingColorField = appearancePage && model.textFocused
            if leavingColorField || leavingAgentsSearch {
                panel?.makeFirstResponder(nil)
                model.setTextFocused(false)
            }
            if case .settings(let row) = next {
                ui.keyHighlighted = true
                ui.hovered = next
                model.highlight(row)
                if leavingColorField, case .appearance(.customColor) = row {
                    performSettings(row)
                }
            } else {
                model.clearKeyFocus()
                selectWithKeyboard(next)
            }
        case .activate:
            if let target = recovery { perform(target) }
            else if let row = highlightedSettingsRow(model) { performSettings(model.activation(of: row)) }
        case .space:
            if let target = recovery { perform(target) }
            else if clip { performSettings(.playDraft) }
            else if let row = highlightedSettingsRow(model) { performSettings(model.spaceAction(of: row)) }
        case .right:
            if clip { adjustFocusedClipControl(model, .increase) }
            else if let row = highlightedSettingsRow(model), let next = model.rightAction(of: row) { performSettings(next) }
        }
    }

    private func adjustFocusedClipControl(_ model: SettingsModel, _ direction: ClipAdjustmentDirection, large: Bool = false) {
        guard model.keyFocus != nil || highlightedRecovery == nil else { return }
        let row = model.keyFocus ?? .clipControl(.start)
        guard case .clipControl(let control) = row, model.keyRows.contains(row) else { return }
        if model.keyFocus == nil { model.highlight(row) }
        model.adjustClip(control, direction, large: large)
    }

    /// The row the keyboard has highlighted. A pointer resting on a row does not count: Return and
    /// Space act only on a row the arrows have lit.
    private func highlightedSettingsRow(_ model: SettingsModel) -> SettingsAction? {
        guard let a = model.keyFocus, model.keyRows.contains(a) else { return nil }
        return a
    }

    /// Esc and Left: close a Hooks question, or go back one level (the root goes back to the sessions).
    private func settingsBack(_ model: SettingsModel) {
        guard let back = model.keyBack() else { return }
        performSettings(back)
    }

    /// Delete on the highlighted live session or external signal row. The highlight moves to the row that takes its place.
    private func removeHighlighted(among rows: [IslandTarget]) {
        guard let hovered = ui.hovered else { return }
        if let extKey = hovered.externalNoticeKey {
            guard !externalActionsBlocked() else { return }
            guard let index = rows.firstIndex(where: hovered.isSameRow(as:)),
                  let order = hovered.externalNoticeOrder else { return }
            if let region = ui.scrollRegions[.externalSignals],
               !ui.targets.contains(where: {
                   $0.target.isSameRow(as: hovered)
                       && $0.scrollRegion == .externalSignals
                       && region.intersects($0.rect)
               }) {
                return
            }
            guard dismissExternalNotice(source: extKey.source, id: extKey.id, receivedOrder: order) else { return }
            restoreHighlightAfterRemoval(at: index, in: rows)
            return
        }
        guard let id = hovered.sessionID ?? hovered.sessionDetailsID else { return }
        let jump = IslandTarget.jump(id)
        let row = rows.contains(jump) ? jump : .approvalSessionDetails(id)
        guard hovered.sessionDetailsID == nil || hovered == row, let index = rows.firstIndex(of: row) else { return }
        if row.inList, let region = ui.scrollRegions[.sessions],
           !ui.targets.contains(where: { $0.target == row && $0.scrollRegion == .sessions && region.intersects($0.rect) }) { return }
        let ownsRecovery = ui.jumpRecovery.map { !$0.isRecent && $0.sessionID == id } ?? false
        dismissSession(id)
        restoreHighlightAfterRemoval(at: index, in: rows, removingRecovery: ownsRecovery)
    }

    private func restoreHighlightAfterRemoval(at index: Int, in rows: [IslandTarget], removingRecovery: Bool = false) {
        let projected = keyRows(includeSessionDetails: true)
        let revealedSignal: IslandTarget? = if rows[index].isExternalNoticeTarget,
                                               projected.indices.contains(index),
                                               projected[index].isExternalNoticeTarget,
                                               !rows.contains(projected[index]) {
            projected[index]
        } else {
            nil
        }
        let remaining = Set(projected.filter { target in
            switch target {
            case .sessionDetails: return false
            case .retryJump, .resumeClosedSession: return !removingRecovery
            case .approvalSessionDetails, .approval(.show): return true
            // A terminal link can become part of the open card when a stub is promoted.
            default: return !target.isApprovalSurface
            }
        })
        let neighbour = revealedSignal ?? rows.dropFirst(index + 1).first(where: remaining.contains)
            ?? rows.prefix(index).reversed().first(where: remaining.contains)
        if let neighbour {
            selectWithKeyboard(neighbour)
        } else {
            ui.keyHighlighted = true
            ui.hovered = nil
        }
        syncApprovalFocus()
    }

    /// The user removes a session: no sound, and it stays gone until it is used again.
    func dismissSession(_ id: String) {
        guard store.sessions[id] != nil else { return }
        if ui.hovered?.sessionDetailsID == id {
            ui.hovered = nil
            ui.keyHighlighted = false
        } else if ui.hovered?.sessionID == id, !holdFilteredSelection(of: id) {
            ui.hovered = nil
        }
        store.dismiss(id)
    }

    /// Keep Return from falling through to another result until the pointer or highlight moves.
    @discardableResult
    private func holdFilteredSelection(of id: String) -> Bool {
        guard ui.finderOpen, ui.hovered == .jump(id), SessionMatch.liveFilterActive(ui.finderQuery) else { return false }
        ui.keyHighlighted = true
        return true
    }

    // MARK: Approvals

    /// The card shows its buttons only in an explicitly opened island with the request visible.
    private var cardShowsButtons: Bool {
        !ui.privacy.masksDetails && ui.mode == .expanded && userOpened
            && (listViewShowing || ui.permissionReview != nil) && ui.approval.open != nil
    }

    private var protectedApproval: LocalRequest? {
        // Once counts-only mode replaces the host, only full, session-bound approval reviews
        // can arm. A request stays bound to the session context it had when it was first offered.
        if privacyGeneration > 0 { return ui.permissionReview ?? ui.approval.open }
        return ui.permissionReview ?? ui.approval.open.flatMap { reviewedPermissions[$0.id] }
    }

    private var listViewShowing: Bool {
        !ui.privacy.masksDetails && ui.mode == .expanded && ui.destination == .glance && ui.permissionReview == nil
    }

    private func syncJumpHints() {
        let show = panelHasKey && (userOpened || panel?.keyAllowed == true) && listViewShowing && returnBriefPresentation.isEmpty
        if ui.showsJumpHints != show { ui.showsJumpHints = show }
    }

    private func hasWaitingRequest(_ sessionID: String) -> Bool {
        approvals.requests().contains { $0.sessionID == sessionID }
    }

    private var permissionNotificationShowing: Bool {
        guard ui.mode == .peek, let request = ui.permissionNotification, request.sessionID == ui.peekID else { return false }
        guard let session = store.sessions[request.sessionID] else { return true }
        return DecisionPeekContent.showsPermission(for: session)
    }

    private func isCurrentApprovalSession(_ request: LocalRequest) -> Bool {
        guard let context = approvalSessionContexts[request.id] else { return false }
        return context == store.sessionContext(for: request.sessionID) && store.sessions[request.sessionID]?.agent == request.agent
    }

    /// The set of waiting requests changed (a request arrived or ended, or the user opened another
    /// card): the card, its stubs and the time they show are read again, and the arming clock with them.
    func approvalsChanged() {
        let requests = approvals.requests()
        let ids = Set(requests.map(\.id))
        approvalSeen = approvalSeen.filter { ids.contains($0.key) }
        approvalSessionContexts = approvalSessionContexts.filter { ids.contains($0.key) }
        reviewedPermissions = reviewedPermissions.filter { ids.contains($0.key) }
        for request in requests where approvalSeen[request.id] == nil {
            approvalSeen[request.id] = wallClock()
            if store.sessions[request.sessionID]?.agent == request.agent {
                approvalSessionContexts[request.id] = store.sessionContext(for: request.sessionID)
            }
        }
        if ui.privacy.masksDetails {
            ui.countsOnlyWaiting = Set(requests.map(\.sessionID))
            refreshStatusItem()
            return
        }
        let review = ui.permissionReview
        let queues = ApprovalQueues(requests: requests, chosen: review?.id ?? chosenCard)
        if let review, queues.open != review || !isCurrentApprovalSession(review) {
            // A resolved notification leaves no second request under the decision buttons.
            set(.collapsed)
            return
        }
        if review == nil, chosenCard != nil, queues.open?.id != chosenCard { chosenCard = nil }
        if review == nil, ui.mode == .peek, let id = ui.peekID, let session = store.sessions[id] {
            let head = queues.open?.sessionID == id ? queues.open : queues.stubs.first { $0.sessionID == id }
            let current = head.flatMap { isCurrentApprovalSession($0) ? $0 : nil }
            let changed = ui.permissionNotification.map { $0.sessionID == id && $0 != current } ?? false
            if DecisionPeekContent.showsPermission(for: session), changed || head != current {
                ui.peekSubject = nil
                finishPeek()
                return
            }
            if ui.permissionNotification != current { ui.permissionNotification = current }
        }

        var display = ui.approval
        if display.open?.id != queues.open?.id { display.armed = false }
        display.open = queues.open
        display.position = queues.position
        display.stubs = queues.stubs
        display.userOpened = userOpened
        display.waiting = Set(requests.map(\.sessionID))
        display.since = approvalSeen
        guard display != ui.approval else { return syncArming() }

        let sessions = ui.ordered(store)
        let before = Metrics.approvalHeight(ui)
        let represented = ApprovalListPresentation(ui, sessions: sessions).represented
        let height = frameSize.height
        ui.approval = display
        if display.open != nil {
            interruptQuestionsForApproval()
            if ui.destination == .signals { endDestination(.signals) }
            if endBriefInspection() != nil { clearDestinationFocus() }
            if signalJumpAttempt != nil, signalJumpAttempt == jumpAttempt { cancelInFlightJump() }
            ui.signalsExpanded = false
            if ui.hovered?.isSignalTarget == true || ui.hovered?.isReturnBriefTarget == true {
                ui.hovered = nil
                ui.keyHighlighted = false
                ui.scrollRequest = nil
            }
            if case .target(let target) = ui.navigationFocus?.focus, target.isReturnBriefTarget {
                ui.navigationFocus?.cancel()
                ui.navigationFocus = nil
            }
        }
        refreshStatusItem()
        if Metrics.approvalHeight(ui) != before || ApprovalListPresentation(ui, sessions: sessions).represented != represented {
            // The list moved under the pointer, so a click aimed at a row is held back for a moment.
            approvalLayoutChangedAt = now
            if ui.mode == .expanded { frameChanged(from: height) }
        }
        syncArming()
        syncJumpHints()
        if review == nil { reconcileApprovalPeekSuppression() }
    }

    /// Feeds the arming rules what is on screen. An offscreen review does not count as shown.
    private func syncArming() {
        armWork?.cancel()
        armWork = nil
        if ui.approval.open != nil { checkPlace() }
        // With no display nothing is on screen, whatever frames the view last reported.
        guard cardShowsButtons, let open = ui.approval.open, !layoutScreens().isEmpty,
              let frame = approvalFrameForArming() else {
            arming.hidden()
            setArmed(false)
            return
        }
        let t = now
        arming.shown(id: open.id, frame: frame, at: t)
        let armed = arming.isArmed(id: open.id, at: t)
        setArmed(armed)
        guard !armed, let at = arming.armsAt else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.armWork = nil
            self?.syncArming()
        }
        armWork = work
        scheduleArm(max(0, at - t), work)
    }

    private func approvalFrameForArming() -> CGRect? {
        guard let frame = ui.targets.first(where: { $0.target == .approvalCard })?.rect else { return nil }
        guard let review = protectedApproval else { return frame }
        guard review == ui.approval.open, isCurrentApprovalSession(review), let panel, let host,
              !approvalWindowOccluded(panel, ui), !frame.isEmpty, bodyRect.contains(frame),
              !panel.ordersFront || panel.isVisible else { return nil }
        let cardHeight = ApprovalLayout.cardHeight(directoryRows: review.detail.directory.count,
                                                   detailRows: review.detail.rows.count, complete: review.detail.complete)
        guard frame.height >= cardHeight, frame.width >= Metrics.expandedWidth - 20 else { return nil }
        let local = CGRect(x: frame.minX, y: host.isFlipped ? frame.minY : host.bounds.height - frame.maxY,
                           width: frame.width, height: frame.height)
        guard host.bounds.contains(local) else { return nil }
        let screen = panel.convertToScreen(host.convert(local, to: nil))
        return layoutScreens().contains { $0.visibleFrame.contains(screen) } ? screen : nil
    }

    private func setArmed(_ on: Bool) {
        if ui.approval.armed != on { ui.approval.armed = on }
    }

    /// Whether the island's one highlight, or the VoiceOver cursor, is on the open card or a control in it.
    private func syncApprovalFocus() {
        guard let open = ui.approval.open else { return arming.focus(onCard: false) }
        arming.focus(onCard: voiceOverOnCard || ApprovalCardView.isHighlighted(ui.hovered, request: open))
    }

    /// Whether VoiceOver cursor reports arm the chord. Off: whether the panel reports the cursor at
    /// all, and reports each move Bellhop makes exactly once, is unmeasured, so a report is neither a
    /// touch nor focus. A VoiceOver user answers with the button press or the arrow keys.
    var voiceOverArmsChord = false

    /// The card view reports where VoiceOver's cursor went. A move Bellhop asked for is not the user
    /// acting; any other arrival on the card is.
    func voiceOverMoved(onCard: Bool, byUser: Bool) {
        guard !ui.privacy.masksDetails, voiceOverArmsChord else { return }
        voiceOverOnCard = onCard
        if onCard, byUser { arming.touched(at: now, byVoiceOver: true) }
        syncApprovalFocus()
    }

    private func decideOpenCard(_ decision: ReplyDecision) {
        guard let open = ui.approval.open else { return }
        decide(open.id, decision, input: .chord)
    }

    /// A control of the card or a stub. Allow and Deny are the only ones that decide, and only
    /// through `decide`.
    func performApproval(_ action: ApprovalAction, input: ApprovalInput) {
        guard !ui.privacy.masksDetails else { return }
        if let review = ui.permissionReview {
            guard ApprovalNotificationReview.contains(.approval(action), request: review) else { return }
        } else if !listViewShowing { return }
        switch action {
        case .allow(let id): decide(id, .allow, input: input)
        case .deny(let id): decide(id, .deny, input: input)
        case .claim: claimIsland()
        case .show(let sessionID):
            if chooseCard(of: sessionID) { approvalsChanged() }
        case .terminal(let sessionID):
            let reviewed = reviewedPermissions.values.filter { $0.sessionID == sessionID }
            guard reviewed.allSatisfy(liveReview) else { return approvalsChanged() }
            answerInTerminal(sessionID)
        case .reviewTerminal(let id):
            guard let review = ui.permissionReview, id == review.id else { return }
            guard liveReview(review) else { return approvalsChanged() }
            answerInTerminal(review.sessionID)
        case .showSessions: showSessionsFromReview()
        }
    }

    /// The one caller of `approvals.decide`. The island is the user's, the id is the open card's, a
    /// request that was not shown whole is never allowed, and `ApprovalArming.permits` is asked with
    /// the kind of input that arrived.
    private func decide(_ id: String, _ decision: ReplyDecision, input: ApprovalInput) {
        guard cardShowsButtons, let open = ui.approval.open, open.id == id else { return }
        if let review = protectedApproval {
            guard review == open, liveReview(review) else { return approvalsChanged() }
        }
        // The panel or a display may have moved, or the card with it, since the rules were last told.
        syncArming()
        if decision == .allow, !open.canAllow { return }
        // The chord needs the card to have focus now, and the highlight may have moved since it last changed.
        syncApprovalFocus()
        guard arming.permits(id: id, input: input, at: now) else { return }
        _ = approvals.decide(id, decision)
        approvalsChanged()
    }

    private func reviewPermissionNotification(sessionID: String, requestID: String?) {
        guard ui.mode == .peek, ui.peekID == sessionID, let session = store.sessions[sessionID] else { return }
        if let requestID {
            guard let request = ui.permissionNotification, request.id == requestID, request.sessionID == sessionID,
                  DecisionPeekContent.showsPermission(for: session), liveReview(request) else {
                return approvalsChanged()
            }
            reviewedPermissions[request.id] = request
            ui.usageStorageChooser = nil
            ui.permissionReview = request
            ui.hovered = nil
            ui.keyHighlighted = false
            ui.targets = []
        } else {
            // A question or plan still opens the full list when it also has a local waiter.
            guard !DecisionPeekContent.showsPermission(for: session), chooseCard(of: sessionID) else { return }
        }
        set(.expanded, opener: .click)
    }

    private func liveReview(_ request: LocalRequest) -> Bool {
        isCurrentApprovalSession(request)
            && ApprovalQueues(requests: approvals.requests(), chosen: request.id).open == request
    }

    private func showSessionsFromReview() {
        guard ui.permissionReview != nil else { return }
        let height = frameSize.height
        ui.returningFromPermissionReview = true
        ui.permissionReview = nil
        ui.targets = []
        ui.hovered = nil
        ui.keyHighlighted = false
        voiceOverOnCard = false
        arming.hidden()
        armingOpened()
        setArmed(false)
        approvalLayoutChangedAt = now
        pullRequests?.expanded = true
        approvalsChanged()
        syncJumpHints()
        frameChanged(from: height)
    }

    /// "Click to answer": the island becomes the user's and the card starts its second again. The
    /// click is not a decision, and it is not counted as the user acting in this open.
    private func claimIsland() {
        guard ui.mode == .expanded, !userOpened else { return }
        promoteToClickOpened()
        guard panel?.keyAllowed == true else { return }
        userOpened = true
        armingOpened()
        voiceOverOnCard = false
        approvalsChanged()
    }

    /// Records the queue head before the island updates the visible card and its arming state.
    private func chooseCard(of sessionID: String) -> Bool {
        let head = approvals.requests().filter { $0.sessionID == sessionID }.min { $0.offeredAt < $1.offeredAt }
        guard let head else { return false }
        chosenCard = head.id
        return true
    }

    /// "Answer in Terminal": the session's requests go back to the agent's own prompt, then the jump.
    private func answerInTerminal(_ sessionID: String) {
        approvals.handBack(sessionID)
        approvalsChanged()
        if let session = store.sessions[sessionID] { jump(session) }
    }

    // MARK: Menu

    /// Right-click and ctrl-click show the menu for the session or for Bellhop itself.
    func showMenu(with event: NSEvent, in view: NSView) {
        let id = host.flatMap { shown != .collapsed && !ui.privacy.masksDetails
            ? removableSession(at: $0.islandPoint(fromWindow: event.locationInWindow)) : nil }
        present(makeMenu(removing: id), using: presentSettingsMenu ?? { NSMenu.popUpContextMenu($0, with: event, for: view) })
    }

    /// The live session whose row (or ×) is under `p`, in island space.
    func removableSession(at p: CGPoint) -> String? {
        guard !ui.privacy.masksDetails, ui.permissionReview == nil, let target = hit(p) else { return nil }
        if let id = target.sessionID ?? target.sessionDetailsID, store.sessions[id] != nil { return id }
        switch target {
        case .approvalCard:
            guard let id = ui.approval.open?.sessionID, representsSessionInApproval(id) else { return nil }
            return id
        case .approval(.show(let id)):
            return representsSessionInApproval(id) ? id : nil
        default: return nil
        }
    }

    private func present(_ menu: NSMenu, using show: (NSMenu) -> Void) {
        setupLaunch?.mayOpen = false
        let generation = privacyGeneration
        presentedMenu = menu
        show(menu)
        guard privacyGeneration == generation else { return }
        if presentedMenu === menu { presentedMenu = nil }
        // The menu swallowed the mouse events; catch up, and close if the pointer is elsewhere.
        refreshPointer()
        if ui.mode != .collapsed, !ui.hovering { scheduleCollapse(after: Motion.menuExitCollapse, byLeave: true) }
    }

    private func dismissPresentedMenu() {
        guard let menu = presentedMenu else { return }
        presentedMenu = nil
        menu.cancelTrackingWithoutAnimation()
        menu.removeAllItems()
    }

    func makeMenu(removing sessionID: String? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        defer { for item in menu.items { item.tag = privacyGeneration } }

        func item(_ title: String, _ action: Selector?, on: Bool? = nil, enabled: Bool = true) {
            let showsShareShortcut = ui.mode == .expanded && ui.privacy == .details && action == #selector(menuShareCounts(_:))
            let i = NSMenuItem(title: title, action: action, keyEquivalent: showsShareShortcut ? IslandPrivacy.shareKey : "")
            if showsShareShortcut { i.keyEquivalentModifierMask = IslandPrivacy.shareModifiers }
            i.target = action == nil ? nil : self
            i.isEnabled = enabled
            if let on { i.state = on ? .on : .off }
            menu.addItem(i)
        }

        if ui.privacy.masksDetails {
            let summary = IslandPrivacySummary(Array(store.sessions.values), localWaiting: ui.countsOnlyWaiting)
            item(summary.label, nil, enabled: false)
            menu.addItem(.separator())
            if ui.privacy == .countsOnly {
                item(IslandPrivacy.restore, #selector(menuRestoreDetails(_:)))
            } else {
                item(IslandPrivacy.menuEnable, #selector(menuShareCounts(_:)))
            }
            return menu
        }
        if ui.permissionReview != nil {
            item(IslandPrivacy.menuEnable, #selector(menuShareCounts(_:)))
            return menu
        }

        let connections = "\(SystemRows.agentConnectionsTitle)…"
        if let sessionID, let session = store.sessions[sessionID], let context = store.sessionContext(for: sessionID) {
            let target = SessionMenuTarget(id: sessionID, context: context)
            addSessionActions(for: session, target: target, to: menu)
            let remove = NSMenuItem(title: "Remove session", action: #selector(menuRemoveSession(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = target
            menu.addItem(remove)
            menu.addItem(.separator())
            let connectionsItem = NSMenuItem(title: connections, action: #selector(menuOpenConnections(_:)), keyEquivalent: "")
            connectionsItem.target = self
            connectionsItem.representedObject = target
            menu.addItem(connectionsItem)
            menu.addItem(.separator())
            item(IslandPrivacy.menuEnable, #selector(menuShareCounts(_:)))
            return menu
        }

        item("Bellhop", nil, enabled: false)
        menu.addItem(.separator())
        item(IslandPrivacy.menuEnable, #selector(menuShareCounts(_:)))
        menu.addItem(.separator())

        let followUps = store.followUpCount
        if followUps > 0 {
            item("Show Follow-ups (\(followUps))", #selector(menuShowFollowUps(_:)), enabled: followUpMenuEnabled)
            menu.addItem(.separator())
        }

        item(connections, #selector(menuOpenConnections(_:)))
        menu.addItem(.separator())
        item("Play Sounds", #selector(menuSound(_:)), on: soundStore.settings.enabled)
        item("Open on Hover", #selector(menuHover(_:)), on: general.hoverOpen())
        item("Open at Login", #selector(menuLogin(_:)), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        item("Quit Bellhop", #selector(menuQuit(_:)), enabled: !isRestoringUpdate)
        return menu
    }

    @objc private func menuShareCounts(_ item: NSMenuItem) {
        guard item.tag == privacyGeneration else { return }
        setCountsOnly(true)
    }

    @objc private func menuRestoreDetails(_ item: NSMenuItem) {
        guard item.tag == privacyGeneration else { return }
        setCountsOnly(false)
    }

    private func detailedMenuActionIsCurrent(_ item: NSMenuItem) -> Bool {
        item.tag == privacyGeneration && !ui.privacy.masksDetails && ui.permissionReview == nil
    }

    private struct SessionMenuTarget {
        let id: String
        let context: UUID
    }

    /// One pull request of a row, found again by its link when the entry is chosen.
    private struct PullRequestMenuTarget {
        let id: String
        let url: URL
    }

    private func addSessionActions(for session: AgentSession, target: SessionMenuTarget, to menu: NSMenu) {
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = session.id
            menu.addItem(item)
        }
        addPullRequestActions(for: session, to: menu)
        if let branch = session.branch, !branch.isEmpty { add("Copy Branch Name", #selector(menuCopyBranch(_:))) }
        if availableWorktreePath(for: session) != nil {
            add("Copy Worktree Path", #selector(menuCopyWorktreePath(_:)))
        }
        if newTaskSeed(for: session) != nil {
            let item = NSMenuItem(title: "New Task Here…", action: #selector(menuNewTaskHere(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = target
            menu.addItem(item)
        }
        let marked = session.markedForFollowUp
        let title = marked ? "Clear Follow-up" : "Mark for Follow-up"
        let action = marked ? #selector(menuClearFollowUp(_:)) : #selector(menuMarkForFollowUp(_:))
        let followUp = NSMenuItem(title: title, action: action, keyEquivalent: "")
        followUp.target = self
        followUp.representedObject = target
        menu.addItem(followUp)
    }

    /// One pull request gets two entries of its own; several get a submenu for each action.
    private func addPullRequestActions(for session: AgentSession, to menu: NSMenu) {
        let pulls = session.listedPullRequests
        guard let first = pulls.first else { return }
        func entry(_ title: String, _ action: Selector, _ represented: Any) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = represented
            // `makeMenu` tags only its own items, not a submenu's.
            item.tag = privacyGeneration
            return item
        }
        let open = #selector(menuOpenPullRequest(_:)), copy = #selector(menuCopyPullRequestLink(_:))
        guard pulls.count > 1 else {
            // The branch's own is read at the time it is chosen, whatever its number is by then.
            let represented: Any = session.pullRequest == nil
                ? PullRequestMenuTarget(id: session.id, url: first.url) : session.id
            menu.addItem(entry("Open Pull Request #\(first.number)", open, represented))
            menu.addItem(entry("Copy PR Link", copy, represented))
            return
        }
        let names = Self.repositoryNames(pulls)
        for (title, action) in [("Open Pull Request", open), ("Copy PR Link", copy)] {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for (pull, name) in zip(pulls, names) {
                let label = [name, pull.labelWithChecks].compactMap { $0 }.joined(separator: " ")
                submenu.addItem(entry(label, action, PullRequestMenuTarget(id: session.id, url: pull.url)))
            }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }
    }

    /// Each entry's repository, when they are not all of one: its name, with the owner where two
    /// repositories share it.
    private static func repositoryNames(_ pulls: [PullRequest]) -> [String?] {
        let paths = pulls.map { pull -> (repository: String, owner: String, name: String) in
            let parts = pull.url.pathComponents
            let owner = parts.count > 2 ? parts[1] : "", name = parts.count > 2 ? parts[2] : ""
            return ("\(pull.url.host ?? "")/\(owner)/\(name)".lowercased(), owner, name)
        }
        guard Set(paths.map(\.repository)).count > 1 else { return pulls.map { _ in nil } }
        let shared = Dictionary(grouping: Set(paths.map(\.repository))) { ($0 as NSString).lastPathComponent }
        return paths.map { path in
            shared[path.name.lowercased(), default: []].count > 1 ? "\(path.owner)/\(path.name)" : path.name
        }
    }

    /// Reads the session again: a pull request that went away while the menu was open opens nothing.
    private func pullRequestURL(of item: NSMenuItem) -> URL? {
        if let id = item.representedObject as? String { return store.sessions[id]?.pullRequest?.url }
        guard let target = item.representedObject as? PullRequestMenuTarget else { return nil }
        let wanted = target.url.absoluteString.lowercased()
        return store.sessions[target.id]?.listedPullRequests
            .first { $0.url.absoluteString.lowercased() == wanted }?.url
    }

    @objc private func menuOpenPullRequest(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let url = pullRequestURL(of: item) else { return }
        openPullRequest(url)
    }

    @objc private func menuCopyBranch(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let id = item.representedObject as? String,
              let branch = store.sessions[id]?.branch, !branch.isEmpty else { return }
        copyText(branch)
    }

    @objc private func menuCopyPullRequestLink(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let url = pullRequestURL(of: item) else { return }
        copyText(url.absoluteString)
    }

    @objc private func menuCopyWorktreePath(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let id = item.representedObject as? String, let session = store.sessions[id],
              let path = availableWorktreePath(for: session) else { return }
        copyText(path)
    }

    private func availableWorktreePath(for session: AgentSession) -> String? {
        guard let path = session.checkout?.path, TaskLaunch.existingDirectory(path) else { return nil }
        return path
    }

    private func newTaskSeed(for session: AgentSession) -> (folder: String, harness: TaskHarness)? {
        guard ui.mode != .collapsed, !ui.newTaskOpen, ui.newTaskModel != nil, ui.taskUsage != nil,
              !newTaskModel.launching, !newTaskModel.choosing, let harness = TaskHarness(rawValue: session.agent),
              TaskLaunch.existingDirectory(session.cwd) else { return nil }
        return (session.cwd, harness)
    }

    @objc private func menuNewTaskHere(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let target = item.representedObject as? SessionMenuTarget,
              store.sessionContext(for: target.id) == target.context, let session = store.sessions[target.id],
              let seed = newTaskSeed(for: session) else { return }
        newTaskModel.seedTask(folder: seed.folder, harness: seed.harness)
        guard newTaskModel.folder == seed.folder, newTaskModel.harness == seed.harness else { return }
        if ui.mode == .peek { set(.expanded, opener: .click) }
        // A context menu can end outside the composer. Wait for the pointer to return.
        leaveHeld = true
        setNewTaskOpen(true, opener: .jump(target.id))
    }

    @objc private func menuRemoveSession(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let target = item.representedObject as? SessionMenuTarget,
              store.sessionContext(for: target.id) == target.context else { return }
        dismissSession(target.id)
    }

    @objc private func menuMarkForFollowUp(_ item: NSMenuItem) { setFollowUp(true, for: item) }

    @objc private func menuClearFollowUp(_ item: NSMenuItem) { setFollowUp(false, for: item) }

    private func setFollowUp(_ marked: Bool, for item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), let target = item.representedObject as? SessionMenuTarget else { return }
        if store.setFollowUp(marked, for: target.id, context: target.context), !marked {
            holdFilteredSelection(of: target.id)
        }
    }

    private var followUpMenuEnabled: Bool {
        !ui.settingsOpen && !ui.newTaskOpen && (ui.destination != .questions || !externalActionsBlocked())
    }

    @objc private func menuShowFollowUps(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item), followUpMenuEnabled, store.followUpCount > 0 else { return }
        if ui.destination == .questions { navigateBack(from: .questions) }
        if ui.mode != .expanded { set(.expanded, opener: .menu) }
        setFinderOpen(true, query: SessionMatch.followUpFilter + " ", replaceQuery: true)
    }

    @objc private func menuOpenConnections(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item) else { return }
        if let target = item.representedObject as? SessionMenuTarget,
           store.sessionContext(for: target.id) != target.context { return }
        if ui.mode != .expanded { set(.expanded, opener: .click) }
        leaveHeld = true
        performSettings(.openHooks)
    }

    @objc private func menuSound(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item) else { return }
        soundStore.update { $0.enabled.toggle() }
    }

    @objc private func menuHover(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item) else { return }
        let on = !general.hoverOpen()
        general.setHoverOpen(on)
        settingsModel?.updateSystem { $0.openOnHover = on }
    }

    @objc private func menuLogin(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item) else { return }
        setLogin(!general.loginEnabled())
    }

    @objc private func menuQuit(_ item: NSMenuItem) {
        guard detailedMenuActionIsCurrent(item) else { return }
        requestQuit()
    }
}

// MARK: - Small helpers

enum Prefs {
    static var hoverOpen: Bool {
        // On unless the user switched it off: a stored value always wins over the default.
        get { UserDefaults.standard.object(forKey: "hoverOpen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "hoverOpen") }
    }

    /// Whether the history section starts open each time the island opens. Off unless switched on.
    static var keepHistoryOpen: Bool {
        get { UserDefaults.standard.bool(forKey: "keepHistoryOpen") }
        set { UserDefaults.standard.set(newValue, forKey: "keepHistoryOpen") }
    }

    /// Whether rows show their open pull request, found with the GitHub CLI. On unless switched off.
    static var showPullRequests: Bool {
        get { UserDefaults.standard.object(forKey: "showPullRequests") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showPullRequests") }
    }

    /// Whether the island's usage strip shows Codex. On unless switched off, so installs that had the
    /// strip keep it.
    static var showCodexUsage: Bool {
        get { codexUsageShown(in: .standard) }
        set { UserDefaults.standard.set(newValue, forKey: "showCodexUsage") }
    }

    static func codexUsageShown(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: "showCodexUsage") as? Bool ?? true
    }

    static let refreshUsageWhileIdleKey = "refreshUsageWhileIdle"

    static var refreshUsageWhileIdle: Bool {
        get { refreshUsageWhileIdle(in: .standard) }
        set { UserDefaults.standard.set(newValue, forKey: refreshUsageWhileIdleKey) }
    }

    static func refreshUsageWhileIdle(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: refreshUsageWhileIdleKey) as? Bool ?? false
    }

    static let showExternalSignalsKey = "showExternalSignals"

    /// Whether Bellhop listens on `external.sock` for local external signals. Off unless switched on.
    static var showExternalSignals: Bool {
        get { showExternalSignals(in: .standard) }
        set { setShowExternalSignals(newValue, in: .standard) }
    }

    static func showExternalSignals(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: showExternalSignalsKey) as? Bool ?? false
    }

    static func setShowExternalSignals(_ value: Bool, in defaults: UserDefaults) {
        defaults.set(value, forKey: showExternalSignalsKey)
    }

    static let externalPhoneAlertsKey = "externalPhoneAlerts"

    /// Whether newly alerted local external signals are forwarded to the paired phone. Off unless switched on.
    static var externalPhoneAlerts: Bool {
        get { externalPhoneAlerts(in: .standard) }
        set { setExternalPhoneAlerts(newValue, in: .standard) }
    }

    static func externalPhoneAlerts(in defaults: UserDefaults) -> Bool {
        guard let stored = defaults.object(forKey: externalPhoneAlertsKey) as? NSNumber,
              CFGetTypeID(stored) == CFBooleanGetTypeID() else { return false }
        return stored.boolValue
    }

    static func setExternalPhoneAlerts(_ value: Bool, in defaults: UserDefaults) {
        defaults.set(value, forKey: externalPhoneAlertsKey)
    }
}

/// What the General page reads and writes, as closures so a test replaces the login item and the defaults.
struct GeneralControls {
    var loginEnabled: () -> Bool
    var setLogin: (Bool) throws -> Void
    var hoverOpen: () -> Bool
    var setHoverOpen: (Bool) -> Void
    var keepHistoryOpen: () -> Bool
    var setKeepHistoryOpen: (Bool) -> Void
    var showPullRequests: () -> Bool
    var setShowPullRequests: (Bool) -> Void
    var githubCLIFound: () -> Bool
    var showExternalSignals: () -> Bool = { false }
    var setShowExternalSignals: (Bool) -> Void = { _ in }
    var showCodexUsage: () -> Bool = { true }
    var setShowCodexUsage: (Bool) -> Void = { _ in }
    var refreshUsageWhileIdle: () -> Bool = { false }
    var setRefreshUsageWhileIdle: (Bool) -> Void = { _ in }
    var externalPhoneAlerts: () -> Bool = { false }
    var setExternalPhoneAlerts: (Bool) -> Void = { _ in }
    var shortcuts: () -> ShortcutSettings = { ShortcutSettings() }
    var setWaitingShortcut: (WaitingShortcut) -> ShortcutSettings = { ShortcutSettings(waiting: $0) }
    /// Registers the shortcuts again and returns how that went. General calls it as it opens, since
    /// another app may have let go of a shortcut since launch. Nil in tests and snapshots.
    var retryShortcuts: (() -> ShortcutSettings)?

    static let live = GeneralControls(
        loginEnabled: { SMAppService.mainApp.status == .enabled },
        setLogin: { on in
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        },
        hoverOpen: { Prefs.hoverOpen },
        setHoverOpen: { Prefs.hoverOpen = $0 },
        keepHistoryOpen: { Prefs.keepHistoryOpen },
        setKeepHistoryOpen: { Prefs.keepHistoryOpen = $0 },
        showPullRequests: { Prefs.showPullRequests },
        setShowPullRequests: { Prefs.showPullRequests = $0 },
        githubCLIFound: { GitHubCLI.locate() != nil },
        showExternalSignals: { Prefs.showExternalSignals },
        setShowExternalSignals: { Prefs.showExternalSignals = $0 },
        showCodexUsage: { Prefs.showCodexUsage },
        setShowCodexUsage: { Prefs.showCodexUsage = $0 },
        refreshUsageWhileIdle: { Prefs.refreshUsageWhileIdle },
        setRefreshUsageWhileIdle: { Prefs.refreshUsageWhileIdle = $0 },
        externalPhoneAlerts: { Prefs.externalPhoneAlerts },
        setExternalPhoneAlerts: { Prefs.externalPhoneAlerts = $0 })
}

extension HookPresence {
    /// Reads both agents' files for a mention of `bellhop-hook`. Nothing is started and nothing is written.
    static let live = {
        let claude = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
        return HookPresence(claude: Hooks.mentionsHook(at: claude),
                            codex: CodexHooks.mentionsHook(at: CodexHooks.defaultHooksURL()))
    }
}

extension SetupStore {
    static let live = SetupStore(load: { UserDefaults.standard.object(forKey: "setupDone") as? Bool },
                                 save: { UserDefaults.standard.set($0, forKey: "setupDone") },
                                 loginOffered: { UserDefaults.standard.bool(forKey: "loginOffered") },
                                 markLoginOffered: { UserDefaults.standard.set(true, forKey: "loginOffered") })
}

enum Hooks {
    static func mentionsHook(at url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains("bellhop-hook")
    }

    /// Whether a failed run is worth a log line. The status reads answer 1 and 2 as ordinary
    /// results ("not installed", "needs repair"), so only an unexpected code from them is logged.
    static func logsFailure(_ command: String, code: Int32) -> Bool {
        switch command {
        case "status": return false
        case "agy-status": return ![0, 1, 2].contains(code)
        default: return code != 0
        }
    }

    /// Runs the hook binary without blocking the caller; `completion` runs on the main queue
    /// when it ends (whatever its exit status) with the exit code and the output.
    static func run(_ command: String, completion: @escaping (Int32, String) -> Void = { _, _ in }) {
        // Inherits the app's environment on purpose: the hook finds ~/.claude and Bellhop's support
        // folder through HOME and BELLHOP_HOME, and reads nothing else from it.
        Run.detached(Paths.hookBinary.path, [command]) { code, output in
            if Hooks.logsFailure(command, code: code) { NSLog("Bellhop: \(command) hooks failed (\(code)): \(output)") }
            completion(code, output)
        }
    }
}

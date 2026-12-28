import AVFoundation
import BellhopSupport
import CoreGraphics
import Darwin
import Foundation
import Observation
import SwiftUI

// All of the settings state and behaviour, with no AppKit in it. The views read it and send it
// `SettingsAction`s; the window services (SettingsServices) run the `SettingsEffect`s. Every
// outside thing it uses (player, search transport, libraries, clip work) is injected, so the
// flows are tested without audio, network or a window.

// MARK: - Seams

/// The part of `SoundPlayer` the settings use.
protocol SoundPreviewing: AnyObject {
    func checkSound(_ slot: SoundSlot) -> SoundCheckResult?
    func preview(_ c: SoundChoice, as moment: SoundMoment)
    @discardableResult func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool
    func stopPreview()
}

extension SoundPreviewing {
    func checkSound(_ slot: SoundSlot) -> SoundCheckResult? { nil }
}

extension SoundPlayer: SoundPreviewing {}

/// Inspecting, exporting and decoding, as closures so a test can replace them.
struct ClipWork {
    var inspect: (URL) async -> Result<TimeInterval, ClipError>
    var export: (_ source: URL, _ spec: ClipSpec, _ dest: URL) throws -> TimeInterval
    var waveform: (URL) async throws -> Waveform
    /// A file's length without the asset layer; nil when it cannot be opened.
    var length: (URL) -> TimeInterval?

    static let live = ClipWork(
        inspect: { await ClipMaker.inspect($0) },
        export: { try ClipMaker.export(source: $0, spec: $1, to: $2) },
        waveform: { try await Waveform.load($0) },
        length: { url in
            guard let f = try? AVAudioFile(forReading: url), f.processingFormat.sampleRate > 0 else { return nil }
            return Double(f.length) / f.processingFormat.sampleRate
        })
}

/// Where a snapshot draws the Agents list: `toEnd` from its end, else `offset` points down from its top.
struct AgentsSnapshotScroll: Equatable {
    var toEnd = false
    var offset: CGFloat = 0
}

/// What the model asks the window to do. The model never touches AppKit.
enum SettingsEffect: Equatable {
    case setOpen(Bool)       // the settings view should show / hide
    case chooseFile
    case clipOpened
    case openURL(URL)
    case holdChanged         // text focus, a drag or the file chooser started or ended
    case refreshHookStatus   // settings became visible: read every agent's hook status again
    case runHook(AgentID, HookCommand)   // the Hooks page asked for an install or an uninstall
    case setLocalApproval(AgentID, Bool)   // Allow and Deny in Bellhop: save the switch, then bring the hook entry in line
    case setLogin(Bool), setHoverOpen(Bool), setKeepHistory(Bool), setShowPullRequests(Bool)
    case setShowExternalSignals(Bool)
    case setWaitingShortcut(WaitingShortcut)
    case setClaudeUsage(Bool)    // install or remove Claude Code's status line; the answer comes back through `updateSystem`
    case setShowClaudeCost(Bool)
    case setAgyUsage(Bool)       // the same for Antigravity CLI's status line
    case setShowCodexUsage(Bool)   // a display preference only
    case setRefreshUsageWhileIdle(Bool)
    case setShowProviderDetails(Bool)
    case openFeedback
    case restore(RestoreTarget)
    case openRepository      // About's GitHub row: opens `AboutInfo.repositoryURL`, never data
    case update(UpdateIntent)
    case setUpdateChecks(Bool)   // About's Check Automatically switch
    case openReleases        // About's Release Notes row: opens `AboutInfo.releasesURL`, never data
    case protectPhonePairing(Bool)
    case setExternalPhoneAlerts(Bool)
    case quit
}

// MARK: - State the views draw

struct SettingsStatus: Equatable {
    var text: String
    var isError: Bool
}

/// One row of the main page.
struct SlotRow: Equatable {
    let slot: SoundSlot
    let moment: String      // "Needs you"
    let sound: String       // "Glass"
    let detail: String      // what follows the sound: "Miles Davis · Apple Music preview", "" for a tone
    let missing: Bool
    var draftLabel: String? = nil
}

struct ToneSection: Identifiable, Equatable {
    let id: String          // root key
    let title: String       // "Classic", "Alert tones", "Ringtones · first 3 s"
    let tones: [Tone]
}

struct PickerTabItem: Identifiable, Equatable {
    let tab: PickerTab
    let title: String
    var id: PickerTab { tab }
}

struct LibraryState: Equatable {
    enum Phase: Equatable { case idle, loading, blocked(String, LibraryAction?), ready }

    var phase: Phase = .idle
    var showsPlaylists = false
    var playlists: [LibraryPlaylist] = []
    var openPlaylist: LibraryPlaylist?
    var songs: [LibrarySong] = []
    var loading = false             // a songs or playlists page is being read
    var findingSong: String?
    var noPreview: Set<String> = []

    /// What an empty list says, when it has something to say.
    var placeholder: String? {
        if phase == .loading || loading { return "Reading your library…" }
        guard phase == .ready else { return nil }
        if showsPlaylists { return playlists.isEmpty && openPlaylist == nil ? "No playlists" : nil }
        return songs.isEmpty ? "No songs in your library" : nil
    }
}

struct SearchState: Equatable {
    enum Phase: Equatable { case idle, searching, done, failed }  // failed: the error is in the status line
    var phase: Phase = .idle
    var term = ""
    var results: [PreviewTrack] = []
    var downloading: Int?
}

/// The clip editor's working copy.
struct ClipDraft: Equatable {
    static let viewportSpan: TimeInterval = 30

    let id = UUID()
    var slot: SoundSlot
    var source: URL
    var duration: TimeInterval
    var origin: ClipOrigin
    var title: String           // the file name, or "Track, Artist"
    var saveName: String        // what the saved clip is named, before the start time
    var spec: ClipSpec
    var viewportStart: TimeInterval = 0
    var waveform: Waveform?
    var loadingWaveform = true
    var error: ClipError?       // the file cannot be clipped: only Back is left
    var disposable = false      // the source is a downloaded preview, deleted when done

    var isPreview: Bool { origin.kind == .preview }
    var storeLink: String? { origin.store }
    var showsOverview: Bool { duration > Self.viewportSpan }
    var viewSpan: TimeInterval { min(duration, Self.viewportSpan) }

    /// The selected window in the viewport, as fractions of its width (may run past 0...1).
    var windowFractions: (start: Double, end: Double) {
        guard viewSpan > 0 else { return (0, 0) }
        return ((spec.start - viewportStart) / viewSpan, (spec.start + spec.length - viewportStart) / viewSpan)
    }

    /// The viewport in the overview strip, as fractions of the whole file.
    var viewportFractions: (start: Double, end: Double) {
        guard duration > 0 else { return (0, 1) }
        return (viewportStart / duration, (viewportStart + viewSpan) / duration)
    }

    var lengthFraction: Double {
        (spec.length - ClipSpec.minLength) / (ClipSpec.maxLength - ClipSpec.minLength)
    }

    var fadeFraction: Double {
        (spec.fade - SettingsMetrics.minFade) / (ClipSpec.maxFade - SettingsMetrics.minFade)
    }

    /// `count` peak columns for the viewport, or for the whole file in the overview.
    func columns(_ count: Int, overview: Bool = false) -> [Float] {
        guard let waveform else { return [Float](repeating: 0, count: max(0, count)) }
        return overview ? waveform.columns(from: 0, span: duration, count: count)
                        : waveform.columns(from: viewportStart, span: viewSpan, count: count)
    }
}

// MARK: - The model

enum ClipDeletionFailure: Equatable {
    case settingsChanged, saveFailed, removeFailed, restoreFailed

    var isRetry: Bool { self != .settingsChanged }

    var message: String {
        switch self {
        case .settingsChanged: "Sound settings changed. Review the assignments before deleting."
        case .saveFailed: "Couldn’t save the updated sound settings. The clip and its assignments are still saved."
        case .removeFailed, .restoreFailed: "Couldn’t delete Bellhop’s copy. The clip and its assignments are still saved."
        }
    }
}

@Observable
final class SettingsModel {
    // Route and picker
    private(set) var route: SettingsRoute?          // nil: the session list is showing
    private(set) var isShown = false                // the settings view is on screen
    private(set) var tab: PickerTab = .builtin
    private(set) var query = ""
    private(set) var pickerScrollRow: SettingsAction?
    private(set) var notice: SettingsStatus?        // an error or a result, until the next navigation

    // Holds
    private(set) var textFocused = false
    private(set) var dragging = false
    private(set) var choosingFile = false

    // Per-surface state
    private(set) var libraryStates: [String: LibraryState] = [:]
    private(set) var search = SearchState()
    private var clipDrafts: [SoundSlot: ClipDraft] = [:]
    private(set) var draft: ClipDraft? {
        get {
            guard case .clip(let slot) = route else { return nil }
            return clipDrafts[slot]
        }
        set {
            guard case .clip(let slot) = route else { return }
            clipDrafts[slot] = newValue
        }
    }
    private(set) var clipDeletion: SavedClipDeletion?
    private(set) var clipDeletionFailure: ClipDeletionFailure?
    private(set) var volumeDraft: Double?           // the volume while its strip is being dragged

    // The menu
    private(set) var system = SystemSettingsState()  // hooks, login, hover and history, as the controller last read them
    private(set) var confirmingRestore: RestoreConfirmation?
    private(set) var confirmingHookOff: AgentID?   // the Hooks page's open "Turn off ...?" line
    private(set) var confirmingApprovalOn: AgentID? // the Hooks page's open "Answer ...'s permission requests in Bellhop?" line
    private(set) var reveal: SettingsAction?         // the row a key moved to; the list scrolls it into view
    private(set) var keyFocus: SettingsAction? {    // the keyboard highlight, for rows the pointer cannot light
        get { onItsRow(focusedAction) }
        set { focusedAction = newValue }
    }
    private var focusedAction: SettingsAction?
    private var finishedAtKeyMove: UUID?             // the Phone test that had last come back at the last key move
    private var sendingAtKeyMove: UUID?              // the Phone test that was still sending at the last key move
    private(set) var shrinking = false               // the last page change made the island shorter
    @ObservationIgnored let direction = PageDirection()
    let phone: PhoneSettingsModel
    let agents: AgentsSettingsModel
    /// A snapshot cannot scroll: how far down the Agents list is drawn. Only `demo` sets it; a live list ignores it.
    private(set) var agentsScroll = AgentsSnapshotScroll()
    /// A snapshot cannot scroll: the Hooks list is drawn from its end. Only `demo` sets it.
    private(set) var listAtEnd = false
    let smart: SmartSettingsModel
    let appearance: IslandAppearance
    private(set) var appearancePreviewMode: AppearancePreviewMode = .expanded
    private var lightDraft: AppearancePreferences.Light?
    private var appearanceReturnFocus = false
    private var usageReturnFocus = false
    /// An Agents page was opened while the keyboard was in use: Back gives the row that opened it the focus.
    private var agentsReturnFocus = false
    /// The Agents row Back returned to, for VoiceOver to land on.
    private(set) var returnedAgentsRow: AgentsAction?
    private(set) var returnedRootRow: RootRowKind?
    private(set) var customGradientDraft: CustomGradientDraft?
    private(set) var customFieldFocus: CustomGradientStop?

    var appearancePreview: AppearancePreferences {
        var preferences = customGradientDraft?.preview(over: appearance.preferences) ?? appearance.preferences
        if let lightDraft { preferences.light = lightDraft }
        return preferences
    }
    var phoneNotifications: PhoneNotifications? {
        get { phone.notifications }
        set { phone.notifications = newValue }
    }
    /// The app's own; a test or a render hands in another.
    var approvalSocket = ApprovalSocketStatus.app

    let store: SoundSettingsStore
    let tones: SoundLibrary
    let libraries: [SongLibrary]

    @ObservationIgnored private let player: SoundPreviewing
    @ObservationIgnored private let searcher: MusicPreviewSearch
    @ObservationIgnored private let clips: ClipWork
    @ObservationIgnored private let effect: (SettingsEffect) -> Void
    @ObservationIgnored private let previewsDir: URL
    @ObservationIgnored private let makeID: () -> String
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored let liveHookAgents: () -> Set<AgentID>
    /// The Phone list scrolled by itself, because a test alert's result arrived.
    @ObservationIgnored var onPhoneListMoved: () -> Void = {}
    @ObservationIgnored var onAgentsListMoved: () -> Void = {}

    @ObservationIgnored private var opToken = 0                  // bumped by navigation and by each pick
    @ObservationIgnored private var libraryEpochs: [String: Int] = [:]
    @ObservationIgnored private var libraryEpoch = 0
    @ObservationIgnored private var searchEpoch = 0
    @ObservationIgnored private var pickerReturnFocus: SettingsAction?
    @ObservationIgnored private var pickerPreviewFile: URL?
    @ObservationIgnored private var pickerAudioOpensEditor = false
    @ObservationIgnored private var fileChooserSlot: SoundSlot?
    @ObservationIgnored private var grab: TimeInterval = 0       // where in the window a drag took hold
    @ObservationIgnored private var toneLengths: [String: TimeInterval?] = [:]
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var pending: [UUID: Task<Void, Never>] = [:]

    init(store: SoundSettingsStore, tones: SoundLibrary, player: SoundPreviewing,
         search: MusicPreviewSearch, libraries: [SongLibrary], clips: ClipWork = .live,
         previewsDir: URL = MusicPreviewSearch.previewsDirectory,
         makeID: @escaping () -> String = { UUID().uuidString },
         now: @escaping () -> Date = Date.init,
         phone: PhoneSettingsModel = PhoneSettingsModel(),
         agents: AgentsSettingsModel = AgentsSettingsModel(),
         smart: SmartSettingsModel = SmartSettingsModel(),
         appearance: IslandAppearance = IslandAppearance(),
         liveHookAgents: @escaping () -> Set<AgentID> = { [] },
         roster: [AgentDescriptor] = AgentDescriptor.all,
         effect: @escaping (SettingsEffect) -> Void) {
        self.store = store
        self.tones = tones
        self.player = player
        self.searcher = search
        self.libraries = libraries
        self.clips = clips
        self.previewsDir = previewsDir
        self.makeID = makeID
        self.now = now
        self.phone = phone
        self.agents = agents
        self.smart = smart
        self.appearance = appearance
        self.liveHookAgents = liveHookAgents
        self.effect = effect
        system.roster = roster
        phone.onTestFinished = { [weak self] in self?.phoneTestFinished() }
    }

    var holdsOpen: Bool { textFocused || dragging || choosingFile }
    var settings: SoundSettings { store.settings }
    var pageHeight: CGFloat {
        if route == .hooks {
            let question = confirmingApprovalOn != nil ? SettingsLayout.approvalQuestion
                : confirmingHookOff != nil ? SettingsLayout.hookQuestion : 0
            let content = SettingsLayout.hooks(
                question: question, footerLines: SystemRows.approvalFooters(systemState).map(\.lines),
                hookRows: SystemRows.hookListings(systemState).count,
                approvalRows: SystemRows.approvalListings(systemState).count)
            return min(content, SettingsLayout.full)
        }
        if route == .general {
            let login = system.loginError == nil ? 0 : SettingsLayout.loginError
            let shortcut = system.shortcuts.openIslandAvailable ? 0 : SettingsLayout.footerGap + SettingsLayout.footerLineHeight
            return SettingsLayout.general + login + shortcut
        }
        if route == .usageAndCosts {
            return SettingsLayout.usage(providerRows: SystemRows.usageRows(systemState),
                                        showsClaudeCost: SystemRows.claudeCostAvailable(systemState),
                                        costError: system.claudeCostError != nil,
                                        providerDetailsError: system.providerDetailsError != nil)
        }
        if route == .about {
            let updates = system.update == nil ? 0 : SettingsLayout.aboutUpdates
            let restore: CGFloat = if let confirmingRestore {
                SettingsLayout.restoreQuestion(includesBuild: confirmingRestore.target.version == system.version)
            } else if system.restoreTarget != nil {
                SettingsMetrics.rowHeight
            } else {
                0
            }
            return min(SettingsLayout.aboutLinks + updates + restore, SettingsLayout.full)
        }
        return SettingsLayout.height(for: route, phoneConfigured: route == .phone && phone.preferences != nil,
                              phoneAgentRows: phone.alertRows.count)
            + (route == .appearance && customGradientDraft != nil ? SettingsLayout.customGradientEditor : 0)
    }

    // MARK: Reading

    /// Resolves once every background lookup, download and decode started so far has finished.
    func settled() async {
        while true {
            let tasks = lock.withLock { Array(pending.values) }
            if tasks.isEmpty { return }
            for t in tasks { await t.value }
        }
    }

    var displayVolume: Double { volumeDraft ?? store.settings.volume }
    var displayVolumePercent: Int { SoundSettings.percent(displayVolume) }

    var status: SettingsStatus {
        // Read from the store: `notice` is cleared by navigation, and a menu click can change a
        // sound while no page is open.
        let unsaved = store.hasUnsavedChanges && showsSoundChoices ? SettingsRows.soundsNotSaved : nil
        var silent = route == .main ? store.lastSilentSound?.message : nil
        // The foot shows two lines, so an earlier silent alert gives way to the other two.
        if unsaved != nil, notice != nil { silent = nil }
        let text = [unsaved, silent, notice?.text].compactMap { $0 }.joined(separator: "\n")
        return SettingsStatus(text: text, isError: unsaved != nil || notice?.isError == true)
    }

    private var showsSoundChoices: Bool {
        switch route {
        case .main, .picker: true
        default: false
        }
    }

    var tabs: [PickerTabItem] {
        [PickerTabItem(tab: .builtin, title: "Built-in"), PickerTabItem(tab: .files, title: "My files")]
            + libraries.map { PickerTabItem(tab: .library($0.id), title: $0.title) }
            + [PickerTabItem(tab: .search, title: "Search")]
    }

    var currentSlot: SoundSlot? {
        switch route {
        case .picker(let s), .clip(let s): s
        case .root, .main, .phone, .phonePairing, .phoneSubscription, .phoneAlerts, .hooks, .smart, .smartModel, .smartSent,
             .general, .usageAndCosts, .appearance, .waitingShortcut, .about, .agents, nil: nil
        }
    }

    func row(for slot: SoundSlot) -> SlotRow {
        var row = SettingsRows.row(slot, settings: store.settings, tones: tones, clipsDir: store.clipsDir)
        if clipDrafts[slot] != nil { row.draftLabel = "Unsaved clip" }
        return row
    }

    func libraryState(_ id: String) -> LibraryState { libraryStates[id] ?? LibraryState() }

    /// Built-in tones that match the field, by section. Empty sections are left out.
    func toneSections() -> [ToneSection] {
        tones.sections.compactMap { section in
            let shown = section.tones.filter { SettingsRows.matches($0.name, query) }
            guard !shown.isEmpty else { return nil }
            return ToneSection(id: section.root.key, title: SettingsRows.sectionTitle(section.root), tones: shown)
        }
    }

    /// Saved clips that match the field.
    func savedClips() -> [ClipMeta] {
        store.settings.clips.filter { SettingsRows.matches($0.name + " " + SettingsRows.sourceDetail($0.origin), query) }
    }

    func canResetSavedClip(in slot: SoundSlot) -> Bool {
        if case .clip = store.settings.choice(bucket: slot.bucket, moment: slot.moment) { return true }
        return false
    }

    /// The "None" and "Default (...)" rows are hidden while the field filters.
    var showsFixedRows: Bool { query.trimmingCharacters(in: .whitespaces).isEmpty }

    func defaultName(for slot: SoundSlot) -> String {
        guard let choice = availableDefault(for: slot) else { return "Unavailable" }
        return SettingsRows.soundName(choice, settings: settings, tones: tones)
    }

    private func availableDefault(for slot: SoundSlot) -> SoundChoice? {
        let choice = SettingsRows.playableDefault(slot, settings: settings, tones: tones, clipsDir: store.clipsDir)
        guard SettingsRows.isMissing(choice, settings: settings, tones: tones, clipsDir: store.clipsDir) else {
            return choice
        }
        let first = tones.sections.first?.tones.first { FileManager.default.fileExists(atPath: $0.url.path) }
        return first.map { .builtin($0.id) }
    }

    func isSelected(_ c: SoundChoice, in slot: SoundSlot) -> Bool {
        store.settings.choice(bucket: slot.bucket, moment: slot.moment) == c
    }

    /// Longer than the 3 s cap: the row offers "Clip…".
    func isLong(_ tone: Tone) -> Bool {
        if let known = toneLengths[tone.id] { return (known ?? 0) > SoundPlayer.maxDuration }
        let length = clips.length(tone.url)
        toneLengths[tone.id] = .some(length)
        return (length ?? 0) > SoundPlayer.maxDuration
    }

    func visibleSongs(_ libraryID: String) -> [LibrarySong] {
        libraryState(libraryID).songs.filter {
            SettingsRows.matches($0.title + " " + $0.artist + " " + ($0.album ?? ""), query)
        }
    }

    func visiblePlaylists(_ libraryID: String) -> [LibraryPlaylist] {
        libraryState(libraryID).playlists.filter { SettingsRows.matches($0.name, query) }
    }

    /// "Finding preview…" or "No preview" for a song row.
    func songNote(_ libraryID: String, _ song: LibrarySong) -> String? {
        let s = libraryState(libraryID)
        if s.findingSong == song.id { return "Finding preview…" }
        return s.noPreview.contains(song.id) ? "No preview" : nil
    }

    // MARK: Actions

    func perform(_ a: SettingsAction) {
        if let deletion = clipDeletion {
            switch a {
            case .back, .cancelClipDeletion: dismissClipDeletion()
            case .confirmClipDeletion(let id) where id == deletion.clip.id: confirmClipDeletion(deletion)
            default: break
            }
            return
        }
        switch a {
        case .open, .openHooks, .back, .toggleEnabled, .editSlot, .playSlot, .resetSlot, .tab: navigate(a)
        case .previewPicker(let preview): previewInPicker(preview)
        case .choose, .clipTone, .chooseFile, .deleteClip: pick(a)
        case .librarySongs, .libraryPlaylists, .libraryPlaylist, .librarySong, .libraryAction:
            browse(a)
        case .submitSearch, .searchResult, .openStore: lookup(a)
        case .playDraft, .saveDraft: edit(a)
        case .clipControl, .cancelClipDeletion, .confirmClipDeletion: break
        case .phone(let action):
            guard isShown, phone.keyActions(for: route).contains(action) else { return }
            MainActor.assumeIsolated { performPhoneAction(action) }
        case .agents(let action): performAgents(action)
        case .smart(let action): performSmart(action)
        case .appearance(let action): performAppearance(action)
        case .openPage, .toggleHook, .confirmHookOff, .cancelHookOff, .repairHook,
             .toggleApproval, .confirmApprovalOn, .cancelApprovalOn, .repairApproval,
             .toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .togglePullRequests, .toggleExternalSignals,
             .toggleClaudeUsage, .toggleClaudeCost, .toggleCodexUsage, .toggleAgyUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails,
             .openWaitingShortcut, .setWaitingShortcut,
             .openRepository, .openFeedback, .quit,
             .update, .toggleUpdateChecks, .openReleases, .requestRestore, .cancelRestore, .confirmRestore:
            let before = pageHeight
            menu(a)
            if route == .hooks || route == .about, pageHeight != before { shrinking = pageHeight < before }
        }
    }

    private func navigate(_ a: SettingsAction) {
        switch a {
        case .open, .openHooks:
            let destination: SettingsRoute = a == .openHooks ? .hooks : .root
            if isShown {
                if a == .openHooks, route != .hooks { go(.hooks) }
                return
            }
            go(destination)
            isShown = true
            effect(.setOpen(true))
            effect(.refreshHookStatus)
            agents.settingsDidOpen()
        case .back:
            switch route {
            case .clip(let slot):
                guard isShown else { return }
                go(.picker(slot))
                discardDraft(for: slot)
            case .phonePairing, .phoneSubscription, .phoneAlerts: go(.phone)
            case .smartModel, .smartSent: go(.smart)
            case .phone:
                if phone.confirmingDisconnect { closeDisconnectQuestion() } else { go(.root) }
            case .picker:
                // Out of an open playlist to Playlists, out of Playlists to the songs, then the main page.
                let step = backAction
                if step == .back { go(.main) } else { perform(step) }
            case .waitingShortcut: go(.general)
            case .usageAndCosts:
                backToRoot(from: .usageAndCosts, restoringKeyFocus: usageReturnFocus || keyFocus != nil)
                usageReturnFocus = false
            case .appearance:
                backToRoot(from: .appearance, restoringKeyFocus: appearanceReturnFocus)
                appearanceReturnFocus = false
            case .main, .hooks, .smart, .general, .about: go(.root)
            case .agents(let page): backInAgents(from: page)
            case .root:
                go(nil)
                isShown = false
                effect(.setOpen(false))
            case nil: break
            }
        case .toggleEnabled:
            store.update { $0.enabled.toggle() }
            if route == .main { notice = nil }
        case .editSlot(let slot):
            guard route != .picker(slot) else { return }
            if isShown, route == .main, let draft = clipDrafts[slot] {
                go(.clip(slot))
                highlight(draft.error == nil ? .clipControl(.start) : .back)
            } else {
                go(.picker(slot))
            }
        case .playSlot(let slot):
            if route == .main, let result = player.checkSound(slot) {
                notice = SettingsStatus(text: result.message(for: slot.moment), isError: result.failed)
            } else {
                player.preview(audible(slot), as: slot.moment)
            }
        case .resetSlot(let slot):
            guard route == .picker(slot) else { return }
            stopPickerAudio()
            do {
                try store.resetSlot(slot)
            } catch {
                notice = SettingsStatus(text: "Couldn’t read the saved sound settings. Try again.", isError: true)
            }
        case .tab(let t):
            guard case .picker = route, t != tab else { return }
            stopPickerAudio()
            resetSearch()
            if case .library(let id) = tab { _ = bumpEpoch(id) }
            tab = t
            query = ""
            notice = nil
            resetPickerPosition()
            if case .library(let id) = t { openLibrary(id) }
        default: break
        }
    }

    private func pick(_ a: SettingsAction) {
        switch a {
        case .choose(let c):
            guard case .picker(let slot) = route else { return }
            stopPickerAudio()
            store.update { $0.set(c, bucket: slot.bucket, moment: slot.moment) }
        case .clipTone(let id):
            guard case .picker(let slot) = route, let tone = tones.tone(id) else { return }
            openFile(slot, url: tone.url,
                     origin: ClipOrigin(kind: .tone, name: tone.name), title: tone.name, saveName: tone.name)
        case .chooseFile:
            guard case .picker(let slot) = route, !choosingFile else { return }
            fileChooserSlot = slot
            changeHolds { choosingFile = true }
            effect(.chooseFile)
        case .deleteClip(let id):
            guard isShown, case .picker = route, tab == .files, !choosingFile,
                  let deletion = store.settings.clipDeletion(id) else { return }
            clipDeletion = deletion
            notice = nil
            stopPickerAudio()
            setTextFocused(false)
            highlight(.cancelClipDeletion)
        default: break
        }
    }

    private func previewInPicker(_ preview: SoundPickerPreview) {
        guard isShown, case .picker(let slot) = route, !choosingFile else { return }
        let rows = pickerKeyRows(slot)
        switch preview {
        case .choice(let choice):
            guard rows.contains(.choose(choice)) else { return }
            playPickerChoice(choice, in: slot)
        case .defaultSound:
            guard rows.contains(.resetSlot(slot)) else { return }
            playPickerChoice(availableDefault(for: slot), in: slot)
        case .song(let id):
            guard case .library(let libraryID) = tab, rows.contains(.librarySong(id)),
                  let song = visibleSongs(libraryID).first(where: { $0.id == id }) else { return }
            pickSong(song, library: libraryID, opensEditor: false)
        case .track(let id):
            guard rows.contains(.searchResult(id)),
                  let track = search.results.first(where: { $0.id == id }) else { return }
            pickTrack(track, slot: slot, opensEditor: false)
        }
    }

    private func playPickerChoice(_ choice: SoundChoice?, in slot: SoundSlot) {
        stopPickerAudio()
        guard let choice, !SettingsRows.isMissing(choice, settings: settings, tones: tones, clipsDir: store.clipsDir) else {
            notice = SettingsStatus(text: "This sound is unavailable.", isError: true)
            return
        }
        notice = nil
        if choice != .none { player.preview(choice, as: slot.moment) }
    }

    private func confirmClipDeletion(_ deletion: SavedClipDeletion) {
        do {
            try store.deleteClip(deletion)
            dismissClipDeletion()
        } catch SavedClipDeletionError.changed {
            if let current = store.settings.clipDeletion(deletion.clip.id), current.clip == deletion.clip {
                clipDeletion = current
                clipDeletionFailure = .settingsChanged
            } else {
                dismissClipDeletion()
                notice = SettingsStatus(text: "The saved clip changed. Review it before deleting.", isError: true)
            }
        } catch SavedClipDeletionError.saveFailed {
            clipDeletionFailure = .saveFailed
        } catch SavedClipDeletionError.restoreFailed {
            clipDeletionFailure = .restoreFailed
        } catch {
            clipDeletionFailure = .removeFailed
        }
        if clipDeletion != nil { highlight(.cancelClipDeletion) }
    }

    private func dismissClipDeletion() {
        clipDeletion = nil
        clipDeletionFailure = nil
        reveal = nil
        keyFocus = nil
    }

    private func browse(_ a: SettingsAction) {
        guard case .library(let id) = tab, case .picker = route, let lib = library(id) else { return }
        switch a {
        case .librarySongs:
            stopPickerAudio()
            resetPickerPosition()
            update(id) { $0.showsPlaylists = false; $0.openPlaylist = nil }
            loadSongs(id, playlist: nil)
        case .libraryPlaylists:
            stopPickerAudio()
            resetPickerPosition()
            update(id) { $0.showsPlaylists = true; $0.openPlaylist = nil }
            loadPlaylists(id)
        case .libraryPlaylist(let pid):
            guard let list = libraryState(id).playlists.first(where: { $0.id == pid }) else { return }
            stopPickerAudio()
            resetPickerPosition()
            update(id) { $0.showsPlaylists = false; $0.openPlaylist = list }
            loadSongs(id, playlist: pid)
        case .librarySong(let songID):
            guard let song = visibleSongs(id).first(where: { $0.id == songID }) else { return }
            pickSong(song, library: id, opensEditor: true)
        case .libraryAction(let actionID):
            runLibraryAction(actionID, on: lib)
        default: break
        }
    }

    private func lookup(_ a: SettingsAction) {
        switch a {
        case .submitSearch:
            guard tab == .search, case .picker = route else { return }
            submitSearch()
        case .searchResult(let id):
            guard tab == .search, case .picker(let slot) = route, search.phase == .done,
                  let track = search.results.first(where: { $0.id == id }) else { return }
            pickTrack(track, slot: slot, opensEditor: true)
        case .openStore(let link):
            guard let url = URL(string: link), url.scheme != nil else { return }
            effect(.openURL(url))
        default: break
        }
    }

    private func edit(_ a: SettingsAction) {
        switch a {
        case .playDraft: playDraft()
        case .saveDraft: saveDraft()
        default: break
        }
    }

    // MARK: Native input

    func setQuery(_ s: String) {
        guard s != query else { return }
        query = s
        stopPickerAudio()
        if tab == .search { resetSearch() }
        resetPickerPosition()
        notice = nil
    }

    func setPickerScrollRow(_ row: SettingsAction?, slot: SoundSlot, tab: PickerTab) {
        guard route == .picker(slot), self.tab == tab, clipDeletion == nil else { return }
        if let row, !keyRows.contains(row) { return }
        pickerScrollRow = row
    }

    private func resetPickerPosition() {
        pickerScrollRow = nil
        reveal = nil
        keyFocus = nil
    }

    func setTextFocused(_ on: Bool) {
        if !on { customFieldFocus = nil }
        guard on != textFocused else { return }
        changeHolds { textFocused = on }
        // Leaving a Smart Titles field is what commits what was typed in it.
        if !on { smart.commitDrafts() }
    }

    /// The island closed: preserve the sound editor draft, discard any unfinished phone setup.
    func islandClosed() {
        if case .picker = route { stopPickerAudio() } else { player.stopPreview() }
        if route == .main { notice = nil }
        smart.commitDrafts()
        smart.discardDrafts()
        if smart.commandChooserToken != nil { opToken &+= 1 }
        textFocused = false
        dragging = false
        volumeDraft = nil
        lightDraft = nil
        customGradientDraft = nil
        customFieldFocus = nil
        dismissRestoreConfirmation()
        confirmingHookOff = nil
        confirmingApprovalOn = nil
        // A question left open would still be there, ready to write, when the island opens again.
        _ = agents.closeQuestion()
        dismissClipDeletion()
        if route?.showsPrivatePhoneDetails == true { go(.phone) }
        phone.clearPageFeedback()
        usageReturnFocus = false
        returnedRootRow = nil
        returnedAgentsRow = nil
        agentsReturnFocus = false
        isShown = false
    }

    private func commandChosen(_ url: URL?, token: Int) {
        guard smart.commandChooserToken == token else { return }
        smart.commandChooserToken = nil
        changeHolds { choosingFile = false }
        guard opToken == token, isShown, route == .smart, let url else { return }
        smart.controls.setCommand(url)
    }

    /// The file chooser came back. Nil is a cancel: nothing else changes.
    func fileChosen(_ url: URL?) {
        guard choosingFile else { return }
        let chooserSlot = fileChooserSlot
        fileChooserSlot = nil
        changeHolds { choosingFile = false }
        guard let url, let slot = chooserSlot, route == .picker(slot) else { return }
        let name = url.lastPathComponent
        openFile(slot, url: url, origin: ClipOrigin(kind: .file, name: name), title: name,
                 saveName: (name as NSString).deletingPathExtension)
    }

    func dragAppearanceLight(_ phase: DragPhase, _ fraction: CGFloat) {
        guard isShown, route == .appearance, appearancePreview.gradientStops != nil, fraction.isFinite else { return }
        if phase == .began { trackHold(phase) } else if lightDraft == nil { return }
        let range = AppearancePreferences.Light.range
        let step = AppearancePreferences.Light.step
        let offset = Int((min(max(fraction, 0), 1) * CGFloat((range.upperBound - range.lowerBound) / step)).rounded())
        let light = AppearancePreferences.Light(rawValue: range.lowerBound + offset * step)!
        lightDraft = light
        guard phase == .ended else { return }
        lightDraft = nil
        var updated = appearancePreview
        updated.light = light
        updateGradientFinishAndLight(updated)
        trackHold(phase)
    }

    func dragVolume(_ p: DragPhase, _ f: CGFloat) {
        guard isShown, route == .main, p == .began || volumeDraft != nil else { return }
        trackHold(p)
        let v = (min(max(Double(f), 0), 1) * 100).rounded() / 100
        volumeDraft = v
        guard p == .ended else { return }
        volumeDraft = nil
        notice = nil
        store.update { $0.volume = v }
        player.preview(audible(SoundSlot(bucket: "claude", moment: .attention)), as: .attention)
    }

    func dragWindow(_ p: DragPhase, _ f: CGFloat) {
        guard var d = editableClipDraft else { return }
        trackHold(p)
        let t = d.viewportStart + min(max(Double(f), 0), 1) * d.viewSpan
        if p == .began {
            let inside = t >= d.spec.start && t <= d.spec.start + d.spec.length
            grab = inside ? t - d.spec.start : d.spec.length / 2
        }
        d.spec.start = t - grab
        d.spec = d.spec.clamped(to: d.duration)
        draft = d
        if p == .ended { playDraft() }
    }

    func dragOverview(_ p: DragPhase, _ f: CGFloat) {
        guard var d = editableClipDraft else { return }
        trackHold(p)
        let centre = min(max(Double(f), 0), 1) * d.duration
        d.viewportStart = Self.clampViewport(centre - d.viewSpan / 2, d)
        draft = d
    }

    func dragLength(_ p: DragPhase, _ f: CGFloat) {
        guard var d = editableClipDraft else { return }
        trackHold(p)
        let raw = ClipSpec.minLength + min(max(Double(f), 0), 1) * (ClipSpec.maxLength - ClipSpec.minLength)
        d.spec.length = Self.step(raw, 0.1)
        d.spec = Self.keepFade(d.spec.clamped(to: d.duration))
        d.viewportStart = Self.keepVisible(d)
        draft = d
        if p == .ended { playDraft() }
    }

    func dragFade(_ p: DragPhase, _ f: CGFloat) {
        guard var d = editableClipDraft else { return }
        trackHold(p)
        let raw = SettingsMetrics.minFade + min(max(Double(f), 0), 1) * (ClipSpec.maxFade - SettingsMetrics.minFade)
        d.spec.fade = Self.step(raw, 0.01)
        d.spec = Self.keepFade(d.spec.clamped(to: d.duration))
        draft = d
        if p == .ended { playDraft() }
    }

    func adjustClip(_ control: ClipAdjustment, _ direction: ClipAdjustmentDirection, large: Bool = false) {
        guard var d = editableClipDraft else { return }
        let previous = d.spec
        let step = (large ? control.largeStep : control.step) * Double(direction.rawValue)
        switch control {
        case .start: d.spec.start = Self.step(d.spec.start + step, 0.001)
        case .length: d.spec.length = Self.step(d.spec.length + step, 0.001)
        case .fade: d.spec.fade = Self.step(d.spec.fade + step, 0.001)
        }
        d.spec = Self.keepFade(d.spec.clamped(to: d.duration))
        if control != .fade { d.viewportStart = Self.keepVisible(d) }
        guard d.spec != previous else { return }
        player.stopPreview()
        draft = d
    }

    // MARK: Navigation

    private func backToRoot(from kind: RootRowKind, restoringKeyFocus: Bool) {
        go(.root)
        returnedRootRow = kind
        let row = SettingsAction.openPage(kind)
        reveal = row
        if restoringKeyFocus { keyFocus = row }
    }

    /// Every route change goes through here to reset transient page state.
    private func go(_ r: SettingsRoute?) {
        let before = pageHeight
        let oldSlot = currentSlot
        let returning = oldSlot.map { route == .clip($0) && r == .picker($0) } ?? false
        let editing = oldSlot.map { route == .picker($0) && r == .clip($0) } ?? false
        if isShown {
            if case .picker = route { stopPickerAudio() } else { player.stopPreview() }
            smart.commitDrafts()
            smart.discardDrafts()
        }
        if editing {
            pickerReturnFocus = keyFocus
        } else if !returning {
            resetPickerState()
            fileChooserSlot = nil
        }
        let wasPrivate = route?.showsPrivatePhoneDetails == true
        let isPrivate = r?.showsPrivatePhoneDetails == true
        if isPrivate && !wasPrivate { effect(.protectPhonePairing(true)) }
        if wasPrivate && !isPrivate { MainActor.assumeIsolated { phone.clearPairing() } }
        if r == .root || r == nil { phone.clearPageFeedback() }
        direction.forward = !isShown || (r?.depth ?? 0) >= (route?.depth ?? 0)
        returnedRootRow = nil
        returnedAgentsRow = nil
        route = r
        if r == .smart { smart.pageOpened() }
        if r == .smartModel { smart.controls.loadModels() }
        shrinking = isShown && pageHeight < before
        if wasPrivate && !isPrivate { effect(.protectPhonePairing(false)) }
        opToken &+= 1
        notice = nil
        confirmingRestore = nil
        confirmingHookOff = nil
        confirmingApprovalOn = nil
        reveal = nil
        keyFocus = nil
        if returning, let row = pickerReturnFocus, keyRows.contains(row) { keyFocus = row }
        if returning { pickerReturnFocus = nil }
        changeHolds { textFocused = false; dragging = false }
        volumeDraft = nil
        lightDraft = nil
        customGradientDraft = nil
        customFieldFocus = nil
    }

    private func resetPickerState() {
        tab = .builtin
        query = ""
        resetSearch()
        libraryStates = [:]
        libraryEpochs.removeAll()
        pickerScrollRow = nil
        pickerReturnFocus = nil
    }

    private func resetSearch() {
        searchEpoch &+= 1
        search = SearchState()
    }

    private func stopPickerAudio() {
        opToken &+= 1
        if search.downloading != nil { search.downloading = nil }
        if case .library(let id) = tab, libraryState(id).findingSong != nil {
            update(id) { $0.findingSong = nil }
        }
        player.stopPreview()
        if let file = pickerPreviewFile {
            try? FileManager.default.removeItem(at: file)
            pickerPreviewFile = nil
        }
    }

    /// Emits `holdChanged` when any of the three holds flips.
    private func changeHolds(_ change: () -> Void) {
        let before = (textFocused, dragging, choosingFile)
        change()
        if before != (textFocused, dragging, choosingFile) { effect(.holdChanged) }
    }

    private func trackHold(_ p: DragPhase) {
        switch p {
        case .began: if !dragging { changeHolds { dragging = true } }
        case .changed: break
        case .ended: if dragging { changeHolds { dragging = false } }
        }
    }

    /// What a slot sounds like: its own choice, or the default when that is gone.
    private func audible(_ slot: SoundSlot) -> SoundChoice {
        let c = store.settings.choice(bucket: slot.bucket, moment: slot.moment)
        return SettingsRows.isMissing(c, settings: store.settings, tones: tones, clipsDir: store.clipsDir)
            ? SettingsRows.playableDefault(slot, settings: store.settings, tones: tones, clipsDir: store.clipsDir) : c
    }

    private func spawn(_ body: @escaping @MainActor () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID()
        pending[id] = Task { @MainActor [self] in
            await body()
            lock.withLock { _ = pending.removeValue(forKey: id) }
        }
    }

    private func fail(_ error: Error) {
        if error is CancellationError { return }
        notice = SettingsStatus(text: SettingsRows.message(for: error), isError: true)
    }
}

// MARK: - The menu: Hooks, General, About and the keyboard

/// Which way the last page change went, read by the page transition when a view leaves. It is a
/// reference so the leaving page, whose transition was built for the page before, still shifts the
/// right way.
final class PageDirection {
    var forward = true
}

extension SettingsModel {
    /// The hook, login, hover and history state the menu draws, with the saved sound controls read live.
    var systemState: SystemSettingsState {
        var state = system
        if approvalSocket.failed { state.approvalUnreachable = true }
        state.soundsOn = store.settings.enabled
        state.soundVolumePercent = SoundSettings.percent(store.settings.volume)
        return state
    }

    /// The controller reports what it read: hook statuses, the login item, the preferences, the
    /// bundle's version.
    func updateSystem(_ change: (inout SystemSettingsState) -> Void) {
        let before = route == .about ? pageHeight : 0
        let update = system.update
        let recovery = system.recovery
        change(&system)
        if update != system.update || recovery != system.recovery { dismissRestoreConfirmation() }
        if route == .about {
            clearStaleAboutFocus()
            if pageHeight != before { shrinking = pageHeight < before }
        }
    }

    private func menu(_ a: SettingsAction) {
        if a.requiresOpenAbout, !isShown || route != .about { return }
        switch a {
        case .openPage(let kind):
            guard isShown, route == .root else { return }
            appearanceReturnFocus = kind == .appearance && keyFocus == a
            usageReturnFocus = kind == .usageAndCosts && keyFocus == a
            go(kind.route)
            if kind == .agents {
                agentsReturnFocus = false
                agents.enter()
            }
        case .toggleHook(let agent): toggleHook(agent)
        case .confirmHookOff(let agent):
            guard route == .hooks, confirmingHookOff == agent else { return }
            confirmingHookOff = nil
            let row = SystemRows.hookRow(agent: agent, systemState)
            guard !row.unavailable, row.switchOn, row.switchEnabled else { return }
            startHook(agent, .removing)
        case .cancelHookOff: confirmingHookOff = nil
        case .toggleApproval(let agent): toggleApproval(agent)
        case .confirmApprovalOn(let agent):
            let row = approvalRow(agent)
            guard route == .hooks, !row.unavailable, confirmingApprovalOn == agent, row.switchEnabled else { return }
            confirmingApprovalOn = nil
            startApproval(agent, on: true)
        case .cancelApprovalOn: confirmingApprovalOn = nil
        case .repairApproval(let agent):
            let row = approvalRow(agent)
            guard route == .hooks, !row.unavailable, row.offersRepair else { return }
            confirmingApprovalOn = nil
            startApproval(agent, on: true)
        case .repairHook(let agent):
            // The same install runs for Repair and for Update; both are this action.
            let row = SystemRows.hookRow(agent: agent, systemState)
            guard route == .hooks, !row.unavailable, row.offersRepair || row.offersUpdate else { return }
            confirmingHookOff = nil
            confirmingApprovalOn = nil
            startHook(agent, .installing)
        case .toggleLogin:
            guard route == .general else { return }
            system.openAtLogin.toggle()
            effect(.setLogin(system.openAtLogin))
        case .toggleHoverOpen:
            guard route == .general else { return }
            system.openOnHover.toggle()
            effect(.setHoverOpen(system.openOnHover))
        case .toggleKeepHistory:
            guard route == .general else { return }
            system.keepHistoryOpen.toggle()
            effect(.setKeepHistory(system.keepHistoryOpen))
        case .togglePullRequests:
            guard route == .general, system.githubCLIFound else { return }
            system.showPullRequests.toggle()
            effect(.setShowPullRequests(system.showPullRequests))
        case .toggleExternalSignals:
            guard route == .general else { return }
            system.showExternalSignals.toggle()
            effect(.setShowExternalSignals(system.showExternalSignals))
        case .toggleClaudeUsage:
            // The switch shows what is installed, so it moves when the answer arrives, not on the click.
            guard isShown, route == .usageAndCosts, keyRows.contains(a), let status = system.claudeUsage else { return }
            system.claudeUsageBusy = true
            system.claudeUsageError = nil
            effect(.setClaudeUsage(status != .installed))
        case .toggleClaudeCost:
            guard isShown, route == .usageAndCosts, keyRows.contains(a) else { return }
            system.showClaudeCost.toggle()
            effect(.setShowClaudeCost(system.showClaudeCost))
        case .toggleAgyUsage:
            guard isShown, route == .usageAndCosts, keyRows.contains(a), let status = system.agyUsage else { return }
            system.agyUsageBusy = true
            system.agyUsageError = nil
            effect(.setAgyUsage(status != .installed))
        case .toggleCodexUsage:
            guard isShown, route == .usageAndCosts, keyRows.contains(a) else { return }
            system.showCodexUsage.toggle()
            effect(.setShowCodexUsage(system.showCodexUsage))
        case .toggleRefreshUsageWhileIdle:
            guard isShown, route == .usageAndCosts else { return }
            system.refreshUsageWhileIdle.toggle()
            effect(.setRefreshUsageWhileIdle(system.refreshUsageWhileIdle))
        case .toggleProviderDetails:
            guard isShown, route == .usageAndCosts else { return }
            system.showProviderDetails.toggle()
            effect(.setShowProviderDetails(system.showProviderDetails))
        case .openWaitingShortcut:
            guard route == .general else { return }
            go(.waitingShortcut)
        case .setWaitingShortcut(let shortcut):
            guard route == .waitingShortcut else { return }
            effect(.setWaitingShortcut(shortcut))
        case .openRepository:
            guard route == .about else { return }
            effect(.openRepository)
        case .openFeedback:
            effect(.openFeedback)
        case .requestRestore(let target):
            guard system.restoreTarget == target, confirmingRestore == nil else { return }
            confirmingRestore = RestoreConfirmation(target: target)
            clearStaleAboutFocus()
        case .cancelRestore(let question):
            guard confirmingRestore == question else { return }
            dismissRestoreConfirmation()
        case .confirmRestore(let question):
            guard confirmingRestore == question, system.restoreTarget == question.target else { return }
            dismissRestoreConfirmation()
            effect(.restore(question.target))
        case .quit:
            guard system.canQuit else { return }
            effect(.quit)
        case .update(let intent):
            guard system.updateIntent == intent else { return }
            dismissRestoreConfirmation()
            effect(.update(intent))
        case .toggleUpdateChecks:
            guard route == .about, system.update != nil else { return }
            system.updateChecksAutomatically.toggle()
            effect(.setUpdateChecks(system.updateChecksAutomatically))
        case .openReleases:
            guard route == .about, system.update != nil else { return }
            effect(.openReleases)
        default: break
        }
    }

    /// The Phone pages' actions.
    @MainActor
    private func performPhoneAction(_ action: PhoneSettingsAction) {
        switch action {
        case .setup:
            go(.phonePairing)
            phone.startPairing()
        case .subscription: go(.phoneSubscription)
        case .restart: phone.startPairing()
        case .manual: phone.startPairing(manually: true)
        case .copyTopic: phone.copyTopic(for: route)
        case .confirmPairing:
            if let installation = phone.savePairing() {
                go(.phone)
                if installation == .verified { sendPairingTest() }
            }
        case .cancelPairing: go(.phone)
        case .moments(let agent):
            guard phone.alertRows.contains(where: { $0.id == agent && $0.isAvailable }) else { return }
            go(.phoneAlerts(agent))
        case .askDisconnect:
            phone.confirmingDisconnect = true
            clearKeyFocus()
        case .cancelDisconnect: closeDisconnectQuestion()
        case .sendTest:
            // A row revealed earlier may be the last one, and the result's reveal of it would not change.
            reveal = nil
            let attempt = phone.beginTest()
            spawn { [phone] in await phone.sendTest(attempt) }
        case .reload, .retryPause, .confirmDisconnect:
            let before = pageHeight
            switch action {
            case .reload: phone.reload()
            case .retryPause: phone.retryPause()
            default:
                phone.disconnect()
                if phone.state == .unpaired {
                    effect(.setExternalPhoneAlerts(false))
                }
            }
            shrinking = pageHeight < before
        case .togglePaused, .toggleAway, .decreaseAway, .increaseAway, .toggleMoment:
            let before = pageHeight
            phone.updatePreference(action)
            if pageHeight != before { shrinking = pageHeight < before }
        case .toggleExternalAlerts:
            phone.externalAlertsEnabled.toggle()
            effect(.setExternalPhoneAlerts(phone.externalAlertsEnabled))
        }
    }

    /// An Agents action is valid only on the Agents page that draws its target. A page it opens is
    /// entered through `go`, like every other route change.
    private func performAgents(_ action: AgentsAction) {
        guard isShown, case .agents(let page) = route, agents.accepts(action, on: page) else { return }
        if action == .focusSearch {
            setAgentsSearchFocused(true)
            return
        }
        let filter = agents.filter
        let tab = agents.tab
        if let next = agents.perform(action) {
            agentsReturnFocus = keyFocus != nil
            go(.agents(next))
        } else if case .fold(let topic) = action {
            reveal = agents.firstRevealed(topic).map(SettingsAction.agents)
        } else if agents.filter != filter || agents.tab != tab {
            agentsListMoved()
            if action == .clearSearch { setAgentsSearchFocused(true) }
        }
    }

    var showsAgentsSearch: Bool { isShown && route == .agents(.home) }

    func setAgentsSearchFocused(_ focused: Bool) {
        guard showsAgentsSearch else { return }
        if focused {
            clearKeyFocus()
            clearAgentsReveal()
        }
        setTextFocused(focused)
    }

    func setAgentsSearchQuery(_ text: String) {
        guard showsAgentsSearch, agents.filter.query != text else { return }
        agents.setSearchQuery(text)
        agentsListMoved()
    }

    func agentsReadDidChange() {
        guard showsAgentsSearch, agents.filter.isActive else { return }
        agentsListMoved()
    }

    private func agentsListMoved() {
        let rows = keyRows
        if let keyFocus, !rows.contains(keyFocus) { clearKeyFocus() }
        clearAgentsReveal()
        onAgentsListMoved()
    }

    private func clearAgentsReveal() {
        reveal = nil
        returnedAgentsRow = nil
    }

    /// Back within the Agents pages returns to the row that opened the page just left.
    private func backInAgents(from page: AgentsRoute) {
        let keyboard = agentsReturnFocus || keyFocus != nil
        guard let next = agents.back(from: page) else { return go(.root) }
        go(.agents(next))
        guard let opener = agents.opener(of: page), keyRows.contains(.agents(opener)) else { return }
        returnedAgentsRow = opener
        reveal = .agents(opener)
        if keyboard { keyFocus = reveal }
    }

    @MainActor
    private func sendPairingTest() {
        guard let delivery = phone.queuePairingTest() else { return }
        let attempt = phone.beginTest()
        spawn { [phone] in await phone.finishPairingTest(attempt, delivery: delivery) }
    }

    /// A click on a hook's switch. Off installs; on asks first and runs nothing; a second click on
    /// a switch that is asking closes the question. A switch that is dimmed is not a target.
    private func toggleHook(_ agent: AgentID) {
        let row = SystemRows.hookRow(agent: agent, systemState)
        guard route == .hooks, !row.unavailable, row.switchEnabled else { return }
        confirmingApprovalOn = nil
        if row.switchOn {
            confirmingHookOff = confirmingHookOff == agent ? nil : agent
        } else {
            startHook(agent, .installing)
        }
    }

    private func approvalRow(_ agent: AgentID) -> HookRowModel { SystemRows.approvalRow(agent: agent, systemState) }

    /// A click on an Allow and Deny switch. Off asks first, because on changes the user's config and
    /// lets a click run a command; on needs no question, since turning it off only removes that. A
    /// switch that is dimmed (off without the hooks or beside a hooks command, or turning off) is not a
    /// target.
    private func toggleApproval(_ agent: AgentID) {
        let row = approvalRow(agent)
        guard route == .hooks, !row.unavailable, LocalApprovalSetting.agents.contains(agent), row.switchEnabled else { return }
        confirmingHookOff = nil
        if row.switchOn {
            confirmingApprovalOn = nil
            startApproval(agent, on: false)
        } else {
            confirmingApprovalOn = confirmingApprovalOn == agent ? nil : agent
        }
    }

    /// The switch is saved at once, so the island stops or starts offering with the click; the
    /// controller then runs the hook entry's change and reports back through `updateSystem`. On
    /// needs the hooks and no change in flight, whichever control asked. Off is taken whenever the
    /// saved switch is on, and a change already in flight is then followed by one more. Off while a
    /// hooks command runs or before the hook status arrives is only saved: the row shows no change of
    /// its own, because the entry is brought in line later.
    private func startApproval(_ agent: AgentID, on: Bool) {
        let hooksOn = SystemRows.hooksAreOn(agent: agent, system)
        guard on ? hooksOn == true && !system.localApproval.busy(agent)
                 : system.localApproval.on.contains(agent) else { return }
        if on { system.localApproval.on.insert(agent) } else { system.localApproval.on.remove(agent) }
        if on || (system.command(for: agent) == nil && hooksOn != nil) { system.localApproval.running.insert(agent) }
        system.localApproval.failed.remove(agent)
        system.localApproval.untrusted.remove(agent)
        effect(.setLocalApproval(agent, on))
    }

    private func startHook(_ agent: AgentID, _ command: HookCommand) {
        guard system.running[agent] == nil, !system.localApproval.busy(agent) else { return }
        system.running[agent] = command
        effect(.runHook(agent, command))
    }

    private var appearanceKeyRows: [AppearanceAction] {
        let previews = AppearancePreviewMode.allCases.map(AppearanceAction.preview)
        let palettes = AppearancePreferences.Palette.allCases.map(AppearanceAction.palette)
        let editor: [AppearanceAction]
        if let draft = customGradientDraft {
            editor = CustomGradientStop.allCases.map(AppearanceAction.customColor) + [.resetCustomColors, .cancelCustom]
                + (draft.canApply ? [.applyCustom] : [])
        } else {
            editor = []
        }
        let gradientControls: [AppearanceAction] = appearancePreview.gradientStops == nil
            ? [] : AppearancePreferences.Finish.allCases.map(AppearanceAction.finish) + [.dim, .brighten]
        let details = AppearancePreferences.Detail.allCases.map(AppearanceAction.detail)
        return previews + palettes + editor + gradientControls + details + [.reset]
    }

    private func performAppearance(_ action: AppearanceAction) {
        guard isShown, route == .appearance, !dragging, appearanceKeyRows.contains(action) else { return }
        var updated = appearance.preferences
        switch action {
        case .preview(let mode):
            appearancePreviewMode = mode
            return
        case .palette(.custom):
            if customGradientDraft == nil {
                customGradientDraft = CustomGradientDraft(updated)
                notice = nil
            }
            reveal = .appearance(.customColor(.base))
            return
        case .palette(let palette):
            discardCustomGradient()
            updated.palette = palette
        case .customColor(let stop):
            highlight(.appearance(action))
            customFieldFocus = stop
            return
        case .resetCustomColors:
            customGradientDraft?.resetColors()
            notice = nil
            return
        case .cancelCustom:
            discardCustomGradient()
            notice = nil
            return
        case .applyCustom:
            if applyAppearance(appearancePreview) { discardCustomGradient() }
            return
        case .finish(let finish):
            updated = appearancePreview
            updated.finish = finish
            updateGradientFinishAndLight(updated)
            return
        case .dim, .brighten:
            updated = appearancePreview
            let step = AppearancePreferences.Light.step
            let value = updated.light.rawValue + (action == .dim ? -step : step)
            guard let light = AppearancePreferences.Light(rawValue: value) else { return }
            updated.light = light
            updateGradientFinishAndLight(updated)
            return
        case .detail(let detail): updated.detail = detail
        case .reset:
            discardCustomGradient()
            updated = .classic
        }
        applyAppearance(updated)
        if let keyFocus, !keyRows.contains(keyFocus) { clearKeyFocus() }
    }

    func editCustomGradientColor(_ stop: CustomGradientStop, _ input: String) {
        customGradientDraft?.edit(stop, input)
        if keyFocus == .appearance(.applyCustom), customGradientDraft?.canApply == false {
            highlight(.appearance(.customColor(stop)))
        }
    }

    func focusCustomGradientColor(_ stop: CustomGradientStop, focused: Bool) {
        guard customGradientDraft != nil else { return }
        if focused {
            customFieldFocus = stop
            keyFocus = .appearance(.customColor(stop))
            setTextFocused(true)
        } else if customFieldFocus == stop {
            setTextFocused(false)
        }
    }

    private func discardCustomGradient() {
        guard customGradientDraft != nil else { return }
        customGradientDraft = nil
        setTextFocused(false)
        if let keyFocus, !keyRows.contains(keyFocus) {
            highlight(.appearance(.palette(.custom)))
        }
    }

    private func updateGradientFinishAndLight(_ preferences: AppearancePreferences) {
        if customGradientDraft != nil {
            customGradientDraft?.finish = preferences.finish
            customGradientDraft?.light = preferences.light
        } else {
            applyAppearance(preferences)
        }
    }

    @discardableResult
    private func applyAppearance(_ preferences: AppearancePreferences) -> Bool {
        do {
            try appearance.apply(preferences)
            notice = nil
            return true
        } catch {
            notice = SettingsStatus(text: "Couldn’t save your appearance. Try again.", isError: true)
            return false
        }
    }

    // MARK: Keyboard

    var isEditingClip: Bool {
        if case .clip = route { return true }
        return false
    }

    /// Every row of the page in layout order, on screen or not: the list is lazy, so rows off
    /// screen register no target and the order cannot come from geometry.
    var keyRows: [SettingsAction] {
        switch route {
        case nil: []
        case .clip: clipKeyRows
        case .root: RootRowKind.groups.flatMap { $0 }.map { .openPage($0) }
        case .appearance: appearanceKeyRows.map(SettingsAction.appearance)
        case .main:
            [.toggleEnabled] + slotKeyRows
        case .hooks:
            SystemRows.hookListings(systemState).filter(\.isAvailable).map(\.id)
                .filter { !system.localApproval.busy($0) }.map { .toggleHook($0) }
                + SystemRows.approvalListings(systemState).filter(\.isAvailable).map(\.id)
                .filter { approvalRow($0).switchEnabled }.map { .toggleApproval($0) }
        case .general:
            [.toggleLogin, .toggleHoverOpen, .toggleKeepHistory]
                + (system.githubCLIFound ? [.togglePullRequests] : [])
                + [.toggleExternalSignals, .openWaitingShortcut]
        case .usageAndCosts:
            SystemRows.usageRows(systemState).filter(\.enabled).compactMap(\.action)
                + [.toggleRefreshUsageWhileIdle, .toggleProviderDetails]
                + (SystemRows.canSwitchClaudeCost(systemState) ? [.toggleClaudeCost] : [])
        case .waitingShortcut: WaitingShortcut.allCases.map(SettingsAction.setWaitingShortcut)
        case .about:
            updateKeyRows + [.openRepository, .openFeedback] + (system.canQuit ? [.quit] : [])
        case .smart: smartKeyRows
        case .smartModel: smart.modelKeyRows
        case .smartSent: []
        case .phone, .phonePairing, .phoneSubscription, .phoneAlerts:
            phone.keyActions(for: route).map(SettingsAction.phone)
        case .agents(let page): agents.keyRows(for: page).map(SettingsAction.agents)
        case .picker(let slot): pickerKeyRows(slot)
        }
    }

    /// The Sounds page's scrolling rows, below its two fixed master rows.
    var slotKeyRows: [SettingsAction] {
        SoundAgent.buckets(system.roster).flatMap { bucket in
            SoundMoment.allCases.map { .editSlot(SoundSlot(bucket: bucket, moment: $0)) }
        }
    }

    private var clipKeyRows: [SettingsAction] {
        guard let draft, draft.error == nil, draft.duration > 0 else { return [.back] }
        let link: [SettingsAction] = draft.isPreview ? draft.storeLink.map { [.openStore($0)] } ?? [] : []
        return [.back] + link + ClipAdjustment.allCases.map(SettingsAction.clipControl) + [.playDraft, .saveDraft]
    }

    private var updateKeyRows: [SettingsAction] {
        guard system.update != nil else { return [] }
        let update: [SettingsAction] = system.updateIntent.map { [.update($0)] } ?? []
        let restore: [SettingsAction]
        if let question = confirmingRestore {
            restore = [.cancelRestore(question), .confirmRestore(question)]
        } else {
            restore = system.restoreTarget.map { [.requestRestore($0)] } ?? []
        }
        return update + [.toggleUpdateChecks, .openReleases] + restore
    }

    private var smartKeyRows: [SettingsAction] {
        let state = smart.state
        var rows: [SettingsAction] = SmartCopy.providerRows(state).flatMap {
            [$0.setup, $0.activation].compactMap { $0.map { .smart($0.action) } }
        }
        if state.provider == .claudeAPI, state.isReady { rows.append(.smart(.openModel)) }
        if SmartCopy.sendTestRow(state).enabled { rows.append(.smart(.sendTest)) }
        rows.append(.smart(.openSent))
        return rows
    }

    private func performSmart(_ action: SmartAction) {
        guard isShown else { return }
        let state = smart.state
        switch action {
        case .select(let provider):
            guard route == .smart, state.canSelect(provider) else { return }
            smart.controls.select(provider)
        case .pasteKey:
            guard route == .smart, !state.hasKey else { return }
            smart.controls.pasteKey()
        case .removeKey:
            guard route == .smart, state.hasKey else { return }
            smart.controls.removeKey()
        case .chooseCommand:
            guard route == .smart, !choosingFile else { return }
            opToken &+= 1
            let token = opToken
            smart.commandChooserToken = token
            changeHolds { choosingFile = true }
            smart.controls.chooseCommand { [weak self] url in self?.commandChosen(url, token: token) }
        case .sendTest:
            guard route == .smart, SmartCopy.sendTestRow(state).enabled else { return }
            smart.controls.sendTest()
        case .openModel:
            guard route == .smart, state.provider == .claudeAPI, state.isReady else { return }
            go(.smartModel)
        case .openSent:
            guard route == .smart else { return }
            go(.smartSent)
        case .chooseModel(let id):
            guard route == .smartModel, smart.modelKeyRows.contains(.smart(.chooseModel(id))) else { return }
            smart.controls.setModel(id)
        }
    }

    private func pickerKeyRows(_ slot: SoundSlot) -> [SettingsAction] {
        if let deletion = clipDeletion { return [.cancelClipDeletion, .confirmClipDeletion(deletion.clip.id)] }
        switch tab {
        case .builtin:
            let fixed: [SettingsAction] = showsFixedRows ? [.choose(.none), .resetSlot(slot)] : []
            return fixed + toneSections().flatMap { $0.tones.map { SettingsAction.choose(.builtin($0.id)) } }
        case .files:
            let reset: [SettingsAction] = canResetSavedClip(in: slot) ? [.resetSlot(slot)] : []
            return reset + [.chooseFile] + savedClips().map { .choose(.clip($0.id)) }
        case .library(let id):
            let state = libraryState(id)
            guard state.phase == .ready else { return [] }
            if state.showsPlaylists { return visiblePlaylists(id).map { .libraryPlaylist($0.id) } }
            let entry: [SettingsAction] = state.openPlaylist == nil && showsFixedRows && !state.playlists.isEmpty
                ? [.libraryPlaylists] : []
            return entry + visibleSongs(id).map { .librarySong($0.id) }
        case .search:
            return search.phase == .done ? search.results.map { .searchResult($0.id) } : []
        }
    }

    /// A switch cannot be used while its page reads, so its row's key action is `.open` until the read
    /// ends and `.toggle` after. The highlight stays with the row, and only between those two actions.
    private func onItsRow(_ focus: SettingsAction?) -> SettingsAction? {
        guard case .agents(let action)? = focus else { return focus }
        let other: AgentsAction
        switch action {
        case .open(let id): other = .toggle(id)
        case .toggle(let id): other = .open(id)
        default: return focus
        }
        let rows = keyRows
        return !rows.contains(.agents(action)) && rows.contains(.agents(other)) ? .agents(other) : focus
    }

    /// A key moved the highlight to `row`: the list scrolls to show it, and a Hooks question that
    /// belongs to another row closes. The pointer never calls this.
    func highlight(_ row: SettingsAction) {
        keyFocus = row
        reveal = row
        // A test still sending is seen by name: its result must not scroll the row this key move chose, but
        // a later test's must, even when this one was dropped and never came back.
        finishedAtKeyMove = phone.lastFinishedAttempt
        sendingAtKeyMove = phone.sendingAttempt
        if let asking = confirmingHookOff, row != .toggleHook(asking) { confirmingHookOff = nil }
        if let asking = confirmingApprovalOn, row != .toggleApproval(asking) { confirmingApprovalOn = nil }
        if case .agents(let action) = row { agents.highlightMoved(to: action) }
    }

    /// What the Hooks list scrolls into view: the open question's confirm button, so a question that opens
    /// below the fold shows, and otherwise the row a key moved to.
    var hooksReveal: SettingsAction? {
        if let agent = confirmingHookOff { return .confirmHookOff(agent) }
        if let agent = confirmingApprovalOn { return .confirmApprovalOn(agent) }
        return reveal
    }

    /// What the Phone list scrolls into view: the open disconnect question's confirm button, so a question
    /// that opens below the fold shows; the last row once a test alert's result has arrived since the last key
    /// move, because its status line sits under that row and a failure's reason can be below the fold; and
    /// otherwise the row a key moved to.
    var phoneReveal: SettingsAction? {
        if phone.confirmingDisconnect { return .phone(.confirmDisconnect) }
        return phoneResultReveal ?? reveal
    }

    private var phoneResultReveal: SettingsAction? {
        guard let result = phone.testResult, result != .sending, let finished = phone.lastFinishedAttempt,
              finished != finishedAtKeyMove, finished != sendingAtKeyMove else { return nil }
        return keyRows.last
    }

    /// Called when a test alert's result arrives, which can be with no click or key. When that scrolls the
    /// Phone list, a click aimed at a row of it a moment ago may be over another row now.
    private func phoneTestFinished() {
        if !phone.confirmingDisconnect, phoneResultReveal != nil { onPhoneListMoved() }
    }

    /// Closing the question hands the list back to the result's reveal when a result came in under it, and
    /// that scroll is as unasked as an automatic one.
    private func closeDisconnectQuestion() {
        let scrollsToResult = phoneResultReveal != nil
        phone.dismissDisconnect()
        if scrollsToResult { onPhoneListMoved() }
    }

    func dismissRestoreConfirmation() {
        guard confirmingRestore != nil else { return }
        confirmingRestore = nil
        clearStaleAboutFocus()
    }

    private func clearStaleAboutFocus() {
        if let keyFocus, !keyRows.contains(keyFocus) { clearKeyFocus() }
        if let reveal, !keyRows.contains(reveal) { self.reveal = nil }
    }

    /// The pointer moved: the keyboard highlight is gone.
    func clearKeyFocus() { keyFocus = nil }

    /// What Return does on a highlighted row: its own action, except on a Hooks switch that is
    /// asking, where it is "Turn Off".
    func activation(of row: SettingsAction) -> SettingsAction {
        if case .toggleHook(let agent) = row, confirmingHookOff == agent { return .confirmHookOff(agent) }
        // Turning Allow and Deny on lets a click run a command, so a key never confirms it: only a click or an
        // accessibility press of Turn On does, as for a loosening change on the Agents page. A key on the
        // asking switch is the row's own action, which closes the question.
        // A key confirms an Agents question only when the change does not loosen what the agent asks.
        if case .agents(let action) = row { return .agents(agents.keyActivation(of: action)) }
        return row
    }

    /// What Right does on a highlighted row: opens what the row promises, or nothing.
    func rightAction(of row: SettingsAction) -> SettingsAction? {
        if row.hasChevron { return row }
        guard case .agents(let action) = row, case .agents(let page) = route else { return nil }
        return agents.rightAction(of: action, on: page).map(SettingsAction.agents)
    }

    /// Space plays sounds in the grid and picker. Return activates the highlighted row.
    func spaceAction(of row: SettingsAction) -> SettingsAction {
        switch row {
        case .editSlot(let slot): .playSlot(slot)
        case .choose(let choice): .previewPicker(.choice(choice))
        case .resetSlot: .previewPicker(.defaultSound)
        case .librarySong(let id): .previewPicker(.song(id))
        case .searchResult(let id): .previewPicker(.track(id))
        default: activation(of: row)
        }
    }

    /// Left and Esc close a confirmation, or go back one level.
    /// Returns the action to perform, nil when the question closed.
    func keyBack() -> SettingsAction? {
        if clipDeletion != nil { return .cancelClipDeletion }
        if phone.confirmingDisconnect { return .phone(.cancelDisconnect) }
        if let confirmingRestore { return .cancelRestore(confirmingRestore) }
        if confirmingHookOff != nil {
            confirmingHookOff = nil
            return nil
        }
        if confirmingApprovalOn != nil {
            confirmingApprovalOn = nil
            return nil
        }
        if agents.closeQuestion() { return nil }
        return backAction
    }
}

// MARK: - Library browsing

extension SettingsModel {
    private func library(_ id: String) -> SongLibrary? { libraries.first { $0.id == id } }

    private func update(_ id: String, _ change: (inout LibraryState) -> Void) {
        var s = libraryStates[id] ?? LibraryState()
        change(&s)
        libraryStates[id] = s
    }

    private func bumpEpoch(_ id: String) -> Int {
        libraryEpoch &+= 1
        libraryEpochs[id] = libraryEpoch
        return libraryEpoch
    }

    /// Opening the tab is the only thing that asks the library for access (and so reloads it).
    private func openLibrary(_ id: String) {
        guard let lib = library(id) else { return }
        update(id) { $0.phase = .loading; $0.showsPlaylists = false; $0.openPlaylist = nil }
        let epoch = bumpEpoch(id)
        spawn { [self] in
            let access = await lib.access()
            guard libraryEpochs[id] == epoch else { return }
            switch access {
            case .blocked(let why, let action):
                update(id) { $0.phase = .blocked(why, action) }
            case .ready:
                update(id) { $0.phase = .ready }
                await fetchSongs(id, lib, playlist: nil, epoch: epoch)
                // The "Playlists" row only exists for a library that has some, so they are counted with it.
                guard libraryEpochs[id] == epoch, let lists = try? await lib.playlists(),
                      libraryEpochs[id] == epoch else { return }
                update(id) { $0.playlists = lists }
            }
        }
    }

    private func loadSongs(_ id: String, playlist: String?) {
        guard let lib = library(id) else { return }
        let epoch = bumpEpoch(id)
        spawn { [self] in await fetchSongs(id, lib, playlist: playlist, epoch: epoch) }
    }

    private func fetchSongs(_ id: String, _ lib: SongLibrary, playlist: String?, epoch: Int) async {
        update(id) { $0.loading = true }
        defer { if libraryEpochs[id] == epoch { update(id) { $0.loading = false } } }
        do {
            let page = try await lib.songs(playlist: playlist, cursor: nil)
            guard libraryEpochs[id] == epoch else { return }
            update(id) { $0.songs = page.songs }
        } catch {
            guard libraryEpochs[id] == epoch else { return }
            fail(error)
        }
    }

    private func loadPlaylists(_ id: String) {
        guard let lib = library(id) else { return }
        let epoch = bumpEpoch(id)
        update(id) { $0.loading = true }
        spawn { [self] in
            defer { if libraryEpochs[id] == epoch { update(id) { $0.loading = false } } }
            do {
                let lists = try await lib.playlists()
                guard libraryEpochs[id] == epoch else { return }
                update(id) { $0.playlists = lists }
            } catch {
                guard libraryEpochs[id] == epoch else { return }
                fail(error)
            }
        }
    }

    /// Runs the blocked state's action, then asks for access again.
    private func runLibraryAction(_ actionID: String, on lib: SongLibrary) {
        guard case .blocked(_, let a) = libraryState(lib.id).phase, let action = a, action.id == actionID else { return }
        query = ""
        let epoch = bumpEpoch(lib.id)
        spawn { [self] in
            await lib.perform(action, text: nil)
            guard libraryEpochs[lib.id] == epoch else { return }
            openLibrary(lib.id)
        }
    }

    /// Song -> its own DRM-free file when it has a readable one, else Apple's preview.
    private func pickSong(_ song: LibrarySong, library id: String, opensEditor: Bool) {
        guard case .picker(let slot) = route else { return }
        if libraryState(id).findingSong == song.id, pickerAudioOpensEditor == opensEditor { return }
        stopPickerAudio()
        pickerAudioOpensEditor = opensEditor
        notice = nil
        update(id) { $0.findingSong = song.id; $0.noPreview.remove(song.id) }
        let token = opToken
        spawn { [self] in
            defer { if opToken == token { update(id) { $0.findingSong = nil } } }
            if let local = song.fileURL {
                let inspected = await clips.inspect(local)
                guard opToken == token else { return }
                if case .success(let length) = inspected {
                    if opensEditor {
                        let origin = ClipOrigin(kind: .file, name: local.lastPathComponent, track: song.title,
                                                artist: song.artist)
                        showDraft(slot, source: local, duration: length, origin: origin,
                                  title: "\(song.title), \(song.artist)", saveName: song.title, disposable: false)
                    } else {
                        previewSource(local, duration: length, slot: slot)
                    }
                    return
                }
            }
            do {
                guard let track = try await PreviewMatcher.match(song, using: searcher) else {
                    if opToken == token { update(id) { $0.noPreview.insert(song.id) } }
                    return
                }
                guard opToken == token else { return }
                await fetchPreview(track, slot: slot, token: token, opensEditor: opensEditor)
            } catch {
                if opToken == token { fail(error) }
            }
        }
    }
}

// MARK: - Search

extension SettingsModel {
    private func submitSearch() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        stopPickerAudio()
        resetSearch()
        resetPickerPosition()
        let epoch = searchEpoch
        search.phase = .searching
        search.term = term
        notice = nil
        spawn { [self] in
            do {
                let found = try await searcher.search(term)
                guard searchEpoch == epoch else { return }
                search.results = found
                search.phase = .done
            } catch {
                guard searchEpoch == epoch else { return }
                search.results = []
                search.phase = .failed
                fail(error)
            }
        }
    }

    private func pickTrack(_ track: PreviewTrack, slot: SoundSlot, opensEditor: Bool) {
        if search.downloading == track.id, pickerAudioOpensEditor == opensEditor { return }
        stopPickerAudio()
        pickerAudioOpensEditor = opensEditor
        let token = opToken
        search.downloading = track.id
        notice = nil
        spawn { [self] in
            defer { if opToken == token { search.downloading = nil } }
            await fetchPreview(track, slot: slot, token: token, opensEditor: opensEditor)
        }
    }

    /// Downloads and checks the audio for either playback or editing. A stale result is deleted.
    private func fetchPreview(_ track: PreviewTrack, slot: SoundSlot, token: Int, opensEditor: Bool) async {
        do {
            let file = try await searcher.download(track, into: previewsDir)
            guard opToken == token else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            switch await clips.inspect(file) {
            case .success(let length):
                guard opToken == token else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                if !opensEditor {
                    pickerPreviewFile = file
                    previewSource(file, duration: length, slot: slot)
                    return
                }
                let origin = ClipOrigin(kind: .preview, track: track.title, artist: track.artist,
                                        store: track.storeURL?.absoluteString)
                showDraft(slot, source: file, duration: length, origin: origin,
                          title: "\(track.title), \(track.artist)", saveName: track.title, disposable: true)
            case .failure(let e):
                try? FileManager.default.removeItem(at: file)
                if opToken == token { notice = SettingsStatus(text: e.message, isError: true) }
            }
        } catch {
            if opToken == token { fail(error) }
        }
    }

    private func previewSource(_ url: URL, duration: TimeInterval, slot: SoundSlot) {
        let spec = ClipSpec(start: 0, length: SoundPlayer.maxDuration, fade: ClipSpec.defaultFade)
            .clamped(to: duration)
        player.preview(file: url, spec: spec, as: slot.moment)
    }
}

// MARK: - Clip editor

extension SettingsModel {
    private var editableClipDraft: ClipDraft? {
        guard isShown, isEditingClip, let draft, draft.error == nil, draft.duration > 0 else { return nil }
        return draft
    }

    /// A file from disk (the chooser, or a tone's "Clip…"): inspect, then open the editor. A file
    /// that cannot be clipped opens the editor with its message and only Back.
    private func openFile(_ slot: SoundSlot, url: URL, origin: ClipOrigin, title: String, saveName: String) {
        opToken &+= 1
        let token = opToken
        spawn { [self] in
            let result = await clips.inspect(url)
            guard opToken == token else { return }
            switch result {
            case .success(let length):
                showDraft(slot, source: url, duration: length, origin: origin, title: title,
                          saveName: saveName, disposable: false)
            case .failure(let e):
                presentDraft(ClipDraft(slot: slot, source: url, duration: 0, origin: origin, title: title,
                                       saveName: saveName,
                                       spec: ClipSpec(start: 0, length: ClipSpec.defaultLength, fade: ClipSpec.defaultFade),
                                       loadingWaveform: false, error: e))
            }
        }
    }

    private func showDraft(_ slot: SoundSlot, source: URL, duration: TimeInterval, origin: ClipOrigin,
                           title: String, saveName: String, disposable: Bool) {
        let canEdit = duration.isFinite && duration > 0
        let spec = Self.keepFade(ClipSpec(start: 0, length: ClipSpec.defaultLength, fade: ClipSpec.defaultFade)
            .clamped(to: canEdit ? duration : 0))
        let draft = ClipDraft(slot: slot, source: source, duration: duration, origin: origin, title: title,
                              saveName: saveName, spec: spec, loadingWaveform: canEdit,
                              error: canEdit ? nil : .tooShort, disposable: disposable)
        presentDraft(draft)
        guard canEdit else { return }
        let id = draft.id
        spawn { [self] in
            let wave = try? await clips.waveform(source)
            guard var d = clipDrafts[slot], d.id == id else { return }
            d.waveform = wave
            d.loadingWaveform = false
            clipDrafts[slot] = d
        }
    }

    private func presentDraft(_ d: ClipDraft) {
        go(.clip(d.slot))
        discardDraft(for: d.slot)
        draft = d
        effect(.clipOpened)
        highlight(d.error == nil ? .clipControl(.start) : .back)
    }

    /// Forgets the draft and deletes a downloaded preview it was holding.
    private func discardDraft(for slot: SoundSlot) {
        guard let d = clipDrafts.removeValue(forKey: slot) else { return }
        if d.disposable { try? FileManager.default.removeItem(at: d.source) }
    }

    private func playDraft() {
        guard let d = editableClipDraft else { return }
        let unavailable = SettingsStatus(text: "Couldn’t play this clip.", isError: true)
        if !player.preview(file: d.source, spec: d.spec, as: d.slot.moment) {
            notice = unavailable
        } else if notice == unavailable {
            notice = nil
        }
    }

    private func saveDraft() {
        guard let d = editableClipDraft else { return }
        let id = makeID()
        let file = "\(id).m4a"
        let dest = store.clipsDir.appendingPathComponent(file)
        let length: TimeInterval
        do {
            length = try clips.export(d.source, d.spec, dest)
        } catch {
            let e = (error as? ClipError) ?? .writeFailed
            notice = SettingsStatus(text: e.message, isError: true)
            return
        }
        let meta = ClipMeta(id: id, name: "\(d.saveName) (\(SettingsRows.clock(d.spec.start)))", file: file,
                            duration: length, created: now(), origin: d.origin)
        do {
            try store.saveClip(meta, for: d.slot)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            notice = SettingsStatus(text: ClipError.writeFailed.message, isError: true)
            return
        }
        go(.main)
        discardDraft(for: d.slot)
    }

    static func step(_ value: Double, _ size: Double) -> Double {
        let n = (value / size).rounded()
        return (n * size * 1000).rounded() / 1000
    }

    /// The editor's fade never goes under `SettingsMetrics.minFade`: shorter ramps click.
    static func keepFade(_ spec: ClipSpec) -> ClipSpec {
        var s = spec
        s.fade = max(s.fade, min(SettingsMetrics.minFade, s.length / 2))
        return s
    }

    static func clampViewport(_ start: TimeInterval, _ d: ClipDraft) -> TimeInterval {
        min(max(start, 0), max(0, d.duration - d.viewSpan))
    }

    /// Slides the viewport just far enough to show the whole selected window.
    static func keepVisible(_ d: ClipDraft) -> TimeInterval {
        var vp = d.viewportStart
        if d.spec.start < vp { vp = d.spec.start }
        if d.spec.start + d.spec.length > vp + d.viewSpan { vp = d.spec.start + d.spec.length - d.viewSpan }
        return clampViewport(vp, d)
    }
}

// MARK: - Pure row text

enum SettingsRows {
    static let searchHint = "Bellhop sends only what you type here to Apple, when you press Return."

    static func sectionTitle(_ root: ToneRoot) -> String {
        root.key == "ring" ? "\(root.title) · first 3 s" : root.title
    }

    static func context(_ slot: SoundSlot, roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        "\(SoundAgent.label(slot.bucket, in: roster)) · \(slot.moment.label)"
    }

    static func useLabel(_ slot: SoundSlot, roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        "Use for \(context(slot, roster: roster))"
    }

    /// The right-hand side of the header band.
    static func headerContext(_ route: SettingsRoute?) -> String {
        switch route {
        case .picker(let s), .clip(let s): context(s)
        case .root, .main, .phone, .phonePairing, .phoneSubscription, .phoneAlerts, .hooks, .smart, .smartModel, .smartSent,
             .general, .usageAndCosts, .appearance, .waitingShortcut, .about, .agents, nil: ""
        }
    }

    static func row(_ slot: SoundSlot, settings: SoundSettings, tones: SoundLibrary, clipsDir: URL) -> SlotRow {
        let choice = settings.choice(bucket: slot.bucket, moment: slot.moment)
        let gone = isMissing(choice, settings: settings, tones: tones, clipsDir: clipsDir)
        let shown = gone ? playableDefault(slot, settings: settings, tones: tones, clipsDir: clipsDir) : choice
        return SlotRow(slot: slot, moment: slot.moment.label,
                       sound: soundName(shown, settings: settings, tones: tones),
                       detail: gone ? missingDetail : detail(choice, settings: settings),
                       missing: gone)
    }

    /// The slot's default, or the shared default when the default is an inherited clip that is gone.
    static func playableDefault(_ slot: SoundSlot, settings: SoundSettings, tones: SoundLibrary, clipsDir: URL) -> SoundChoice {
        let inherited = settings.defaultChoice(bucket: slot.bucket, moment: slot.moment)
        return isMissing(inherited, settings: settings, tones: tones, clipsDir: clipsDir)
            ? SoundDefaults.choice(bucket: slot.bucket, moment: slot.moment) : inherited
    }

    static func isMissing(_ c: SoundChoice, settings: SoundSettings, tones: SoundLibrary, clipsDir: URL) -> Bool {
        SoundResolver.isMissing(c, settings: settings, library: tones, clipsDir: clipsDir,
                                exists: { FileManager.default.fileExists(atPath: $0.path) })
    }

    static func soundName(_ c: SoundChoice, settings: SoundSettings, tones: SoundLibrary) -> String {
        switch c {
        case .none: return "None"
        case .builtin(let id): return tones.tone(id)?.name ?? SoundLibrary.displayName(stem: (id as NSString).lastPathComponent)
        case .clip(let id): return settings.clips.first { $0.id == id }?.name ?? "Clip"
        }
    }

    static let missingDetail = "Default · chosen sound missing"

    /// What follows a sound's name on the main page: where a clip came from. Nothing for a tone.
    static func detail(_ c: SoundChoice, settings: SoundSettings) -> String {
        guard case .clip(let id) = c, let meta = settings.clips.first(where: { $0.id == id }) else { return "" }
        return sourceDetail(meta.origin)
    }

    /// "Miles Davis · Apple Music preview", "Miles Davis", "Your file", "Built-in".
    static func sourceDetail(_ o: ClipOrigin) -> String {
        let artist = (o.artist ?? "").trimmingCharacters(in: .whitespaces)
        switch o.kind {
        case .preview: return artist.isEmpty ? "Apple Music preview" : "\(artist) · Apple Music preview"
        case .file: return artist.isEmpty ? "Your file" : artist
        case .tone: return "Built-in"
        }
    }

    /// The clip editor's heading: the track and its artist, or the file's own name.
    static func heading(_ d: ClipDraft) -> (title: String, meta: String, isFileName: Bool) {
        let track = (d.origin.track ?? "").trimmingCharacters(in: .whitespaces)
        if !track.isEmpty { return (track, sourceDetail(d.origin), false) }
        return (d.title, sourceDetail(d.origin), d.origin.kind == .file)
    }

    /// `0:42.3 – 0:44.1`
    static func range(_ s: ClipSpec) -> String {
        "\(clock(s.start, tenths: true)) – \(clock(s.start + s.length, tenths: true))"
    }

    /// `m:ss`, or `m:ss.t` with tenths; floors, never rounds up.
    static func clock(_ t: TimeInterval, tenths: Bool = false) -> String {
        let total = Int((max(0, t) + 1e-6) * 10)
        let seconds = total / 10, d = total % 10
        let base = "\(seconds / 60):" + String(format: "%02d", seconds % 60)
        return tenths ? "\(base).\(d)" : base
    }

    /// An empty query matches everything; otherwise a case- and accent-insensitive substring.
    static func matches(_ text: String, _ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    static func clipAssignment(_ slot: SoundSlot, roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        let agent = SoundAgent.buckets(roster).contains(slot.bucket) ? SoundAgent.label(slot.bucket, in: roster) : slot.bucket
        return "\(agent) · \(slot.moment.label)"
    }

    static let soundsNotSaved = "Sound changes aren’t saved and will be lost when you quit. Change any sound to retry."

    static func message(for error: Error) -> String {
        switch error {
        case let e as ClipError: e.message
        case let e as PreviewError:
            switch e {
            case .offline: "Can't reach Apple. Check your connection."
            case .rateLimited: "Apple is limiting requests. Try again in a minute."
            case .http(let code): "Apple's server answered with an error (\(code))."
            case .badResponse: "Apple's answer wasn't what Bellhop expected."
            case .badHost: "That preview isn't from an Apple server, so Bellhop won't fetch it."
            case .tooLarge: "That preview is larger than Bellhop will download."
            }
        default: "Something went wrong. Try again."
        }
    }
}

// MARK: - Smart Titles

/// What the Smart Titles pages draw and call: the state the service last reported, the closures that
/// reach it, and the text two fields are being edited to. It knows nothing about providers or keys.
@Observable
final class SmartSettingsModel {
    var state = SmartSettingsState()
    @ObservationIgnored var controls = SmartControls()
    /// The Smart Titles page opened: the service looks at the command file again.
    @ObservationIgnored var onPageOpened: () -> Void = {}
    @ObservationIgnored var commandChooserToken: Int?

    private(set) var modelIDDraft: String?
    private(set) var commandModelDraft: String?
    /// What was typed in Model ID is not an id. Shown beside the field until it is edited.
    private(set) var modelIDInvalid = false

    init(state: SmartSettingsState = SmartSettingsState()) { self.state = state }

    func pageOpened() { onPageOpened() }

    // MARK: Fields

    var modelIDText: String { modelIDDraft ?? SmartCopy.modelIDRow(state).text }
    var commandModelText: String { commandModelDraft ?? state.commandModel }

    /// Model ID's status: the id that was typed and is not valid, or the service's own word on a typed one.
    var modelIDStatus: SmartLine? {
        modelIDInvalid ? SmartLine("Not a valid ID", .error) : SmartCopy.modelIDRow(state).status
    }

    func setModelIDText(_ text: String) {
        modelIDDraft = text
        modelIDInvalid = false
    }

    func setCommandModelText(_ text: String) { commandModelDraft = text }

    /// Return, or the field losing focus. An empty Model ID changes nothing; an id that is not one stays on screen.
    func commitDrafts() {
        if let text = modelIDDraft {
            let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty {
                modelIDDraft = nil
            } else if SmartModels.isValidID(id) {
                modelIDDraft = nil
                if id != state.model { controls.setModel(id) }
            } else {
                modelIDInvalid = true
            }
        }
        if let text = commandModelDraft {
            commandModelDraft = nil
            if text != state.commandModel { controls.setCommandModel(text) }
        }
    }

    /// Leaving the page: what is still a draft (an id that was never valid) is dropped.
    func discardDrafts() {
        modelIDDraft = nil
        commandModelDraft = nil
        modelIDInvalid = false
    }

    // MARK: Keys

    /// The Model page's rows the arrow keys reach: the built-in models that are available, then the
    /// models the key lists. The Model ID field is reached by the pointer.
    var modelKeyRows: [SettingsAction] {
        (SmartCopy.builtInModelRows(state).filter { !$0.dimmed } + SmartCopy.otherModelRows(state))
            .map { .smart(.chooseModel($0.id)) }
    }
}

// MARK: - Layout numbers

/// Heights the views and their tests share. The body is `SettingsLayout.full` tall.
enum SettingsMetrics {
    static let rowHeight: CGFloat = 32
    /// The two master rows of Sounds: "Play sounds" and the volume.
    static let playRowHeight: CGFloat = 40
    /// The segmented control: its track is taller than its segments.
    static let tabRowHeight: CGFloat = 28
    static let fieldHeight: CGFloat = 28
    static let statusHeight: CGFloat = 28
    static let sectionHeaderHeight: CGFloat = 24
    static let sectionGap: CGFloat = 8
    /// The gap above a page's first group.
    static let pageInset: CGFloat = 8
    /// Under the last group of a page.
    static let pageFoot: CGFloat = 16

    static let titleHeight: CGFloat = 48
    /// The overview strip's block at the top of the waveform group: a 16 pt strip with 4 pt above and below.
    static let overviewHeight: CGFloat = 24
    static let waveformHeight: CGFloat = 104
    static let readoutHeight: CGFloat = 24
    static let stripHeight: CGFloat = 32
    static let buttonRowHeight: CGFloat = 28

    /// A fade shorter than this clicks (it does not meet the 20 ms criterion).
    static let minFade: Double = 0.08

    /// The main page without its foot: a gap, the two master rows, and one headed section of three
    /// rows for each bucket. The status line takes no room until it has something to say. The
    /// page is `SettingsLayout.full` tall whatever this comes to: the sections scroll.
    static func mainHeight(sections count: Int) -> CGFloat {
        let sections = CGFloat(count)
        let perSection = sectionGap + sectionHeaderHeight + CGFloat(SoundMoment.allCases.count) * rowHeight
        return pageInset + 2 * playRowHeight + sections * perSection
    }

    /// Where the picker's list starts: the segmented control, the field and a gap above each.
    static var pickerListTop: CGFloat { pageInset + tabRowHeight + sectionGap + fieldHeight + sectionGap }

    /// What is left for the picker's list under the segmented control and the field, with no status line.
    static var pickerListHeight: CGFloat { SettingsLayout.full - pickerListTop }

    /// Room for the heading, groups, buttons, status line and foot of the editor.
    static func clipHeight(showsOverview: Bool) -> CGFloat {
        pageInset + titleHeight + sectionGap + (showsOverview ? overviewHeight : 0) + waveformHeight + readoutHeight
            + sectionGap + 2 * stripHeight + statusHeight + sectionGap + buttonRowHeight + pageFoot
    }
}

// MARK: - Environment

private struct SettingsModelKey: EnvironmentKey {
    static let defaultValue: SettingsModel? = nil
}

extension EnvironmentValues {
    /// Nil in the session list's tree; set by the controller (live) or the snapshot (demo).
    var settingsModel: SettingsModel? {
        get { self[SettingsModelKey.self] }
        set { self[SettingsModelKey.self] = newValue }
    }
}

// MARK: - Demo

extension SettingsModel {
    private final class DemoFiles {
        let directory: URL

        init() {
            // Foundation's temporary directory can bypass the runner's per-run cleanup on macOS.
            if let temporary = ProcessInfo.processInfo.environment["TMPDIR"], temporary.hasPrefix("/"),
               let directory = Self.makeDirectory(in: URL(fileURLWithPath: temporary, isDirectory: true)) {
                self.directory = directory
                return
            }
            guard let directory = Self.makeDirectory(in: FileManager.default.temporaryDirectory) else {
                preconditionFailure("Could not create a temporary directory for the settings demo")
            }
            self.directory = directory
        }

        private static func makeDirectory(in root: URL) -> URL? {
            let path = root.appendingPathComponent("bellhop-settings-demo-XXXXXX").path
            var template = Array(path.utf8CString)
            return template.withUnsafeMutableBufferPointer { buffer in
                guard let start = buffer.baseAddress, let created = mkdtemp(start) else { return nil }
                return URL(fileURLWithPath: String(cString: created), isDirectory: true)
            }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    private final class SilentPreview: SoundPreviewing {
        let checkResult: SoundCheckResult?

        init(checkResult: SoundCheckResult?) {
            self.checkResult = checkResult
        }

        func checkSound(_ slot: SoundSlot) -> SoundCheckResult? { checkResult }
        func preview(_ c: SoundChoice, as moment: SoundMoment) {}
        func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool { true }
        func stopPreview() {}
    }

    private final class DemoLibrary: SongLibrary {
        let id = "appleMusic"
        let title = "Apple Music"
        func access() async -> LibraryAccess { .ready(nil) }
        func perform(_ action: LibraryAction, text: String?) async {}
        func playlists() async throws -> [LibraryPlaylist] { [] }
        func songs(playlist: String?, cursor: String?) async throws -> LibraryPage { LibraryPage(songs: [], next: nil) }
    }

    /// Fixed data for snapshots: a throwaway folder (new on every call) of empty tone files, a throwaway settings
    /// file, a computed waveform. Nothing is read from this Mac and nothing is ever played.
    static func demo(route: SettingsRoute = .main, tab: PickerTab = .builtin,
                     phone: PhoneSettingsModel = PhoneSettingsModel(),
                     agents: AgentsSettingsModel = AgentsSettingsModel(),
                     agentsScroll: AgentsSnapshotScroll = AgentsSnapshotScroll(),
                     listAtEnd: Bool = false,
                     smart: SmartSettingsModel = SmartSettingsModel(),
                     appearance: IslandAppearance = IslandAppearance(),
                     removeSavedCopy: ((URL) throws -> Void)? = nil,
                     writeSettings: ((Data, URL) throws -> Void)? = nil,
                     soundCheckResult: SoundCheckResult? = nil,
                     liveHookAgents: @escaping () -> Set<AgentID> = { [] }) -> SettingsModel {
        let files = DemoFiles()
        let dir = files.directory
        let tones = demoTones(in: dir)
        let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil },
                                       removeSavedCopy: removeSavedCopy, writeSettings: { data, url in
            // A caller holding onto the demo store can still read and write its fixture.
            try withExtendedLifetime(files) {
                if let writeSettings { try writeSettings(data, url) }
                else { try data.write(to: url, options: .atomic) }
            }
        })
        let seeded = demoSettings()
        for clip in seeded.clips { try? Data().write(to: store.clipsDir.appendingPathComponent(clip.file)) }
        store.update { $0 = seeded }

        let model = SettingsModel(
            store: store, tones: tones, player: SilentPreview(checkResult: soundCheckResult),
            search: MusicPreviewSearch(fetch: { _ in throw PreviewError.offline }),
            libraries: [DemoLibrary()], previewsDir: dir.appendingPathComponent("previews"),
            phone: phone, agents: agents, smart: smart, appearance: appearance,
            liveHookAgents: liveHookAgents, effect: { _ in })
        model.isShown = true
        model.agentsScroll = agentsScroll
        model.listAtEnd = listAtEnd
        model.route = route
        model.tab = tab
        let slot = model.currentSlot
        switch tab {
        case .library(let id):
            model.libraryStates[id] = demoLibraryState()
            model.query = ""
        case .search:
            model.query = "blue in green"
            model.search = SearchState(phase: .done, term: "blue in green", results: demoResults())
        case .builtin, .files: break
        }
        if case .clip = route, let slot { model.draft = demoDraft(slot, dir: dir) }
        return model
    }

    private static func demoTones(in dir: URL) -> SoundLibrary {
        let fm = FileManager.default
        let files: [(key: String, title: String, names: [String])] = [
            ("system", "Classic", ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Ping", "Pop",
                                   "Purr", "Sosumi", "Submarine", "Tink"].map { "\($0).aiff" }),
            ("alert", "Alert tones", ["Classic/Bell.caf", "Classic/Chord.caf", "Modern/Circles.caf"]),
            ("ring", "Ringtones", ["Night Owl.m4r", "Presto.m4r"]),
        ]
        var roots: [ToneRoot] = []
        for f in files {
            let root = dir.appendingPathComponent("tones/\(f.key)", isDirectory: true)
            for name in f.names {
                let url = root.appendingPathComponent(name)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data().write(to: url)
            }
            roots.append(ToneRoot(key: f.key, title: f.title, url: root))
        }
        return SoundLibrary(roots: roots)
    }

    private static func demoSettings() -> SoundSettings {
        var s = SoundSettings()
        let created = Date(timeIntervalSince1970: 786_000_000)
        s.clips = [
            ClipMeta(id: "demo-preview", name: "Blue in Green (0:42)", file: "demo-preview.m4a", duration: 1.8,
                     created: created,
                     origin: ClipOrigin(kind: .preview, track: "Blue in Green", artist: "Miles Davis",
                                        store: "https://music.apple.com/us/album/blue-in-green/1")),
            ClipMeta(id: "demo-file", name: "doorbell (0:03)", file: "demo-file.m4a", duration: 1.2,
                     created: created, origin: ClipOrigin(kind: .file, name: "doorbell.wav")),
        ]
        s.set(.clip("demo-preview"), bucket: "codex", moment: .finished)
        s.set(.clip("demo-file"), bucket: "claude", moment: .attention)
        s.set(SoundChoice.none, bucket: "other", moment: .error)
        return s
    }

    private static func demoLibraryState() -> LibraryState {
        let songs = [
            ("Blue in Green", "Miles Davis", "Kind of Blue"), ("So What", "Miles Davis", "Kind of Blue"),
            ("Take Five", "The Dave Brubeck Quartet", "Time Out"), ("Naima", "John Coltrane", "Giant Steps"),
            ("My Favorite Things", "John Coltrane", "My Favorite Things"), ("Round Midnight", "Thelonious Monk", "Genius of Modern Music"),
            ("Autumn Leaves", "Cannonball Adderley", "Somethin' Else"), ("All Blues", "Miles Davis", "Kind of Blue"),
            ("Freddie Freeloader", "Miles Davis", "Kind of Blue"), ("Flamenco Sketches", "Miles Davis", "Kind of Blue"),
            ("Blue Train", "John Coltrane", "Blue Train"),
        ].enumerated().map { LibrarySong(id: "demo-\($0.offset)", title: $0.element.0, artist: $0.element.1,
                                         album: $0.element.2, durationMs: 240_000, isrc: nil) }
        let playlists = [("Late Night Jazz", 24), ("Focus", 112), ("Kind of Blue", 5), ("Piano", 38),
                         ("Quiet Mornings", 61), ("Recently Added", 200)]
            .enumerated().map { LibraryPlaylist(id: "p\($0.offset)", name: $0.element.0, count: $0.element.1) }
        return LibraryState(phase: .ready, playlists: playlists, songs: songs, noPreview: ["demo-5"])
    }

    private static func demoResults() -> [PreviewTrack] {
        let preview = URL(string: "https://audio-ssl.itunes.apple.com/demo.m4a")!
        return [("Blue in Green", "Miles Davis", "Kind of Blue"), ("Blue in Green (Take 1)", "Miles Davis", "Kind of Blue (Legacy)"),
                ("Blue in Green", "Bill Evans", "Portrait in Jazz"), ("Blue in Green", "Keith Jarrett", "Standards, Vol. 1")]
            .enumerated().map { PreviewTrack(id: 100 + $0.offset, title: $0.element.0, artist: $0.element.1,
                                             album: $0.element.2, durationMs: 337_000, previewURL: preview,
                                             storeURL: URL(string: "https://music.apple.com/us/album/demo/\($0.offset)")) }
    }

    private static func demoDraft(_ slot: SoundSlot, dir: URL) -> ClipDraft {
        let duration = 30.0
        let rate = Waveform.rate
        let peaks = (0..<Int(duration) * rate).map { i -> Float in
            let t = Float(i) / Float(rate)
            let swell = 0.55 + 0.35 * sin(t * 0.9)
            let grain = 0.5 + 0.5 * sin(t * 37)
            return min(1, max(0.04, swell * (0.55 + 0.45 * grain)))
        }
        var d = ClipDraft(
            slot: slot, source: dir.appendingPathComponent("demo-preview.m4a"), duration: duration,
            origin: ClipOrigin(kind: .preview, track: "Blue in Green", artist: "Miles Davis",
                               store: "https://music.apple.com/us/album/blue-in-green/1"),
            title: "Blue in Green, Miles Davis", saveName: "Blue in Green",
            spec: ClipSpec(start: 12.4, length: 1.8, fade: 0.08), disposable: false)
        d.waveform = Waveform(duration: duration, peaks: peaks)
        d.loadingWaveform = false
        return d
    }

    /// One demo state per menu snapshot: the menu's pages with fixed hook states.
    static func demo(_ state: SettingsMenuDemoState) -> SettingsModel {
        let model = demo(route: state.route, liveHookAgents: { state == .hooksReceiving ? [.codex] : [] })
        model.system = state.system
        model.confirmingHookOff = state.confirming
        model.confirmingApprovalOn = state.confirmingApproval
        if state.confirmsRestore, let target = model.system.restoreTarget {
            model.confirmingRestore = RestoreConfirmation(target: target)
        }
        return model
    }

    /// One demo state per settings snapshot: fixed data, nothing read from this Mac, nothing played.
    static func demo(_ state: SettingsDemoState) -> SettingsModel {
        let slot = SoundSlot(bucket: "codex", moment: .finished)
        let lib = "appleMusic"
        func picker(_ tab: PickerTab) -> SettingsModel { demo(route: .picker(slot), tab: tab) }
        func library(_ edit: (inout LibraryState) -> Void) -> SettingsModel {
            let m = picker(.library(lib))
            var s = m.libraryStates[lib] ?? LibraryState()
            edit(&s)
            m.libraryStates[lib] = s
            return m
        }
        switch state {
        case .main, .mainHover:
            return demo(route: .main)
        case .mainSoundCheck:
            let m = demo(route: .main,
                         soundCheckResult: SoundCheckResult(volume: 0.21, outcome: .submitted(usingFallback: false)))
            m.store.update { $0.enabled = false }
            m.store.lastSilentSound = SilentSound(moment: .finished, reason: .disabled)
            m.perform(.playSlot(slot))
            return m
        case .mainNotSaved:
            var diskFull = false
            let m = demo(route: .main, writeSettings: { data, url in
                if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            })
            diskFull = true
            m.store.update { $0.volume = 0.5 }
            m.store.lastSilentSound = SilentSound(moment: .finished, reason: .cooldown)
            return m
        case .mainZero:
            let m = demo(route: .main)
            m.store.update { $0.volume = 0 }
            return m
        case .mainEnd:
            return demo(route: .main, listAtEnd: true)
        case .pickerAntigravity:
            let m = demo(route: .picker(SoundSlot(bucket: "agy", moment: .attention)), tab: .builtin)
            m.highlight(.choose(.builtin("system/Bottle")))
            return m
        case .mainOff:
            let m = demo(route: .main)
            m.store.update {
                $0.enabled = false
                $0.set(.clip("gone"), bucket: "other", moment: .attention)
            }
            return m
        case .mainLong:
            let m = demo(route: .main)
            m.store.update {
                $0.clips.append(ClipMeta(
                    id: "long", name: "Everything in Its Right Place (Live in Berlin, Remastered) (1:02)", file: "long.m4a",
                    duration: 2.4, created: Date(timeIntervalSince1970: 786_000_000),
                    origin: ClipOrigin(kind: .preview, track: "Everything in Its Right Place",
                                       artist: "A Very Long Artist Name and Their Orchestra",
                                       store: "https://music.apple.com/us/album/x/1")))
                $0.set(.clip("long"), bucket: "claude", moment: .finished)
            }
            try? Data().write(to: m.store.clipsDir.appendingPathComponent("long.m4a"))
            return m
        case .builtin:
            let m = demo(route: .picker(SoundSlot(bucket: "other", moment: .finished)), tab: .builtin)
            m.highlight(.choose(.builtin("system/Bottle")))
            return m
        case .builtinNoMatch:
            let m = picker(.builtin)
            m.query = "zz"
            return m
        case .files:
            return picker(.files)
        case .filesEmpty:
            let m = picker(.files)
            m.store.update { $0 = SoundSettings() }
            return m
        case .filesDeleteConfirm, .filesDeleteFailure:
            let m = demo(route: .picker(slot), tab: .files,
                         removeSavedCopy: { _ in throw CocoaError(.fileWriteNoPermission) })
            let id = "demo-file"
            m.store.update {
                $0.set(.clip(id), bucket: slot.bucket, moment: slot.moment)
                $0.set(.clip(id), bucket: "other", moment: .error)
                $0.set(.clip(id), bucket: "legacy-agent", moment: .finished)
            }
            m.perform(.deleteClip(id))
            if state == .filesDeleteFailure { m.perform(.confirmClipDeletion(id)) }
            return m
        case .library:
            return picker(.library(lib))
        case .libraryPlaylists:
            return library { $0.showsPlaylists = true }
        case .libraryOpen:
            return library {
                $0.openPlaylist = $0.playlists.first
                $0.songs = Array($0.songs.prefix(5))
                $0.findingSong = "demo-1"
            }
        case .libraryLoading:
            return library { $0 = LibraryState(phase: .loading) }
        case .libraryBlocked:
            return library { $0 = LibraryState(phase: .blocked(MusicLibrary.deniedMessage, MusicLibrary.privacyAction)) }
        case .search:
            return picker(.search)
        case .searchIdle:
            let m = picker(.search)
            m.query = ""
            m.search = SearchState()
            return m
        case .searchNone:
            let m = picker(.search)
            m.query = "blue in grene"
            m.search = SearchState(phase: .done, term: "blue in grene", results: [])
            return m
        case .searchError:
            let m = picker(.search)
            m.search.downloading = 101
            m.notice = SettingsStatus(text: SettingsRows.message(for: PreviewError.offline), isError: true)
            return m
        case .searchFailed:
            let m = picker(.search)
            m.search = SearchState(phase: .failed, term: "blue in green")
            m.notice = SettingsStatus(text: SettingsRows.message(for: PreviewError.offline), isError: true)
            return m
        case .clip:
            let m = demo(route: .clip(slot))
            m.highlight(.clipControl(.start))
            return m
        case .clipLong:
            let m = demo(route: .clip(slot))
            if var d = m.draft {
                d.duration = 214
                d.viewportStart = 60
                d.spec = ClipSpec(start: 71.2, length: 3.0, fade: 0.25)
                d.origin = ClipOrigin(kind: .file, name: "field-recording-03.wav")
                d.title = "field-recording-03.wav"
                d.waveform = Waveform(duration: 214, peaks: (0..<214 * Waveform.rate).map { i in
                    let t = Float(i) / Float(Waveform.rate)
                    return min(1, max(0.04, (0.5 + 0.4 * sin(t * 0.21)) * (0.5 + 0.5 * abs(sin(t * 2.3)))))
                })
                m.draft = d
            }
            m.highlight(.clipControl(.fade))
            return m
        case .clipLoading:
            let m = demo(route: .clip(slot))
            m.draft?.waveform = nil
            m.draft?.loadingWaveform = true
            return m
        case .clipError:
            let m = demo(route: .clip(slot))
            m.draft?.error = .protected
            m.draft?.origin = ClipOrigin(kind: .file, name: "03 So What.m4p", track: "So What", artist: "Miles Davis")
            m.highlight(.back)
            return m
        case .clipNotice:
            let m = demo(route: .clip(slot))
            m.notice = SettingsStatus(text: ClipError.writeFailed.message, isError: true)
            m.highlight(.saveDraft)
            return m
        }
    }
}

/// The settings snapshots, one per state. The raw value is the file name after `settings-`.
enum SettingsDemoState: String, CaseIterable {
    case main, mainHover = "main-hover", mainOff = "main-off", mainLong = "main-long", mainEnd = "main-end"
    case mainZero = "main-zero", mainNotSaved = "main-not-saved"
    case mainSoundCheck = "main-sound-check"
    case builtin, pickerAntigravity = "picker-antigravity", builtinNoMatch = "builtin-nomatch"
    case files, filesEmpty = "files-empty"
    case filesDeleteConfirm = "files-delete-confirm", filesDeleteFailure = "files-delete-failure"
    case library, libraryPlaylists = "library-playlists", libraryOpen = "library-open"
    case libraryLoading = "library-loading", libraryBlocked = "library-blocked"
    case search, searchIdle = "search-idle", searchNone = "search-none", searchError = "search-error"
    case searchFailed = "search-failed"
    case clip, clipLong = "clip-long", clipLoading = "clip-loading", clipError = "clip-error"
    case clipNotice = "clip-notice"

    var fileName: String { "settings-\(rawValue)" }

    /// The control the pointer is over in the shot, if any.
    var hover: SettingsAction? {
        switch self {
        case .mainHover: .editSlot(SoundSlot(bucket: "codex", moment: .finished))
        case .mainSoundCheck: .playSlot(SoundSlot(bucket: "codex", moment: .finished))
        case .mainOff: .back
        case .builtin: .choose(.builtin("system/Bottle"))
        case .files: .choose(.clip("demo-preview"))
        case .library: .librarySong("demo-2")
        case .libraryPlaylists: .libraryPlaylist("p0")
        case .clipLong: .saveDraft
        default: nil
        }
    }
}

/// The menu's snapshots, one per state. The raw value is the file name after `settings-`.
enum SettingsMenuDemoState: String, CaseIterable {
    private static let demoPrevious = RestoreTarget(version: "0.3.0", build: "3", id: UUID())
    // The restore verifier accepts up to 32 build digits.
    private static let demoLongPrevious = RestoreTarget(version: Snapshot.longUpdateOffer.version, build: String(repeating: "8", count: 32), id: UUID())

    case root, rootHover = "root-hover", rootHooksProblem = "root-hooks-problem", rootUsageAttention = "root-usage-attention"
    case hooks, hooksProblem = "hooks-problem", hooksConfirm = "hooks-confirm"
    case hooksChecking = "hooks-checking", hooksRunning = "hooks-running", hooksNone = "hooks-none"
    case hooksUpdate = "hooks-update", hooksReceiving = "hooks-receiving", hooksAntigravity = "hooks-antigravity"
    case hooksApprovalAsking = "hooks-approval-asking", hooksApprovalOn = "hooks-approval-on",
         hooksApprovalClaude = "hooks-approval-claude", hooksApprovalRunning = "hooks-approval-running",
         hooksApprovalFailed = "hooks-approval-failed", hooksApprovalUntrusted = "hooks-approval-untrusted",
         hooksApprovalTrustUnknown = "hooks-approval-trust-unknown", hooksApprovalReload = "hooks-approval-reload",
         hooksOverflow = "hooks-overflow", hooksAntigravityApproval = "hooks-antigravity-approval"
    case general, generalMissingGitHubCLI = "general-without-github-cli"
    case usageOff = "usage-and-costs-off", usageClaudeError = "usage-and-costs-claude-error",
         usageChecking = "usage-and-costs-checking", usageThreeProviders = "usage-and-costs-three-providers",
         usageAgyOff = "usage-and-costs-agy-off", usageAgyError = "usage-and-costs-agy-error"
    case usageProviderDetailsOn = "usage-and-costs-provider-details-on",
         usageProviderDetailsRevokeFailed = "usage-and-costs-provider-details-revoke-failed"
    case generalLoginError = "general-login-error", generalHotKeyInUse = "general-hotkey-in-use", about
    case aboutSource = "about-source", aboutUpdateAvailable = "about-update-available",
         aboutUpdateDownloading = "about-update-downloading", aboutUpdateInstalling = "about-update-installing",
         aboutUpdateFailed = "about-update-failed", aboutUpdateHover = "about-update-hover",
         aboutUpdateLong = "about-update-long"
    case aboutRestore = "about-restore", aboutRestoreConfirm = "about-restore-confirm",
         aboutRestoreConfirmLong = "about-restore-confirm-long", aboutRestoring = "about-restoring",
         aboutRestoreFailed = "about-restore-failed"
    case waitingShortcut = "waiting-shortcut", waitingShortcutUnavailable = "waiting-shortcut-unavailable"

    var fileName: String { "settings-\(rawValue)" }
    var confirmsRestore: Bool { self == .aboutRestoreConfirm || self == .aboutRestoreConfirmLong }

    var route: SettingsRoute {
        switch self {
        case .root, .rootHover, .rootHooksProblem, .rootUsageAttention: .root
        case .hooks, .hooksProblem, .hooksConfirm, .hooksChecking, .hooksRunning, .hooksNone, .hooksUpdate,
             .hooksReceiving, .hooksAntigravity, .hooksApprovalAsking, .hooksApprovalOn, .hooksApprovalClaude,
             .hooksApprovalRunning, .hooksApprovalFailed, .hooksApprovalUntrusted, .hooksOverflow,
             .hooksApprovalTrustUnknown, .hooksApprovalReload, .hooksAntigravityApproval: .hooks
        case .general, .generalMissingGitHubCLI, .generalLoginError, .generalHotKeyInUse: .general
        case .usageOff, .usageClaudeError, .usageChecking, .usageThreeProviders, .usageAgyOff, .usageAgyError,
             .usageProviderDetailsOn, .usageProviderDetailsRevokeFailed: .usageAndCosts
        case .waitingShortcut, .waitingShortcutUnavailable: .waitingShortcut
        case .about, .aboutSource, .aboutUpdateAvailable, .aboutUpdateDownloading, .aboutUpdateInstalling,
             .aboutUpdateFailed, .aboutUpdateHover, .aboutUpdateLong, .aboutRestore, .aboutRestoreConfirm,
             .aboutRestoreConfirmLong, .aboutRestoring, .aboutRestoreFailed: .about
        }
    }

    var system: SystemSettingsState {
        switch self {
        case .rootHooksProblem, .hooksProblem: .codexUntrusted
        case .hooksChecking: .checking
        case .hooksRunning: .running
        case .hooksNone: .nothingInstalled
        case .hooksUpdate: .outdated
        case .hooksAntigravity: .allInstalled
        case .hooksApprovalOn: .approval(on: [.claude, .codex])
        case .hooksOverflow: .approval(on: [.codex])
        case .hooksAntigravityApproval: .approval(base: .allInstalled, on: [.claude, .codex])
        case .hooksApprovalClaude: .approval(on: [.claude])
        case .hooksApprovalAsking: .healthy
        case .hooksApprovalRunning: .approval(on: [.claude], running: [.claude])
        case .hooksApprovalFailed: .approval(failed: [.claude])
        case .hooksApprovalUntrusted: .approval(base: .codexUntrusted, on: [.codex], untrusted: [.codex])
        case .hooksApprovalTrustUnknown:
            {
                var s = SystemSettingsState.approval(base: .nothingInstalled, on: [.claude, .codex])
                s.hooks[.codex] = HookState(condition: .trustUnknown)
                return s
            }()
        case .hooksApprovalReload:
            {
                var s = SystemSettingsState.approval(on: [.codex])
                s.hooks[.codex] = HookState(condition: .needsReload)
                return s
            }()
        case .general:
            { var s = SystemSettingsState.healthy; s.openAtLogin = true; s.showExternalSignals = true; return s }()
        case .generalMissingGitHubCLI:
            { var s = SystemSettingsState.healthy; s.githubCLIFound = false; return s }()
        case .usageOff:
            { var s = SystemSettingsState.healthy; s.openAtLogin = true; s.claudeUsage = .absent
              s.showCodexUsage = false; return s }()
        case .usageChecking:
            { var s = SystemSettingsState.healthy; s.openAtLogin = true; return s }()
        case .generalHotKeyInUse:
            { var s = SystemSettingsState.healthy; s.openAtLogin = true
              s.shortcuts.openIslandAvailable = false; return s }()
        case .waitingShortcutUnavailable:
            { var s = SystemSettingsState.healthy; s.shortcuts.unavailable = .controlOptionShiftJ; return s }()
        case .generalLoginError:
            { var s = SystemSettingsState.healthy; s.openAtLogin = false
              s.loginError = "Couldn’t add Bellhop to Login Items"; return s }()
        case .usageThreeProviders:
            { var s = SystemSettingsState.allInstalled; s.openAtLogin = true; s.claudeUsage = .installed
              s.agyUsage = .installed; s.showClaudeCost = true; s.showExternalSignals = true; return s }()
        case .usageProviderDetailsOn:
            { var s = Self.usageThreeProviders.system; s.showProviderDetails = true
              s.refreshUsageWhileIdle = true; return s }()
        case .usageProviderDetailsRevokeFailed:
            { var s = Self.usageProviderDetailsOn.system; s.providerDetailsError = SystemRows.providerDetailsRevokeError; return s }()
        case .usageAgyOff:
            { var s = SystemSettingsState.allInstalled; s.openAtLogin = true; s.claudeUsage = .installed
              s.agyUsage = .absent; return s }()
        case .usageAgyError:
            { var s = SystemSettingsState.allInstalled; s.openAtLogin = true; s.claudeUsage = .installed
              s.agyUsage = .custom
              s.agyUsageError = SystemRows.agyUsageError(status: .custom, installing: true); return s }()
        case .rootUsageAttention, .usageClaudeError:
            { var s = SystemSettingsState.healthy; s.openAtLogin = true; s.claudeUsage = .custom
              s.claudeUsageError = SystemRows.claudeUsageError(status: .custom, installing: true); return s }()
        case .root, .rootHover, .hooks, .hooksConfirm, .hooksReceiving, .waitingShortcut, .aboutSource: .healthy
        case .about: .release(.idle)
        case .aboutUpdateAvailable, .aboutUpdateHover: .release(.available(Snapshot.updateOffer))
        case .aboutUpdateDownloading: .release(.downloading("0.3.1", fraction: 0.42))
        case .aboutUpdateInstalling: .release(.installing("0.3.1"))
        case .aboutUpdateFailed: .release(.failed(.unreachable))
        case .aboutUpdateLong: .release(.available(Snapshot.longUpdateOffer), version: "10.10.9", build: "1009")
        case .aboutRestore: .release(.available(UpdateOffer(version: "0.3.4")), version: "0.3.3", build: "6",
                                   recovery: .available(Self.demoPrevious))
        case .aboutRestoreConfirm: .release(.idle, version: "0.3.3", build: "6", recovery: .available(Self.demoPrevious))
        case .aboutRestoreConfirmLong: .release(.idle, version: Self.demoLongPrevious.version, build: String(repeating: "9", count: 32),
                                                recovery: .available(Self.demoLongPrevious))
        case .aboutRestoring: .release(.idle, version: "0.3.3", build: "6", recovery: .restoring(Self.demoPrevious))
        case .aboutRestoreFailed: .release(.idle, version: "0.3.3", build: "6", recovery: .failed)
        }
    }

    /// The Hooks question open in the shot.
    var confirming: AgentID? { self == .hooksConfirm || self == .hooksOverflow ? .claude : nil }

    /// The Allow and Deny question open in the shot.
    var confirmingApproval: AgentID? { self == .hooksApprovalAsking ? .claude : nil }

    /// The control the pointer is over in the shot, if any.
    var hover: SettingsAction? {
        switch self {
        case .rootHover: .openPage(.hooks)
        case .rootUsageAttention: .openPage(.usageAndCosts)
        case .general, .generalMissingGitHubCLI, .generalLoginError, .generalHotKeyInUse: .toggleHoverOpen
        case .about: .openRepository
        case .aboutUpdateHover: .update(.install(Snapshot.updateOffer))
        default: nil
        }
    }
}

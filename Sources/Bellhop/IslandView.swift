import CoreText
import SwiftUI

enum IslandMode: Equatable { case collapsed, peek, expanded }

/// What the root view reports to the window controller whenever the island's target frame changes.
struct IslandReport: Equatable {
    var size: CGSize
    var mode: IslandMode
}

struct JumpRecovery {
    let sessionID: String
    let issue: JumpIssue
    var isRecent = false

    var message: String {
        isRecent && issue == .codexCommandMissing ? "Install the Codex CLI, then try again." : issue.message
    }

    func canRetry(store: SessionStore, history: HistoryStore) -> Bool {
        store.sessions[sessionID] != nil || (isRecent && history.entries.contains { $0.id == sessionID })
    }

    /// Retrying changes nothing for these: the id or the path stays bad.
    private var retryCannotHelp: Bool {
        issue == .invalidSessionID || issue == .unsafePath
    }

    func buttons(canRetry: Bool) -> [(label: String, target: IslandTarget)] {
        var buttons: [(String, IslandTarget)] = []
        if canRetry {
            if isRecent {
                if !retryCannotHelp { buttons.append(("Try Again", .retryJump)) }
            } else {
                // Not for `codexNoTerminal`: that run has no terminal and an origin Bellhop cannot place, so it
                // may still be going under another tool and a resume would start a second one on its thread.
                // Retry helps only when the originator had not been read yet.
                if issue == .codexTerminalClosed { buttons.append(("Resume in Terminal", .resumeClosedSession)) }
                // A missing codex command needs an install, so it does not retry either.
                if issue != .codexCommandMissing, !retryCannotHelp { buttons.append(("Retry jump", .retryJump)) }
            }
        }
        if issue == .automationDenied { buttons.append(("Open Automation Settings", .automationSettings)) }
        return buttons
    }
}

struct IslandScrollRequest: Equatable {
    let target: IslandTarget
    var detailsHeight: CGFloat? = nil
    var alignAtTop = false
    let id = UUID()
}

struct UsagePageScroll: Equatable {
    let direction: Int
    let id = UUID()
}

@Observable
final class IslandUI {
    let appearance: IslandAppearance

    init(appearance: IslandAppearance = IslandAppearance()) {
        self.appearance = appearance
    }

    var mode: IslandMode = .collapsed
    var privacy: IslandPrivacy = .details
    var countsOnlyWaiting: Set<String> = []
    var navigation = IslandNavigation()
    var destination: IslandDestination { navigation.destination }
    var visibleNotices: StatusNotices {
        var visible = notices
        if destination == .signals { visible.clear(.appUpdate) }
        return visible
    }
    var navigationFocus: IslandFocusRequest?
    var usagePage: (@MainActor (TaskUsage, Date, IslandDestination) -> AnyView)?
    var usageCostDetailsExpanded = false
    var usageMonitoring: MacUsageMonitoring?
    var usageConcernFixture: MacUsageConcern?
    var usageStorageExpanded = false
    var usageStorageSort: StorageSort = .size
    var usageSubfolderLimit = StorageWatchContent.subfolderBatchSize
    var usageStorageConcern: MacUsageConcern?
    var usageStorageEvidence: StorageTarget?
    var usageResourceDetailsExpanded = false
    var usageStorageChooser: UUID?

    @MainActor func usageConcern(now: Date) -> MacUsageConcern? {
        usageConcernFixture ?? usageMonitoring?.concern(now: now)
    }
    var usagePageScroll: UsagePageScroll?
    var hovering = false
    var hovered: IslandTarget?
    /// A keyboard highlight stays in place until the pointer moves.
    @ObservationIgnored var keyHighlighted = false
    /// The controller currently accepts plain digit jumps in the live list.
    var showsJumpHints = false
    var peekSubject: PeekSubject?
    var peekID: String? {
        get { peekSubject?.sessionID }
        set { peekSubject = newValue.map(PeekSubject.session) }
    }
    var permissionNotification: LocalRequest?
    var permissionReview: LocalRequest?
    /// The list enters at full size when it takes over a visible permission card.
    var returningFromPermissionReview = false
    /// External signals whose inline detail is currently expanded.
    var expandedExternalDetails: Set<SignalReceipt> = []
    var unavailableSignalDestination: IslandTarget?
    var signalsExpanded = false
    let returnBrief = ReturnBrief()
    var onInvalidBriefInspection: (() -> Void)?
    var briefInspectionShowing: Bool {
        destination == .glance && returnBrief.inspection != nil && approval.open == nil && approval.waiting.isEmpty && permissionReview == nil
    }
    /// Generation of the current peek, used to restart its countdown on replacement.
    var peekGeneration = 0
    /// When the alert that opened the current peek series began; `PeekPolicy` counts alerts from it.
    var peekSince: Date?
    /// The history list is shown (`.historyToggle`). Hidden by default, and again whenever the island closes.
    var historyOpen = false
    /// The history list shown past its default length (`.showMore`).
    var historyExpanded = false
    var finderOpen: Bool {
        get { destination == .finder }
        set { setPreviewDestination(.finder, visible: newValue) }
    }
    /// The live-filter result initially highlighted by this query.
    var finderInitialSelection: IslandTarget?
    var questionSelection = QuestionFocusSelection()
    var questionRecovery: QuestionFocusRecovery?
    var questionJumpInProgress: QuestionIndex.Entry.ID?
    var questionPageScroll: QuestionFocusPageScroll?
    var availableQuestionWidth: CGFloat = .infinity
    var finderNeedsSelection = false
    var finderLastResult: IslandBack?
    @ObservationIgnored var resolveFinderSelection: ((String) -> IslandTarget?)?
    var finderQuery = "" {
        didSet {
            if oldValue != finderQuery {
                hovered = nil
                scrollRequest = nil
                finderLastResult = nil
                finderNeedsSelection = false
                finderInitialSelection = resolveFinderSelection?(finderQuery)
            }
        }
    }
    var scrollRequest: IslandScrollRequest?
    var sessionDetails: [String: SessionDetailLayout] = [:]

    func measuredSessionDetails(in sessions: [AgentSession], now: Date) -> [String: SessionDetailLayout] {
        // The current disclosure heights are part of the row geometry held under the pointer.
        guard frozen == nil, !sessionDetails.isEmpty else { return sessionDetails }
        let leadingQuestion = Metrics.leadingQuestion(sessions)
        var measured = sessionDetails
        for session in sessions where measured[session.id] != nil {
            measured[session.id] = SessionDetailLayout(session: session, now: now, leadingQuestion: leadingQuestion)
        }
        return measured
    }

    func applySessionDetails(_ measured: [String: SessionDetailLayout]) {
        guard frozen == nil, sessionDetails.keys == measured.keys, sessionDetails != measured else { return }
        sessionDetails = measured
        if case .sessionDetails(let id) = scrollRequest?.target, let layout = measured[id] {
            scrollRequest?.detailsHeight = layout.height
        }
    }

    var agentTree = AgentTreeDisclosure()
    @ObservationIgnored var agentTreeParents: [String: [String: String]] = [:]
    /// The settings view replaces the session list. The mode stays `.expanded`.
    var settingsOpen: Bool {
        get { destination == .settings }
        set { setPreviewDestination(.settings, visible: newValue) }
    }
    /// The settings state. Nil until the first gear press; the mount reads it from here.
    var settingsModel: SettingsModel?
    var availableSettingsHeight: CGFloat = .infinity

    var surfaceAppearance: AppearancePreferences {
        if settingsOpen, let settingsModel, settingsModel.route == .appearance {
            return settingsModel.appearancePreview
        }
        return appearance.preferences
    }

    func settingsPageHeight(_ model: SettingsModel?) -> CGFloat {
        let recovery = jumpRecovery == nil ? 0 : Metrics.jumpRecoveryHeight
        return SettingsLayout.visibleHeight(for: model?.route, preferred: model?.pageHeight ?? SettingsLayout.root,
                                            available: max(0, availableSettingsHeight - recovery))
    }
    var taskUsage: TaskUsage?
    var newTaskOpen: Bool {
        get { destination == .newTask }
        set { setPreviewDestination(.newTask, visible: newValue) }
    }
    var newTaskModel: NewTaskModel?
    var jumpRecovery: JumpRecovery?
    /// What Bellhop itself needs to say (an update to finish, a socket that failed). Never sessions.
    var notices = StatusNotices()
    var editorOpen: Bool { destination != .glance }
    var notch = CGSize(width: 200, height: 32)
    var hasNotch = true
    var cameraHousing: CGSize { hasNotch ? notch : .zero }
    /// The first-run guide the empty list shows, or nil for the ordinary empty line. The controller is its only writer.
    var setup: SetupGuide?
    var setupAgents = SetupGuide.roster()
    /// The window is hidden: every animation stops.
    var occluded = false {
        didSet { if occluded != oldValue { onOcclusionChanged?() } }
    }
    @ObservationIgnored var onOcclusionChanged: (() -> Void)?
    /// Row order frozen while the pointer is inside an open island (nil: sorted live).
    var frozen: FrozenOrder?
    /// The approval card and its stubs. The controller is the only writer.
    var approval = ApprovalDisplay()

    /// A live card moves its session up, so rows are drawn, numbered, frozen and stepped through in this order.
    func ordered(_ store: SessionStore) -> [AgentSession] { store.ordered(localWaiting: approval.waiting) }

    /// Hit-testing inputs. Not observed: they change on every layout pass.
    @ObservationIgnored var targets: [TargetFrame] = [] {
        didSet { if oldValue != targets { onTargetsChanged?() } }
    }
    /// Rows or controls moved or changed. The controller re-reads the pointer so the highlight follows.
    @ObservationIgnored var onTargetsChanged: (() -> Void)?
    @ObservationIgnored var scrollRegions: [ScrollRegion: CGRect] = [:]
    @ObservationIgnored var listRegion: CGRect? {
        get {
            if settingsOpen || finderOpen || destination.isUsageDetail {
                return scrollRegions[.subMode] ?? scrollRegions[.sessions]
            }
            return scrollRegions[.sessions] ?? scrollRegions[.subMode]
        }
        set {
            if let rect = newValue {
                scrollRegions[.sessions] = rect
                scrollRegions[.subMode] = rect
            } else {
                scrollRegions.removeValue(forKey: .sessions)
                scrollRegions.removeValue(forKey: .subMode)
            }
        }
    }
    /// Frames of the text field and drag strips, whose mouse-downs go to AppKit.
    @ObservationIgnored var nativeRegions: [NativeRegion] = []
    @ObservationIgnored var onFrame: ((CGSize, IslandMode) -> Void)?
    /// Where VoiceOver's cursor went on the card: whether it is on the card now, and whether the
    /// user moved it there (not Bellhop's own move).
    @ObservationIgnored var onApprovalVoiceOver: ((_ onCard: Bool, _ byUser: Bool) -> Void)?

    private func setPreviewDestination(_ page: IslandDestination, visible: Bool) {
        if visible { navigation = IslandNavigation(destination: page) }
        else { navigation.back(from: page) }
    }

    func toggleExternalNoticeDetail(_ receipt: SignalReceipt) {
        if unavailableSignalDestination?.isSameRow(as: receipt.toggle) == true {
            unavailableSignalDestination = nil
        }
        if expandedExternalDetails.remove(receipt) == nil {
            expandedExternalDetails.insert(receipt)
        }
    }
}

private struct SnapshotKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Set by Snapshot: ImageRenderer can't draw ScrollView, AppKit views or run onAppear.
    var bellhopSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

private struct SnapshotContrastKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Set by Snapshot to draw Increase Contrast: the system's own value is read-only, so a render
    /// cannot ask for it.
    var bellhopSnapshotContrast: Bool {
        get { self[SnapshotContrastKey.self] }
        set { self[SnapshotContrastKey.self] = newValue }
    }

    /// Increase Contrast is on, in the system or in a snapshot.
    var contrastIncreased: Bool { colorSchemeContrast == .increased || bellhopSnapshotContrast }
}

extension Attention {
    var restartDetailsNotice: String? {
        detailsUnavailableAfterRestart ? "Details unavailable after restart. Jump to Codex." : nil
    }

    /// Whether the row carries a third line of its own.
    var hasAction: Bool {
        restartDetailsNotice != nil || (kind == .question ? !options.isEmpty : !(detail ?? "").isEmpty)
    }
}

struct SessionGroup: Identifiable {
    let title: String
    let sessions: [AgentSession]
    var id: String { title }
}

/// Each row's section, slot, height, meta placement and agent tree height when the pointer entered
/// the open island. While it holds, existing hit targets stay put as phases change; new sessions
/// append and removed ones vanish. The placement is frozen with the height because the height
/// includes the meta line: a row that drew its meta somewhere else than its frozen height assumed
/// would clip or gap. The tree under a row is frozen too, so a subagent starting or ending above
/// the pointer does not push the rows below it.
struct FrozenOrder: Equatable {
    var sections: [String: String] = [:]
    var slots: [String: Int] = [:]
    var heights: [String: CGFloat] = [:]
    var placements: [String: RowText.MetaPlacement] = [:]
    var sessionFits: [String: SessionRowLayout.Fit] = [:]
    let leadingQuestionID: QuestionIndex.Entry.ID?
    var leadingQuestionSessionID: String? { leadingQuestionID?.sessionID }
    let detail: AppearancePreferences.Detail
    var treeHeights: [String: CGFloat] = [:]
    /// The agent rows each tree drew, so an agent started under the freeze takes no row's slot.
    var treeRows: [String: Set<String>] = [:]

    init(_ groups: [SessionGroup], agentTree: AgentTreeDisclosure = .init(),
         detail: AppearancePreferences.Detail = .standard, now: Date = .now, localWaiting: Set<String> = []) {
        self.detail = detail
        let sessions = groups.flatMap(\.sessions)
        leadingQuestionID = Metrics.leadingQuestion(sessions)?.id
        let labels = RowLabels(sessions)
        let readouts = Dictionary(uniqueKeysWithValues:
            SessionReadout.make(sessions, now: now, home: NSHomeDirectory()).map { ($0.id, $0) })
        var slot = 0
        for g in groups {
            for s in g.sessions {
                sections[s.id] = g.title
                heights[s.id] = Metrics.rowHeight(s, labels: labels)
                sessionFits[s.id] = SessionRowLayout(
                    s, readout: readouts[s.id], detail: detail,
                    section: RowText.captionSection(g, localWaiting: localWaiting),
                    promotesQuestion: s.id == leadingQuestionSessionID,
                    pendingWorkerReview: RowText.isPendingWorkerReview(s, localWaiting: localWaiting)).fit
                placements[s.id] = RowMeasure.plan(s, labels: labels, peek: false).placement
                let tree = AgentTreeLayout(session: s, disclosure: agentTree)
                treeHeights[s.id] = tree.height
                treeRows[s.id] = Set(tree.rows.map(\.id))
                slots[s.id] = slot
                slot += 1
            }
        }
    }
}

struct GlanceRows {
    let groups: [SessionGroup]
    let readouts: [String: SessionReadout]
    let layouts: [String: SessionRowLayout]
    let leadingQuestion: QuestionIndex.Entry?

    init(_ sessions: [AgentSession], detail: AppearancePreferences.Detail, frozen: FrozenOrder?, now: Date,
         sessionDetails: [String: SessionDetailLayout] = [:], localWaiting: Set<String> = []) {
        groups = Metrics.groups(sessions, frozen: frozen)
        leadingQuestion = Metrics.leadingQuestion(sessions, frozen: frozen)
        let measured = SessionReadout.make(sessions, now: now, home: NSHomeDirectory())
        let readouts = Dictionary(uniqueKeysWithValues: measured.map { ($0.id, $0) })
        self.readouts = readouts
        let leadingID = leadingQuestion?.sessionID
        layouts = Dictionary(uniqueKeysWithValues: groups.flatMap { group in
            let section = RowText.captionSection(group, localWaiting: localWaiting)
            return group.sessions.compactMap { session -> (String, SessionRowLayout)? in
                guard let readout = readouts[session.id] else { return nil }
                return (session.id, SessionRowLayout(
                    session, readout: readout, detail: detail, section: section, frozen: frozen,
                    promotesQuestion: leadingID == session.id, detailsOpen: sessionDetails[session.id] != nil,
                    pendingWorkerReview: RowText.isPendingWorkerReview(session, localWaiting: localWaiting)))
            }
        })
    }

    static func liveDate(for tick: Date, wallClock: Date = .now) -> Date {
        max(tick, wallClock)
    }
}

/// Sizes live in one place so the view and the mouse hit-testing always agree.
enum Metrics {
    static let wing: CGFloat = 44
    static let expandedWidth: CGFloat = 560
    static let peekWidth: CGFloat = 480
    static let decisionPeekRow: CGFloat = 78
    static let footer: CGFloat = 18
    static let maxList: CGFloat = 640
    static let jumpRecoveryHeight: CGFloat = 56
    /// One status notice row: a title, a detail line and its button.
    static let statusNoticeHeight: CGFloat = 48
    static func noticesHeight(_ ui: IslandUI) -> CGFloat { CGFloat(ui.visibleNotices.count) * statusNoticeHeight }
    static let finderHeight: CGFloat = 366
    static let usagePageHeight: CGFloat = 366

    struct GlanceLayout {
        let pinnedHeight: CGFloat
        let listLimit: CGFloat
        let usageHeight: CGFloat
        let footerHeight: CGFloat
        let briefCostHeight: CGFloat
    }

    static func glanceLayout(_ ui: IslandUI, now: Date, minimumBriefHeightForCost: CGFloat? = nil) -> GlanceLayout {
        let recovery = ui.jumpRecovery == nil ? 0 : jumpRecoveryHeight
        let pinned = recovery + noticesHeight(ui) + approvalHeight(ui)
        let room = max(0, ui.availableSettingsHeight - pinned)
        let footerHeight = min(footer, room)
        let contentRoom = room - footerHeight
        let measuredUsage = ui.taskUsage.map {
            UsageStrip.height(lines: $0.stripLines(now: now).count, opensUsage: ui.usagePage != nil)
        } ?? 0
        let usage = measuredUsage <= contentRoom ? measuredUsage : 0
        let listRoom = min(max(0, maxList - pinned), contentRoom - usage)
        let cost = if let minimumBriefHeightForCost, listRoom >= minimumBriefHeightForCost + ReturnBriefPresentation.costHeight {
            ReturnBriefPresentation.costHeight
        } else {
            CGFloat.zero
        }
        return GlanceLayout(pinnedHeight: pinned + cost, listLimit: listRoom - cost,
                            usageHeight: usage, footerHeight: footerHeight, briefCostHeight: cost)
    }

    static func detailHeight(_ preferred: CGFloat, _ ui: IslandUI) -> CGFloat {
        let recovery = ui.jumpRecovery == nil ? 0 : jumpRecoveryHeight
        return max(0, min(preferred, ui.availableSettingsHeight - recovery - footer))
    }

    static func usageDetailHeight(_ ui: IslandUI, now: Date) -> CGFloat {
        if ui.destination == .macResources {
            let expanded = ui.usageStorageExpanded || ui.usageResourceDetailsExpanded
            return detailHeight(expanded ? usagePageHeight : 250, ui)
        }
        guard !ui.usageCostDetailsExpanded, let usage = ui.taskUsage else { return detailHeight(usagePageHeight, ui) }
        let providers = UsageSource.allCases.filter { usage.providerDetail(for: $0, now: now).enablement != .off }
        let preferred: CGFloat
        switch providers.count {
        case 0: preferred = usage.showClaudeCost ? 190 : 100
        case 1 where !usage.showClaudeCost: preferred = 140
        case 2 where !usage.showClaudeCost: preferred = 200
        case 3 where !usage.showClaudeCost: preferred = 270
        default: preferred = usagePageHeight
        }
        return detailHeight(preferred, ui)
    }

    static let rowBase: CGFloat = 58
    /// A needs-you row with option hints or a command line.
    static let rowAttention: CGFloat = 80
    /// The child line: 16 pt plus a 4 pt gap.
    static let childLine: CGFloat = 20
    static let sectionHeader: CGFloat = 26
    static let sectionGap: CGFloat = 6
    static let historyRow: CGFloat = 30
    static let noticeRow: CGFloat = 32
    static let hooksRow: CGFloat = 28
    static let listPadTop: CGFloat = 4
    static let listPadBottom: CGFloat = 6
    static let historyLimit = 5
    /// Width of the mark column plus its gap, and the text inset it gives: 10 + 32 + 12.
    static let markColumn: CGFloat = 32
    static let textInset: CGFloat = 54

    /// The island's drop shadow, and the margins that keep it inside the panel.
    static let shadowRadius: CGFloat = 22
    static let shadowY: CGFloat = 10
    static let shadowSide: CGFloat = 40
    static let shadowBelow: CGFloat = 56

    static func mode(_ ui: IslandUI, _ sessions: [AgentSession],
                     externalNotices: [StoredExternalNotice] = []) -> IslandMode {
        if ui.privacy.masksDetails { return ui.mode == .expanded ? .expanded : .collapsed }
        return effectiveMode(ui.mode, peekSubject: ui.peekSubject, sessions, externalNotices: externalNotices)
    }

    /// The mode that will actually be on screen if `mode` is set: a peek whose session is gone is collapsed.
    static func effectiveMode(_ mode: IslandMode, peekID: String?, _ sessions: [AgentSession]) -> IslandMode {
        effectiveMode(mode, peekSubject: peekID.map(PeekSubject.session), sessions)
    }

    static func effectiveMode(_ mode: IslandMode, peekSubject: PeekSubject?, _ sessions: [AgentSession],
                              externalNotices: [StoredExternalNotice] = []) -> IslandMode {
        guard mode == .peek else { return mode }
        switch peekSubject {
        case .session(let id):
            return sessions.contains(where: { $0.id == id }) ? .peek : .collapsed
        case .external(let key):
            return externalNotices.contains(where: { $0.source == key.source && $0.id == key.id }) ? .peek : .collapsed
        case nil:
            return .collapsed
        }
    }

    static func ear(_ m: IslandMode) -> CGFloat { m == .collapsed ? Motion.earCollapsed : Motion.earOpen }
    static func bottomRadius(_ m: IslandMode) -> CGFloat { m == .collapsed ? Motion.radiusCollapsed : Motion.radiusOpen }

    static func hasChildren(_ s: AgentSession) -> Bool {
        !s.shells.isEmpty || (s.agent == "claude" && s.subagents.contains { !$0.holds })
    }

    /// 58 pt, 80 with an action line, or 78 with a child line. The action line has priority.
    /// The peek never shows a child line.
    static func rowHeight(_ s: AgentSession, peek: Bool = false, labels: RowLabels? = nil,
                          frozen: FrozenOrder? = nil) -> CGFloat {
        if !peek, let height = frozen?.heights[s.id] { return height }
        let extra = labels.map { RowMeasure.plan(s, labels: $0, peek: peek).placement == .below } == true ? metaLine : 0
        // A failure shown over a worker's open request is peeked as the plain row, with no action line.
        let plainPeek = peek && s.isFailedBehindWorkerPermission
        if !plainPeek, s.phase == .attention, let a = s.attention, a.hasAction { return rowAttention + extra }
        return (!peek && hasChildren(s) ? rowBase + childLine : rowBase) + extra
    }

    /// Where a row draws its meta: the frozen placement while the row's height is frozen (the
    /// peek is never frozen), else the live plan's.
    static func metaPlacement(_ s: AgentSession, peek: Bool, labels: RowLabels, frozen: FrozenOrder?) -> RowText.MetaPlacement {
        if !peek, frozen?.heights[s.id] != nil, let placement = frozen?.placements[s.id] { return placement }
        return RowMeasure.plan(s, labels: labels, peek: peek).placement
    }

    /// The meta on its own line under a title that has no room beside it.
    static let metaLine: CGFloat = 14
    /// The width a row's title column has: the row less the list inset, the row inset, the mark
    /// and, in the list, the state column.
    static let textColumn: CGFloat = expandedWidth - 2 * 10 - 2 * 10 - markColumn - 12 - 64 - 12
    static let peekTextColumn: CGFloat = peekWidth - 2 * 10 - 2 * 10 - markColumn - 12
    /// A Recent row's title and meta share the width the mark leaves.
    static let historyColumn: CGFloat = expandedWidth - 2 * 10 - 2 * 10 - markColumn - 12 - 8

    static let sectionOrder = ["Needs you", "Your turn", "Working"]

    static func leadingQuestion(_ sessions: [AgentSession], frozen: FrozenOrder? = nil) -> QuestionIndex.Entry? {
        let owners = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return QuestionIndex(sessions: sessions).entries.first { question in
            if let frozen, question.id != frozen.leadingQuestionID { return false }
            guard let session = owners[question.sessionID], !session.possiblyStaleDetachedApproval else { return false }
            return question.workerID.map { !session.possiblyStaleWorkerIDs.contains($0) } ?? true
        }
    }

    /// Sessions in sections. With `frozen`, every frozen row keeps its section and its place in the
    /// order, and a session the freeze never saw goes after all of them, in the last section: a
    /// newcomer must never push a row the pointer is on down, or a click lands on the wrong row.
    /// Rows that left simply leave.
    static func groups(_ ss: [AgentSession], frozen: FrozenOrder? = nil) -> [SessionGroup] {
        func live() -> [SessionGroup] {
            let question = leadingQuestion(ss)?.sessionID
            return sectionOrder.compactMap { title in
                var members = ss.filter { $0.id != question && RowText.sectionTitle($0.phase) == title }
                if title == sectionOrder.first, let leading = ss.first(where: { $0.id == question }) {
                    members.insert(leading, at: 0)
                }
                return members.isEmpty ? nil : SessionGroup(title: title, sessions: members)
            }
        }
        guard let frozen else { return live() }
        let known = ss.filter { frozen.slots[$0.id] != nil }.sorted { frozen.slots[$0.id]! < frozen.slots[$1.id]! }
        guard !known.isEmpty else { return live() }
        var groups = sectionOrder.compactMap { title -> SessionGroup? in
            let members = known.filter { frozen.sections[$0.id] == title }
            return members.isEmpty ? nil : SessionGroup(title: title, sessions: members)
        }
        let newcomers = ss.filter { frozen.slots[$0.id] == nil }
        if !newcomers.isEmpty, let last = groups.popLast() {
            groups.append(SessionGroup(title: last.title, sessions: last.sessions + newcomers))
        }
        return groups
    }

    /// A pinned request supplies the session row, and the list shows any expanded details or agent tree.
    static func listGroups(_ groups: [SessionGroup], represented: Set<String>, frozen: FrozenOrder?,
                           agentTree: AgentTreeDisclosure, sessionDetails: [String: SessionDetailLayout] = [:]) -> [SessionGroup] {
        groups.compactMap { group in
            let sessions = group.sessions.filter {
                !represented.contains($0.id) || sessionDetails[$0.id] != nil
                    || AgentTreeLayout(session: $0, disclosure: agentTree, frozen: frozen).height > 0
            }
            return sessions.isEmpty ? nil : SessionGroup(title: group.title, sessions: sessions)
        }
    }

    static func questionControl(in groups: [SessionGroup], live: [AgentSession]) -> (sectionID: String, count: Int)? {
        // A freeze can keep a new question outside Needs you, or leave it without that heading entirely.
        guard let section = groups.first(where: { $0.title == RowText.sectionTitle(.attention) }) ?? groups.first else { return nil }
        let count = live.reduce(0) { $0 + ($1.openQuestions?.count ?? 0) }
        return count > 0 ? (section.id, count) : nil
    }

    static func showsListHeading(_ group: SessionGroup, represented: Set<String>, questionSection: String?) -> Bool {
        group.id == questionSection || group.sessions.contains { !represented.contains($0.id) }
    }

    /// Recent sessions not already live. Unexpanded it returns one past the limit, which is how the
    /// list knows to offer "Show more".
    static func historyShown(_ h: HistoryStore, _ ss: [AgentSession], expanded: Bool = false) -> [HistoryEntry] {
        let live = Set(ss.map(\.id))
        let recent = h.entries.lazy.filter { !live.contains($0.id) }
        return expanded ? Array(recent) : Array(recent.prefix(historyLimit + 1))
    }

    /// How many past sessions there are to show: the history less what is live.
    static func historyCount(_ h: HistoryStore, _ ss: [AgentSession]) -> Int {
        let live = Set(ss.map(\.id))
        return h.entries.reduce(0) { $0 + (live.contains($1.id) ? 0 : 1) }
    }

    /// The rows drawn, and whether "Show more" follows them.
    static func historyRows(_ hist: [HistoryEntry], expanded: Bool) -> (rows: [HistoryEntry], more: Bool) {
        expanded
            ? (hist, false)
            : (Array(hist.prefix(historyLimit)), hist.count > historyLimit)
    }

    /// Full height of the scrolling content: every header, row and gap. With history hidden only
    /// its toggle row counts (the empty state carries its own button).
    static func contentHeight(_ ss: [AgentSession], _ hist: [HistoryEntry],
                              historyOpen: Bool = false, historyExpanded: Bool = false,
                              frozen: FrozenOrder? = nil, setup: SetupGuide? = nil,
                              agentTree: AgentTreeDisclosure = .init(),
                              detail: AppearancePreferences.Detail = .standard,
                              sessionDetails: [String: SessionDetailLayout] = [:],
                              represented: Set<String> = [], now: Date = .now, rows: GlanceRows? = nil) -> CGFloat {
        let rows = rows ?? GlanceRows(ss, detail: detail, frozen: frozen, now: now, sessionDetails: sessionDetails)
        let groups = listGroups(rows.groups, represented: represented, frozen: frozen,
                                agentTree: agentTree, sessionDetails: sessionDetails)
        let questionSection = questionControl(in: groups, live: ss)?.sectionID
        var blocks: [CGFloat] = groups.map { g in
            let heading = showsListHeading(g, represented: represented, questionSection: questionSection) ? sectionHeader : 0
            return heading + g.sessions.map {
                let extra = AgentTreeLayout(session: $0, disclosure: agentTree, frozen: frozen).height
                    + (sessionDetails[$0.id]?.height ?? 0)
                guard !represented.contains($0.id) else { return extra }
                return (rows.layouts[$0.id]?.height ?? 0) + extra
            }.reduce(0, +)
        }
        if ss.isEmpty {
            // The guide carries the hooks prompt itself; history keeps its toggle row under it.
            blocks.append(setup.map { $0.height + (hist.isEmpty ? 0 : noticeRow) } ?? noticeRow + hooksRow)
        }
        let recent = historyRows(hist, expanded: historyExpanded)
        if !hist.isEmpty, historyOpen {
            // The toggle row heads the list; with no live sessions the section header does, and the toggle is the empty line's.
            blocks.append((ss.isEmpty ? sectionHeader : historyRow) + CGFloat(recent.rows.count + (recent.more ? 1 : 0)) * historyRow)
        } else if !hist.isEmpty, !ss.isEmpty {
            blocks.append(historyRow)
        }
        return listPadTop + blocks.reduce(0, +) + CGFloat(max(blocks.count - 1, 0)) * sectionGap + listPadBottom
    }

    static func listHeight(_ ss: [AgentSession], _ hist: [HistoryEntry],
                           historyOpen: Bool = false, historyExpanded: Bool = false,
                           frozen: FrozenOrder? = nil, setup: SetupGuide? = nil,
                           agentTree: AgentTreeDisclosure = .init(),
                           detail: AppearancePreferences.Detail = .standard,
                           sessionDetails: [String: SessionDetailLayout] = [:],
                           represented: Set<String> = [], now: Date = .now, rows: GlanceRows? = nil) -> CGFloat {
        min(contentHeight(ss, hist, historyOpen: historyOpen,
                          historyExpanded: historyExpanded, frozen: frozen, setup: setup, agentTree: agentTree,
                          detail: detail, sessionDetails: sessionDetails, represented: represented, now: now,
                          rows: rows), maxList)
    }

    static func bodySize(_ m: IslandMode, _ ui: IslandUI, _ ss: [AgentSession], _ hist: [HistoryEntry],
                         now: Date = Date(), signals: PinnedSignals = .empty, brief: ReturnBriefPresentation = .empty,
                         rows: GlanceRows? = nil) -> CGSize {
        let n = ui.notch
        if ui.privacy.masksDetails {
            let summary = IslandPrivacySummary(ss, localWaiting: ui.countsOnlyWaiting)
            return summary.bodySize(m == .expanded ? .expanded : .collapsed, notch: n)
        }
        switch m {
        case .collapsed:
            let bell = IslandBellSummary(ss, localWaiting: ui.approval.waiting, now: now)
            let wings = bell.wingWidth(notice: ui.notices.showsNoticeMark, updateAvailable: ui.notices.pendingUpdate != nil,
                                       signalCount: signals.indicatorCount)
            return CGSize(width: n.width + 2 * wings, height: n.height)
        case .peek:
            let labels = RowLabels(ss)
            let row = ss.first { $0.id == ui.peekID }.map {
                DecisionPeekContent($0, localWaiting: ui.approval.waiting, permission: ui.permissionNotification) != nil
                    ? decisionPeekRow : rowHeight($0, peek: true, labels: labels)
            } ?? rowBase
            return CGSize(width: peekWidth, height: n.height + row + 10)
        case .expanded:
            if let request = ui.permissionReview {
                return CGSize(width: expandedWidth, height: n.height + ApprovalLayout.notificationHeight(request))
            }
            let recovery = ui.jumpRecovery == nil ? 0 : jumpRecoveryHeight
            switch ui.destination {
            case .newTask:
                let chooserOpen = ui.newTaskModel?.openList != nil
                return CGSize(width: expandedWidth, height: n.height + NewTaskView.height(chooserOpen: chooserOpen) + recovery)
            case .settings:
                let pageHeight = ui.settingsPageHeight(ui.settingsModel)
                return SettingsView.bodySize(notch: n, pageHeight: pageHeight + recovery)
            case .finder:
                return CGSize(width: expandedWidth, height: n.height + detailHeight(finderHeight, ui) + recovery + footer)
            case .questions:
                let hasQuestions = ss.contains { !$0.questionRequests.isEmpty }
                return CGSize(width: QuestionFocusLayout.width(ui),
                              height: n.height + QuestionFocusLayout.height(ui, hasQuestions: hasQuestions) + footer)
            case .usage, .macResources:
                return CGSize(width: expandedWidth, height: n.height + usageDetailHeight(ui, now: now) + recovery + footer)
            case .glance, .signals:
                let approval = ApprovalListPresentation(ui, sessions: ss)
                let rows = rows ?? GlanceRows(ss, detail: ui.appearance.preferences.detail, frozen: ui.frozen, now: now,
                                              sessionDetails: ui.sessionDetails, localWaiting: ui.approval.waiting)
                let list = listHeight(ss, hist, historyOpen: ui.historyOpen,
                                      historyExpanded: ui.historyExpanded, frozen: ui.frozen,
                                      setup: ui.setup, agentTree: ui.agentTree,
                                      detail: ui.appearance.preferences.detail, sessionDetails: ui.sessionDetails,
                                      represented: approval.represented, now: now, rows: rows)
                let layout = glanceLayout(ui, now: now,
                                          minimumBriefHeightForCost: brief.costSummary(ui, sessions: ss).map { _ in brief.minimumHeight })
                let height = expandedListHeight(ui, limit: layout.listLimit, sessions: list, signals: signals, brief: brief)
                return CGSize(width: expandedWidth, height: n.height + height
                              + layout.pinnedHeight + layout.usageHeight + layout.footerHeight)
            }
        }
    }

    static func expandedListHeight(_ ui: IslandUI, limit: CGFloat, sessions: CGFloat,
                                   signals: PinnedSignals, brief: ReturnBriefPresentation) -> CGFloat {
        if ui.destination == .signals { return min(limit, signals.height) }
        if !brief.isEmpty { return min(limit, ReturnBriefPresentation.headerHeight + brief.contentHeight) }
        return min(limit, sessions)
    }

    static func frameSize(_ m: IslandMode, _ ui: IslandUI, _ ss: [AgentSession], _ hist: [HistoryEntry],
                          now: Date = Date(), signals: PinnedSignals = .empty, brief: ReturnBriefPresentation = .empty) -> CGSize {
        let b = bodySize(m, ui, ss, hist, now: now, signals: signals, brief: brief)
        return CGSize(width: b.width + 2 * ear(m), height: b.height)
    }

    /// The one size the panel is ever created at: the widest and tallest island in any mode, plus
    /// its shadow. Derived from the layout constants so it cannot drift from them.
    static func panelSize(notch: CGSize) -> CGSize {
        CGSize(
            width: expandedWidth + 2 * ear(.expanded) + 2 * shadowSide,
            height: notch.height + max(maxList + UsageStrip.height + footer, SettingsLayout.height,
                                      NewTaskView.height(chooserOpen: true) + jumpRecoveryHeight) + shadowBelow
        )
    }

    /// The room one mode's island needs: exactly the island when collapsed, otherwise with room
    /// for the shadow. Always within `panelSize(notch:)`.
    static func windowSize(for frame: CGSize, _ m: IslandMode) -> CGSize {
        m == .collapsed
            ? CGSize(width: ceil(frame.width), height: ceil(frame.height))
            : CGSize(width: ceil(frame.width + 2 * shadowSide), height: ceil(frame.height + shadowBelow))
    }
}

// MARK: - Shape

/// The notch silhouette: flush with the top edge, with small flared "ears"
/// where it meets the menu bar and soft corners at the bottom.
struct NotchShape: Shape {
    var ear: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(ear, bottomRadius) }
        set { ear = newValue.first; bottomRadius = newValue.second }
    }

    func path(in r: CGRect) -> Path {
        let br = min(bottomRadius, r.height / 2, (r.width - 2 * ear) / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + ear, y: r.minY + ear), control: CGPoint(x: r.minX + ear, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + ear, y: r.maxY - br))
        p.addQuadCurve(to: CGPoint(x: r.minX + ear + br, y: r.maxY), control: CGPoint(x: r.minX + ear, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - ear - br, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - ear, y: r.maxY - br), control: CGPoint(x: r.maxX - ear, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - ear, y: r.minY + ear))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - ear, y: r.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Root

/// A foreground keeps its own measured size while the surrounding silhouette animates.
struct IslandContentFrame: ViewModifier {
    let size: CGSize

    func body(content: Content) -> some View {
        content.frame(width: size.width, height: size.height, alignment: .top)
    }
}

struct IslandInteractionFrames: ViewModifier {
    let ui: IslandUI
    @Environment(\.islandPresentationIsCurrent) private var presentationIsCurrent

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(TargetFramesKey.self) { targets in
                if presentationIsCurrent() {
                    ui.targets = ui.mode == .collapsed ? targets.filter { $0.target == .open } : targets
                }
            }
            .onPreferenceChange(ScrollRegionsKey.self) {
                if presentationIsCurrent() { ui.scrollRegions = ui.mode == .collapsed ? [:] : $0 }
            }
            .onPreferenceChange(NativeRegionsKey.self) {
                if presentationIsCurrent() { ui.nativeRegions = ui.mode == .collapsed ? [] : $0 }
            }
    }
}

struct IslandView: View {
    let store: SessionStore
    let history: HistoryStore
    var externalStore: ExternalNoticeStore? = nil
    let ui: IslandUI
    var referenceDate: Date?
    var destinationTransition: AnyTransition = .reveal
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.islandPresentationIsCurrent) private var presentationIsCurrent

    var body: some View {
        // The clock only matters to the quiet rule; a slow tick re-reads it.
        if !presentationIsCurrent() {
            EmptyView()
        } else if ui.privacy.masksDetails {
            privateIsland
        } else if let referenceDate {
            island(now: referenceDate)
        } else {
            let interval = ui.mode == .expanded && ui.destination == .glance ? 1 : Motion.quietCheck
            TimelineView(.periodic(from: .now, by: interval)) { tl in
                island(now: GlanceRows.liveDate(for: tl.date))
            }
        }
    }

    private var privateIsland: some View {
        let mode: IslandMode = ui.mode == .expanded ? .expanded : .collapsed
        let summary = IslandPrivacySummary(Array(store.sessions.values), localWaiting: ui.countsOnlyWaiting)
        let size = summary.bodySize(mode, notch: ui.notch)
        let frame = CGSize(width: size.width + 2 * Metrics.ear(mode), height: size.height)
        return IslandPrivacyView(mode: mode, summary: summary, camera: ui.cameraHousing, notchHeight: ui.notch.height,
                                 privacy: ui.privacy, restoreHighlighted: ui.hovered == .restoreIslandDetails)
            .modifier(IslandSurface(size: size, mode: mode, housing: ui.cameraHousing, preferences: ui.appearance.preferences))
            .transaction { transaction in
                Motion.suppressIslandAnimation(&transaction, mode: mode, snapshot: snapshot,
                                               reduceMotion: reduceMotion, occluded: ui.occluded)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(TargetFramesKey.self) { if presentationIsCurrent() { ui.targets = $0 } }
            .onChange(of: IslandReport(size: frame, mode: mode), initial: true) {
                if presentationIsCurrent() { ui.onFrame?(frame, mode) }
            }
    }

    private func island(now: Date) -> some View {
        let sessions = ui.ordered(store)
        let measuredDetails = ui.measuredSessionDetails(in: sessions, now: now)
        let invalidBriefInspection = ui.returnBrief.inspection.map { store.sessionContext(for: $0.id) != $0.context } ?? false
        MainActor.assumeIsolated { _ = externalStore?.notices }
        let signalSnapshot = externalStore?.activeSnapshot()
        let hist = Metrics.historyShown(history, sessions, expanded: ui.historyExpanded)
        let mode = Metrics.mode(ui, sessions, externalNotices: signalSnapshot?.notices ?? [])
        let signals = PinnedSignals.make(ui, snapshot: signalSnapshot)
        let brief = ReturnBriefPresentation.make(ui, store: store, snapshot: signalSnapshot)
        let showsRows = mode == .expanded && ui.permissionReview == nil && (ui.destination == .glance || ui.destination == .signals)
        let rows = showsRows ? GlanceRows(sessions, detail: ui.appearance.preferences.detail, frozen: ui.frozen, now: now,
                                         sessionDetails: ui.sessionDetails, localWaiting: ui.approval.waiting) : nil
        let size = Metrics.bodySize(mode, ui, sessions, hist, now: now, signals: signals, brief: brief, rows: rows)
        let frame = CGSize(width: size.width + 2 * Metrics.ear(mode), height: size.height)
        let shrinking = ui.settingsOpen && ui.settingsModel?.shrinking == true
        let resize = mode == .collapsed || shrinking ? Motion.sizeSettle : Motion.open
        // Hover is acknowledged by drawing the shape wider; layout and the hit rect stay put.
        // The collapsed island is also drawn a hair wider than the hardware, so no seam of menu bar
        // shows between it and the notch's edge.
        let grow = mode == .collapsed ? (ui.hovering ? Motion.hoverGrow : Motion.notchBleed) : 0
        let animate = !snapshot && !reduceMotion && !ui.occluded
        // The surface owns the animated dimensions. Its content uses the measured size of its
        // own branch, so the surface can clip the retreat without re-laying out departing rows.
        return Color.clear
            .overlay(alignment: .top) {
                surfaceContent(mode, size: size, sessions, hist, now: now, signals: signals, brief: brief, rows: rows)
            }
            .modifier(IslandSurface(size: size, mode: mode, housing: ui.cameraHousing,
                                    preferences: ui.surfaceAppearance, bleed: grow))
            .modifier(IslandShareAccessibility(available: mode == .expanded && !snapshot))
            .animation(mode == .collapsed ? Motion.close : Motion.open, value: mode)
            .animation(resize, value: size)
            .transaction { transaction in
                Motion.suppressIslandAnimation(&transaction, mode: mode, snapshot: snapshot,
                                               reduceMotion: reduceMotion, occluded: ui.occluded)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .coordinateSpace(name: IslandSpace.name)
            .environment(\.bellhopAnimate, animate)
            .environment(\.islandFocusRequest, ui.navigationFocus)
            .background { if !snapshot { OcclusionReader(ui: ui) } }
            .modifier(IslandInteractionFrames(ui: ui))
            .onChange(of: IslandReport(size: frame, mode: mode), initial: true) {
                if presentationIsCurrent() { ui.onFrame?(frame, mode) }
            }
            .onChange(of: sessions) { _, next in
                if presentationIsCurrent() { ui.reconcileAgentTree(in: next) }
            }
            .onChange(of: measuredDetails, initial: true) { _, measured in
                ui.applySessionDetails(measured)
            }
            .onChange(of: invalidBriefInspection) { _, invalid in
                if invalid, presentationIsCurrent() { ui.onInvalidBriefInspection?() }
            }
    }

    @ViewBuilder
    private func surfaceContent(_ mode: IslandMode, size: CGSize, _ sessions: [AgentSession], _ hist: [HistoryEntry],
                                now: Date, signals: PinnedSignals, brief: ReturnBriefPresentation, rows: GlanceRows?) -> some View {
        if mode == .collapsed {
            CollapsedView(sessions: sessions, ui: ui, now: now, signalCount: signals.indicatorCount)
                .opacity(ui.hovering ? Motion.hoverAckOpacityTo : Motion.hoverAckOpacityFrom)
                .islandTarget(.open)
                .modifier(IslandContentFrame(size: size))
                .transition(.asymmetric(insertion: .opacity.animation(Motion.closeCompact),
                                        removal: .opacity.animation(Motion.contentIn)))
        } else {
            let removal: AnyTransition = ui.permissionReview == nil ? .opacity.animation(Motion.closeContent) : .identity
            openContent(mode, sessions, hist, now: now, signals: signals, brief: brief, rows: rows)
                .modifier(IslandContentFrame(size: size))
                .transition(.asymmetric(insertion: openReveal(mode), removal: removal))
        }
    }

    private func openReveal(_ mode: IslandMode) -> AnyTransition {
        if mode == .peek { return .reveal }
        if ui.permissionReview != nil { return .identity }
        switch ui.destination {
        case .glance, .finder, .signals: return ui.returningFromPermissionReview ? .identity : destinationTransition
        case .settings: return destinationTransition
        case .newTask, .usage, .macResources, .questions: return .reveal
        }
    }

    @ViewBuilder
    private func openContent(_ mode: IslandMode, _ sessions: [AgentSession], _ hist: [HistoryEntry], now: Date,
                             signals: PinnedSignals, brief: ReturnBriefPresentation, rows: GlanceRows?) -> some View {
        let reveal = openReveal(mode)
        switch mode {
        case .collapsed: EmptyView()
        case .peek:
            if let s = sessions.first(where: { $0.id == ui.peekID }) {
                PeekView(session: s, sessions: sessions, ui: ui, referenceDate: referenceDate)
                    .transition(reveal)
            } else if case .external = ui.peekSubject {
                Color.clear
                    .islandTarget(.open)
                    .transition(reveal)
            }
        case .expanded where ui.permissionReview != nil:
            if let request = ui.permissionReview {
                ApprovalNotificationReview(request: request, display: ui.approval, sessions: sessions, ui: ui,
                                           referenceDate: referenceDate)
                    .transition(.identity)
            }
        case .expanded:
            let canRetry = ui.jumpRecovery?.canRetry(store: store, history: history) ?? false
            switch ui.destination {
            case .newTask:
                if let model = ui.newTaskModel, let usage = ui.taskUsage {
                    VStack(spacing: 0) {
                        NewTaskView(ui: ui, model: model, usage: usage, now: now)
                        editorRecovery(canRetry: canRetry)
                    }
                    .transition(reveal)
                }
            case .settings:
                VStack(spacing: 0) {
                    SettingsView(ui: ui)
                        .environment(\.settingsModel, ui.settingsModel)
                    editorRecovery(canRetry: canRetry)
                }
                .transition(reveal)
            case .usage, .macResources:
                if let usage = ui.taskUsage, let page = ui.usagePage {
                    let destination = ui.destination
                    let title = destination == .macResources ? "This Mac" : "Plan Usage"
                    let height = Metrics.usageDetailHeight(ui, now: now)
                    VStack(spacing: 0) {
                        IslandDestinationHeader(title: title, destination: destination, ui: ui)
                        IslandList(ui: ui, height: height, scrollRegion: .subMode, usagePageScroll: ui.usagePageScroll) {
                            // A departing list can still render during its removal transition.
                            page(usage, now, destination)
                                .environment(\.usageViewportHeight, height)
                        }
                        .id(destination)
                        editorRecovery(canRetry: canRetry)
                        Color.clear.frame(height: Metrics.footer)
                    }
                    .transition(reveal)
                }
            case .questions:
                let index = store.questionIndex
                let queue = QuestionFocusQueue(index: index, newIDs: ui.returnBrief.newQuestionIDs(in: index))
                VStack(spacing: 0) {
                    QuestionFocusHeader(ui: ui)
                    QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
                    Color.clear.frame(height: Metrics.footer)
                }
                .transition(reveal)
            case .glance, .finder, .signals:
                ExpandedView(sessions: sessions, history: hist, historyTotal: Metrics.historyCount(history, sessions),
                             ui: ui, agents: store.runningSubagentTotal, now: now, canRetry: canRetry, referenceDate: referenceDate,
                             matches: ui.finderOpen ? SessionMatch.find(ui.finderQuery, live: sessions, history: history.entries) : [],
                             signals: signals, brief: brief, measuredRows: rows)
                    .transition(reveal)
            }
        }
    }

    @ViewBuilder
    private func editorRecovery(canRetry: Bool) -> some View {
        if let recovery = ui.jumpRecovery {
            JumpRecoveryNotice(recovery: recovery, ui: ui, canRetry: canRetry)
        }
    }
}

extension AnyTransition {
    static var reveal: AnyTransition {
        .asymmetric(
            insertion: AnyTransition.opacity
                .combined(with: .offset(y: Motion.contentInOffset))
                .combined(with: .scale(scale: Motion.contentInScale, anchor: .top))
                .animation(Motion.contentIn),
            removal: .opacity.animation(Motion.contentOut)
        )
    }
}

// MARK: - Collapsed

struct CollapsedView: View {
    let sessions: [AgentSession]
    let ui: IslandUI
    let now: Date
    var signalCount = 0

    var body: some View {
        let bell = IslandBellSummary(sessions, localWaiting: ui.approval.waiting, now: now)
        let notice = ui.notices.showsNoticeMark
        let offer = ui.notices.pendingUpdate
        let wing = bell.wingWidth(notice: notice, updateAvailable: offer != nil, signalCount: signalCount)
        let routine = bell.usesRoutineMarks
        let edgeInset = routine ? 0 : IslandBellSummary.wingInset
        Group {
            if wing > 0 {
                HStack(spacing: 0) {
                    sessionCount(bell)
                        .padding(.leading, edgeInset)
                        .frame(width: wing, alignment: routine ? .center : .leading)

                    Spacer(minLength: ui.cameraHousing.width)

                    HStack(spacing: IslandBellSummary.wingSpacing) {
                        if let status = bell.status {
                            Group {
                                if let symbol = status.routineSymbol {
                                    Image(systemName: symbol)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Theme.text1)
                                        .frame(width: IslandBellSummary.routineSymbolWidth)
                                } else {
                                    StateWord(text: status.rawValue, phase: status.phase, dot: status == .failed)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(status.rawValue)
                        }
                        if bell.waitingCount > 0 {
                            DecisionBell(count: bell.waitingCount)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if notice { NoticeMark() }
                        if let offer { UpdateMark(offer: offer) }
                        if signalCount > 0 { SignalCountMark(count: signalCount) }
                    }
                    .padding(.trailing, edgeInset)
                    .frame(width: wing, alignment: routine ? .center : .trailing)
                }
            } else {
                Color.clear
            }
        }
        .frame(height: ui.notch.height)
    }

    private func sessionCount(_ bell: IslandBellSummary) -> some View {
        HStack(spacing: IslandBellSummary.stackSpacing) {
            if bell.sessionCount > 0 {
                if !bell.usesRoutineMarks {
                    Image(systemName: "square.stack")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: IslandBellSummary.stackWidth)
                }
                Text(verbatim: bell.sessionCountText)
                    .font(.system(size: IslandBellSummary.countFontSize, weight: .semibold).monospacedDigit())
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .foregroundStyle(Theme.text1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(bell.sessionLabel)
        .accessibilityHidden(bell.sessionCount == 0)
    }
}

private struct SignalCountMark: View {
    let count: Int

    var body: some View {
        HStack(spacing: IslandBellSummary.signalSpacing) {
            NoticeMark()
            Text("\(count)")
                .font(.system(size: IslandBellSummary.signalFontSize, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.text2)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count == 1 ? "1 signal" : "\(count) signals")
    }
}

/// A notice, not a session: a hollow grey ring, so it is not read as a state dot or a waiting row.
struct NoticeMark: View {
    nonisolated static let diameter: CGFloat = 6

    var body: some View {
        Circle()
            .strokeBorder(Theme.text2, lineWidth: 1.25)
            .frame(width: Self.diameter, height: Self.diameter)
            .accessibilityLabel("Bellhop needs attention")
    }
}

struct UpdateMark: View {
    nonisolated static let width: CGFloat = 14
    let offer: UpdateOffer

    var body: some View {
        Image(systemName: UpdateOffer.symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.text2)
            .frame(width: Self.width)
            .accessibilityLabel(offer.availabilityLabel)
    }
}

// MARK: - Header and peek

struct HeaderBar: View {
    @Environment(\.islandFullStateColors) private var fullStateColors
    let ui: IslandUI
    let sessions: [AgentSession]
    /// Running subagents across all sessions.
    var agents = 0
    var now: Date? = nil
    var signalCount = 0
    var markedSignals = 0
    var briefShowing = false

    private var wingWidth: CGFloat { (Metrics.expandedWidth - ui.notch.width) / 2 - 8 }
    var pinnedSignalsAccessibilityLabel: String { "Pinned Signals, \(signalCount) active, \(markedSignals) marked" }

    var body: some View {
        HStack(spacing: 0) {
            if ui.finderOpen {
                IslandDestinationTitle(title: "Find sessions", destination: .finder, ui: ui)
            } else {
                Text((sessions.isEmpty ? ui.setup?.header : nil) ?? RowText.headerLeft(sessionCount: sessions.count, agents: agents))
                    .font(Theme.islandDestinationTitle)
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .modifier(IslandAccessibilityFocus(destination: .heading, enabled: !briefShowing))
                    .frame(maxWidth: signalCount > 0 ? max(0, wingWidth - 20) : nil, alignment: .leading)
            }
            Spacer(minLength: ui.notch.width + 16)
            // The words end 8 pt before the gear's disc, which sits 2 pt inside its 28 pt target.
            HStack(spacing: 6) {
                if let right = RowText.headerRight(sessions, localWaiting: ui.approval.waiting, now: now) {
                    headerStatus(right)
                }
                // Adjacent 28 pt targets: their 24 pt discs sit 4 pt apart and the hit areas never overlap.
                HStack(spacing: 0) {
                    if signalCount > 0 {
                        HeaderDisc(symbol: "pin", hot: ui.hovered == .openSignals, target: .openSignals,
                                   label: pinnedSignalsAccessibilityLabel)
                            .overlay(alignment: .topTrailing) {
                                if markedSignals > 0 {
                                    NoticeMark().padding(4).allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                    }
                    HeaderDisc(symbol: "magnifyingglass", hot: ui.hovered == .find || ui.finderOpen, target: .find,
                               label: "Find sessions", help: "Find sessions (⌘F)", hint: "Command F")
                    if ui.newTaskModel != nil {
                        NewTaskButton(hot: ui.hovered == .newTask(.open))
                    }
                    SettingsGear(hot: ui.hovered == .settings(.open))
                }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 18)
        .frame(height: ui.notch.height)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func headerStatus(_ status: RowText.HeaderCount) -> some View {
        if signalCount > 0 {
            let buttons: CGFloat = ui.newTaskModel == nil ? 3 : 4
            let room = max(0, wingWidth - 18 - 6 - buttons * 28)
            ViewThatFits(in: .horizontal) {
                StateWord(text: status.text, phase: status.phase).fixedSize()
                if let short = RowText.headerRight(sessions, localWaiting: ui.approval.waiting, now: now, compact: true),
                   let symbol = short.symbol {
                    HStack(spacing: 3) {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(hex: short.phase.islandTintHex(fullStateColors: fullStateColors)))
                            .fixedSize()
                        Text(short.text)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.text1)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                    }
                }
            }
            .frame(maxWidth: room, alignment: .trailing)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.text)
        } else {
            StateWord(text: status.text, phase: status.phase).fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct IslandDestinationHeader: View {
    let title: String
    let destination: IslandDestination
    let ui: IslandUI
    var backTarget: IslandTarget? = nil
    var backLabel = "Back"

    var body: some View {
        IslandDestinationTitle(title: title, destination: destination, ui: ui, backTarget: backTarget, backLabel: backLabel)
            .frame(maxWidth: max(0, (Metrics.expandedWidth - ui.notch.width) / 2 - 28), alignment: .leading)
            .padding(.leading, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: ui.notch.height)
    }
}

private struct IslandDestinationTitle: View {
    let title: String
    let destination: IslandDestination
    let ui: IslandUI
    var backTarget: IslandTarget? = nil
    var backLabel = "Back"

    var body: some View {
        let back = backTarget ?? .navigationBack(destination)
        HStack(spacing: 6) {
            HeaderDisc(symbol: "chevron.left", hot: ui.hovered == back,
                       target: back, label: backLabel, weight: .semibold)
                .fixedSize()
            Text(title)
                .font(Theme.islandDestinationTitle)
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .modifier(IslandAccessibilityFocus(destination: .heading))
        }
    }
}

/// A header control: a 24 pt raised disc in a 28 pt click target, so the magnifier, the plus and
/// the gear read as one family and no two targets overlap. The glyph brightens with the hover.
struct HeaderDisc: View {
    let symbol: String
    let hot: Bool
    let target: IslandTarget
    let label: String
    var help: String?
    var hint: String?
    var weight: Font.Weight = .regular

    var body: some View {
        ZStack {
            Circle().fill(Theme.fillRaised)
            HoverDisc(hot: hot)
            Image(systemName: symbol)
                .font(.system(size: 13, weight: weight))
                .foregroundStyle(hot ? Theme.text1 : Theme.text2)
        }
        .frame(width: 24, height: 24)
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
        .animation(Motion.rowHover, value: hot)
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
        .help(help ?? label)
        .islandTarget(target)
    }
}

/// The gear at the trailing edge of the open header: a 24 pt raised disc ending at x 540, in a
/// 28 pt target. It is a click target like a row: the controller opens settings, and clicking it
/// never closes the island.
struct SettingsGear: View {
    let hot: Bool

    var body: some View {
        HeaderDisc(symbol: "gearshape", hot: hot, target: .settings(.open), label: "Settings")
    }
}

/// The peek leaves room for the camera and keeps the row's jump target below it.
struct PeekView: View {
    let session: AgentSession
    let sessions: [AgentSession]
    let ui: IslandUI
    let referenceDate: Date?

    var body: some View {
        let s = session
        let decision = DecisionPeekContent(s, localWaiting: ui.approval.waiting, permission: ui.permissionNotification)
        let bell = PeekPolicy.peekBell(shown: s, since: ui.peekSince, in: sessions, localWaiting: ui.approval.waiting)
        let band = RowText.peekBand(s, count: 1)
        let side = max(0, (Metrics.peekWidth - ui.cameraHousing.width) / 2 - 20)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    if let bell { DecisionBell(count: bell.count) }
                    StateWord(text: decision?.kind ?? band.text, phase: decision?.phase ?? band.phase,
                              dot: decision == nil && band.phase == .error)
                }
                .frame(width: side, alignment: .leading)
                Spacer(minLength: ui.cameraHousing.width)
                Group {
                    if s.possiblyStaleApprovalForDisplay && !ui.approval.waiting.contains(s.id) {
                        PossiblyStaleLabel().accessibilityHidden(true)
                    } else {
                        Elapsed(since: s.peekAlertSince, referenceDate: referenceDate)
                    }
                }
                .frame(width: side, alignment: .trailing)
            }
            .padding(.horizontal, 20)
            .frame(height: ui.notch.height)
            if let decision {
                DecisionPeekRow(session: s, content: decision, title: RowLabels(sessions).titles[s.id] ?? "New session",
                                hot: ui.hovered == decision.target)
                    .padding(.horizontal, 10)
            } else {
                SessionRow(session: s, ui: ui, labels: RowLabels(sessions), animateIn: false, inPeek: true,
                           referenceDate: referenceDate)
                    .padding(.horizontal, 10)
            }
        }
        .background {
            if let target = decision?.target, case .reviewPeek(_, .some) = target {
                Color.clear.islandTarget(target).accessibilityHidden(true)
            } else {
                Color.clear.islandTarget(.open)
            }
        }
        .overlay(alignment: .bottom) {
            PeekFuse(duration: PeekClock.duration(for: s.phase), paused: ui.hovering)
                .id(FuseKey(id: s.id, generation: ui.peekGeneration))
                .padding(.horizontal, 26)
                .padding(.bottom, 3)
        }
    }

    private struct FuseKey: Hashable {
        var id: String
        var generation: Int
    }
}

/// A state in words beside the camera, in primary white. The dot carries the hue; the peek's row
/// already carries its own on the icon, so the peek leaves it out.
struct StateWord: View {
    let text: String
    let phase: Phase
    var dot = true

    var body: some View {
        HStack(spacing: 6) {
            if dot { StateDot(phase: phase, diameter: 6) }
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
        }
    }
}

// MARK: - Expanded

/// Titles and meta for a whole list, so "only when it varies" is judged across every row.
struct RowLabels {
    let titles: [String: String]
    let metas: [String: SessionLabels.Meta]
    let disambiguated: Set<String>
    /// id -> `started 11:02` or `id 3f9a`, for a row that shares its folder with another and has no
    /// branch of its own to tell them apart. The row draws it last in its meta, after any branch.
    let tags: [String: String]

    /// How `started 11:02` is written. Snapshots pin both so a committed render does not depend on the Mac.
    nonisolated(unsafe) static var clockTimeZone = TimeZone.current
    nonisolated(unsafe) static var clockLocale = Locale.current
    /// How history dates are named. These follow the Mac while the app runs; snapshots pin them.
    nonisolated(unsafe) static var dayTimeZone = TimeZone.autoupdatingCurrent
    nonisolated(unsafe) static var dayLocale = Locale.autoupdatingCurrent

    init(_ sessions: [AgentSession], timeZone: TimeZone = RowLabels.clockTimeZone, locale: Locale = RowLabels.clockLocale) {
        let resolvedTitles = SessionLabels.titles(sessions)
        titles = resolvedTitles
        let resolvedMetas = SessionLabels.meta(sessions)
        metas = resolvedMetas
        disambiguated = Set(sessions.filter { resolvedTitles[$0.id] != nil && resolvedTitles[$0.id] != $0.displayTitle }.map(\.id))
        tags = Self.tags(sessions, metas: resolvedMetas, timeZone: timeZone, locale: locale)
    }

    /// What a row draws after its branch, in the pull request's place: the pull request, then the tag.
    /// The pull request label is never cut, so the tag survives a long branch.
    func trailing(_ id: String, includesChecks: Bool = false) -> String? {
        let m = metas[id]
        let pull = includesChecks ? m?.pullRequest : m?.pullRequestNumber
        guard let tag = tags[id] else { return pull }
        if let pull { return "\(pull) · \(tag)" }
        return m?.branch != nil ? "· \(tag)" : tag
    }

    private static func folder(_ s: AgentSession) -> String {
        var path = s.checkout.flatMap { $0.isLinked ? $0.path : nil } ?? s.cwd
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Two rows in one folder always differ by something visible: a branch when each has its own,
    /// else the time the session started, else a short id (two starts in the same minute).
    private static func tags(_ sessions: [AgentSession], metas: [String: SessionLabels.Meta],
                             timeZone: TimeZone, locale: Locale) -> [String: String] {
        var result: [String: String] = [:]
        for group in Dictionary(grouping: sessions.filter { !folder($0).isEmpty }, by: folder).values where group.count > 1 {
            let branchCounts = Dictionary(grouping: group.compactMap { metas[$0.id]?.branch }, by: { $0 }).mapValues(\.count)
            let needing = group.filter { s in metas[s.id]?.branch.map { branchCounts[$0] == 1 } != true }
            guard !needing.isEmpty else { continue }
            let format = DateFormatter()
            format.locale = locale
            format.timeZone = timeZone
            format.dateFormat = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: locale)
            let times = Dictionary(uniqueKeysWithValues: needing.map {
                ($0.id, $0.startedAt == .distantPast ? nil : format.string(from: $0.startedAt))
            })
            let timeCounts = Dictionary(grouping: times.values.compactMap { $0 }, by: { $0 }).mapValues(\.count)
            for s in needing {
                if let time = times[s.id] ?? nil, timeCounts[time] == 1 {
                    result[s.id] = "started \(time)"
                } else {
                    result[s.id] = "id \(idSuffix(s, in: group))"
                }
            }
        }
        return result
    }

    /// The longest an id tag gets, so a row's label stays short.
    static let idTagLimit = 6

    /// Four characters of the id, longer (to `idTagLimit`) only until the folder's other sessions differ.
    /// A UUIDv7 (a Codex thread) starts with its creation time, which siblings made together share, so
    /// its tag is the end of the id; any other id is told by its start.
    static func idSuffix(_ s: AgentSession, in group: [AgentSession]) -> String {
        let fromEnd = CodexTerminals.creationTime(ofThread: s.id.lowercased()) != nil
        func tag(_ id: String, _ n: Int) -> Substring { fromEnd ? id.suffix(n) : id.prefix(n) }
        var n = 4
        let others = group.filter { $0.id != s.id }
        while n < min(s.id.count, idTagLimit), others.contains(where: { tag($0.id, n) == tag(s.id, n) }) { n += 1 }
        return String(tag(s.id, n))
    }
}

/// Text widths as the rows draw them, so the layout rules in `RowText` can be applied to real fonts.
enum RowMeasure {
    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let metaFont = NSFont.systemFont(ofSize: 11)
    private static let historyTitleFont = NSFont.systemFont(ofSize: 12)
    /// SwiftUI sets a little wider than AppKit measures; erring wide only moves meta to its own line.
    private static let slack: CGFloat = 4

    static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + slack
    }
    static func title(_ text: String) -> CGFloat { width(text, titleFont) }
    static func meta(_ text: String) -> CGFloat { width(text, metaFont) }
    static func historyTitle(_ text: String) -> CGFloat { width(text, historyTitleFont) }

    static func glanceTags(_ sessions: [AgentSession], readouts: [SessionReadout], labels: RowLabels,
                           layouts: [String: SessionRowLayout]) -> [String: String] {
        let sameProject = Dictionary(grouping: readouts.filter { !$0.taskIsDisambiguated }, by: { $0.project ?? $0.agent })
        return sameProject.reduce(into: [:]) { tags, projectGroup in
            let rows = projectGroup.value
            guard rows.count > 1 else { return }
            for row in rows {
                guard let task = row.task, let layout = layouts[row.id], title(task) > layout.titleWidth,
                      rows.contains(where: { other in
                          guard other.id != row.id, let otherTask = other.task else { return false }
                          let shared = task.commonPrefix(with: otherTask)
                          if layout.fit.titleLines == 1 { return title(shared + "…") >= layout.titleWidth }
                          return titleRemainder(shared, limit: layout.titleWidth).map { title($0 + "…") >= layout.titleWidth } ?? false
                      }), let session = sessions.first(where: { $0.id == row.id }) else { continue }
                tags[row.id] = labels.tags[row.id] ?? "id \(RowLabels.idSuffix(session, in: sessions))"
            }
        }
    }

    private static func titleRemainder(_ text: String, limit: CGFloat) -> String? {
        guard title(text) > limit else { return nil }
        let attributed = NSAttributedString(string: text, attributes: [.font: titleFont])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let used = CTTypesetterSuggestLineBreak(typesetter, 0, max(1, limit - slack))
        return (text as NSString).substring(from: used)
    }

    /// The meta plan; its placement is the frozen one while the row's height is frozen.
    static func plan(_ s: AgentSession, labels: RowLabels, peek: Bool, frozen: FrozenOrder?) -> RowText.MetaPlan {
        var plan = plan(s, labels: labels, peek: peek)
        plan.placement = Metrics.metaPlacement(s, peek: peek, labels: labels, frozen: frozen)
        return plan
    }

    static func plan(_ s: AgentSession, labels: RowLabels, peek: Bool) -> RowText.MetaPlan {
        let m = labels.metas[s.id]
        return RowText.metaPlan(
            title: labels.titles[s.id] ?? "New session", harness: s.harnessLabel, model: s.modelLabel,
            folder: m?.folder, branch: m?.branch, pullRequest: labels.trailing(s.id),
            // Only the peek draws this line as wide as it is fitted; the approval card's header is narrower.
            checkedPullRequest: peek ? labels.trailing(s.id, includesChecks: true) : nil,
            keepsFolder: m?.distinguishesFolder == true, compactFolder: m?.compactFolder,
            width: peek ? Metrics.peekTextColumn : Metrics.textColumn,
            measureTitle: title, measureMeta: meta)
    }
}

struct ExpandedView: View {
    let sessions: [AgentSession]
    let history: [HistoryEntry]
    /// All past sessions there are, for the toggle's count; `history` holds only those the list may draw.
    var historyTotal = 0
    let ui: IslandUI
    var agents = 0
    var now = Date()
    var canRetry = false
    let referenceDate: Date?
    var matches: [SessionMatch] = []
    var signals = PinnedSignals.empty
    var brief = ReturnBriefPresentation.empty
    var measuredRows: GlanceRows?

    var body: some View {
        let approvalDisplay = ui.approval
        let approval = ApprovalListPresentation(ui, sessions: sessions)
        let rows = measuredRows ?? GlanceRows(sessions, detail: ui.appearance.preferences.detail, frozen: ui.frozen, now: now,
                                              sessionDetails: ui.sessionDetails, localWaiting: ui.approval.waiting)
        let jumpOrder = rows.groups.flatMap { $0.sessions.map(\.id) }
        let content = Metrics.contentHeight(sessions, history, historyOpen: ui.historyOpen,
                                            historyExpanded: ui.historyExpanded, frozen: ui.frozen,
                                            setup: ui.setup, agentTree: ui.agentTree,
                                            detail: ui.appearance.preferences.detail, sessionDetails: ui.sessionDetails,
                                            represented: approval.represented, now: now, rows: rows)
        let costs = brief.costSummary(ui, sessions: sessions)
        let layout = Metrics.glanceLayout(ui, now: now, minimumBriefHeightForCost: costs.map { _ in brief.minimumHeight })
        let height = Metrics.expandedListHeight(ui, limit: layout.listLimit, sessions: content, signals: signals, brief: brief)
        VStack(spacing: 0) {
            if ui.destination == .signals {
                IslandDestinationHeader(title: "Pinned Signals", destination: .signals, ui: ui)
            } else if ui.briefInspectionShowing {
                IslandDestinationHeader(title: "Session Details", destination: .glance, ui: ui,
                                        backTarget: .backToReturnBrief, backLabel: "Back to briefing")
            } else if let referenceDate {
                header(at: referenceDate)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    header(at: timeline.date)
                }
            }
            if ui.finderOpen {
                SessionFinderView(ui: ui, results: matches, now: now)
            } else {
                ForEach(ui.visibleNotices.items, id: \.kind) { StatusNoticeRow(notice: $0, ui: ui) }
                ApprovalBlock(ui: ui, sessions: sessions, display: approvalDisplay, presentation: approval,
                              jumpOrder: jumpOrder, referenceDate: referenceDate)
                if ui.destination == .signals {
                    PinnedSignalsView(signals: signals, ui: ui, now: now, height: height)
                } else if !brief.isEmpty {
                    ReturnBriefView(brief: brief, ui: ui, now: now, height: height)
                } else {
                    IslandList(ui: ui, height: height) {
                        list(rows, represented: approval.represented, jumpOrder: jumpOrder, at: now)
                    }
                }
            }
            if let recovery = ui.jumpRecovery {
                JumpRecoveryNotice(recovery: recovery, ui: ui, canRetry: canRetry)
            }
            if layout.briefCostHeight > 0, let costs, let subtotal = costs.subtotal {
                ReturnBriefCostRow(costs: costs, subtotal: subtotal, hot: ui.hovered == .returnBriefCost)
            }
            if !ui.finderOpen, layout.usageHeight > 0, let usage = ui.taskUsage {
                UsageStrip(usage: usage, now: now, opensUsage: ui.usagePage != nil,
                           highlighted: ui.hovered == .openUsage, concern: ui.usageConcern(now: now),
                           macHighlighted: ui.hovered == .openMacResources)
            }
            Color.clear.frame(height: ui.finderOpen ? Metrics.footer : layout.footerHeight)
        }
    }

    private func header(at date: Date) -> some View {
        HeaderBar(ui: ui, sessions: sessions, agents: agents, now: date,
                  signalCount: ui.finderOpen ? 0 : signals.count, markedSignals: signals.indicatorCount,
                  briefShowing: !ui.finderOpen && !brief.isEmpty)
    }

    private func list(_ rows: GlanceRows, represented: Set<String>, jumpOrder: [String], at date: Date) -> some View {
        let groups = Metrics.listGroups(rows.groups, represented: represented, frozen: ui.frozen, agentTree: ui.agentTree,
                                        sessionDetails: ui.sessionDetails)
        let readouts = rows.readouts
        let recent = Metrics.historyRows(history, expanded: ui.historyExpanded)
        let questionControl = Metrics.questionControl(in: groups, live: sessions)
        let leadingQuestion = rows.leadingQuestion
        let visibleLayouts = rows.layouts.filter { !represented.contains($0.key) }
        let projectTags = RowMeasure.glanceTags(sessions, readouts: Array(readouts.values), labels: RowLabels(sessions),
                                               layouts: visibleLayouts)
        let ranks = Dictionary(uniqueKeysWithValues: jumpOrder.enumerated().map { ($0.element, $0.offset) })
        let next = jumpOrder.count
        return VStack(spacing: Metrics.sectionGap) {
            ForEach(groups) { g in
                VStack(spacing: 0) {
                    if Metrics.showsListHeading(g, represented: represented, questionSection: questionControl?.sectionID) {
                        SectionHeader(counts: RowText.sectionCounts(g, readouts: readouts, localWaiting: ui.approval.waiting),
                                      questionCount: ui.approval.open == nil && questionControl?.sectionID == g.id
                                        ? questionControl?.count ?? 0 : 0,
                                      questionsHot: ui.hovered == .findQuestions)
                    }
                    let firstRow = g.sessions.first { !represented.contains($0.id) }?.id
                    VStack(spacing: 0) {
                        ForEach(g.sessions) { s in
                            let tree = AgentTreeLayout(session: s, disclosure: ui.agentTree, frozen: ui.frozen,
                                                       showsPendingReview: !ui.approval.waiting.contains(s.id))
                            if let readout = readouts[s.id] {
                                if let layout = visibleLayouts[s.id] {
                                    let question = leadingQuestion?.sessionID == s.id ? leadingQuestion : nil
                                    SessionListRow(session: s, readout: readout, ui: ui,
                                                   layout: layout, order: ranks[s.id] ?? 0, leadingQuestion: question,
                                                   showsDivider: s.id != firstRow, projectTag: projectTags[s.id],
                                                   showsAgentSummary: tree.shows,
                                                   unconfirmedWorkerPermission: RowText.isUnconfirmedWorkerPermission(
                                                       s, localWaiting: ui.approval.waiting))
                                }
                                if let layout = ui.sessionDetails[s.id] {
                                    SessionDetailsView(readout: readout, layout: layout, now: date,
                                                       session: s, usage: ui.taskUsage, leadingQuestion: leadingQuestion)
                                }
                            }
                            AgentTreeView(tree: tree, ui: ui, referenceDate: referenceDate)
                        }
                    }
                    .modifier(GlanceSectionBacking())
                }
            }
            if sessions.isEmpty {
                EmptyLine(ui: ui, historyAvailable: !history.isEmpty)
            }
            if !history.isEmpty, ui.historyOpen {
                VStack(spacing: 0) {
                    if sessions.isEmpty {
                        SectionHeader(counts: [.init(title: "Recent", count: recent.rows.count)])
                    } else {
                        HistoryToggleRow(ui: ui, count: historyTotal, order: next)
                            .id(IslandTarget.historyToggle)
                    }
                    ForEach(Array(recent.rows.enumerated()), id: \.element.id) { i, h in
                        HistoryRow(entry: h, entries: recent.rows, ui: ui, order: next + i + 1, referenceDate: referenceDate)
                            .id(IslandTarget.resume(h.id))
                    }
                    if recent.more {
                        ShowMoreRow(ui: ui, order: next + recent.rows.count + 1)
                            .id(IslandTarget.showMore)
                    }
                }
            } else if !history.isEmpty, !sessions.isEmpty {
                HistoryToggleRow(ui: ui, count: historyTotal, order: next)
                    .id(IslandTarget.historyToggle)
            }
        }
        .animation(Motion.reorder, value: groups.flatMap { $0.sessions.map(\.id) })
        .padding(.horizontal, SessionRowLayout.listInset)
        .padding(.top, Metrics.listPadTop)
        .padding(.bottom, Metrics.listPadBottom)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

struct IslandList<Content: View>: View {
    let ui: IslandUI
    let height: CGFloat?
    var firstMatch: IslandTarget?
    var scrollRegion: ScrollRegion = .sessions
    var usagePageScroll: UsagePageScroll?
    @ViewBuilder let content: () -> Content
    @Environment(\.bellhopSnapshot) private var snapshot
    @State private var viewportHeight: CGFloat?
    @State private var handledScrollRequest: UUID?

    private var readyScrollRequest: IslandScrollRequest? {
        guard let request = ui.scrollRequest, request.id != handledScrollRequest else { return nil }
        // SwiftUI reports the expanded rows before the AppKit clip view reaches its new height.
        if request.alignAtTop || usesAgentLayout(request.target), let height {
            guard let viewportHeight, abs(viewportHeight - height) < 1 else { return nil }
        }
        return request
    }

    private func usesAgentLayout(_ target: IslandTarget) -> Bool {
        guard height != nil else { return false }
        switch target {
        case .agentTree, .agentNode, .sessionDetails: return true
        case .jump(let session): return ui.agentTree.openSessions[session] != nil
        default: return false
        }
    }

    var body: some View {
        Group {
            if snapshot {
                content().frame(height: height, alignment: .top).clipped()
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        content().background {
                            if height != nil {
                                IslandListViewport(usagePageScroll: usagePageScroll) { viewportHeight = $0 }
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    // Back can request a row before its list mounts.
                    .onChange(of: readyScrollRequest, initial: true) { _, request in
                        guard let request, ui.scrollRequest == request else { return }
                        handledScrollRequest = request.id
                        if usesAgentLayout(request.target) {
                            let rect = ui.targets.first { $0.target == request.target }?.rect
                            if case .sessionDetails(let id) = request.target, let detailHeight = request.detailsHeight {
                                let anchor = SessionDetailsAnchor(sessionID: id)
                                if let row = ui.targets.first(where: { $0.target == .jump(id) })?.rect {
                                    if let region = ui.listRegion, detailHeight + row.height <= region.height {
                                        if row.minY < region.minY || row.maxY + detailHeight > region.maxY {
                                            proxy.scrollTo(anchor, anchor: .bottom)
                                        }
                                        return
                                    }
                                } else {
                                    proxy.scrollTo(anchor, anchor: .top)
                                    return
                                }
                            }
                            if let rect, let region = ui.listRegion, region.contains(rect) { return }
                            proxy.scrollTo(request.target, anchor: .center)
                        } else {
                            proxy.scrollTo(request.target.scrollID, anchor: request.alignAtTop ? .top : nil)
                        }
                    }
                    .onChange(of: ui.finderQuery) {
                        if let firstMatch { proxy.scrollTo(firstMatch, anchor: .top) }
                    }
                }
            }
        }
        .frame(height: height)
        .scrollRegionViewport(scrollRegion)
    }
}

private struct IslandListViewport: NSViewRepresentable {
    var usagePageScroll: UsagePageScroll?
    var onHeight: (CGFloat) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {
        view.onHeight = onHeight
        if let usagePageScroll { view.scrollPage(usagePageScroll) }
    }

    final class Observer: NSView {
        var onHeight: ((CGFloat) -> Void)?
        private var handledPageScroll: UUID?

        func scrollPage(_ request: UsagePageScroll) {
            guard handledPageScroll != request.id else { return }
            handledPageScroll = request.id
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, let scroll = enclosingScrollView else { return }
                let clip = scroll.contentView
                let direction = clip.isFlipped ? request.direction : -request.direction
                let step = max(1, clip.bounds.height - 24)
                let proposed = clip.bounds.offsetBy(dx: 0, dy: CGFloat(direction) * step)
                clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
                scroll.reflectScrolledClipView(clip)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(resized),
                                                   name: NSView.frameDidChangeNotification, object: clip)
            resized()
        }

        @objc private func resized() {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, let clip = enclosingScrollView?.contentView else { return }
                onHeight?(clip.bounds.height)
            }
        }
    }
}

private struct JumpRecoveryNotice: View {
    let recovery: JumpRecovery
    let ui: IslandUI
    let canRetry: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(recovery.message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text1)
            HStack(spacing: 8) {
                ForEach(recovery.buttons(canRetry: canRetry), id: \.target) { button in
                    action(button.label, button.target)
                }
                Spacer(minLength: 0)
                action("Dismiss", .dismissJumpRecovery)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: Metrics.jumpRecoveryHeight)
    }

    private func action(_ label: String, _ target: IslandTarget) -> some View {
        let hot = ui.hovered == target
        return Text(label)
            .font(.system(size: 12))
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .padding(.horizontal, 7)
            .frame(height: 25)
            .background(HoverFill(hot: hot, radius: 8))
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fillRaised))
            .islandTarget(target)
    }
}

/// A notice about Bellhop itself, above the sessions. Greys only: the one hue is the collapsed island's dot.
private struct StatusNoticeRow: View {
    let notice: StatusNotice
    let ui: IslandUI

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text1)
                if let detail = notice.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let button = notice.button { buttonView(button) }
        }
        .padding(.horizontal, 20)
        .frame(height: Metrics.statusNoticeHeight)
    }

    @ViewBuilder private var title: some View {
        if case .available = notice.update {
            ViewThatFits(in: .horizontal) {
                Text(notice.title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                // SwiftUI treats the dotted version as one word without soft break points.
                Text(notice.title.replacingOccurrences(of: ".", with: ".\u{200B}"))
                    .lineLimit(2)
                    .accessibilityLabel(notice.title)
            }
        } else {
            Text(notice.title).lineLimit(1)
        }
    }

    private func buttonView(_ button: (label: String, action: NoticeAction)) -> some View {
        let target = IslandTarget.notice(button.action)
        let hot = ui.hovered == target
        return Text(button.label)
            .font(.system(size: 12))
            .fixedSize()
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .padding(.horizontal, 9)
            .frame(height: 25)
            .background(HoverFill(hot: hot, radius: 8))
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fillRaised))
            .islandTarget(target)
            .accessibilityLabel(notice.buttonAccessibilityLabel)
    }
}

struct SectionHeader: View {
    let counts: [RowText.SectionCount]
    var questionCount = 0
    var questionsHot = false

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(counts.enumerated()), id: \.element.title) { index, section in
                if index > 0 {
                    Text("·").font(.system(size: 11)).accessibilityHidden(true)
                }
                Text(section.title)
                    .font(.system(size: 11))
                if let count = section.count {
                    Text("\(count)")
                        .font(.system(size: 11).monospacedDigit())
                }
            }
            Spacer()
            if questionCount > 0 { questionsButton }
        }
        .foregroundStyle(Theme.text3)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .frame(height: Metrics.sectionHeader, alignment: .center)
    }

    private var questionsButton: some View {
        Label("Questions \(questionCount)", systemImage: "chevron.right")
            .labelStyle(.titleAndIcon)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(questionsHot ? Theme.text1 : Theme.text2)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(HoverFill(hot: questionsHot, radius: 6))
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fillRaised))
            .islandTarget(.findQuestions)
            .id(IslandTarget.findQuestions)
            .accessibilityLabel("Show \(questionCount) open \(questionCount == 1 ? "question" : "questions")")
    }
}

/// The first-run guide or the ordinary empty list with a link to Agent connections.
struct EmptyLine: View {
    let ui: IslandUI
    var historyAvailable = false
    static let hooksTarget = IslandTarget.settings(.openHooks)

    var body: some View {
        if let guide = ui.setup {
            VStack(spacing: 0) {
                SetupGuideView(guide: guide, ui: ui)
                if historyAvailable {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        historyToggle
                    }
                    .padding(.horizontal, 10)
                    .frame(height: Metrics.noticeRow)
                }
            }
            .modifier(Stagger(index: 0))
        } else {
            ordinary
        }
    }

    private var historyToggle: some View {
        let hot = ui.hovered == .historyToggle
        return Text(ui.historyOpen ? "Hide history" : "Show history")
            .font(.system(size: 11))
            .foregroundStyle(hot ? Theme.text2 : Theme.text3)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(HoverFill(hot: hot, radius: 8))
            .islandTarget(.historyToggle)
            .id(IslandTarget.historyToggle)
    }

    private var ordinary: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text("Start a session after enabling its hooks.").font(.system(size: 12))
                Spacer(minLength: 0)
                if historyAvailable { historyToggle }
            }
            .foregroundStyle(Theme.text2)
            .padding(.horizontal, 10)
            .frame(height: Metrics.noticeRow)
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .accessibilityHidden(true)
                Text("Set Up Hooks")
                    .fontWeight(.medium)
                Text(ui.setupAgents.map(\.name).formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))
                    .foregroundStyle(Theme.text3)
                Spacer(minLength: 0)
                SettingsChevron()
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.text1)
            .padding(.horizontal, 10)
            .frame(height: Metrics.hooksRow)
            .background(HoverFill(hot: ui.hovered == Self.hooksTarget, radius: 8))
            .islandTarget(Self.hooksTarget)
            .id(Self.hooksTarget)
        }
        .modifier(Stagger(index: 0))
    }
}

// MARK: - Rows

/// Rows fade in `Motion.rowStagger` apart, rows past the sixth with the sixth. ImageRenderer never runs onAppear, so snapshots skip it.
struct Stagger: ViewModifier {
    let index: Int
    @Environment(\.bellhopSnapshot) private var snapshot
    @State private var shown = false

    func body(content: Content) -> some View {
        let on = shown || snapshot || index < 0
        content
            .opacity(on ? 1 : 0)
            .onAppear {
                guard !snapshot, index >= 0, !shown else { return }
                withAnimation(.easeOut(duration: Motion.rowFade).delay(Motion.staggerDelay(row: index))) { shown = true }
            }
    }
}

struct Hairline: View {
    var leading: CGFloat
    var trailing: CGFloat = 10

    var body: some View {
        Rectangle().fill(Theme.hairline).frame(height: 0.5)
            .padding(.leading, leading).padding(.trailing, trailing)
    }
}

struct SessionRow: View {
    let session: AgentSession
    let ui: IslandUI
    let labels: RowLabels
    var order = 0
    var animateIn = true
    var inPeek = false
    let referenceDate: Date?
    var visibleApproval: ApprovalDisplay?

    var jumpHint: Int? {
        guard !inPeek, ui.mode == .expanded, !ui.editorOpen, ui.showsJumpHints,
              (0..<9).contains(order) else { return nil }
        return order + 1
    }

    var body: some View {
        let s = session
        let shortcut = jumpHint
        let onDismiss = ui.hovered == .dismiss(s.id)
        let hot = DismissButton.isArmed(hovered: ui.hovered, id: s.id)
        let a = !inPeek && s.phase == .attention ? s.attention : nil
        let approvalReference = RowText.approvalReference(s, visibleApproval: visibleApproval)
        let rowHeight = Metrics.rowHeight(s, peek: inPeek, labels: labels, frozen: ui.frozen)
        let thirdLine = a?.hasAction == true || (!inPeek && Metrics.hasChildren(s))
        let compact = thirdLine && rowHeight < Metrics.rowHeight(s, peek: inPeek, labels: labels)
        let plan = RowMeasure.plan(s, labels: labels, peek: inPeek, frozen: ui.frozen)
        let fullTitle = labels.titles[s.id] ?? "New session"
        let meta = labels.metas[s.id]
        let keepsEnd = meta?.branch != nil || labels.trailing(s.id) != nil
        let metadata = MetaText(text: plan.text, fullFolder: plan.fullFolder, fullBranch: plan.fullBranch,
                                spokenText: plan.spokenText, keepsEnd: keepsEnd)
        let readout = inPeek ? SessionReadout.make([s], now: referenceDate ?? Date(), home: NSHomeDirectory()).first : nil
        let activity = (inPeek ? RowText.requestBehindFailure(s) : nil)
            ?? readout.flatMap { RowText.sessionActivity(s, readout: $0, detail: .standard) } ?? RowText.activity(s)
        HStack(alignment: .top, spacing: 12) {
            HarnessMark(phase: s.phaseForDisplay, agent: s.agent)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 0) {
                // The title has the first claim on the line; the meta sits beside it when both fit,
                // else on its own line. Harness and model are never hidden.
                HStack(alignment: .firstTextBaseline, spacing: RowText.metaGap) {
                    Text(fullTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(s.displayTitle == nil ? Theme.text2 : Theme.text1)
                        .lineLimit(1)
                        .truncationMode(labels.disambiguated.contains(s.id) ? .middle : .tail)
                        .layoutPriority(3)
                        .help(fullTitle)
                    if plan.placement == .inline {
                        // While placement is frozen, new folder context may need some of the title's width.
                        metadata.layoutPriority(plan.fullFolder == nil && !keepsEnd ? 1 : 4)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 16)
                if plan.placement == .below {
                    metadata
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: Metrics.metaLine, alignment: .topLeading)
                }
                ActivityLine(activity: activity,
                             accessibilityStatus: inPeek ? PeekPolicy.spokenStatus(
                                for: s, waiting: ui.approval.waiting.contains(s.id)) : nil)
                    .frame(height: 16).padding(.top, compact ? 1 : 4)
                if let a, a.hasAction {
                    ActionLine(attention: a, approvalReference: approvalReference)
                        .frame(height: 16).padding(.top, compact ? 1 : 6)
                } else if !inPeek, Metrics.hasChildren(s) {
                    ChildLine(session: s, referenceDate: referenceDate).frame(height: 16).padding(.top, compact ? 1 : 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            if !inPeek {
                VStack(alignment: .trailing, spacing: 4) {
                    Group {
                        if s.possiblyStaleApproval {
                            PossiblyStaleLabel()
                        } else {
                            Text(s.pillLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Theme.text2)
                                .lineLimit(1)
                        }
                    }
                    .frame(height: 16)
                    ZStack(alignment: .trailing) {
                        Elapsed(since: s.phaseSince, referenceDate: referenceDate).opacity(hot ? 0 : 1)
                        HStack(spacing: 3) {
                            Text("Jump ↗")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text2)
                                .fixedSize()
                            DismissButton(hot: onDismiss, id: s.id, armed: hot)
                        }
                        .opacity(hot ? 1 : 0)
                    }
                    .frame(height: 16)
                }
                .frame(width: 64, alignment: .trailing)
                .overlay(alignment: .topLeading) {
                    if let shortcut {
                        Text("\(shortcut)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(Theme.text3)
                            .fixedSize()
                            .frame(height: 16)
                            .offset(x: -10)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compact ? 4 : 11)
        .frame(height: rowHeight)
        .background(HoverFill(hot: hot).padding(.vertical, 1.5))
        .animation(Motion.rowHover, value: hot)
        .islandTarget(.jump(s.id))
        .accessibilityHint(shortcut.map { "Press \($0) to jump to this session" } ?? "")
        .modifier(Stagger(index: animateIn ? order : -1000))
    }
}

private struct PossiblyStaleLabel: View {
    var body: some View {
        Text(RowText.possiblyStale)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Theme.text2)
            .fixedSize()
    }
}

/// The × at a live row's far right, shown while the pointer is on the row. A click target of its
/// own, so the row's jump never fires for it, and only while it shows: an unseen × cannot be hit.
/// Registered at 20 x 22 pt, past the glyph, for an easy hit.
struct DismissButton: View {
    /// The pointer is on the × itself.
    let hot: Bool
    let id: String
    /// The row is hovered, so the × shows.
    let armed: Bool

    /// Whether the × of session `id`'s row shows, and so is a click target: the pointer is on the
    /// row or on its ×, and on nothing else.
    static func isArmed(hovered: IslandTarget?, id: String) -> Bool {
        hovered == .jump(id) || hovered == .dismiss(id)
    }

    var body: some View {
        if armed {
            glyph.islandTarget(.dismiss(id))
                .padding(.vertical, -3)  // the hit area is taller than the 16 pt line it sits on
                .padding(.trailing, -4)
        } else {
            glyph.padding(.vertical, -3).padding(.trailing, -4)
        }
    }

    private var glyph: some View {
        Image(systemName: "xmark")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .frame(width: 18, height: 18)
            .background(HoverDisc(hot: hot))
            .frame(width: 20, height: 22)
            .contentShape(Rectangle())
            .accessibilityLabel("Remove session")
    }
}

/// A row's harness, model, folder, branch and pull request in small proportional type.
struct MetaText: View {
    let text: String
    var fullFolder: String? = nil
    /// The whole `branch #n` text when the drawn branch was cut.
    var fullBranch: String? = nil
    /// What VoiceOver reads: `text` with the cut branch put back.
    var spokenText: String? = nil
    /// The row has a branch or pull request, which sit last: truncate in the middle so they survive.
    var keepsEnd = false
    var tone = Theme.text3

    @ViewBuilder
    var body: some View {
        if fullFolder != nil || fullBranch != nil || keepsEnd {
            label.truncationMode(.middle).help(tooltip).accessibilityLabel(Text(spokenText ?? text))
        } else {
            label.truncationMode(.tail)
        }
    }

    private var tooltip: String {
        [fullFolder, fullBranch].compactMap { $0 }.joined(separator: RowText.metaSeparator)
    }

    private var label: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(tone)
            .lineLimit(1)
            .layoutPriority(1)
    }
}

/// Line two of a live row.
struct ActivityLine: View {
    let activity: RowText.Activity
    var accessibilityStatus: String? = nil
    var tone = Theme.text2
    var mutedTone = Theme.text3

    @ViewBuilder
    var body: some View {
        if let original = activity.original {
            // A summary: the tooltip and VoiceOver keep the agent's own words, and a stale approval says so after them.
            // Combined, VoiceOver reads "Summary" (the glyph), then the summary, then the agent's words as the value.
            let value = accessibilityStatus.map { "\(original), \($0)" } ?? original
            line.accessibilityElement(children: .combine).help(original).accessibilityValue(value)
        } else if let accessibilityStatus {
            line.accessibilityElement(children: .combine).accessibilityValue(accessibilityStatus)
        } else {
            line
        }
    }

    private var line: some View {
        HStack(spacing: 6) {
            if let verb = activity.verb {
                Text(verb).font(.system(size: 12)).foregroundStyle(tone).lineLimit(1).fixedSize()
            }
            if activity.summarized {
                // A paraphrase is tellable from the agent's words: a small grey mark, no colour.
                Image(systemName: "text.alignleft")
                    .font(.system(size: 9))
                    .foregroundStyle(mutedTone)
                    .accessibilityLabel("Summary")
            }
            if !activity.text.isEmpty {
                Text(activity.text)
                    .font(activity.mono ? Theme.mono(11) : .system(size: 12))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(activity.mono ? .middle : .tail)
            }
            Spacer(minLength: 0)
        }
    }

    private var color: TextLevel {
        switch activity.style {
        case .normal: tone
        case .strong, .error: Theme.text1
        case .dim: mutedTone
        }
    }
}

/// Background shells: one line, at most three items, then "+n".
struct ChildLine: View {
    let session: AgentSession
    let referenceDate: Date?

    func childView(for item: RowText.ChildItem) -> ChildItemView {
        ChildItemView(item: item, referenceDate: referenceDate)
    }

    var body: some View {
        let kids = RowText.children(session, includeRunningAgents: false)
        HStack(spacing: 14) {
            ForEach(kids.items) { item in
                childView(for: item)
                    .transition(.opacity)
            }
            if kids.overflow > 0 {
                Text("+\(kids.overflow)").font(.system(size: 11)).foregroundStyle(Theme.text3).fixedSize()
            }
            Spacer(minLength: 0)
        }
        .animation(.easeOut(duration: Motion.subagentFade), value: kids.items.map(\.id))
    }
}

struct ChildItemView: View {
    let item: RowText.ChildItem
    let referenceDate: Date?

    var elapsed: Elapsed { Elapsed(since: item.since, size: 10.5, referenceDate: referenceDate) }

    var body: some View {
        let agent = item.kind == .agent
        HStack(spacing: 5) {
            Image(systemName: agent ? "arrow.triangle.branch" : "apple.terminal")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Theme.text3)
            Text(item.label)
                .font(agent ? .system(size: 11) : Theme.mono(10.5))
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
                .truncationMode(agent ? .tail : .middle)
            elapsed.fixedSize()
        }
        .layoutPriority(agent ? 1 : 0)
    }
}

/// The third line of a needs-you row.
struct ActionLine: View {
    let attention: Attention
    var approvalReference: String?

    var body: some View {
        let notice = attention.restartDetailsNotice
        if attention.kind == .question, notice == nil {
            OptionHints(options: attention.options)
        } else if let d = notice ?? approvalReference ?? attention.detail, !d.isEmpty {
            Text(d)
                .font(notice == nil && approvalReference == nil && attention.kind == .permission
                      ? Theme.mono(10.5) : .system(size: 12))
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Read-only answer labels; number keys belong to live-row navigation.
struct OptionHints: View {
    let options: [String]

    var body: some View {
        Text(RowText.optionHintsText(options))
            .font(.system(size: 12))
            .foregroundStyle(Theme.text2)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry
    /// Every row listed, for the "only when it varies" meta.
    let entries: [HistoryEntry]
    let ui: IslandUI
    var order = 0
    let referenceDate: Date?

    var relativeAge: String { Self.relative(entry.lastActive, now: referenceDate ?? Date()) }

    var body: some View {
        let hot = ui.hovered == .resume(entry.id)
        let relative = relativeAge
        let meta = RowText.historyMetaText(
            title: entry.title, full: RowText.historyMeta(entry, in: entries, relative: relative),
            short: RowText.historyMetaShort(entry, relative: relative), width: Metrics.historyColumn,
            measureTitle: RowMeasure.historyTitle, measureMeta: RowMeasure.meta)
        HStack(spacing: 12) {
            HarnessIcon(agent: entry.agent, size: 16)
                .opacity(0.7)
                .frame(width: Metrics.markColumn)
            Text(entry.title)
                .font(.system(size: 12))
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(3)
                .help(entry.title)
            Spacer(minLength: 8)
            ZStack(alignment: .trailing) {
                Text(meta)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .opacity(hot ? 0 : 1)
                Text("Resume").font(.system(size: 11)).foregroundStyle(Theme.text2).opacity(hot ? 1 : 0)
            }
            .lineLimit(1)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.historyRow)
        .background(HoverFill(hot: hot))
        .animation(Motion.rowHover, value: hot)
        .islandTarget(.resume(entry.id))
        .modifier(Stagger(index: order))
    }

    /// One formatter per format, zone and locale, so redrawing a row builds none. The key holds
    /// identifiers because an auto-updating zone or locale stays the same value when the Mac changes.
    private static var dayFormatters: [String: DateFormatter] = [:]

    private static func dayName(_ d: Date, format: String, timeZone: TimeZone, locale: Locale) -> String {
        let key = "\(format)|\(timeZone.identifier)|\(locale.identifier)"
        if let cached = dayFormatters[key] { return cached.string(from: d) }
        let f = DateFormatter()
        f.locale = Locale(identifier: locale.identifier)
        f.timeZone = TimeZone(identifier: timeZone.identifier) ?? timeZone
        f.dateFormat = format
        dayFormatters[key] = f
        return f.string(from: d)
    }

    /// "12m ago", "3h ago", "yesterday", "Mon", then "Nov 30".
    static func relative(_ d: Date, now: Date = Date(), timeZone: TimeZone = RowLabels.dayTimeZone,
                         locale: Locale = RowLabels.dayLocale) -> String {
        let secs = max(0, now.timeIntervalSince(d))
        if secs < 60 { return "just now" }
        if secs < 3600 { return "\(Int(secs / 60))m ago" }
        var cal = Calendar.current
        cal.timeZone = timeZone
        cal.locale = locale
        if cal.isDate(d, inSameDayAs: now) || secs < 12 * 3600 { return "\(Int(secs / 3600))h ago" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day ?? 0
        if days == 1 { return "yesterday" }
        return dayName(d, format: days < 7 ? "EEE" : "MMM d", timeZone: timeZone, locale: locale)
    }
}

/// The last Recent row: expands the section in place.
struct ShowMoreRow: View {
    let ui: IslandUI
    var order = 0

    var body: some View {
        let hot = ui.hovered == .showMore
        HStack {
            Text("Show more")
                .font(.system(size: 11))
                .foregroundStyle(hot ? Theme.text2 : Theme.text3)
                .padding(.leading, Metrics.textInset - 10)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.historyRow)
        .background(HoverFill(hot: hot))
        .animation(Motion.rowHover, value: hot)
        .islandTarget(.showMore)
        .modifier(Stagger(index: order))
    }
}

/// The first row of the history block: "History · 7". Shows the list, or hides it again.
struct HistoryToggleRow: View {
    let ui: IslandUI
    let count: Int
    var order = 0

    var body: some View {
        let hot = ui.hovered == .historyToggle
        HStack(spacing: 0) {
            Text("History · \(count)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(hot ? Theme.text2 : Theme.text3)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text3)
                .rotationEffect(.degrees(ui.historyOpen ? 90 : 0))
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.historyRow)
        .background(HoverFill(hot: hot))
        .animation(Motion.rowHover, value: hot)
        .animation(Motion.rowHover, value: ui.historyOpen)
        .accessibilityLabel(ui.historyOpen ? "Hide history" : "Show history, \(count) sessions")
        .islandTarget(.historyToggle)
        .modifier(Stagger(index: order))
    }
}

struct Elapsed: View {
    let since: Date
    var size: CGFloat = 11
    let referenceDate: Date?

    var body: some View {
        if let referenceDate {
            text(at: referenceDate)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { tl in
                text(at: tl.date)
            }
        }
    }

    private func text(at now: Date) -> some View {
        Text(Self.format(now.timeIntervalSince(since)))
            .font(.system(size: size).monospacedDigit())
            .foregroundStyle(Theme.text3)
    }

    static func format(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h\(String(format: "%02d", (s % 3600) / 60))"
    }
}

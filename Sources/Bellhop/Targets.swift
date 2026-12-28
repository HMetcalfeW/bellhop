import SwiftUI

/// Something in the island that can be clicked.
///
/// Clicks are routed by IslandController, not SwiftUI gestures: the island lives in a
/// non-activating panel that never becomes key, and there every click is a "first
/// mouse" click, which SwiftUI gestures don't reliably receive.
enum IslandTarget: Hashable {
    case open              // the collapsed island, or the peek outside its row
    case shareIslandCounts
    case restoreIslandDetails
    case jump(String)      // live session id
    case reviewPeek(String, requestID: String? = nil)
    case sessionDetails(String)
    case agentTree(String)
    case agentNode(session: String, agent: String)
    case resume(String)    // history session id
    case setup(SetupAction)  // a control of the first-run guide: Connect, Try Again, Repair, Details, Troubleshooting
    case showMore          // expands the history list
    case historyToggle     // shows or hides the history list
    case find
    case findQuestions
    case question(QuestionFocusAction)
    case openUsage
    case openMacResources
    case usageCostDetails
    case usage(UsageAction)
    case navigationBack(IslandDestination)
    case dismiss(String)   // removes a live session; the × on its row
    case settings(SettingsAction)  // the gear, and every control of the settings view; never closes the island
    case newTask(NewTaskAction)

    case retryJump
    case resumeClosedSession  // reopens a live Codex row whose terminal is gone, in Terminal
    case automationSettings
    case dismissJumpRecovery
    case notice(NoticeAction)  // the button on a status notice
    case externalNotice(ExternalNoticeAction, receivedOrder: UInt64? = nil)
    case openSignals
    case signalsDisclosure
    case returnBriefSession(id: String, context: UUID)
    case returnBriefSignal(SignalReceipt)
    case returnBriefQuestion(QuestionIndex.Entry.ID)
    case returnBriefAllQuestions
    case returnBriefCost
    case backToReturnBrief
    case dismissReturnBrief
    case approval(ApprovalAction)  // a control of the approval card or of a stub under it
    case approvalSessionDetails(String)
    case approvalSessionDismiss(String)
    /// The card's own stop in the keyboard order, and the pointer's target over its body. Performing
    /// it does nothing: Return, Space and Delete on a highlighted card decide nothing.
    case approvalCard

    var scrollID: Self {
        if case let .usage(action) = self { return .usage(action.scrollID) }
        return self
    }

    var isJumpRecoveryAction: Bool {
        self == .retryJump || self == .resumeClosedSession || self == .automationSettings || self == .dismissJumpRecovery
    }

    var isSafeNavigationOpener: Bool {
        switch self {
        case .open, .shareIslandCounts, .restoreIslandDetails, .reviewPeek, .navigationBack, .approval, .approvalCard,
             .approvalSessionDetails, .approvalSessionDismiss, .question:
            false
        default:
            true
        }
    }

    /// Part of the pinned approval card or its stubs, outside the scrolling list.
    var isApprovalSurface: Bool {
        switch self {
        case .approval, .approvalCard, .approvalSessionDetails, .approvalSessionDismiss: true
        default: false
        }
    }

    /// The live session a row or a pinned session control stands for.
    var sessionID: String? {
        switch self {
        case .jump(let id), .reviewPeek(let id, _), .dismiss(let id), .approvalSessionDetails(let id),
             .approvalSessionDismiss(let id): id
        default: nil
        }
    }

    /// The external signal `(source, id)` an external notice target stands for.
    var externalNoticeKey: ExternalNoticeKey? {
        if case .externalNotice(let action, _) = self { return action.key }
        return nil
    }

    var externalNoticeOrder: UInt64? {
        if case .externalNotice(_, let order) = self { return order }
        return nil
    }

    var isExternalNoticeTarget: Bool { externalNoticeKey != nil }

    var isSignalTarget: Bool {
        switch self {
        case .externalNotice, .openSignals, .signalsDisclosure: true
        default: false
        }
    }

    var isReturnBriefTarget: Bool {
        switch self {
        case .returnBriefSession, .returnBriefSignal, .returnBriefQuestion, .returnBriefAllQuestions,
             .returnBriefCost, .backToReturnBrief, .dismissReturnBrief: true
        default: false
        }
    }

    var agentTreeSessionID: String? {
        switch self {
        case .agentTree(let id), .agentNode(let id, _): id
        default: nil
        }
    }

    var sessionDetailsID: String? {
        switch self {
        case .sessionDetails(let id), .approvalSessionDetails(let id): id
        default: nil
        }
    }

    /// A row that names one session: its jump, or its ×. A click on one acts on that session, so it
    /// must land on the row the pointer was aimed at (`InteractionPolicy.click`).
    var namesSession: Bool {
        switch self {
        case .jump, .reviewPeek, .resume, .dismiss, .sessionDetails, .approvalSessionDetails, .approvalSessionDismiss: true
        default: false
        }
    }

    var isUpdateNoticeInstall: Bool {
        if case .notice(.update(.install)) = self { return true }
        return false
    }

    /// A click aimed at the previous row must never act on one that shifted under the pointer.
    var requiresRowAim: Bool {
        namesSession || isSignalTarget || isReturnBriefTarget || isUpdateNoticeInstall || isQuestionReaderTarget
            || isUsageControl || self == .openUsage || self == .openMacResources
    }

    var isUsageControl: Bool {
        if case .usage = self { return true }
        return false
    }

    var isQuestionReaderTarget: Bool {
        if case .question = self { return true }
        return false
    }

    /// The same row, whether the pointer is on the row or on its × / detail toggle.
    func isSameRow(as other: IslandTarget) -> Bool {
        if self == other { return true }
        // A peek may switch between local review and an external jump without changing sessions.
        if case .reviewPeek = self { return false }
        if case .reviewPeek = other { return false }
        if let ext = externalNoticeKey {
            guard ext == other.externalNoticeKey, externalNoticeOrder == other.externalNoticeOrder else { return false }
            if case .externalNotice(.open(_, _, let destination), _) = self,
               case .externalNotice(.open(_, _, let otherDestination), _) = other {
                return destination == otherDestination
            }
            return true
        }
        guard let id = sessionID else { return false }
        return id == other.sessionID
    }

    /// Whether this target is a row of the scrolling list, so a row scrolled out of view cannot
    /// be hit. The notch, the gear, tabs and buttons are always hittable.
    var inList: Bool {
        switch self {
        case .jump, .sessionDetails, .resume, .setup, .showMore, .historyToggle, .findQuestions, .dismiss, .agentTree, .agentNode,
             .usageCostDetails, .usage: true
        case .open, .shareIslandCounts, .restoreIslandDetails, .reviewPeek, .find, .openUsage, .openMacResources, .navigationBack,
             .retryJump, .resumeClosedSession, .automationSettings, .dismissJumpRecovery, .newTask, .notice,
             .externalNotice, .openSignals, .signalsDisclosure, .returnBriefSession, .returnBriefSignal,
             .returnBriefQuestion, .returnBriefAllQuestions, .returnBriefCost, .backToReturnBrief, .dismissReturnBrief,
             .approval, .approvalCard, .approvalSessionDetails, .approvalSessionDismiss: false
        case .question(let action):
            if case .select = action { true } else { false }
        case .settings(let action): action.inList
        }
    }

    /// Default scroll region used when a synthetic test builds a `TargetFrame` outside SwiftUI environment propagation.
    var fallbackScrollRegion: ScrollRegion? {
        switch self {
        case .jump, .sessionDetails, .resume, .setup, .showMore, .historyToggle, .findQuestions, .dismiss, .agentTree, .agentNode:
            .sessions
        case .question:
            inList ? .questions : nil
        case .externalNotice, .returnBriefSession, .returnBriefSignal, .returnBriefQuestion, .returnBriefAllQuestions:
            .externalSignals
        case .usageCostDetails, .usage:
            .subMode
        case .settings(let action):
            action.inList ? .subMode : nil
        case .open, .shareIslandCounts, .restoreIslandDetails, .reviewPeek, .find, .openUsage, .openMacResources, .navigationBack,
             .retryJump, .resumeClosedSession, .automationSettings, .dismissJumpRecovery,
             .newTask, .notice, .openSignals, .signalsDisclosure, .returnBriefCost, .backToReturnBrief, .dismissReturnBrief,
             .approval, .approvalCard, .approvalSessionDetails, .approvalSessionDismiss:
            nil
        }
    }
}

/// What a control of the approval card does. Allow and Deny carry the request id the card showed,
/// so a press can only ever answer that request.
enum ApprovalAction: Hashable {
    case allow(String)
    case deny(String)
    /// "Click to answer": makes a hover-opened island the user's. Decides nothing.
    case claim
    /// "Answer in Terminal": hands this session's requests back, then jumps.
    case terminal(String)
    /// The compact review is bound to this request even when its session has more waiting.
    case reviewTerminal(String)
    case showSessions
    /// A stub: opens this session's card. Decides nothing.
    case show(String)
}

/// Identifies one external signal within `ExternalNoticeStore`.
struct ExternalNoticeKey: Hashable, Sendable {
    let source: String
    let id: String
}

/// User actions routed on an external signal row.
enum ExternalNoticeAction: Hashable, Sendable {
    case open(source: String, id: String, destination: SignalDestination? = nil)
    case toggleDetail(source: String, id: String)
    case dismiss(source: String, id: String)

    var key: ExternalNoticeKey {
        switch self {
        case .open(let source, let id, _),
             .toggleDetail(let source, let id),
             .dismiss(let source, let id):
            ExternalNoticeKey(source: source, id: id)
        }
    }

    var source: String { key.source }
    var id: String { key.id }
}

/// Scrolling regions in the expanded island whose targets and native inputs clip to their viewport rect.
enum ScrollRegion: Hashable, Sendable {
    case sessions
    case externalSignals
    case subMode
    case questions
}

private struct ScrollRegionKey: EnvironmentKey {
    static let defaultValue: ScrollRegion? = nil
}

extension EnvironmentValues {
    /// The enclosing scrolling viewport in the island, or `nil` outside scrolling containers.
    var bellhopScrollRegion: ScrollRegion? {
        get { self[ScrollRegionKey.self] }
        set { self[ScrollRegionKey.self] = newValue }
    }
}

struct TargetFrame: Equatable {
    let target: IslandTarget
    let rect: CGRect  // in the "island" coordinate space (top-left origin, whole panel)
    var scrollRegion: ScrollRegion?

    init(target: IslandTarget, rect: CGRect) {
        self.target = target
        self.rect = rect
        self.scrollRegion = target.fallbackScrollRegion
    }

    init(target: IslandTarget, rect: CGRect, scrollRegion: ScrollRegion?) {
        self.target = target
        self.rect = rect
        self.scrollRegion = scrollRegion
    }
}

struct TargetFramesKey: PreferenceKey {
    static let defaultValue: [TargetFrame] = []
    static func reduce(value: inout [TargetFrame], nextValue: () -> [TargetFrame]) {
        value.append(contentsOf: nextValue())
    }
}

/// Visible viewport rectangles per `ScrollRegion`, so targets and native inputs scrolled out of view cannot be hit.
struct ScrollRegionsKey: PreferenceKey {
    static let defaultValue: [ScrollRegion: CGRect] = [:]
    static func reduce(value: inout [ScrollRegion: CGRect], nextValue: () -> [ScrollRegion: CGRect]) {
        for (region, rect) in nextValue() {
            value[region] = rect
        }
    }
}

private struct ScrollRegionViewportModifier: ViewModifier {
    let region: ScrollRegion

    func body(content: Content) -> some View {
        content
            .environment(\.bellhopScrollRegion, region)
            .background(
                GeometryReader { g in
                    Color.clear.preference(
                        key: ScrollRegionsKey.self,
                        value: [region: g.frame(in: .named(IslandSpace.name))]
                    )
                }
            )
    }
}

extension View {
    /// Publishes this container's visible frame as the viewport for `region` and propagates `region`
    /// via `@Environment(\.bellhopScrollRegion)` to descendant targets and native regions.
    func scrollRegionViewport(_ region: ScrollRegion) -> some View {
        modifier(ScrollRegionViewportModifier(region: region))
    }
}

enum IslandSpace {
    static let name = "island"
}

private struct IslandPerformKey: EnvironmentKey {
    static let defaultValue: ((IslandTarget) -> Void)? = nil
}

extension EnvironmentValues {
    /// Runs a target's action. Set by the controller; snapshots set nothing, so it is a no-op there.
    var islandPerform: ((IslandTarget) -> Void)? {
        get { self[IslandPerformKey.self] }
        set { self[IslandPerformKey.self] = newValue }
    }
}

/// Registers the frame for click routing and exposes the view as a button to accessibility.
/// An accessibility press is deliberate, so it skips the click-count and guard rules. The approval
/// buttons are the exception: the controller treats their press as its own input kind and asks
/// the arming rules before it decides anything.
struct IslandTargetModifier: ViewModifier {
    let target: IslandTarget
    var isToggle = false
    @Environment(\.islandPerform) private var perform
    @Environment(\.bellhopScrollRegion) private var scrollRegion

    func body(content: Content) -> some View {
        let button = content
            .background(
                GeometryReader { g in
                    Color.clear.preference(
                        key: TargetFramesKey.self,
                        value: [TargetFrame(target: target,
                                            rect: g.frame(in: .named(IslandSpace.name)),
                                            scrollRegion: scrollRegion)]
                    )
                }
            )
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isToggle ? .isToggle : .isButton)
            .accessibilityAction { perform?(target) }
        if target.isSafeNavigationOpener {
            button.modifier(IslandAccessibilityFocus(destination: .target(target)))
        } else {
            button
        }
    }
}

extension View {
    /// Registers this view's frame as a click target. Read `ui.hovered == target` for hover styling.
    func islandTarget(_ target: IslandTarget, isToggle: Bool = false) -> some View {
        modifier(IslandTargetModifier(target: target, isToggle: isToggle))
    }
}

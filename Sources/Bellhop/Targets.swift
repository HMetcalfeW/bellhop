import SwiftUI

/// Something in the island that can be clicked.
///
/// Clicks are routed by IslandController, not SwiftUI gestures: the island lives in a
/// non-activating panel that never becomes key, and there every click is a "first
/// mouse" click, which SwiftUI gestures don't reliably receive.
enum IslandTarget: Hashable {
    case open              // the collapsed island, or the peek outside its row
    case jump(String)      // live session id
    case agentTree(String)
    case agentNode(session: String, agent: String)
    case resume(String)    // history session id
    case setup(SetupAction)  // a control of the first-run guide: Connect, Try Again, Repair, Details, Troubleshooting
    case showMore          // expands the history list
    case historyToggle     // shows or hides the history list
    case find
    case findQuestions
    case dismiss(String)   // removes a live session; the × on its row
    case settings(SettingsAction)  // the gear, and every control of the settings view; never closes the island
    case newTask(NewTaskAction)

    case retryJump
    case resumeClosedSession  // reopens a live Codex row whose terminal is gone, in Terminal
    case automationSettings
    case dismissJumpRecovery
    case notice(NoticeAction)  // the button on a status notice
    case approval(ApprovalAction)  // a control of the approval card or of a stub under it
    /// The card's own stop in the keyboard order, and the pointer's target over its body. Performing
    /// it does nothing: Return, Space and Delete on a highlighted card decide nothing.
    case approvalCard

    var isJumpRecoveryAction: Bool {
        self == .retryJump || self == .resumeClosedSession || self == .automationSettings || self == .dismissJumpRecovery
    }

    /// Part of the approval card or its stubs: none of these is a row of the list, none is a key row
    /// except the card itself, and none names a session for Delete or the right-click menu.
    var isApprovalSurface: Bool {
        switch self {
        case .approval, .approvalCard: true
        default: false
        }
    }

    /// The live session a row, or its ×, stands for.
    var sessionID: String? {
        switch self {
        case .jump(let id), .dismiss(let id): id
        default: nil
        }
    }

    var agentTreeSessionID: String? {
        switch self {
        case .agentTree(let id), .agentNode(let id, _): id
        default: nil
        }
    }

    /// A row that names one session: its jump, or its ×. A click on one acts on that session, so it
    /// must land on the row the pointer was aimed at (`InteractionPolicy.click`).
    var namesSession: Bool {
        switch self {
        case .jump, .resume, .dismiss: true
        default: false
        }
    }

    /// The same row, whether the pointer is on the row or on its ×.
    func isSameRow(as other: IslandTarget) -> Bool {
        if self == other { return true }
        guard let id = sessionID else { return false }
        return id == other.sessionID
    }

    /// Whether this target is a row of the scrolling list, so a row scrolled out of view cannot
    /// be hit. The notch, the gear, tabs and buttons are always hittable.
    var inList: Bool {
        switch self {
        case .jump, .resume, .setup, .showMore, .historyToggle, .findQuestions, .dismiss, .agentTree, .agentNode: true
        case .open, .find, .retryJump, .resumeClosedSession, .automationSettings, .dismissJumpRecovery, .newTask, .notice,
             .approval, .approvalCard: false
        case .settings(let action): action.inList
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
    /// A stub: opens this session's card. Decides nothing.
    case show(String)
}

struct TargetFrame: Equatable {
    let target: IslandTarget
    let rect: CGRect  // in the "island" coordinate space (top-left origin, whole panel)
}

struct TargetFramesKey: PreferenceKey {
    static let defaultValue: [TargetFrame] = []
    static func reduce(value: inout [TargetFrame], nextValue: () -> [TargetFrame]) {
        value.append(contentsOf: nextValue())
    }
}

/// The visible region of the scrolling list, so rows scrolled out of view can't be hit.
struct ListRegionKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let n = nextValue() { value = n }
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

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { g in
                    Color.clear.preference(
                        key: TargetFramesKey.self,
                        value: [TargetFrame(target: target, rect: g.frame(in: .named(IslandSpace.name)))]
                    )
                }
            )
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isToggle ? .isToggle : .isButton)
            .accessibilityAction { perform?(target) }
    }
}

extension View {
    /// Registers this view's frame as a click target. Read `ui.hovered == target` for hover styling.
    func islandTarget(_ target: IslandTarget, isToggle: Bool = false) -> some View {
        modifier(IslandTargetModifier(target: target, isToggle: isToggle))
    }
}

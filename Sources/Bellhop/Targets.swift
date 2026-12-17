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
    case dismiss(String)   // removes a live session; the × on its row
    case settings(SettingsAction)  // the gear, and every control of the settings view; never closes the island
    case newTask(NewTaskAction)

    case retryJump
    case resumeClosedSession  // reopens a live Codex row whose terminal is gone, in Terminal
    case automationSettings
    case dismissJumpRecovery
    case notice(NoticeAction)  // the button on a status notice

    var isJumpRecoveryAction: Bool {
        self == .retryJump || self == .resumeClosedSession || self == .automationSettings || self == .dismissJumpRecovery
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
        case .jump, .resume, .setup, .showMore, .historyToggle, .dismiss, .agentTree, .agentNode: true
        case .open, .find, .retryJump, .resumeClosedSession, .automationSettings, .dismissJumpRecovery, .newTask, .notice: false
        case .settings(let action): action.inList
        }
    }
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
/// An accessibility press is deliberate, so it skips the click-count and guard rules.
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

import AppKit
import BellhopSupport

/// What a mouse-down does. Decided here, executed by IslandController.
enum ClickAction: Equatable {
    case none
    case expand
    case perform(IslandTarget)
}

struct ClickInput {
    /// The effective mode on screen.
    var shown: IslandMode
    /// The smallest target under the point; nil when collapsed.
    var target: IslandTarget?
    var clickCount: Int
    /// Event timestamp minus the moment the island opened (a peek appearing counts as an open).
    var sinceOpen: TimeInterval?
    /// Time since the settings page changed or, for Turn Off, since its question opened or moved.
    /// A click this soon is aimed at what was there before.
    var sinceSettingsChange: TimeInterval?
    /// Time since the target under the pointer last changed while the pointer stood still: the
    /// rows moved under it. A click this soon is aimed at what was there before. Nil: never moved.
    var sinceTargetChange: TimeInterval?
    /// The target the island highlighted when the click arrived, before it re-read the pointer.
    /// Nil: nothing was highlighted.
    var highlighted: IslandTarget?
    /// The highlight follows the keyboard, not the pointer, so it says nothing about the aim.
    var highlightFollowsKeyboard = false
    /// The pointer moved since the highlight was last drawn (a click that arrived with no mouse-move
    /// before it): the highlight is stale because the pointer just got there, not because it is wrong.
    var pointerMoved = false
    /// Time since the approval card or its stubs appeared, disappeared or changed height: the list
    /// moved under the pointer, so a click this soon is aimed at what was there before. Nil: never.
    var sinceApprovalChange: TimeInterval?
}

extension Motion {
    /// After rows move under a resting pointer, a click on a session's row is dropped for this long:
    /// the owner aimed at the row that was there.
    static let targetSettle: TimeInterval = 0.4
    /// How far the pointer must travel after rows moved for that to count as the owner aiming again.
    static let reaimDistance: CGFloat = 2
    /// Rows that change within this long of a scroll event moved because of the scroll: the highlight
    /// follows them, and nothing is held back.
    static let scrollWindow: TimeInterval = 0.3
}

enum InteractionPolicy {
    /// Opening is idempotent and nothing inside the island closes it.
    static func click(_ i: ClickInput) -> ClickAction {
        if i.shown == .collapsed { return .expand }
        guard let target = i.target else { return .none }
        if target == .open { return .expand }
        // A settings control takes one single click. A double-click's second click lands on whatever
        // the first one brought under the pointer (a page, a question), so it never acts; nor does any
        // click right after the page changed. The guard also protects the gear from a click aimed at the notch.
        if case .settings(let action) = target {
            if i.clickCount > 1, !action.survivesRepeatedClicks { return .none }
            if let s = i.sinceOpen, s < Motion.rowClickGuard { return .none }
            if let s = i.sinceSettingsChange, s < Motion.rowClickGuard { return .none }
            return .perform(target)
        }
        if i.clickCount > 1 { return .none }
        if let s = i.sinceOpen, s < Motion.rowClickGuard { return .none }
        if target.inList || target.requiresRowAim || target.isApprovalSurface,
           let s = i.sinceApprovalChange, s < Motion.rowClickGuard { return .none }
        if target.requiresRowAim, !aimedAtRow(target, i) { return .none }
        if target.isJumpRecoveryAction, let s = i.sinceSettingsChange, s < Motion.rowClickGuard { return .none }
        return .perform(target)
    }

    /// Whether a click on a session's row was aimed at it: the highlight the owner saw is this row
    /// (or nothing was highlighted), and no row has moved under the pointer for `targetSettle`.
    /// A click that fails this only refreshes the highlight.
    private static func aimedAtRow(_ target: IslandTarget, _ i: ClickInput) -> Bool {
        if let s = i.sinceTargetChange, s < Motion.targetSettle { return false }
        guard !i.pointerMoved, !i.highlightFollowsKeyboard, let seen = i.highlighted else { return true }
        return seen.isSameRow(as: target)
    }

    /// Right-click, or ctrl-left-click (which AppKit also treats as a context click).
    static func isMenuClick(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        switch type {
        case .rightMouseDown: true
        case .leftMouseDown: modifiers.contains(.control)
        default: false
        }
    }

    /// Whether the pointer is over the island. Once inside, the edge sits `hitHysteresis` further out.
    static func inHitRegion(_ p: CGPoint, body: CGRect, wasInside: Bool) -> Bool {
        let rect = wasInside ? body.insetBy(dx: -Motion.hitHysteresis, dy: -Motion.hitHysteresis) : body
        return rect.contains(p)
    }
}

/// When a resting pointer opens the collapsed island. Pure: the controller feeds samples in and
/// runs the timer it asks for.
struct HoverPolicy {
    enum Timer: Equatable {
        case cancel
        case schedule(TimeInterval)
        case keep
    }

    /// Hover-open fires only once the pointer has been outside the collapsed body for a moment.
    private(set) var armed = true
    private var outsideSince: TimeInterval?
    private var anchor: CGPoint?
    private var deadline: TimeInterval?
    private var lastCloseAt: TimeInterval?
    private var lastCloseByLeave = false

    /// Call on every transition to collapsed, then sample the pointer at once so the re-arm
    /// clock starts for a pointer that is already outside.
    mutating func collapsed(byLeave: Bool, at t: TimeInterval) {
        armed = false
        outsideSince = nil
        anchor = nil
        deadline = nil
        lastCloseAt = t
        lastCloseByLeave = byLeave
    }

    mutating func sample(at t: TimeInterval, point: CGPoint?, inside: Bool,
                         eligible: Bool, pinnedTop: Bool) -> Timer {
        guard inside, let point else {
            if outsideSince == nil { outsideSince = t }
            anchor = nil
            deadline = nil
            return .cancel
        }
        if !armed {
            guard let since = outsideSince, t - since >= Motion.rearmOutside else {
                outsideSince = nil
                return .cancel
            }
            armed = true
            outsideSince = nil
        }
        guard eligible else {
            anchor = nil
            deadline = nil
            return .cancel
        }
        if let at = lastCloseAt, lastCloseByLeave, t - at < Motion.quickReentry {
            anchor = point
            deadline = t
            return .schedule(0)
        }
        if let a = anchor, pinnedTop || hypot(point.x - a.x, point.y - a.y) <= Motion.dwellSlop {
            return .keep
        }
        anchor = point
        deadline = t + Motion.dwell
        return .schedule(Motion.dwell)
    }

    func shouldOpen(at t: TimeInterval) -> Bool {
        guard armed, anchor != nil, let d = deadline else { return false }
        return t >= d
    }
}

/// How long a peek stays, with hover pausing it. Pure: times are passed in.
struct PeekClock {
    private(set) var startedAt: TimeInterval?
    private var endsAt: TimeInterval?
    private var pausedRemaining: TimeInterval?

    static func duration(for phase: Phase) -> TimeInterval {
        switch phase {
        case .attention: Motion.peekNeedsYou
        case .error: Motion.peekError
        default: Motion.peekDone
        }
    }

    static func duration(forExternal urgency: ExternalNoticeUrgency) -> TimeInterval {
        switch urgency {
        case .attention: Motion.peekNeedsYou
        case .error: Motion.peekError
        case .done: Motion.peekDone
        }
    }

    mutating func start(duration: TimeInterval, at t: TimeInterval) {
        startedAt = t
        endsAt = t + duration
        pausedRemaining = nil
    }

    mutating func pause(at t: TimeInterval) {
        guard let end = endsAt else { return }
        pausedRemaining = max(0, end - t)
        endsAt = nil
    }

    /// Restarts the clock and returns how long the peek has left: at least `peekResumeMin`.
    mutating func resume(at t: TimeInterval) -> TimeInterval {
        let left = pausedRemaining ?? endsAt.map { max(0, $0 - t) } ?? 0
        let wait = max(left, Motion.peekResumeMin)
        endsAt = t + wait
        pausedRemaining = nil
        return wait
    }

    mutating func stop() {
        startedAt = nil
        endsAt = nil
        pausedRemaining = nil
    }

    /// True while hover holds the peek open: the clock has no end until the pointer leaves.
    var isPaused: Bool { pausedRemaining != nil }

    /// True when a transition arrives within `peekCoalesce` of the peek starting: it joins the
    /// current peek instead of restarting it.
    func coalesces(at t: TimeInterval) -> Bool {
        guard let s = startedAt else { return false }
        return t - s < Motion.peekCoalesce
    }
}

/// What a collapsed-island peek currently announces: a live session or an external signal.
enum PeekSubject: Hashable, Sendable {
    case session(String)
    case external(ExternalNoticeKey)

    static func external(source: String, id: String) -> PeekSubject {
        .external(ExternalNoticeKey(source: source, id: id))
    }

    var sessionID: String? {
        if case .session(let id) = self { return id }
        return nil
    }

    var externalKey: ExternalNoticeKey? {
        if case .external(let key) = self { return key }
        return nil
    }
}

/// Unified peek priority tiers (smaller value = higher priority).
/// An active approval suppresses all peeks before this ordering runs.
enum PeekPriority: Int, Comparable, Sendable {
    case sessionAttention = 0
    case sessionError
    case sessionPendingReview
    case externalUrgent
    case sessionYourTurn
    case externalDone
    case sessionPassive

    static func < (lhs: PeekPriority, rhs: PeekPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static func of(sessionPhase phase: Phase) -> PeekPriority {
        switch phase {
        case .attention: .sessionAttention
        case .error: .sessionError
        case .yourTurn: .sessionYourTurn
        case .working, .idle: .sessionPassive
        }
    }

    static func of(session: AgentSession, localWaiting: Set<String>) -> PeekPriority {
        if localWaiting.contains(session.id) { return of(sessionPhase: session.phase) }
        if session.hasOnlyCodexWorkerPermissions { return .sessionPendingReview }
        return of(sessionPhase: session.phaseForDisplay)
    }

    static func of(externalUrgency urgency: ExternalNoticeUrgency) -> PeekPriority {
        switch urgency {
        case .attention, .error: .externalUrgent
        case .done: .externalDone
        }
    }

    var isUrgent: Bool {
        switch self {
        case .sessionAttention, .sessionError, .sessionPendingReview, .externalUrgent:
            true
        case .sessionYourTurn, .externalDone, .sessionPassive:
            false
        }
    }
}

/// Urgent alerts always replace a less urgent peek and receive their full duration.
/// Coalescing only joins alerts of equal priority; finishes cannot hide a question.
enum PeekPolicy {
    static func replaces(current: Phase, incoming: Phase, coalescing: Bool) -> Bool {
        replaces(current: PeekPriority.of(sessionPhase: current),
                 incoming: PeekPriority.of(sessionPhase: incoming),
                 coalescing: coalescing)
    }

    static func replaces(current: PeekPriority, incoming: PeekPriority, coalescing: Bool) -> Bool {
        if current != incoming { return incoming < current }
        return !coalescing
    }

    /// Chooses the highest-priority peek subject across notable sessions and alert-eligible
    /// external notices, returning `nil` whenever `approvalBlocking` is `true`.
    static func selectSubject(
        sessions: [AgentSession],
        externalNotices: [StoredExternalNotice],
        approvalBlocking: Bool,
        localWaiting: Set<String> = []
    ) -> PeekSubject? {
        guard !approvalBlocking else { return nil }
        let session = sessions.min {
            PeekPriority.of(session: $0, localWaiting: localWaiting) < PeekPriority.of(session: $1, localWaiting: localWaiting)
        }
        if let session, PeekPriority.of(session: session, localWaiting: localWaiting) < .externalUrgent {
            return .session(session.id)
        }
        if let urgentExternal = externalNotices.first(where: {
            ($0.urgency == .attention || $0.urgency == .error) && $0.behavior?.alertEligible == true
        }) {
            return .external(source: urgentExternal.source, id: urgentExternal.id)
        }
        if let session, session.phaseForDisplay == .yourTurn {
            return .session(session.id)
        }
        if let doneExternal = externalNotices.first(where: {
            $0.urgency == .done && $0.behavior?.alertEligible == true
        }) {
            return .external(source: doneExternal.source, id: doneExternal.id)
        }
        return nil
    }

    /// What a peek on a changed alert becomes: a more urgent alert that is fresh for the series
    /// (began at or after `since`, which defaults to the changed alert's own start), else the
    /// changed alert itself. A stale alert never comes back this way.
    static func replacement(for incoming: AgentSession, sessions: [AgentSession], since: Date? = nil,
                            localWaiting: Set<String> = []) -> AgentSession {
        let priority = PeekPriority.of(session: incoming, localWaiting: localWaiting)
        return freshAlerts(in: sessions, since: since ?? incoming.peekAlertSince, excluding: incoming.id)
            .filter { PeekPriority.of(session: $0, localWaiting: localWaiting) < priority }
            .min {
                PeekPriority.of(session: $0, localWaiting: localWaiting) < PeekPriority.of(session: $1, localWaiting: localWaiting)
            } ?? incoming
    }

    /// What the peek shows at its right. A live approval waiter comes first: its card still needs the
    /// click, so a stale worker request must not replace the prompt to answer.
    enum Trailing: Equatable { case clickToAnswer, possiblyStale, elapsed, nothing }

    static func trailing(for session: AgentSession, waiting: Bool, count: Int) -> Trailing {
        if waiting { return .clickToAnswer }
        if session.possiblyStaleApprovalForDisplay { return .possiblyStale }
        return count <= 1 ? .elapsed : .nothing
    }

    /// What VoiceOver hears for the peek's trailing text, from the same rule as `trailing`, so the spoken
    /// and the drawn text cannot disagree. Elapsed time is already read from its own element.
    static func spokenStatus(for session: AgentSession, waiting: Bool) -> String? {
        switch trailing(for: session, waiting: waiting, count: 1) {
        case .clickToAnswer: "Click to answer"
        case .possiblyStale: RowText.possiblyStale
        case .elapsed, .nothing: nil
        }
    }

    static func attentionCount(_ sessions: [AgentSession]) -> Int {
        Set(sessions.filter { $0.phase == .attention || $0.phase == .error }.map(\.id)).count
    }

    // What a peek covers. A peek series starts when the island, collapsed, shows its first alert;
    // `since` is when that alert began. Another alert belongs to the series only if it began at
    // or after `since` ("fresh"). One that was already waiting then has been announced, or sits
    // in the list, so it neither comes back when the shown alert resolves nor adds to the
    // header's count. Both the re-peek and the count use this one rule.

    static func isAlert(_ s: AgentSession) -> Bool { s.phase == .attention || s.phase == .error }

    /// The alerts other than `id` that are fresh for the series, most urgent first when `sessions`
    /// is in `SessionStore.ordered` order.
    static func freshAlerts(in sessions: [AgentSession], since: Date, excluding id: String) -> [AgentSession] {
        sessions.filter { $0.id != id && isAlert($0) && $0.peekAlertSince >= since }
    }

    /// The header's count for a peek on `shown`: itself and the fresh alerts beside it.
    static func peekCount(shown: AgentSession, since: Date?, in sessions: [AgentSession]) -> Int {
        guard isAlert(shown) else { return 1 }
        return attentionCount([shown] + freshAlerts(in: sessions, since: since ?? shown.peekAlertSince, excluding: shown.id))
    }

    static func peekDecisionIDs(shown: AgentSession, since: Date?, in sessions: [AgentSession],
                                localWaiting: Set<String>) -> Set<String> {
        let fresh = [shown] + freshAlerts(in: sessions, since: since ?? shown.peekAlertSince, excluding: shown.id)
        let pending = RowText.pendingWorkerReviewIDs(in: fresh, localWaiting: localWaiting)
        return WaitingSessions.ids(in: fresh, localWaiting: localWaiting).subtracting(pending)
    }

    /// The peek's bell: a `nil` count draws it bare.
    struct Bell: Equatable { let count: Int? }

    /// Only a shown session that is itself waiting carries a bell, so another session's prompt is
    /// never read as this one's.
    static func peekBell(shown: AgentSession, since: Date?, in sessions: [AgentSession],
                         localWaiting: Set<String>) -> Bell? {
        let waiting = peekDecisionIDs(shown: shown, since: since, in: sessions, localWaiting: localWaiting)
        guard waiting.contains(shown.id) else { return nil }
        return Bell(count: waiting.count > 1 ? waiting.count : nil)
    }
}

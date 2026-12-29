import SwiftUI

enum WaitingSessions {
    /// Rows are top-level sessions. A child's request belongs to its parent, and the coordinator's
    /// live waiters can outlast the row event. A stale worker approval alone is uncertain.
    static func ids(in sessions: [AgentSession], localWaiting: Set<String>) -> Set<String> {
        Set(sessions.lazy.filter { session in
            localWaiting.contains(session.id)
                || (session.phaseForDisplay == .attention && (!session.possiblyStaleApprovalForDisplay || session.openQuestions != nil))
        }.map(\.id))
    }
}

struct IslandBellSummary: Equatable {
    enum Status: String {
        case check = "Check"
        case failed = "Failed"
        case pendingReview = "Pending review"
        case ready = "Ready"
        case stale = "Stale"
        case working = "Working"

        var routineSymbol: String? {
            switch self {
            case .working: "waveform"
            case .ready: "checkmark"
            case .stale: "clock"
            case .pendingReview: "hourglass"
            case .check, .failed: nil
            }
        }

        var phase: Phase {
            switch self {
            case .check: .attention
            case .failed: .error
            case .pendingReview: .idle
            case .ready: .yourTurn
            case .stale, .working: .working
            }
        }
    }

    let sessionCount: Int
    let waitingCount: Int
    let status: Status?

    init(_ sessions: [AgentSession], localWaiting: Set<String>, now: Date) {
        let pending = RowText.pendingWorkerReviewIDs(in: sessions, localWaiting: localWaiting)
        waitingCount = WaitingSessions.ids(in: sessions, localWaiting: localWaiting).subtracting(pending).count
        let lit = !RowText.isQuiet(sessions, now: now) || waitingCount > 0
        sessionCount = lit ? Set(sessions.lazy.map(\.id)).count : 0
        if lit && sessions.contains(where: { $0.phaseForDisplay == .error }) {
            status = .failed
        } else if lit && waitingCount == 0 {
            status = Self.routineStatus(sessions, now: now)
        } else {
            status = nil
        }
    }

    private static func routineStatus(_ sessions: [AgentSession], now: Date) -> Status? {
        // A stale worker permission says nothing about the other sessions, so it names the state only alone.
        let others = sessions.filter { !($0.hasOnlyCodexWorkerPermissions && $0.possiblyStaleApproval) }
        if others.isEmpty { return sessions.isEmpty ? nil : .stale }
        let phase = others.map(\.phaseForDisplay).min { $0.rank < $1.rank }
        switch phase {
        case .attention:
            if others.contains(where: { $0.phaseForDisplay == .attention && !$0.hasOnlyCodexWorkerPermissions }) {
                return .check
            }
            return .pendingReview
        case .error: return .failed
        case .yourTurn, .idle: return .ready
        case .working:
            let observations = sessions.lazy.filter { $0.phase == .working }.map {
                SessionReadout.freshness(at: $0.updatedAt, now: now)
            }
            if observations.contains(where: \.isFresh) { return .working }
            let hasStaleObservation = observations.contains {
                if case .stale = $0 { return true }
                return false
            }
            return hasStaleObservation ? .stale : .check
        case nil: return nil
        }
    }

    var sessionLabel: String { RowText.headerLeft(sessionCount: sessionCount, agents: 0) }
    var sessionCountText: String { String(sessionCount) }
    var usesRoutineMarks: Bool { status?.routineSymbol != nil }

    static let wingInset: CGFloat = 10
    static let wingSpacing: CGFloat = 6
    static let routineSymbolWidth: CGFloat = 16
    static let stackWidth: CGFloat = 12
    static let stackSpacing: CGFloat = 5
    static let signalSpacing: CGFloat = 4
    static let signalFontSize: CGFloat = 11
    static let countFontSize: CGFloat = 12
    private static let routineWing: CGFloat = 32
    private static let routineInset: CGFloat = 6
    private static let stateFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: countFontSize, weight: .semibold)

    func wingWidth(notice: Bool, updateAvailable: Bool = false, signalCount: Int = 0) -> CGFloat {
        guard sessionCount > 0 || notice || updateAvailable || signalCount > 0 else { return 0 }
        let routine = usesRoutineMarks
        let stack = routine ? 0 : Self.stackWidth + Self.stackSpacing
        let sessions = sessionCount > 0 ? stack + RowMeasure.width(sessionCountText, Self.countFont) : 0
        var right: [CGFloat] = []
        if routine {
            right.append(Self.routineSymbolWidth)
        } else if let status {
            // StateWord puts a 6 pt dot and a 6 pt gap before the failure label.
            right.append(RowMeasure.width(status.rawValue, Self.stateFont) + (status == .failed ? 12 : 0))
        }
        if waitingCount > 0 {
            right.append(DecisionBell.glyphWidth + DecisionBell.countSpacing
                         + RowMeasure.width(String(waitingCount), Self.countFont))
        }
        if notice { right.append(NoticeMark.diameter) }
        if updateAvailable { right.append(UpdateMark.width) }
        if signalCount > 0 {
            let font = NSFont.monospacedDigitSystemFont(ofSize: Self.signalFontSize, weight: .semibold)
            right.append(NoticeMark.diameter + Self.signalSpacing + RowMeasure.width(String(signalCount), font))
        }
        let indicators = right.reduce(0, +) + CGFloat(max(0, right.count - 1)) * Self.wingSpacing
        // Center routine marks with room on both sides, including beside the camera housing.
        let padding = routine ? 2 * Self.routineInset : Self.wingInset
        return max(routine ? Self.routineWing : Metrics.wing, max(sessions, indicators) + padding)
    }
}

struct DecisionPeekContent: Equatable {
    let kind: String
    let phase: Phase
    let asker: String
    let request: String
    let destination: String
    let target: IslandTarget
    let spokenValue: String

    init?(_ session: AgentSession, localWaiting: Set<String>, permission: LocalRequest? = nil) {
        let local = localWaiting.contains(session.id)
        let phaseForPeek = local ? session.phase : session.phaseForDisplay
        guard phaseForPeek == .attention || (local && phaseForPeek != .error) else { return nil }
        if let permission, permission.sessionID == session.id, Self.showsPermission(for: session) {
            kind = "Permission"
            phase = .attention
            let requester = ApprovalCardView.requester(permission, session: session)
            asker = requester.map { "\($0.display) · \(session.harnessLabel)" } ?? session.harnessLabel
            request = ApprovalDetail.spoken(permission.detail.question)
            destination = "Review in Bellhop"
            target = .reviewPeek(session.id, requestID: permission.id)
            spokenValue = request
            return
        }
        target = local ? .reviewPeek(session.id) : .jump(session.id)

        let workerReview = session.hasOnlyCodexWorkerPermissions && !local
        phase = workerReview ? .idle : .attention
        let shown = local ? (attention: session.attention, from: session.attentionFrom) : session.attentionForDisplay
        let attention = shown.attention
        if workerReview {
            kind = "Pending review"
            request = RowText.workerReviewRequest(session)
        } else {
            kind = switch attention?.kind {
            case .question: "Question"
            case .permission: "Permission"
            case .plan: "Plan review"
            case .input, nil: local ? "Permission" : "Needs you"
            }
            request = switch attention?.kind {
            case .question, .plan:
                attention?.restartDetailsNotice ?? attention?.detail ?? attention?.title ?? "Waiting for you"
            case .permission, .input, nil:
                attention?.restartDetailsNotice ?? attention?.title ?? (local ? "Approval requested" : "Waiting for you")
            }
        }
        if let childID = shown.from {
            let child = session.subagents.first(where: { $0.id == childID })
            let name = child.map { session.agent == CodexHistory.agent ? $0.displayLabel : $0.type }
            asker = "\(name.flatMap { $0.isEmpty ? nil : $0 } ?? "Subagent") · \(session.harnessLabel)"
        } else {
            asker = session.harnessLabel
        }

        var spoken = workerReview ? [kind, request] : [request]
        if let attention, attention.kind == .question, attention.restartDetailsNotice == nil, !attention.options.isEmpty {
            spoken.append(RowText.optionHintsText(attention.options))
        }
        if let status = PeekPolicy.spokenStatus(for: session, waiting: local) {
            spoken.append(status)
        }
        spokenValue = spoken.joined(separator: ", ")

        if local {
            destination = attention == nil || attention?.kind == .permission ? "Review in Bellhop" : "Open in Bellhop"
        } else if session.agent == CodexHistory.agent && session.origin == .vscode {
            destination = workerReview ? "Open VS Code" : "Answer in VS Code"
        } else if session.hasTerminal || session.tuiBound {
            destination = workerReview ? "Open terminal" : "Answer in terminal"
        } else {
            destination = "Open session"
        }
    }

    static func showsPermission(for session: AgentSession) -> Bool {
        session.phase != .error && session.attention?.kind != .question && session.attention?.kind != .plan
    }
}

struct DecisionPeekRow: View {
    let session: AgentSession
    let content: DecisionPeekContent
    let title: String
    let hot: Bool

    var body: some View {
        HStack(spacing: 12) {
            HarnessMark(phase: content.phase, agent: session.agent, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .help(title)
                Text(content.request)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(2)
                    .help(content.request)
                    .accessibilityHidden(true)
                HStack(spacing: 8) {
                    Text(content.asker)
                        .lineLimit(1)
                        .help(content.asker)
                    Spacer(minLength: 0)
                    Text(content.destination)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.decisionPeekRow)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(hot ? Theme.fillWindow : Theme.fillHover)
                .allowsHitTesting(false)
        }
        .islandTarget(content.target)
        .accessibilityValue(content.spokenValue)
    }
}

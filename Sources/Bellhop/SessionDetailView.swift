import SwiftUI

struct SessionRowLayout {
    static let line: CGFloat = 16
    static let verticalInset: CGFloat = 4

    let detail: AppearancePreferences.Detail
    let height: CGFloat
    let lineHeight: CGFloat
    let verticalPadding: CGFloat

    init(_ session: AgentSession, detail: AppearancePreferences.Detail, frozen: FrozenOrder? = nil) {
        self.detail = detail
        let base: CGFloat = switch detail {
        case .brief: 44
        case .standard: 56
        case .detailed: 72
        }
        let decision = session.phase == .attention && session.attention?.hasAction == true
        let extra = decision || (detail != .brief && Metrics.hasChildren(session))
        let frozenHeight = frozen?.detail == detail ? frozen?.sessionHeights[session.id] : nil
        height = frozenHeight ?? base + (extra ? Self.line : 0)
        let compactDecision = decision && detail == .brief && height < 56
        lineHeight = compactDecision ? 14 : Self.line
        verticalPadding = compactDecision ? 1 : Self.verticalInset
    }

    var showsAge: Bool { detail != .brief }
    var showsMetadata: Bool { detail == .detailed }
    var hasRoomForSupplement: Bool { height >= verticalPadding * 2 + lineHeight * (showsMetadata ? 4 : 3) }
}

struct SessionDetailLayout {
    static let rowHeight: CGFloat = 17
    static let padding: CGFloat = 12

    let height: CGFloat

    init(_ readout: SessionReadout) {
        height = Self.padding + Self.rowHeight * CGFloat(1 + readout.recentEvents.count)
    }

    var eventCapacity: Int { max(0, Int((height - Self.padding) / Self.rowHeight) - 1) }
}

struct SessionDetailsAnchor: Hashable {
    let sessionID: String
}

struct SessionDetailsView: View {
    let readout: SessionReadout
    let layout: SessionDetailLayout
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let context = RowText.sessionContext(readout) {
                Text(context).lineLimit(1).truncationMode(.middle).help(context)
                    .frame(height: SessionDetailLayout.rowHeight)
            } else {
                Text("No session context reported").frame(height: SessionDetailLayout.rowHeight)
            }
            ForEach(Array(readout.recentEvents.prefix(layout.eventCapacity).enumerated()), id: \.offset) { _, event in
                HStack(spacing: 8) {
                    Text(RowText.sessionEvent(event)).lineLimit(1)
                    Spacer(minLength: 8)
                    let age = Elapsed.format(now.timeIntervalSince(event.at))
                    Text(age).monospacedDigit().accessibilityLabel("Observed \(age) ago")
                }
                .frame(height: SessionDetailLayout.rowHeight)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.text2)
        .padding(.leading, Metrics.textInset - 10)
        .padding(.trailing, 16)
        .padding(.top, SessionDetailLayout.padding / 2)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: layout.height, alignment: .topLeading)
        .background(Theme.fillWindow, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session details")
        .id(SessionDetailsAnchor(sessionID: readout.id))
    }
}

struct SessionListRow: View {
    let session: AgentSession
    let readout: SessionReadout
    let labels: RowLabels
    let ui: IslandUI
    let layout: SessionRowLayout
    var order: Int? = nil
    var visibleApproval: ApprovalDisplay? = nil
    var previewPreferences: AppearancePreferences? = nil
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.contrastIncreased) private var increasedContrast

    private var detailTarget: IslandTarget { .sessionDetails(session.id) }
    private var isOpen: Bool { ui.sessionDetails[session.id] != nil }
    private var hot: Bool { DismissButton.isArmed(hovered: ui.hovered, id: session.id) }
    private var markPhase: Phase { RowText.sessionMark(readout.state) }
    private var shortcut: Int? {
        guard ui.mode == .expanded, !ui.editorOpen, ui.showsJumpHints,
              let order, (0..<9).contains(order) else { return nil }
        return order + 1
    }

    var body: some View {
        HStack(spacing: 4) {
            main
            if previewPreferences == nil { disclosure }
        }
        .background(HoverFill(hot: hot).padding(.vertical, 1.5))
        .modifier(Stagger(index: order ?? -1))
    }

    private var main: some View {
        HStack(alignment: .top, spacing: 12) {
            HarnessMark(phase: markPhase, agent: session.agent, stateTint: tones?.dot)
                .padding(.top, 1)
                .accessibilityLabel(readout.agent ?? session.harnessLabel)
            VStack(alignment: .leading, spacing: 0) {
                headline
                activityLine
                if layout.hasRoomForSupplement {
                    if session.phase == .attention, let attention = session.attention, attention.hasAction {
                        ActionLine(attention: attention,
                                   approvalReference: RowText.approvalReference(session, visibleApproval: visibleApproval))
                            .frame(height: layout.lineHeight)
                    } else if layout.detail != .brief, Metrics.hasChildren(session) {
                        ChildLine(session: session).frame(height: layout.lineHeight)
                    }
                }
                if layout.showsMetadata, let context = RowText.sessionContext(readout, includesPullRequest: false) {
                    MetaText(text: context, spokenText: context, keepsEnd: true).frame(height: layout.lineHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            status
        }
        .padding(.leading, 10)
        .padding(.vertical, layout.verticalPadding)
        .frame(height: layout.height)
        .islandTarget(.jump(session.id))
        .accessibilityHint(shortcut.map { "Press \($0) to jump to this session" } ?? "Open session")
        .id(IslandTarget.jump(session.id))
    }

    static func costAccessibilityLabel(_ amount: SessionCostAmount) -> String {
        "Estimated Claude session cost. \(amount.spoken)."
    }

    @ViewBuilder
    private var activityLine: some View {
        let activity = RowText.sessionActivity(session, readout: readout, detail: layout.detail)
        let estimate = previewPreferences == nil ? ui.taskUsage?.estimatedCost(for: session) : nil
        if activity != nil || estimate != nil {
            HStack(spacing: 8) {
                if let activity {
                    ActivityLine(activity: activity)
                } else {
                    Spacer(minLength: 0)
                }
                if let estimate {
                    Text(estimate.amount.rowLabel)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.text2)
                        .fixedSize()
                        .accessibilityLabel(Self.costAccessibilityLabel(estimate.amount))
                        .help("Claude Code status line. Estimated API cost in USD. Your bill may differ.")
                }
            }
            .frame(height: layout.lineHeight)
        }
    }

    private var headline: some View {
        let title = readout.task ?? SessionLabels.placeholder
        let project = RowText.sessionProject(readout, tag: labels.tags[session.id])
        return HStack(alignment: .firstTextBaseline, spacing: RowText.metaGap) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(readout.task == nil ? Theme.text2 : Theme.text1)
                .lineLimit(1)
                .truncationMode(readout.taskIsDisambiguated ? .middle : .tail)
                .layoutPriority(1)
                .help(title)
            if let project {
                Text(project)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: min(110, RowMeasure.meta(project)), alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(project)
            }
            if let pullRequest = readout.pullRequest {
                Text(pullRequest)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Pull request \(pullRequest)")
            }
        }
        .frame(height: layout.lineHeight)
    }

    private var tones: Theme.SessionStateTint? {
        guard gradientActive, !increasedContrast else { return nil }
        return Theme.sessionStateTint(markPhase, preferences: previewPreferences ?? ui.appearance.preferences)
    }

    private var status: some View {
        let caption = RowText.sessionStatus(readout, possiblyStaleApproval: session.possiblyStaleApproval)
        return VStack(alignment: .trailing, spacing: 0) {
            Text(caption)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(tones.map { Color(hex: $0.label) } ?? Theme.text2.color(increased: increasedContrast))
                .lineLimit(1)
                .padding(.horizontal, 5)
                .frame(height: SessionRowLayout.line)
                .background(tones == nil ? Color.clear : Theme.sessionStateBacking, in: Capsule())
            ZStack(alignment: .trailing) {
                if layout.showsAge, let age = RowText.sessionAge(readout.freshness) {
                    Text(age).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.text3)
                        .accessibilityLabel("Updated \(age) ago")
                        .opacity(hot ? 0 : 1)
                        .accessibilityHidden(hot)
                }
                if hot {
                    HStack(spacing: 3) {
                        Text("Jump ↗").font(.system(size: 11)).foregroundStyle(Theme.text2)
                        DismissButton(hot: ui.hovered == .dismiss(session.id), id: session.id, armed: true)
                    }
                }
            }
            .frame(height: SessionRowLayout.line)
        }
        .frame(width: 92, alignment: .trailing)
        .overlay(alignment: .topLeading) {
            if let shortcut {
                Text("\(shortcut)").font(.system(size: 10).monospacedDigit()).foregroundStyle(Theme.text3)
                    .offset(x: -8, y: 2).accessibilityHidden(true)
            }
        }
    }

    private var disclosure: some View {
        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(ui.hovered == detailTarget ? Theme.text1 : Theme.text2)
            .frame(width: 28, height: 28)
            .background(HoverFill(hot: ui.hovered == detailTarget, radius: 7))
            .accessibilityLabel("Session details")
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            .islandTarget(detailTarget)
            .id(detailTarget)
            .padding(.trailing, 6)
    }
}

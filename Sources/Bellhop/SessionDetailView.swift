import SwiftUI

struct SessionRowLayout {
    static let line: CGFloat = 16
    static let listInset: CGFloat = 10
    static let leading: CGFloat = 10
    static let contentGap: CGFloat = 12
    static let disclosureWidth: CGFloat = 28
    static let disclosureGap: CGFloat = 4
    static let maxProjectWidth: CGFloat = 132
    static let ageWidth: CGFloat = 32
    static let statusGap: CGFloat = 8

    struct ProjectFit: Equatable {
        let phaseSince: Date
        let title: String?
        let project: String
        let activity: RowText.Activity
    }

    let detail: AppearancePreferences.Detail
    let height: CGFloat
    let frozenProjectFit: ProjectFit?

    init(_ session: AgentSession, detail: AppearancePreferences.Detail, frozen: FrozenOrder? = nil,
         promotesQuestion: Bool = false) {
        self.detail = detail
        let base: CGFloat = switch detail {
        case .brief: 44
        case .standard: 48
        case .detailed: 62
        }
        let frozenHeight = frozen?.detail == detail ? frozen?.sessionHeights[session.id] : nil
        height = frozenHeight ?? base + (promotesQuestion ? Self.line : 0)
        frozenProjectFit = frozen?.detail == detail ? frozen?.sessionProjectFits[session.id] : nil
    }

    var showsAge: Bool { detail != .brief }
    var showsMetadata: Bool { detail == .detailed }

    static func statusWidth(for detail: AppearancePreferences.Detail) -> CGFloat { detail == .brief ? 89 : 123 }

    static func maximumTitleWidth(for detail: AppearancePreferences.Detail, project: String?) -> CGFloat {
        let projectWidth = project.map { min(maxProjectWidth, RowMeasure.meta($0)) + RowText.metaGap } ?? 0
        return Metrics.expandedWidth - 2 * listInset - leading - Metrics.markColumn - 2 * contentGap
            - statusWidth(for: detail) - disclosureWidth - disclosureGap - projectWidth
    }
}

struct SessionDetailLayout: Equatable {
    static let rowHeight: CGFloat = 17
    static let padding: CGFloat = 12

    let detailCapacity: Int
    let eventCapacity: Int
    var height: CGFloat { Self.padding + Self.rowHeight * CGFloat(1 + eventCapacity + detailCapacity) }

    init(_ readout: SessionReadout, session: AgentSession? = nil) {
        detailCapacity = session.map { SessionReadout.detailLines(for: $0).count } ?? 0
        eventCapacity = readout.recentEvents.count
    }

    init(session: AgentSession, now: Date, leadingQuestion: QuestionIndex.Entry? = nil) {
        detailCapacity = SessionReadout.detailLines(for: session, leadingQuestion: leadingQuestion).count
        eventCapacity = SessionReadout.recentEvents(for: session, now: now).count
    }
}

struct SessionDetailsAnchor: Hashable {
    let sessionID: String
}

struct GlanceSectionBacking: ViewModifier {
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.contrastIncreased) private var increasedContrast

    func body(content: Content) -> some View {
        content.background {
            if gradientActive, !increasedContrast {
                RoundedRectangle(cornerRadius: 9).fill(Theme.glanceSectionBacking)
            }
        }
    }
}

struct SessionDetailsView: View {
    let readout: SessionReadout
    let layout: SessionDetailLayout
    let now: Date
    var session: AgentSession? = nil
    var usage: TaskUsage? = nil
    var leadingQuestion: QuestionIndex.Entry? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                let context = RowText.sessionContext(readout) ?? "No session context reported"
                Text(context).lineLimit(1).truncationMode(.middle).help(context)
                Spacer(minLength: 0)
                if let session, let estimate = usage?.estimatedCost(for: session) {
                    let age = Elapsed.format(now.timeIntervalSince(estimate.seenAt))
                    Text(estimate.amount.rowLabel)
                        .monospacedDigit()
                        .fixedSize()
                        .accessibilityLabel(Self.costAccessibilityLabel(estimate.amount))
                        .accessibilityValue("Claude Code status line, updated \(age) ago")
                        .help("Claude Code status line, updated \(age) ago. Estimated API cost in USD. Your bill may differ.")
                }
            }
            .frame(height: SessionDetailLayout.rowHeight)
            if let session {
                let lines = SessionReadout.detailLines(for: session, leadingQuestion: leadingQuestion)
                ForEach(Array(lines.prefix(layout.detailCapacity).enumerated()),
                        id: \.offset) { _, line in detailLine(line) }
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

    private func detailLine(_ line: SessionReadout.DetailLine) -> some View {
        HStack(spacing: 8) {
            Text(line.label).foregroundStyle(Theme.text3).fixedSize()
            Text(line.text)
                .font(line.isCommand ? Theme.mono(10.5) : .system(size: 11))
                .lineLimit(1)
                .truncationMode(line.isCommand ? .middle : .tail)
                .help(line.text)
        }
        .frame(height: SessionDetailLayout.rowHeight)
    }

    static func costAccessibilityLabel(_ amount: SessionCostAmount) -> String {
        "Estimated Claude session cost. \(amount.spoken)."
    }
}

struct SessionListRow: View {
    let session: AgentSession
    let readout: SessionReadout
    let ui: IslandUI
    let layout: SessionRowLayout
    var order: Int? = nil
    var leadingQuestion: QuestionIndex.Entry? = nil
    var showsDivider = false
    var projectTag: String? = nil
    var previewPreferences: AppearancePreferences? = nil
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.contrastIncreased) private var increasedContrast

    private var detailTarget: IslandTarget { .sessionDetails(session.id) }
    private var isOpen: Bool { ui.sessionDetails[session.id] != nil }
    private var hot: Bool { DismissButton.isArmed(hovered: ui.hovered, id: session.id) }
    private var markPhase: Phase { leadingQuestion == nil ? RowText.sessionMark(readout.state) : .attention }
    private var shortcut: Int? {
        guard ui.mode == .expanded, !ui.editorOpen, ui.showsJumpHints,
              let order, (0..<9).contains(order) else { return nil }
        return order + 1
    }

    var body: some View {
        HStack(spacing: SessionRowLayout.disclosureGap) {
            main
            if previewPreferences == nil { disclosure }
        }
        .background(HoverFill(hot: hot).padding(.vertical, 1.5))
        .background {
            if leadingQuestion != nil {
                let shape = RoundedRectangle(cornerRadius: 8)
                shape.fill(Theme.islandGradientUsageBacking).overlay(shape.strokeBorder(Theme.hairline))
                    .padding(2)
            }
        }
        .overlay(alignment: .top) {
            if showsDivider, gradientActive, !increasedContrast {
                Hairline(leading: Metrics.textInset, trailing: 10).allowsHitTesting(false)
            }
        }
        .modifier(Stagger(index: order ?? -1))
    }

    private var main: some View {
        HStack(alignment: .top, spacing: SessionRowLayout.contentGap) {
            HarnessMark(phase: markPhase, agent: session.agent, stateTint: tones?.dot)
                .padding(.top, 1)
                .accessibilityLabel(readout.agent ?? session.harnessLabel)
            VStack(alignment: .leading, spacing: 2) {
                readoutLines
                if layout.showsMetadata, let context = RowText.sessionContext(readout, includesPullRequest: false) {
                    MetaText(text: context, spokenText: context, keepsEnd: true, tone: Theme.glanceMetadata)
                        .frame(height: SessionRowLayout.line)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            status
        }
        .padding(.leading, SessionRowLayout.leading)
        .frame(height: layout.height)
        .islandTarget(.jump(session.id))
        .accessibilityHint(shortcut.map { "Press \($0) to jump to this session" } ?? "Open session")
        .id(IslandTarget.jump(session.id))
    }

    @ViewBuilder
    private var readoutLines: some View {
        let project = RowText.sessionProject(readout, tag: projectTag) ?? readout.agent
        if leadingQuestion == nil, readout.state == .working, !session.possiblyStaleApproval,
           let project, let activity = RowText.sessionActivity(session, readout: readout, detail: layout.detail) {
            // Give the title or a wide project more room when the activity has space to share.
            ViewThatFits(in: .horizontal) {
                if RowMeasure.meta(project) <= SessionRowLayout.maxProjectWidth {
                    activityBelowHeadline(project: project, activity: activity)
                }
                VStack(alignment: .leading, spacing: 2) {
                    headline(project: nil)
                        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                    HStack(alignment: .firstTextBaseline, spacing: RowText.metaGap) {
                        activityBesideProject(activity, project: project)
                        projectLabel(project).fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(height: SessionRowLayout.line)
                }
                activityBelowHeadline(project: project, activity: activity)
            }
        } else {
            headline(project: project)
            activityLine
        }
    }

    private func activityBelowHeadline(project: String, activity: RowText.Activity) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            headline(project: project)
            activityView(activity)
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                .frame(height: SessionRowLayout.line)
        }
    }

    @ViewBuilder
    private func activityBesideProject(_ activity: RowText.Activity, project: String) -> some View {
        if let fit = layout.frozenProjectFit, fit.phaseSince == session.phaseSince,
           fit.title == readout.task, fit.project == project, fit.activity != activity {
            // Keep the original fit while the row is held. Only the current activity is visible and spoken.
            activityView(fit.activity).hidden().accessibilityHidden(true)
                .overlay(alignment: .leading) { activityView(activity) }
        } else {
            activityView(activity)
        }
    }

    @ViewBuilder
    private var activityLine: some View {
        if let question = leadingQuestion {
            let wording = question.text.map(SessionReadout.plainActivity) ?? "Waiting for an answer in the session"
            Text(wording)
                .font(.system(size: 12))
                .foregroundStyle(Theme.glanceActivity)
                .lineLimit(2)
                .frame(height: SessionRowLayout.line * 2, alignment: .topLeading)
                .help(wording)
        } else if let activity = RowText.sessionActivity(session, readout: readout, detail: layout.detail) {
            activityView(activity).frame(height: SessionRowLayout.line)
        }
    }

    private func activityView(_ activity: RowText.Activity) -> some View {
        ActivityLine(activity: activity, accessibilityStatus: SessionReadout.staleRequestAccessibilityDetails(for: session),
                     tone: Theme.glanceActivity, mutedTone: Theme.glanceMetadata)
    }

    private func projectLabel(_ project: String) -> some View {
        Text(project)
            .font(.system(size: 11))
            .foregroundStyle(Theme.glanceMetadata)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(project)
    }

    private func headline(project: String?) -> some View {
        let title = readout.task ?? SessionLabels.placeholder
        return HStack(alignment: .firstTextBaseline, spacing: RowText.metaGap) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(readout.task == nil ? Theme.glanceActivity : Theme.glanceTitle)
                .lineLimit(1)
                .truncationMode(readout.taskIsDisambiguated || projectTag != nil ? .middle : .tail)
                .layoutPriority(1)
                .help(title)
            if let project {
                projectLabel(project)
                    .frame(width: min(SessionRowLayout.maxProjectWidth, RowMeasure.meta(project)), alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(height: SessionRowLayout.line)
    }

    private var tones: Theme.SessionStateTint? {
        guard gradientActive, !increasedContrast else { return nil }
        return Theme.sessionStateTint(markPhase, preferences: previewPreferences ?? ui.appearance.preferences)
    }

    private var status: some View {
        let caption = leadingQuestion == nil
            ? RowText.sessionStatus(readout, possiblyStaleApproval: session.possiblyStaleApproval) : "Question"
        let accent = markPhase == .attention || markPhase == .error ? tones : nil
        let tone = tones.map { AnyShapeStyle(Color(hex: $0.label)) } ?? AnyShapeStyle(Theme.glanceMetadata)
        return VStack(alignment: .trailing, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: SessionRowLayout.statusGap) {
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundStyle(tone)
                    .lineLimit(1)
                    .padding(.horizontal, accent == nil ? 0 : 4)
                    .background {
                        if accent != nil { Capsule().fill(Theme.sessionStateBacking) }
                    }
                    .layoutPriority(1)
                if layout.showsAge {
                    let age = RowText.sessionAge(readout.freshness)
                    Text(age ?? "").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.glanceMetadata)
                        .frame(width: SessionRowLayout.ageWidth, alignment: .trailing)
                        .accessibilityLabel(age.map { "Updated \($0) ago" } ?? "")
                        .accessibilityHidden(age == nil)
                }
            }
            .frame(height: SessionRowLayout.line)
            Group {
                if hot {
                    HStack(spacing: 5) {
                        Text("Jump ↗").font(.system(size: 11)).foregroundStyle(Theme.glanceActivity)
                        DismissButton(hot: ui.hovered == .dismiss(session.id), id: session.id, armed: true)
                    }
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(height: SessionRowLayout.line)
        }
        .frame(width: SessionRowLayout.statusWidth(for: layout.detail), alignment: .trailing)
        .overlay(alignment: .topLeading) {
            if let shortcut {
                Text("\(shortcut)").font(.system(size: 10).monospacedDigit()).foregroundStyle(Theme.glanceMetadata)
                    .offset(x: -8, y: 2).accessibilityHidden(true)
            }
        }
    }

    private var disclosure: some View {
        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(ui.hovered == detailTarget ? Theme.text1 : Theme.text2)
            .frame(width: SessionRowLayout.disclosureWidth, height: 28)
            .background(HoverFill(hot: ui.hovered == detailTarget, radius: 7))
            .accessibilityLabel("Session details for \(readout.task ?? SessionLabels.placeholder)")
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            .islandTarget(detailTarget)
            .id(detailTarget)
            .padding(.trailing, 6)
    }
}

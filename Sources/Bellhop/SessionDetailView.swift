import AppKit
import SwiftUI

struct SessionRowLayout {
    static let line: CGFloat = 16
    static let listInset: CGFloat = 10
    static let leading: CGFloat = 10
    static let contentGap: CGFloat = 12
    static let disclosureWidth: CGFloat = 28
    static let disclosureGap: CGFloat = 4
    static let trailing: CGFloat = 6
    static let maxProjectWidth: CGFloat = 176
    private static let minimumAgeWidth: CGFloat = 32
    static let ageFontSize: CGFloat = 11
    static let statusGap: CGFloat = 8
    static let spacing: CGFloat = 2
    static let hoverActionsWidth: CGFloat = 68
    static let width = Metrics.expandedWidth - 2 * listInset

    private static let ageFont = NSFont.monospacedDigitSystemFont(ofSize: ageFontSize, weight: .regular)

    struct Fit: Equatable {
        let titleLines: Int
        let statusWidth: CGFloat
        let questionLines: Int
    }

    let detail: AppearancePreferences.Detail
    let detailsOpen: Bool
    let metadataHeight: CGFloat
    let fit: Fit
    let height: CGFloat
    let titleWidth: CGFloat
    let caption: String
    let showsCaption: Bool
    let age: String?
    let ageWidth: CGFloat

    /// A rendered row passes its readout here so the status text and its measured width use the same age.
    init(_ session: AgentSession, readout: SessionReadout? = nil, detail: AppearancePreferences.Detail,
         section: String? = nil, frozen: FrozenOrder? = nil, promotesQuestion: Bool = false,
         width: CGFloat = Self.width, showsDisclosure: Bool = true, detailsOpen: Bool = false,
         pendingWorkerReview: Bool = false) {
        self.detail = detail
        let readout = readout ?? SessionReadout.make([session], now: session.updatedAt, home: NSHomeDirectory())[0]
        caption = promotesQuestion ? "Question" : RowText.sessionStatus(
            readout, possiblyStaleApproval: session.possiblyStaleApprovalForDisplay, pendingWorkerReview: pendingWorkerReview)
        showsCaption = RowText.showsGlanceStatus(caption, section: section ?? frozen?.sections[session.id])
        age = detail == .brief ? nil : RowText.sessionAge(readout.freshness)
        ageWidth = detail == .brief ? 0 : max(Self.minimumAgeWidth, age.map { RowMeasure.width($0, Self.ageFont) } ?? 0)
        let captionWidth = showsCaption ? RowMeasure.meta(caption) + 8 : 0
        let statusWidth = captionWidth + ageWidth + (showsCaption && ageWidth > 0 ? Self.statusGap : 0)
        let held = frozen?.detail == detail ? frozen?.sessionFits[session.id] : nil
        let trailingWidth = showsDisclosure ? Self.disclosureWidth + Self.disclosureGap + Self.trailing : 0
        let textWidth = width - Self.leading - Metrics.markColumn - Self.contentGap - trailingWidth
        let statusRoom = max(statusWidth, held?.statusWidth ?? 0)
        titleWidth = max(0, textWidth - statusRoom - (statusRoom > 0 ? Self.contentGap : 0))
        let title = readout.task ?? SessionLabels.placeholder
        fit = held ?? Fit(titleLines: RowMeasure.title(title) > titleWidth ? 2 : 1,
                          statusWidth: statusWidth, questionLines: promotesQuestion ? 2 : 0)
        self.detailsOpen = detailsOpen
        metadataHeight = detail == .detailed && !detailsOpen ? Self.line + Self.spacing : 0
        let base: CGFloat = switch detail {
        case .brief, .detailed: 44
        case .standard: 48
        }
        height = base + metadataHeight + CGFloat(fit.titleLines - 1) * Self.line
            + (fit.questionLines > 0 ? CGFloat(fit.questionLines) * Self.line + Self.spacing : 0)
    }

    var showsAge: Bool { detail != .brief }
    var showsMetadata: Bool { metadataHeight > 0 }
    var titleHeight: CGFloat { Self.line * CGFloat(fit.titleLines) }
    var top: CGFloat { detail == .standard ? 7 : 5 }
}

struct SessionDetailLayout: Equatable {
    static let rowHeight: CGFloat = 17
    static let padding: CGFloat = 12
    /// Between the context line, its spacer and the cost label.
    static let lineGap: CGFloat = 10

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
            HStack(spacing: SessionDetailLayout.lineGap) {
                let estimate = session.flatMap { usage?.estimatedCost(for: $0) }
                let context = Self.contextLine(readout, cost: estimate?.amount.rowLabel)
                    ?? "No session context reported"
                Text(context).lineLimit(1).truncationMode(.middle).help(context).accessibilityLabel(context)
                Spacer(minLength: 0)
                if let estimate {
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

    /// The font the cost label is drawn in: the details' 11 pt with monospaced digits.
    private static let costFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    /// The context line, fitted to what the cost label leaves of its row.
    static func contextLine(_ readout: SessionReadout, cost: String?) -> String? {
        let taken = cost.map { RowMeasure.width($0, costFont) + SessionDetailLayout.lineGap } ?? 0
        return RowText.sessionContext(readout, width: RowText.detailColumn - taken)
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
    var showsAgentSummary = false
    var unconfirmedWorkerPermission = false
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.contrastIncreased) private var increasedContrast

    private var detailTarget: IslandTarget { .sessionDetails(session.id) }
    private var hot: Bool { DismissButton.isArmed(hovered: ui.hovered, id: session.id) }
    var markPhase: Phase {
        if leadingQuestion != nil { return .attention }
        return unconfirmedWorkerPermission ? .idle : RowText.sessionMark(readout.state)
    }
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
        let harness = readout.agent ?? session.harnessLabel
        return HStack(alignment: .top, spacing: SessionRowLayout.contentGap) {
            HarnessMark(phase: markPhase, agent: session.agent, stateTint: tones?.dot)
                .padding(.top, 1)
                .accessibilityLabel(layout.showsCaption ? harness : "\(harness), \(layout.caption)")
                .overlay(alignment: .topLeading) {
                    if let shortcut {
                        Text("\(shortcut)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(Theme.glanceMetadata)
                            .padding(.horizontal, 3)
                            .background(Theme.surface, in: Capsule())
                            .offset(x: -4, y: -3)
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: SessionRowLayout.spacing) {
                headline
                secondaryLine
                if layout.fit.questionLines > 0 {
                    questionPreview
                }
                if layout.showsMetadata {
                    if let context = RowText.sessionContext(readout, includesPullRequest: false) {
                        MetaText(text: context, spokenText: context, keepsEnd: true, tone: Theme.glanceMetadata)
                            .frame(height: SessionRowLayout.line)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) { status }
        }
        .padding(.leading, SessionRowLayout.leading)
        .padding(.top, layout.top)
        .frame(height: layout.height, alignment: .topLeading)
        .islandTarget(.jump(session.id))
        .accessibilityHint(shortcut.map { "Press \($0) to jump to this session" } ?? "Open session")
        .id(IslandTarget.jump(session.id))
    }

    private var headline: some View {
        let title = readout.task ?? SessionLabels.placeholder
        return Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(readout.task == nil ? Theme.glanceActivity : Theme.glanceTitle)
            .lineLimit(layout.fit.titleLines)
            .truncationMode(readout.taskIsDisambiguated || projectTag != nil ? .middle : .tail)
            .help(title)
            .frame(width: layout.titleWidth, height: layout.titleHeight, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var secondaryLine: some View {
        let project = RowText.sessionProject(readout, tag: projectTag) ?? readout.agent
        let activity = leadingQuestion == nil
            ? RowText.sessionActivity(session, readout: readout, detail: layout.detail,
                                      showsAgentSummary: showsAgentSummary,
                                      unconfirmedWorkerPermission: unconfirmedWorkerPermission)
            : nil
        return HStack(alignment: .firstTextBaseline, spacing: RowText.metaGap) {
            if let project {
                Text(project)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.glanceMetadata)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: SessionRowLayout.maxProjectWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(project)
            }
            if let activity {
                if project != nil {
                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.glanceMetadata)
                        .accessibilityHidden(true)
                }
                ActivityLine(activity: activity,
                             accessibilityStatus: SessionReadout.staleRequestAccessibilityDetails(for: session),
                             tone: Theme.glanceActivity, mutedTone: Theme.glanceMetadata)
                    .help(activity.original ?? activity.text)
            }
            Spacer(minLength: 0)
        }
        .padding(.trailing, previewPreferences == nil ? SessionRowLayout.hoverActionsWidth : 0)
        .frame(height: SessionRowLayout.line)
        .overlay(alignment: .trailing) {
            if hot {
                HStack(spacing: 5) {
                    Text("Jump ↗").font(.system(size: 11)).foregroundStyle(Theme.glanceActivity)
                    DismissButton(hot: ui.hovered == .dismiss(session.id), id: session.id, armed: true)
                }
                .frame(width: SessionRowLayout.hoverActionsWidth, alignment: .trailing)
            }
        }
    }

    private var questionPreview: some View {
        Group {
            if let question = leadingQuestion {
                let wording = question.text.map(SessionReadout.plainActivity) ?? "Waiting for an answer in the session"
                Text(wording)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.glanceTitle)
                    .lineLimit(layout.fit.questionLines)
                    .help(wording)
            }
        }
        .frame(height: SessionRowLayout.line * CGFloat(layout.fit.questionLines), alignment: .topLeading)
    }

    private var tones: Theme.SessionStateTint? {
        guard gradientActive, !increasedContrast else { return nil }
        return Theme.sessionStateTint(markPhase, preferences: previewPreferences ?? ui.appearance.preferences)
    }

    private var status: some View {
        let accent = markPhase == .attention || markPhase == .error ? tones : nil
        let tone = tones.map { AnyShapeStyle(Color(hex: $0.label)) } ?? AnyShapeStyle(Theme.glanceMetadata)
        let age = layout.age
        let ageDescription = age.map { "Updated \($0) ago" } ?? ""
        return HStack(alignment: .firstTextBaseline, spacing: SessionRowLayout.statusGap) {
            if layout.showsCaption {
                Text(layout.caption)
                    .font(.system(size: 11))
                    .foregroundStyle(tone)
                    .lineLimit(1)
                    .padding(.horizontal, accent == nil ? 0 : 4)
                    .background {
                        if accent != nil { Capsule().fill(Theme.sessionStateBacking) }
                    }
            }
            if layout.showsAge {
                Text(age ?? "")
                    .font(.system(size: SessionRowLayout.ageFontSize).monospacedDigit())
                    .foregroundStyle(Theme.glanceMetadata)
                    .lineLimit(1)
                    .frame(width: layout.ageWidth, alignment: .trailing)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: SessionRowLayout.line)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(layout.showsCaption ? layout.caption : ageDescription)
        .accessibilityValue(layout.showsCaption ? ageDescription : "")
        .accessibilityHidden(!layout.showsCaption && age == nil)
    }

    private var disclosure: some View {
        Image(systemName: layout.detailsOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(ui.hovered == detailTarget ? Theme.text1 : Theme.text2)
            .frame(width: SessionRowLayout.disclosureWidth, height: 28)
            .background(HoverFill(hot: ui.hovered == detailTarget, radius: 7))
            .accessibilityLabel("Session details for \(readout.task ?? SessionLabels.placeholder)")
            .accessibilityValue(layout.detailsOpen ? "Expanded" : "Collapsed")
            .islandTarget(detailTarget)
            .id(detailTarget)
            .padding(.trailing, SessionRowLayout.trailing)
            // Center the disclosure above the removable metadata without extending its target.
            .padding(.bottom, layout.metadataHeight)
    }
}

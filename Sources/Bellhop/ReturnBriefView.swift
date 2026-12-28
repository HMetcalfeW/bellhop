import SwiftUI

struct ReturnBriefPresentation {
    struct Question {
        static let fontSize: CGFloat = 21
        let entry: QuestionIndex.Entry
        let source: String
        let newCount: Int
        let openCount: Int

        var text: String { entry.text ?? (entry.count == 1 ? "Question awaiting an answer" : "\(entry.count) questions awaiting answers") }
        var displayText: String { entry.isClipped && !text.hasSuffix("…") ? text + "…" : text }
        var height: CGFloat {
            let bounds = (displayText as NSString).boundingRect(
                with: CGSize(width: Metrics.expandedWidth - 60, height: 1000), options: .usesLineFragmentOrigin,
                attributes: [.font: NSFont.systemFont(ofSize: Self.fontSize, weight: .semibold)])
            return 74 + min(78, max(26, ceil(bounds.height)))
        }
        var newLabel: String { newCount == 1 ? "1 new question" : "\(newCount) new questions" }
        var openLabel: String { openCount == 1 ? "View question" : "View all \(openCount) questions" }
        var leadingTarget: IslandTarget { .returnBriefQuestion(entry.id) }
        var allTarget: IslandTarget { .returnBriefAllQuestions }
    }

    struct Row: Identifiable {
        enum Kind: Equatable {
            case failed, completed, signal

            var symbol: String {
                switch self {
                case .failed: "exclamationmark.circle"
                case .completed: "checkmark"
                case .signal: "pin"
                }
            }
        }

        let target: IslandTarget
        let kind: Kind
        let title: String
        let detail: String
        let date: Date?

        var id: IslandTarget { target }
    }

    static let empty = Self(duration: 0, question: nil, rows: [])
    static let headerHeight: CGFloat = 34
    static let rowHeight: CGFloat = 52
    static let costHeight: CGFloat = 32

    let duration: TimeInterval
    let question: Question?
    let rows: [Row]

    func spokenDuration(locale: Locale = .current) -> String {
        guard duration >= 60 else { return "Away for less than a minute" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .full
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: duration).map { "Away for \($0)" } ?? "While you were away"
    }

    var isEmpty: Bool { question == nil && rows.isEmpty }
    private var questionHeight: CGFloat { question.map { $0.height + 8 } ?? 0 }
    var contentHeight: CGFloat {
        questionHeight + CGFloat(rows.count) * Self.rowHeight + 8
    }
    var minimumHeight: CGFloat { Self.headerHeight + questionHeight + (rows.isEmpty ? 0 : Self.rowHeight) + 8 }
    var targets: [IslandTarget] {
        if isEmpty { return [] }
        return [.dismissReturnBrief] + (question.map { [$0.leadingTarget, $0.allTarget] } ?? []) + rows.map(\.target)
    }

    func costSummary(_ ui: IslandUI, sessions: [AgentSession]) -> SessionCostSummary? {
        guard !isEmpty, ui.destination == .glance, ui.usagePage != nil,
              let summary = ui.taskUsage?.sessionCostSummary(for: sessions), summary.subtotal != nil else { return nil }
        return summary
    }

    static func make(_ ui: IslandUI, store: SessionStore, snapshot: ExternalNoticeStore.ActiveSnapshot?) -> Self {
        guard ui.approval.open == nil, ui.approval.waiting.isEmpty, ui.permissionReview == nil,
              ui.returnBrief.inspection == nil,
              let duration = ui.returnBrief.presentedDuration else { return .empty }
        let index = store.questionIndex
        let newQuestions = ui.returnBrief.presentedQuestions(in: index)
        let question = newQuestions.first.flatMap { entry in
            store.sessions[entry.sessionID].map { session in
                let project = (session.cwd as NSString).lastPathComponent
                let source = [project, session.harnessLabel].filter { !$0.isEmpty }.joined(separator: " · ")
                return Question(entry: entry, source: source, newCount: newQuestions.reduce(0) { $0 + $1.count },
                                openCount: index.count)
            }
        }
        let outcomes = ui.returnBrief.outcomes(in: store)
        let questionSessions = Set(newQuestions.map(\.sessionID))
        let titles = outcomes.isEmpty ? [:] : SessionLabels.titles(store.ordered)

        let results = outcomes.compactMap { outcome -> Row? in
            let id = outcome.id
            guard !questionSessions.contains(id), let session = store.sessions[id],
                  let context = store.sessionContext(for: id) else { return nil }
            let status = outcome.failed ? "Failed" : "Finished"
            let result = outcome.failed ? session.lastMessage : session.turnSummary ?? session.lastMessage.map(RowText.firstSentence)
            let detail = result.flatMap { SmartText.sanitize($0, limit: 220) }
            return Row(target: .returnBriefSession(id: id, context: context), kind: outcome.failed ? .failed : .completed,
                       title: titles[id] ?? session.displayTitle ?? SessionLabels.placeholder,
                       detail: [status, detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                       date: outcome.at)
        }

        let signals = ui.returnBrief.signals(in: snapshot).map { notice in
            let signal = PinnedSignals.Signal(notice, detailOpen: false)
            return Row(target: .returnBriefSignal(signal.receipt), kind: .signal, title: notice.notice.title,
                       detail: "\(signal.reason) · \(signal.source)", date: notice.receivedAt)
        }
        return Self(duration: duration, question: question, rows: results + signals)
    }
}

struct ReturnBriefCostRow: View {
    let costs: SessionCostSummary
    let subtotal: SessionCostAmount
    let hot: Bool

    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Text("Estimated API cost · \(costs.coverage)")
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
            Text(subtotal.isSubCent ? subtotal.display : "≈\(subtotal.display)")
                .fontWeight(.semibold)
                .foregroundStyle(Theme.text1)
                .monospacedDigit()
                .fixedSize()
                .accessibilityLabel(subtotal.spoken)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .accessibilityHidden(true)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .frame(height: ReturnBriefPresentation.costHeight)
        .background(HoverFill(hot: hot))
        .islandTarget(.returnBriefCost)
        .accessibilityHint("Opens Plan Usage")
        .padding(.horizontal, 14)
    }
}

struct ReturnBriefView: View {
    let brief: ReturnBriefPresentation
    let ui: IslandUI
    let now: Date
    let height: CGFloat
    @Environment(\.islandFullStateColors) private var fullStateColors
    @Environment(\.islandGradientActive) private var gradientActive

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("While You Were Away")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .accessibilityAddTraits(.isHeader)
                    .modifier(IslandAccessibilityFocus(destination: .heading))
                Spacer(minLength: 0)
                Text(brief.duration < 60 ? "<1 min" : Elapsed.format(brief.duration))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.text2)
                    .accessibilityLabel(brief.spokenDuration())
                HeaderDisc(symbol: "xmark", hot: ui.hovered == .dismissReturnBrief,
                           target: .dismissReturnBrief, label: "Dismiss return briefing", weight: .semibold)
            }
            .padding(.horizontal, 18)
            .frame(height: min(height, ReturnBriefPresentation.headerHeight))
            IslandList(ui: ui, height: max(0, height - ReturnBriefPresentation.headerHeight), scrollRegion: .externalSignals) {
                VStack(spacing: 0) {
                    if let question = brief.question {
                        questionCard(question).padding(.top, 4).padding(.bottom, 4)
                    }
                    ForEach(brief.rows) { row in
                        if row.id != brief.rows.first?.id {
                            Hairline(leading: 8, trailing: 8).frame(height: 0)
                        }
                        result(row)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
        }
    }

    private func questionCard(_ question: ReturnBriefPresentation.Question) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(question.newLabel)
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.decisionBell)
                        .fixedSize()
                    Text(question.source).lineLimit(1)
                    Text(HistoryRow.relative(question.entry.at, now: now)).fixedSize()
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
                Text(question.displayText)
                    .font(.system(size: ReturnBriefPresentation.Question.fontSize, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(HoverFill(hot: ui.hovered == question.leadingTarget))
            .islandTarget(question.leadingTarget)
            .accessibilityHint("Open this question")
            .id(question.leadingTarget)

            HStack(spacing: 7) {
                Text(question.openLabel)
                chevron
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.text1)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(HoverFill(hot: ui.hovered == question.allTarget))
            .islandTarget(question.allTarget)
            .id(question.allTarget)
        }
        .padding(6)
        .frame(height: question.height)
        .background(gradientActive ? Theme.islandGradientSettingsGroup : Theme.fillRaised, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.hairline, lineWidth: 1).allowsHitTesting(false) }
    }

    private func result(_ row: ReturnBriefPresentation.Row) -> some View {
        HStack(spacing: 12) {
            Image(systemName: row.kind.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(markTint(row.kind))
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                Text(row.detail).font(.system(size: 11)).foregroundStyle(Theme.text2)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let date = row.date {
                Text(HistoryRow.relative(date, now: now))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.text2)
                    .fixedSize()
            }
            chevron.foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, 10)
        .frame(height: ReturnBriefPresentation.rowHeight)
        .background(HoverFill(hot: ui.hovered == row.target))
        .islandTarget(row.target)
        .accessibilityHint(row.kind == .signal ? "Open signal details" : "Open session details")
        .id(row.target)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .accessibilityHidden(true)
    }

    private func markTint(_ kind: ReturnBriefPresentation.Row.Kind) -> AnyShapeStyle {
        let phase: Phase
        switch kind {
        case .failed: phase = .error
        case .completed: phase = .yourTurn
        case .signal: return AnyShapeStyle(Theme.text2)
        }
        let paletteTint = gradientActive ? Theme.sessionStateTint(phase, preferences: ui.appearance.preferences)?.label : nil
        return AnyShapeStyle(Color(hex: paletteTint ?? phase.islandTintHex(fullStateColors: fullStateColors)))
    }
}

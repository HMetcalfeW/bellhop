import SwiftUI

struct SessionFinderView: View {
    @Environment(\.contrastIncreased) private var increasedContrast
    let ui: IslandUI
    let results: [SessionMatch]
    let now: Date
    @Environment(\.bellhopSnapshot) private var snapshot

    private let placeholder = "Title, project, worktree, branch, or harness"

    var selection: IslandTarget? {
        guard !ui.finderNeedsSelection else { return nil }
        let liveFilter = SessionMatch.liveFilterActive(ui.finderQuery)
        if let hover = ui.hovered {
            if hover.isJumpRecoveryAction { return nil }
            if results.contains(where: { $0.target == hover }) { return hover }
            if case .jump = hover, liveFilter { return nil }
        }
        if liveFilter, let initial = ui.finderInitialSelection {
            return results.first { $0.target == initial }?.target
        }
        return results.first?.target
    }

    var body: some View {
        let selection = selection
        VStack(spacing: 8) {
            Group {
                if snapshot {
                    Text(ui.finderQuery.isEmpty ? placeholder : ui.finderQuery)
                        .font(.system(size: 12))
                        .foregroundStyle(ui.finderQuery.isEmpty ? Theme.text3 : Theme.text1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    SearchField(text: Binding(get: { ui.finderQuery }, set: { ui.finderQuery = $0 }),
                                placeholder: placeholder, onSubmit: {}, onFocus: { _ in },
                                focusOnMount: { ui.finderOpen })
                }
            }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.fillRaised))
                .nativeRegion(.text)
                .accessibilityLabel("Find sessions")
                .accessibilityHint("Use is:question for open questions and is:follow-up for marked sessions")
                .padding(.horizontal, 20)
            if results.contains(where: { $0.openQuestions != nil }) {
                Text("\(results.count) \(results.count == 1 ? "session" : "sessions")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .accessibilityAddTraits(.isHeader)
            }
            if results.isEmpty {
                Text(ui.finderQuery.isEmpty ? "No sessions to find" : "No matching sessions")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
            } else {
                IslandList(ui: ui, height: nil, firstMatch: results.first?.target, scrollRegion: .subMode) {
                    VStack(spacing: 0) {
                        ForEach(results) { result in
                            row(result, hot: selection == result.target).id(result.target)
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }
        }
        .padding(.top, 6)
        .frame(height: Metrics.detailHeight(Metrics.finderHeight, ui), alignment: .top)
        .onChange(of: results.first?.target, initial: true) { _, first in
            if let first, ui.finderInitialSelection == nil, SessionMatch.liveFilterActive(ui.finderQuery) {
                ui.finderInitialSelection = first
            }
        }
    }

    private func row(_ result: SessionMatch, hot: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                context(result)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let questions = result.openQuestions { questionLine(questions) }
            }
            Spacer(minLength: 8)
            if result.markedForFollowUp {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.text2)
                    .accessibilityLabel("Marked for follow-up")
            }
            Text(result.target.sessionID == nil ? "Resume" : "Jump")
                .font(.system(size: 11))
                .foregroundStyle(hot ? Theme.text1 : Theme.text2)
        }
        .padding(.horizontal, 10)
        .frame(height: result.openQuestions == nil ? 42 : 58)
        .background(HoverFill(hot: hot))
        .help(result.cwd)
        .islandTarget(result.target)
    }

    private func context(_ result: SessionMatch) -> Text {
        guard let excerpt = result.matchedContext else { return Text(result.context) }
        let match = Text(excerpt.match).fontWeight(.semibold).foregroundColor(Theme.text1.color(increased: increasedContrast))
        return Text("\(excerpt.prefix)\(match)\(excerpt.suffix)")
    }

    private func questionLine(_ questions: OpenQuestions) -> some View {
        let remaining = questions.count - 1
        let stale = questions.otherPossiblyStaleCount
        let age = Elapsed.format(now.timeIntervalSince(questions.since))
        return HStack(spacing: 6) {
            Text(questions.preview)
                .lineLimit(1)
            if remaining > 0 {
                Text(stale == 0 ? "+\(remaining)" : "+\(remaining) (\(stale) possibly stale)")
                    .monospacedDigit()
                    .fixedSize()
                    .accessibilityLabel(moreQuestionsLabel(remaining, possiblyStale: stale))
            }
            Text(questions.previewPossiblyStale ? "\(RowText.possiblyStale) · \(age)" : "Waiting \(age)")
                .monospacedDigit()
                .fixedSize()
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.text2)
    }

    private func moreQuestionsLabel(_ count: Int, possiblyStale: Int) -> String {
        let label = "\(count) more \(count == 1 ? "question" : "questions")"
        return possiblyStale == 0 ? label : "\(label), \(possiblyStale) possibly stale"
    }
}

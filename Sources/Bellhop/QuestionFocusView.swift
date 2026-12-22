import AppKit
import Carbon.HIToolbox
import SwiftUI

enum QuestionFocusPageDirection: Int, Sendable {
    case up = -1
    case down = 1

    init?(keyCode: Int) {
        switch keyCode {
        case Int(kVK_PageUp): self = .up
        case Int(kVK_PageDown): self = .down
        default: return nil
        }
    }
}

struct QuestionFocusPageScroll: Sendable {
    let direction: QuestionFocusPageDirection
    let id = UUID()

    @MainActor func scroll(in view: NSScrollView) {
        let clip = view.contentView
        let step = CGFloat(direction.rawValue) * (clip.isFlipped ? 1 : -1) * max(1, clip.bounds.height - 24)
        let proposed = clip.bounds.offsetBy(dx: 0, dy: step)
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        view.reflectScrolledClipView(clip)
    }
}

private struct QuestionFocusScrollViewport: NSViewRepresentable {
    let page: QuestionFocusPageScroll?

    final class Probe: NSView {
        var pageID: UUID?
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        guard view.pageID != page?.id else { return }
        view.pageID = page?.id
        guard let page else { return }
        DispatchQueue.main.async { [weak view] in
            guard let view, view.pageID == page.id, view.window != nil,
                  let scroll = view.enclosingScrollView else { return }
            page.scroll(in: scroll)
        }
    }
}

enum QuestionFocusAction: Hashable {
    typealias ID = QuestionIndex.Entry.ID

    case select(ID)
    case step(from: ID, to: ID)
    case open(ID)
    case automationSettings(ID)
}

struct QuestionFocusQueue {
    typealias ID = QuestionIndex.Entry.ID

    let entries: [QuestionIndex.Entry]
    let newIDs: Set<ID>
    let count: Int

    init(index: QuestionIndex, newIDs: Set<ID>) {
        self.newIDs = newIDs
        entries = index.entries.filter { newIDs.contains($0.id) } + index.entries.filter { !newIDs.contains($0.id) }
        count = index.count
    }

    var ids: [ID] { entries.map(\.id) }

    func label(for entry: QuestionIndex.Entry) -> String {
        if entry.possiblyStale { return RowText.possiblyStale }
        return newIDs.contains(entry.id) ? "New" : "Waiting"
    }

    func neighbour(of id: ID, by delta: Int) -> ID? {
        guard let offset = entries.firstIndex(where: { $0.id == id }), entries.indices.contains(offset + delta) else { return nil }
        return entries[offset + delta].id
    }
}

struct QuestionFocusSelection {
    typealias ID = QuestionIndex.Entry.ID

    private(set) var selected: ID?
    private var order: [ID] = []

    func current(in ids: [ID]) -> ID? {
        guard let selected else { return ids.first }
        let live = Set(ids)
        if live.contains(selected) { return selected }
        if let offset = order.firstIndex(of: selected), let next = order.dropFirst(offset + 1).first(where: live.contains) {
            return next
        }
        return ids.first
    }

    mutating func reconcile(_ ids: [ID]) {
        selected = current(in: ids)
        order = ids
    }

    mutating func select(_ id: ID, in ids: [ID]) {
        guard ids.contains(id) else { return }
        selected = id
        order = ids
    }
}

struct QuestionFocusRecovery {
    let id: QuestionIndex.Entry.ID
    let message: String
    let offersAutomation: Bool

    init(id: QuestionIndex.Entry.ID, issue: JumpIssue? = nil) {
        self.id = id
        message = issue?.message ?? "Bellhop couldn’t verify the original session. Try opening it again."
        offersAutomation = issue == .automationDenied
    }
}

struct QuestionFocusLayout {
    static let twoColumnWidth: CGFloat = 470

    static func width(_ ui: IslandUI) -> CGFloat {
        min(Metrics.expandedWidth, ui.availableQuestionWidth)
    }

    static func height(_ ui: IslandUI, hasQuestions: Bool) -> CGFloat {
        let preferred: CGFloat = hasQuestions ? (width(ui) < twoColumnWidth ? 508 : 292) : 80
        return Metrics.detailHeight(preferred, ui)
    }
}

struct QuestionFocusHeader: View {
    let ui: IslandUI

    var body: some View {
        if QuestionFocusLayout.width(ui) >= QuestionFocusLayout.twoColumnWidth {
            IslandDestinationHeader(title: "Questions", destination: .questions, ui: ui)
        } else {
            let target = IslandTarget.navigationBack(.questions)
            HStack(spacing: 0) {
                HeaderDisc(symbol: "chevron.left", hot: ui.hovered == target, target: target, label: "Back", weight: .semibold)
                    .padding(.leading, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: ui.notch.width).accessibilityHidden(true)
                Text("Questions")
                    .font(Theme.islandDestinationTitle)
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .modifier(IslandAccessibilityFocus(destination: .heading))
                    .padding(.trailing, 14)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(height: ui.notch.height)
        }
    }
}

struct QuestionFocusView: View {
    let ui: IslandUI
    let queue: QuestionFocusQueue
    let sessions: [String: AgentSession]
    let now: Date
    @Environment(\.bellhopSnapshot) private var snapshot

    private var selected: QuestionIndex.Entry? {
        let id = ui.questionSelection.current(in: queue.ids)
        return queue.entries.first { $0.id == id }
    }

    var body: some View {
        let height = QuestionFocusLayout.height(ui, hasQuestions: !queue.entries.isEmpty)
        Group {
            if let selected {
                if QuestionFocusLayout.width(ui) >= QuestionFocusLayout.twoColumnWidth {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            countHeading
                                .padding(.leading, 8)
                            IslandList(ui: ui, height: nil, scrollRegion: .questions) { rows(selected: selected.id) }
                        }
                        .frame(width: 184)
                        detail(selected, scrollWording: true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .frame(height: height, alignment: .top)
                } else {
                    IslandList(ui: ui, height: height, scrollRegion: .questions) {
                        VStack(alignment: .leading, spacing: 8) {
                            countHeading
                                .padding(.leading, 8)
                            rows(selected: selected.id)
                            detail(selected, scrollWording: false)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .background { scrollViewport }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    countHeading
                    Text("Questions from live sessions will appear here.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: height, alignment: .top)
            }
        }
        .onChange(of: queue.ids, initial: true) { _, ids in
            guard ui.destination == .questions else { return }
            let previous = ui.questionSelection.selected
            ui.questionSelection.reconcile(ids)
            if previous != ui.questionSelection.selected {
                ui.questionPageScroll = nil
                if let selected = ui.questionSelection.selected {
                    ui.scrollRequest = IslandScrollRequest(target: .question(.select(selected)))
                }
            }
        }
    }

    private var countHeading: some View {
        Text(queue.count == 0 ? "No open questions" : "\(queue.count) open \(queue.count == 1 ? "question" : "questions")")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .accessibilityAddTraits(.isHeader)
    }

    private func rows(selected: QuestionIndex.Entry.ID) -> some View {
        VStack(spacing: 4) {
            ForEach(queue.entries) { entry in
                let target = IslandTarget.question(.select(entry.id))
                let isSelected = selected == entry.id
                HStack(spacing: 8) {
                    Image(systemName: "circle")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(Theme.decisionBell)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.text ?? (entry.count == 1 ? "Question in session" : "\(entry.count) questions in session"))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .foregroundStyle(Theme.text1)
                        Text("\(queue.label(for: entry)) · \(age(entry))")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 43)
                .background(HoverFill(hot: isSelected || ui.hovered == target, radius: 8))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .islandTarget(target)
                .id(target)
            }
        }
    }

    private func detail(_ entry: QuestionIndex.Entry, scrollWording: Bool) -> some View {
        let session = sessions[entry.sessionID]
        let source = asker(entry, in: session)
        let sourceAndStatus = entry.possiblyStale
            ? "\(RowText.possiblyStale) · \(age(entry))\n\(source)"
            : "\(source) · \(age(entry)) waiting"
        let openTarget = IslandTarget.question(.open(entry.id))
        let recovery = ui.questionRecovery.flatMap { $0.id == entry.id ? $0 : nil }
        let waiting = ui.questionJumpInProgress == entry.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(session?.displayTitle ?? "New session")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.text1)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    Text(sourceAndStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                step(entry, by: -1, label: "Previous question", symbol: "chevron.left")
                step(entry, by: 1, label: "Next question", symbol: "chevron.right")
            }
            if scrollWording && snapshot {
                // ImageRenderer needs a static viewport at the top of the same wording.
                wording(entry)
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    .clipped()
            } else if scrollWording {
                ScrollView(.vertical) { wording(entry).background { scrollViewport } }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(entry.id)
            } else {
                wording(entry)
            }
            Divider().overlay(Theme.hairline)
            if let recovery {
                Text(recovery.message)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if waiting {
                Text("Opening session…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .padding(.vertical, 6)
            } else {
                action(recovery == nil ? "Open Session" : "Retry Opening Session", symbol: "arrow.up.right", target: openTarget)
            }
            if recovery?.offersAutomation == true {
                action("Automation Settings", symbol: "gear", target: .question(.automationSettings(entry.id)))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.fillRaised, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline))
    }

    @ViewBuilder private var scrollViewport: some View {
        if !snapshot {
            QuestionFocusScrollViewport(page: ui.questionPageScroll)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func wording(_ entry: QuestionIndex.Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let text = entry.text {
                Text(entry.isClipped ? "Original question excerpt" : "Original question")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text2)
                Text(text)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Theme.text1)
                    .textSelection(.disabled)
                    .fixedSize(horizontal: false, vertical: true)
                if entry.isClipped {
                    Text("Open the session to read the full question.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                }
            } else {
                Text(entry.count == 1 ? "Question wording unavailable" : "Wording unavailable for \(entry.count) questions")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.text1)
                Text("Open the session to read the original.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func action(_ label: String, symbol: String, target: IslandTarget) -> some View {
        HStack(spacing: 6) {
            Text(label)
            Image(systemName: symbol).accessibilityHidden(true)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Theme.text1)
        .padding(.horizontal, 6)
        .frame(minHeight: 26)
        .background(HoverFill(hot: ui.hovered == target, radius: 6))
        .islandTarget(target)
        .id(target)
    }

    @ViewBuilder
    private func step(_ entry: QuestionIndex.Entry, by delta: Int, label: String, symbol: String) -> some View {
        if let id = queue.neighbour(of: entry.id, by: delta) {
            let target = IslandTarget.question(.step(from: entry.id, to: id))
            HeaderDisc(symbol: symbol, hot: ui.hovered == target, target: target, label: label)
                .id(target)
        } else {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
                .opacity(0.45)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
        }
    }

    private func age(_ entry: QuestionIndex.Entry) -> String {
        Elapsed.format(now.timeIntervalSince(entry.at))
    }

    private func asker(_ entry: QuestionIndex.Entry, in session: AgentSession?) -> String {
        let harness = session?.harnessLabel ?? "Agent"
        guard let id = entry.workerID else { return harness }
        let worker = session?.subagents.first { $0.id == id }
        return "\(harness) · \(worker.map { AgentSession.clean($0.displayLabel) } ?? "Subagent")"
    }
}

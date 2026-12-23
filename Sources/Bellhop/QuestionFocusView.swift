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

    case showIndex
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

    func position(of id: ID) -> String? {
        var start = 1
        for entry in entries {
            let end = start + entry.count - 1
            if entry.id == id {
                return start == end ? "\(start) of \(count)" : "\(start)–\(end) of \(count)"
            }
            start = end + 1
        }
        return nil
    }

    func neighbour(of id: ID, by delta: Int) -> ID? {
        guard let offset = entries.firstIndex(where: { $0.id == id }), entries.indices.contains(offset + delta) else { return nil }
        return entries[offset + delta].id
    }
}

struct QuestionFocusSelection {
    typealias ID = QuestionIndex.Entry.ID

    private(set) var selected: ID?
    private(set) var showingIndex = false

    var isReading: Bool { selected != nil && !showingIndex }

    func current(in ids: [ID]) -> ID? {
        guard isReading, let selected, ids.contains(selected) else { return nil }
        return selected
    }

    mutating func begin(in ids: [ID], restoring: Bool) {
        if restoring, showingIndex { return }
        if selected == nil || (!restoring && !ids.contains(where: { $0 == selected })) { selected = ids.first }
        showingIndex = false
    }

    mutating func showIndex() {
        showingIndex = true
    }

    mutating func select(_ id: ID, in ids: [ID]) {
        guard ids.contains(id) else { return }
        selected = id
        showingIndex = false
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
    static let narrowWidth: CGFloat = 470

    static func width(_ ui: IslandUI) -> CGFloat {
        min(Metrics.expandedWidth, ui.availableQuestionWidth)
    }

    static func height(_ ui: IslandUI, hasQuestions: Bool) -> CGFloat {
        let preferred: CGFloat
        if ui.questionSelection.isReading {
            preferred = width(ui) < narrowWidth ? 458 : 434
        } else {
            preferred = hasQuestions ? 218 : 80
        }
        return Metrics.detailHeight(preferred, ui)
    }

    static func readerHeight(_ height: CGFloat, ui: IslandUI) -> CGFloat {
        let preferred: CGFloat = width(ui) < narrowWidth ? 332 : 308
        return min(preferred, max(0, height - min(126, height * 0.25)))
    }
}

struct QuestionFocusHeader: View {
    let ui: IslandUI

    var body: some View {
        let isReading = ui.questionSelection.isReading
        let target: IslandTarget = isReading ? .question(.showIndex) : .navigationBack(.questions)
        let label = isReading ? "Back to open questions" : "Back"
        HStack(spacing: 0) {
            HeaderDisc(symbol: "chevron.left", hot: ui.hovered == target, target: target, label: label, weight: .semibold)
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

struct QuestionFocusView: View {
    let ui: IslandUI
    let queue: QuestionFocusQueue
    let store: SessionStore
    let now: Date
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        let height = QuestionFocusLayout.height(ui, hasQuestions: !queue.entries.isEmpty)
        let readerHeight = QuestionFocusLayout.readerHeight(height, ui: ui)
        VStack(alignment: .leading, spacing: 0) {
            if ui.questionSelection.isReading, let id = ui.questionSelection.selected {
                reader(id)
                    .frame(height: max(0, readerHeight - 8))
                    .padding(.top, 8)
                let others = queue.entries.filter { $0.id != id }
                if !others.isEmpty {
                    index(others, title: "Other Questions", height: height - readerHeight)
                }
            } else if !queue.entries.isEmpty {
                index(queue.entries, title: countHeading, height: height)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    heading(countHeading)
                    Text("Questions from live sessions will appear here.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                }
                .padding(8)
                .padding(.top, 10)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height, alignment: .top)
        .onChange(of: endedSelection) { _, id in
            guard !snapshot, ui.mode == .expanded, ui.destination == .questions, !ui.privacy.masksDetails, let id else { return }
            ui.navigationFocus?.cancel()
            ui.navigationFocus = IslandFocusRequest(focus: .questionEnded(id))
        }
    }

    private var endedSelection: QuestionIndex.Entry.ID? {
        guard ui.questionSelection.isReading, let id = ui.questionSelection.selected, !queue.ids.contains(id) else { return nil }
        return id
    }

    private var countHeading: String {
        if queue.count == 0 { return "No open questions" }
        return "\(queue.count) open \(queue.count == 1 ? "question" : "questions")"
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .accessibilityAddTraits(.isHeader)
    }

    private func index(_ entries: [QuestionIndex.Entry], title: String, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(title)
                .padding(.leading, 8)
                .padding(.top, 8)
                .padding(.bottom, 4)
            IslandList(ui: ui, height: max(0, height - 27), scrollRegion: .questions) {
                VStack(spacing: 0) {
                    ForEach(entries) { entry in indexRow(entry) }
                }
                .background {
                    if !ui.questionSelection.isReading { scrollViewport }
                }
            }
        }
        .frame(height: max(0, height), alignment: .top)
        .clipped()
    }

    private func indexRow(_ entry: QuestionIndex.Entry) -> some View {
        let target = IslandTarget.question(.select(entry.id))
        let title = store.sessions[entry.sessionID]?.displayTitle ?? "New session"
        let status = queue.label(for: entry)
        return HStack(spacing: 8) {
            Image(systemName: "circle")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(Theme.decisionBell)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.originalDisplayText ?? (entry.count == 1 ? "Question in session" : "\(entry.count) questions in session"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(2)
                    .foregroundStyle(Theme.text1)
                HStack(spacing: 4) {
                    // One string while it fits; otherwise only the title gives up width.
                    ViewThatFits(in: .horizontal) {
                        Text("\(title) · \(status)").lineLimit(1)
                        HStack(spacing: 0) {
                            Text(title).lineLimit(1)
                            Text(" · \(status)").fixedSize()
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(title) · \(status)")
                    if entry.isClipped { Text("· Excerpt").fixedSize() }
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(age(entry))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(Theme.text2)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .frame(height: 47)
        .background(HoverFill(hot: ui.hovered == target, radius: 8))
        .accessibilityAddTraits(ui.questionSelection.selected == entry.id ? .isSelected : [])
        .islandTarget(target)
        .modifier(IslandAccessibilityFocus(destination: .questionIndexRow(entry.id)))
        .id(target)
    }

    private func reader(_ id: QuestionIndex.Entry.ID) -> some View {
        let entry = queue.entries.first { $0.id == id }
        let recovery = entry.flatMap { item in ui.questionRecovery.flatMap { $0.id == item.id ? $0 : nil } }
        return VStack(alignment: .leading, spacing: 8) {
            if let entry {
                readerHeader(entry)
            } else if let context = id.context, store.sessionContext(for: id.sessionID) == context,
                      let title = store.sessions[id.sessionID]?.displayTitle {
                ownerTitle(title)
            }
            readerContent(entry, id: id)
                .id(id)
            if entry?.isClipped == true {
                readerNotice("Open the session to read the full question.")
            }
            if let recovery { readerNotice(recovery.message) }
            Divider().overlay(Theme.hairline)
            readerActions(entry, recovery: recovery)
                .frame(height: 28, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.fillRaised, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline).allowsHitTesting(false))
    }

    private func readerNotice(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func ownerTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.text1)
            .lineLimit(2)
            .accessibilityAddTraits(.isHeader)
    }

    private func readerHeader(_ entry: QuestionIndex.Entry) -> some View {
        let session = store.sessions[entry.sessionID]
        let source = asker(entry, in: session)
        let sourceAndStatus = entry.possiblyStale
            ? "\(RowText.possiblyStale) · \(age(entry))\n\(source)"
            : "\(source) · \(age(entry)) waiting"
        return HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                ownerTitle(session?.displayTitle ?? "New session")
                Text(sourceAndStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                step(entry, by: -1, label: "Previous question", symbol: "chevron.left")
                if let position = queue.position(of: entry.id) {
                    Text(position)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Theme.text2)
                        .fixedSize()
                }
                step(entry, by: 1, label: "Next question", symbol: "chevron.right")
            }
        }
    }

    @ViewBuilder
    private func readerContent(_ entry: QuestionIndex.Entry?, id: QuestionIndex.Entry.ID) -> some View {
        if let entry {
            let content = wording(entry)
                .accessibilityElement(children: .combine)
                .modifier(IslandAccessibilityFocus(destination: .questionWording(entry.id)))
            if snapshot {
                // ImageRenderer draws the same wording at the top of a static viewport.
                content.frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading).clipped()
            } else {
                ScrollView(.vertical) { content.background { scrollViewport } }
                    .scrollBounceBehavior(.basedOnSize)
            }
        } else {
            Text("This request ended.")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.text1)
                .accessibilityAddTraits(.isHeader)
                .modifier(IslandAccessibilityFocus(destination: .questionEnded(id)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func readerActions(_ entry: QuestionIndex.Entry?, recovery: QuestionFocusRecovery?) -> some View {
        if let entry {
            if ui.questionJumpInProgress == entry.id {
                Text("Opening session…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .padding(.horizontal, 6)
            } else {
                HStack(spacing: 8) {
                    action(recovery == nil ? "Open Session" : "Retry Opening Session", symbol: "arrow.up.right",
                           target: .question(.open(entry.id)))
                    if recovery?.offersAutomation == true {
                        action("Automation Settings", symbol: "gear", target: .question(.automationSettings(entry.id)))
                    }
                }
            }
        } else {
            Button("Open Session") {}
                .buttonStyle(.plain)
                .disabled(true)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 6)
        }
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
            if let text = entry.originalDisplayText {
                Text(entry.isClipped ? "Original question excerpt" : "Original question")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text2)
                Text(text)
                    .font(.system(size: QuestionFocusLayout.width(ui) < QuestionFocusLayout.narrowWidth ? 16 : 17,
                                  weight: .medium))
                    .foregroundStyle(Theme.text1)
                    .textSelection(.disabled)
                    .fixedSize(horizontal: false, vertical: true)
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

import BellhopSupport
import SwiftUI

// The permission card pinned above the session list, and the one-line stubs of other sessions'
// requests under it. Everything that says what is being allowed is drawn from the runs
// `ApprovalDetail` produced, in the font it measured them in, one line per row and never wrapped
// or truncated here: a row that fits the box when measured fits it when drawn.

/// What the island shows of the local approval queue. The controller is its only writer.
struct ApprovalDisplay: Equatable {
    /// The open card's request: the oldest of one session's queue.
    var open: LocalRequest?
    /// The open request's place in its session's queue.
    var position: ApprovalQueues.Position?
    /// Every other session with a request waiting, oldest first.
    var stubs: [LocalRequest] = []
    /// The island is the user's (a click or the hot key opened it, or a click claimed it), so the
    /// card draws buttons. Otherwise the card reads "Click to answer" and is the one target.
    var userOpened = false
    /// The open card has been on screen, unmoved, for the arming second: its buttons are targets.
    var armed = false
    /// Sessions with a request waiting, for the peek's hint.
    var waiting: Set<String> = []
    /// When each waiting request first showed, for the time on the card.
    var since: [String: Date] = [:]
}

/// The card's sizes in points. `Metrics.approvalBlock` is the one place they become a height, used
/// by the view, the panel's frame and the list's maximum.
enum ApprovalLayout {
    /// One row of drawn text: the detail box, the question and the directory all use it.
    static let rowHeight: CGFloat = 12.5
    /// The most height the detail box's rows may take. `ApprovalDetail.maxRows` is the number of
    /// `rowHeight` rows inside it.
    static let maxDetailHeight: CGFloat = 300
    static let cardInset: CGFloat = 12
    static let cardVertical: CGFloat = 10
    static let headLine: CGFloat = 16
    static let questionGap: CGFloat = 4
    static let boxGap: CGFloat = 6
    static let boxVertical: CGFloat = 6
    static let boxHorizontal: CGFloat = 4
    static let noticeGap: CGFloat = 4
    /// The size of the line that says why a request cannot be allowed.
    static let noticeSize: CGFloat = 11
    static let footGap: CGFloat = 8
    static let buttonHeight: CGFloat = 24
    /// How far the "Answer in Terminal" target reaches past its label.
    static let linkSlop: CGFloat = 8
    /// The width the card gives its text: the card less the list's inset, its own inset, the mark
    /// and the gap after it. The detail box fills it, and its inner width is `ApprovalDetail.boxWidth`.
    static let textColumn: CGFloat = Metrics.expandedWidth - 2 * 10 - 2 * cardInset - Metrics.markColumn - 12

    static let stubHeight: CGFloat = 32
    static let stubGap: CGFloat = 4
    static let overflowLine: CGFloat = 20
    /// More stubs than this are one line, "+n more waiting".
    static let maxStubs = 3
    static let blockTop: CGFloat = 4
    static let blockBottom: CGFloat = 6

    static func cardHeight(directoryRows: Int, detailRows: Int, complete: Bool) -> CGFloat {
        let box = CGFloat(max(detailRows, 1)) * rowHeight + 2 * boxVertical
        let notice = complete ? 0 : noticeGap + rowHeight
        return cardVertical + headLine + questionGap + rowHeight + CGFloat(directoryRows) * rowHeight
            + boxGap + box + notice + footGap + buttonHeight + cardVertical
    }

    static func notificationHeight(_ request: LocalRequest) -> CGFloat {
        blockTop + cardHeight(directoryRows: request.detail.directory.count, detailRows: request.detail.rows.count,
                             complete: request.detail.complete) + blockBottom
    }
}

/// The height of the card block, and how many stubs it has room to draw.
struct ApprovalBlockSize: Equatable {
    var card: CGFloat = 0
    var visibleStubs = 0
    var hiddenStubs = 0
    var height: CGFloat = 0
}

/// The pinned requests that stand in for rows in the scroll view. Both surfaces can display a
/// session while the hook and local queue disagree about the request it is waiting on.
struct ApprovalListPresentation {
    let stubs: [LocalRequest]
    let overflow: LocalRequest?
    let represented: Set<String>

    init(_ ui: IslandUI, sessions: [AgentSession]) {
        let display = ui.approval
        let count = Metrics.approvalBlock(ui).visibleStubs
        let visible = Array(display.stubs.prefix(count))
        stubs = visible
        guard let open = display.open else {
            overflow = nil
            represented = []
            return
        }
        let hidden = display.stubs.dropFirst(count).sorted {
            ($0.offeredAt, $0.sessionID) < ($1.offeredAt, $1.sessionID)
        }
        overflow = hidden.first { ($0.offeredAt, $0.sessionID) > (open.offeredAt, open.sessionID) } ?? hidden.first
        let pinned = [open] + visible
        represented = Set(sessions.lazy.filter { session in
            session.hasOnlyPermissionAttention && pinned.contains { request in
                request.detail.complete && RowText.approvalMatchesPreview(session, request: request)
            }
        }.map(\.id))
    }

    func keyRows(open: LocalRequest, includeSessionDetails: Bool) -> [IslandTarget] {
        var targets: [IslandTarget] = [.approvalCard]
        if represented.contains(open.sessionID) {
            targets.append(.approval(.terminal(open.sessionID)))
            if includeSessionDetails { targets.append(.approvalSessionDetails(open.sessionID)) }
        }
        for stub in stubs {
            targets.append(.approval(.show(stub.sessionID)))
            if represented.contains(stub.sessionID) {
                targets.append(.approval(.terminal(stub.sessionID)))
                if includeSessionDetails { targets.append(.approvalSessionDetails(stub.sessionID)) }
            }
        }
        if let overflow { targets.append(.approval(.show(overflow.sessionID))) }
        return targets
    }
}

extension Metrics {
    /// The block between the notices and the list: the open card, its stubs and the one line for
    /// stubs that do not fit. Zero when no card is open. The stubs give way before the card does.
    static func approvalBlock(_ ui: IslandUI) -> ApprovalBlockSize {
        guard let open = ui.approval.open else { return ApprovalBlockSize() }
        let card = ApprovalLayout.cardHeight(directoryRows: open.detail.directory.count,
                                             detailRows: open.detail.rows.count, complete: open.detail.complete)
        let room = maxList - noticesHeight(ui) - (ui.jumpRecovery == nil ? 0 : jumpRecoveryHeight)
        let count = ui.approval.stubs.count
        func total(_ shown: Int) -> CGFloat {
            ApprovalLayout.blockTop + card + CGFloat(shown) * (ApprovalLayout.stubGap + ApprovalLayout.stubHeight)
                + (count > shown ? ApprovalLayout.stubGap + ApprovalLayout.overflowLine : 0) + ApprovalLayout.blockBottom
        }
        var shown = min(count, ApprovalLayout.maxStubs)
        while shown > 0, total(shown) > room { shown -= 1 }
        return ApprovalBlockSize(card: card, visibleStubs: shown, hiddenStubs: count - shown, height: total(shown))
    }

    static func approvalHeight(_ ui: IslandUI) -> CGFloat { approvalBlock(ui).height }
}

// MARK: - Rows

/// One row of runs, left to right whatever it holds, with each escape drawn as a chip padded by
/// `ApprovalDetail.chipInset` and `chipGap`. Its width is `ApprovalDetail.width(of:)`.
struct ApprovalRowView: View {
    let runs: [ApprovalDetail.Run]
    var color: TextLevel = Theme.text1

    private static let font = Font(ApprovalDetail.font as CTFont)

    var body: some View {
        HStack(spacing: 0) {
            ForEach(runs.indices, id: \.self) { piece(runs[$0]) }
        }
        .fixedSize()
        .environment(\.layoutDirection, .leftToRight)
        .frame(height: ApprovalLayout.rowHeight, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ApprovalDetail.spoken(runs))
    }

    /// Every run is laid out in a frame of the width `ApprovalDetail.width(of:)` measured for it. The
    /// text view rounds its own width up to a pixel, which would add a fraction to each run and let a
    /// row that was measured to fit draw past the box.
    @ViewBuilder
    private func piece(_ run: ApprovalDetail.Run) -> some View {
        switch run {
        case .text(let text):
            Text(text).font(Self.font).foregroundStyle(color).fixedSize()
                .frame(width: ApprovalDetail.textWidth(text), alignment: .leading)
        case .label(let text):
            Text(text).font(Self.font).foregroundStyle(Theme.approvalFieldName).fixedSize()
                .frame(width: ApprovalDetail.textWidth(text), alignment: .leading)
        case .escape(let code):
            Text(ApprovalDetail.chipLabel(code))
                .font(Self.font)
                .foregroundStyle(Theme.text2)
                .fixedSize()
                .frame(width: ApprovalDetail.textWidth(ApprovalDetail.chipLabel(code)), alignment: .leading)
                .padding(.horizontal, ApprovalDetail.chipInset)
                .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Theme.fillControl))
                .padding(.horizontal, ApprovalDetail.chipGap)
        case .wrap:
            Text(ApprovalDetail.wrapGlyph)
                .font(Self.font)
                .foregroundStyle(Theme.text3)
                .fixedSize()
                .frame(width: ApprovalDetail.textWidth(ApprovalDetail.wrapGlyph), alignment: .leading)
                .padding(.trailing, ApprovalDetail.wrapGap)
        }
    }
}

// MARK: - The block

struct ApprovalNotificationReview: View {
    let request: LocalRequest
    let display: ApprovalDisplay
    let sessions: [AgentSession]
    let ui: IslandUI
    let referenceDate: Date?

    static let showSessions = IslandTarget.approval(.showSessions)

    static func keyRows(_ request: LocalRequest) -> [IslandTarget] {
        [showSessions, .approvalCard, .approval(.reviewTerminal(request.id))]
    }

    static func contains(_ target: IslandTarget, request: LocalRequest) -> Bool {
        keyRows(request).contains(target) || target == .approval(.deny(request.id))
            || (request.canAllow && target == .approval(.allow(request.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if display.userOpened, display.open == request {
                ApprovalCardView(request: request, display: display, session: sessions.first { $0.id == request.sessionID },
                                 labels: RowLabels(sessions), ui: ui, referenceDate: referenceDate)
                    .id(request.id)
                    .padding(.horizontal, 10)
                    .padding(.top, ApprovalLayout.blockTop)
                    .padding(.bottom, ApprovalLayout.blockBottom)
            }
        }
    }

    private var header: some View {
        let side = max(0, (Metrics.expandedWidth - ui.cameraHousing.width) / 2 - 20)
        let target = Self.showSessions
        let hot = ui.hovered == target
        return HStack(spacing: 0) {
            HStack(spacing: 6) {
                DecisionBell(count: nil)
                StateWord(text: "Permission", phase: .attention, dot: false)
            }
            .frame(width: side, alignment: .leading)
            Spacer(minLength: ui.cameraHousing.width)
            HStack(spacing: 5) {
                Text("All Sessions")
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: ApprovalLayout.buttonHeight)
            .background(HoverFill(hot: hot, radius: 6))
            .islandTarget(target)
            .frame(width: side, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .frame(height: ui.notch.height)
    }
}

/// The card and its stubs, drawn in the list view only. Settings, the finder and New Task replace
/// the list, so they never reach this.
struct ApprovalBlock: View {
    let ui: IslandUI
    let sessions: [AgentSession]
    let display: ApprovalDisplay
    let presentation: ApprovalListPresentation
    let jumpOrder: [String]
    let referenceDate: Date?

    func card(for request: LocalRequest, labels: RowLabels) -> ApprovalCardView {
        ApprovalCardView(request: request, display: display, session: sessions.first { $0.id == request.sessionID },
                         labels: labels, ui: ui, referenceDate: referenceDate,
                         hasSessionControls: presentation.represented.contains(request.sessionID),
                         jumpHint: shortcut(request.sessionID))
    }

    func stubRow(for request: LocalRequest, labels: RowLabels) -> ApprovalStubRow {
        ApprovalStubRow(request: request, session: sessions.first { $0.id == request.sessionID },
                        labels: labels, ui: ui, userOpened: display.userOpened,
                        offersJump: presentation.represented.contains(request.sessionID),
                        jumpHint: shortcut(request.sessionID), referenceDate: referenceDate)
    }

    var body: some View {
        if let open = display.open {
            let labels = RowLabels(sessions)
            let size = Metrics.approvalBlock(ui)
            VStack(spacing: ApprovalLayout.stubGap) {
                card(for: open, labels: labels)
                    .id(open.id)
                ForEach(presentation.stubs) { stub in
                    stubRow(for: stub, labels: labels)
                }
                if let next = presentation.overflow {
                    let target = IslandTarget.approval(.show(next.sessionID))
                    let hot = ui.hovered == target
                    let label = Text("\(size.hiddenStubs) more waiting")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hot ? Theme.text1 : Theme.text2)
                        .padding(.horizontal, 10)
                        .frame(height: ApprovalLayout.overflowLine)
                        .background(HoverFill(hot: hot, radius: 6))
                        .contentShape(Rectangle())
                    if display.userOpened {
                        label.islandTarget(target)
                            .accessibilityHint("Review the next waiting session")
                    } else {
                        label
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, ApprovalLayout.blockTop)
            .padding(.bottom, ApprovalLayout.blockBottom)
            .frame(height: size.height, alignment: .top)
        }
    }

    private func shortcut(_ id: String) -> Int? {
        guard ui.showsJumpHints, presentation.represented.contains(id),
              let index = jumpOrder.firstIndex(of: id), index < 9 else { return nil }
        return index + 1
    }
}

/// Where the card is at a pointer or a highlight. A frame only: the card's children are separate
/// accessibility elements, which a combining target would merge into one.
private struct ApprovalFrame: ViewModifier {
    let target: IslandTarget

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { g in
                Color.clear.preference(
                    key: TargetFramesKey.self,
                    value: [TargetFrame(target: target, rect: g.frame(in: .named(IslandSpace.name)))])
            })
    }
}

/// The card's VoiceOver elements, so a report can say which one holds the cursor.
private enum CardElement: Hashable { case text, deny, allow, terminal }

struct ApprovalCardView: View {
    let request: LocalRequest
    let display: ApprovalDisplay
    let session: AgentSession?
    let labels: RowLabels
    let ui: IslandUI
    let referenceDate: Date?
    var hasSessionControls = false
    var jumpHint: Int?

    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.islandPerform) private var perform
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var focus: CardElement?
    /// The element Bellhop itself asked VoiceOver to move to, until its report arrives.
    @State private var asked: CardElement?

    private var position: ApprovalQueues.Position? { display.position }
    private var title: String { labels.titles[request.sessionID] ?? "New session" }
    private var harness: String {
        if let session, session.agent == request.agent { return session.harnessLabel }
        return request.agent == "codex" ? "Codex" : "Claude Code"
    }

    struct RequesterLabel {
        let runs: [ApprovalDetail.Run]

        var display: String {
            runs.map { run in
                switch run {
                case .text(let text), .label(let text): text
                case .escape(let code): "‹\(ApprovalDetail.chipLabel(code))›"
                case .wrap: ApprovalDetail.wrapGlyph
                }
            }.joined()
        }

        var spoken: String { ApprovalDetail.spoken(runs) }
    }

    nonisolated static func requester(_ request: LocalRequest, session: AgentSession?) -> RequesterLabel? {
        let threadID = request.agent == "codex" ? CodexRollout.rolloutThreadID(request.transcriptPath) : nil
        let candidates = session?.agent == request.agent ? session?.subagents ?? [] : []
        let child = candidates.first { child in
            if let id = request.agentID { return child.id.utf8.elementsEqual(id.utf8) }
            return child.isCodexThread && threadID?.caseInsensitiveCompare(child.id) == .orderedSame
        }
        guard let id = child?.id ?? request.agentID else { return nil }
        let name = [child?.nickname, child?.type].compactMap { $0 }.first { !$0.isEmpty } ?? "Subagent"
        let shortName = name.unicodeScalars.prefix(32)
        let suffix = child?.displayIDSuffix ?? String(String.UnicodeScalarView(id.unicodeScalars.suffix(8)))
        let label = String(String.UnicodeScalarView(shortName)) + (shortName.endIndex == name.unicodeScalars.endIndex ? "" : "...")
        return RequesterLabel(runs: ApprovalDetail.lineRuns("\(label) (\(suffix))", asciiOnly: true))
    }

    var body: some View {
        let user = display.userOpened
        let lit = Self.isHighlighted(ui.hovered, request: request)
        HStack(alignment: .top, spacing: 12) {
            HarnessMark(phase: session?.phase ?? .attention, agent: request.agent)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                textBlock
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(summary)
                    .accessibilityValue(Self.spokenDetail(request))
                    .modifier(VoiceOverFocus(focus: $focus, element: .text, live: !snapshot))
                foot(user: user, armed: display.armed)
            }
            .frame(width: ApprovalLayout.textColumn, alignment: .topLeading)
        }
        .padding(.horizontal, ApprovalLayout.cardInset)
        .padding(.vertical, ApprovalLayout.cardVertical)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(HoverFill(hot: lit, radius: 12))
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.fillRaised))
        .modifier(ApprovalFrame(target: user ? .approvalCard : .approval(.claim)))
        .accessibilityElement(children: .contain)
        .modifier(CardVoiceOver(request: request, summary: summary, focus: $focus, asked: $asked, ui: ui,
                                live: !snapshot))
    }

    /// The card is the highlight's target, or a control inside it is: focus is on the card, which the
    /// chord needs, along with the user's own move there and the card's second on screen.
    static func isHighlighted(_ hovered: IslandTarget?, request: LocalRequest) -> Bool {
        switch hovered {
        case .approvalCard: true
        case .approval(.allow(let id)), .approval(.deny(let id)): id == request.id
        case .approval(.terminal(let id)): id == request.sessionID
        case .approval(.reviewTerminal(let id)): id == request.id
        default: false
        }
    }

    // MARK: Text

    private var textBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .frame(height: ApprovalLayout.headLine)
            HStack(spacing: 8) {
                ApprovalRowView(runs: request.detail.question)
                    .layoutPriority(1)
                if let requester = Self.requester(request, session: session) {
                    Text("Asked by \(requester.display)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                        .help(requester.display)
                }
            }
            .frame(height: ApprovalLayout.rowHeight, alignment: .leading)
            .padding(.top, ApprovalLayout.questionGap)
            ForEach(request.detail.directory.indices, id: \.self) { i in
                ApprovalRowView(runs: request.detail.directory[i], color: Theme.text2)
            }
            detailBox
                .padding(.top, ApprovalLayout.boxGap)
            if !request.detail.complete {
                Text(Self.notWholeNotice)
                    .font(.system(size: ApprovalLayout.noticeSize))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .frame(height: ApprovalLayout.rowHeight, alignment: .leading)
                    .padding(.top, ApprovalLayout.noticeGap)
            }
        }
    }

    /// The meta a row of this session draws, cut the same way. The title gives way before it does, but
    /// it never takes more than `metaWidth`, so a long title still leaves the harness readable.
    static func headerMeta(_ session: AgentSession, labels: RowLabels) -> RowText.MetaPlan {
        RowMeasure.plan(session, labels: labels, peek: false)
    }

    @ViewBuilder
    private var meta: some View {
        if let session, session.agent == request.agent {
            let plan = Self.headerMeta(session, labels: labels)
            MetaText(text: plan.text, fullFolder: plan.fullFolder, fullBranch: plan.fullBranch,
                     spokenText: plan.spokenText,
                     keepsEnd: labels.metas[session.id]?.branch != nil || labels.trailing(session.id) != nil)
                .layoutPriority(2)
                .frame(maxWidth: Self.metaWidth, alignment: .leading)
        } else {
            Text(harness).font(.system(size: 11)).foregroundStyle(Theme.text3).lineLimit(1).fixedSize()
        }
    }

    static let metaWidth: CGFloat = 230

    /// Why Allow is missing, in plain words and on one row (`ApprovalLayout.noticeSize` in the text
    /// column). VoiceOver says the same words.
    static let notWholeNotice = "Can’t be shown in full, so it can only be denied or answered in the terminal"

    var elapsed: Elapsed? { display.since[request.id].map { Elapsed(since: $0, referenceDate: referenceDate) } }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(session?.displayTitle == nil ? Theme.text2 : Theme.text1)
                .lineLimit(1)
                .truncationMode(.tail)
            meta
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                if let position, position.count > 1 {
                    Text("Request \(position.index) of \(position.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.text3)
                }
                if let elapsed { elapsed }
            }
            .fixedSize()
        }
    }

    /// The black surface inside the card. It clips at its own edge: a request whose rows all fit
    /// (`complete`) never reaches it, and one that does not is denied or answered in the terminal.
    private var detailBox: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(request.detail.rows.indices, id: \.self) { i in
                ApprovalRowView(runs: request.detail.rows[i])
            }
        }
        .padding(.horizontal, ApprovalLayout.boxHorizontal)
        .padding(.vertical, ApprovalLayout.boxVertical)
        .frame(width: ApprovalLayout.textColumn,
               height: CGFloat(max(request.detail.rows.count, 1)) * ApprovalLayout.rowHeight + 2 * ApprovalLayout.boxVertical,
               alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: Foot

    @ViewBuilder
    private func foot(user: Bool, armed: Bool) -> some View {
        HStack(spacing: 8) {
            if user {
                terminalLink(live: true)
                if hasSessionControls { ApprovalSessionControls(id: request.sessionID, ui: ui) }
                Spacer(minLength: 8)
                buttons(armed: armed)
            } else {
                terminalLink(live: false)
                Spacer(minLength: 8)
                Text("Click to answer")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .islandTarget(.approval(.claim))
            }
        }
        .frame(height: ApprovalLayout.buttonHeight)
        .padding(.top, ApprovalLayout.footGap)
    }

    private func terminalLink(live: Bool) -> some View {
        let target = IslandTarget.approval(ui.permissionReview?.id == request.id
                                          ? .reviewTerminal(request.id) : .terminal(request.sessionID))
        let hot = ui.hovered == target
        let label = HStack(spacing: 5) {
            Text("Answer in Terminal ↗")
            if let jumpHint {
                Text("\(jumpHint)").monospacedDigit().accessibilityHidden(true)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(hot ? Theme.text1 : Theme.text2)
        .lineLimit(1)
        .fixedSize()
        // The target is as tall as a button and reaches `ApprovalLayout.linkSlop` past the label, because a
        // click must land inside the target's exact frame.
        let hit = label
            .padding(.trailing, ApprovalLayout.linkSlop)
            .frame(height: ApprovalLayout.buttonHeight, alignment: .leading)
            .contentShape(Rectangle())
        return Group {
            if live {
                hit.islandTarget(target)
                    .accessibilityHint(jumpHint.map { "Press \($0) to jump to this session" } ?? "")
                    .modifier(VoiceOverFocus(focus: $focus, element: .terminal, live: !snapshot))
            } else {
                label
            }
        }
    }

    @ViewBuilder
    private func buttons(armed: Bool) -> some View {
        let deny = IslandTarget.approval(.deny(request.id))
        let allow = IslandTarget.approval(.allow(request.id))
        HStack(spacing: 8) {
            Self.control(ApprovalButton(label: "Deny", key: "⌘D", style: .deny, hot: ui.hovered == deny),
                         target: deny, armed: armed, label: Self.buttonName("Deny", request))
                .modifier(VoiceOverFocus(focus: $focus, element: .deny, live: !snapshot))
            if request.canAllow {
                Self.control(ApprovalButton(label: "Allow", key: "⌘↩", style: .allow, hot: ui.hovered == allow),
                             target: allow, armed: armed, label: Self.buttonName("Allow", request))
                    .modifier(VoiceOverFocus(focus: $focus, element: .allow, live: !snapshot))
            }
        }
        .opacity(armed ? 1 : Motion.approvalUnarmedOpacity)
        .animation(reduceMotion ? nil : Motion.rowHover, value: armed)
    }

    /// A button is a target only while armed; before that it is drawn, dimmed, and VoiceOver finds
    /// it disabled.
    @ViewBuilder
    private static func control(_ button: ApprovalButton, target: IslandTarget, armed: Bool, label: String) -> some View {
        if armed {
            button.islandTarget(target).accessibilityLabel(label)
        } else {
            button
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isButton)
                .disabled(true)
        }
    }

    // MARK: Speech

    /// "Allow Bash", from the question's own runs.
    static func spokenQuestion(_ request: LocalRequest) -> String {
        var spoken = ApprovalDetail.spoken(request.detail.question)
        if spoken.hasSuffix("?") { spoken.removeLast() }
        return spoken
    }

    /// A button's name for VoiceOver: what it does, the question, the first detail row and how many
    /// rows follow it, so that a longer request is not taken for its first line.
    static func buttonName(_ verb: String, _ request: LocalRequest) -> String {
        let rows = request.detail.rows
        let first = rows.first.map(ApprovalDetail.spoken) ?? "no details"
        let rest = rows.count - 1
        let more = rest > 0 ? ", and \(rest) more \(rest == 1 ? "line" : "lines")" : ""
        return "\(verb) \(spokenQuestion(request)), \(first)\(more)"
    }

    private var summary: String {
        let directory = request.detail.directory.map(ApprovalDetail.spoken).joined(separator: " ")
        let position = position.map { $0.count > 1 ? "Request \($0.index) of \($0.count) in this session." : "" } ?? ""
        let requester = Self.requester(request, session: session).map { "Requested by \($0.spoken)." } ?? ""
        return ["Permission request. \(title), \(harness).", position, requester,
                ApprovalDetail.spoken(request.detail.question), "\(directory)."].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func spokenDetail(_ request: LocalRequest) -> String {
        let rows = request.detail.rows.map(ApprovalDetail.spoken).joined(separator: ". ")
        return request.detail.complete ? rows : rows + ". " + Self.notWholeNotice
    }
}

// MARK: - Buttons

struct ApprovalButton: View {
    enum Style { case deny, allow }
    let label: String
    var key: String?
    var style: Style
    var hot = false

    var body: some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 12, weight: .semibold))
            if let key {
                Text(key).font(.system(size: 11))
                    .foregroundStyle(style == .allow ? AnyShapeStyle(Theme.surface.opacity(0.6)) : AnyShapeStyle(Theme.text1))
            }
        }
        .foregroundStyle(style == .allow ? AnyShapeStyle(Theme.surface) : AnyShapeStyle(Theme.text1))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 12)
        .frame(height: ApprovalLayout.buttonHeight)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill))
        .background(HoverFill(hot: hot && style != .allow, radius: 6))
        .contentShape(Rectangle())
        .animation(Motion.rowHover, value: hot)
    }

    private var fill: AnyShapeStyle {
        switch style {
        case .allow: hot ? AnyShapeStyle(Theme.knob) : AnyShapeStyle(Theme.text1)
        case .deny: AnyShapeStyle(Theme.fillDeny)
        }
    }
}

// MARK: - Stubs

/// Another session's request: its mark, its title, `Allow <tool>?` and the time. A click opens its
/// card. A stub never decides.
struct ApprovalStubRow: View {
    let request: LocalRequest
    let session: AgentSession?
    let labels: RowLabels
    let ui: IslandUI
    let userOpened: Bool
    var offersJump = false
    var jumpHint: Int?
    let referenceDate: Date?

    var elapsed: Elapsed? { ui.approval.since[request.id].map { Elapsed(since: $0, referenceDate: referenceDate) } }

    var body: some View {
        let target = IslandTarget.approval(.show(request.sessionID))
        let hot = ui.hovered == target
        let row = HStack(spacing: 12) {
            HarnessMark(phase: session?.phase ?? .attention, agent: request.agent, size: 20)
                .accessibilityHidden(true)
            Text(labels.titles[request.sessionID] ?? "New session")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .layoutPriority(1)
            ApprovalRowView(runs: request.detail.question, color: Theme.text2)
                .frame(maxWidth: 210, alignment: .leading)
                .clipped()
            Spacer(minLength: 0)
            if let elapsed { elapsed }
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
        }
        .frame(height: ApprovalLayout.stubHeight)
        .background(HoverFill(hot: hot, radius: 12))
        .contentShape(Rectangle())
        HStack(spacing: 8) {
            if userOpened {
                let provider = session?.agent == request.agent ? session?.harnessLabel : nil
                row.islandTarget(target)
                    .accessibilityLabel("\(labels.titles[request.sessionID] ?? "New session"), \(provider ?? (request.agent == "codex" ? "Codex" : "Claude Code")), \(ApprovalDetail.spoken(request.detail.question))")
                    .accessibilityHint("Review request")
                if offersJump {
                    jumpLink
                    ApprovalSessionControls(id: request.sessionID, ui: ui)
                }
            } else {
                row.accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, ApprovalLayout.cardInset)
    }

    private var jumpLink: some View {
        let jump = IslandTarget.approval(.terminal(request.sessionID))
        let hot = ui.hovered == jump
        return HStack(spacing: 5) {
            Text("Jump ↗")
            if let jumpHint { Text("\(jumpHint)").monospacedDigit().accessibilityHidden(true) }
        }
        .font(.system(size: 11))
        .foregroundStyle(hot ? Theme.text1 : Theme.text2)
        .fixedSize()
        .padding(.horizontal, 6)
        .frame(height: ApprovalLayout.buttonHeight)
        .background(HoverFill(hot: hot, radius: 6))
        .contentShape(Rectangle())
        .islandTarget(jump)
        .accessibilityLabel("Jump to \(labels.titles[request.sessionID] ?? "session")")
        .accessibilityHint(jumpHint.map { "Press \($0) to jump to this session" } ?? "")
    }
}

private struct ApprovalSessionControls: View {
    let id: String
    let ui: IslandUI

    var body: some View {
        let expanded = ui.sessionDetails[id] != nil
        HStack(spacing: 2) {
            button(expanded ? "chevron.down" : "chevron.right", target: .approvalSessionDetails(id))
                .accessibilityLabel("Session details")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .help("Session details")
            button("xmark", target: .approvalSessionDismiss(id))
                .accessibilityLabel("Remove session")
                .help("Remove session")
        }
    }

    private func button(_ symbol: String, target: IslandTarget) -> some View {
        let hot = ui.hovered == target
        return Image(systemName: symbol)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .frame(width: 22, height: ApprovalLayout.buttonHeight)
            .background(HoverFill(hot: hot, radius: 6))
            .contentShape(Rectangle())
            .islandTarget(target)
    }
}

// MARK: - VoiceOver

/// Marks an element as one the VoiceOver cursor can be reported on. Live only: ImageRenderer
/// drops a view that asks for accessibility focus.
private struct VoiceOverFocus: ViewModifier {
    var focus: AccessibilityFocusState<CardElement?>.Binding
    let element: CardElement
    let live: Bool

    func body(content: Content) -> some View {
        if live { content.accessibilityFocused(focus, equals: element) } else { content }
    }
}

/// Moves VoiceOver to the card's text when its request appears, says so, and reports where the
/// cursor goes afterwards. The first report that names the element Bellhop asked for is Bellhop's
/// own move; every other arrival on a card element is the user's.
private struct CardVoiceOver: ViewModifier {
    let request: LocalRequest
    let summary: String
    var focus: AccessibilityFocusState<CardElement?>.Binding
    @Binding var asked: CardElement?
    let ui: IslandUI
    let live: Bool
    @Environment(\.islandPresentationIsCurrent) private var presentationIsCurrent

    func body(content: Content) -> some View {
        if live {
            content
                .onAppear {
                    guard presentationIsCurrent() else { return }
                    asked = .text
                    focus.wrappedValue = .text
                    AccessibilityNotification.Announcement(summary).post()
                }
                .onChange(of: focus.wrappedValue) { _, element in report(element) }
        } else {
            content
        }
    }

    private func report(_ element: CardElement?) {
        guard presentationIsCurrent() else { return }
        guard element != nil else {
            ui.onApprovalVoiceOver?(false, false)
            return
        }
        if asked == element {
            asked = nil
            ui.onApprovalVoiceOver?(true, false)
        } else {
            ui.onApprovalVoiceOver?(true, true)
        }
    }
}

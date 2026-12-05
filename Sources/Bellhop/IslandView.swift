import SwiftUI

enum IslandMode: Equatable { case collapsed, peek, expanded }

/// What the root view reports to the window controller whenever the island's target frame changes.
struct IslandReport: Equatable {
    var size: CGSize
    var mode: IslandMode
}

@Observable
final class IslandUI {
    var mode: IslandMode = .collapsed
    var hovering = false
    var hovered: IslandTarget?
    var peekID: String?
    /// Generation of the current peek, used to restart its countdown on replacement.
    var peekGeneration = 0
    /// The history list shown past its default length (`.showMore`).
    var historyExpanded = false
    var notch = CGSize(width: 200, height: 32)
    var hasNotch = true
    var hooksInstalled = true
    /// The window is hidden: every animation stops.
    var occluded = false
    /// Row order frozen while the pointer is inside an open island (nil: sorted live).
    var frozen: FrozenOrder?

    /// Hit-testing inputs. Not observed: they change on every layout pass.
    @ObservationIgnored var targets: [TargetFrame] = []
    @ObservationIgnored var listRegion: CGRect?
    @ObservationIgnored var onFrame: ((CGSize, IslandMode) -> Void)?
}

private struct SnapshotKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Set by Snapshot: ImageRenderer can't draw ScrollView, AppKit views or run onAppear.
    var bellhopSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

extension Attention {
    /// Whether the row carries a third line of its own: option hints, or the command.
    var hasAction: Bool { kind == .question ? !options.isEmpty : !(detail ?? "").isEmpty }
}

struct SessionGroup: Identifiable {
    let title: String
    let sessions: [AgentSession]
    var id: String { title }
}

/// Each row's section, slot and height when the pointer entered the open island. While it
/// holds, existing hit targets stay put as phases change; new sessions append and removed ones vanish.
struct FrozenOrder: Equatable {
    var sections: [String: String] = [:]
    var slots: [String: Int] = [:]
    var heights: [String: CGFloat] = [:]

    init(_ groups: [SessionGroup]) {
        var slot = 0
        for g in groups {
            for s in g.sessions {
                sections[s.id] = g.title
                heights[s.id] = Metrics.rowHeight(s)
                slots[s.id] = slot
                slot += 1
            }
        }
    }
}

/// Sizes live in one place so the view and the mouse hit-testing always agree.
enum Metrics {
    static let wing: CGFloat = 44
    static let expandedWidth: CGFloat = 560
    static let peekWidth: CGFloat = 480
    static let footer: CGFloat = 18
    static let maxList: CGFloat = 640

    static let rowBase: CGFloat = 58
    /// A needs-you row with option hints or a command line.
    static let rowAttention: CGFloat = 80
    /// The child line: 16 pt plus a 4 pt gap.
    static let childLine: CGFloat = 20
    static let sectionHeader: CGFloat = 26
    static let sectionGap: CGFloat = 6
    static let historyRow: CGFloat = 30
    static let noticeRow: CGFloat = 32
    static let hooksRow: CGFloat = 28
    static let listPadTop: CGFloat = 4
    static let listPadBottom: CGFloat = 6
    static let historyLimit = 5
    static let historyLimitExpanded = 20
    /// Width of the mark column plus its gap, and the text inset it gives: 10 + 32 + 12.
    static let markColumn: CGFloat = 32
    static let textInset: CGFloat = 54

    /// The island's drop shadow, and the margins that keep it inside the panel.
    static let shadowRadius: CGFloat = 22
    static let shadowY: CGFloat = 10
    static let shadowSide: CGFloat = 40
    static let shadowBelow: CGFloat = 56

    static func mode(_ ui: IslandUI, _ sessions: [AgentSession]) -> IslandMode {
        effectiveMode(ui.mode, peekID: ui.peekID, sessions)
    }

    /// The mode that will actually be on screen if `mode` is set: a peek whose session is gone is collapsed.
    static func effectiveMode(_ mode: IslandMode, peekID: String?, _ sessions: [AgentSession]) -> IslandMode {
        if mode == .peek, !sessions.contains(where: { $0.id == peekID }) { return .collapsed }
        return mode
    }

    static func ear(_ m: IslandMode) -> CGFloat { m == .collapsed ? Motion.earCollapsed : Motion.earOpen }
    static func bottomRadius(_ m: IslandMode) -> CGFloat { m == .collapsed ? Motion.radiusCollapsed : Motion.radiusOpen }

    static func hasChildren(_ s: AgentSession) -> Bool { !s.subagents.isEmpty || !s.shells.isEmpty }

    /// 58 pt; 80 with option hints or a command; 78 with a child line. Hints win over the child
    /// line, and the peek never shows one.
    static func rowHeight(_ s: AgentSession, peek: Bool = false, frozen: FrozenOrder? = nil) -> CGFloat {
        if !peek, let height = frozen?.heights[s.id] { return height }
        if s.phase == .attention, let a = s.attention, a.hasAction { return rowAttention }
        return !peek && hasChildren(s) ? rowBase + childLine : rowBase
    }

    static let sectionOrder = ["Needs you", "Your turn", "Working"]

    /// Sessions in sections. With `frozen`, a row keeps its frozen section and slot; sessions it
    /// has not seen follow the others in their section.
    static func groups(_ ss: [AgentSession], frozen: FrozenOrder? = nil) -> [SessionGroup] {
        func section(_ s: AgentSession) -> String { frozen?.sections[s.id] ?? RowText.sectionTitle(s.phase) }
        return sectionOrder.compactMap { title in
            let members = ss.filter { section($0) == title }
            guard !members.isEmpty else { return nil }
            guard let frozen else { return SessionGroup(title: title, sessions: members) }
            let known = members.filter { frozen.slots[$0.id] != nil }.sorted { frozen.slots[$0.id]! < frozen.slots[$1.id]! }
            return SessionGroup(title: title, sessions: known + members.filter { frozen.slots[$0.id] == nil })
        }
    }

    /// Recent sessions not already live. Unexpanded it returns one past the limit, which is how the
    /// list knows to offer "Show more".
    static func historyShown(_ h: HistoryStore, _ ss: [AgentSession], expanded: Bool = false) -> [HistoryEntry] {
        let live = Set(ss.map(\.id))
        return Array(h.entries.lazy.filter { !live.contains($0.id) }.prefix(expanded ? historyLimitExpanded : historyLimit + 1))
    }

    /// The rows drawn, and whether "Show more" follows them.
    static func historyRows(_ hist: [HistoryEntry], expanded: Bool) -> (rows: [HistoryEntry], more: Bool) {
        expanded
            ? (Array(hist.prefix(historyLimitExpanded)), false)
            : (Array(hist.prefix(historyLimit)), hist.count > historyLimit)
    }

    /// Full height of the scrolling content: every header, row and gap.
    static func contentHeight(_ ss: [AgentSession], _ hist: [HistoryEntry], hooksInstalled: Bool,
                              historyExpanded: Bool = false, frozen: FrozenOrder? = nil) -> CGFloat {
        var blocks: [CGFloat] = groups(ss, frozen: frozen).map { g in
            sectionHeader + g.sessions.map { rowHeight($0, frozen: frozen) }.reduce(0, +)
        }
        if ss.isEmpty { blocks.append(noticeRow + (hooksInstalled ? 0 : hooksRow)) }
        let recent = historyRows(hist, expanded: historyExpanded)
        if !recent.rows.isEmpty {
            blocks.append(sectionHeader + CGFloat(recent.rows.count + (recent.more ? 1 : 0)) * historyRow)
        }
        return listPadTop + blocks.reduce(0, +) + CGFloat(max(blocks.count - 1, 0)) * sectionGap + listPadBottom
    }

    static func listHeight(_ ss: [AgentSession], _ hist: [HistoryEntry], hooksInstalled: Bool,
                           historyExpanded: Bool = false, frozen: FrozenOrder? = nil) -> CGFloat {
        min(contentHeight(ss, hist, hooksInstalled: hooksInstalled, historyExpanded: historyExpanded, frozen: frozen), maxList)
    }

    static func bodySize(_ m: IslandMode, _ ui: IslandUI, _ ss: [AgentSession], _ hist: [HistoryEntry],
                         now: Date = Date()) -> CGSize {
        let n = ui.notch
        switch m {
        case .collapsed:
            if ss.isEmpty || RowText.isQuiet(ss, now: now) { return CGSize(width: n.width, height: n.height) }
            return CGSize(width: n.width + 2 * wing, height: n.height)
        case .peek:
            let row = ss.first { $0.id == ui.peekID }.map { rowHeight($0, peek: true) } ?? rowBase
            return CGSize(width: peekWidth, height: n.height + row + 10)
        case .expanded:
            let list = listHeight(ss, hist, hooksInstalled: ui.hooksInstalled, historyExpanded: ui.historyExpanded, frozen: ui.frozen)
            return CGSize(width: expandedWidth, height: n.height + list + footer)
        }
    }

    static func frameSize(_ m: IslandMode, _ ui: IslandUI, _ ss: [AgentSession], _ hist: [HistoryEntry],
                          now: Date = Date()) -> CGSize {
        let b = bodySize(m, ui, ss, hist, now: now)
        return CGSize(width: b.width + 2 * ear(m), height: b.height)
    }

    /// The one size the panel is ever created at: the widest and tallest island in any mode, plus
    /// its shadow. Derived from the layout constants so it cannot drift from them.
    static func panelSize(notch: CGSize) -> CGSize {
        CGSize(
            width: expandedWidth + 2 * ear(.expanded) + 2 * shadowSide,
            height: notch.height + maxList + footer + shadowBelow
        )
    }

    /// The room one mode's island needs: exactly the island when collapsed, otherwise with room
    /// for the shadow. Always within `panelSize(notch:)`.
    static func windowSize(for frame: CGSize, _ m: IslandMode) -> CGSize {
        m == .collapsed
            ? CGSize(width: ceil(frame.width), height: ceil(frame.height))
            : CGSize(width: ceil(frame.width + 2 * shadowSide), height: ceil(frame.height + shadowBelow))
    }
}

// MARK: - Shape

/// The notch silhouette: flush with the top edge, with small flared "ears"
/// where it meets the menu bar and soft corners at the bottom.
struct NotchShape: Shape {
    var ear: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(ear, bottomRadius) }
        set { ear = newValue.first; bottomRadius = newValue.second }
    }

    func path(in r: CGRect) -> Path {
        let br = min(bottomRadius, r.height / 2, (r.width - 2 * ear) / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + ear, y: r.minY + ear), control: CGPoint(x: r.minX + ear, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + ear, y: r.maxY - br))
        p.addQuadCurve(to: CGPoint(x: r.minX + ear + br, y: r.maxY), control: CGPoint(x: r.minX + ear, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - ear - br, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - ear, y: r.maxY - br), control: CGPoint(x: r.maxX - ear, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - ear, y: r.minY + ear))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - ear, y: r.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Root

struct IslandView: View {
    let store: SessionStore
    let history: HistoryStore
    let ui: IslandUI
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The clock only matters to the quiet rule; a slow tick re-reads it.
        TimelineView(.periodic(from: .now, by: Motion.quietCheck)) { tl in
            island(now: tl.date)
        }
    }

    private func island(now: Date) -> some View {
        let sessions = store.ordered
        let hist = Metrics.historyShown(history, sessions, expanded: ui.historyExpanded)
        let mode = Metrics.mode(ui, sessions)
        let size = Metrics.bodySize(mode, ui, sessions, hist, now: now)
        let frame = Metrics.frameSize(mode, ui, sessions, hist, now: now)
        let ear = Metrics.ear(mode)
        let shape = NotchShape(ear: ear, bottomRadius: Metrics.bottomRadius(mode))
        let spring = mode == .collapsed ? Motion.close : Motion.open
        // Hover is acknowledged by drawing the shape wider; layout and the hit rect stay put.
        let grow = mode == .collapsed && ui.hovering ? Motion.hoverGrow : 0
        let animate = !snapshot && !reduceMotion && !ui.occluded
        let quiet = RowText.isQuiet(sessions, now: now)

        return content(mode, sessions, hist, quiet: quiet)
            .frame(width: size.width, height: size.height, alignment: .top)
            .padding(.horizontal, ear)
            .background(surface(mode, sessions, size, animate: animate))
            .clipShape(shape)
            .background(shape.fill(Color.black).padding(.horizontal, -grow))
            .shadow(color: .black.opacity(mode == .collapsed ? 0 : 0.55), radius: Metrics.shadowRadius, y: Metrics.shadowY)
            .animation(spring, value: mode)
            .animation(spring, value: size)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .coordinateSpace(name: IslandSpace.name)
            .environment(\.bellhopAnimate, animate)
            .background { if !snapshot { OcclusionReader(ui: ui) } }
            .onPreferenceChange(TargetFramesKey.self) { ui.targets = $0 }
            .onPreferenceChange(ListRegionKey.self) { ui.listRegion = $0 }
            .onChange(of: IslandReport(size: frame, mode: mode), initial: true) {
                ui.onFrame?(frame, mode)
            }
            .onChange(of: ui.hovering) { _, hovering in
                if hovering, mode == .expanded {
                    ui.frozen = FrozenOrder(Metrics.groups(store.ordered))
                } else if !hovering {
                    withAnimation(Motion.reorder) { ui.frozen = nil }
                }
            }
            .onChange(of: mode) { _, new in
                ui.frozen = new == .expanded && ui.hovering ? FrozenOrder(Metrics.groups(store.ordered)) : nil
            }
    }

    /// Black where the island meets the hardware; the dominant state's horizon below it.
    @ViewBuilder
    private func surface(_ mode: IslandMode, _ sessions: [AgentSession], _ size: CGSize, animate: Bool) -> some View {
        switch mode {
        case .collapsed:
            Color.black
        case .peek:
            let phase = sessions.first { $0.id == ui.peekID }?.phase ?? .idle
            PanelSurface(phase: phase, band: size.height - ui.notch.height, floor: 0, strength: SurfaceModel.peekStrength)
        case .expanded:
            let dominant = Metrics.dominant(sessions)
            PanelSurface(
                phase: dominant ?? .idle,
                band: SurfaceModel.bandHeight(body: size.height),
                strength: sessions.isEmpty ? SurfaceModel.emptyStrength : 1,
                animated: animate && (dominant == .working || dominant == .attention))
        }
    }

    @ViewBuilder
    private func content(_ mode: IslandMode, _ sessions: [AgentSession], _ hist: [HistoryEntry], quiet: Bool) -> some View {
        switch mode {
        case .collapsed:
            CollapsedView(sessions: sessions, ui: ui, quiet: quiet)
                .opacity(ui.hovering ? Motion.hoverAckOpacityTo : Motion.hoverAckOpacityFrom)
                .islandTarget(.open)
                .transition(.opacity.animation(Motion.contentIn))
        case .peek:
            if let s = sessions.first(where: { $0.id == ui.peekID }) {
                PeekView(session: s, sessions: sessions, ui: ui)
                    .transition(.reveal)
            }
        case .expanded:
            ExpandedView(sessions: sessions, history: hist, ui: ui, agents: store.runningSubagentTotal)
                .transition(.reveal)
        }
    }
}

extension AnyTransition {
    static var reveal: AnyTransition {
        .asymmetric(
            insertion: AnyTransition.opacity
                .combined(with: .offset(y: Motion.contentInOffset))
                .combined(with: .scale(scale: Motion.contentInScale, anchor: .top))
                .animation(Motion.contentIn),
            removal: .opacity.animation(Motion.contentOut)
        )
    }
}

// MARK: - Collapsed

struct CollapsedView: View {
    let sessions: [AgentSession]
    let ui: IslandUI
    var quiet = false

    var body: some View {
        let lit = !sessions.isEmpty && !quiet
        HStack(spacing: 0) {
            if lit {
                HStack(spacing: 4) {
                    ForEach(Array(RowText.wingDots(sessions).enumerated()), id: \.offset) { i, phase in
                        StateDot(phase: phase, diameter: 5, index: i)
                    }
                }
                .padding(.leading, 14)
                Spacer(minLength: 0)
                RightWing(sessions: sessions)
                    .padding(.trailing, 14)
            } else {
                Color.clear
            }
        }
        .frame(height: ui.notch.height)
        .background {
            if lit, let d = Metrics.dominant(sessions) { WingRim(phase: d, wing: Metrics.wing) }
        }
    }
}

struct RightWing: View {
    let sessions: [AgentSession]

    var body: some View {
        if let c = RowText.wingCount(sessions) {
            HStack(spacing: 5) {
                StateDot(phase: c.phase, diameter: 6, ring: c.pulses)
                Text("\(c.count)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(c.phase.tint)
            }
        }
    }
}

// MARK: - Header and peek

struct HeaderBar: View {
    let ui: IslandUI
    let sessions: [AgentSession]
    /// Running subagents across all sessions.
    var agents = 0

    var body: some View {
        HStack(spacing: 0) {
            Text(RowText.headerLeft(sessionCount: sessions.count, agents: agents))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            Spacer(minLength: ui.notch.width + 16)
            HStack(spacing: 8) {
                if let right = RowText.headerRight(sessions) {
                    GradientWord(text: right.text, phase: right.phase)
                }
                SettingsGear(hot: ui.hovered == .settings)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 18)
        .frame(height: ui.notch.height)
        .contentShape(Rectangle())
    }
}

/// The gear at the trailing edge of the open header. It is a click target like a row: the
/// controller pops up the Bellhop menu under it, and clicking it never closes the island.
struct SettingsGear: View {
    let hot: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Image(systemName: "gearshape")
            .font(.system(size: 13))
            .foregroundStyle(.white.opacity(hot ? 0.9 : (contrast == .increased ? 0.75 : 0.55)))
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
            .animation(Motion.rowHover, value: hot)
            .accessibilityLabel("Settings")
            .islandTarget(.settings)  // registered at the full 28 pt, before the padding below
            .padding(.trailing, -6)  // the glyph, not the hit target, sits on the header's margin
    }
}

/// The peek: the state word beside the camera, then the one row. No child line, no right column.
struct PeekView: View {
    let session: AgentSession
    let sessions: [AgentSession]
    let ui: IslandUI

    var body: some View {
        let s = session
        let count = (s.phase == .attention || s.phase == .error) ? PeekPolicy.attentionCount(sessions) : 1
        let band = RowText.peekBand(s, count: count)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                GradientWord(text: band.text, phase: band.phase)
                Spacer(minLength: ui.notch.width + 16)
                if count <= 1 { Elapsed(since: s.phaseSince) }
            }
            .padding(.horizontal, 20)
            .frame(height: ui.notch.height)
            SessionRow(session: s, ui: ui, labels: RowLabels(sessions), animateIn: false, inPeek: true)
                .padding(.horizontal, 10)
        }
        .background(Color.clear.islandTarget(.open))
        .overlay(alignment: .bottom) {
            PeekFuse(phase: s.phase, duration: PeekClock.duration(for: s.phase), paused: ui.hovering)
                .id(FuseKey(id: s.id, generation: ui.peekGeneration))
                .padding(.horizontal, 26)
                .padding(.bottom, 3)
        }
    }

    private struct FuseKey: Hashable {
        var id: String
        var generation: Int
    }
}

/// Small state text filled with the palette's two brightest stops. Only on 12 pt+ semibold text.
struct GradientWord: View {
    let text: String
    let phase: Phase

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(LinearGradient(colors: [phase.tint, phase.swatch.washStops[0]], startPoint: .leading, endPoint: .trailing))
            .lineLimit(1)
    }
}

// MARK: - Expanded

/// Titles and meta for a whole list, so "only when it varies" is judged across every row.
struct RowLabels {
    let titles: [String: String]
    let metas: [String: SessionLabels.Meta]
    let disambiguated: Set<String>

    init(_ sessions: [AgentSession]) {
        let resolvedTitles = SessionLabels.titles(sessions)
        titles = resolvedTitles
        metas = SessionLabels.meta(sessions)
        disambiguated = Set(sessions.filter { resolvedTitles[$0.id] != nil && resolvedTitles[$0.id] != $0.displayTitle }.map(\.id))
    }
}

struct ExpandedView: View {
    let sessions: [AgentSession]
    let history: [HistoryEntry]
    let ui: IslandUI
    var agents = 0
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        let content = Metrics.contentHeight(sessions, history, hooksInstalled: ui.hooksInstalled,
                                            historyExpanded: ui.historyExpanded, frozen: ui.frozen)
        let height = min(content, Metrics.maxList)
        VStack(spacing: 0) {
            HeaderBar(ui: ui, sessions: sessions, agents: agents)
            Group {
                if content > Metrics.maxList && !snapshot {
                    ScrollView(.vertical, showsIndicators: false) { list }
                } else {
                    list.frame(height: height, alignment: .top).clipped()
                }
            }
            .frame(height: height)
            .background(
                GeometryReader { g in
                    Color.clear.preference(key: ListRegionKey.self, value: g.frame(in: .named(IslandSpace.name)))
                }
            )
            Color.clear.frame(height: Metrics.footer)
        }
    }

    var list: some View {
        let groups = Metrics.groups(sessions, frozen: ui.frozen)
        let labels = RowLabels(sessions)
        let recent = Metrics.historyRows(history, expanded: ui.historyExpanded)
        var next = 0
        let starts: [Int] = groups.map { g in defer { next += g.sessions.count }; return next }
        return VStack(spacing: Metrics.sectionGap) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { gi, g in
                VStack(spacing: 0) {
                    SectionHeader(title: g.title, count: g.sessions.count)
                    ForEach(Array(g.sessions.enumerated()), id: \.element.id) { i, s in
                        SessionRow(session: s, ui: ui, labels: labels, order: starts[gi] + i)
                    }
                }
            }
            if sessions.isEmpty {
                EmptyLine(ui: ui)
            }
            if !recent.rows.isEmpty {
                VStack(spacing: 0) {
                    SectionHeader(title: "Recent", count: recent.rows.count)
                    ForEach(Array(recent.rows.enumerated()), id: \.element.id) { i, h in
                        HistoryRow(entry: h, entries: recent.rows, ui: ui, order: next + i, separator: i > 0)
                    }
                    if recent.more {
                        ShowMoreRow(ui: ui, order: next + recent.rows.count)
                    }
                }
            }
        }
        .animation(Motion.reorder, value: groups.flatMap { $0.sessions.map(\.id) })
        .padding(.horizontal, 10)
        .padding(.top, Metrics.listPadTop)
        .padding(.bottom, Metrics.listPadBottom)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

struct SectionHeader: View {
    let title: String
    let count: Int
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.42))
            Text("\(count)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(contrast == .increased ? 0.55 : 0.25))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .frame(height: Metrics.sectionHeader, alignment: .center)
    }
}

/// "Nothing running…", plus an install prompt when hooks are missing.
struct EmptyLine: View {
    let ui: IslandUI

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text("Nothing running. Start ").font(.system(size: 12))
                Text("claude").font(Theme.mono(11.5))
                Text(" in a terminal and it appears here.").font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white.opacity(0.6))
            .padding(.horizontal, 10)
            .frame(height: Metrics.noticeRow)
            if !ui.hooksInstalled {
                HStack(spacing: 0) {
                    Text("hooks: not installed · ")
                        .foregroundStyle(.white.opacity(0.38))
                    Text("Install")
                        .foregroundStyle(Theme.mint)
                        .underline(ui.hovered == .installHooks)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .islandTarget(.installHooks)
                    Spacer()
                }
                .font(Theme.mono(10.5))
                .padding(.leading, 4)
                .padding(.trailing, 10)
                .frame(height: Metrics.hooksRow)
            }
        }
        .modifier(Stagger(index: 0))
    }
}

// MARK: - Rows

/// Rows fade in `Motion.rowStagger` apart, rows past the sixth with the sixth. ImageRenderer never runs onAppear, so snapshots skip it.
struct Stagger: ViewModifier {
    let index: Int
    @Environment(\.bellhopSnapshot) private var snapshot
    @State private var shown = false

    func body(content: Content) -> some View {
        let on = shown || snapshot || index < 0
        content
            .opacity(on ? 1 : 0)
            .onAppear {
                guard !snapshot, index >= 0, !shown else { return }
                withAnimation(.easeOut(duration: Motion.rowFade).delay(Motion.staggerDelay(row: index))) { shown = true }
            }
    }
}

struct Hairline: View {
    var leading: CGFloat
    var trailing: CGFloat = 10

    var body: some View {
        Rectangle().fill(.white.opacity(0.06)).frame(height: 0.5)
            .padding(.leading, leading).padding(.trailing, trailing)
    }
}

struct SessionRow: View {
    let session: AgentSession
    let ui: IslandUI
    let labels: RowLabels
    var order = 0
    var animateIn = true
    var inPeek = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let s = session
        let hot = ui.hovered == .jump(s.id)
        let a = s.phase == .attention ? s.attention : nil
        let rowHeight = Metrics.rowHeight(s, peek: inPeek, frozen: ui.frozen)
        let thirdLine = a?.hasAction == true || (!inPeek && Metrics.hasChildren(s))
        let compact = thirdLine && rowHeight < Metrics.rowHeight(s, peek: inPeek)
        let meta = RowText.liveMeta(labels.metas[s.id])
        let metaOpacity = RowText.metaOpacity(hot: hot, increasedContrast: contrast == .increased)
        HStack(alignment: .top, spacing: 12) {
            TaskMark(phase: s.phase, emoji: s.emoji, agent: s.agent, env: s.env)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(labels.titles[s.id] ?? "New session")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(s.displayTitle == nil ? 0.6 : 0.95))
                        .lineLimit(1)
                        .truncationMode(labels.disambiguated.contains(s.id) ? .middle : .tail)
                        .layoutPriority(2)
                    // Identity leads; harness and model yield before the title.
                    Text(RowText.harnessText(s))
                        .font(Theme.mono(10.5))
                        .foregroundStyle(.white.opacity(contrast == .increased ? 0.55 : 0.45))
                        .lineLimit(1)
                        .layoutPriority(1)
                    if !meta.isEmpty {
                        Text(meta)
                            .font(Theme.mono(10.5))
                            .foregroundStyle(.white.opacity(metaOpacity))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 16)
                ActivityLine(activity: RowText.activity(s), tint: s.phase.tint)
                    .frame(height: 16).padding(.top, compact ? 1 : 4)
                if let a, a.hasAction {
                    ActionLine(attention: a).frame(height: 16).padding(.top, compact ? 1 : 6)
                } else if !inPeek, Metrics.hasChildren(s) {
                    ChildLine(session: s).frame(height: 16).padding(.top, compact ? 1 : 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            if !inPeek {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(s.pillLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(s.phase.tint)
                        .lineLimit(1)
                        .frame(height: 16)
                    ZStack(alignment: .trailing) {
                        Elapsed(since: s.phaseSince).opacity(hot ? 0 : 1)
                        Text("Jump ↗")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.6))
                            .opacity(hot ? 1 : 0)
                    }
                    .frame(height: 16)
                }
                .frame(width: 64, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compact ? 4 : 11)
        .frame(height: rowHeight)
        .background {
            RowWash(phase: s.phase, hot: hot, shimmers: s.phase == .working, rowHeight: rowHeight)
                .padding(.vertical, 1.5)
        }
        .animation(Motion.rowHover, value: hot)
        .islandTarget(.jump(s.id))
        .modifier(Stagger(index: animateIn ? order : -1000))
    }
}

/// Line two of a live row.
struct ActivityLine: View {
    let activity: RowText.Activity
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            if let verb = activity.verb {
                Text(verb).font(.system(size: 12)).foregroundStyle(tint).lineLimit(1).fixedSize()
            }
            if !activity.text.isEmpty {
                Text(activity.text)
                    .font(activity.mono ? Theme.mono(11) : .system(size: 12))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(activity.mono ? .middle : .tail)
            }
            Spacer(minLength: 0)
        }
    }

    private var color: Color {
        switch activity.style {
        case .normal: .white.opacity(0.6)
        case .strong: .white.opacity(0.95)
        case .dim: .white.opacity(0.4)
        case .error: Theme.red.opacity(0.85)
        }
    }
}

/// Subagents and background shells: one line, at most three items, then "+n".
struct ChildLine: View {
    let session: AgentSession

    var body: some View {
        let kids = RowText.children(session)
        HStack(spacing: 14) {
            ForEach(kids.items) { item in
                ChildItemView(item: item)
                    .transition(.opacity)
            }
            if kids.overflow > 0 {
                Text("+\(kids.overflow)").font(.system(size: 11)).foregroundStyle(.white.opacity(0.38)).fixedSize()
            }
            Spacer(minLength: 0)
        }
        .animation(.easeOut(duration: Motion.subagentFade), value: kids.items.map(\.id))
    }
}

struct ChildItemView: View {
    let item: RowText.ChildItem

    var body: some View {
        let agent = item.kind == .agent
        HStack(spacing: 5) {
            Image(systemName: agent ? "arrow.triangle.branch" : "apple.terminal")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(agent ? Theme.sky.opacity(0.8) : .white.opacity(0.45))
            Text(item.label)
                .font(agent ? .system(size: 11) : Theme.mono(10.5))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .truncationMode(agent ? .tail : .middle)
            Elapsed(since: item.since, size: 10, opacity: 0.3).fixedSize()
        }
        .layoutPriority(agent ? 1 : 0)
    }
}

/// The third line of a needs-you row: option hints, or the command or plan in mono.
struct ActionLine: View {
    let attention: Attention

    var body: some View {
        if attention.kind == .question {
            OptionHints(options: attention.options)
        } else if let d = attention.detail, !d.isEmpty {
            Text(d)
                .font(attention.kind == .permission ? Theme.mono(10.5) : .system(size: 12))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Read-only answer labels; number keys belong to live-row navigation.
struct OptionHints: View {
    let options: [String]

    var body: some View {
        Text(RowText.optionHintsText(options))
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.75))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry
    /// Every row listed, for the "only when it varies" meta.
    let entries: [HistoryEntry]
    let ui: IslandUI
    var order = 0
    var separator = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let hot = ui.hovered == .resume(entry.id)
        let meta = RowText.historyMeta(entry, in: entries, relative: Self.relative(entry.lastActive))
        HStack(spacing: 12) {
            Text(entry.emoji)
                .font(.system(size: 15))
                .grayscale(hot ? 0 : 1)
                .opacity(hot ? 1 : 0.7)
                .frame(width: Metrics.markColumn)
            Text(entry.title)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            ZStack(alignment: .trailing) {
                Text(meta)
                    .font(Theme.mono(10.5))
                    .foregroundStyle(.white.opacity(contrast == .increased ? 0.55 : 0.38))
                    .opacity(hot ? 0 : 1)
                Text("Resume").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7)).opacity(hot ? 1 : 0)
            }
            .lineLimit(1)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.historyRow)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.white.opacity(hot ? 0.07 : 0))
        )
        .overlay(alignment: .top) { if separator { Hairline(leading: Metrics.textInset) } }
        .animation(Motion.rowHover, value: hot)
        .islandTarget(.resume(entry.id))
        .modifier(Stagger(index: order))
    }

    private static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE"
        return f
    }()
    private static let monthDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    /// "12m ago", "3h ago", "yesterday", "Mon", then "Nov 30".
    static func relative(_ d: Date, now: Date = Date()) -> String {
        let secs = max(0, now.timeIntervalSince(d))
        if secs < 60 { return "just now" }
        if secs < 3600 { return "\(Int(secs / 60))m ago" }
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) || secs < 12 * 3600 { return "\(Int(secs / 3600))h ago" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day ?? 0
        if days == 1 { return "yesterday" }
        if days < 7 { return weekday.string(from: d) }
        return monthDay.string(from: d)
    }
}

/// The last Recent row: expands the section in place.
struct ShowMoreRow: View {
    let ui: IslandUI
    var order = 0

    var body: some View {
        let hot = ui.hovered == .showMore
        HStack {
            Text("Show more")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(hot ? 0.8 : 0.5))
                .padding(.leading, Metrics.textInset - 10)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.historyRow)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.white.opacity(hot ? 0.07 : 0))
        )
        .overlay(alignment: .top) { Hairline(leading: Metrics.textInset) }
        .animation(Motion.rowHover, value: hot)
        .islandTarget(.showMore)
        .modifier(Stagger(index: order))
    }
}

struct Elapsed: View {
    let since: Date
    var size: CGFloat = 10.5
    var opacity: Double = 0.38
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tl in
            Text(Self.format(tl.date.timeIntervalSince(since)))
                .font(Theme.mono(size))
                .foregroundStyle(.white.opacity(contrast == .increased ? max(opacity, 0.55) : opacity))
                .monospacedDigit()
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h\(String(format: "%02d", (s % 3600) / 60))"
    }
}

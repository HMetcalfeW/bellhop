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
    var notch = CGSize(width: 200, height: 32)
    var hasNotch = true
    var hooksInstalled = true

    /// Hit-testing inputs. Not observed: they change on every layout pass.
    @ObservationIgnored var targets: [TargetFrame] = []
    @ObservationIgnored var listRegion: CGRect?
    @ObservationIgnored var onFrame: ((CGSize, IslandMode) -> Void)?
}

private struct SnapshotKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Set by Snapshot: ImageRenderer can't draw ScrollView or run onAppear.
    var bellhopSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

extension Attention {
    /// Whether the row carries a third, 22pt action line (option chips or the command).
    var hasAction: Bool { kind == .question ? !options.isEmpty : !(detail ?? "").isEmpty }
}

struct SessionGroup: Identifiable {
    let title: String
    let sessions: [AgentSession]
    var id: String { title }
}

/// Sizes live in one place so the view and the mouse hit-testing always agree.
enum Metrics {
    static let wing: CGFloat = 68
    static let expandedWidth: CGFloat = 580
    static let peekWidth: CGFloat = 540
    static let footer: CGFloat = 34
    static let maxList: CGFloat = 490

    static let rowBase: CGFloat = 58
    static let rowAttention: CGFloat = 88
    static let sectionHeader: CGFloat = 22
    static let sectionGap: CGFloat = 6
    static let historyRow: CGFloat = 34
    static let noticeRow: CGFloat = 32
    static let hooksRow: CGFloat = 28
    static let listPadTop: CGFloat = 4
    static let listPadBottom: CGFloat = 6
    static let historyLimit = 8

    static let shadowSide: CGFloat = 40
    static let shadowBelow: CGFloat = 56

    static func mode(_ ui: IslandUI, _ sessions: [AgentSession]) -> IslandMode {
        if ui.mode == .peek, !sessions.contains(where: { $0.id == ui.peekID }) { return .collapsed }
        return ui.mode
    }

    static func ear(_ m: IslandMode) -> CGFloat { m == .collapsed ? 6 : 14 }
    static func bottomRadius(_ m: IslandMode) -> CGFloat { m == .collapsed ? 12 : 28 }

    static func rowHeight(_ s: AgentSession) -> CGFloat {
        guard s.phase == .attention, let a = s.attention, a.hasAction else { return rowBase }
        return rowAttention
    }

    static func groups(_ ss: [AgentSession]) -> [SessionGroup] {
        [
            SessionGroup(title: "NEEDS YOU", sessions: ss.filter { $0.phase == .attention || $0.phase == .error }),
            SessionGroup(title: "YOUR TURN", sessions: ss.filter { $0.phase == .yourTurn || $0.phase == .idle }),
            SessionGroup(title: "RUNNING", sessions: ss.filter { $0.phase == .working }),
        ].filter { !$0.sessions.isEmpty }
    }

    static func historyShown(_ h: HistoryStore, _ ss: [AgentSession]) -> [HistoryEntry] {
        let live = Set(ss.map(\.id))
        return Array(h.entries.lazy.filter { !live.contains($0.id) }.prefix(historyLimit))
    }

    /// Full height of the scrolling content: every header, row and gap.
    static func contentHeight(_ ss: [AgentSession], _ hist: [HistoryEntry], hooksInstalled: Bool) -> CGFloat {
        var blocks: [CGFloat] = groups(ss).map { g in sectionHeader + g.sessions.map(rowHeight).reduce(0, +) }
        if ss.isEmpty { blocks.append(noticeRow + (hooksInstalled ? 0 : hooksRow)) }
        if !hist.isEmpty { blocks.append(sectionHeader + CGFloat(hist.count) * historyRow) }
        return listPadTop + blocks.reduce(0, +) + CGFloat(max(blocks.count - 1, 0)) * sectionGap + listPadBottom
    }

    static func listHeight(_ ss: [AgentSession], _ hist: [HistoryEntry], hooksInstalled: Bool) -> CGFloat {
        min(contentHeight(ss, hist, hooksInstalled: hooksInstalled), maxList)
    }

    static func bodySize(_ m: IslandMode, _ ui: IslandUI, _ ss: [AgentSession], _ hist: [HistoryEntry]) -> CGSize {
        let n = ui.notch
        switch m {
        case .collapsed:
            let grow: CGFloat = ui.hovering ? 10 : 0
            if ss.isEmpty { return CGSize(width: n.width + grow, height: n.height) }
            return CGSize(width: n.width + 2 * wing + grow, height: n.height)
        case .peek:
            let row = ss.first { $0.id == ui.peekID }.map(rowHeight) ?? rowBase
            return CGSize(width: peekWidth, height: n.height + row + 10)
        case .expanded:
            let list = listHeight(ss, hist, hooksInstalled: ui.hooksInstalled)
            return CGSize(width: expandedWidth, height: n.height + list + footer)
        }
    }

    static func frameSize(_ m: IslandMode, _ ui: IslandUI, _ ss: [AgentSession], _ hist: [HistoryEntry]) -> CGSize {
        let b = bodySize(m, ui, ss, hist)
        return CGSize(width: b.width + 2 * ear(m), height: b.height)
    }

    /// The panel: exactly the island when collapsed, otherwise with room for the shadow.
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

    var body: some View {
        let sessions = store.ordered
        let hist = Metrics.historyShown(history, sessions)
        let mode = Metrics.mode(ui, sessions)
        let size = Metrics.bodySize(mode, ui, sessions, hist)
        let frame = Metrics.frameSize(mode, ui, sessions, hist)
        let ear = Metrics.ear(mode)
        let shape = NotchShape(ear: ear, bottomRadius: Metrics.bottomRadius(mode))
        let spring = Animation.spring(response: 0.42, dampingFraction: 0.84)

        content(mode, sessions, hist)
            .frame(width: size.width, height: size.height, alignment: .top)
            .padding(.horizontal, ear)
            .background(shape.fill(Color.black))
            .clipShape(shape)
            .shadow(color: .black.opacity(mode == .collapsed ? 0 : 0.55), radius: 22, y: 10)
            .animation(spring, value: mode)
            .animation(spring, value: size)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(TargetFramesKey.self) { ui.targets = $0 }
            .onPreferenceChange(ListRegionKey.self) { ui.listRegion = $0 }
            .onChange(of: IslandReport(size: frame, mode: mode), initial: true) {
                ui.onFrame?(frame, mode)
            }
    }

    @ViewBuilder
    func content(_ mode: IslandMode, _ sessions: [AgentSession], _ hist: [HistoryEntry]) -> some View {
        switch mode {
        case .collapsed:
            CollapsedView(sessions: sessions, ui: ui)
                .transition(.opacity.animation(.easeOut(duration: 0.15)))
        case .peek:
            VStack(spacing: 0) {
                HeaderBar(ui: ui, sessions: sessions, compact: true)
                    .islandTarget(.toggle)
                if let s = sessions.first(where: { $0.id == ui.peekID }) {
                    SessionRow(session: s, ui: ui, order: 0, animateIn: false)
                        .padding(.horizontal, 10)
                }
            }
            .transition(.reveal)
        case .expanded:
            ExpandedView(sessions: sessions, history: hist, ui: ui)
                .transition(.reveal)
        }
    }
}

extension AnyTransition {
    static var reveal: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: -6)).animation(.easeOut(duration: 0.24).delay(0.07)),
            removal: .opacity.animation(.easeIn(duration: 0.1))
        )
    }
}

// MARK: - Collapsed

struct CollapsedView: View {
    let sessions: [AgentSession]
    let ui: IslandUI

    var body: some View {
        HStack(spacing: 0) {
            if !sessions.isEmpty {
                HStack(spacing: 3) {
                    ForEach(sessions.prefix(5)) { s in
                        TextureSwatch(swatch: s.phase.swatch, animated: s.phase.isLive, corner: 3)
                            .frame(width: 7, height: 18)
                    }
                }
                .padding(.leading, 12)
                Spacer(minLength: 0)
                RightWing(sessions: sessions)
                    .padding(.trailing, 12)
            } else {
                Color.clear
            }
        }
        .frame(height: ui.notch.height)
    }
}

struct RightWing: View {
    let sessions: [AgentSession]

    var body: some View {
        let attention = sessions.filter { $0.phase == .attention }.count
        let errors = sessions.filter { $0.phase == .error }.count
        let done = sessions.filter { $0.phase == .yourTurn }.count
        let working = sessions.filter { $0.phase == .working }.count

        HStack(spacing: 5) {
            if attention > 0 {
                PulseDot(color: Theme.orange)
                count(attention, Theme.orange)
            } else if errors > 0 {
                Circle().fill(Theme.coral).frame(width: 7, height: 7)
                count(errors, Theme.coral)
            } else if done > 0 {
                Circle().fill(Theme.cream).frame(width: 7, height: 7)
                count(done, Theme.cream)
            } else if working > 0 {
                TextureSwatch(swatch: Theme.indigoHour, animated: true, corner: 4.5)
                    .frame(width: 9, height: 9)
                count(working, Theme.lavender)
            } else {
                Circle().fill(Theme.sand).frame(width: 7, height: 7)
                count(sessions.count, Theme.sand)
            }
        }
    }

    func count(_ n: Int, _ tint: Color) -> some View {
        Text(String(format: "%02d", n))
            .font(Theme.mono(10.5, .medium))
            .monospacedDigit()
            .foregroundStyle(tint)
    }
}

/// An orange dot with a ring that swells and fades, about 1.6s per cycle.
struct PulseDot: View {
    var color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24)) { tl in
            let p = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            ZStack {
                Circle()
                    .strokeBorder(color.opacity(0.6 * (1 - p)), lineWidth: 1)
                    .frame(width: 7 + 9 * p, height: 7 + 9 * p)
                Circle().fill(color).frame(width: 7, height: 7)
            }
        }
        .frame(width: 16, height: 16)
    }
}

// MARK: - Expanded

struct HeaderBar: View {
    let ui: IslandUI
    let sessions: [AgentSession]
    var compact = false

    var body: some View {
        let need = sessions.filter { $0.phase == .attention }.count
        HStack(spacing: 0) {
            Text("BELLHOP")
                .font(Theme.mono(10.5, .semibold))
                .tracking(2.2)
                .foregroundStyle(.white.opacity(0.5))
            Spacer(minLength: ui.notch.width + 16)
            HStack(spacing: 8) {
                if need > 0 && !compact {
                    Pill(text: "\(need) need\(need == 1 ? "s" : "") you", tint: Theme.orange)
                }
                HStack(spacing: 0) {
                    Text(String(format: "%02d", sessions.count)).foregroundStyle(.white.opacity(0.95))
                    Text(sessions.count == 1 ? " agent" : " agents").foregroundStyle(.white.opacity(0.38))
                }
                .font(Theme.mono(10.5))
                .monospacedDigit()
            }
        }
        .padding(.horizontal, 18)
        .frame(height: ui.notch.height)
        .contentShape(Rectangle())
    }
}

struct ExpandedView: View {
    let sessions: [AgentSession]
    let history: [HistoryEntry]
    let ui: IslandUI
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        let content = Metrics.contentHeight(sessions, history, hooksInstalled: ui.hooksInstalled)
        let height = min(content, Metrics.maxList)
        VStack(spacing: 0) {
            HeaderBar(ui: ui, sessions: sessions)
                .islandTarget(.toggle)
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
            LegendFooter()
                .frame(height: Metrics.footer)
        }
    }

    var list: some View {
        let groups = Metrics.groups(sessions)
        var next = 0
        let starts: [Int] = groups.map { g in defer { next += g.sessions.count }; return next }
        return VStack(spacing: Metrics.sectionGap) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { gi, g in
                VStack(spacing: 0) {
                    SectionHeader(title: g.title, count: g.sessions.count)
                    ForEach(Array(g.sessions.enumerated()), id: \.element.id) { i, s in
                        SessionRow(session: s, ui: ui, order: starts[gi] + i, separator: i > 0)
                    }
                }
            }
            if sessions.isEmpty {
                EmptyLine(ui: ui)
            }
            if !history.isEmpty {
                VStack(spacing: 0) {
                    SectionHeader(title: "HISTORY", count: history.count)
                    ForEach(Array(history.enumerated()), id: \.element.id) { i, h in
                        HistoryRow(entry: h, ui: ui, order: next + i, separator: i > 0)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, Metrics.listPadTop)
        .padding(.bottom, Metrics.listPadBottom)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

struct SectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack {
            Text(title)
                .font(Theme.mono(9.5, .medium))
                .tracking(2)
                .foregroundStyle(.white.opacity(0.5))
            Spacer()
            Text(String(format: "%02d", count))
                .font(Theme.mono(10.5))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.28))
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.sectionHeader)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.07)).frame(height: 0.5)
        }
    }
}

struct LegendFooter: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach([Phase.working, .attention, .yourTurn, .idle], id: \.self) { p in
                HStack(spacing: 5) {
                    TextureSwatch(swatch: p.swatch, corner: 2.5).frame(width: 9, height: 9)
                    Text(p.legend).font(Theme.mono(9.5)).foregroundStyle(.white.opacity(0.38))
                }
            }
            Spacer(minLength: 8)
            Text("click to jump or resume")
                .font(Theme.mono(9.5))
                .foregroundStyle(.white.opacity(0.28))
        }
        .padding(.horizontal, 20)
    }
}

/// "No agents on duty", plus an install prompt when hooks are missing.
struct EmptyLine: View {
    let ui: IslandUI
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextureSwatch(swatch: Theme.cedarSmoke, corner: 3)
                    .frame(width: 20, height: 12)
                Text("No agents on duty")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: Metrics.noticeRow)
            if !ui.hooksInstalled {
                HStack(spacing: 0) {
                    Text("hooks: not installed · ")
                        .foregroundStyle(.white.opacity(0.38))
                    Text("Install")
                        .foregroundStyle(Theme.cream)
                        .underline(ui.hovered == .installHooks)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .islandTarget(.installHooks)
                    Spacer()
                }
                .font(Theme.mono(10.5))
                .padding(.leading, 42)
                .padding(.trailing, 10)
                .frame(height: Metrics.hooksRow)
            }
        }
        .modifier(Stagger(index: 0))
    }
}

// MARK: - Rows

/// Rows slide up 5pt and fade in, 35ms apart. ImageRenderer never runs onAppear, so snapshots skip it.
struct Stagger: ViewModifier {
    let index: Int
    @Environment(\.bellhopSnapshot) private var snapshot
    @State private var shown = false

    func body(content: Content) -> some View {
        let on = shown || snapshot || index < 0
        content
            .opacity(on ? 1 : 0)
            .offset(y: on ? 0 : 5)
            .onAppear {
                guard !snapshot, index >= 0, !shown else { return }
                withAnimation(.easeOut(duration: 0.22).delay(0.06 + 0.035 * Double(min(index, 14)))) { shown = true }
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
    var order = 0
    var separator = false
    var animateIn = true

    var body: some View {
        let s = session
        let hot = ui.hovered == .jump(s.id)
        let a = s.phase == .attention ? s.attention : nil
        HStack(alignment: .top, spacing: 12) {
            TextureSwatch(swatch: s.phase.swatch, animated: s.phase.isLive, corner: 4)
                .frame(width: 20)
                .frame(maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(s.project)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                    if let b = s.branch {
                        Text(b)
                            .font(Theme.mono(10.5))
                            .foregroundStyle(.white.opacity(0.38))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 16)
                Detail(session: s).frame(height: 16).padding(.top, 4)
                if let a, a.hasAction {
                    ActionLine(attention: a).frame(height: 22).padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            VStack(alignment: .trailing, spacing: 4) {
                Text(s.pillLabel)
                    .font(Theme.mono(10.5, .medium))
                    .foregroundStyle(s.phase.tint)
                    .lineLimit(1)
                    .frame(height: 16)
                ZStack(alignment: .trailing) {
                    Elapsed(since: s.phaseSince).opacity(hot ? 0 : 1)
                    Text("jump →")
                        .font(Theme.mono(10.5))
                        .foregroundStyle(.white.opacity(0.6))
                        .opacity(hot ? 1 : 0)
                }
                .frame(height: 16)
            }
            .frame(width: 72, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 11)
        .frame(height: Metrics.rowHeight(s))
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(hot ? 0.055 : 0))
        )
        .overlay(alignment: .top) { if separator { Hairline(leading: 42) } }
        .animation(.easeOut(duration: 0.15), value: hot)
        .islandTarget(.jump(s.id))
        .modifier(Stagger(index: animateIn ? order : -1000))
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry
    let ui: IslandUI
    var order = 0
    var separator = false

    var body: some View {
        let hot = ui.hovered == .resume(entry.id)
        HStack(spacing: 12) {
            TextureSwatch(swatch: Theme.cedarSmoke, corner: 3)
                .frame(width: 8, height: 16)
                .frame(width: 20)
            Text(entry.title)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            ZStack(alignment: .trailing) {
                Text("\(entry.project) · \(Self.relative(entry.lastActive))").opacity(hot ? 0 : 1)
                Text("\(entry.project) · resume →").foregroundStyle(.white.opacity(0.7)).opacity(hot ? 1 : 0)
            }
            .font(Theme.mono(10.5))
            .foregroundStyle(.white.opacity(0.38))
            .lineLimit(1)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: Metrics.historyRow)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(hot ? 0.055 : 0))
        )
        .overlay(alignment: .top) { if separator { Hairline(leading: 42) } }
        .animation(.easeOut(duration: 0.15), value: hot)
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

/// Line two of a live row.
struct Detail: View {
    let session: AgentSession

    var body: some View {
        let s = session
        switch s.phase {
        case .attention:
            let a = s.attention ?? Attention(kind: .input, title: "Waiting for you")
            line(a.kind == .question ? (a.detail ?? a.title) : a.title, color: .white.opacity(0.95))
        case .working:
            if let t = s.tool {
                HStack(spacing: 7) {
                    Text(AgentSession.toolLabel(t.name)).font(Theme.mono(10.5, .medium)).foregroundStyle(Theme.lavender)
                    Text(t.summary).font(Theme.mono(10.5)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            } else {
                line(s.lastPrompt.map { "“\($0)”" } ?? "Thinking…")
            }
        case .yourTurn:
            line(s.lastMessage ?? "Finished. Your turn.")
        case .idle:
            line(s.title ?? "Ready for a prompt")
        case .error:
            line(s.lastMessage ?? "The turn failed", color: Theme.coral.opacity(0.85))
        }
    }

    func line(_ text: String, color: Color = .white.opacity(0.6)) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(color)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The 22pt action line of an attention row: option chips, or the command in mono.
struct ActionLine: View {
    let attention: Attention

    var body: some View {
        if attention.kind == .question {
            OptionChips(options: attention.options)
        } else if let d = attention.detail, !d.isEmpty {
            Text(d)
                .font(attention.kind == .permission ? Theme.mono(10.5) : .system(size: 12))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 22)
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}

struct OptionChips: View {
    let options: [String]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                HStack(spacing: 5) {
                    Text("\(i + 1)").foregroundStyle(.white.opacity(0.38))
                    Text(o).foregroundStyle(.white.opacity(0.95)).lineLimit(1)
                }
                .font(Theme.mono(10.5))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
                .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
    }
}

/// Neutral hairline outline with tinted mono text. Never a filled pill.
struct Pill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(Theme.mono(9.5, .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
            .fixedSize()
    }
}

struct Elapsed: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tl in
            Text(Self.format(tl.date.timeIntervalSince(since)))
                .font(Theme.mono(10.5))
                .foregroundStyle(.white.opacity(0.38))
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

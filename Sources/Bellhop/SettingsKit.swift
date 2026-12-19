import SwiftUI

// The settings kit: the grid, the grouped rows and the small controls every settings page is built
// from. It draws and nothing else; the pages (SettingsView.swift, ClipEditorView.swift) decide
// what goes in a row and what a tap does.
//
// A group is a run of rows on `fillRaised`, inset from the island's sides, with rounded ends.
// Each row draws its own slice of it: the group's fill (rounded only at the group's ends), its
// hover fill and its bottom hairline. That keeps a long list lazy, because no container has to
// know every row, and keeps every row height whole.

enum SettingsGrid {
    /// A group's distance from the island's side: fills and wells start here.
    static let inset: CGFloat = 10
    /// Inside a row: content starts at inset + pad = 20 and ends at 540.
    static let pad: CGFloat = 10
    static let mark: CGFloat = 16
    static let gap: CGFloat = 8
    /// The moment label's column on the main page: sounds start at 44 + 72 + 8 = 124.
    static let label: CGFloat = 72
    /// A group's corner radius, concentric with the island's 22 pt.
    static let radius: CGFloat = 12
    /// The text edge of a row that has no mark, measured from the island body's left edge.
    static let marginEdge: CGFloat = inset + pad
    /// The text edge of a row with a mark column.
    static let markEdge: CGFloat = marginEdge + mark + gap
    /// The text edge of a row that opens with a tile.
    static let tileEdge: CGFloat = marginEdge + 24 + 12
    /// The Back disc's hit target; the disc itself is 24.
    static let discTarget: CGFloat = 28
}

/// Where a row sits in its group: the group's fill is rounded at its first and last rows, and the
/// hairline is drawn under every row but the last.
enum RowPlace: Equatable {
    case only, first, middle, last

    init(_ index: Int, of count: Int) {
        switch (index == 0, index == count - 1) {
        case (true, true): self = .only
        case (true, false): self = .first
        case (false, true): self = .last
        case (false, false): self = .middle
        }
    }

    var roundsTop: Bool { self == .only || self == .first }
    var roundsBottom: Bool { self == .only || self == .last }
    var hasRule: Bool { !roundsBottom }
}

/// The text levels in a row: a highlighted row lifts tertiary to secondary (tertiary on the
/// highlight would fall under the contrast floor).
enum SettingsText {
    static func tertiary(hot: Bool) -> TextLevel { hot ? Theme.text2 : Theme.text3 }
}

// MARK: - Rows

/// One row of a group, 540 pt wide when its page puts a 10 pt inset around it. The whole row is a
/// target unless a control inside is one; that is the caller's `settingsTarget`.
struct SettingsRow<Content: View>: View {
    var height: CGFloat = SettingsMetrics.rowHeight
    var place: RowPlace = .only
    var hot = false
    /// The hairline starts here, measured from the island body's left edge. Nil: no hairline,
    /// whatever the place (a confirm line joins the row above it).
    var ruleFrom: CGFloat? = SettingsGrid.marginEdge
    /// False for content that runs edge to edge (the waveform).
    var padded = true
    @ViewBuilder let content: Content
    @Environment(\.islandGradientActive) private var gradientActive

    var body: some View {
        let top = place.roundsTop ? SettingsGrid.radius : 0
        let bottom = place.roundsBottom ? SettingsGrid.radius : 0
        let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                           bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
        HStack(spacing: 0) { content }
            .padding(.horizontal, padded ? SettingsGrid.pad : 0)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            .background {
                shape.fill(gradientActive ? Theme.islandGradientSettingsGroup : Theme.fillRaised)
                shape.fill(Theme.fillHover).opacity(hot ? 1 : 0)
            }
            .overlay(alignment: .bottom) {
                if place.hasRule, let from = ruleFrom {
                    Rectangle().fill(Theme.hairline).frame(height: 0.5)
                        .padding(.leading, max(0, from - SettingsGrid.inset))
                }
            }
            .animation(Motion.rowHover, value: hot)
    }
}

/// A group's header: on the row text edge (x 20), in a block under the group above.
struct SettingsGroupHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.text3)
            .lineLimit(1)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.sectionHeaderHeight,
                   maxHeight: SettingsMetrics.sectionHeaderHeight, alignment: .bottomLeading)
            .padding(.top, SettingsMetrics.sectionGap)
    }
}

/// A group's footer: on the row text edge (x 20), just under the group.
struct SettingsGroupFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text3)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Marks

/// A tile with a white glyph: the root's categories, and a fallback glyph in a group.
struct SettingsTile: View {
    let symbol: String
    var fill: Color = Theme.tileNeutral

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill)
            .overlay(Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.knob))
            .frame(width: 24, height: 24)
    }
}

/// The disclosure chevron.
struct SettingsChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.text3)
    }
}

/// A state dot. Always followed by words that say the same thing.
struct SettingsDot: View {
    let color: Color

    var body: some View { Circle().fill(color).frame(width: 6, height: 6) }
}

/// A switch with a graphite track when on and a white knob always.
struct SettingsSwitch: View {
    let on: Bool
    var dim = false

    var body: some View {
        Capsule()
            .fill(on ? AnyShapeStyle(Theme.fillSwitchOn) : AnyShapeStyle(Theme.fillControl))
            .frame(width: 32, height: 20)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(Theme.knob).frame(width: 16, height: 16).padding(2)
            }
            .compositingGroup()
            .opacity(dim ? 0.4 : 1)
            .animation(Motion.rowHover, value: on)
    }
}

/// The Back disc in the header band; its hit target is larger than the disc.
struct SettingsBackDisc: View {
    let hot: Bool

    var body: some View {
        ZStack {
            Circle().fill(Theme.fillRaised)
            HoverDisc(hot: hot)
            Image(systemName: "chevron.left")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(hot ? Theme.text1 : Theme.text2)
                .offset(x: -0.5)
        }
        .frame(width: 24, height: 24)
        .frame(width: SettingsGrid.discTarget, height: SettingsGrid.discTarget)
        .contentShape(Rectangle())
        .animation(Motion.rowHover, value: hot)
    }
}

/// A key on the hot key's row.
struct SettingsKeyCap: View {
    let key: String

    var body: some View {
        Text(key)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.text1)
            .padding(.horizontal, 4)
            .frame(minWidth: 22, minHeight: 22)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.fillControl))
            .accessibilityHidden(true)
    }
}

// MARK: - Menu and switch rows

/// A top-level menu row: tile, title, an optional dot and value, a chevron.
struct SettingsMenuRow: View {
    let symbol: String
    let tile: Color
    let title: String
    var value: String?
    var dot: Color?
    var hot = false
    var place: RowPlace = .only

    var body: some View {
        SettingsRow(height: SettingsMetrics.playRowHeight, place: place, hot: hot, ruleFrom: SettingsGrid.tileEdge) {
            SettingsTile(symbol: symbol, fill: tile).accessibilityHidden(true)
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1).padding(.leading, 12)
            Spacer(minLength: 12)
            if let dot { SettingsDot(color: dot).padding(.trailing, 6) }
            if let value { Text(value).font(.system(size: 13)).foregroundStyle(Theme.text2) }
            SettingsChevron().padding(.leading, 8)
        }
    }
}

/// A row with a label and a switch at the end. An `unavailable` row names why the switch cannot be used:
/// it is drawn dimmed and off, and VoiceOver reads it as one element that is neither a toggle nor an action.
struct SettingsSwitchRow: View {
    let title: String
    let on: Bool
    var dim = false
    var hot = false
    var height: CGFloat = SettingsMetrics.rowHeight
    var place: RowPlace = .only
    var unavailable: String?

    var body: some View {
        if let unavailable {
            SettingsRow(height: height, place: place) {
                Text(title).font(.system(size: 13)).foregroundStyle(Theme.text3)
                Spacer(minLength: 12)
                SettingsSwitch(on: false, dim: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(SettingsUnavailable.spoken(unavailable))
        } else {
            SettingsRow(height: height, place: place, hot: hot) {
                Text(title).font(.system(size: 13)).foregroundStyle(dim ? Theme.text3 : Theme.text1)
                Spacer(minLength: 12)
                SettingsSwitch(on: on, dim: dim)
            }
            .accessibilityLabel(title)
            .accessibilityValue(on ? "on" : "off")
            .accessibilityAddTraits(.isToggle)
        }
    }
}

enum SettingsUnavailable {
    /// What VoiceOver reads as the value of a dimmed entry.
    static func spoken(_ reason: String) -> String { "Unavailable. \(reason)" }
}

// MARK: - Buttons

/// A button inside a group, on `fillControl`.
struct SettingsGroupButton: View {
    let label: String
    var hot = false

    var body: some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.text1)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.fillControl))
            .background(HoverFill(hot: hot, radius: 6))
            .contentShape(Rectangle())
            .animation(Motion.rowHover, value: hot)
    }
}

/// The primary button's small form, for inside a group.
struct SettingsSmallPrimaryButton: View {
    let label: String
    var hot = false

    var body: some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.black)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hot ? AnyShapeStyle(Color.white) : AnyShapeStyle(Theme.text1)))
            .contentShape(Rectangle())
            .animation(Motion.rowHover, value: hot)
    }
}

/// The question a Hooks switch asks before it turns off, in a line under its row.
struct SettingsConfirmLine: View {
    let question: String
    let consequence: String
    var confirm = "Turn Off"
    var cancelHot = false
    var confirmHot = false

    var body: some View {
        SettingsRow(height: 48, place: .last) {
            VStack(alignment: .leading, spacing: 2) {
                Text(question).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                Text(consequence).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            .padding(.leading, SettingsGrid.tileEdge - SettingsGrid.marginEdge)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                SettingsGroupButton(label: "Cancel", hot: cancelHot)
                SettingsSmallPrimaryButton(label: confirm, hot: confirmHot)
            }
        }
    }
}

// MARK: - Segmented control

/// The track of a segmented control, spanning the group width (x 10 to 550). Its segments are
/// `SettingsSegment`s; each is its own target and is as tall as the track.
struct SettingsSegmentedTrack<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 2)
            .frame(height: SettingsMetrics.tabRowHeight)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fillRaised))
    }
}

/// One segment, inset in the track. Selected: `fillControl` and primary text.
/// Others: secondary text, and the highlight under the pointer.
struct SettingsSegment: View {
    let title: String
    let selected: Bool
    var hot = false

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Theme.text1 : Theme.text2)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                shape.fill(Theme.fillControl).opacity(selected ? 1 : 0)
                HoverFill(hot: hot && !selected, radius: 6)
            }
            .frame(height: SettingsMetrics.tabRowHeight)
            .contentShape(Rectangle())
            .animation(Motion.rowHover, value: selected)
    }
}

// MARK: - Scrolling list

/// A page's list that scrolls when it is taller than the page, to the island's bottom edge. It
/// publishes its visible region, so a row scrolled out of view cannot be clicked. Live it is a vertical
/// scroll view with a 16 pt foot inside it, and it scrolls the revealed row by the least distance that
/// shows it: to the top for the first key row and to the end for the last. ImageRenderer cannot draw a
/// ScrollView, so a snapshot gets a clipped stack drawn from its top, or from its end for the shot that
/// shows the rest.
struct SettingsScrollList<Row: Hashable, Content: View>: View {
    let keyRows: () -> [Row]
    var reveal: Row?
    var snapshotAtEnd = false
    @ViewBuilder let content: Content
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Anchor: Hashable { case top, end }

    var body: some View {
        list
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()
            .background(
                GeometryReader { g in
                    Color.clear.preference(key: ListRegionKey.self, value: g.frame(in: .named(IslandSpace.name)))
                }
            )
    }

    @ViewBuilder
    private var list: some View {
        if snapshot {
            GeometryReader { g in
                VStack(spacing: 0) { content }
                    .padding(.bottom, SettingsMetrics.pageFoot)
                    .frame(width: g.size.width, height: g.size.height, alignment: snapshotAtEnd ? .bottom : .top)
            }
            .clipped()
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id(Anchor.top)
                        content
                        Color.clear.frame(height: 0).id(Anchor.end)
                    }
                    .padding(.bottom, SettingsMetrics.pageFoot)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: reveal) { _, row in
                    guard let row else { return }
                    scroll(to: row, with: proxy)
                }
            }
        }
    }

    private func scroll(to row: Row, with proxy: ScrollViewProxy) {
        let rows = keyRows()
        let move = {
            if row == rows.first {
                proxy.scrollTo(Anchor.top, anchor: .top)
            } else if row == rows.last {
                proxy.scrollTo(Anchor.end, anchor: .bottom)
            } else {
                proxy.scrollTo(row)
            }
        }
        if reduceMotion { move() } else { withAnimation(Motion.rowHover, move) }
    }
}

// MARK: - Kit sheet

/// Every piece of the kit once, for the `settings-kit` snapshot: a tile of each colour, the
/// switch on, off and dimmed, the key caps, and the confirm line under the row it belongs to.
struct SettingsKitSheet: View {
    static let width: CGFloat = Metrics.expandedWidth
    static let margin: CGFloat = 16

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 0) {
                SettingsMenuRow(symbol: "speaker.wave.2.fill", tile: Theme.tileSounds, title: "Sounds",
                                value: "On", place: .first)
                SettingsMenuRow(symbol: "link", tile: Theme.tileHooks, title: "Hooks", value: "Claude Code, Codex",
                                place: .middle)
                SettingsMenuRow(symbol: "gearshape.fill", tile: Theme.tileNeutral, title: "General", place: .middle)
                SettingsMenuRow(symbol: "info", tile: Theme.tileNeutral, title: "About", value: "0.1.0", place: .last)
            }
            VStack(spacing: 0) {
                SettingsSwitchRow(title: "On", on: true, place: .first)
                SettingsSwitchRow(title: "Off", on: false, place: .middle)
                SettingsSwitchRow(title: "Dimmed", on: true, dim: true, place: .last)
            }
            VStack(spacing: 0) {
                SettingsRow(height: 48, place: .first, ruleFrom: nil) {
                    SettingsTile(symbol: "terminal", fill: Theme.fillTile)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code").font(.system(size: 13)).foregroundStyle(Theme.text1)
                        Text("13 of 13 events").font(.system(size: 11)).foregroundStyle(Theme.text3)
                    }
                    .padding(.leading, 12)
                    Spacer(minLength: 12)
                    SettingsSwitch(on: true)
                }
                SettingsConfirmLine(question: "Turn off Claude Code hooks?",
                                    consequence: "Bellhop will stop seeing Claude sessions.")
                SettingsGroupFooter(text: "Restart sessions that were open before the hooks were installed.")
            }
            SettingsRow {
                Text("Hot key").font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 12)
                HStack(spacing: 4) {
                    ForEach(["⌃", "⌥", "B"], id: \.self) { SettingsKeyCap(key: $0) }
                }
            }
        }
        .padding(.horizontal, SettingsGrid.inset)
        .padding(.vertical, Self.margin)
        .frame(width: Self.width)
        .background(Theme.surface)
        .environment(\.colorScheme, .dark)
    }
}

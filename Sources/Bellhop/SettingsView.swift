import SwiftUI

// The settings view that replaces the session list: a per-agent by per-moment grid of sounds, the
// picker for one slot, and (ClipEditorView.swift) the clip editor. Everything it shows comes from
// `SettingsModel`; every tap is a `SettingsAction` and every drag a model method, so this file
// holds layout and drawing only.
//
// One grid for every page: fills and wells start at the page inset (10 pt), headers and tabs at
// the margin (20), then a 16 pt mark column (dot, check, glyph) and the text column at 44.
// Trailing content ends 20 pt from the edge. A row is a title in SF 12 with its meta in SF 11
// right after it, as the session rows are.

// MARK: - Tints and the click-target seam

enum SettingsTint {
    /// The state colours: needs you, your turn (a finished session), error. Only a slot's dot wears one.
    static func moment(_ m: SoundMoment) -> Color {
        switch m {
        case .attention: Phase.attention.tint
        case .finished: Phase.yourTurn.tint
        case .error: Phase.error.tint
        }
    }
}

enum SettingsGrid {
    /// Page inset: hover fills and wells start here.
    static let inset: CGFloat = 10
    /// Inside a row or a well: text starts at inset + pad = 20.
    static let pad: CGFloat = 10
    static let mark: CGFloat = 16
    static let gap: CGFloat = 8
    /// The moment label's column on the main page: sounds start at 44 + 72 + 8 = 124.
    static let label: CGFloat = 72
}

/// A settings control is a click target like a row: the controller routes its click, and an
/// accessibility press arrives through `\.islandPerform`.
private struct SettingsTargetModifier: ViewModifier {
    let action: SettingsAction

    func body(content: Content) -> some View {
        content.islandTarget(.settings(action))
    }
}

extension View {
    /// Registers this view as the click target for a settings action.
    func settingsTarget(_ action: SettingsAction) -> some View {
        modifier(SettingsTargetModifier(action: action))
    }
}

extension IslandUI {
    /// The pointer is over the control for `action`.
    func isHot(_ action: SettingsAction) -> Bool { hovered == .settings(action) }
}

extension SlotRow {
    /// "Codex, Finished, Blue in Green (0:42), Miles Davis · Apple Music preview": the dot and the
    /// column the eye reads become words.
    var accessibilityLabel: String {
        ([SoundAgent.label(slot.bucket), moment, sound] + (detail.isEmpty ? [] : [detail])).joined(separator: ", ")
    }
}

extension SettingsModel {
    /// The slot has no choice of its own and plays its default.
    func usesDefault(_ slot: SoundSlot) -> Bool {
        settings.choices[slot.bucket]?[slot.moment.rawValue] == nil
    }

    /// The picker's check mark. A slot on its default ticks only the "Default" row, not the
    /// tone that default happens to be.
    func isTicked(_ c: SoundChoice, in slot: SoundSlot) -> Bool {
        !usesDefault(slot) && isSelected(c, in: slot)
    }
}

// MARK: - Root

struct SettingsView: View {
    let ui: IslandUI
    @Environment(\.settingsModel) private var model

    /// The island body for every settings route: the expanded width by the notch and the fixed settings height.
    static func bodySize(notch: CGSize) -> CGSize {
        CGSize(width: Metrics.expandedWidth, height: notch.height + SettingsLayout.height)
    }

    var body: some View {
        if let model {
            SettingsContent(model: model, ui: ui)
        }
    }
}

private struct SettingsContent: View {
    let model: SettingsModel
    let ui: IslandUI

    private var routeKey: String {
        switch model.route {
        case .picker: "picker"
        case .clip: "clip"
        case .main, nil: "main"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsHeader(model: model, ui: ui)
            page
                .id(routeKey)
                .transition(.opacity.animation(Motion.contentIn))
                .frame(height: SettingsLayout.height, alignment: .top)
                .clipped()
        }
        .animation(Motion.contentIn, value: routeKey)
    }

    @ViewBuilder
    private var page: some View {
        switch model.route {
        case .picker(let slot): SettingsPickerPage(model: model, ui: ui, slot: slot)
        case .clip: ClipEditorView(model: model, ui: ui)
        case .main, nil: SettingsMainPage(model: model, ui: ui)
        }
    }
}

/// The header band beside the camera: Back on the left, the slot being edited on the right with
/// its moment's dot, as the session list's header has its count.
struct SettingsHeader: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let hot = ui.isHot(.back)
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                Text("Sounds").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(HoverFill(hot: hot, radius: 8))
            .frame(height: 28)
            .contentShape(Rectangle())
            .accessibilityLabel("Back")
            .settingsTarget(.back)
            .padding(.leading, -8)  // the glyph, not the hit target, sits on the header's margin
            Spacer(minLength: ui.notch.width + 16)
            if let slot = model.currentSlot {
                HStack(spacing: 6) {
                    Circle().fill(SettingsTint.moment(slot.moment)).frame(width: 6, height: 6)
                    Text(SettingsRows.headerContext(model.route))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 20)
        .frame(height: ui.notch.height)
    }
}

// MARK: - Shared pieces

/// A sentence-case section header at the margin: SF 11 semibold, tertiary.
struct SettingsSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.text3)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.bottom, 5)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.sectionHeaderHeight,
                   maxHeight: SettingsMetrics.sectionHeaderHeight, alignment: .bottomLeading)
    }
}

/// A notice or an error at the foot of a page. It takes no room until there is one.
struct SettingsStatusLine: View {
    let model: SettingsModel

    var body: some View {
        let status = model.status
        if !status.text.isEmpty {
            Text(status.text)
                .font(.system(size: 11))
                .foregroundStyle(status.isError ? Theme.text1 : Theme.text3)
                .lineLimit(2)
                .padding(.horizontal, SettingsGrid.pad)
                .frame(maxWidth: .infinity, minHeight: SettingsMetrics.statusHeight,
                       maxHeight: SettingsMetrics.statusHeight, alignment: .leading)
        }
    }
}

/// The one row shape: a 16 pt mark column, then the content, 32 pt tall.
struct SettingsRowLayout<Mark: View, Content: View>: View {
    @ViewBuilder var mark: Mark
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: SettingsGrid.gap) {
            mark.frame(width: SettingsGrid.mark)
            content
        }
        .padding(.horizontal, SettingsGrid.pad)
        .frame(height: SettingsMetrics.rowHeight)
    }
}

/// A title with its meta right after it on one baseline. The island's rule holds here too: a
/// title is never cut by its meta. The meta is whole, or shortened to 160, 104 or 64 pt with an
/// ellipsis, or not drawn; only then does the title itself truncate.
struct TitleMeta: View {
    let title: String
    var meta: String = ""
    var titleStyle: TextLevel = Theme.text1
    var metaStyle: TextLevel = Theme.text3

    var body: some View {
        Group {
            if meta.isEmpty {
                titleText
            } else {
                ViewThatFits(in: .horizontal) {
                    line(metaWidth: nil)
                    line(metaWidth: 160)
                    line(metaWidth: 104)
                    line(metaWidth: 64)
                    titleText
                }
            }
        }
        .layoutPriority(1)
    }

    private var titleText: some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(titleStyle)
            .lineLimit(1)
    }

    private func line(metaWidth: CGFloat?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            titleText.fixedSize()
            let text = Text(meta).font(.system(size: 11)).foregroundStyle(metaStyle).lineLimit(1)
            if let metaWidth { text.frame(width: metaWidth, alignment: .leading) } else { text.fixedSize() }
        }
    }
}

/// Trailing text in a row: a count, a length, a transient state.
struct TrailingNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(Theme.text3)
            .lineLimit(1)
            .fixedSize()
    }
}

/// A horizontal track with a knob: the look of the volume, length and fade strips. Drawing only.
struct StripTrack: View {
    let fraction: Double

    var body: some View {
        GeometryReader { g in
            let f = min(max(fraction, 0), 1)
            let knob: CGFloat = 12
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.fillStrong).frame(height: 4)
                Capsule().fill(Theme.text2).frame(width: max(0, (g.size.width - knob) * f + knob / 2), height: 4)
                Circle().fill(.white).frame(width: knob, height: knob)
                    .offset(x: (g.size.width - knob) * f)
            }
            .frame(maxHeight: .infinity)
        }
    }
}

/// A strip you can drag. The drawing is SwiftUI; over it sits a transparent AppKit view, which
/// ImageRenderer cannot draw, so snapshots get the drawing alone.
struct SettingsDragStrip: View {
    let fraction: Double
    let onDrag: (DragPhase, CGFloat) -> Void
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        StripTrack(fraction: fraction)
            .overlay {
                if !snapshot { DragStrip(onDrag: onDrag).nativeRegion(.drag) }
            }
    }
}

/// A scrolling list. ImageRenderer cannot draw ScrollView, so snapshots get a clipped stack.
struct SettingsList<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        if snapshot {
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .clipped()
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) { content }
                    .padding(.bottom, SettingsMetrics.pageInset)
            }
        }
    }
}

/// A line of quiet text in a list, at the text column, for empty and waiting states.
struct SettingsNote: View {
    let text: String

    var body: some View {
        SettingsRowLayout(mark: { Color.clear }) {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }
}

/// The selection mark, or the space it would take.
private struct CheckMark: View {
    let shown: Bool

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Theme.text1)
            .opacity(shown ? 1 : 0)
    }
}

/// A small text link: secondary, primary over a fill when the pointer is on it.
struct LinkLabel: View {
    let text: String
    let hot: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(HoverFill(hot: hot, radius: 6))
            .frame(height: 24)
            .contentShape(Rectangle())
    }
}

/// The secondary button: raised fill, 28 pt, radius 8.
struct QuietButton: View {
    var glyph: String?
    let label: String
    let hot: Bool
    var primary = false

    var body: some View {
        HStack(spacing: 6) {
            if let glyph { Image(systemName: glyph).font(.system(size: 9)) }
            Text(label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(primary ? AnyShapeStyle(Color.black) : AnyShapeStyle(Theme.text1))
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            if primary {
                shape.fill(hot ? AnyShapeStyle(Color.white) : AnyShapeStyle(Theme.text1))
            } else {
                shape.fill(Theme.fillRaised).overlay(HoverFill(hot: hot, radius: 8))
            }
        }
        .contentShape(Rectangle())
        .animation(Motion.rowHover, value: hot)
    }
}

/// A switch without hue: a white track with a black knob when on.
struct QuietSwitch: View {
    let on: Bool

    var body: some View {
        Capsule()
            .fill(on ? AnyShapeStyle(Theme.text1) : AnyShapeStyle(Theme.fillStrong))
            .frame(width: 28, height: 16)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle()
                    .fill(on ? AnyShapeStyle(Color.black) : AnyShapeStyle(Theme.text2))
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
            .animation(Motion.rowHover, value: on)
    }
}

// MARK: - Main page

/// Play sounds, then the agent by moment grid. With `height` nil the page is as tall as its
/// content, which is what `SettingsMetrics.mainHeight` describes.
struct SettingsMainPage: View {
    let model: SettingsModel
    let ui: IslandUI
    var height: CGFloat? = SettingsLayout.height

    var body: some View {
        VStack(spacing: 0) {
            PlaySoundsRow(model: model, ui: ui)
                .padding(.bottom, SettingsMetrics.sectionGap)
            VStack(spacing: SettingsMetrics.sectionGap) {
                ForEach(SoundAgent.buckets, id: \.self) { bucket in
                    VStack(spacing: 0) {
                        SettingsSectionHeader(title: SoundAgent.label(bucket))
                        ForEach(SoundMoment.allCases, id: \.self) { moment in
                            SlotRowView(model: model, ui: ui, row: model.row(for: SoundSlot(bucket: bucket, moment: moment)))
                        }
                    }
                }
            }
            if height != nil { Spacer(minLength: 0) }
            SettingsStatusLine(model: model)
        }
        .padding(.vertical, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
        .frame(height: height, alignment: .top)
    }
}

private struct PlaySoundsRow: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let on = model.settings.enabled
        let hot = ui.isHot(.toggleEnabled)
        HStack(spacing: 0) {
            Text("Play sounds")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Image(systemName: on ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .frame(width: 18)
                SettingsDragStrip(fraction: model.displayVolume, onDrag: model.dragVolume)
                    .frame(width: 160, height: 24)
                    .accessibilityLabel("Volume")
                    .accessibilityValue("\(Int((model.displayVolume * 100).rounded())) percent")
            }
            .opacity(on ? 1 : 0.4)
            QuietSwitch(on: on)
                .frame(width: 44, height: 28)
                .background(HoverFill(hot: hot, radius: 8))
                .contentShape(Rectangle())
                .accessibilityLabel(on ? "Sounds on" : "Sounds off")
                .settingsTarget(.toggleEnabled)
                .padding(.leading, 8)
                .padding(.trailing, -8)  // the switch, not its hit target, ends on the margin
        }
        .padding(.horizontal, SettingsGrid.pad)
        .frame(height: SettingsMetrics.playRowHeight)
    }
}

/// One moment of one agent: its dot, the moment, the sound with where it came from, and its own
/// play glyph.
private struct SlotRowView: View {
    let model: SettingsModel
    let ui: IslandUI
    let row: SlotRow

    var body: some View {
        let hot = ui.isHot(.editSlot(row.slot)) || ui.isHot(.playSlot(row.slot))
        let playHot = ui.isHot(.playSlot(row.slot))
        // A silent slot has nothing to play.
        let silent = model.settings.choice(bucket: row.slot.bucket, moment: row.slot.moment) == .none
        ZStack(alignment: .trailing) {
            SettingsRowLayout {
                Circle().fill(SettingsTint.moment(row.slot.moment)).frame(width: 6, height: 6)
            } content: {
                Text(row.moment)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .frame(width: SettingsGrid.label, alignment: .leading)
                TitleMeta(title: row.sound, meta: row.detail,
                          titleStyle: silent ? Theme.text3 : Theme.text1,
                          metaStyle: row.missing ? Theme.text1 : Theme.text3)
                Spacer(minLength: 8)
                Color.clear.frame(width: 22)  // room for the play glyph
            }
            .background(HoverFill(hot: hot))
            .contentShape(Rectangle())
            .accessibilityLabel(row.accessibilityLabel)
            .settingsTarget(.editSlot(row.slot))

            if !silent {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(playHot ? Theme.text1 : Theme.text3)
                    .frame(width: 22, height: 22)
                    .background(HoverDisc(hot: playHot))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Play \(row.moment) sound")
                    .settingsTarget(.playSlot(row.slot))
            }
        }
    }
}

// MARK: - Picker

struct SettingsPickerPage: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        VStack(spacing: 0) {
            PickerTabsRow(model: model, ui: ui, slot: slot)
            FilterFieldRow(model: model, ui: ui)
            PickerList(model: model, ui: ui, slot: slot)
                .frame(maxHeight: .infinity, alignment: .top)
                .clipped()
                .background(
                    GeometryReader { g in
                        Color.clear.preference(key: ListRegionKey.self, value: g.frame(in: .named(IslandSpace.name)))
                    }
                )
            SettingsStatusLine(model: model)
                .padding(.bottom, SettingsMetrics.pageInset)
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }
}

private struct PickerTabsRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        HStack(spacing: 4) {
            ForEach(model.tabs) { item in
                let selected = item.tab == model.tab
                let hot = ui.isHot(.tab(item.tab))
                Text(item.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? Theme.text1 : (hot ? Theme.text2 : Theme.text3))
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(HoverFill(hot: hot && !selected, radius: 8))
                    .frame(height: SettingsMetrics.tabRowHeight)
                    .contentShape(Rectangle())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .settingsTarget(.tab(item.tab))
            }
            Spacer(minLength: 0)
        }
        .frame(height: SettingsMetrics.tabRowHeight)
    }
}

/// The one text field: it filters the lists as you type, and in Search it is the term.
private struct FilterFieldRow: View {
    let model: SettingsModel
    let ui: IslandUI
    @Environment(\.bellhopSnapshot) private var snapshot

    private var blockedAction: LibraryAction? {
        guard case .library(let id) = model.tab, case .blocked(_, let a) = model.libraryState(id).phase else { return nil }
        return a
    }

    private var placeholder: String {
        switch model.tab {
        case .builtin: "Filter sounds"
        case .files: "Filter clips"
        case .library: blockedAction?.textPrompt ?? "Filter songs"
        case .search: "Search Apple Music"
        }
    }

    private func submit() {
        if model.tab == .search {
            model.perform(.submitSearch)
        } else if let a = blockedAction, a.textPrompt != nil {
            model.perform(.libraryAction(a.id))
        }
    }

    var body: some View {
        let searching = model.tab == .search
        HStack(spacing: SettingsGrid.gap) {
            // A filter narrows what is already here; only Search asks Apple.
            Image(systemName: searching ? "magnifyingglass" : "line.3.horizontal.decrease")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text3)
                .frame(width: SettingsGrid.mark)
            field
            if searching {
                let hot = ui.isHot(.submitSearch)
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hot ? Theme.text1 : Theme.text3)
                    .frame(width: 22, height: 22)
                    .background(HoverDisc(hot: hot))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Search")
                    .settingsTarget(.submitSearch)
            }
        }
        .padding(.leading, SettingsGrid.pad)
        .padding(.trailing, searching ? 2 : SettingsGrid.pad)
        .frame(height: SettingsMetrics.fieldHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fillHover))
        .padding(.top, 8)
        .frame(height: SettingsMetrics.fieldRowHeight, alignment: .top)
    }

    @ViewBuilder
    private var field: some View {
        if snapshot {
            let empty = model.query.isEmpty
            Text(empty ? placeholder : model.query)
                .font(.system(size: 12))
                .foregroundStyle(empty ? Theme.text3 : Theme.text1)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            SearchField(text: Binding(get: { model.query }, set: { model.setQuery($0) }),
                        placeholder: placeholder, onSubmit: submit, onFocus: { model.setTextFocused($0) })
                .frame(maxWidth: .infinity)
                .frame(height: 20)
                .nativeRegion(.text)
        }
    }
}

private struct PickerList: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        switch model.tab {
        case .builtin: BuiltinList(model: model, ui: ui, slot: slot)
        case .files: FilesList(model: model, ui: ui, slot: slot)
        case .library(let id): LibraryList(model: model, ui: ui, libraryID: id)
        case .search: SearchResultsList(model: model, ui: ui)
        }
    }
}

// MARK: Built-in

/// A row that assigns a choice. `trailing` is drawn over the row's right edge and is its own target.
private struct ChoiceRow<Trailing: View>: View {
    let ui: IslandUI
    let title: String
    var meta: String = ""
    let selected: Bool
    let action: SettingsAction
    var extraHot: [SettingsAction] = []
    var note: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let hot = ui.isHot(action) || extraHot.contains { ui.isHot($0) }
        ZStack(alignment: .trailing) {
            SettingsRowLayout {
                CheckMark(shown: selected)
            } content: {
                TitleMeta(title: title, meta: meta)
                Spacer(minLength: 8)
                if let note { TrailingNote(text: note) }
            }
            .background(HoverFill(hot: hot))
            .contentShape(Rectangle())
            .accessibilityLabel(meta.isEmpty ? title : "\(title), \(meta)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .settingsTarget(action)
            trailing.padding(.trailing, 4)
        }
    }
}

private struct BuiltinList: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    private var usesDefault: Bool { model.usesDefault(slot) }

    var body: some View {
        VStack(spacing: 0) {
            if model.showsFixedRows {
                ChoiceRow(ui: ui, title: "None", selected: model.isTicked(.none, in: slot),
                          action: .choose(.none)) { EmptyView() }
                ChoiceRow(ui: ui, title: "Default", meta: model.defaultName(for: slot),
                          selected: usesDefault, action: .resetSlot(slot)) { EmptyView() }
            }
            SettingsList {
                let sections = model.toneSections()
                ForEach(sections) { section in
                    SettingsSectionHeader(title: section.title)
                    ForEach(section.tones) { tone in
                        ToneRow(model: model, ui: ui, slot: slot, tone: tone)
                    }
                }
                if sections.isEmpty { SettingsNote(text: "No matches") }
            }
        }
    }
}

private struct ToneRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot
    let tone: Tone

    var body: some View {
        let hot = ui.isHot(.choose(.builtin(tone.id))) || ui.isHot(.clipTone(tone.id))
        // Reading the length opens the file, so only the row under the pointer asks.
        let offersClip = hot && model.isLong(tone)
        ChoiceRow(ui: ui, title: tone.name, selected: model.isTicked(.builtin(tone.id), in: slot),
                  action: .choose(.builtin(tone.id)), extraHot: [.clipTone(tone.id)],
                  note: offersClip || tone.group.isEmpty ? nil : tone.group) {
            if offersClip {
                LinkLabel(text: "Clip…", hot: ui.isHot(.clipTone(tone.id)))
                    .settingsTarget(.clipTone(tone.id))
            }
        }
    }
}

// MARK: My files

private struct FilesList: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        SettingsList {
            let hot = ui.isHot(.chooseFile)
            SettingsRowLayout {
                Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(Theme.text3)
            } content: {
                Text("Choose a file…").font(.system(size: 12)).foregroundStyle(Theme.text1)
                Spacer(minLength: 0)
            }
            .background(HoverFill(hot: hot))
            .contentShape(Rectangle())
            .settingsTarget(.chooseFile)

            SettingsSectionHeader(title: "Saved clips")
            let clips = model.savedClips()
            ForEach(clips) { meta in
                SavedClipRow(model: model, ui: ui, slot: slot, meta: meta)
            }
            if clips.isEmpty {
                SettingsNote(text: model.settings.clips.isEmpty ? "Clips you save appear here." : "No matches")
            }
        }
    }
}

private struct SavedClipRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot
    let meta: ClipMeta

    private var store: String? { meta.origin.kind == .preview ? meta.origin.store : nil }

    var body: some View {
        let choice = SoundChoice.clip(meta.id)
        let hot = ui.isHot(.choose(choice)) || ui.isHot(.deleteClip(meta.id))
            || store.map { ui.isHot(.openStore($0)) } == true
        let selected = model.isSelected(choice, in: slot)
        ZStack(alignment: .trailing) {
            SettingsRowLayout {
                CheckMark(shown: selected)
            } content: {
                TitleMeta(title: meta.name, meta: SettingsRows.sourceDetail(meta.origin))
                Spacer(minLength: 8)
                // Hovered, the links take the length's place, as Resume takes a history row's meta.
                if hot {
                    links(live: false).hidden().padding(.trailing, -6)
                } else {
                    TrailingNote(text: String(format: "%.1f s", meta.duration))
                }
            }
            .background(HoverFill(hot: hot))
            .contentShape(Rectangle())
            .accessibilityLabel("\(meta.name), \(SettingsRows.sourceDetail(meta.origin))")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .settingsTarget(.choose(choice))
            if hot { links(live: true).padding(.trailing, 4) }
        }
    }

    private func links(live: Bool) -> some View {
        HStack(spacing: 0) {
            if let store {
                let label = LinkLabel(text: "Listen on Apple Music", hot: live && ui.isHot(.openStore(store)))
                if live { label.settingsTarget(.openStore(store)) } else { label }
            }
            let delete = LinkLabel(text: "Delete", hot: live && ui.isHot(.deleteClip(meta.id)))
            if live { delete.settingsTarget(.deleteClip(meta.id)) } else { delete }
        }
    }
}

// MARK: Libraries

private struct LibraryList: View {
    let model: SettingsModel
    let ui: IslandUI
    let libraryID: String

    var body: some View {
        let state = model.libraryState(libraryID)
        switch state.phase {
        case .idle, .loading:
            SettingsNote(text: "Reading your library…")
        case .blocked(let why, let action):
            BlockedLibrary(ui: ui, why: why, action: action)
        case .ready:
            VStack(spacing: 0) {
                LibrarySwitchRow(model: model, ui: ui, libraryID: libraryID, state: state)
                SettingsList { libraryRows(state) }
            }
        }
    }

    @ViewBuilder
    private func libraryRows(_ state: LibraryState) -> some View {
        if state.showsPlaylists {
            let lists = model.visiblePlaylists(libraryID)
            ForEach(lists) { list in PlaylistRow(ui: ui, list: list) }
            emptyNote(count: lists.count, state)
        } else {
            let songs = model.visibleSongs(libraryID)
            ForEach(songs) { song in
                SongRow(ui: ui, song: song, note: model.songNote(libraryID, song),
                        unavailable: state.noPreview.contains(song.id))
            }
            emptyNote(count: songs.count, state)
            if state.next != nil { LoadMoreRow(ui: ui, loading: state.loading) }
        }
    }

    @ViewBuilder
    private func emptyNote(count: Int, _ state: LibraryState) -> some View {
        if count == 0 {
            if let text = state.placeholder {
                SettingsNote(text: text)
            } else if !model.showsFixedRows {
                SettingsNote(text: "No matches")
            }
        }
    }
}

/// The list's header line: "Songs  Playlists", or "‹ Playlists" with the open playlist's name;
/// the library's second action at the right. It sits where the other tabs have a section header.
private struct LibrarySwitchRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let libraryID: String
    let state: LibraryState

    var body: some View {
        HStack(spacing: 0) {
            if let open = state.openPlaylist {
                switchItem("Playlists", chevron: true, selected: false, action: .libraryPlaylists)
                Text(open.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .padding(.leading, 4)
            } else {
                switchItem("Songs", chevron: false, selected: !state.showsPlaylists, action: .librarySongs)
                switchItem("Playlists", chevron: false, selected: state.showsPlaylists, action: .libraryPlaylists)
            }
            Spacer(minLength: 8)
            if let a = state.secondary {
                LinkLabel(text: a.label, hot: ui.isHot(.libraryAction(a.id)))
                    .settingsTarget(.libraryAction(a.id))
                    .padding(.trailing, -6)
            }
        }
        .padding(.leading, SettingsGrid.pad - 8)  // the first word, not its hit target, sits on the margin
        .padding(.trailing, SettingsGrid.pad)
        .frame(height: SettingsMetrics.sectionHeaderHeight, alignment: .bottom)
    }

    private func switchItem(_ title: String, chevron: Bool, selected: Bool, action: SettingsAction) -> some View {
        let hot = ui.isHot(action)
        return HStack(spacing: 4) {
            if chevron { Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold)) }
            Text(title).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(selected ? Theme.text1 : (hot ? Theme.text2 : Theme.text3))
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(HoverFill(hot: hot && !selected, radius: 6))
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .settingsTarget(action)
    }
}

private struct BlockedLibrary: View {
    let ui: IslandUI
    let why: String
    let action: LibraryAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(why)
                .font(.system(size: 12))
                .foregroundStyle(Theme.text2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 400, alignment: .leading)
            if let action {
                QuietButton(label: action.label, hot: ui.isHot(.libraryAction(action.id)))
                    .settingsTarget(.libraryAction(action.id))
                if action.textPrompt != nil {
                    Text("Type it in the field above, then press Return.")
                        .font(.system(size: 11)).foregroundStyle(Theme.text3)
                }
            }
        }
        .padding(.leading, SettingsGrid.pad + SettingsGrid.mark + SettingsGrid.gap)
        .padding(.trailing, SettingsGrid.pad)
        .padding(.top, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SongRow: View {
    let ui: IslandUI
    let song: LibrarySong
    let note: String?
    let unavailable: Bool

    var body: some View {
        let hot = ui.isHot(.librarySong(song.id))
        SettingsRowLayout(mark: { Color.clear }) {
            TitleMeta(title: song.title, meta: song.artist, titleStyle: unavailable ? Theme.text2 : Theme.text1)
            Spacer(minLength: 8)
            if let note { TrailingNote(text: note) }
        }
        .background(HoverFill(hot: hot))
        .contentShape(Rectangle())
        .accessibilityLabel("\(song.title), \(song.artist)")
        .settingsTarget(.librarySong(song.id))
    }
}

private struct PlaylistRow: View {
    let ui: IslandUI
    let list: LibraryPlaylist

    var body: some View {
        let hot = ui.isHot(.libraryPlaylist(list.id))
        SettingsRowLayout(mark: { Color.clear }) {
            TitleMeta(title: list.name)
            Spacer(minLength: 8)
            TrailingNote(text: "\(list.count)")
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text3)
        }
        .background(HoverFill(hot: hot))
        .contentShape(Rectangle())
        .settingsTarget(.libraryPlaylist(list.id))
    }
}

private struct LoadMoreRow: View {
    let ui: IslandUI
    let loading: Bool

    var body: some View {
        let hot = ui.isHot(.libraryMore)
        SettingsRowLayout(mark: { Color.clear }) {
            Text(loading ? "Reading…" : "Load more")
                .font(.system(size: 12))
                .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            Spacer(minLength: 0)
        }
        .background(HoverFill(hot: hot))
        .contentShape(Rectangle())
        .settingsTarget(.libraryMore)
    }
}

// MARK: Search

private struct SearchResultsList: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let search = model.search
        SettingsList {
            switch search.phase {
            case .idle:
                Text(SettingsRows.searchHint)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 400, alignment: .leading)
                    .padding(.leading, SettingsGrid.pad + SettingsGrid.mark + SettingsGrid.gap)
                    .padding(.top, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .searching:
                SettingsNote(text: "Searching…")
            case .failed:
                EmptyView()  // the error is in the status line; no list note, no stale results
            case .done:
                if search.results.isEmpty {
                    SettingsNote(text: "No previews for “\(search.term)”")
                } else {
                    SettingsSectionHeader(title: "Apple Music previews")
                    ForEach(search.results) { track in
                        SearchResultRow(ui: ui, track: track, downloading: search.downloading == track.id)
                    }
                }
            }
        }
    }
}

private struct SearchResultRow: View {
    let ui: IslandUI
    let track: PreviewTrack
    let downloading: Bool

    private var meta: String {
        [track.artist, track.album ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        let hot = ui.isHot(.searchResult(track.id))
        SettingsRowLayout(mark: { Color.clear }) {
            TitleMeta(title: track.title, meta: meta)
            Spacer(minLength: 8)
            if downloading { TrailingNote(text: "Downloading…") }
        }
        .background(HoverFill(hot: hot))
        .contentShape(Rectangle())
        .accessibilityLabel([track.title, meta, "Apple Music preview"].filter { !$0.isEmpty }.joined(separator: ", "))
        .settingsTarget(.searchResult(track.id))
    }
}

// MARK: - The island around it

/// `SettingsView` inside the island's surface at the one settings size: what the snapshots and
/// the render tests draw, and what the island shows once the controller mounts the view.
struct SettingsIslandFrame: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let size = SettingsView.bodySize(notch: ui.notch)
        let ear = Metrics.ear(.expanded)
        let shape = NotchShape(ear: ear, bottomRadius: Metrics.bottomRadius(.expanded))
        SettingsView(ui: ui)
            .environment(\.settingsModel, model)
            .frame(width: size.width, height: size.height, alignment: .top)
            .padding(.horizontal, ear)
            .background(Theme.surface)
            .clipShape(shape)
            .background(shape.fill(Theme.surface))
            .shadow(color: .black.opacity(0.55), radius: Metrics.shadowRadius, y: Metrics.shadowY)
            .coordinateSpace(name: IslandSpace.name)
    }
}

import SwiftUI

// The settings view that replaces the session list: a per-agent by per-moment grid of sounds, the
// picker for one slot, and (ClipEditorView.swift) the clip editor. Everything it shows comes from
// `SettingsModel`; every tap is a `SettingsAction` and every drag a model method, so this file
// holds layout and drawing only. The type follows the island: SF 13 semibold titles, SF 12 rows,
// SF 11 semibold at 0.42 for headers and tags, mono only for durations and times.

// MARK: - Tints and the click-target seam

enum SettingsTint {
    static let cream = Color(hex: "F3E3B8")
    static let coral = Color(hex: "F28B7A")

    /// Needs you orange, finished cream, error coral.
    static func moment(_ m: SoundMoment) -> Color {
        switch m {
        case .attention: Theme.amber
        case .finished: cream
        case .error: coral
        }
    }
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

/// The header band beside the camera: Back on the left, the slot being edited on the right.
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
            .foregroundStyle(.white.opacity(hot ? 0.95 : 0.7))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
            .animation(Motion.rowHover, value: hot)
            .accessibilityLabel("Back")
            .settingsTarget(.back)
            .padding(.leading, -8)  // the glyph, not the hit target, sits on the header's margin
            Spacer(minLength: ui.notch.width + 16)
            Text(SettingsRows.headerContext(model.route))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
        }
        .padding(.leading, 20)
        .padding(.trailing, 18)
        .frame(height: ui.notch.height)
    }
}

// MARK: - Shared pieces

/// An uppercase-free section header: SF 11 semibold at 0.42.
struct SettingsSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.42))
            .padding(.horizontal, 10)
            .padding(.bottom, 3)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.sectionHeaderHeight,
                   maxHeight: SettingsMetrics.sectionHeaderHeight, alignment: .bottomLeading)
    }
}

/// The 28 pt line at the foot of every page; errors are coral.
struct SettingsStatusLine: View {
    let model: SettingsModel

    var body: some View {
        let status = model.status
        Text(status.text)
            .font(.system(size: 11))
            .foregroundStyle(status.isError ? SettingsTint.coral : .white.opacity(0.42))
            .lineLimit(2)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.statusHeight,
                   maxHeight: SettingsMetrics.statusHeight, alignment: .leading)
    }
}

/// The row's hover fill: white 0.07, radius 10.
struct SettingsRowFill: View {
    let hot: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(.white.opacity(hot ? 0.07 : 0))
            .animation(Motion.rowHover, value: hot)
    }
}

/// A horizontal track with a knob: the look of the volume, length and fade strips. Drawing only.
struct StripTrack: View {
    let fraction: Double
    var tint: Color = .white

    var body: some View {
        GeometryReader { g in
            let f = min(max(fraction, 0), 1)
            let knob: CGFloat = 12
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14)).frame(height: 4)
                Capsule().fill(tint.opacity(0.75)).frame(width: max(0, (g.size.width - knob) * f + knob / 2), height: 4)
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
    var tint: Color = .white
    let onDrag: (DragPhase, CGFloat) -> Void
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        StripTrack(fraction: fraction, tint: tint)
            .overlay {
                if !snapshot { DragStrip(onDrag: onDrag).nativeRegion(.drag) }
            }
    }
}

/// A scrolling list. ImageRenderer cannot draw ScrollView, so snapshots get a clipped stack.
struct SettingsList<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.bellhopSnapshot) private var snapshot
    /// Room under the last row, so it does not sit against the status line.
    static var bottomInset: CGFloat { 8 }

    var body: some View {
        if snapshot {
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .clipped()
                .padding(.bottom, Self.bottomInset)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) { content }
                    .padding(.bottom, Self.bottomInset)
            }
        }
    }
}

/// A line of quiet text in a list, for empty and waiting states.
struct SettingsNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.5))
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.rowHeight, alignment: .leading)
    }
}

/// "✓" in the moment's tint, or the space it would take.
private struct CheckSlot: View {
    let shown: Bool
    let tint: Color

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(tint)
            .opacity(shown ? 1 : 0)
            .frame(width: 14)
    }
}

/// A small text link: mint, underlined when the pointer is over it.
private struct LinkLabel: View {
    let text: String
    let hot: Bool
    var tint: Color = Theme.mint

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint.opacity(hot ? 1 : 0.8))
            .underline(hot)
            .padding(.horizontal, 6)
            .frame(height: 24)
            .contentShape(Rectangle())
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
            Spacer(minLength: 0)
            SettingsStatusLine(model: model)
        }
        .padding(.vertical, SettingsMetrics.pageInset)
        .padding(.horizontal, 10)
        .frame(height: height, alignment: .top)
    }
}

private struct PlaySoundsRow: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let on = model.settings.enabled
        let hot = ui.isHot(.toggleEnabled)
        let percent = Int((model.displayVolume * 100).rounded())
        HStack(spacing: 10) {
            Text("Play sounds")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
            Text(on ? "On" : "Off")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(on ? Theme.mint : .white.opacity(0.55))
                .frame(width: 40, height: 22)
                .background(Capsule().fill((on ? Theme.mint : .white).opacity(hot ? 0.22 : 0.12)))
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .animation(Motion.rowHover, value: hot)
                .accessibilityLabel(on ? "Sounds on" : "Sounds off")
                .settingsTarget(.toggleEnabled)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Image(systemName: on ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 18)
                SettingsDragStrip(fraction: model.displayVolume, onDrag: model.dragVolume)
                    .frame(width: 170, height: 24)
                    .accessibilityLabel("Volume")
                Text("\(percent)%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 34, alignment: .trailing)
            }
            .opacity(on ? 1 : 0.4)
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.playRowHeight)
    }
}

/// One moment of one agent: tint dot, moment, sound, source tag, and its own play glyph.
private struct SlotRowView: View {
    let model: SettingsModel
    let ui: IslandUI
    let row: SlotRow

    var body: some View {
        let hot = ui.isHot(.editSlot(row.slot)) || ui.isHot(.playSlot(row.slot))
        let playHot = ui.isHot(.playSlot(row.slot))
        // A silent slot has nothing to play, and "None" is already the sound: not again as the tag.
        let silent = model.settings.choice(bucket: row.slot.bucket, moment: row.slot.moment) == .none
        ZStack(alignment: .trailing) {
            HStack(spacing: 10) {
                Circle().fill(SettingsTint.moment(row.slot.moment)).frame(width: 7, height: 7)
                Text(row.moment)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 70, alignment: .leading)
                Text(row.sound)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !silent {
                    Text(row.tag)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(row.missing ? Theme.amber.opacity(0.85) : .white.opacity(0.42))
                        .lineLimit(1)
                }
                Color.clear.frame(width: 26)  // room for the play glyph
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: SettingsMetrics.rowHeight)
            .background(SettingsRowFill(hot: hot))
            .contentShape(Rectangle())
            .accessibilityLabel("\(SoundAgent.label(row.slot.bucket)), \(row.moment)")
            .settingsTarget(.editSlot(row.slot))

            if !silent {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(playHot ? 0.95 : 0.5))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .animation(Motion.rowHover, value: playHot)
                    .accessibilityLabel("Play \(row.moment) sound")
                    .settingsTarget(.playSlot(row.slot))
                    .padding(.trailing, 4)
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
                .frame(height: SettingsMetrics.pickerListHeight, alignment: .top)
                .clipped()
                .background(
                    GeometryReader { g in
                        Color.clear.preference(key: ListRegionKey.self, value: g.frame(in: .named(IslandSpace.name)))
                    }
                )
            SettingsStatusLine(model: model)
        }
        .padding(.vertical, SettingsMetrics.pageInset)
        .padding(.horizontal, 10)
    }
}

private struct PickerTabsRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        HStack(spacing: 2) {
            ForEach(model.tabs) { item in
                let selected = item.tab == model.tab
                let hot = ui.isHot(.tab(item.tab))
                Text(item.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? SettingsTint.moment(slot.moment) : .white.opacity(hot ? 0.8 : 0.5))
                    .padding(.horizontal, 10)
                    .frame(height: SettingsMetrics.tabRowHeight)
                    .contentShape(Rectangle())
                    .animation(Motion.rowHover, value: hot)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .settingsTarget(.tab(item.tab))
            }
            Spacer(minLength: 0)
        }
        .frame(height: SettingsMetrics.tabRowHeight)
        .overlay(alignment: .bottom) { Hairline(leading: 0, trailing: 0) }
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
        case .search: "Search Apple Music previews"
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
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
            field
            if searching {
                let hot = ui.isHot(.submitSearch)
                Text("Search")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.mint.opacity(hot ? 1 : 0.8))
                    .underline(hot)
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                    .settingsTarget(.submitSearch)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, searching ? 4 : 10)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.06)))
        .frame(height: SettingsMetrics.fieldRowHeight)
    }

    @ViewBuilder
    private var field: some View {
        if snapshot {
            let empty = model.query.isEmpty
            Text(empty ? placeholder : model.query)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(empty ? 0.35 : 0.9))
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
    let slot: SoundSlot
    let title: String
    let selected: Bool
    let action: SettingsAction
    var extraHot: [SettingsAction] = []
    var secondary: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let hot = ui.isHot(action) || extraHot.contains { ui.isHot($0) }
        let tint = SettingsTint.moment(slot.moment)
        ZStack(alignment: .trailing) {
            HStack(spacing: 6) {
                CheckSlot(shown: selected, tint: tint)
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? tint : .white.opacity(0.9))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let secondary {
                    Text(secondary).font(.system(size: 11)).foregroundStyle(.white.opacity(0.35)).lineLimit(1)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .frame(height: SettingsMetrics.rowHeight)
            .background(SettingsRowFill(hot: hot))
            .contentShape(Rectangle())
            .accessibilityLabel(title)
            .settingsTarget(action)
            trailing.padding(.trailing, 6)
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
                ChoiceRow(ui: ui, slot: slot, title: "None", selected: model.isTicked(.none, in: slot),
                          action: .choose(.none)) { EmptyView() }
                ChoiceRow(ui: ui, slot: slot, title: "Default (\(model.defaultName(for: slot)))",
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
                if sections.isEmpty { SettingsNote(text: "No sounds match.") }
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
        ChoiceRow(ui: ui, slot: slot, title: tone.name, selected: model.isTicked(.builtin(tone.id), in: slot),
                  action: .choose(.builtin(tone.id)), extraHot: [.clipTone(tone.id)],
                  secondary: offersClip || tone.group.isEmpty ? nil : tone.group) {
            if offersClip {
                LinkLabel(text: "Clip...", hot: ui.isHot(.clipTone(tone.id)))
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
            HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).frame(width: 14)
                Text("Choose a file...").font(.system(size: 12)).foregroundStyle(.white.opacity(0.9))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: SettingsMetrics.rowHeight)
            .background(SettingsRowFill(hot: hot))
            .contentShape(Rectangle())
            .settingsTarget(.chooseFile)

            SettingsSectionHeader(title: "Saved clips")
            let clips = model.savedClips()
            ForEach(clips) { meta in
                SavedClipRow(model: model, ui: ui, slot: slot, meta: meta)
            }
            if clips.isEmpty {
                SettingsNote(text: model.settings.clips.isEmpty ? "Clips you save appear here." : "No clips match.")
            }
        }
    }
}

private struct SavedClipRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot
    let meta: ClipMeta

    var body: some View {
        let choice = SoundChoice.clip(meta.id)
        let hot = ui.isHot(.choose(choice)) || ui.isHot(.deleteClip(meta.id))
            || meta.origin.store.map { ui.isHot(.openStore($0)) } == true
        let selected = model.isSelected(choice, in: slot)
        let tint = SettingsTint.moment(slot.moment)
        ZStack(alignment: .trailing) {
            HStack(spacing: 6) {
                CheckSlot(shown: selected, tint: tint)
                Text(meta.name)
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? tint : .white.opacity(0.9))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(SettingsRows.originTag(meta.origin))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.42))
                    .lineLimit(1)
                Text(String(format: "%.1f s", meta.duration))
                    .font(Theme.mono(10.5))
                    .foregroundStyle(.white.opacity(0.5))
                Color.clear.frame(width: hot ? 56 : 0)  // room for Delete
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .frame(height: SettingsMetrics.rowHeight)
            .background(SettingsRowFill(hot: hot))
            .contentShape(Rectangle())
            .accessibilityLabel(meta.name)
            .settingsTarget(.choose(choice))
            HStack(spacing: 0) {
                if hot {
                    if meta.origin.kind == .preview, let store = meta.origin.store {
                        LinkLabel(text: "Listen on Apple Music", hot: ui.isHot(.openStore(store)))
                            .settingsTarget(.openStore(store))
                    }
                    LinkLabel(text: "Delete", hot: ui.isHot(.deleteClip(meta.id)), tint: SettingsTint.coral)
                        .settingsTarget(.deleteClip(meta.id))
                }
            }
            .padding(.trailing, 4)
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
            SettingsNote(text: "Reading your library...")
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
                SongRow(ui: ui, song: song, note: model.songNote(libraryID, song))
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
                SettingsNote(text: "Nothing matches.")
            }
        }
    }
}

/// "Songs | Playlists", or "‹ Playlists" with the open playlist's name; the library's second action at the right.
private struct LibrarySwitchRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let libraryID: String
    let state: LibraryState

    var body: some View {
        HStack(spacing: 2) {
            if let open = state.openPlaylist {
                switchItem("Playlists", chevron: true, selected: false, action: .libraryPlaylists)
                Text(open.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .padding(.leading, 4)
            } else {
                switchItem("Songs", chevron: false, selected: !state.showsPlaylists, action: .librarySongs)
                switchItem("Playlists", chevron: false, selected: state.showsPlaylists, action: .libraryPlaylists)
            }
            Spacer(minLength: 8)
            if let a = state.secondary {
                LinkLabel(text: a.label, hot: ui.isHot(.libraryAction(a.id))).settingsTarget(.libraryAction(a.id))
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 26)
    }

    private func switchItem(_ title: String, chevron: Bool, selected: Bool, action: SettingsAction) -> some View {
        let hot = ui.isHot(action)
        return HStack(spacing: 4) {
            if chevron { Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold)) }
            Text(title).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(selected ? .white.opacity(0.95) : .white.opacity(hot ? 0.8 : 0.5))
        .padding(.horizontal, 8)
        .frame(height: 24)
        .contentShape(Rectangle())
        .animation(Motion.rowHover, value: hot)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .settingsTarget(action)
    }
}

private struct BlockedLibrary: View {
    let ui: IslandUI
    let why: String
    let action: LibraryAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(why)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                LinkLabel(text: action.label, hot: ui.isHot(.libraryAction(action.id)))
                    .settingsTarget(.libraryAction(action.id))
                    .padding(.leading, -6)
                if action.textPrompt != nil {
                    Text("Type it in the field above, then press Return.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.42))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SongRow: View {
    let ui: IslandUI
    let song: LibrarySong
    let note: String?

    var body: some View {
        let hot = ui.isHot(.librarySong(song.id))
        HStack(spacing: 8) {
            Text(song.title)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .layoutPriority(1)
            Text(song.artist)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
            Spacer(minLength: 8)
            if let note {
                Text(note).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.42)).lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.rowHeight)
        .background(SettingsRowFill(hot: hot))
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
        HStack(spacing: 8) {
            Text(list.name).font(.system(size: 12)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
            Spacer(minLength: 8)
            Text("\(list.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(0.42))
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.rowHeight)
        .background(SettingsRowFill(hot: hot))
        .contentShape(Rectangle())
        .settingsTarget(.libraryPlaylist(list.id))
    }
}

private struct LoadMoreRow: View {
    let ui: IslandUI
    let loading: Bool

    var body: some View {
        let hot = ui.isHot(.libraryMore)
        Text(loading ? "Reading..." : "Load more")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.mint.opacity(hot ? 1 : 0.8))
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.rowHeight, alignment: .leading)
            .background(SettingsRowFill(hot: hot))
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
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .searching:
                SettingsNote(text: "Searching...")
            case .done:
                if search.results.isEmpty {
                    SettingsNote(text: "No previews found.")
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

    var body: some View {
        let hot = ui.isHot(.searchResult(track.id))
        HStack(spacing: 8) {
            Text(track.title)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .layoutPriority(1)
            Text(track.artist)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(downloading ? "Downloading..." : "Apple Music preview")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.42))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.rowHeight)
        .background(SettingsRowFill(hot: hot))
        .contentShape(Rectangle())
        .accessibilityLabel("\(track.title), \(track.artist), Apple Music preview")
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
            .background(
                PanelSurface(phase: .idle, band: SurfaceModel.bandHeight(body: size.height),
                             floor: 0, strength: SurfaceModel.emptyStrength)
            )
            .clipShape(shape)
            .background(shape.fill(Color.black))
            .shadow(color: .black.opacity(0.55), radius: Metrics.shadowRadius, y: Metrics.shadowY)
            .coordinateSpace(name: IslandSpace.name)
    }
}

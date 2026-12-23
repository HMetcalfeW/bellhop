import BellhopSupport
import SwiftUI

// The settings view that replaces the session list: a per-agent by per-moment grid of sounds, the
// picker for one slot, and (ClipEditorView.swift) the clip editor. Everything it shows comes from
// `SettingsModel`; every tap is a `SettingsAction` and every drag a model method, so this file
// holds layout and drawing only.
//
// One grid for every page (SettingsKit.swift): groups on `fillRaised` from x 10 to 550, rows with
// their content from 20 to 540, a 16 pt mark column (dot, check, glyph) and the text column at 44.
// A row is a title in SF 13 with its meta in SF 11 right after it, as the session rows are.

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

/// A settings control is a click target like a row: the controller routes its click, and an
/// accessibility press arrives through `\.islandPerform`.
private struct SettingsTargetModifier: ViewModifier {
    let action: SettingsAction
    var isToggle = false

    func body(content: Content) -> some View {
        if action.inList {
            // A list row's id is its action, so a key can scroll it into view.
            content.islandTarget(.settings(action), isToggle: isToggle).id(action)
        } else {
            content.islandTarget(.settings(action), isToggle: isToggle)
        }
    }
}

extension View {
    /// Registers this view as the click target for a settings action.
    func settingsTarget(_ action: SettingsAction, isToggle: Bool = false) -> some View {
        modifier(SettingsTargetModifier(action: action, isToggle: isToggle))
    }
}

extension IslandUI {
    /// The pointer is over the control for `action`.
    func isHot(_ action: SettingsAction) -> Bool { hovered == .settings(action) }
}

extension SlotRow {
    /// "Codex, Finished, Blue in Green (0:42), Miles Davis · Apple Music preview": the dot and the
    /// column the eye reads become words.
    var accessibilityLabel: String { label(in: AgentDescriptor.all) }

    /// The same words with the section named as the page that draws it names it: `roster` is the agents it lists.
    func label(in roster: [AgentDescriptor]) -> String {
        [SoundAgent.label(slot.bucket, in: roster), moment, sound, detail, draftLabel ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

extension SettingsModel {
    /// The clip editor's Use button, which names the draft's slot as this page's roster does.
    func useLabel(for draft: ClipDraft) -> String { SettingsRows.useLabel(draft.slot, roster: system.roster) }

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


extension SettingsModel {
    /// The library the picker is showing, when its tab is one.
    private var shownLibrary: LibraryState? {
        guard case .picker = route, case .library(let id) = tab else { return nil }
        return libraryState(id)
    }

    /// What the header's title says: the page you are on.
    var pageTitle: String {
        switch route {
        case .clip: return "Clip"
        case .picker:
            if let library = shownLibrary {
                if let open = library.openPlaylist { return open.name }
                if library.showsPlaylists { return "Playlists" }
            }
            return "Sound"
        case .main: return "Sounds"
        case .root, nil: return "Settings"
        case .phone: return "Phone"
        case .phonePairing: return "Set up phone"
        case .phoneSubscription: return "Subscription"
        case .phoneAlerts(let agent): return phone.label(agent)
        case .hooks: return "Connections"
        case .smart: return SmartCopy.pageTitle
        case .smartModel: return SmartCopy.modelPageTitle
        case .smartSent: return SmartCopy.whatGetsSentLabel
        case .general: return "General"
        case .usageAndCosts: return SystemRows.usageTitle
        case .appearance: return "Appearance"
        case .waitingShortcut: return "Jump shortcut"
        case .about: return "About"
        case .agents(let page): return agents.title(for: page)
        }
    }

    /// What Back does on this page: out of an open playlist to Playlists, out of Playlists to the
    /// songs, and everywhere else `.back` itself. The disc always sends `.back` (a target that is
    /// never a list row, so the list's clip cannot swallow it) and the model takes this step.
    var backAction: SettingsAction {
        if let library = shownLibrary {
            if library.openPlaylist != nil { return .libraryPlaylists }
            if library.showsPlaylists { return .librarySongs }
        }
        return .back
    }

    /// The Agents row a key moved to, for the page's list to scroll into view; nil for the pointer and on every other page.
    var agentsReveal: AgentsAction? {
        guard case .agents(let action)? = reveal else { return nil }
        return action
    }

    /// The segmented control sits above the picker's lists, but not above Playlists or a playlist.
    var showsSegments: Bool {
        guard let library = shownLibrary else { return true }
        return !library.showsPlaylists && library.openPlaylist == nil
    }
}

extension SettingsRows {
    /// "Codex · Finished"; with `short`, "Other" stands for "Other agents" so it fits beside the camera.
    static func crumb(_ slot: SoundSlot, short: Bool = false, roster: [AgentDescriptor] = AgentDescriptor.all) -> String {
        let agent = short && slot.bucket == SoundAgent.other ? "Other" : SoundAgent.label(slot.bucket, in: roster)
        return "\(agent) · \(slot.moment.label)"
    }
}

// MARK: - Root

struct SettingsView: View {
    let ui: IslandUI
    @Environment(\.settingsModel) private var model

    /// The island body for a settings page: the expanded width by the notch and the page's height.
    /// The Sounds page is the default: the tallest of the pages the sound settings draw.
    static func bodySize(notch: CGSize, route: SettingsRoute? = .main) -> CGSize {
        bodySize(notch: notch, pageHeight: SettingsLayout.height(for: route))
    }

    static func bodySize(notch: CGSize, pageHeight: CGFloat) -> CGSize {
        CGSize(width: Metrics.expandedWidth, height: notch.height + pageHeight)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var routeKey: String {
        switch model.route {
        case .root, nil: "root"
        case .main: "main"
        case .phone: "phone"
        case .phonePairing: "phone-pairing"
        case .phoneSubscription: "phone-subscription"
        case .phoneAlerts: "phone-alerts"
        case .hooks: "hooks"
        case .smart: "smart"
        case .smartModel: "smart-model"
        case .smartSent: "smart-sent"
        case .general: "general"
        case .usageAndCosts: "usage-and-costs"
        case .appearance: "appearance"
        case .waitingShortcut: "waiting-shortcut"
        case .about: "about"
        case .picker: "picker"
        case .clip: "clip"
        case .agents(let page): "agents-\(page.key)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsHeader(model: model, ui: ui)
            page
                .id(routeKey)
                .transition(.settingsPage(model.direction, reduceMotion: reduceMotion))
                .frame(height: ui.settingsPageHeight(model), alignment: .top)
                .clipped()
        }
        .animation(Motion.contentIn, value: routeKey)
    }

    @ViewBuilder
    private var page: some View {
        switch model.route {
        case .picker(let slot): SettingsPickerPage(model: model, ui: ui, slot: slot)
        case .clip: ClipEditorView(model: model, ui: ui)
        case .main: SettingsMainPage(model: model, ui: ui)
        case .root, nil: SettingsRootPage(model: model, ui: ui)
        case .phone: PhoneSettingsPage(model: model, ui: ui)
        case .phonePairing, .phoneSubscription: PhonePairingPage(model: model, ui: ui)
        case .phoneAlerts(let agent): PhoneAlertMomentsPage(model: model, ui: ui, agent: agent)
        case .hooks: SettingsHooksPage(model: model, ui: ui)
        case .smart: SmartSettingsPage(model: model, ui: ui)
        case .smartModel: SmartModelPage(model: model, ui: ui)
        case .smartSent: SmartSentPage()
        case .general: SettingsGeneralPage(model: model, ui: ui)
        case .usageAndCosts: SettingsUsagePage(model: model, ui: ui)
        case .appearance: AppearancePage(model: model, ui: ui)
        case .waitingShortcut: SettingsWaitingShortcutPage(model: model, ui: ui)
        case .about: SettingsAboutPage(model: model, ui: ui)
        case .agents(let page):
            AgentsSettingsView(model: model.agents, ui: ui, route: page, targets: AgentsTargets { .settings(.agents($0)) },
                               reveal: model.agentsReveal, keyFocus: model.agentsKeyFocus,
                               returned: model.returnedAgentsRow, scrollsToEnd: model.agentsScroll.toEnd,
                               snapshotOffset: model.agentsScroll.offset, searchFocused: model.textFocused,
                               onSearchFocus: model.setAgentsSearchFocused, onSearchQuery: model.setAgentsSearchQuery)
        }
    }
}

private extension SettingsModel {
    var agentsKeyFocus: AgentsAction? {
        guard case .agents(let action)? = keyFocus else { return nil }
        return action
    }
}

private extension AgentsRoute {
    /// One key per kind of page, so a move between two lists is not a page change.
    var key: String {
        switch self {
        case .home: "home"
        case .folder: "folder"
        case .topic(let topic): "topic-\(topic.rawValue)"
        case .list: "list"
        }
    }
}

/// A page change moves the pages 12 pt: forward, the old page leaves to the left over `contentOut`
/// and the new one arrives from the right over `contentIn`; Back is the mirror image. Reduce Motion
/// crossfades with no shift.
extension AnyTransition {
    static func settingsPage(_ direction: PageDirection, reduceMotion: Bool) -> AnyTransition {
        .asymmetric(
            insertion: AnyTransition.modifier(
                active: PageShift(direction: direction, leaving: false, reduceMotion: reduceMotion, away: true),
                identity: PageShift(direction: direction, leaving: false, reduceMotion: reduceMotion, away: false))
                .animation(Motion.contentIn),
            removal: AnyTransition.modifier(
                active: PageShift(direction: direction, leaving: true, reduceMotion: reduceMotion, away: true),
                identity: PageShift(direction: direction, leaving: true, reduceMotion: reduceMotion, away: false))
                .animation(Motion.contentOut))
    }
}

/// One end of the page transition. `away` is the off-stage state the page fades to or from.
struct PageShift: ViewModifier {
    let direction: PageDirection
    let leaving: Bool
    let reduceMotion: Bool
    let away: Bool

    /// The offset of the off-stage state: leaving forward is left, arriving forward is from the right.
    var offset: CGFloat {
        guard away, !reduceMotion else { return 0 }
        return Self.offset(forward: direction.forward, leaving: leaving)
    }

    static func offset(forward: Bool, leaving: Bool) -> CGFloat {
        (forward == leaving ? -1 : 1) * Motion.pageShift
    }

    func body(content: Content) -> some View {
        content.offset(x: offset).opacity(away ? 0 : 1)
    }
}

/// The header band beside the camera: the Back disc and the page's title on the left, the slot
/// being edited on the right with its moment's dot.
struct SettingsHeader: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        HStack(spacing: 0) {
            SettingsBackDisc(hot: ui.isHot(.back))
                .clipFocusRing(model.isEditingClip && model.keyFocus == .back, inset: 0, radius: 14)
                .accessibilityLabel("Back")
                .settingsTarget(.back)
            Text(model.pageTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .frame(width: SettingsHeader.titleWidth, alignment: .leading)
                .padding(.leading, 10)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let slot = model.currentSlot { Crumb(slot: slot, roster: model.system.roster) }
        }
        // The disc's 28 pt target starts 2 pt before the disc, which sits on the margin.
        .padding(.leading, SettingsGrid.marginEdge - 2)
        .padding(.trailing, SettingsGrid.marginEdge)
        .frame(height: ui.notch.height)
    }

    /// A title ends by x 174, short of the widest notch, and truncates at its tail.
    static let titleWidth: CGFloat = 118
}

/// "● Codex · Finished" at the far side of the camera, in the picker and the editor. It is 160 pt
/// at most; the longest bucket then says "Other".
private struct Crumb: View {
    let slot: SoundSlot
    let roster: [AgentDescriptor]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(SettingsRows.crumb(slot, roster: roster))
            line(SettingsRows.crumb(slot, short: true, roster: roster))
        }
        .frame(maxWidth: 160, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SettingsRows.crumb(slot, roster: roster).replacingOccurrences(of: " · ", with: ", "))
    }

    private func line(_ text: String) -> some View {
        HStack(spacing: 6) {
            SettingsDot(color: SettingsTint.moment(slot.moment))
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

// MARK: - Shared pieces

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

/// A title with its meta right after it, both centred on the row (the mockup's alignment, a point
/// lower than a shared baseline). The island's rule holds here too: a title is never cut by its
/// meta. The meta is whole, or shortened to 160, 104 or 64 pt with an ellipsis, or not drawn; only
/// then does the title itself truncate.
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
            .font(.system(size: 13))
            .foregroundStyle(titleStyle)
            .lineLimit(1)
    }

    private func line(metaWidth: CGFloat?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            titleText.fixedSize()
            let text = Text(meta).font(.system(size: 11)).foregroundStyle(metaStyle).lineLimit(1)
            if let metaWidth { text.frame(width: metaWidth, alignment: .leading) } else { text.fixedSize() }
        }
    }
}

/// Trailing text in a row: a count, a length, a transient state.
struct TrailingNote: View {
    let text: String
    var hot = false

    var body: some View {
        Text(text)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(SettingsText.tertiary(hot: hot))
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
                Capsule().fill(Theme.fillControl).frame(height: 4)
                Capsule().fill(Theme.text2).frame(width: max(0, (g.size.width - knob) * f + knob / 2), height: 4)
                Circle().fill(Theme.knob).frame(width: knob, height: knob)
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

/// A scrolling list. ImageRenderer cannot draw ScrollView, so snapshots get a clipped stack. A key
/// that moves the highlight sets the model's `reveal`; the list scrolls by the least distance that
/// shows that row, to its top for the first row (so the group's header comes with it) and to its
/// end for the last. The pointer never sets `reveal`, so a list does not scroll under a resting one.
struct SettingsList<Content: View>: View {
    var pickerSlot: SoundSlot? = nil
    var tracksRegion = false
    @ViewBuilder let content: Content
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.settingsModel) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Anchor: Hashable { case top, end }

    var body: some View {
        let revealedRow = model?.reveal
        if snapshot {
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .clipped()
        } else {
            ScrollViewReader { proxy in
                Group {
                    if let model, let pickerSlot {
                        let tab = model.tab
                        let query = model.query
                        list.scrollPosition(id: Binding(
                            get: { model.pickerScrollRow },
                            set: {
                                guard model.query == query else { return }
                                model.setPickerScrollRow($0, slot: pickerSlot, tab: tab)
                            }
                        ), anchor: .top)
                    } else {
                        list
                    }
                }
                .onChange(of: revealedRow, initial: tracksRegion) { _, row in
                    guard let model, let row else { return }
                    if tracksRegion {
                        let route = model.route
                        // A restored highlight can arrive as the new scroll view mounts.
                        DispatchQueue.main.async {
                            guard model.route == route, model.reveal == row else { return }
                            reveal(row, in: model, with: proxy)
                        }
                    } else {
                        reveal(row, in: model, with: proxy)
                    }
                }
            }
            .background {
                if tracksRegion {
                    GeometryReader { geometry in
                        Color.clear.preference(key: ScrollRegionsKey.self,
                                               value: [.subMode: geometry.frame(in: .named(IslandSpace.name))])
                    }
                }
            }
        }
    }

    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                if tracksRegion {
                    Color.clear.frame(height: 0).id(Anchor.top)
                    content
                } else {
                    LazyVStack(spacing: 0) {
                        Color.clear.frame(height: 0).id(Anchor.top)
                        content
                    }
                    .scrollTargetLayout(isEnabled: pickerSlot != nil)
                }
                Color.clear.frame(height: 0).id(Anchor.end)
            }
            .padding(.bottom, SettingsMetrics.pageFoot)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func reveal(_ row: SettingsAction, in model: SettingsModel, with proxy: ScrollViewProxy) {
        let rows = model.keyRows
        let scroll = {
            if case .appearance(let action) = row {
                proxy.scrollTo(action.scrollAnchor, anchor: .center)
            } else if row == rows.first {
                proxy.scrollTo(Anchor.top, anchor: .top)
            } else if row == rows.last {
                proxy.scrollTo(Anchor.end, anchor: .bottom)
            } else {
                proxy.scrollTo(row)
            }
        }
        if tracksRegion || reduceMotion { scroll() } else { withAnimation(Motion.rowHover, scroll) }
    }
}

/// A line of quiet text in a list, at x 20 on black, for empty and waiting states.
struct SettingsNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text3)
            .lineLimit(1)
            .padding(.horizontal, SettingsGrid.pad)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.rowHeight, maxHeight: SettingsMetrics.rowHeight,
                   alignment: .leading)
    }
}

/// A paragraph of quiet text on black, at x 20: a blocked library's message, the search hint.
private struct SettingsParagraph: View {
    let text: String
    var style: TextLevel = Theme.text3

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(style)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 400, alignment: .leading)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.top, SettingsMetrics.sectionGap)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The selection mark, or the space it would take.
struct CheckMark: View {
    let shown: Bool

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Theme.text1)
            .opacity(shown ? 1 : 0)
            .frame(width: SettingsGrid.mark)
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

/// The button on black: raised fill. Primary: white with a black label.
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

// MARK: - Main page

/// Play sounds and the volume in one group that stays put, then the agent by moment grid, a group per
/// bucket, in a list that scrolls when the groups are taller than what is left of the page. The status
/// line sits under the list, so a notice is never scrolled out of sight.
struct SettingsMainPage: View {
    let model: SettingsModel
    let ui: IslandUI

    /// The header over a bucket's rows: the listed agent's own name, else "Other agents".
    static func sectionTitle(_ bucket: String, roster: [AgentDescriptor]) -> String {
        SoundAgent.label(bucket, in: roster)
    }

    var body: some View {
        let buckets = SoundAgent.buckets(model.system.roster)
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                PlaySoundsRow(model: model, ui: ui)
                VolumeRow(model: model)
            }
            .padding(.top, SettingsMetrics.pageInset)
            .padding(.horizontal, SettingsGrid.inset)
            SettingsScrollList(keyRows: { model.slotKeyRows }, reveal: model.reveal, snapshotAtEnd: model.listAtEnd) {
                VStack(spacing: 0) {
                    ForEach(buckets, id: \.self) { bucket in
                        SettingsGroupHeader(title: Self.sectionTitle(bucket, roster: model.system.roster))
                        ForEach(Array(SoundMoment.allCases.enumerated()), id: \.element) { index, moment in
                            SlotRowView(model: model, ui: ui,
                                        row: model.row(for: SoundSlot(bucket: bucket, moment: moment)),
                                        place: RowPlace(index, of: SoundMoment.allCases.count))
                        }
                    }
                }
                .padding(.horizontal, SettingsGrid.inset)
            }
            SettingsStatusLine(model: model)
                .padding(.bottom, model.status.text.isEmpty ? 0 : SettingsMetrics.pageFoot)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct PlaySoundsRow: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let on = model.settings.enabled
        let hot = ui.isHot(.toggleEnabled)
        SettingsRow(height: SettingsMetrics.playRowHeight, place: .first, hot: hot) {
            Text("Play sounds").font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            SettingsSwitch(on: on)
        }
        .contentShape(Rectangle())
        .accessibilityLabel("Play sounds")
        .accessibilityValue(on ? "on" : "off")
        .accessibilityAddTraits(.isToggle)
        .settingsTarget(.toggleEnabled)
    }
}

/// The speaker and readout follow the live strip, and the row dims when Play sounds is off.
private struct VolumeRow: View {
    let model: SettingsModel

    var body: some View {
        let on = model.settings.enabled
        let percent = model.displayVolumePercent
        SettingsRow(height: SettingsMetrics.playRowHeight, place: .last) {
            HStack(spacing: SettingsGrid.gap) {
                Image(systemName: on && percent > 0 ? "speaker.fill" : "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .frame(width: SettingsGrid.mark)
                    .accessibilityHidden(true)
                SettingsDragStrip(fraction: model.displayVolume, onDrag: model.dragVolume)
                    .frame(height: 24)
                    .accessibilityLabel("Volume")
                    .accessibilityValue("\(percent) percent")
                Text("\(percent)%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(percent == 0 ? Theme.text1 : Theme.text2)
                    .frame(width: 34, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            .opacity(on ? 1 : 0.4)
        }
    }
}

/// One moment of one agent: its dot, the moment, the sound with where it came from, a chevron. The
/// mark column is the play target; the rest of the row opens the picker or resumes its draft.
/// Highlighted, the dot gives way to a play disc.
private struct SlotRowView: View {
    let model: SettingsModel
    let ui: IslandUI
    let row: SlotRow
    let place: RowPlace

    var body: some View {
        let editHot = ui.isHot(.editSlot(row.slot))
        let playHot = ui.isHot(.playSlot(row.slot))
        let hot = editHot || playHot
        // A silent slot has nothing to play: it keeps its dot and its mark column is part of the row.
        let silent = model.settings.choice(bucket: row.slot.bucket, moment: row.slot.moment) == .none
        SettingsRow(place: place, hot: hot, ruleFrom: SettingsGrid.markEdge) {
            mark(showsPlay: (hot || model.keyFocus == .editSlot(row.slot)) && !silent, playHot: playHot)
            Text(row.moment)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text2)
                .frame(width: SettingsGrid.label, alignment: .leading)
                .padding(.leading, SettingsGrid.gap)
            TitleMeta(title: row.sound, meta: row.detail,
                      titleStyle: silent ? Theme.text3 : Theme.text1,
                      metaStyle: row.missing ? Theme.text1 : SettingsText.tertiary(hot: hot))
                .padding(.leading, SettingsGrid.gap)
            Spacer(minLength: 8)
            if let draftLabel = row.draftLabel {
                Text(draftLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                    .fixedSize()
                    .padding(.trailing, SettingsGrid.gap)
            }
            SettingsChevron()
        }
        .contentShape(Rectangle())
        .accessibilityLabel(row.label(in: model.system.roster))
        .settingsTarget(.editSlot(row.slot))
        .overlay(alignment: .leading) {
            if !silent {
                let agent = SoundAgent.label(row.slot.bucket, in: model.system.roster)
                // The mark column, x 10 to 44, is the play target; it is registered after the row so
                // it is the smaller frame under the pointer.
                Color.clear
                    .frame(width: SettingsGrid.markEdge - SettingsGrid.inset, height: SettingsMetrics.rowHeight)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Check \(agent) \(row.moment) sound")
                    .settingsTarget(.playSlot(row.slot))
            }
        }
    }

    private func mark(showsPlay: Bool, playHot: Bool) -> some View {
        ZStack {
            if showsPlay {
                Circle().fill(Theme.fillHover).frame(width: 22, height: 22)
                HoverDisc(hot: playHot).frame(width: 22, height: 22)
                Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(Theme.text1)
            } else {
                SettingsDot(color: SettingsTint.moment(row.slot.moment))
            }
        }
        .frame(width: SettingsGrid.mark)
    }
}

// MARK: - Picker

struct SettingsPickerPage: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        Group {
            if let deletion = model.clipDeletion {
                ClipDeletionView(ui: ui, model: model, deletion: deletion)
            } else {
                picker
            }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    private var picker: some View {
        VStack(spacing: 0) {
            if model.showsSegments { PickerTabsRow(model: model, ui: ui, slot: slot) }
            FilterFieldRow(model: model, ui: ui).padding(.top, model.showsSegments ? SettingsMetrics.sectionGap : 0)
            if model.tab == .files, model.canResetSavedClip(in: slot) {
                let reset = SettingsAction.resetSlot(slot)
                ChoiceRow(ui: ui, title: "Reset this alert to default", selected: false, action: reset,
                          focused: model.keyFocus == reset, preview: .defaultSound) {
                    EmptyView()
                }
                .padding(.top, SettingsMetrics.sectionGap)
            }
            PickerList(model: model, ui: ui, slot: slot)
                .id(slot)
                .id(model.query)
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .clipped()
                .scrollRegionViewport(.subMode)
                .padding(.top, SettingsMetrics.sectionGap)
            Group {
                if model.status.text.isEmpty, let focus = model.keyFocus, isAssignable(focus) {
                    HStack {
                        Text("Space  Preview")
                        Spacer()
                        Text("Return  Use for \(SettingsRows.context(slot, roster: model.system.roster))")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .padding(.horizontal, SettingsGrid.pad)
                } else {
                    SettingsStatusLine(model: model)
                }
            }
            .padding(.bottom, SettingsMetrics.pageFoot)
            .layoutPriority(1)
        }
    }

    private func isAssignable(_ action: SettingsAction) -> Bool {
        switch action {
        case .choose, .resetSlot: true
        default: false
        }
    }
}

private struct ClipDeletionView: View {
    let ui: IslandUI
    let model: SettingsModel
    let deletion: SavedClipDeletion

    private var assignments: [String] {
        deletion.assignments.map { SettingsRows.clipAssignment($0, roster: model.system.roster) }
    }

    var body: some View {
        let cancel = SettingsAction.cancelClipDeletion
        let confirm = SettingsAction.confirmClipDeletion(deletion.clip.id)
        let retry = model.clipDeletionFailure?.isRetry == true
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .vertical) {
                details.fixedSize(horizontal: false, vertical: true)
                ScrollView { details }
            }
            if let failure = model.clipDeletionFailure {
                Text(failure.message)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text1)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            HStack(spacing: 8) {
                Spacer()
                SettingsSmallPrimaryButton(label: "Cancel", hot: ui.isHot(cancel) || model.keyFocus == cancel)
                    .settingsTarget(cancel)
                    .modifier(MovesVoiceOverHere())
                SettingsGroupButton(label: retry ? "Retry Delete" : "Delete Clip", hot: ui.isHot(confirm))
                    .overlay {
                        if model.keyFocus == confirm {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Theme.text2, lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel(retry
                        ? "Retry deleting Bellhop’s copy of \(deletion.clip.name)"
                        : "Delete Bellhop’s copy of \(deletion.clip.name)")
                    .accessibilityHint(assignments.isEmpty
                        ? "No alerts use this clip."
                        : "Returns these alerts to their defaults. \(assignments.joined(separator: ", "))")
                    .settingsTarget(confirm)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.fillRaised))
        .padding(.bottom, SettingsMetrics.pageFoot)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Delete saved clip?")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text1)
                .accessibilityAddTraits(.isHeader)
            Text(deletion.clip.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.text1)
            Text("This deletes Bellhop’s saved copy and keeps the original source.")
                .foregroundStyle(Theme.text2)
            if deletion.assignments.isEmpty {
                Text("No alerts use this clip.").foregroundStyle(Theme.text2)
            } else {
                Text("These alerts will return to their defaults.").foregroundStyle(Theme.text2)
                ForEach(deletion.assignments, id: \.self) { slot in
                    Text(SettingsRows.clipAssignment(slot, roster: model.system.roster))
                        .foregroundStyle(Theme.text1)
                }
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PickerTabsRow: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        SettingsSegmentedTrack {
            ForEach(model.tabs) { item in
                let selected = item.tab == model.tab
                SettingsSegment(title: item.title, selected: selected, hot: ui.isHot(.tab(item.tab)))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .settingsTarget(.tab(item.tab))
            }
        }
    }
}

/// The one text field: it filters the lists as you type, and in Search it is the term.
private struct FilterFieldRow: View {
    let model: SettingsModel
    let ui: IslandUI
    @Environment(\.bellhopSnapshot) private var snapshot

    private var placeholder: String {
        switch model.tab {
        case .builtin: "Filter sounds"
        case .files: "Filter clips"
        case .library(let id): libraryPlaceholder(id)
        case .search: "Search Apple Music"
        }
    }

    private func libraryPlaceholder(_ id: String) -> String {
        model.libraryState(id).showsPlaylists ? "Filter playlists" : "Filter songs"
    }

    private func submit() {
        if model.tab == .search {
            model.perform(.submitSearch)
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
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fillRaised))
    }

    @ViewBuilder
    private var field: some View {
        if snapshot {
            let empty = model.query.isEmpty
            Text(empty ? placeholder : model.query)
                .font(.system(size: 13))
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
        case .library(let id): LibraryList(model: model, ui: ui, slot: slot, libraryID: id)
        case .search: SearchResultsList(model: model, ui: ui, slot: slot)
        }
    }
}

// MARK: Built-in

/// The name, Play and any trailing controls each have their own target.
private struct ChoiceRow<Trailing: View>: View {
    let ui: IslandUI
    let title: String
    var meta: String = ""
    var selected: Bool?
    let action: SettingsAction
    var focused = false
    var preview: SoundPickerPreview?
    var muted = false
    var extraHot: [SettingsAction] = []
    var note: String?
    var place: RowPlace = .only
    var accessibilityDetail: String = ""
    @ViewBuilder var trailing: Trailing
    @Environment(\.islandPerform) private var perform

    var body: some View {
        let play = preview.map(SettingsAction.previewPicker)
        let playHot = play.map { ui.isHot($0) } ?? false
        let hot = focused || ui.isHot(action) || playHot || extraHot.contains { ui.isHot($0) }
        SettingsRow(place: place, hot: hot, ruleFrom: selected == nil ? SettingsGrid.marginEdge : SettingsGrid.markEdge) {
            HStack(spacing: 0) {
                if let selected {
                    CheckMark(shown: selected).padding(.trailing, SettingsGrid.gap)
                }
                TitleMeta(title: title, meta: meta, titleStyle: muted ? Theme.text2 : Theme.text1,
                          metaStyle: SettingsText.tertiary(hot: hot))
                Spacer(minLength: 8)
                if let note { TrailingNote(text: note, hot: hot) }
            }
            .frame(height: SettingsMetrics.rowHeight)
            .contentShape(Rectangle())
            .accessibilityLabel([title, meta, accessibilityDetail].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityAddTraits(selected == true ? .isSelected : [])
            .settingsTarget(action)
            .accessibilityActions {
                if let play { Button("Preview \(title)") { perform?(.settings(play)) } }
                if case .choose(.clip(let id)) = action {
                    Button("Delete saved clip…") { perform?(.settings(.deleteClip(id))) }
                }
            }
            if hot, let play {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .frame(width: 22, height: 22)
                    .background {
                        Circle().fill(Theme.fillControl)
                        HoverDisc(hot: playHot)
                    }
                    .frame(width: 28, height: SettingsMetrics.rowHeight)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Preview \(title)")
                    .settingsTarget(play)
            }
            trailing
        }
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: SettingsGrid.radius, style: .continuous)
                    .strokeBorder(Theme.text3, lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .id(action)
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
                          action: .choose(.none), focused: model.keyFocus == .choose(.none), place: .first) { EmptyView() }
                ChoiceRow(ui: ui, title: "Default", meta: model.defaultName(for: slot),
                          selected: usesDefault, action: .resetSlot(slot), focused: model.keyFocus == .resetSlot(slot),
                          preview: .defaultSound, place: .last) { EmptyView() }
            }
            SettingsList(pickerSlot: slot) {
                let sections = model.toneSections()
                ForEach(sections) { section in
                    SettingsGroupHeader(title: section.title)
                    ForEach(Array(section.tones.enumerated()), id: \.element.id) { index, tone in
                        ToneRow(model: model, ui: ui, slot: slot, tone: tone, place: RowPlace(index, of: section.tones.count))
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
    let place: RowPlace

    var body: some View {
        let choice = SoundChoice.builtin(tone.id)
        let action = SettingsAction.choose(choice)
        let preview = SoundPickerPreview.choice(choice)
        let focused = model.keyFocus == action
        let hot = focused || ui.isHot(action) || ui.isHot(.previewPicker(preview)) || ui.isHot(.clipTone(tone.id))
        // Reading the length opens the file, so only the highlighted row asks.
        let offersClip = hot && model.isLong(tone)
        ChoiceRow(ui: ui, title: tone.name, selected: model.isTicked(choice, in: slot),
                  action: action, focused: focused, preview: preview, extraHot: [.clipTone(tone.id)],
                  note: offersClip || tone.group.isEmpty ? nil : tone.group, place: place) {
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
        SettingsList(pickerSlot: slot) {
            let hot = ui.isHot(.chooseFile)
            SettingsRow(hot: hot, ruleFrom: SettingsGrid.markEdge) {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .frame(width: SettingsGrid.mark)
                Text("Choose a file…").font(.system(size: 13)).foregroundStyle(Theme.text1)
                    .padding(.leading, SettingsGrid.gap)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .settingsTarget(.chooseFile)

            SettingsGroupHeader(title: "Saved clips")
            let clips = model.savedClips()
            ForEach(Array(clips.enumerated()), id: \.element.id) { index, meta in
                SavedClipRow(model: model, ui: ui, slot: slot, meta: meta, place: RowPlace(index, of: clips.count))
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
    let place: RowPlace
    private var store: String? { meta.origin.kind == .preview ? meta.origin.store : nil }

    var body: some View {
        let choice = SoundChoice.clip(meta.id)
        let action = SettingsAction.choose(choice)
        let preview = SoundPickerPreview.choice(choice)
        let focused = model.keyFocus == action
        let extraHot = [.deleteClip(meta.id)] + (store.map { [SettingsAction.openStore($0)] } ?? [])
        let hot = focused || ui.isHot(action) || ui.isHot(.previewPicker(preview)) || extraHot.contains { ui.isHot($0) }
        ChoiceRow(ui: ui, title: meta.name, meta: SettingsRows.sourceDetail(meta.origin),
                  selected: model.isSelected(choice, in: slot), action: action, focused: focused, preview: preview,
                  extraHot: extraHot, note: hot ? nil : String(format: "%.1f s", meta.duration), place: place) {
            if hot {
                if let store {
                    LinkLabel(text: "Listen on Apple Music", hot: ui.isHot(.openStore(store)))
                        .settingsTarget(.openStore(store))
                }
                LinkLabel(text: "Delete Clip…", hot: ui.isHot(.deleteClip(meta.id)))
                    .accessibilityLabel("Delete saved clip \(meta.name)")
                    .settingsTarget(.deleteClip(meta.id))
            }
        }
    }
}

// MARK: Libraries

private struct LibraryList: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot
    let libraryID: String

    var body: some View {
        let state = model.libraryState(libraryID)
        switch state.phase {
        case .idle, .loading:
            SettingsNote(text: "Reading your library…").padding(.horizontal, SettingsGrid.inset)
        case .blocked(let why, let action):
            BlockedLibrary(ui: ui, why: why, action: action)
        case .ready:
            SettingsList(pickerSlot: slot) { libraryRows(state) }
                .id(state.showsPlaylists)
                .id(state.openPlaylist?.id)
        }
    }

    @ViewBuilder
    private func libraryRows(_ state: LibraryState) -> some View {
        if state.showsPlaylists {
            let lists = model.visiblePlaylists(libraryID)
            ForEach(Array(lists.enumerated()), id: \.element.id) { index, list in
                PlaylistRow(ui: ui, list: list, place: RowPlace(index, of: lists.count))
            }
            emptyNote(count: lists.count, state)
        } else {
            let songs = model.visibleSongs(libraryID)
            if state.openPlaylist == nil {
                // A filter narrows the songs; the playlists are another list, and a library with none has no row.
                if model.showsFixedRows, !state.playlists.isEmpty { PlaylistsEntry(ui: ui, count: state.playlists.count) }
                SettingsGroupHeader(title: "Songs")
            }
            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                let action = SettingsAction.librarySong(song.id)
                ChoiceRow(ui: ui, title: song.title, meta: song.artist, action: action,
                          focused: model.keyFocus == action, preview: .song(song.id),
                          muted: state.noPreview.contains(song.id), note: model.songNote(libraryID, song),
                          place: RowPlace(index, of: songs.count)) { EmptyView() }
            }
            emptyNote(count: songs.count, state)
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

/// The group of one row that opens Playlists: the number of them in secondary, then a chevron.
/// It scrolls with the songs, so a click on it while scrolled out of view does nothing.
private struct PlaylistsEntry: View {
    let ui: IslandUI
    let count: Int

    var body: some View {
        let hot = ui.isHot(.libraryPlaylists)
        SettingsRow(hot: hot) {
            Text("Playlists").font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            // The count is known once Playlists has been read.
            if count > 0 { Text("\(count)").font(.system(size: 13).monospacedDigit()).foregroundStyle(Theme.text2) }
            SettingsChevron().padding(.leading, 8)
        }
        .contentShape(Rectangle())
        .accessibilityLabel("Playlists")
        .accessibilityValue(count > 0 ? "\(count)" : "")
        .settingsTarget(.libraryPlaylists)
    }
}

private struct BlockedLibrary: View {
    let ui: IslandUI
    let why: String
    let action: LibraryAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsParagraph(text: why, style: Theme.text2)
            if let action {
                QuietButton(label: action.label, hot: ui.isHot(.libraryAction(action.id)))
                    .settingsTarget(.libraryAction(action.id))
                    .padding(.horizontal, SettingsGrid.inset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PlaylistRow: View {
    let ui: IslandUI
    let list: LibraryPlaylist
    let place: RowPlace

    var body: some View {
        let hot = ui.isHot(.libraryPlaylist(list.id))
        SettingsRow(place: place, hot: hot) {
            TitleMeta(title: list.name)
            Spacer(minLength: 8)
            Text("\(list.count)").font(.system(size: 13).monospacedDigit()).foregroundStyle(Theme.text2)
            SettingsChevron().padding(.leading, 8)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(list.name)
        .accessibilityValue("\(list.count)")
        .settingsTarget(.libraryPlaylist(list.id))
    }
}

// MARK: Search

private struct SearchResultsList: View {
    let model: SettingsModel
    let ui: IslandUI
    let slot: SoundSlot

    var body: some View {
        let search = model.search
        SettingsList(pickerSlot: slot) {
            switch search.phase {
            case .idle:
                SettingsParagraph(text: SettingsRows.searchHint)
            case .searching:
                SettingsNote(text: "Searching…")
            case .failed:
                EmptyView()  // the error is in the status line; no list note, no stale results
            case .done:
                if search.results.isEmpty {
                    SettingsNote(text: "No previews for “\(search.term)”")
                } else {
                    SettingsGroupHeader(title: "Apple Music previews")
                    ForEach(Array(search.results.enumerated()), id: \.element.id) { index, track in
                        let action = SettingsAction.searchResult(track.id)
                        let meta = [track.artist, track.album ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                        ChoiceRow(ui: ui, title: track.title, meta: meta, action: action,
                                  focused: model.keyFocus == action, preview: .track(track.id),
                                  note: search.downloading == track.id ? "Downloading…" : nil,
                                  place: RowPlace(index, of: search.results.count),
                                  accessibilityDetail: "Apple Music preview") { EmptyView() }
                    }
                }
            }
        }
    }
}

// MARK: - The island around it

/// What the island's surface wraps: `SettingsView` for the model at its page's size.
struct SettingsIslandPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        SettingsView(ui: ui).environment(\.settingsModel, model)
    }
}

/// Content inside the island's surface at a settings page's size: what the snapshots and the render
/// tests draw, and what the island shows once the controller mounts the view. The shadow is drawn
/// on the flattened island, so it is one shadow and not one under every element: a white tile
/// stays white under its own glyph.
struct SettingsIslandFrame<Content: View>: View {
    let ui: IslandUI
    var route: SettingsRoute? = .main
    var pageHeight: CGFloat? = nil
    var appearancePreview: AppearancePreferences? = nil
    @ViewBuilder let content: Content

    var body: some View {
        let size = SettingsView.bodySize(notch: ui.notch, pageHeight: pageHeight ?? SettingsLayout.height(for: route))
        content
            .modifier(IslandSurface(size: size, mode: .expanded, housing: ui.cameraHousing,
                                    preferences: appearancePreview ?? ui.appearance.preferences))
            .coordinateSpace(name: IslandSpace.name)
    }
}

extension SettingsIslandFrame where Content == SettingsIslandPage {
    init(model: SettingsModel, ui: IslandUI) {
        self.init(ui: ui, route: model.route, pageHeight: model.pageHeight,
                  appearancePreview: model.route == .appearance ? model.appearancePreview : nil) {
            SettingsIslandPage(model: model, ui: ui)
        }
    }
}

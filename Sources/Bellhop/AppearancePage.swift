import SwiftUI

struct AppearancePage: View {
    let model: SettingsModel
    let ui: IslandUI
    @Environment(\.contrastIncreased) private var increasedContrast

    private var saved: AppearancePreferences { model.appearance.preferences }
    private var preview: AppearancePreferences { model.appearancePreview }
    private var hasGradient: Bool { preview.gradientStops != nil }
    private var contrastFallback: Bool { increasedContrast && hasGradient }

    var body: some View {
        SettingsList(tracksRegion: true) {
            VStack(spacing: 0) {
                previewPicker
                AppearancePreview(mode: model.appearancePreviewMode, preferences: preview, notch: ui.notch,
                                  housing: ui.cameraHousing, contrastFallback: contrastFallback)
                if contrastFallback {
                    Text("Increase Contrast keeps the island black")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, SettingsGrid.pad)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
                section("Palette").padding(.top, 8)
                SettingsRow(height: 62) {
                    ForEach(AppearancePreferences.Palette.allCases, id: \.self) { palette in
                        swatch(palette)
                    }
                }
                .id(AppearanceScrollAnchor.palette)
                if let draft = model.customGradientDraft {
                    section("Custom gradient", value: "Unsaved preview").padding(.top, 8)
                    CustomGradientEditor(model: model, ui: ui, draft: draft)
                }
                section("Finish", value: hasGradient ? nil : "Choose a gradient to adjust")
                    .padding(.top, 8)
                SettingsRow(height: 38, place: .first) {
                    ForEach(AppearancePreferences.Finish.allCases, id: \.self) { finish in
                        finishButton(finish)
                    }
                }
                .id(AppearanceScrollAnchor.finish)
                lightRow.id(AppearanceScrollAnchor.light)
                detailPicker.id(AppearanceScrollAnchor.detail)
                footer.padding(.top, 8).id(AppearanceScrollAnchor.reset)
            }
            .padding(.top, SettingsMetrics.pageInset)
            .padding(.horizontal, SettingsGrid.inset)
        }
    }

    private var previewPicker: some View {
        HStack {
            Text("Preview")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            HStack(spacing: 2) {
                ForEach(AppearancePreviewMode.allCases, id: \.self) { mode in
                    let action = SettingsAction.appearance(.preview(mode))
                    let selected = model.appearancePreviewMode == mode
                    Text(mode.rawValue)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.text1 : Theme.text2)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(HoverFill(hot: selected || ui.isHot(action)))
                        .overlay { focusRing(action) }
                        .contentShape(Rectangle())
                        .settingsTarget(action)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(2)
            .background(Theme.fillWindow, in: RoundedRectangle(cornerRadius: 9))
        }
        .padding(.horizontal, SettingsGrid.pad)
        .padding(.bottom, 6)
        .id(AppearanceScrollAnchor.preview)
    }

    private func section(_ title: String, value: String? = nil) -> some View {
        HStack {
            Text(title).accessibilityAddTraits(.isHeader)
            Spacer()
            if let value { Text(value).fontWeight(.regular) }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, SettingsGrid.pad)
        .frame(height: SettingsMetrics.sectionHeaderHeight)
    }

    private func swatch(_ palette: AppearancePreferences.Palette) -> some View {
        let selected = saved.palette == palette
        let action = SettingsAction.appearance(.palette(palette))
        let stops = Theme.gradientStops(for: palette, custom: preview.customStops)
        return VStack(spacing: 4) {
            ZStack {
                Circle().fill(.linearGradient(colors: stops.map {
                    [Color(hex: $0.light), Color(hex: $0.base), Color(hex: $0.shadow)]
                } ?? [Theme.fillStrong, Theme.surface], startPoint: .topLeading, endPoint: .bottomTrailing))
                Circle().strokeBorder(Theme.hairline)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.text1)
                        .frame(width: 17, height: 17)
                        .background(Theme.surface, in: Circle())
                } else if palette == .classic || palette == .focus {
                    Image(systemName: palette == .classic ? "circle.lefthalf.filled" : "moon.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.text2)
                }
            }
            .frame(width: 25, height: 25)
            .overlay {
                if selected { Circle().strokeBorder(Theme.text1).padding(-3) }
            }
            Text(palette.title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.text1 : Theme.text2)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(HoverFill(hot: ui.isHot(action)))
        .overlay { focusRing(action) }
        .contentShape(Rectangle())
        .settingsTarget(action)
        .accessibilityLabel(palette.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func finishButton(_ finish: AppearancePreferences.Finish) -> some View {
        let action = SettingsAction.appearance(.finish(finish))
        let selected = hasGradient && preview.finish == finish
        let label = HStack(spacing: 5) {
            Image(systemName: "checkmark").opacity(selected ? 1 : 0).accessibilityHidden(true)
            Text(finish.title)
        }
        .font(.system(size: 12, weight: selected ? .semibold : .medium))
        .foregroundStyle(!hasGradient ? Theme.text3 : selected ? Theme.text1 : Theme.text2)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background(HoverFill(hot: selected || ui.isHot(action)))
        .overlay { focusRing(action) }
        if hasGradient {
            label.settingsTarget(action).accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            label.accessibilityHidden(true)
        }
    }

    private var lightRow: some View {
        let light = model.appearancePreview.light.rawValue
        let range = AppearancePreferences.Light.range
        let fraction = Double(light - range.lowerBound) / Double(range.upperBound - range.lowerBound)
        return SettingsRow(height: 44, place: .last) {
            Text("Light")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hasGradient ? Theme.text1 : Theme.text3)
            Spacer(minLength: 18)
            lightStep(.dim, symbol: "minus", label: "Decrease light")
            Group {
                if hasGradient {
                    SettingsDragStrip(fraction: fraction, onDrag: model.dragAppearanceLight)
                } else {
                    StripTrack(fraction: fraction).opacity(0.45)
                }
            }
            .frame(width: 230, height: 28)
            .accessibilityHidden(true)
            lightStep(.brighten, symbol: "plus", label: "Increase light")
            Text("\(light)%")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(hasGradient ? Theme.text2 : Theme.text3)
                .frame(width: 40, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func lightStep(_ direction: AppearanceAction, symbol: String, label: String) -> some View {
        let action = SettingsAction.appearance(direction)
        let icon = Image(systemName: symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(hasGradient ? Theme.text1 : Theme.text3)
            .frame(width: 31, height: 30)
            .background(HoverFill(hot: ui.isHot(action)))
            .overlay { focusRing(action) }
        if hasGradient {
            icon.accessibilityLabel(label)
                .accessibilityValue("\(model.appearancePreview.light.rawValue) percent")
                .settingsTarget(action)
        } else {
            icon.accessibilityHidden(true)
        }
    }

    private var footer: some View {
        let action = SettingsAction.appearance(.reset)
        return HStack(spacing: 10) {
            if model.customGradientDraft == nil { SettingsStatusLine(model: model) }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "arrow.counterclockwise").accessibilityHidden(true)
                Text("Reset")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.text1)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(HoverFill(hot: ui.isHot(action) || model.keyFocus == action))
            .overlay { focusRing(action) }
            .accessibilityLabel("Reset appearance")
            .settingsTarget(action)
        }
    }

    private var detailPicker: some View {
        VStack(spacing: 0) {
            section("Session detail").padding(.top, 8)
            SettingsRow(height: 38) {
                ForEach(AppearancePreferences.Detail.allCases, id: \.self) { detail in
                    let action = SettingsAction.appearance(.detail(detail))
                    let selected = saved.detail == detail
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark").opacity(selected ? 1 : 0).accessibilityHidden(true)
                        Text(detail.rawValue.capitalized)
                    }
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Theme.text1 : Theme.text2)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(HoverFill(hot: selected || ui.isHot(action)))
                    .overlay { focusRing(action) }
                    .settingsTarget(action)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private func focusRing(_ action: SettingsAction) -> some View {
        if model.keyFocus == action {
            RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.text1, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
    }
}

struct AppearancePreview: View {
    let mode: AppearancePreviewMode
    let preferences: AppearancePreferences
    let notch: CGSize
    let housing: CGSize
    let contrastFallback: Bool
    @State private var ui = IslandUI()
    private static let sampleDate = Date(timeIntervalSince1970: 1_800_000_000)

    private static let samples: [AgentSession] = [
        sample("claude", title: "Refine the navigation", folder: "studio", phase: .working),
        sample("codex", title: "Review the settings layout", folder: "design", phase: .yourTurn),
    ]
    private static let sampleReadouts = SessionReadout.make(samples, now: sampleDate.addingTimeInterval(12), home: "/")

    private static let question: AgentSession = {
        var session = sample("claude", title: "Refine the navigation", folder: "studio", phase: .attention)
        session.attention = Attention(kind: .question, title: "Navigation", detail: "Which tab should open first?")
        session.tty = "/dev/ttys001"
        return session
    }()

    var body: some View {
        let appearance = contrastFallback ? "Black with Increase Contrast" : preferences.palette.title
        let expandedWidth: CGFloat = 424
        let layouts = zip(Self.samples, Self.sampleReadouts).map {
            SessionRowLayout($0.0, readout: $0.1, detail: preferences.detail,
                             width: expandedWidth - 24, showsDisclosure: false)
        }
        let expandedSize = CGSize(width: expandedWidth, height: notch.height + 8 + layouts.reduce(0) { $0 + $1.height })
        let peekUI = makePeekUI()
        let peekSize = Metrics.bodySize(.peek, peekUI, [Self.question], [])
        Group {
            switch mode {
            case .expanded:
                expandedSample(layouts: layouts)
                    .environment(\.bellhopAnimate, false)
                    .modifier(IslandSurface(size: expandedSize, mode: .expanded, housing: housing,
                                            preferences: preferences))
            case .peek:
                PeekView(session: Self.question, sessions: [Self.question], ui: peekUI,
                         referenceDate: Self.sampleDate.addingTimeInterval(12))
                    // Freeze the sample fuse while the user edits. The surface still inherits motion.
                    .environment(\.bellhopSnapshot, true)
                    .environment(\.bellhopAnimate, false)
                    .modifier(IslandSurface(size: peekSize, mode: .peek, housing: housing, preferences: preferences))
            }
        }
        .environment(\.islandPerform, nil)
        .transformPreference(TargetFramesKey.self) { $0 = [] }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(mode.rawValue) sample")
        .accessibilityValue("\(appearance), \(sampleDescription)")
        .frame(maxWidth: .infinity)
        .frame(height: max(expandedSize.height, peekSize.height), alignment: .top)
        .background(Theme.fillWindow.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: SettingsGrid.radius))
    }

    private var sampleDescription: String {
        switch mode {
        case .expanded: "\(preferences.detail.rawValue.capitalized) detail, Claude Code working, Codex finished"
        case .peek: "Claude Code asking which tab should open first"
        }
    }

    private func expandedSample(layouts: [SessionRowLayout]) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notch.height)
            VStack(spacing: 0) {
                ForEach(Array(Self.samples.enumerated()), id: \.element.id) { index, session in
                    SessionListRow(session: session, readout: Self.sampleReadouts[index], ui: ui,
                                   layout: layouts[index], showsDivider: index > 0, previewPreferences: preferences)
                }
            }
            .modifier(GlanceSectionBacking())
        }
        .padding(.horizontal, 12)
    }

    private func makePeekUI() -> IslandUI {
        let sample = IslandUI()
        sample.mode = .peek
        sample.notch = notch
        sample.hasNotch = housing != .zero
        sample.peekID = Self.question.id
        return sample
    }

    private static func sample(_ agent: String, title: String, folder: String, phase: Phase) -> AgentSession {
        var session = AgentSession(id: "appearance-preview-\(agent)", at: sampleDate)
        session.agent = agent
        session.title = title
        session.cwd = "/Projects/\(folder)"
        session.phase = phase
        session.model = agent == "codex" ? "gpt-6.2-sol" : "claude-sonnet-4-6"
        if phase == .working { session.tool = ToolActivity(name: "Edit", summary: "Navigation.swift") }
        return session
    }
}

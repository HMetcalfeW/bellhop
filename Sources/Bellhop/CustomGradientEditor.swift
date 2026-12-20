import SwiftUI

struct CustomGradientEditor: View {
    let model: SettingsModel
    let ui: IslandUI
    let draft: CustomGradientDraft
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(height: SettingsLayout.customGradientFields, place: .first) {
                HStack(spacing: 12) {
                    ForEach(CustomGradientStop.allCases, id: \.self) { stop in
                        colorField(stop)
                    }
                }
            }
            SettingsRow(height: SettingsLayout.customGradientActions, place: .last) {
                if model.status.isError {
                    Text(model.status.text)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text1)
                } else {
                    Text(draft.canApply ? "Six hex digits per color" : "Enter six hex digits (0–9, A–F)")
                        .font(.system(size: 11))
                        .foregroundStyle(draft.canApply ? Theme.text2 : Theme.text1)
                }
                Spacer(minLength: 6)
                editorButton("Reset colors", .resetCustomColors)
                editorButton("Cancel", .cancelCustom)
                editorButton("Apply", .applyCustom, enabled: draft.canApply)
            }
            .id(AppearanceScrollAnchor.customActions)
        }
    }

    private func colorField(_ stop: CustomGradientStop) -> some View {
        let action = SettingsAction.appearance(.customColor(stop))
        let focused = model.customFieldFocus == stop || model.keyFocus == action
        return VStack(alignment: .leading, spacing: 3) {
            Text(stop.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text2)
                .accessibilityHidden(true)
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(hex: draft.swatch(stop)))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.hairline) }
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                if snapshot {
                    Text(draft.input(stop))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    SearchField(
                        text: Binding(get: { model.customGradientDraft?.input(stop) ?? "" },
                                      set: { model.editCustomGradientColor(stop, $0) }),
                        placeholder: "#RRGGBB",
                        onSubmit: { model.focusCustomGradientColor(stop, focused: false) },
                        onFocus: { model.focusCustomGradientColor(stop, focused: $0) },
                        accessibleName: "\(stop.title) sRGB hex",
                        requestedFocus: model.customFieldFocus == stop
                    )
                    .frame(height: 20)
                    .nativeRegion(.text)
                }
                if !draft.isValid(stop) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text1)
                        .accessibilityLabel("\(stop.title) requires six hex digits")
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 25)
            .background(Theme.fillControl, in: RoundedRectangle(cornerRadius: 6))
            .overlay { outline(focused, radius: 6) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(AppearanceScrollAnchor.customColor(stop))
    }

    @ViewBuilder
    private func editorButton(_ title: String, _ control: AppearanceAction, enabled: Bool = true) -> some View {
        let action = SettingsAction.appearance(control)
        let label = Text(title)
            .font(.system(size: 12, weight: control == .applyCustom ? .semibold : .medium))
            .foregroundStyle(enabled ? Theme.text1 : Theme.text3)
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(HoverFill(hot: enabled && ui.isHot(action)))
            .overlay { outline(enabled && model.keyFocus == action, radius: 8) }
        if enabled {
            label.settingsTarget(action)
        } else {
            label.accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func outline(_ focused: Bool, radius: CGFloat) -> some View {
        if focused {
            RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.text1, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
    }
}

import SwiftUI

// The clip editor: the part of a sound to keep. The waveform shows the 30 s viewport with the
// selected window framed; drags go straight to the model through transparent AppKit strips.

struct ClipEditorView: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        if let draft = model.draft {
            ClipEditorPage(model: model, ui: ui, draft: draft)
        } else {
            Color.clear
        }
    }
}

private struct ClipEditorPage: View {
    let model: SettingsModel
    let ui: IslandUI
    let draft: ClipDraft

    var body: some View {
        VStack(spacing: 0) {
            ClipHeading(ui: ui, draft: draft, focus: model.keyFocus)
            if let error = draft.error {
                ClipErrorBox(message: error.message)
            } else {
                waveformGroup.padding(.top, SettingsMetrics.sectionGap)
                controlsGroup.padding(.top, SettingsMetrics.sectionGap)
                ClipButtons(ui: ui, draft: draft, focus: model.keyFocus)
                    .padding(.top, SettingsMetrics.sectionGap)
                SettingsStatusLine(model: model)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.bottom, SettingsMetrics.pageFoot)
        .padding(.horizontal, SettingsGrid.inset)
    }

    /// One group: the overview of a long source, the waveform, and the time line under it.
    private var waveformGroup: some View {
        VStack(spacing: 0) {
            if draft.showsOverview {
                SettingsRow(height: SettingsMetrics.overviewHeight, place: .first, ruleFrom: nil) {
                    OverviewStrip(model: model, draft: draft).frame(height: SettingsMetrics.overviewHeight - 8)
                }
            }
            SettingsRow(height: SettingsMetrics.waveformHeight, place: draft.showsOverview ? .middle : .first,
                        ruleFrom: nil, padded: false) {
                WaveformView(model: model, draft: draft)
            }
            SettingsRow(height: SettingsMetrics.readoutHeight, place: .last, ruleFrom: nil) {
                ClipTimeLine(draft: draft)
            }
        }
    }

    private var controlsGroup: some View {
        VStack(spacing: 0) {
            StripRow(model: model, control: .length, label: "Length", value: String(format: "%.2f s", draft.spec.length),
                     fraction: draft.lengthFraction, onDrag: model.dragLength, place: .first)
            StripRow(model: model, control: .fade, label: "Fade", value: String(format: "%.2f s", draft.spec.fade),
                     fraction: draft.fadeFraction, onDrag: model.dragFade, place: .last)
        }
    }
}

/// The track over its artist and source, or a file's own name in mono; for a preview, the link
/// back to Apple Music at the trailing edge.
private struct ClipHeading: View {
    let ui: IslandUI
    let draft: ClipDraft
    let focus: SettingsAction?

    var body: some View {
        let heading = SettingsRows.heading(draft)
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(heading.title)
                    .font(heading.isFileName ? Theme.mono(12.5, .medium) : .system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                Text(heading.meta)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if draft.error == nil, draft.isPreview, let link = draft.storeLink {
                LinkLabel(text: "Listen on Apple Music", hot: ui.isHot(.openStore(link)))
                    .clipFocusRing(focus == .openStore(link))
                    .settingsTarget(.openStore(link))
                    .padding(.trailing, -6)
            }
        }
        .padding(.horizontal, SettingsGrid.pad)
        .frame(height: SettingsMetrics.titleHeight)
    }
}

private struct ClipErrorBox: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text1)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.top, SettingsMetrics.sectionGap)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Waveform

private struct WaveformView: View {
    let model: SettingsModel
    let draft: ClipDraft
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            Canvas { ctx, size in drawWaveform(&ctx, size) }
            if draft.loadingWaveform {
                Text("Reading…").font(.system(size: 11)).foregroundStyle(Theme.text3)
            }
        }
        .overlay {
            if !snapshot { DragStrip(onDrag: model.dragWindow).nativeRegion(.drag).accessibilityHidden(true) }
        }
        .clipFocusRing(model.keyFocus == .clipControl(.start), inset: 2)
        .clipAdjustment(model, control: .start, label: "Start",
                        value: String(format: "%.2f seconds", draft.spec.start))
    }

    private func drawWaveform(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let increased = contrast == .increased
        let inside = Theme.text1.color(increased: increased)
        let outside = Theme.text4.color(increased: increased)
        let pitch: CGFloat = 4
        let count = max(1, Int(size.width / pitch))
        let columns = draft.columns(count)
        let w = draft.windowFractions
        let x0 = min(max(w.start, 0), 1) * size.width
        let x1 = min(max(w.end, 0), 1) * size.width
        let window = CGRect(x: x0, y: 0, width: max(0, x1 - x0), height: size.height)
        // Until the peaks arrive the well holds only "Reading…".
        guard !draft.loadingWaveform else { return }
        if x1 > x0 {
            ctx.fill(Path(roundedRect: window.insetBy(dx: 0, dy: 4), cornerRadius: 5, style: .continuous),
                     with: .color(Theme.fillWindow))
        }
        let mid = size.height / 2
        let slot = size.width / CGFloat(count)
        for (i, peak) in columns.enumerated() {
            let x = (CGFloat(i) + 0.5) * slot
            let half = max(1, CGFloat(peak) * (size.height / 2 - 14))
            let lit = x >= x0 && x <= x1
            let bar = Path(roundedRect: CGRect(x: x - 1, y: mid - half, width: 2, height: half * 2), cornerRadius: 1)
            ctx.fill(bar, with: .color(lit ? inside : outside))
        }
        guard x1 > x0 else { return }
        // One object, not two handles: the window moves whole, and Length sets its width.
        let frame = Path(roundedRect: window.insetBy(dx: 0.75, dy: 4.75), cornerRadius: 4.5, style: .continuous)
        ctx.stroke(frame, with: .color(inside), lineWidth: 1.5)
    }
}

/// The viewport's two ends with the selected range between them, under the waveform.
private struct ClipTimeLine: View {
    let draft: ClipDraft

    var body: some View {
        ZStack {
            HStack {
                Text(SettingsRows.clock(draft.viewportStart))
                Spacer(minLength: 0)
                Text(SettingsRows.clock(draft.viewportStart + draft.viewSpan))
            }
            .foregroundStyle(Theme.text3)
            HStack(spacing: 6) {
                Text("Start").foregroundStyle(Theme.text3)
                Text(SettingsRows.range(draft.spec)).foregroundStyle(Theme.text2)
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The whole file in 12 pt, with the 30 s viewport marked; only for sources longer than 30 s.
private struct OverviewStrip: View {
    let model: SettingsModel
    let draft: ClipDraft
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // The strip has no well of its own: the group is its ground, and the viewport the one step above.
        Canvas { ctx, size in draw(&ctx, size) }
        .overlay {
            if !snapshot { DragStrip(onDrag: model.dragOverview).nativeRegion(.drag) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let count = max(1, Int(size.width / 3))
        let slot = size.width / CGFloat(count)
        let v = draft.viewportFractions
        let x0 = min(max(v.start, 0), 1) * size.width
        let x1 = min(max(v.end, 0), 1) * size.width
        ctx.fill(Path(roundedRect: CGRect(x: x0, y: 0, width: max(0, x1 - x0), height: size.height).insetBy(dx: 0, dy: 2),
                      cornerRadius: 4, style: .continuous),
                 with: .color(Theme.fillStrong))
        let bars = Theme.text3.color(increased: contrast == .increased)
        for (i, peak) in draft.columns(count, overview: true).enumerated() {
            let half = max(0.5, CGFloat(peak) * (size.height / 2 - 3))
            let x = (CGFloat(i) + 0.5) * slot
            ctx.fill(Path(CGRect(x: x - 0.75, y: size.height / 2 - half, width: 1.5, height: half * 2)),
                     with: .color(bars))
        }
    }
}

// MARK: - Strips and buttons

/// "Length  ---o---  1.8 s": a 64 pt label column, a drag strip and the value, in a 32 pt row.
private struct StripRow: View {
    let model: SettingsModel
    let control: ClipAdjustment
    let label: String
    let value: String
    let fraction: Double
    let onDrag: (DragPhase, CGFloat) -> Void
    let place: RowPlace

    var body: some View {
        SettingsRow(place: place) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .frame(width: 64, alignment: .leading)
            SettingsDragStrip(fraction: fraction, onDrag: onDrag)
                .frame(height: 24)
                .accessibilityHidden(true)
            Text(value)
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(Theme.text2)
                .frame(width: 56, alignment: .trailing)
        }
        .clipFocusRing(model.keyFocus == .clipControl(control), inset: 2)
        .clipAdjustment(model, control: control, label: label, value: value)
    }
}

private struct ClipButtons: View {
    let ui: IslandUI
    let draft: ClipDraft
    let focus: SettingsAction?

    var body: some View {
        HStack(spacing: 0) {
            QuietButton(glyph: "play.fill", label: "Play", hot: ui.isHot(.playDraft))
                .clipFocusRing(focus == .playDraft)
                .settingsTarget(.playDraft)
            Spacer(minLength: 0)
            Text("← → Adjust  ·  ⇧ Faster  ·  Space Play")
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            QuietButton(label: SettingsRows.useLabel(draft.slot), hot: ui.isHot(.saveDraft), primary: true)
                .clipFocusRing(focus == .saveDraft)
                .settingsTarget(.saveDraft)
        }
        .frame(height: SettingsMetrics.buttonRowHeight)
    }
}

extension View {
    func clipFocusRing(_ focused: Bool, inset: CGFloat = -3, radius: CGFloat = 8) -> some View {
        overlay {
            if focused {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Color.white, lineWidth: 1.5)
                    .padding(inset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    fileprivate func clipAdjustment(_ model: SettingsModel, control: ClipAdjustment,
                                    label: String, value: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: model.adjustClip(control, .increase)
                case .decrement: model.adjustClip(control, .decrease)
                @unknown default: break
                }
            }
    }
}

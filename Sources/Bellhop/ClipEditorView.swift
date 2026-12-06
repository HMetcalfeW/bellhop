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
            ClipHeading(ui: ui, draft: draft)
            if let error = draft.error {
                ClipErrorBox(message: error.message)
            } else {
                waveformBlock.padding(.top, SettingsMetrics.sectionGap)
                controls.padding(.top, SettingsMetrics.sectionGap)
                ClipButtons(ui: ui, draft: draft).padding(.top, SettingsMetrics.buttonGap)
            }
            // An export error belongs under the button that caused it, not at the foot of the page.
            SettingsStatusLine(model: model).padding(.top, SettingsMetrics.sectionGap)
            Spacer(minLength: 0)
        }
        .padding(.vertical, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    private var waveformBlock: some View {
        VStack(spacing: 0) {
            if draft.showsOverview {
                OverviewStrip(model: model, draft: draft)
                    .frame(height: SettingsMetrics.overviewHeight)
                    .padding(.bottom, SettingsMetrics.sectionGap)
            }
            WaveformView(model: model, draft: draft)
                .frame(height: SettingsMetrics.waveformHeight)
            ClipTimeLine(draft: draft)
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            StripRow(label: "Length", value: String(format: "%.1f s", draft.spec.length),
                     fraction: draft.lengthFraction, onDrag: model.dragLength)
            StripRow(label: "Fade", value: String(format: "%.2f s", draft.spec.fade),
                     fraction: draft.fadeFraction, onDrag: model.dragFade)
        }
    }
}

/// The track over its artist and source, or a file's own name in mono; for a preview, the link
/// back to Apple Music at the trailing edge.
private struct ClipHeading: View {
    let ui: IslandUI
    let draft: ClipDraft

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
            if draft.isPreview, let link = draft.storeLink {
                LinkLabel(text: "Listen on Apple Music", hot: ui.isHot(.openStore(link)))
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
            .font(.system(size: 12))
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
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.fillHover)
            Canvas { ctx, size in drawWaveform(&ctx, size) }
            if draft.loadingWaveform {
                Text("Reading…").font(.system(size: 11)).foregroundStyle(Theme.text3)
            }
        }
        .overlay {
            if !snapshot { DragStrip(onDrag: model.dragWindow).nativeRegion(.drag) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityLabel("Clip window")
        .accessibilityValue(SettingsRows.range(draft.spec))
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
            Text(SettingsRows.range(draft.spec)).foregroundStyle(Theme.text2)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, SettingsGrid.pad)
        .frame(maxWidth: .infinity, minHeight: SettingsMetrics.readoutHeight, maxHeight: SettingsMetrics.readoutHeight)
    }
}

/// The whole file in 12 pt, with the 30 s viewport marked; only for sources longer than 30 s.
private struct OverviewStrip: View {
    let model: SettingsModel
    let draft: ClipDraft
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.fillHover)
            Canvas { ctx, size in draw(&ctx, size) }
        }
        .overlay {
            if !snapshot { DragStrip(onDrag: model.dragOverview).nativeRegion(.drag) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityLabel("Viewport")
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

/// "Length  ---o---  1.8 s": a label, a drag strip and the value.
private struct StripRow: View {
    let label: String
    let value: String
    let fraction: Double
    let onDrag: (DragPhase, CGFloat) -> Void

    var body: some View {
        HStack(spacing: SettingsGrid.gap) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text3)
                .frame(width: 56, alignment: .leading)
            SettingsDragStrip(fraction: fraction, onDrag: onDrag)
                .frame(height: 24)
                .accessibilityLabel(label)
                .accessibilityValue(value)
            Text(value)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(Theme.text2)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, SettingsGrid.pad)
        .frame(height: SettingsMetrics.stripHeight)
    }
}

private struct ClipButtons: View {
    let ui: IslandUI
    let draft: ClipDraft

    var body: some View {
        HStack(spacing: 0) {
            QuietButton(glyph: "play.fill", label: "Play", hot: ui.isHot(.playDraft))
                .settingsTarget(.playDraft)
            Spacer(minLength: 0)
            QuietButton(label: SettingsRows.useLabel(draft.slot), hot: ui.isHot(.saveDraft), primary: true)
                .settingsTarget(.saveDraft)
        }
        .padding(.horizontal, SettingsGrid.pad)
        .frame(height: SettingsMetrics.buttonRowHeight)
    }
}

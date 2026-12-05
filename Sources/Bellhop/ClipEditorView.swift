import SwiftUI

// The clip editor: the part of a sound to keep. The waveform shows the 30 s viewport with the
// selected window tinted; drags go straight to the model through transparent AppKit strips.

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
            ClipTitleLine(ui: ui, draft: draft)
            if let error = draft.error {
                ClipErrorBox(message: error.message)
            } else {
                waveformBlock.padding(.top, 12)
                controls.padding(.top, 8)
                ClipButtons(ui: ui, draft: draft).padding(.top, 18)
            }
            Spacer(minLength: 0)
            SettingsStatusLine(model: model)
        }
        .padding(.vertical, SettingsMetrics.pageInset)
        .padding(.horizontal, 10)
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
            Text(draft.readout)
                .font(Theme.mono(11))
                .foregroundStyle(.white.opacity(0.7))
                .frame(maxWidth: .infinity, minHeight: SettingsMetrics.readoutHeight,
                       maxHeight: SettingsMetrics.readoutHeight, alignment: .center)
        }
    }

    private var controls: some View {
        let tint = SettingsTint.moment(draft.slot.moment)
        return VStack(spacing: 0) {
            StripRow(label: "Length", value: String(format: "%.1f s", draft.spec.length),
                     fraction: draft.lengthFraction, tint: tint, onDrag: model.dragLength)
            StripRow(label: "Fade", value: String(format: "%.2f s", draft.spec.fade),
                     fraction: draft.fadeFraction, tint: tint, onDrag: model.dragFade)
        }
    }
}

/// The file name or "Track, Artist"; for a preview, its label and the link back to Apple Music.
private struct ClipTitleLine: View {
    let ui: IslandUI
    let draft: ClipDraft

    var body: some View {
        HStack(spacing: 10) {
            Text(draft.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
                .layoutPriority(1)
            if draft.isPreview {
                Text("Apple Music preview")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.42))
                    .lineLimit(1)
                if let link = draft.storeLink {
                    let hot = ui.isHot(.openStore(link))
                    Text("Listen on Apple Music")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.mint.opacity(hot ? 1 : 0.8))
                        .underline(hot)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                        .settingsTarget(.openStore(link))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.titleHeight)
    }
}

private struct ClipErrorBox: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 12))
            .foregroundStyle(SettingsTint.coral)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Waveform

private struct WaveformView: View {
    let model: SettingsModel
    let draft: ClipDraft
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        let tint = SettingsTint.moment(draft.slot.moment)
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.05))
            Canvas { ctx, size in drawWaveform(&ctx, size, tint: tint) }
            if draft.loadingWaveform {
                Text("Reading...").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            }
        }
        .overlay {
            if !snapshot { DragStrip(onDrag: model.dragWindow).nativeRegion(.drag) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityLabel("Clip window")
    }

    private func drawWaveform(_ ctx: inout GraphicsContext, _ size: CGSize, tint: Color) {
        let pitch: CGFloat = 4
        let count = max(1, Int(size.width / pitch))
        let columns = draft.columns(count)
        let w = draft.windowFractions
        let x0 = min(max(w.start, 0), 1) * size.width
        let x1 = min(max(w.end, 0), 1) * size.width
        if x1 > x0 {
            ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)), with: .color(tint.opacity(0.14)))
        }
        let mid = size.height / 2
        let slot = size.width / CGFloat(count)
        for (i, peak) in columns.enumerated() {
            let x = (CGFloat(i) + 0.5) * slot
            let half = max(1, CGFloat(peak) * (size.height / 2 - 6))
            let inside = x >= x0 && x <= x1
            let bar = Path(roundedRect: CGRect(x: x - 1, y: mid - half, width: 2, height: half * 2), cornerRadius: 1)
            ctx.fill(bar, with: .color(inside ? tint : .white.opacity(0.28)))
        }
        guard x1 > x0 else { return }
        for x in [x0, x1] {
            ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(tint.opacity(0.9)))
        }
    }
}

/// The whole file in 12 pt, with the 30 s viewport marked; only for sources longer than 30 s.
private struct OverviewStrip: View {
    let model: SettingsModel
    let draft: ClipDraft
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        ZStack {
            Canvas { ctx, size in draw(&ctx, size) }
        }
        .overlay {
            if !snapshot { DragStrip(onDrag: model.dragOverview).nativeRegion(.drag) }
        }
        .accessibilityLabel("Viewport")
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let count = max(1, Int(size.width / 3))
        let slot = size.width / CGFloat(count)
        let v = draft.viewportFractions
        let x0 = min(max(v.start, 0), 1) * size.width
        let x1 = min(max(v.end, 0), 1) * size.width
        ctx.fill(Path(roundedRect: CGRect(x: x0, y: 0, width: max(0, x1 - x0), height: size.height), cornerRadius: 3),
                 with: .color(.white.opacity(0.14)))
        for (i, peak) in draft.columns(count, overview: true).enumerated() {
            let half = max(0.5, CGFloat(peak) * size.height / 2)
            let x = (CGFloat(i) + 0.5) * slot
            ctx.fill(Path(CGRect(x: x - 0.75, y: size.height / 2 - half, width: 1.5, height: half * 2)),
                     with: .color(.white.opacity(0.4)))
        }
    }
}

// MARK: - Strips and buttons

/// "Length  ---o---  1.8 s": a label, a drag strip and the value (a duration, so mono).
private struct StripRow: View {
    let label: String
    let value: String
    let fraction: Double
    let tint: Color
    let onDrag: (DragPhase, CGFloat) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.42))
                .frame(width: 50, alignment: .leading)
            SettingsDragStrip(fraction: fraction, tint: tint, onDrag: onDrag)
                .frame(height: 24)
                .accessibilityLabel(label)
            Text(value)
                .font(Theme.mono(10.5))
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 50, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.stripHeight)
    }
}

private struct ClipButtons: View {
    let ui: IslandUI
    let draft: ClipDraft

    var body: some View {
        let tint = SettingsTint.moment(draft.slot.moment)
        let playHot = ui.isHot(.playDraft)
        let saveHot = ui.isHot(.saveDraft)
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "play.fill").font(.system(size: 9))
                Text("Play").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(playHot ? 0.16 : 0.1)))
            .contentShape(Rectangle())
            .animation(Motion.rowHover, value: playHot)
            .settingsTarget(.playDraft)
            Spacer(minLength: 0)
            Text(SettingsRows.useLabel(draft.slot))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(saveHot ? 0.26 : 0.16)))
                .contentShape(Rectangle())
                .animation(Motion.rowHover, value: saveHot)
                .settingsTarget(.saveDraft)
        }
        .padding(.horizontal, 10)
        .frame(height: SettingsMetrics.buttonRowHeight)
    }
}

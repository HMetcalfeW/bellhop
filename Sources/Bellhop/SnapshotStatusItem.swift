import AppKit
import SwiftUI

/// The display with no camera housing: a plain menu bar with Bellhop's item at the right, and the
/// panel (open, peeking or showing settings) hung under the item the way `DisplayGeometry` places it.
extension Snapshot {
    /// The plain menu bar's height.
    static let plainMenuBar: CGFloat = 24
    /// The canvas width, and the room the clock and the other menu bar extras take at its right.
    private static let statusCanvasWidth: CGFloat = 760
    private static let statusExtrasWidth: CGFloat = 150

    /// Which part of the panel a status item shot draws under the item.
    private enum StatusPanel {
        case none
        case island(store: SessionStore, history: HistoryStore, mode: IslandMode, peek: String?, notices: [StatusNotice] = [])
        case settings(SettingsModel)
    }

    @MainActor static func writeStatusItemShots(_ out: URL, full: SessionStore, recent: HistoryStore, now: Date) {
        func url(_ name: String) -> URL { out.appendingPathComponent("\(name).png") }
        let idle = StatusItemContent.make([], now: now)
        let active = StatusItemContent.make(full.ordered, now: now)
        let pendingUpdate = StatusItemContent.make(full.ordered, now: now, pendingUpdate: updateOffer)
        writeStatusItemShot(url("16-status-item-idle"), content: idle, panel: .none, now: now)
        writeStatusItemShot(url("16-status-item-needs-you"), content: active, panel: .none, now: now)
        writeStatusItemShot(url("16-status-item-panel"), content: active,
                            panel: .island(store: full, history: recent, mode: .expanded, peek: nil), now: now)
        writeStatusItemShot(url("16-status-item-update-idle"),
                            content: StatusItemContent.make([], now: now, pendingUpdate: updateOffer), panel: .none, now: now)
        writeStatusItemShot(url("16-status-item-notice"),
                            content: pendingUpdate,
                            panel: .island(store: full, history: recent, mode: .expanded, peek: nil,
                                           notices: [updateNotice(.available(updateOffer))]), now: now)
        writeStatusItemShot(url("16-status-item-peek"), content: active,
                            panel: .island(store: full, history: recent, mode: .peek, peek: "d2"), now: now)
        writeStatusItemShot(url("16-status-item-settings"), content: active,
                            panel: .settings(SettingsModel.demo(SettingsDemoState.main)), now: now)
    }

    @MainActor private static func writeStatusItemShot(_ url: URL, content: StatusItemContent, panel: StatusPanel, now: Date) {
        let w = statusCanvasWidth, bar = plainMenuBar
        let ui = IslandUI()
        ui.notch = CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight)
        ui.hasNotch = false
        var body = CGSize.zero
        switch panel {
        case .none:
            break
        case .island(let store, let history, let mode, let peek, let notices):
            ui.mode = mode
            ui.peekID = peek
            for notice in notices { ui.notices.raise(notice) }
            ui.peekGeneration = 1
            let sessions = store.ordered
            body = Metrics.frameSize(Metrics.mode(ui, sessions), ui, sessions, Metrics.historyShown(history, sessions), now: now)
        case .settings(let model):
            ui.mode = .expanded
            body = SettingsView.bodySize(notch: ui.notch, pageHeight: model.pageHeight)
            body.width += 2 * Metrics.ear(.expanded)
        }
        let h = bar + (body.height > 0 ? body.height + 60 : 44)

        // The item's frame, as the status bar would give it: the image plus its own padding.
        let image = StatusItemImage.make(content)
        let itemWidth = max(image.size.width, 18) + 12
        let anchor = CGRect(x: w - statusExtrasWidth - itemWidth, y: h - bar, width: itemWidth, height: bar)
        let display = DisplayInfo(frame: CGRect(x: 0, y: 0, width: w, height: h),
                                  visibleFrame: CGRect(x: 0, y: 0, width: w, height: h - bar))
        let panelSize = Metrics.panelSize(notch: ui.notch)
        let placed = DisplayGeometry.anchoredFrame(
            anchor: anchor, panel: panelSize,
            bodyWidth: body.width > 0 ? body.width : Metrics.expandedWidth + 2 * Metrics.ear(.expanded), displays: [display])

        let view = ZStack(alignment: .topLeading) {
            StatusBackdrop(image: image, itemWidth: itemWidth, extrasWidth: statusExtrasWidth, pressed: body.height > 0)
                .frame(width: w, height: h)
            switch panel {
            case .none:
                EmptyView()
            case .island(let store, let history, _, _, _):
                IslandView(store: store, history: history, ui: ui, referenceDate: now)
                    .frame(width: panelSize.width, height: h - bar, alignment: .top)
                    .offset(x: placed?.minX ?? 0, y: bar)
            case .settings(let model):
                SettingsIslandFrame(model: model, ui: ui)
                    .frame(width: panelSize.width, height: h - bar, alignment: .top)
                    .offset(x: placed?.minX ?? 0, y: bar)
            }
        }
        .frame(width: w, height: h, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
        .environment(\.bellhopSnapshot, true)
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            write(view, url)
        }
    }

    /// A stand-in for wallpaper and a plain menu bar, with Bellhop's item before the clock.
    struct StatusBackdrop: View {
        let image: NSImage
        let itemWidth: CGFloat
        let extrasWidth: CGFloat
        /// The item is drawn highlighted while its panel is open, as the system does.
        let pressed: Bool

        var body: some View {
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(hex: "2B3550"), Color(hex: "6E6A86"), Color(hex: "C9A79A")],
                               startPoint: .top, endPoint: .bottom)
                Rectangle().fill(.black.opacity(0.28)).frame(height: Snapshot.plainMenuBar)
                HStack(spacing: 0) {
                    Text("  Terminal   Shell   Edit   View   Window   Help")
                    Spacer()
                    ZStack {
                        if pressed { RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.22)) }
                        Image(nsImage: image)
                            .renderingMode(image.isTemplate ? .template : .original)
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .frame(width: itemWidth, height: Snapshot.plainMenuBar - 4)
                    HStack(spacing: 10) {
                        Image(systemName: "wifi")
                        Image(systemName: "battery.75percent")
                        Text(Snapshot.Backdrop.clockLabel)
                    }
                    .frame(width: extrasWidth, alignment: .trailing)
                    .padding(.trailing, 0)
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(height: Snapshot.plainMenuBar)
            }
        }
    }
}

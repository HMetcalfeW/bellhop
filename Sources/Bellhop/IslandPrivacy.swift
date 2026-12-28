import AppKit
import SwiftUI

private struct IslandPresentationCurrentKey: EnvironmentKey {
    static let defaultValue: () -> Bool = { true }
}

extension EnvironmentValues {
    var islandPresentationIsCurrent: () -> Bool {
        get { self[IslandPresentationCurrentKey.self] }
        set { self[IslandPresentationCurrentKey.self] = newValue }
    }
}

enum IslandPrivacy: Equatable {
    case details, countsOnly, awaitingOpen

    static let preferenceKey = "shareCountsOnly"
    static let menuEnable = "Share Counts Only"
    static let restore = "Restore Details"
    static let shareKey = "p"
    static let shareModifiers: NSEvent.ModifierFlags = [.command, .shift]

    var masksDetails: Bool { self != .details }

    init(defaults: UserDefaults?) {
        self = defaults?.bool(forKey: Self.preferenceKey) == true ? .countsOnly : .details
    }

    static func isShareShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == shareModifiers
            && event.charactersIgnoringModifiers?.lowercased() == shareKey
    }
}

struct IslandShareAccessibility: ViewModifier {
    let available: Bool
    @Environment(\.islandPerform) private var perform

    func body(content: Content) -> some View {
        // Changing the action list keeps the same surface mounted through the mode change.
        content.accessibilityElement(children: .contain)
            .accessibilityLabel("Bellhop")
            .accessibilityActions {
                if available {
                    Button(IslandPrivacy.menuEnable) { perform?(.shareIslandCounts) }
                }
            }
    }
}

/// The only live data passed to the private surface. Count each session once across the live
/// list and the coordinator's waiters.
struct IslandPrivacySummary: Equatable {
    let pendingCount: Int

    init(_ sessions: [AgentSession], localWaiting: Set<String>) {
        // A count has no row to show a failure, so the request still open behind one is pending too.
        let behindFailure = sessions.filter { $0.isFailedBehindWorkerPermission && !$0.possiblyStaleApproval }
        pendingCount = WaitingSessions.ids(in: sessions, localWaiting: localWaiting)
            .union(behindFailure.map(\.id)).union(localWaiting).count
    }

    var label: String { "\(pendingCount) pending \(pendingCount == 1 ? "session" : "sessions")" }

    func bodySize(_ mode: IslandMode, notch: CGSize) -> CGSize {
        if mode == .collapsed {
            let wing = max(Metrics.wing, 18 + 10 * CGFloat(String(pendingCount).count))
            return CGSize(width: notch.width + 2 * wing, height: notch.height)
        }
        return CGSize(width: Metrics.expandedWidth, height: notch.height + 112)
    }
}

struct IslandPrivacyView: View {
    let mode: IslandMode
    let summary: IslandPrivacySummary
    let camera: CGSize
    let notchHeight: CGFloat
    let privacy: IslandPrivacy
    var restoreHighlighted: Bool

    var body: some View {
        if mode == .collapsed {
            HStack(spacing: 0) {
                Image(systemName: "eye.slash")
                    .frame(maxWidth: .infinity)
                Color.clear.frame(width: camera.width)
                Text(summary.pendingCount, format: .number)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(height: notchHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Bellhop, \(summary.label)")
            .accessibilityHint(privacy == .countsOnly ? "Opens counts-only view" : "Opens Bellhop details")
            .islandTarget(.open)
        } else {
            VStack(spacing: 7) {
                Label("Counts only", systemImage: "eye.slash")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(summary.label)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(IslandPrivacy.restore)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.white.opacity(restoreHighlighted ? 0.22 : 0.12), in: Capsule())
                    .contentShape(Capsule())
                    .accessibilityHint("Shows Bellhop details on the next open")
                    .islandTarget(.restoreIslandDetails)
                    .padding(.top, 4)
            }
            .foregroundStyle(.white)
            .padding(.top, notchHeight + 10)
        }
    }
}

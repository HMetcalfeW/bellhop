import SwiftUI

/// Something in the island that can be clicked.
///
/// Clicks are routed by IslandController, not SwiftUI gestures: the island lives in a
/// non-activating panel that never becomes key, and there every click is a "first
/// mouse" click, which SwiftUI gestures don't reliably receive.
enum IslandTarget: Hashable {
    case toggle
    case jump(String)      // live session id
    case resume(String)    // history session id
    case installHooks
}

struct TargetFrame: Equatable {
    let target: IslandTarget
    let rect: CGRect  // in the "island" coordinate space (top-left origin, whole panel)
}

struct TargetFramesKey: PreferenceKey {
    static let defaultValue: [TargetFrame] = []
    static func reduce(value: inout [TargetFrame], nextValue: () -> [TargetFrame]) {
        value.append(contentsOf: nextValue())
    }
}

/// The visible region of the scrolling list, so rows scrolled out of view can't be hit.
struct ListRegionKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let n = nextValue() { value = n }
    }
}

enum IslandSpace {
    static let name = "island"
}

extension View {
    /// Registers this view's frame as a click target. Read `ui.hovered == target` for hover styling.
    func islandTarget(_ target: IslandTarget) -> some View {
        background(
            GeometryReader { g in
                Color.clear.preference(
                    key: TargetFramesKey.self,
                    value: [TargetFrame(target: target, rect: g.frame(in: .named(IslandSpace.name)))]
                )
            }
        )
    }
}

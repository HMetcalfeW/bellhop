import SwiftUI

enum IslandDestination: Hashable {
    case glance
    case finder
    case questions
    case signals
    case settings
    case newTask
    case usage
    case macResources

    var isUsageDetail: Bool { self == .usage || self == .macResources }
}

struct IslandNavigation {
    private struct Entry {
        let destination: IslandDestination
        let back: IslandBack
    }

    private var path: [Entry]

    init(destination: IslandDestination = .glance) {
        path = destination == .glance ? [] : [Entry(destination: destination, back: IslandBack(opener: nil))]
    }

    var destination: IslandDestination { path.last?.destination ?? .glance }

    @discardableResult
    mutating func push(_ destination: IslandDestination, from opener: IslandTarget?, mode: IslandMode,
                       sessionContext: UUID? = nil) -> Bool {
        guard mode == .expanded, destination != .glance,
              !path.contains(where: { $0.destination == destination }) else { return false }
        path.append(Entry(destination: destination, back: IslandBack(opener: opener, sessionContext: sessionContext)))
        return true
    }

    @discardableResult
    mutating func back(from destination: IslandDestination) -> IslandBack? {
        guard let entry = path.last, entry.destination == destination else { return nil }
        path.removeLast()
        return entry.back
    }
}

struct IslandBack {
    let opener: IslandTarget?
    var sessionContext: UUID? = nil

    func focus(available: [IslandTarget], currentSessionContext: (String) -> UUID? = { _ in nil }) -> IslandFocus {
        guard let opener, opener.isSafeNavigationOpener, available.contains(opener) else { return .heading }
        if let id = opener.sessionID {
            guard let sessionContext, currentSessionContext(id) == sessionContext else { return .heading }
        }
        return .target(opener)
    }
}

enum IslandFocus: Equatable {
    case target(IslandTarget)
    case heading
    case questionWording(QuestionIndex.Entry.ID)
    case questionEnded(QuestionIndex.Entry.ID)
    case questionIndexRow(QuestionIndex.Entry.ID)
}

final class IslandFocusRequest {
    let focus: IslandFocus
    let id = UUID()
    private let sessionContext: UUID?
    private let currentSessionContext: (String) -> UUID?
    private var pending = true

    init(focus: IslandFocus, sessionContext: UUID? = nil,
         currentSessionContext: @escaping (String) -> UUID? = { _ in nil }) {
        self.focus = focus
        self.sessionContext = sessionContext
        self.currentSessionContext = currentSessionContext
    }

    func consume(for destination: IslandFocus) -> Bool {
        guard pending, destination == focus else { return false }
        pending = false
        guard case .target(let target) = focus else { return true }
        guard target.isSafeNavigationOpener else { return false }
        guard let id = target.sessionID else { return true }
        return sessionContext != nil && currentSessionContext(id) == sessionContext
    }

    func cancel() {
        pending = false
    }
}

private struct IslandFocusRequestKey: EnvironmentKey {
    static let defaultValue: IslandFocusRequest? = nil
}

extension EnvironmentValues {
    var islandFocusRequest: IslandFocusRequest? {
        get { self[IslandFocusRequestKey.self] }
        set { self[IslandFocusRequestKey.self] = newValue }
    }
}

struct IslandAccessibilityFocus: ViewModifier {
    let destination: IslandFocus
    var enabled = true
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.islandFocusRequest) private var request
    @AccessibilityFocusState(for: .voiceOver) private var focused: Bool

    func body(content: Content) -> some View {
        // ImageRenderer omits a view with an accessibility focus binding.
        if enabled, !snapshot, let request, request.focus == destination {
            content
                .accessibilityFocused($focused)
                .onChange(of: request.id, initial: true) { _, _ in
                    if request.consume(for: destination) { focused = true }
                }
        } else {
            content
        }
    }
}

import SwiftUI

@Observable
final class IslandAppearance {
    var preferences: AppearancePreferences

    @ObservationIgnored private let save: (AppearancePreferences) throws -> Void

    init(_ preferences: AppearancePreferences = .classic,
         save: @escaping (AppearancePreferences) throws -> Void = { _ in }) {
        self.preferences = preferences
        self.save = save
    }

    func apply(_ updated: AppearancePreferences) throws {
        guard updated != preferences else { return }
        try save(updated)
        preferences = updated
    }
}

private struct IslandGradientActiveKey: EnvironmentKey { static let defaultValue = false }
private struct IslandFullStateColorsKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    var islandGradientActive: Bool {
        get { self[IslandGradientActiveKey.self] }
        set { self[IslandGradientActiveKey.self] = newValue }
    }

    var islandFullStateColors: Bool {
        get { self[IslandFullStateColorsKey.self] }
        set { self[IslandFullStateColorsKey.self] = newValue }
    }
}

struct IslandSurface: ViewModifier {
    let size: CGSize
    let mode: IslandMode
    let housing: CGSize
    let preferences: AppearancePreferences
    var bleed: CGFloat = 0
    @Environment(\.displayScale) private var scale
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.bellhopAnimate) private var animate
    @Environment(\.contrastIncreased) private var increasedContrast

    static func request(size: CGSize, mode: IslandMode, housing: CGSize, preferences: AppearancePreferences,
                        scale: CGFloat, increasedContrast: Bool) -> IslandGradient.Request? {
        guard !increasedContrast else { return nil }
        let kind: IslandGradient.Kind = switch mode {
        case .collapsed: .notch
        case .peek: .peek
        case .expanded: .list
        }
        return IslandGradient.Request(appearance: preferences, size: size, scale: scale, kind: kind,
                                      bottomRadius: Metrics.bottomRadius(mode), cameraHalfWidth: housing.width / 2,
                                      protectsText: true)
    }

    func body(content: Content) -> some View {
        let ear = Metrics.ear(mode)
        let shape = NotchShape(ear: ear, bottomRadius: Metrics.bottomRadius(mode))
        let request = Self.request(size: size, mode: mode, housing: housing, preferences: preferences,
                                   scale: scale, increasedContrast: increasedContrast)
        content
            .environment(\.islandGradientActive, request != nil)
            .environment(\.islandFullStateColors, preferences.usesFullStateColors)
            .frame(width: size.width, height: size.height, alignment: .top)
            .padding(.horizontal, ear)
            .background {
                ZStack {
                    Theme.surface
                    if let request {
                        field(request, shape: shape)
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                if housing.width > 0, housing.height > 0 {
                    Theme.surface.frame(width: housing.width, height: housing.height)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .background(shape.fill(Theme.surface).padding(.horizontal, -bleed))
            .compositingGroup()
            .shadow(color: .black.opacity(mode == .collapsed ? 0 : 0.55), radius: Metrics.shadowRadius, y: Metrics.shadowY)
    }

    @ViewBuilder
    private func field(_ request: IslandGradient.Request, shape: NotchShape) -> some View {
        if snapshot {
            IslandFieldImage(image: IslandGradient.render(request), scale: request.scale)
                .frame(width: size.width, height: size.height)
        } else {
            CachedIslandField(request: request, preferences: preferences, shape: shape,
                              housingHeight: housing.height, animate: animate)
        }
    }
}

@Observable
final class IslandGradientDisplay {
    struct Frame {
        let request: IslandGradient.Request
        let preferences: AppearancePreferences
        let image: CGImage
    }

    private var frame: Frame?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let load: @MainActor (IslandGradient.Request) async -> CGImage?

    convenience init() {
        self.init(load: Self.cachedImage)
    }

    init(load: @escaping @MainActor (IslandGradient.Request) async -> CGImage?) {
        self.load = load
    }

    private static func cachedImage(_ request: IslandGradient.Request) async -> CGImage? {
        await IslandGradientCache.shared.image(for: request)
    }

    @MainActor func visibleFrame(for request: IslandGradient.Request, preferences: AppearancePreferences) -> Frame? {
        // The current clip and camera mask already protect the housing while the new field draws.
        guard let frame, frame.request == request || frame.preferences == preferences else { return nil }
        return frame
    }

    @MainActor func update(_ request: IslandGradient.Request, preferences: AppearancePreferences) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let current = generation
        let image = await load(request)
        guard generation == current, !Task.isCancelled else { return }
        frame = image.map { Frame(request: request, preferences: preferences, image: $0) }
    }
}

struct CachedIslandField: View, Animatable {
    let request: IslandGradient.Request
    let preferences: AppearancePreferences
    var shape: NotchShape
    let housingHeight: CGFloat
    let animate: Bool
    @State private var display = IslandGradientDisplay()

    // The field is already mounted if the ribbon appears partway through the opening spring.
    var animatableData: NotchShape.AnimatableData {
        get { shape.animatableData }
        set { shape.animatableData = newValue }
    }

    var body: some View {
        let frame = display.visibleFrame(for: request, preferences: preferences)
        // Keep the task mounted while the first frame or a new palette is loading.
        Color.clear
            .overlay {
                IslandFieldImage(image: frame?.image, scale: frame?.request.scale ?? request.scale)
                    .padding(.horizontal, shape.ear)
            }
            .overlay {
                if let style = IslandRim.Style(appearance: preferences, kind: request.kind,
                                              loadedKind: frame?.request.kind, animate: animate) {
                    IslandRim(style: style, shape: shape, housingHeight: housingHeight, scale: request.scale)
                        .transition(.identity)
                }
            }
            .task(id: request) {
                await display.update(request, preferences: preferences)
            }
    }
}

private struct IslandFieldImage: View {
    let image: CGImage?
    let scale: CGFloat

    var body: some View {
        if let image {
            Image(decorative: image, scale: scale)
                .resizable()
                .interpolation(.none)
        }
    }
}

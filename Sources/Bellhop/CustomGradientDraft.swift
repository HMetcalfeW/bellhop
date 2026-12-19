import Foundation

enum CustomGradientStop: String, CaseIterable, Hashable {
    case base, light, shadow

    var title: String { rawValue.capitalized }

    func hex(in stops: AppearancePreferences.GradientStops) -> String {
        switch self {
        case .base: stops.base
        case .light: stops.light
        case .shadow: stops.shadow
        }
    }
}

struct CustomGradientDraft {
    private var inputs: [CustomGradientStop: String]
    private var colors: [CustomGradientStop: String]
    var finish: AppearancePreferences.Finish
    var light: AppearancePreferences.Light

    init(_ preferences: AppearancePreferences) {
        let hex = CustomGradientStop.allCases.map { ($0, $0.hex(in: preferences.customStops)) }
        colors = Dictionary(uniqueKeysWithValues: hex)
        inputs = colors.mapValues { "#" + $0 }
        finish = preferences.finish
        light = preferences.light
    }

    func input(_ stop: CustomGradientStop) -> String { inputs[stop, default: ""] }
    func swatch(_ stop: CustomGradientStop) -> String { colors[stop, default: stop.hex(in: Theme.initialCustomStops)] }

    private static func color(from input: String) -> String? {
        let hex = input.hasPrefix("#") ? String(input.dropFirst()) : input
        guard AppearancePreferences.GradientStops.isValidHex(hex) else { return nil }
        return hex.uppercased()
    }

    func isValid(_ stop: CustomGradientStop) -> Bool { Self.color(from: input(stop)) != nil }
    var canApply: Bool { CustomGradientStop.allCases.allSatisfy(isValid) }

    mutating func edit(_ stop: CustomGradientStop, _ input: String) {
        inputs[stop] = input
        // Keep each swatch at its last valid color while its text is incomplete.
        if let color = Self.color(from: input) { colors[stop] = color }
    }

    mutating func resetColors() {
        for stop in CustomGradientStop.allCases {
            edit(stop, "#" + stop.hex(in: Theme.initialCustomStops))
        }
    }

    func preview(over saved: AppearancePreferences) -> AppearancePreferences {
        var preview = saved
        preview.palette = .custom
        preview.customStops = .init(base: swatch(.base), light: swatch(.light), shadow: swatch(.shadow))!
        preview.finish = finish
        preview.light = light
        return preview
    }
}

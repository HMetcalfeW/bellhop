import Foundation

struct AppearancePreferences: Codable, Equatable, Sendable {
    enum Palette: String, Codable, CaseIterable, Sendable {
        case classic, focus, glacier, iris, ember, jade, pearl, dune, custom

        var title: String { rawValue.capitalized }
    }

    enum Finish: String, Codable, CaseIterable, Sendable {
        case silk, mist, rim

        var title: String { rawValue.capitalized }
    }

    enum Detail: String, Codable, CaseIterable, Sendable {
        case brief, standard, detailed
    }

    struct Light: RawRepresentable, Codable, Equatable, Sendable {
        static let range = 10...100
        static let step = 5
        static let reference = Light(rawValue: 80)!

        let rawValue: Int

        init?(rawValue: Int) {
            guard Self.range.contains(rawValue), rawValue.isMultiple(of: Self.step) else { return nil }
            self.rawValue = rawValue
        }
    }

    /// Six ASCII hex digits per opaque sRGB stop, in base, light and shadow order.
    struct GradientStops: Codable, Equatable, Sendable {
        let base: String
        let light: String
        let shadow: String

        init?(base: String, light: String, shadow: String) {
            guard [base, light, shadow].allSatisfy(Self.isValidHex) else { return nil }
            self.base = base.uppercased()
            self.light = light.uppercased()
            self.shadow = shadow.uppercased()
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let base = try values.decode(String.self, forKey: .base)
            let light = try values.decode(String.self, forKey: .light)
            let shadow = try values.decode(String.self, forKey: .shadow)
            guard let stops = Self(base: base, light: light, shadow: shadow) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid sRGB stops"))
            }
            self = stops
        }

        static func isValidHex(_ hex: String) -> Bool {
            hex.utf8.count == 6 && hex.utf8.allSatisfy {
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }
        }
    }

    static let classic = Self()
    static let preview = Self(palette: .glacier)

    var palette: Palette = .classic
    var finish: Finish = .silk
    var light: Light = .reference
    var detail: Detail = .standard
    var customStops: GradientStops = Theme.initialCustomStops

    var usesFullStateColors: Bool { palette == .classic }
    var gradientStops: GradientStops? { Theme.gradientStops(for: palette, custom: customStops) }
}

protocol AppearanceDefaults {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

extension UserDefaults: AppearanceDefaults {}

extension AppearancePreferences {
    struct Store {
        static let key = "appearance.preferences"

        let defaults: AppearanceDefaults

        func load() -> AppearancePreferences {
            guard let data = defaults.object(forKey: Self.key) as? Data,
                  let preferences = try? JSONDecoder().decode(AppearancePreferences.self, from: data) else { return .classic }
            return preferences
        }

        // One defaults entry keeps a partial edit from selecting a new surface with stale stops.
        func save(_ preferences: AppearancePreferences) throws {
            let data = try JSONEncoder().encode(preferences)
            defaults.set(data, forKey: Self.key)
        }

        func reset() { defaults.removeObject(forKey: Self.key) }
    }
}

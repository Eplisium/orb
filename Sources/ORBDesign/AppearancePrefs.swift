import SwiftUI

// MARK: Appearance

package struct AppearancePrefs: Equatable {
    package enum Scheme: String, CaseIterable, Identifiable {
        case system, light, dark
        package var id: String { rawValue }
        package var title: String { rawValue.capitalized }
    }

    package enum TextSize: String, CaseIterable, Identifiable {
        case small, standard, large, xLarge
        package var id: String { rawValue }

        package var title: String {
            switch self {
            case .small: return "Small"
            case .standard: return "Default"
            case .large: return "Large"
            case .xLarge: return "Extra Large"
            }
        }

        /// Whether Settings offers the control. macOS has no Dynamic Type,
        /// so a text-size setting only works where ORB scales fonts itself
        /// (`.orbFont(size:)` / `.orbFont(_ style:)`); hundreds of views still
        /// use fixed text styles. Until every view reads `\.orbTextScale`
        /// the control stays hidden and the effective scale is 1, rather than
        /// offering a setting that enlarges only some of the text.
        package static let isOffered = false

        /// The scale views actually receive.
        package var effectiveScale: CGFloat { Self.isOffered ? scale : 1 }
    }

    package enum Density: String, CaseIterable, Identifiable {
        case comfortable, compact
        package var id: String { rawValue }
        package var title: String { rawValue.capitalized }
        /// Density sets the control size app-wide (buttons, pickers, fields).
        package var controlSize: ControlSize { self == .compact ? .small : .regular }
    }

    package enum MotionOverride: String, CaseIterable, Identifiable {
        case system, on, off
        package var id: String { rawValue }
        package var title: String {
            switch self {
            case .system: return "Follow System"
            case .on: return "Reduce"
            case .off: return "Allow"
            }
        }
    }

    package var scheme: Scheme = .system
    package var textSize: TextSize = .standard
    package var density: Density = .comfortable
    package var reduceMotion: MotionOverride = .system

    package init(
        scheme: Scheme = .system,
        textSize: TextSize = .standard,
        density: Density = .comfortable,
        reduceMotion: MotionOverride = .system
    ) {
        self.scheme = scheme
        self.textSize = textSize
        self.density = density
        self.reduceMotion = reduceMotion
    }

    package static let schemeKey = "orb.appearance.scheme"
    package static let textSizeKey = "orb.appearance.textSize"
    package static let densityKey = "orb.appearance.density"
    package static let motionKey = "orb.appearance.reduceMotion"

    var preferredColorScheme: ColorScheme? {
        switch scheme {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// The OS Reduce Motion setting is never overridden away: "Allow" only
    /// means "don't add more reduction than the system asks for".
    func effectiveReduceMotion(system: Bool) -> Bool {
        system || reduceMotion == .on
    }

    package static func load(from defaults: UserDefaults = .standard) -> AppearancePrefs {
        AppearancePrefs(
            scheme: defaults.string(forKey: schemeKey).flatMap(Scheme.init(rawValue:)) ?? .system,
            textSize: defaults.string(forKey: textSizeKey).flatMap(TextSize.init(rawValue:)) ?? .standard,
            density: defaults.string(forKey: densityKey).flatMap(Density.init(rawValue:)) ?? .comfortable,
            reduceMotion: defaults.string(forKey: motionKey).flatMap(MotionOverride.init(rawValue:)) ?? .system
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(scheme.rawValue, forKey: Self.schemeKey)
        defaults.set(textSize.rawValue, forKey: Self.textSizeKey)
        defaults.set(density.rawValue, forKey: Self.densityKey)
        defaults.set(reduceMotion.rawValue, forKey: Self.motionKey)
    }
}

extension AppearancePrefs.TextSize {
    var scale: CGFloat {
        switch self {
        case .small: return 0.92
        case .standard: return 1
        case .large: return 1.15
        case .xLarge: return 1.3
        }
    }
}

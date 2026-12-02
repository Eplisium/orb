import SwiftUI

// MARK: - Increase Contrast

enum ORBContrast {
    static func fillAlpha(base: Double, increased: Bool) -> Double { increased ? min(1, base * 2.5 + 0.04) : base }
    static func borderWidth(increased: Bool) -> CGFloat { increased ? 2 : 1 }
}

/// A faint surface fill that strengthens under Increase Contrast.
/// Use instead of `Color.primary.opacity(0.0x)` for card and row backgrounds.
package struct ORBSurface: ShapeStyle {
    let base: Double

    func alpha(for contrast: ColorSchemeContrast) -> Double {
        ORBContrast.fillAlpha(base: base, increased: contrast == .increased)
    }

    package func resolve(in environment: EnvironmentValues) -> Color {
        Color.primary.opacity(alpha(for: environment.colorSchemeContrast))
    }
}

extension ShapeStyle where Self == ORBSurface {
    package static func orbSurface(_ base: Double) -> ORBSurface { ORBSurface(base: base) }
}

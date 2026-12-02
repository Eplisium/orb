import SwiftUI

// MARK: - Text scaling (macOS has no Dynamic Type)

/// `dynamicTypeSize` is a no-op for text on macOS, so ORB scales its own fonts.
/// `ORBScaledFont` reads this from the environment.
private struct ORBTextScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
extension EnvironmentValues {
    package var orbTextScale: CGFloat {
        get { self[ORBTextScaleKey.self] }
        set { self[ORBTextScaleKey.self] = newValue }
    }
}

/// Drop-in for `.font(.system(size: n, ...))` that follows the Text size setting.
struct ORBScaledFont: ViewModifier {
    @Environment(\.orbTextScale) private var scale
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design

    static func points(_ size: CGFloat, scale: CGFloat) -> CGFloat { max(ORBFont.minimumPointSize, (size * scale).rounded()) }

    func body(content: Content) -> some View {
        content.font(.system(size: Self.points(size, scale: scale), weight: weight, design: design))
    }
}

extension View {
    package func orbFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(ORBScaledFont(size: size, weight: weight, design: design))
    }
}

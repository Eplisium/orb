import SwiftUI

/// Quiet hover and selection for native sidebar buttons. The leading mark
/// stays visible without colour; Increase Contrast adds a full keyline.
package struct ORBNavigationStyle: ButtonStyle {
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false
    let selected: Bool

    package init(selected: Bool = false) {
        self.selected = selected
    }

    package func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: ORBMetrics.radiusMD, style: .continuous)
        let increased = contrast == .increased
        configuration.label
            .contentShape(Rectangle())
            .background {
                shape.fill(selected ? ORBTheme.selection : Color.clear)
                if hovering || configuration.isPressed {
                    shape.fill(Color.primary.opacity(configuration.isPressed ? 0.09 : 0.045))
                }
            }
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(ORBTheme.accentLink)
                        .frame(width: 3, height: ORBMetrics.spacingMD)
                }
            }
            .overlay {
                if increased && (selected || hovering) {
                    shape.strokeBorder(ORBTheme.textPrimary, lineWidth: selected ? 2 : 1)
                }
            }
            .onHover { hovering = $0 }
            .orbAnimation(.quick, value: hovering)
            .orbAnimation(.quick, value: selected)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The ORB monogram: an open orbit and satellite, drawn at the requested
/// size instead of downsampling the app icon's fine lines and lettering.
package struct ORBMark: View {
    package init() {}

    package var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: ORBMetrics.radiusMD, style: .continuous)
                .fill(ORBTheme.accent.gradient)
            Circle().trim(from: 0, to: 0.8)
                .stroke(ORBTheme.onAccent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .padding(7)
            Circle().fill(ORBTheme.onAccent)
                .frame(width: 5, height: 5)
                .offset(x: 7, y: -7)
        }
        .frame(width: ORBMetrics.spacingXL, height: ORBMetrics.spacingXL)
        .accessibilityHidden(true)
    }
}

import SwiftUI

/// Rounded, softly outlined container for grouped content.
package struct ORBCard<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    var title: String?
    var padding: CGFloat = ORBMetrics.spacingMD
    @ViewBuilder var content: () -> Content

    package init(
        title: String? = nil,
        padding: CGFloat = ORBMetrics.spacingMD,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.padding = padding
        self.content = content
    }

    package var body: some View {
        let shape = RoundedRectangle(cornerRadius: ORBMetrics.cardRadius, style: .continuous)
        let increased = contrast == .increased
        VStack(alignment: .leading, spacing: ORBMetrics.spacingSM) {
            if let title { ORBSectionHeader(title) }
            content()
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ORBTheme.surfaceRaised, in: shape)
        .overlay {
            shape.strokeBorder(increased ? ORBTheme.textSecondary : ORBTheme.stroke, lineWidth: ORBContrast.borderWidth(increased: increased))
        }
    }
}

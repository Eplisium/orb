import SwiftUI

/// Shared building blocks for the Generate studios (Images, Video, Speech,
/// Files, Embeddings). Keeps spacing, labels, cards, and the primary action
/// identical across studios and lets option grids flex to the column width
/// instead of clipping fixed-size pickers.

package struct StudioHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    let icon: String
    let accent: Color
    @ViewBuilder var trailing: Trailing

    package init(title: String, subtitle: String, icon: String, accent: Color, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; self.subtitle = subtitle; self.icon = icon; self.accent = accent
        self.trailing = trailing()
    }

    package var body: some View {
        HStack(spacing: ORBMetrics.spacingSM) {
            Image(systemName: icon)
                .font(ORBFont.body.weight(.semibold))
                .foregroundStyle(ORBTheme.onAccent)
                .frame(width: 36, height: 36)
                .background(accent, in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(ORBFont.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(subtitle).font(ORBFont.caption).foregroundStyle(ORBTheme.textSecondary)
            }
            Spacer(minLength: 0)
            trailing
        }
    }
}

extension StudioHeader where Trailing == EmptyView {
    package init(title: String, subtitle: String, icon: String, accent: Color) {
        self.init(title: title, subtitle: subtitle, icon: icon, accent: accent) { EmptyView() }
    }
}

package struct StudioLabel: View {
    let text: String
    package init(_ text: String) { self.text = text }

    package var body: some View {
        Text(text.uppercased())
            .font(ORBFont.caption.weight(.semibold))
            .tracking(0.6)
            .foregroundStyle(ORBTheme.textSecondary)
    }
}

/// Label + control stacked, control stretched to the available width.
package struct StudioField<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    package init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(ORBFont.caption.weight(.medium)).foregroundStyle(ORBTheme.textSecondary)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Two flexible columns so paired options share the row evenly.
package struct StudioGrid<Content: View>: View {
    @ViewBuilder var content: () -> Content

    package init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    package var body: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: ORBMetrics.spacingSM, alignment: .top),
                GridItem(.flexible(), spacing: ORBMetrics.spacingSM, alignment: .top),
            ],
            alignment: .leading, spacing: ORBMetrics.spacingSM
        ) {
            content()
        }
    }
}

/// Rounded, softly outlined container for a group of related controls.
package struct StudioCard<Content: View>: View {
    var title: String?
    @ViewBuilder var content: () -> Content

    package init(title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    package var body: some View {
        ORBCard(title: title, content: content)
    }
}

package struct StudioPromptEditor: View {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    var height: CGFloat = 164
    @FocusState private var editing: Bool
    @State private var expanded = false

    package init(text: Binding<String>, placeholder: String, accessibilityLabel: String, height: CGFloat = 164) {
        self._text = text
        self.placeholder = placeholder
        self.accessibilityLabel = accessibilityLabel
        self.height = height
    }

    package var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(ORBFont.body).lineSpacing(3)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .focused($editing)
                    .accessibilityLabel(accessibilityLabel)
                if text.isEmpty {
                    Text(placeholder)
                        .font(ORBFont.body).foregroundStyle(ORBTheme.textSecondary)
                        .padding(.horizontal, 13).padding(.top, 10)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .frame(height: expanded ? height * 2 : height)
            HStack {
                Text("\(text.count.formatted()) characters").monospacedDigit()
                Spacer()
                Button {
                    expanded.toggle()
                    editing = true
                } label: {
                    Label(expanded ? "Collapse" : "Expand", systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
            .font(ORBFont.caption).foregroundStyle(ORBTheme.textSecondary)
        }
        .background(ORBTheme.surfaceSunken, in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
        .overlay {
            RoundedRectangle(cornerRadius: ORBMetrics.radiusMD)
                .stroke(editing ? ORBTheme.accent : ORBTheme.stroke, lineWidth: editing ? 1.5 : 1)
                .allowsHitTesting(false)
        }
    }
}

/// Show actual proportions without inventing unsupported ratios. Catalog tags
/// remain untouched; "auto" means omit the parameter from the request.
package struct StudioAspectPicker: View {
    let options: [String]
    @Binding var selection: String

    package init(options: [String], selection: Binding<String>) {
        var seen = Set<String>()
        self.options = (["auto"] + options).filter { seen.insert($0).inserted }
        self._selection = selection
    }

    nonisolated package static func ratio(_ value: String) -> Double? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]),
            w > 0, h > 0, w.isFinite, h.isFinite, (w / h).isFinite, w / h > 0
        else { return nil }
        return w / h
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            StudioLabel("Aspect ratio")
            if options.count == 1 {
                Label("Model default", systemImage: "aspectratio").foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 6)], spacing: 6) {
                    ForEach(options, id: \.self) { option in
                        tile(option)
                    }
                }
            }
        }
    }

    private func tile(_ option: String) -> some View {
        let chosen = selection == option
        let title = option == "auto" ? "Auto" : option
        return Button {
            selection = option
        } label: {
            VStack(spacing: 5) {
                Group {
                    if let ratio = Self.ratio(option) {
                        RoundedRectangle(cornerRadius: 3).stroke(lineWidth: 1.5)
                            .aspectRatio(CGFloat(ratio), contentMode: .fit)
                    } else {
                        Image(systemName: "aspectratio")
                    }
                }
                .frame(width: 26, height: 19)
                Text(title).font(ORBFont.caption.monospacedDigit()).lineLimit(1)
            }
            .padding(.vertical, 8).frame(maxWidth: .infinity)
            .background(chosen ? ORBTheme.accentSubtle : ORBTheme.surfaceSunken, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).stroke(chosen ? ORBTheme.accent : ORBTheme.stroke, lineWidth: chosen ? 2 : 0.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("Aspect ratio: \(title)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A live framing guide for an empty studio, not a simulated model result.
package struct StudioFramingGuide: View {
    let aspect: String
    let icon: String
    let title: String
    let hint: String
    let example: (() -> Void)?

    package init(aspect: String, icon: String, title: String, hint: String, example: (() -> Void)?) {
        self.aspect = aspect
        self.icon = icon
        self.title = title
        self.hint = hint
        self.example = example
    }

    package var body: some View {
        VStack(spacing: 14) {
            let ratio = StudioAspectPicker.ratio(aspect)
            RoundedRectangle(cornerRadius: 12)
                .fill(ORBTheme.accentSubtle)
                .aspectRatio(CGFloat(ratio ?? 1.5), contentMode: .fit)
                .overlay {
                    GeometryReader { proxy in
                        Path { path in
                            let size = proxy.size
                            for i in 1...2 {
                                let x = size.width * CGFloat(i) / 3
                                let y = size.height * CGFloat(i) / 3
                                path.move(to: CGPoint(x: x, y: 0))
                                path.addLine(to: CGPoint(x: x, y: size.height))
                                path.move(to: CGPoint(x: 0, y: y))
                                path.addLine(to: CGPoint(x: size.width, y: y))
                            }
                        }.stroke(ORBTheme.stroke, lineWidth: 0.5)
                    }
                    Image(systemName: icon).font(ORBFont.title).foregroundStyle(ORBTheme.accentLink)
                }
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(ORBTheme.accent.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [6, 4])) }
                .frame(maxWidth: 370, maxHeight: 245)
                .accessibilityHidden(true)
            Text(aspect == "auto" ? "Model default" : aspect).font(ORBFont.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(title).font(ORBFont.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(hint).font(ORBFont.body).foregroundStyle(.secondary).lineSpacing(3)
                .multilineTextAlignment(.center).frame(maxWidth: 340)
            if let example {
                Button("Try an example prompt", action: example).buttonStyle(StudioChipButtonStyle())
            }
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

package struct StudioAdvanced<Content: View>: View {
    let summary: String
    let content: Content
    @State private var expanded = false

    package init(_ summary: String, @ViewBuilder content: () -> Content) {
        self.summary = summary
        self.content = content()
    }

    package var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) { content }.padding(.top, 10)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Label("Advanced", systemImage: "slider.horizontal.3").font(ORBFont.body.weight(.medium))
                if !expanded { Text(summary).font(ORBFont.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
        }
        .padding(12)
        .background(ORBTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
        .overlay { RoundedRectangle(cornerRadius: ORBMetrics.radiusMD).stroke(ORBTheme.stroke, lineWidth: 0.5) }
    }
}

package struct StudioRunStatus: View {
    let title: String
    let detail: String

    package init(_ title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    package var body: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(ORBFont.body.weight(.semibold))
                Text(detail).font(ORBFont.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(ORBTheme.accentSubtle)
        .accessibilityElement(children: .combine)
    }
}

package struct StudioPrimaryButton: View {
    let title: String
    var busyTitle: String?
    var isBusy = false
    let isEnabled: Bool
    let accent: Color
    let action: () -> Void

    package init(
        title: String,
        busyTitle: String? = nil,
        isBusy: Bool = false,
        isEnabled: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.busyTitle = busyTitle
        self.isBusy = isBusy
        self.isEnabled = isEnabled
        self.accent = accent
        self.action = action
    }

    package var body: some View {
        Button(action: action) {
            HStack(spacing: ORBMetrics.spacingXS) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(isBusy ? (busyTitle ?? title) : title).font(ORBFont.body.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(isEnabled ? ORBTheme.onAccent : ORBTheme.textSecondary)
            .background(
                isEnabled ? AnyShapeStyle(accent) : AnyShapeStyle(Color.gray.opacity(0.25)),
                in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD)
            )
            .shadow(color: isEnabled ? accent.opacity(0.25) : .clear, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

/// Bottom bar holding a studio's primary action; attach it with
/// `.safeAreaInset(edge: .bottom, spacing: 0)` so it stays visible however
/// tall the form above it grows.
package struct StudioPinnedFooter<Content: View>: View {
    @ViewBuilder var content: Content

    package init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            // A fixed-height rule rather than `Divider()`: inside a safe-area
            // inset a Divider takes the vertical axis and draws a hairline
            // straight down through the button.
            .overlay(alignment: .top) {
                Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            }
    }
}

/// Small pill button for secondary actions (Add, Choose, Export…).
package struct StudioChipButtonStyle: ButtonStyle {
    var isSelected = false
    var accent: Color = ORBTheme.accent

    package init(isSelected: Bool = false, accent: Color = ORBTheme.accent) {
        self.isSelected = isSelected
        self.accent = accent
    }

    package func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(ORBFont.caption.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(ORBTheme.textPrimary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(isSelected ? accent.opacity(0.18) : Color.primary.opacity(configuration.isPressed ? 0.12 : 0.06), in: Capsule())
            // A ring as well as a tint, so selection is not colour alone.
            .overlay(Capsule().stroke(isSelected ? accent : .clear, lineWidth: 1.5))
    }
}

/// Dashed empty state shared by every studio canvas.
package struct StudioEmptyState: View {
    let icon: String
    let title: String
    let message: String
    let accent: Color

    package init(icon: String, title: String, message: String, accent: Color) {
        self.icon = icon
        self.title = title
        self.message = message
        self.accent = accent
    }

    package var body: some View {
        VStack(spacing: ORBMetrics.spacingSM) {
            Image(systemName: icon)
                .font(.system(.largeTitle, weight: .light))
                .foregroundStyle(accent)
                .frame(width: 84, height: 84)
                .background(accent.opacity(ORBPalette.subtleFillAlpha), in: Circle())
                .accessibilityHidden(true)
            Text(title).font(ORBFont.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(message)
                .font(ORBFont.body).foregroundStyle(ORBTheme.textSecondary)
                .multilineTextAlignment(.center).frame(maxWidth: 420)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

package struct StudioNotice: View {
    package enum Tone { case info, warning }
    let text: String
    var tone: Tone = .info

    package init(text: String, tone: Tone = .info) {
        self.text = text
        self.tone = tone
    }

    package var body: some View {
        let tint = tone == .warning ? ORBTheme.warning : ORBTheme.textSecondary
        HStack(alignment: .top, spacing: ORBMetrics.spacingXXS + 2) {
            Image(systemName: tone == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                .font(ORBFont.caption)
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text).font(ORBFont.caption).foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Shared studio scaffold (V-3)

/// The left control column every studio uses: header + scrolling controls,
/// with the primary action pinned in a footer that is always on screen.
/// Errors belong at the top of `footer` (STUDIO-2), never at the end of the
/// scrolling form where they can render below the fold.
struct StudioControlColumn<Controls: View, Footer: View>: View {
    @ViewBuilder var controls: Controls
    @ViewBuilder var footer: Footer

    init(@ViewBuilder controls: () -> Controls, @ViewBuilder footer: () -> Footer) {
        self.controls = controls()
        self.footer = footer()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { controls }
                .padding(18)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StudioPinnedFooter { footer }
        }
        .background(ORBTheme.surfaceRaised)
    }
}

/// Control column + hairline + results pane: the layout shared by Images,
/// Video, Speech and Embeddings (Files hosts the Library full-width).
package struct StudioScaffold<Controls: View, Footer: View, Results: View>: View {
    @ViewBuilder var controls: Controls
    @ViewBuilder var footer: Footer
    @ViewBuilder var results: Results

    package init(
        @ViewBuilder controls: () -> Controls, @ViewBuilder footer: () -> Footer,
        @ViewBuilder results: () -> Results
    ) {
        self.controls = controls(); self.footer = footer(); self.results = results()
    }

    package var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                StudioControlColumn {
                    controls
                } footer: {
                    footer
                }
                .frame(width: min(396, max(310, proxy.size.width * 0.44)))
                Rectangle().fill(ORBTheme.stroke).frame(width: 1)
                results
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
    }
}

/// Heading for a results/history pane section.
package struct StudioSectionTitle: View {
    let text: String
    package init(_ text: String) { self.text = text }
    package var body: some View {
        Text(text.uppercased())
            .font(ORBFont.caption.weight(.bold))
            .foregroundStyle(ORBTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

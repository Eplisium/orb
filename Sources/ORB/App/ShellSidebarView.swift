import ORBDesign
import SwiftUI

/// One set of destinations for the split column and compact navigation.
/// A scrollable middle keeps the account and expansion controls reachable
/// even when a larger text size or a short window crowds the last group.
struct ShellSidebarView<Activity: View>: View {
    let compact: Bool
    let selection: SidebarSection
    let select: (SidebarSection) -> Void
    let toggleRail: () -> Void
    let count: (SidebarSection) -> Int
    let approvalPending: Bool
    let activity: (SidebarSection) -> Activity
    @FocusState private var focused: SidebarSection?
    @Environment(\.controlSize) private var controlSize

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: compact ? ORBMetrics.spacingXS : ORBMetrics.spacingSM) {
                        ForEach(SidebarGroup.allCases) { group in
                            destinations(group)
                        }
                    }
                    .padding(.vertical, ORBMetrics.spacingXXS)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: selection, initial: true) { _, section in
                    proxy.scrollTo(section)
                }
            }
            Rectangle().fill(ORBTheme.stroke).frame(height: 1).accessibilityHidden(true)
            SidebarAccountChip(compact: compact)
                .padding(.vertical, ORBMetrics.spacingXXS)
        }
        .padding(.horizontal, ORBMetrics.spacingXS)
        .background(ORBTheme.navigation)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("ORB navigation")
    }

    private var header: some View {
        HStack(spacing: ORBMetrics.spacingXS) {
            if !compact {
                ORBMark()
                Text("ORB")
                    .orbFont(.title3, weight: .bold, design: .rounded)
                    .tracking(0.8)
                    .foregroundStyle(ORBTheme.textPrimary)
                Spacer(minLength: 0)
            }
            ORBIconButton(
                systemImage: compact ? "chevron.forward.2" : "chevron.backward.2",
                label: compact ? "Expand sidebar" : "Collapse to icon rail",
                help: compact ? "Show section names" : "Show icons only",
                action: toggleRail
            )
        }
        .padding(ORBMetrics.spacingXS)
    }

    private func destinations(_ group: SidebarGroup) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if compact {
                if group != SidebarGroup.allCases.first {
                    Rectangle().fill(ORBTheme.strokeStrong)
                        .frame(height: 1)
                        .padding(.horizontal, ORBMetrics.spacingXS)
                        .padding(.bottom, ORBMetrics.spacingXXS)
                        .accessibilityHidden(true)
                }
            } else {
                Text(group.title)
                    .orbFont(.caption, weight: .semibold)
                    .foregroundStyle(ORBTheme.textSecondary)
                    .padding(.leading, ORBMetrics.spacingSM)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(group.sections) { section in
                destination(section).id(section)
            }
        }
    }

    private func destination(_ section: SidebarSection) -> some View {
        let selected = selection == section
        let total = count(section)
        let waiting = section == .agent && approvalPending
        let value = waiting ? "Waiting for your approval" : SidebarAccessibility.value(count: total, section: section)
        let help = ShellShortcuts.sidebarHelp(for: section)
        return Button {
            focused = section
            select(section)
        } label: {
            HStack(spacing: ORBMetrics.spacingXS) {
                Image(systemName: section.icon)
                    .orbFont(compact ? .title3 : .body, weight: selected ? .semibold : .regular)
                    .foregroundStyle(selected ? ORBTheme.accentLink : ORBTheme.textSecondary)
                    .frame(width: 20)
                if !compact {
                    Text(section.title)
                        .orbFont(.body, weight: selected ? .semibold : .regular)
                        .foregroundStyle(ORBTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    indicator(for: section, waiting: waiting)
                    if total > 0 {
                        Text(total, format: .number)
                            .orbFont(.caption, weight: .medium)
                            .monospacedDigit()
                            .foregroundStyle(ORBTheme.textSecondary)
                            .fixedSize()
                    }
                }
            }
            .padding(.horizontal, compact ? 0 : ORBMetrics.spacingXS)
            .frame(maxWidth: .infinity, minHeight: rowHeight)
            .overlay(alignment: .topTrailing) {
                if compact { indicator(for: section, waiting: waiting).orbFont(.caption) }
            }
        }
        .buttonStyle(ORBNavigationStyle(selected: selected))
        .help((compact || waiting) && !value.isEmpty ? "\(help) · \(value)" : help)
        .accessibilityLabel(section.title)
        .accessibilityValue(value)
        .focused($focused, equals: section)
        .onKeyPress(.upArrow) { move(from: section, by: -1) }
        .onKeyPress(.downArrow) { move(from: section, by: 1) }
    }

    @ViewBuilder
    private func indicator(for section: SidebarSection, waiting: Bool) -> some View {
        if waiting {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(ORBTheme.warning)
                .accessibilityHidden(true) // The button speaks the status.
        } else {
            activity(section)
        }
    }

    private var rowHeight: CGFloat {
        if compact { return ORBMetrics.navigationRowHeight + ORBMetrics.spacingXXS }
        return controlSize == .small ? ORBMetrics.minHitTarget : ORBMetrics.navigationRowHeight
    }

    private func move(from section: SidebarSection, by step: Int) -> KeyPress.Result {
        let order = ShellShortcuts.sidebarOrder
        guard let index = order.firstIndex(of: section), order.indices.contains(index + step) else { return .ignored }
        let next = order[index + step]
        focused = next
        select(next)
        return .handled
    }
}

import ORBCore
import ORBDesign
import SwiftUI

/// One contiguous tool burst in the transcript. Do not infer completion from
/// output alone: executing commands can already have a live tail in `result`.
struct ToolTimeline {
    struct Group: Identifiable {
        let id: String
        let name: String
        var calls: [ToolCallDisplay]
        var failures: Int { calls.filter(\.isError).count }
    }

    private(set) var groups: [Group] = []
    private(set) var current: [ToolCallDisplay] = []
    private(set) var interrupted: [ToolCallDisplay] = []
    private(set) var unresolved: [ToolCallDisplay] = []

    init(_ calls: [ToolCallDisplay]) {
        for call in calls {
            if call.isInterrupted {
                interrupted.append(call)
            } else if call.isExecuting {
                current.append(call)
            } else if call.result == nil && !call.isError {
                unresolved.append(call)
            } else if let last = groups.indices.last, groups[last].name == call.name {
                groups[last].calls.append(call)
            } else {
                groups.append(Group(id: call.id, name: call.name, calls: [call]))
            }
        }
    }
}

/// The current action is always visible, independent of the disclosure state
/// of completed work. Approval remains solely with ApprovalSheetModifier.
struct ToolCallActivityGroup: View {
    let toolCalls: [ToolCallDisplay]
    let accent: Color
    let isStreaming: Bool

    var body: some View {
        let timeline = ToolTimeline(toolCalls)
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
            if timeline.groups.count > 1 {
                let completed = timeline.groups.reduce(0) { $0 + $1.calls.count }
                let failed = timeline.groups.reduce(0) { $0 + $1.failures }
                DisclosureGroup {
                    completedGroups(timeline.groups)
                } label: {
                    summary("\(completed) tool calls", failures: failed)
                }
            } else {
                completedGroups(timeline.groups)
            }
            ForEach(timeline.interrupted) { call in activity(call, isLive: false) }
            ForEach(timeline.current) { call in activity(call, isLive: isStreaming) }
            if !timeline.unresolved.isEmpty {
                DisclosureGroup {
                    cards(timeline.unresolved)
                } label: {
                    let name = timeline.unresolved.first?.name ?? ""
                    let detail = timeline.unresolved.count == 1 ? name : "\(timeline.unresolved.count) tool calls"
                    Text(isStreaming ? "Pending · \(detail)" : "No result · \(detail)")
                        .orbFont(size: 12, weight: .medium)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, ORBMetrics.spacingSM)
        .padding(.vertical, ORBMetrics.spacingXXS)
        .overlay(alignment: .leading) {
            Capsule().fill(.orbSurface(0.15)).frame(width: 2).accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func activity(_ call: ToolCallDisplay, isLive: Bool) -> some View {
        Label(isLive ? "Running \(call.name)" : "Interrupted · \(call.name)", systemImage: isLive ? "play.circle" : "pause.circle")
            .orbFont(size: 12, weight: .semibold)
            .foregroundStyle(ORBTheme.accentLink)
        ToolCallCard(toolCall: call, accent: accent, isLive: isLive)
    }

    private func completedGroups(_ groups: [ToolTimeline.Group]) -> some View {
        ForEach(groups) { group in
            if group.calls.count == 1, let call = group.calls.first {
                ToolCallCard(toolCall: call, accent: accent, showsArgumentPreview: false)
            } else {
                DisclosureGroup {
                    cards(group.calls)
                } label: {
                    summary("\(group.name) × \(group.calls.count)", failures: group.failures)
                }
            }
        }
    }

    private func summary(_ title: String, failures: Int) -> some View {
        HStack(spacing: ORBMetrics.spacingXS) {
            Image(systemName: failures > 0 ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(failures > 0 ? ORBTheme.danger : ORBTheme.success)
                .accessibilityHidden(true)
            Text(title).lineLimit(1).truncationMode(.middle)
            if failures > 0 {
                Text("\(failures) failed").foregroundStyle(ORBTheme.danger).fixedSize()
            }
        }
        .orbFont(size: 12, weight: .medium)
        .frame(minHeight: 28)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(failures > 0 ? "\(title), \(failures) failed" : "\(title), completed")
    }

    private func cards(_ calls: [ToolCallDisplay]) -> some View {
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
            ForEach(calls) { call in
                ToolCallCard(toolCall: call, accent: accent)
            }
        }
    }
}

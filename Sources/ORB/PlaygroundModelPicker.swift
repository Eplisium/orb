import AppKit
import ORBCore
import ORBDesign
import SwiftUI

// Split out of PlaygroundCommon.swift for readability.
// Shared playground components live in PlaygroundCommon.swift.

// MARK: - Model Picker

struct PlaygroundModelPicker: View {
    let models: [ModelInfo]
    let favoriteIds: Set<String>
    @Binding var selectedModelId: String
    @Binding var searchText: String
    var toolCapableOnly: Binding<Bool>?
    var defaultModelId: Binding<String>?
    var defaultLabel: String?
    let accent: Color
    let toggleFavorite: (ModelInfo) -> Void
    let dismiss: () -> Void

    @State private var sortField: SortField = .name
    @State private var sortOrder: SortOrder = .ascending
    @State private var recentIds: [String] = []
    /// Keyboard highlight, an index into `ModelPickerKeyboard.flattened`.
    @State private var highlighted = 0
    @FocusState private var searchFocused: Bool

    private var toolFilter: Bool { toolCapableOnly?.wrappedValue ?? false }

    private var sections: [AgentModelSection] {
        AgentModelCatalog.sections(
            models: models,
            favoriteIds: favoriteIds,
            searchText: searchText,
            toolCapableOnly: toolFilter,
            recentIds: recentIds,
            sortField: sortField,
            sortOrder: sortOrder
        )
    }

    private func move(_ delta: Int, in sections: [AgentModelSection]) -> KeyPress.Result {
        let count = ModelPickerKeyboard.flattened(sections).count
        guard count > 0 else { return .ignored }
        highlighted = ModelPickerKeyboard.moved(highlighted, by: delta, count: count)
        return .handled
    }

    var body: some View {
        let sections = self.sections
        let resultCount = sections.reduce(0) { $0 + $1.models.count }
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Choose a model").orbFont(size: 15, weight: .semibold).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("\(resultCount) results").monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search models, providers, or IDs", text: $searchText)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        // Keyboard-only flow: type, ↑/↓ to move the
                        // highlight, Return to pick it, Esc to clear or close.
                        .onSubmit {
                            if let model = ModelPickerKeyboard.selection(in: sections, highlighted: highlighted) { select(model) }
                        }
                        .onKeyPress(.downArrow) { move(1, in: sections) }
                        .onKeyPress(.upArrow) { move(-1, in: sections) }
                        .onKeyPress(.escape) {
                            if searchText.isEmpty { dismiss() } else { searchText = "" }
                            return .handled
                        }
                        .accessibilityHint("Use the up and down arrows to move through results and Return to choose")
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.orbSurface(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 8) {
                    sortMenu
                    directionButton
                    Spacer(minLength: 0)
                    if let toolCapableOnly {
                        Toggle("Tool support", isOn: toolCapableOnly)
                            .orbFont(size: 12, weight: .medium)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .help("Only show models with function calling")
                    }
                }
            }
            .padding(16)

            Divider()

            if let empty = AgentModelCatalog.emptyState(catalogIsEmpty: models.isEmpty, hasResults: !sections.isEmpty) {
                // An empty catalog is not a failed search: say which it is.
                ContentUnavailableView(
                    empty.title,
                    systemImage: empty == .catalogNotLoaded ? "arrow.clockwise" : "cpu",
                    description: Text(empty.guidance(toolCapableOnly: toolFilter))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let rows = ModelPickerKeyboard.flattened(sections)
                let highlightedRow = rows.indices.contains(highlighted) ? rows[highlighted].rowID : nil
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: ORBMetrics.spacingXXS, pinnedViews: [.sectionHeaders]) {
                            ForEach(sections) { section in
                                Section {
                                    ForEach(section.models) { model in
                                        let rowID = ModelPickerKeyboard.rowID(section: section, model: model)
                                        modelRow(model, isHighlighted: rowID == highlightedRow)
                                            .id(rowID)
                                    }
                                } header: {
                                    HStack {
                                        if section.title == "Favorites" {
                                            Image(systemName: "star.fill")
                                                .foregroundStyle(.yellow)
                                        } else if section.title == "Recents" {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(section.title)
                                        Spacer()
                                        Text("\(section.models.count)")
                                    }
                                    .orbFont(size: 11, weight: .bold)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 7)
                                    .background(ORBTheme.surfaceRaised)
                                    .accessibilityAddTraits(.isHeader)
                                }
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: highlightedRow) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            Divider()
            HStack(spacing: ORBMetrics.spacingSM) {
                if defaultModelId != nil {
                    Label("Pin for new \(defaultLabel ?? "playground") sessions", systemImage: "pin")
                }
                Spacer(minLength: 0)
                Text("↑↓ Navigate   ↩ Choose")
            }
            .orbFont(size: 11, weight: .medium)
            .foregroundStyle(.secondary)
            .padding(ORBMetrics.spacingSM)
        }
        .frame(width: 440, height: 492)
        .onAppear {
            recentIds = ModelRecentsStore().recentIds()
            searchFocused = true
        }
        .onChange(of: searchText) { _, _ in highlighted = 0 }
        .onChange(of: toolFilter) { _, _ in highlighted = 0 }
        .onChange(of: favoriteIds) { _, _ in highlighted = 0 }
        .onChange(of: sortField) { _, _ in highlighted = 0 }
        .onChange(of: sortOrder) { _, _ in highlighted = 0 }
    }

    private func select(_ model: ModelInfo) {
        selectedModelId = model.id
        dismiss()
    }

    // MARK: - Sorting controls

    private var sortMenu: some View {
        Menu {
            ForEach(SortField.allCases) { field in
                Button {
                    sortField = field
                } label: {
                    if sortField == field {
                        Label(field.rawValue, systemImage: "checkmark")
                    } else {
                        Text(field.rawValue)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                Text("Sort: \(sortField.rawValue)")
            }
            .orbFont(size: 11, weight: .medium)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.orbSurface(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort models by name, context, cost, date added, provider, or Elo")
    }

    private var directionButton: some View {
        Button {
            sortOrder = (sortOrder == .ascending) ? .descending : .ascending
        } label: {
            Image(systemName: sortOrder == .ascending ? "arrow.up" : "arrow.down")
                .orbFont(size: 11, weight: .semibold)
                .frame(width: 24, height: 24)
                .background(.orbSurface(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sortOrder == .ascending ? "Sort descending" : "Sort ascending")
        .help(sortOrder == .ascending ? "Ascending (click for descending)" : "Descending (click for ascending)")
    }

    private func modelRow(_ model: ModelInfo, isHighlighted: Bool = false) -> some View {
        let selected = selectedModelId == model.id
        let favorite = favoriteIds.contains(model.id)
        let isDefault = defaultModelId?.wrappedValue == model.id
        return HStack(spacing: 10) {
            Button {
                select(model)
            } label: {
                HStack(spacing: 10) {
                    ProviderMark(provider: model.provider, fallback: String(model.provider.prefix(1)).uppercased(), size: 30)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(model.name)
                                .orbFont(size: 13, weight: .semibold)
                                .lineLimit(1)
                            if model.isFree {
                                Text("FREE")
                                    .orbFont(size: 11, weight: .bold)
                                    .foregroundStyle(.green)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(model.provider).lineLimit(1)
                            Text("•")
                            Text(model.contextLengthFormatted)
                            if model.supportsTools {
                                Image(systemName: "wrench.and.screwdriver").accessibilityLabel("Tool support")
                            }
                            if model.supportsReasoning {
                                Image(systemName: "brain").accessibilityLabel("Reasoning support")
                            }
                        }
                        .orbFont(size: 11, weight: .medium)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(accent)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(model.id)

            if let defaultModelId {
                Button {
                    defaultModelId.wrappedValue = isDefault ? "" : model.id
                } label: {
                    Image(systemName: isDefault ? "pin.fill" : "pin")
                        .orbFont(size: 11, weight: .semibold)
                        .foregroundStyle(isDefault ? accent : Color.secondary)
                        .frame(width: ORBMetrics.minHitTarget, height: ORBMetrics.minHitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDefault ? "Clear default, \(model.name)" : "Set \(model.name) as default")
                .help(isDefault ? "Clear \(defaultLabel ?? "playground") default" : "Set as \(defaultLabel ?? "playground") default")
            }

            Button {
                toggleFavorite(model)
            } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .orbFont(size: 11, weight: .semibold)
                    .foregroundStyle(favorite ? Color.yellow : Color.secondary)
                    .frame(width: ORBMetrics.minHitTarget, height: ORBMetrics.minHitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(favorite ? "Remove \(model.name) from Favorites" : "Add \(model.name) to Favorites")
            .help(favorite ? "Remove from Favorites" : "Add to Favorites")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(selected ? ORBTheme.selection : isHighlighted ? ORBTheme.accentSubtle : Color.clear)
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .stroke(
                    isHighlighted ? accent.opacity(0.65) : selected ? accent.opacity(0.28) : Color.clear,
                    lineWidth: isHighlighted ? 1.5 : 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9))

    }
}

/// Keyboard navigation over the picker's sectioned results. A model can
/// appear in more than one section (a favorite that is also recent), so rows
/// are identified by section and model.
enum ModelPickerKeyboard {
    struct Row: Equatable {
        let rowID: String
        let model: ModelInfo

        static func == (lhs: Row, rhs: Row) -> Bool { lhs.rowID == rhs.rowID }
    }

    static func rowID(section: AgentModelSection, model: ModelInfo) -> String { "\(section.id)|\(model.id)" }

    static func flattened(_ sections: [AgentModelSection]) -> [Row] {
        sections.flatMap { section in section.models.map { Row(rowID: rowID(section: section, model: $0), model: $0) } }
    }

    /// Moves the highlight, stopping at the first and last rows.
    static func moved(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(min(index, count - 1) + delta, 0), count - 1)
    }

    /// What Return picks: the highlighted row, else the first result.
    static func selection(in sections: [AgentModelSection], highlighted: Int) -> ModelInfo? {
        let rows = flattened(sections)
        guard !rows.isEmpty else { return nil }
        return rows[min(max(highlighted, 0), rows.count - 1)].model
    }
}

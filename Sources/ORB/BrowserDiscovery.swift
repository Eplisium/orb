import ORBCore
import ORBDesign
import SwiftUI

/// Always resolve saved IDs against the current catalog. Browsing does not
/// record usage: Chat and Agent own the existing recents store.
struct BrowserDiscovery {
    struct Suggestion: Identifiable {
        let title: String
        let first: ModelInfo
        let second: ModelInfo
        var id: String { title }
        var ids: [String] { [first.id, second.id] }
    }

    let recent: [ModelInfo]
    let favorites: [ModelInfo]
    let releases: [ModelInfo]
    let suggestions: [Suggestion]

    init(catalog: [ModelInfo], recents: [String], favorites favoriteIDs: Set<String>) {
        let lookup = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        recent = Array(recents.filter { seen.insert($0).inserted }.compactMap { lookup[$0] }.prefix(3))
        let ordered = lookup.values.sorted { a, b in
            let left = a.created ?? 0
            let right = b.created ?? 0
            return left == right ? a.id < b.id : left > right
        }
        favorites = Array(ordered.filter { favoriteIDs.contains($0.id) }.prefix(3))
        let candidates = ordered.filter { !$0.isBatchOnly && !$0.isAlias && !$0.hasExpired }
        var released = Set<String>()
        releases = Array(candidates.filter { ($0.created ?? 0) > 0 && released.insert(NewModelCount.baseID($0.id)).inserted }.prefix(4))

        // Prefer different authors and like-for-like tasks. Never compare a
        // :free or :extended variant with its own base model.
        var pairs: [Suggestion] = []
        func suggest(_ title: String, matching matches: (ModelInfo) -> Bool) {
            guard pairs.count < 2, let first = candidates.first(where: matches) else { return }
            let base = NewModelCount.baseID(first.id)
            let peers = candidates.filter { matches($0) && NewModelCount.baseID($0.id) != base }
            guard let second = peers.first(where: { $0.provider != first.provider }) ?? peers.first,
                !pairs.contains(where: { Set($0.ids) == [first.id, second.id] })
            else { return }
            pairs.append(Suggestion(title: title, first: first, second: second))
        }
        suggest("Tool calling") { $0.isChatCapable && $0.supportsTools }
        suggest("Image generation") { $0.supportsImageOutput }
        suggest("Reasoning") { $0.isChatCapable && $0.supportsReasoning }
        suggest("Chat") { $0.isChatCapable }
        suggest("Embeddings") { $0.supportsEmbeddingsAPI }
        suggestions = pairs
    }
}

struct BrowserDiscoveryView: View {
    let vm: BrowserViewModel
    @Environment(ShellController.self) private var shell
    @AppStorage(PriceUnit.defaultsKey) private var unit: PriceUnit = .perMillion
    @State private var recentIDs: [String] = []

    var body: some View {
        if vm.api.catalog.isEmpty {
            if vm.api.isLoading {
                ProgressView("Loading the OpenRouter catalog…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ORBEmptyState(
                    title: "No catalog available", systemImage: "tray",
                    message: "Refresh to load models and compare their capabilities.",
                    actionTitle: "Refresh Models", action: { Task { await vm.refresh() } })
            }
        } else {
            let page = BrowserDiscovery(catalog: vm.api.catalog, recents: recentIDs, favorites: vm.favoriteIds)
            ScrollView {
                VStack(alignment: .leading, spacing: ORBMetrics.spacingLG) {
                    VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
                        Text("Discover models").orbFont(size: 22, weight: .semibold)
                        Text("\(vm.listedCatalogCount) models · \(max(vm.providerOptions.count - 1, 0)) authors")
                            .font(ORBFont.footnote).foregroundStyle(.secondary)
                    }
                    comparisons(page)
                    shelf("Recently used", models: page.recent, empty: "Models you use in Chat or Agent appear here.")
                    shelf("Favorites", models: page.favorites, empty: "Star a model to keep it here.")
                    shelf("New releases", models: page.releases, empty: "No dated releases in this catalog.", showDate: true)
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(ORBMetrics.spacingLG)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { recentIDs = ModelRecentsStore().recentIds() }
        }
    }

    @ViewBuilder
    private func comparisons(_ page: BrowserDiscovery) -> some View {
        // An explicit selection takes precedence over a suggested pair;
        // don't silently replace a comparison the user has been building.
        if !vm.compareIDs.isEmpty {
            VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
                Text("Your comparison").font(ORBFont.headline)
                Text(vm.compareModels.map(\.displayTitle).joined(separator: " · ")).foregroundStyle(.secondary)
                Button(vm.compareIDs.count > 1 ? "Compare models" : "Add another model…") { shell.send(.openCompare) }
            }
        } else if !page.suggestions.isEmpty {
            VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
                Text("Suggested comparisons").font(ORBFont.headline)
                ForEach(page.suggestions) { pair in
                    Button {
                        shell.send(.openCompareWith(pair.ids))
                    } label: {
                        HStack(spacing: ORBMetrics.spacingSM) {
                            VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
                                Text(pair.title).font(ORBFont.footnote.weight(.semibold)).foregroundStyle(ORBTheme.accentLink)
                                Text("\(pair.first.displayTitle) vs. \(pair.second.displayTitle)")
                                    .font(ORBFont.body).lineLimit(3).multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "rectangle.split.2x1").foregroundStyle(ORBTheme.accentLink)
                        }
                        .padding(ORBMetrics.spacingSM)
                        .background(ORBTheme.accentSubtle, in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Compare \(pair.first.id) and \(pair.second.id)")
                    .accessibilityLabel("Compare \(pair.first.name) and \(pair.second.name) for \(pair.title)")
                }
            }
        }
    }

    private func shelf(_ title: String, models: [ModelInfo], empty: String, showDate: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
            Text(title).font(ORBFont.headline)
            if models.isEmpty {
                Text(empty).font(ORBFont.footnote).foregroundStyle(.secondary)
            }
            ForEach(models) { model in
                let facts = vm.rowFacts(for: model, unit: unit)
                Button {
                    shell.send(.selectModel(model.id))
                } label: {
                    HStack(spacing: ORBMetrics.spacingSM) {
                        ProviderMark(provider: model.provider, fallback: facts.avatarLetter, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(facts.title).font(ORBFont.body.weight(.medium)).lineLimit(1)
                            Text(facts.author).font(ORBFont.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        ViewThatFits(in: .horizontal) {
                            Text(showDate ? model.createdFormatted : facts.price).fixedSize()
                            if facts.context != "N/A" { Text(facts.context + " ctx").fixedSize() }
                            EmptyView()
                        }
                        .font(ORBFont.caption).monospacedDigit().foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, ORBMetrics.spacingXXS)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.id)
                .accessibilityLabel("Show \(model.name)")
            }
        }
    }
}

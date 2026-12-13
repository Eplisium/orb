import ORBCore
import ORBDesign
import SwiftUI

// MARK: - Model Row

/// Callbacks a row needs; rows take plain values plus these so a change to
/// one model's state does not invalidate every row via the whole view model.
struct ModelRowActions {
    var toggleFavorite: (ModelInfo) -> Void
    var toggleCompare: (ModelInfo) -> Void
    var copyID: (ModelInfo) -> Void
    var chat: (ModelInfo) -> Void
    var agent: (ModelInfo) -> Void
}

/// A model list row. Equatable on its value inputs (the callbacks always
/// route to the same view model), so with `.equatable()` SwiftUI skips rows
/// whose model, facts and flags did not change.
struct ModelRowView: View, Equatable {
    let model: ModelInfo
    /// Precomputed once per catalog and price unit by the view model.
    let facts: ModelRowFacts
    let isFavorite: Bool
    let isComparing: Bool
    let compact: Bool
    let isCopied: Bool
    var isSelected: Bool = false
    let actions: ModelRowActions
    @State private var isHovered = false

    nonisolated static func == (lhs: ModelRowView, rhs: ModelRowView) -> Bool {
        lhs.model.id == rhs.model.id && lhs.facts == rhs.facts
            && lhs.isFavorite == rhs.isFavorite && lhs.isComparing == rhs.isComparing
            && lhs.compact == rhs.compact && lhs.isCopied == rhs.isCopied
            && lhs.isSelected == rhs.isSelected
            && lhs.model.apiRoutes == rhs.model.apiRoutes
            && lhs.model.outputModalities == rhs.model.outputModalities
    }

    private var handoff: Set<ModelHandoff.Destination> { ModelHandoff.available(for: model) }

    private func factsLine(_ facts: ModelRowFacts, price: String, elo: Bool, icons: Bool) -> some View {
        HStack(spacing: 10) {
            if facts.context != "N/A" { Text(facts.context + " ctx").monospacedDigit() }
            Text(price)
                .monospacedDigit()
                .foregroundStyle(model.isFree ? ORBTheme.success : Color.secondary)
            if elo, let value = model.bestDesignElo { Text("Elo \(Int(value))") }
            if icons { capabilityIcons(facts.capabilities) }
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func titleText(_ facts: ModelRowFacts) -> some View {
        Text(facts.title)
            .font(ORBFont.body.weight(.medium))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    var body: some View {
        let available = handoff
        HStack(spacing: 10) {
            ProviderMark(provider: model.provider, fallback: facts.avatarLetter, size: compact ? 22 : 28)
                .help(facts.author).accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            titleText(facts)
                            Text(facts.slug).orbFont(size: 11, design: .monospaced).foregroundStyle(.secondary).lineLimit(1)
                        }
                        HStack(spacing: 6) {
                            titleText(facts)
                            Text(facts.author).font(ORBFont.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        titleText(facts)
                    }
                    .help(model.id)
                    if model.isAlias {
                        Text("ALIAS").orbFont(size: 11, weight: .bold).foregroundStyle(ORBTheme.accentLink)
                            .fixedSize()
                    }
                    if model.isBatchOnly {
                        Text("BATCH API").orbFont(size: 11, weight: .bold).foregroundStyle(.secondary)
                            .fixedSize()
                            .help(ModelHandoff.unavailableReason(.chat, for: model) ?? "Batch API")
                    }
                    if model.hasExpired {
                        Text("EXPIRED").orbFont(size: 11, weight: .bold).foregroundStyle(.red)
                    }
                }
                if !compact, let line = facts.oneLiner {
                    Text(line)
                        .font(ORBFont.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // Drop the least important facts first instead of truncating every one ("1.0M c…", "$0.10…").
                ViewThatFits(in: .horizontal) {
                    factsLine(facts, price: facts.price, elo: true, icons: true)
                    factsLine(facts, price: facts.compactPrice, elo: true, icons: true)
                    factsLine(facts, price: facts.compactPrice, elo: false, icons: true)
                    factsLine(facts, price: facts.compactPrice, elo: false, icons: false)
                }
                .font(ORBFont.caption)
                .foregroundStyle(.secondary)
                .help("\(facts.context) context · \(facts.price)")
            }

            Spacer(minLength: 0)

            quickActions(available)
        }
        .padding(.vertical, compact ? 2 : 6)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        // One labelled, selectable element per row (model + provider +
        // state). The hover-only quick buttons are reachable as named
        // actions below.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ModelRowAccessibility.label(model, isFavorite: isFavorite, isComparing: isComparing))
        .accessibilityValue(ModelRowAccessibility.value(facts))
        .accessibilityHint("Shows the model's details")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            Button(isFavorite ? "Remove from favorites" : "Add to favorites") { actions.toggleFavorite(model) }
            Button(isComparing ? "Remove from compare" : "Add to compare") { actions.toggleCompare(model) }
            Button("Copy model ID") { actions.copyID(model) }
            if available.contains(.chat) {
                Button("Chat with this model") { actions.chat(model) }
            }
            if available.contains(.agent) {
                Button("Use in the Agent") { actions.agent(model) }
            }
            ForEach(StudioHandoff.targets(for: model)) { target in
                Button(target.label) { StudioHandoff.open(target, modelID: model.id) }
            }
        }
        .contextMenu {
            Button {
                actions.copyID(model)
            } label: {
                Label("Copy Model ID", systemImage: "doc.on.doc")
            }
            Button {
                actions.toggleFavorite(model)
            } label: {
                Label(
                    isFavorite ? "Remove Favorite" : "Add Favorite",
                    systemImage: isFavorite ? "star.slash" : "star")
            }
            Button {
                actions.toggleCompare(model)
            } label: {
                Label(isComparing ? "Remove from Compare" : "Add to Compare", systemImage: "rectangle.split.3x1")
            }
            Divider()
            if available.contains(.chat) {
                Button {
                    actions.chat(model)
                } label: {
                    Label("Chat with this Model", systemImage: "bubble.left")
                }
            } else {
                Button {
                } label: {
                    Label(model.isBatchOnly ? "Batch API only: can't chat" : "Can't chat with this model", systemImage: "bubble.left")
                }
                .disabled(true)
            }
            if available.contains(.agent) {
                Button {
                    actions.agent(model)
                } label: {
                    Label("Run in Agent", systemImage: "wand.and.stars")
                }
            } else if available.contains(.chat) {
                Button {
                } label: {
                    Label("Agent needs tool calling", systemImage: "wand.and.stars")
                }
                .disabled(true)
            }
            ForEach(StudioHandoff.targets(for: model)) { target in
                Button {
                    StudioHandoff.open(target, modelID: model.id)
                } label: {
                    Label(target.label, systemImage: target.icon)
                }
            }
            if let url = model.openRouterURL {
                Divider()
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("Open on OpenRouter", systemImage: "safari")
                }
            }
        }
    }

    private func quickActions(_ available: Set<ModelHandoff.Destination>) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                Button {
                    actions.toggleCompare(model)
                } label: {
                    Image(systemName: isComparing ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isComparing ? ORBTheme.accentLink : Color.secondary)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isComparing ? "Remove from compare" : "Add to compare")
                .accessibilityLabel(isComparing ? "Remove from compare" : "Add to compare")
                Button {
                    actions.toggleFavorite(model)
                } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .foregroundStyle(isFavorite ? Color.yellow : Color.secondary)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isFavorite ? "Remove from favorites" : "Add to favorites")
                .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
            }
            if !compact {
                HStack(spacing: 2) {
                    Button {
                        actions.chat(model)
                    } label: {
                        Image(systemName: "bubble.left").foregroundStyle(.secondary)
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hiddenUnless(isHovered && available.contains(.chat))
                    .help("Chat with this model")
                    .accessibilityLabel("Chat with this model")

                    Button {
                        actions.copyID(model)
                    } label: {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(isCopied ? ORBTheme.success : Color.secondary)
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hiddenUnless(isHovered || isCopied)
                    .help("Copy model ID")
                    .accessibilityLabel("Copy model ID")
                }
            }
        }
        .orbFont(size: 14)
    }

    /// Neutral glyphs, capped, with the full list in the tooltip.
    @ViewBuilder
    private func capabilityIcons(_ caps: [ModelRowFacts.Badge]) -> some View {
        if !caps.isEmpty {
            HStack(spacing: 5) {
                ForEach(Array(caps.prefix(Self.maxCapabilityIcons).enumerated()), id: \.offset) { _, cap in
                    Image(systemName: cap.icon).orbFont(size: 11).help(cap.name)
                }
                if caps.count > Self.maxCapabilityIcons {
                    Text("+\(caps.count - Self.maxCapabilityIcons)").lineLimit(1)
                }
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Capabilities: " + caps.map(\.name).joined(separator: ", "))
        }
    }

    private static let maxCapabilityIcons = 4

}

extension View {
    /// Invisible controls must not be clickable or read by VoiceOver; the
    /// row exposes the same actions as accessibility actions instead.
    fileprivate func hiddenUnless(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

// MARK: - Model Detail

enum ModelDetailTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case providers = "Providers"
    case api = "API"
    case notes = "Notes"
    var id: String { rawValue }
}

struct ModelDetailView: View {
    let model: ModelInfo
    var viewModel: BrowserViewModel
    @Environment(ShellController.self) private var shell
    @AppStorage(PriceUnit.defaultsKey) private var priceUnit: PriceUnit = .perMillion
    @State private var notes: String = ""
    /// Last value written, so navigation doesn't rewrite unchanged notes
    /// (and never creates empty rows for models nobody annotated).
    @State private var savedNotes: String = ""
    @State private var notesDebounceTask: Task<Void, Never>?
    @State private var tab: ModelDetailTab = .overview

    var body: some View {
        VStack(spacing: 0) {
            stickyHeader
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch tab {
                    case .overview:
                        statsGrid
                        capabilitySection
                        descriptionSection
                        benchmarksSection
                        parametersSection
                    case .providers:
                        endpointComparison
                        providersSection
                    case .api:
                        ModelSnippetPanel(model: model)
                    case .notes:
                        notesTab
                    }
                    Spacer()
                }
                .padding(ORBMetrics.spacingMD)
            }
            .id(model.id)
        }
        .onAppear {
            notes = viewModel.db.getNotes(model.id)
            savedNotes = notes
        }
        .onChange(of: model.id) { oldID, _ in
            notesDebounceTask?.cancel()
            flushNotes(oldID)
            notes = viewModel.db.getNotes(model.id)
            savedNotes = notes
        }
        .onDisappear {
            notesDebounceTask?.cancel()
            flushNotes(model.id)
        }
    }

    private var detailActions: some View {
        let available = ModelHandoff.available(for: model)
        let targets = StudioHandoff.targets(for: model)
        let comparing = viewModel.isComparing(model.id)
        return FlowLayout(spacing: ORBMetrics.spacingXS) {
            if available.contains(.chat) {
                Button {
                    shell.send(.chatWithModel(model.id))
                } label: {
                    Label("Chat", systemImage: "bubble.left")
                }
                .buttonStyle(.borderedProminent).tint(ORBTheme.accent)
                .help("Start a chat with this model")
                .accessibilityLabel("Chat with \(model.displayTitle)")
                Button {
                    shell.send(.agentWithModel(model.id))
                } label: {
                    Label("Agent", systemImage: "wand.and.stars")
                }
                .disabled(!available.contains(.agent))
                .help(ModelHandoff.unavailableReason(.agent, for: model) ?? "Run this model in the Agent")
                .accessibilityLabel("Use \(model.displayTitle) in the Agent")
            }
            ForEach(targets) { target in
                Button {
                    StudioHandoff.open(target, modelID: model.id)
                } label: {
                    Label(target.label, systemImage: target.icon)
                }
                .help("\(target.label) with \(model.displayTitle)")
            }
            Button {
                viewModel.toggleCompare(model.id)
            } label: {
                Label(comparing ? "In Compare" : "Compare", systemImage: comparing ? "checkmark.square.fill" : "rectangle.split.2x1")
            }
            .help(comparing ? "Remove from comparison" : "Add to comparison")
            .accessibilityLabel(comparing ? "Remove from comparison" : "Add to comparison")
        }
        .controlSize(.regular)
    }

    private func utilities(isFav: Bool) -> some View {
        HStack(spacing: ORBMetrics.spacingXS) {
            Button {
                viewModel.selectModel(nil)
            } label: {
                Label("Discover", systemImage: "chevron.left")
            }
            .help("Return to model discovery")
            Spacer(minLength: 0)
            HStack(spacing: ORBMetrics.spacingXS) {
                Button {
                    viewModel.toggleFavorite(model)
                } label: {
                    Label(isFav ? "Favorited" : "Favorite", systemImage: isFav ? "star.fill" : "star")
                }
                .help(isFav ? "Remove from favorites" : "Add to favorites")
                .accessibilityLabel(isFav ? "Remove \(model.name) from favorites" : "Add \(model.name) to favorites")
                .accessibilityValue(isFav ? "Favorite" : "Not a favorite")
                Button {
                    viewModel.copyModelId(model)
                } label: {
                    Label(
                        viewModel.copiedModelId == model.id ? "Copied" : "Copy ID",
                        systemImage: viewModel.copiedModelId == model.id ? "checkmark" : "doc.on.doc")
                }
                .help("Copy the model ID")
                .accessibilityLabel("Copy model ID \(model.id)")

                if let url = model.openRouterURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label("Open on OpenRouter", systemImage: "safari")
                    }
                    .help("Open on OpenRouter")
                    .accessibilityLabel("Open \(model.name) on OpenRouter")
                }
            }
            .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
    }

    // MARK: Sticky header

    private var stickyHeader: some View {
        let isFav = viewModel.favoriteIds.contains(model.id)
        return VStack(alignment: .leading, spacing: 10) {
            utilities(isFav: isFav)
            if viewModel.selectedModel?.id == model.id, viewModel.selectionIsOutsideList {
                Label("Not in the current list", systemImage: "eye.slash")
                    .font(ORBFont.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ProviderMark(provider: model.provider, fallback: viewModel.rowFacts(for: model, unit: priceUnit).avatarLetter, size: 20)
                    .accessibilityHidden(true)
                Text(model.provider.uppercased()).lineLimit(1)
                    .font(ORBFont.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if model.isUnofficial { Text("UNOFFICIAL").font(ORBFont.caption.weight(.bold)).foregroundStyle(.orange) }
                if model.isAlias { Text("ALIAS").font(ORBFont.caption.weight(.bold)).foregroundStyle(ORBTheme.accentLink) }
                if model.isBatchOnly {
                    Text("BATCH API").font(ORBFont.caption.weight(.bold)).foregroundStyle(.secondary)
                        .help("Runs only through the Batch API (/api/v1/batches); Chat and Agent can't use it")
                }
                if model.hasExpired {
                    Text("EXPIRED").font(ORBFont.caption.weight(.bold)).foregroundStyle(.red)
                } else if let warning = model.expirationWarning() {
                    Label(warning, systemImage: "clock.badge.exclamationmark")
                        .font(ORBFont.caption.weight(.semibold)).foregroundStyle(.orange)
                        .help("Expires \(model.expirationDate ?? "")")
                }
            }
            if let target = model.aliasTarget {
                Button {
                    shell.send(.selectModel(target.slug))
                } label: {
                    Text("Alias of \(target.name ?? target.slug) →")
                        .font(ORBFont.footnote)
                }
                .buttonStyle(.link)
                .help("Currently routes to \(target.slug). Open that model.")
            }
            Text(model.displayTitle).orbFont(size: 22, weight: .semibold).lineLimit(2)
                .textSelection(.enabled)
            Text(model.id)
                .orbFont(size: 12, design: .monospaced)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            detailActions
            Picker("Section", selection: $tab) {
                ForEach(ModelDetailTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)
        }
        .padding(.horizontal, ORBMetrics.spacingMD)
        .padding(.vertical, ORBMetrics.spacingSM)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    // MARK: Endpoint price/latency comparison

    @ViewBuilder
    private var endpointComparison: some View {
        let eps = viewModel.endpoints
        if eps.count > 1 {
            let cheapest = ModelEndpoint.cheapestInputPrice(in: eps)
            let unit = priceUnit
            let fastest = eps.compactMap { $0.latencyLast30m?.typical }.min()
            let hasStats = EndpointPerformance.hasStats(eps)
            VStack(alignment: .leading, spacing: 6) {
                Text("Price and latency by provider").font(.headline)
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            Text("Provider"); Text("Input / \(unit.suffix)"); Text("Output / \(unit.suffix)")
                            Text("Latency").help(hasStats ? "Median time to first token over the last 30 minutes" : EndpointPerformance.unavailableHelp)
                            Text("Throughput").help(hasStats ? "Median output tokens per second over the last 30 minutes" : EndpointPerformance.unavailableHelp)
                        }
                        .font(ORBFont.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(eps) { ep in
                            GridRow {
                                Text(ep.displayName).lineLimit(1)
                                HStack(spacing: 3) {
                                    Text(PriceDisplay.perToken(ep.pricing?.prompt).map { PriceDisplay.amount(perToken: $0, unit: unit) } ?? "—")
                                    if let c = ep.rankingInputPrice, c == cheapest {
                                        Image(systemName: "checkmark.seal.fill").foregroundStyle(ORBTheme.success)
                                            .help("Cheapest input").accessibilityLabel("Cheapest input")
                                    }
                                }
                                Text(PriceDisplay.perToken(ep.pricing?.completion).map { PriceDisplay.amount(perToken: $0, unit: unit) } ?? "—")
                                HStack(spacing: 3) {
                                    Text(EndpointPerformance.latencyText(ep.latencyLast30m) ?? "—")
                                    if let l = ep.latencyLast30m?.typical, l == fastest, eps.count > 1 {
                                        Image(systemName: "bolt.fill").foregroundStyle(ORBTheme.success)
                                            .help("Lowest latency").accessibilityLabel("Lowest latency")
                                    }
                                }
                                .help(EndpointPerformance.help(ep.latencyLast30m, unit: "ms", what: "Time to first token"))
                                Text(EndpointPerformance.throughputText(ep.throughputLast30m) ?? "—")
                                    .help(EndpointPerformance.help(ep.throughputLast30m, unit: "tokens/s", what: "Output throughput"))
                            }
                            .font(ORBFont.footnote)
                        }
                    }
                }
                if !hasStats {
                    Text("Latency and throughput need a signed-in request; ORB loads provider data anonymously.")
                        .font(ORBFont.caption)
                        .foregroundStyle(.tertiary)
                        .help(EndpointPerformance.unavailableHelp)
                }
            }
        }
    }

    // MARK: Notes tab

    private var notesTab: some View { notesSection }

    private func flushNotes(_ modelID: String) {
        guard notes != savedNotes else {
            viewModel.stageNotes(nil, for: modelID)
            return
        }
        viewModel.saveNotes(notes, for: modelID)
        savedNotes = notes
    }

    // MARK: Description

    @ViewBuilder
    private var descriptionSection: some View {
        if let desc = model.description, !desc.isEmpty {
            // Catalog descriptions are Markdown: links open, bold renders.
            Text(CatalogDescriptionText.attributed(desc))
                .font(.body)
                .foregroundStyle(.secondary)
                .tint(ORBTheme.accentLink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Prices and limits

    private var statsGrid: some View {
        let extras = model.browserPriceLines(unit: priceUnit)
        let input = PriceDisplay.perToken(model.pricing?.prompt)
        let output = PriceDisplay.perToken(model.pricing?.completion)
        return VStack(alignment: .leading, spacing: ORBMetrics.spacingSM) {
            HStack {
                Text("Pricing and limits").font(ORBFont.headline)
                Spacer(minLength: 0)
                Picker("Token prices", selection: $priceUnit) {
                    ForEach(PriceUnit.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize().controlSize(.small)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: ORBMetrics.spacingSM)], spacing: ORBMetrics.spacingSM) {
                if model.isFree {
                    StatCard(title: "Price", value: "Free")
                } else if (input ?? 0) > 0 || (output ?? 0) > 0 || extras.isEmpty {
                    StatCard(title: "Input / \(priceUnit.suffix)", value: tokenRate(model.pricing?.prompt))
                    StatCard(title: "Output / \(priceUnit.suffix)", value: tokenRate(model.pricing?.completion))
                }
                if let context = model.contextLength, context > 0 {
                    StatCard(title: "Context window", value: BrowserFormat.context(context))
                        .help("\(context.formatted()) tokens")
                }
                if let maximum = model.topProvider?.maxCompletionTokens, maximum > 0 {
                    StatCard(title: "Max output", value: BrowserFormat.context(maximum))
                        .help("\(maximum.formatted()) tokens")
                }
            }
            ForEach(extras) { price in
                LabeledContent(price.title) { Text(price.value).monospacedDigit().textSelection(.enabled) }
                    .font(ORBFont.footnote)
            }
            pricingTiersSection
        }
    }

    private func tokenRate(_ raw: String?) -> String {
        if let amount = PriceDisplay.perToken(raw) { return PriceDisplay.amount(perToken: amount, unit: priceUnit) }
        return raw == nil ? "Not listed" : "Variable"
    }

    /// Override tiers (long-context or time-window prices).
    @ViewBuilder
    private var pricingTiersSection: some View {
        let tiers = model.pricing?.tierLines(unit: priceUnit) ?? []
        if !tiers.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Pricing tiers").font(.headline)
                ForEach(tiers) { tier in
                    HStack(alignment: .firstTextBaseline) {
                        Text(tier.title).font(ORBFont.footnote).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(tier.value).font(ORBFont.footnote).monospacedDigit().textSelection(.enabled)
                    }
                }
            }
        }
    }

    // MARK: Capabilities

    private var capabilitySection: some View {
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
            Text("Capabilities").font(ORBFont.headline)
            modalityRow("Accepts", model.inputModalities)
            modalityRow("Produces", model.outputModalities)
            if model.inputModalities.isEmpty && model.outputModalities.isEmpty {
                LabeledContent("Modality", value: model.modalityLabel)
            }
            if model.supportsTools || model.supportsReasoning || model.topProvider?.isModerated == true {
                FlowLayout(spacing: ORBMetrics.spacingXS) {
                    if model.supportsTools { Label("Tool calling", systemImage: ModelCapability.tools.icon) }
                    if model.supportsReasoning { Label("Reasoning", systemImage: ModelCapability.reasoning.icon) }
                    if model.topProvider?.isModerated == true { Label("Moderated", systemImage: "shield") }
                }
                .foregroundStyle(ORBTheme.accentLink)
            }
            if let voices = model.supportedVoices, !voices.isEmpty {
                LabeledContent("Voices", value: String(voices.count))
            }
            Divider()
            LabeledContent("Added", value: model.createdFormatted)
            LabeledContent("Knowledge cutoff", value: model.knowledgeCutoffFormatted)
        }
        .font(ORBFont.footnote)
    }

    @ViewBuilder
    private func modalityRow(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            LabeledContent(label) {
                Text(values.map { $0.capitalized }.joined(separator: ", "))
                    .multilineTextAlignment(.trailing).foregroundStyle(.primary)
            }
        }
    }

    // MARK: Benchmarks

    @ViewBuilder
    private var benchmarksSection: some View {
        if let aa = model.benchmarks?.artificialAnalysis {
            VStack(alignment: .leading, spacing: 8) {
                Text("Artificial Analysis Index")
                    .font(.headline)
                HStack(spacing: 16) {
                    if let i = aa.intelligenceIndex {
                        IndexVBar(label: "Intelligence", value: i, color: .blue)
                    }
                    if let c = aa.codingIndex {
                        IndexVBar(label: "Coding", value: c, color: .green)
                    }
                    if let a = aa.agenticIndex {
                        IndexVBar(label: "Agentic", value: a, color: .purple)
                    }
                    Spacer()
                }
            }
        }

        if let arena = model.benchmarks?.designArena, !arena.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Design Arena (best Elo \(arena.map { Int($0.elo ?? 0) }.max() ?? 0))")
                    .font(.headline)
                FlowLayout(spacing: 6) {
                    ForEach(arena.sorted { ($0.elo ?? 0) > ($1.elo ?? 0) }) { entry in
                        HStack(spacing: 4) {
                            Text(entry.category ?? "?")
                                .orbFont(size: 11, weight: .semibold)
                            Text("\(Int(entry.elo ?? 0))")
                                .orbFont(size: 11, design: .monospaced)
                                .foregroundStyle(.teal)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.teal.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
        }
    }

    // MARK: Providers

    @ViewBuilder
    private var providersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Providers (\(viewModel.endpoints.count))")
                    .font(.headline)
                if viewModel.isLoadingEndpoints {
                    ProgressView().scaleEffect(0.7)
                }
            }
            if viewModel.endpoints.isEmpty && !viewModel.isLoadingEndpoints {
                if let error = viewModel.api.endpointsError {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            viewModel.refetchEndpoints()
                        }
                        .font(.caption)
                    }
                } else {
                    Text("No per-provider data available")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(spacing: 6) {
                    ForEach(viewModel.endpoints) { ep in
                        ProviderRow(model: model, endpoint: ep, unit: priceUnit)
                    }
                }
            }
        }
    }

    // MARK: Parameters

    @ViewBuilder
    private var parametersSection: some View {
        if let params = model.supportedParameters, !params.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Supported Parameters")
                    .font(.headline)
                FlowLayout(spacing: 6) {
                    ForEach(params.sorted(), id: \.self) { param in
                        Text(param)
                            .orbFont(size: 11, design: .monospaced)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.quaternary)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        }
    }

    // MARK: Notes

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Notes")
                .font(.headline)
            Text("Private to this Mac. Saved automatically.")
                .font(ORBFont.caption).foregroundStyle(.secondary)
            TextEditor(text: $notes)
                .font(.body)
                .frame(minHeight: 120)
                .padding(6)
                .background(.quaternary.opacity(0.3))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Notes for \(model.name)")
                .onChange(of: notes) { _, newValue in
                    notesDebounceTask?.cancel()
                    let modelID = model.id
                    // Staged on the view model, which writes it if the app
                    // quits before the pause below ends.
                    viewModel.stageNotes(newValue == savedNotes ? nil : newValue, for: modelID)
                    notesDebounceTask = Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        guard !Task.isCancelled, modelID == model.id, newValue != savedNotes else { return }
                        viewModel.saveNotes(newValue, for: modelID)
                        savedNotes = newValue
                    }
                }
        }
    }
}

// MARK: - Provider Row

struct ProviderRow: View {
    let model: ModelInfo
    let endpoint: ModelEndpoint
    var unit: PriceUnit = .perMillion

    var body: some View {
        HStack(spacing: 12) {
            // Status dot, with the state in words for the tooltip and VoiceOver.
            let status = EndpointStatusPresentation(status: endpoint.status)
            Circle()
                .fill(statusColor(status))
                .frame(width: 8, height: 8)
                .help(status.label)
                .accessibilityLabel(status.label)

            VStack(alignment: .leading, spacing: 2) {
                Text(endpoint.displayName)
                    .orbFont(size: 13, weight: .semibold)
                    .lineLimit(1)
                HStack(spacing: 10) {
                    if let ctx = endpoint.contextLength {
                        Text(ctxFormatted(ctx))
                            .foregroundStyle(.secondary)
                    }
                    if let q = endpoint.quantization, !q.isEmpty, q != "unknown" {
                        Text(q.uppercased())
                            .orbFont(size: 11, weight: .bold, design: .monospaced)
                            .foregroundStyle(.teal)
                    }
                    if let uptime = endpoint.uptimeLast1d.flatMap(EndpointUptime.label) {
                        Text(uptime)
                            .foregroundStyle(.secondary)
                    }
                    if endpoint.supportsImplicitCaching == true {
                        Label("cache", systemImage: "bolt")
                            .foregroundStyle(.yellow)
                    }
                }
                .orbFont(size: 11)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                let lines = model.browserPriceLines(pricing: endpoint.pricing, unit: unit)
                if model.flatImageCharge(endpoint.pricing) == nil,
                    let p = PriceDisplay.perToken(endpoint.pricing?.prompt),
                    let c = PriceDisplay.perToken(endpoint.pricing?.completion)
                {
                    Text("\(PriceDisplay.amount(perToken: p, unit: unit)) in")
                    Text("\(PriceDisplay.amount(perToken: c, unit: unit)) out")
                } else if lines.isEmpty {
                    Text("—")
                }
                ForEach(lines.prefix(2)) { line in
                    Text("\(line.title): \(line.value)")
                }
            }
            .orbFont(size: 11, design: .monospaced)
            .foregroundStyle(.primary)
            .help(model.flatImageCharge(endpoint.pricing) != nil ? "USD per generated image" : "Input and output in USD per \(unit.suffix) tokens")
        }
        .padding(10)
        .background(.quaternary.opacity(0.3))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func statusColor(_ status: EndpointStatusPresentation) -> Color {
        switch status {
        case .available: return ORBTheme.success
        case .degraded: return ORBTheme.danger
        case .unknown: return Color.secondary.opacity(0.5)
        }
    }

    private func ctxFormatted(_ ctx: Int) -> String {
        if ctx >= 1_000_000 { return String(format: "%.1fM ctx", Double(ctx) / 1_000_000) }
        if ctx >= 1000 { return "\(ctx / 1000)K ctx" }
        return "\(ctx) ctx"
    }
}

// MARK: - Stat Card

private struct StatCard: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
            Text(title).font(ORBFont.caption).foregroundStyle(.secondary)
            Text(value).orbFont(size: 17, weight: .semibold).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ORBMetrics.spacingSM)
        .background(.orbSurface(0.05), in: RoundedRectangle(cornerRadius: ORBMetrics.cardRadius))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Index VBar

struct IndexVBar: View {
    let label: String
    let value: Double
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(Int(value))")
                .orbFont(size: 14, weight: .bold, design: .monospaced)
                .foregroundStyle(color)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.quaternary)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(color)
                        .frame(width: geo.size.width * CGFloat(min(value, 100) / 100))
                }
            }
            .frame(height: 8)
            Text(label)
                .orbFont(size: 11)
                .foregroundStyle(.secondary)
        }
        .frame(width: 90)
    }
}

// MARK: - API snippet

/// The detail pane's API tab: a ready-to-paste request for this model in
/// curl, Python or TypeScript. The key is always the `$OPENROUTER_API_KEY`
/// placeholder, never the user's credential.
struct ModelSnippetPanel: View {
    let model: ModelInfo
    @AppStorage("orb.browser.snippetLanguage") private var languageRaw = ModelSnippet.Language.curl.rawValue
    @State private var copied = false

    private var language: ModelSnippet.Language {
        ModelSnippet.Language(rawValue: languageRaw) ?? .curl
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Call this model").font(.headline)
            if let snippet = ModelSnippet.render(model: model, language: language) {
                HStack(spacing: 8) {
                    Picker("Language", selection: $languageRaw) {
                        ForEach(ModelSnippet.Language.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360)
                    Spacer(minLength: 4)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(snippet, forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .help("Copy this \(language.title) example")
                }
                ScrollView(.horizontal) {
                    Text(snippet)
                        .orbFont(size: 12, design: .monospaced)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(12)
                }
                .background(.orbSurface(0.05), in: RoundedRectangle(cornerRadius: ORBMetrics.cardRadius))
                .accessibilityLabel("\(language.title) example")
                Text("Set OPENROUTER_API_KEY in your shell first. The example never includes your key.")
                    .font(ORBFont.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(
                    model.isBatchOnly
                        ? "This variant runs only through the Batch API (/api/v1/batches), which takes uploaded JSONL files rather than a single request."
                        : "ORB doesn't have a request example for this kind of model yet. See its page on OpenRouter."
                )
                .font(ORBFont.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

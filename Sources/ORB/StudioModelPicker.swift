import ORBCore
import ORBDesign
import SwiftUI

/// The intent survives navigation, independently of catalog task cancellation. Only
/// an exact catalog match can replace a request; never substitute a paid default.
struct StudioModelIntent {
    private(set) var requestedID: String?
    private(set) var loadID = UUID()

    mutating func request(_ id: String) {
        requestedID = id
        loadID = UUID()
    }

    mutating func clear() { requestedID = nil }

    mutating func resolve(current: String, ids: [String]) -> String {
        guard let requestedID else {
            return current.isEmpty ? (ids.first { !$0.isEmpty } ?? "") : current
        }
        guard !requestedID.isEmpty, ids.contains(requestedID) else { return "" }
        clear()
        return requestedID
    }

    func permits(_ id: String, ids: [String]) -> Bool {
        requestedID == nil && !id.isEmpty && ids.contains(id)
    }
}

struct StudioModelOption: Identifiable {
    let id: String
    let name: String
    let capabilities: String
    let rate: String?
    var description: String? = nil
    var detail: String? { description.map { CatalogDescriptionText.plain($0) } }

    func matches(_ query: String) -> Bool {
        let haystack = [name, id, capabilities, rate ?? ""].joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { haystack.localizedStandardContains(String($0)) }
    }

    enum Kind: String { case speech = "Speech", transcription = "Transcription", embedding = "Embeddings", rerank = "Rerank" }

    static func catalog(_ model: GenerateCatalogModel, kind: Kind) -> Self {
        var facts = kind.rawValue
        if kind == .speech, let voices = model.supportedVoices, !voices.isEmpty {
            facts += voices.count == 1 ? " · 1 voice" : " · \(voices.count) voices"
        }
        var rate: String?
        if let raw = model.pricing?.prompt, let price = Double(raw), price >= 0, price.isFinite {
            switch kind {
            case .speech: rate = "\(amount(price * 1_000)) / 1K characters"
            case .embedding: rate = "\(amount(price * 1_000_000)) / 1M tokens"
            // No reliable billing unit is exposed for these catalogs.
            case .transcription, .rerank: rate = "Catalog prompt rate: $\(raw)"
            }
        }
        return Self(id: model.id, name: model.name, capabilities: facts, rate: rate)
    }

    private static func amount(_ value: Double) -> String {
        if value > 0 && value < 0.0001 { return String(format: "$%.4g", value) }
        return StudioCostEstimate.dollars(value)
    }

    static func imageRate(_ endpoints: [ImageModelEndpoint]) -> String? {
        if let range = StudioCostEstimate.images(endpoints: endpoints.map(\.pricing), count: 1) {
            let price = range.isRange ? "\(amount(range.low))–\(amount(range.high))" : amount(range.low)
            return "\(price) / image"
        }
        let lines = endpoints.flatMap(\.pricing).filter { $0.billable == "output_image" }
        return lines.first.map { "\(amount($0.costUSD)) / \($0.unit)" + (lines.count > 1 ? " · varies by route or tier" : "") }
    }

    static func image(_ model: ImageGenModel, rate: String?) -> Self {
        let facts = model.architecture?.takesReferenceImages == true ? "Text · Reference images" : "Text to image"
        return Self(
            id: model.id, name: model.name, capabilities: facts, rate: rate ?? "Select for rates",
            description: model.description)
    }

    static func video(_ model: VideoGenModel) -> Self {
        var facts = [String]()
        if let durations = model.supportedDurations, !durations.isEmpty { facts.append(durations.map(String.init).joined(separator: ", ") + " s") }
        if let resolutions = model.supportedResolutions, !resolutions.isEmpty { facts.append(resolutions.joined(separator: ", ")) }
        if model.generateAudio == true { facts.append("Audio") }
        if model.supportedFrameImages?.isEmpty == false { facts.append("Frame input") }
        let rates = StudioCostEstimate.videoRateLines(model.pricingSkus)
        return Self(
            id: model.id, name: model.name, capabilities: facts.joined(separator: " · "),
            rate: rates.isEmpty ? nil : rates.joined(separator: " · "), description: model.description)
    }
}

/// Search in a popover so a large catalog never displaces the prompt or footer.
struct StudioModelPicker: View {
    @Binding var selection: String
    @Binding var intent: StudioModelIntent
    let options: [StudioModelOption]
    let loading: Bool
    let error: String?
    let retry: @MainActor () async -> Void
    @State private var presented = false
    @State private var query = ""
    @FocusState private var searching: Bool

    private var current: StudioModelOption? { options.first { $0.id == selection } }
    private var matches: [StudioModelOption] { options.filter { $0.matches(query) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                StudioLabel("Model")
                Spacer()
                if loading {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading models")
                } else if !options.isEmpty {
                    Text("\(options.count) available").font(ORBFont.caption).foregroundStyle(.secondary)
                }
            }
            Button {
                query = ""
                presented = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    if let current { label(current, expanded: false) } else { Text(loading ? "Loading models…" : "Choose a model").foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(ORBFont.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .contentShape(Rectangle())
                .background(.orbSurface(0.045), in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
                .overlay { RoundedRectangle(cornerRadius: ORBMetrics.radiusMD).stroke(ORBTheme.stroke, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .disabled(options.isEmpty)
            .accessibilityLabel("Search models")
            .accessibilityValue(current?.name ?? "No model selected")
            .help(current?.detail ?? "Search by provider, model ID or capability")
            .popover(isPresented: $presented) { browser }
            if !loading, let issue {
                HStack(alignment: .firstTextBaseline) {
                    StudioNotice(text: issue, tone: .warning)
                    Button("Retry") { Task { await retry() } }.buttonStyle(.link).font(ORBFont.caption)
                }
            }
        }
    }

    private var issue: String? {
        if let error { return "Could not refresh models: \(ErrorCopy.fragment(error))" }
        if let id = intent.requestedID ?? (selection.isEmpty ? nil : selection), current == nil || intent.requestedID != nil {
            return "\(id) is unavailable for this tool. Choose another model."
        }
        return options.isEmpty ? "No models listed for this tool." : nil
    }

    private var browser: some View {
        let rows = matches
        return VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search names, IDs or capabilities", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit { if rows.count == 1, let row = rows.first { choose(row) } }
                if !query.isEmpty {
                    Button {
                        query = ""; searching = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }.padding(14)
            Divider()
            if rows.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(rows) { option in
                            Button {
                                choose(option)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "checkmark").foregroundStyle(ORBTheme.accent)
                                        .opacity(selection == option.id ? 1 : 0).accessibilityHidden(true)
                                    label(option, expanded: true)
                                    Spacer(minLength: 0)
                                }
                                .padding(10).contentShape(Rectangle())
                                .background(ORBTheme.accent.opacity(selection == option.id ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection == option.id ? .isSelected : [])
                            .help([option.detail, option.rate].compactMap { $0 }.joined(separator: "\n"))
                        }
                    }.padding(6)
                }
            }
        }
        .frame(width: 410, height: 390)
        .onAppear { searching = true }
        .onExitCommand { presented = false }
    }

    private func label(_ option: StudioModelOption, expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(option.name).font(ORBFont.body.weight(.semibold)).lineLimit(expanded ? 2 : 1)
            if expanded { Text(option.id).font(ORBFont.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
            if !option.capabilities.isEmpty {
                Text(option.capabilities).font(ORBFont.caption).foregroundStyle(.secondary).lineLimit(expanded ? 2 : 1)
            }
            Text(option.rate ?? "Price not listed").font(ORBFont.caption.monospacedDigit()).lineLimit(expanded ? 3 : 1)
        }
    }

    private func choose(_ option: StudioModelOption) {
        guard options.contains(where: { $0.id == option.id }) else { return }
        intent.clear()
        selection = option.id
        presented = false
    }
}
